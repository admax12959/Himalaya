#include "proxy_common.h"

#include <pthread.h>

/*
 * libhimalaya_proxy.dylib
 * Mach-O __DATA,__interpose zero-TUN proxy & UDP/QUIC blocker for macOS 14+.
 */

#define FAKEIP_TABLE_SIZE 4096
#define FAKEIP_HOST_MAX 256
#define SYNTH_AI_SLOTS 4096
#define SOCKS5_TIMEOUT_MS 8000

typedef struct {
    uint32_t ip_host_order;
    char host[FAKEIP_HOST_MAX];
} FakeIPEntry;

static pthread_mutex_t g_fakeip_mu = PTHREAD_MUTEX_INITIALIZER;
static FakeIPEntry g_fakeip_table[FAKEIP_TABLE_SIZE];
static uint32_t g_fakeip_cursor = 1;

static pthread_mutex_t g_synth_mu = PTHREAD_MUTEX_INITIALIZER;
static struct addrinfo *g_synth_ptrs[SYNTH_AI_SLOTS];

static _Thread_local int g_in_interpose = 0;

static uint32_t fakeip_alloc_or_lookup(const char *hostname) {
    pthread_mutex_lock(&g_fakeip_mu);
    for (size_t i = 0; i < FAKEIP_TABLE_SIZE; i++) {
        if (g_fakeip_table[i].ip_host_order != 0 &&
            strcasecmp(g_fakeip_table[i].host, hostname) == 0) {
            uint32_t existing = g_fakeip_table[i].ip_host_order;
            pthread_mutex_unlock(&g_fakeip_mu);
            return existing;
        }
    }

    uint32_t slot = (g_fakeip_cursor - 1u) % FAKEIP_TABLE_SIZE;
    uint32_t ip = HIMALAYA_FAKEIP_BASE + 1u + slot;
    g_fakeip_cursor++;
    if (g_fakeip_cursor > FAKEIP_TABLE_SIZE) {
        g_fakeip_cursor = 1;
    }

    g_fakeip_table[slot].ip_host_order = ip;
    size_t len = strlen(hostname);
    if (len >= FAKEIP_HOST_MAX) {
        len = FAKEIP_HOST_MAX - 1;
    }
    memcpy(g_fakeip_table[slot].host, hostname, len);
    g_fakeip_table[slot].host[len] = '\0';

    pthread_mutex_unlock(&g_fakeip_mu);
    return ip;
}

static bool fakeip_reverse_lookup(uint32_t ip_host_order, char *out_host, size_t cap) {
    if (!himalaya_is_fakeip_v4(ip_host_order)) {
        return false;
    }
    uint32_t offset = ip_host_order - HIMALAYA_FAKEIP_BASE;
    if (offset == 0 || offset > FAKEIP_TABLE_SIZE) {
        return false;
    }
    uint32_t slot = offset - 1u;

    pthread_mutex_lock(&g_fakeip_mu);
    bool found = (g_fakeip_table[slot].ip_host_order == ip_host_order &&
                  g_fakeip_table[slot].host[0] != '\0');
    if (found) {
        size_t len = strlen(g_fakeip_table[slot].host);
        if (len >= cap) {
            len = cap - 1;
        }
        memcpy(out_host, g_fakeip_table[slot].host, len);
        out_host[len] = '\0';
    }
    pthread_mutex_unlock(&g_fakeip_mu);
    return found;
}

static bool synth_track_add(struct addrinfo *ai) {
    pthread_mutex_lock(&g_synth_mu);
    for (size_t i = 0; i < SYNTH_AI_SLOTS; i++) {
        if (g_synth_ptrs[i] == NULL) {
            g_synth_ptrs[i] = ai;
            pthread_mutex_unlock(&g_synth_mu);
            return true;
        }
    }
    pthread_mutex_unlock(&g_synth_mu);
    return false;
}

static bool synth_track_remove(struct addrinfo *ai) {
    pthread_mutex_lock(&g_synth_mu);
    for (size_t i = 0; i < SYNTH_AI_SLOTS; i++) {
        if (g_synth_ptrs[i] == ai) {
            g_synth_ptrs[i] = NULL;
            pthread_mutex_unlock(&g_synth_mu);
            return true;
        }
    }
    pthread_mutex_unlock(&g_synth_mu);
    return false;
}

static bool is_numeric_ip(const char *host) {
    struct in_addr v4;
    if (inet_pton(AF_INET, host, &v4) == 1) {
        return true;
    }
    struct in6_addr v6;
    if (inet_pton(AF_INET6, host, &v6) == 1) {
        return true;
    }
    return false;
}

static uint16_t parse_service_port(const char *service) {
    if (service == NULL || service[0] == '\0') {
        return 0;
    }
    uint16_t p = himalaya_parse_port(service);
    if (p > 0) {
        return p;
    }
    if (strcasecmp(service, "http") == 0) {
        return 80;
    }
    if (strcasecmp(service, "https") == 0) {
        return 443;
    }
    struct servent *se = getservbyname(service, "tcp");
    if (se != NULL) {
        return ntohs((uint16_t)se->s_port);
    }
    return 0;
}

static bool is_dgram_socket(int fd) {
    int socktype = 0;
    socklen_t len = (socklen_t)sizeof(socktype);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &socktype, &len) != 0) {
        return false;
    }
    return socktype == SOCK_DGRAM;
}

static bool should_block_udp_dest(int fd, const struct sockaddr *dest) {
    if (!himalaya_env_flag_enabled(HIMALAYA_ENV_BLOCK_UDP)) {
        return false;
    }
    if (!is_dgram_socket(fd)) {
        return false;
    }

    struct sockaddr_storage peer;
    socklen_t peer_len = (socklen_t)sizeof(peer);
    const struct sockaddr *target = dest;
    if (target == NULL) {
        if (getpeername(fd, (struct sockaddr *)&peer, &peer_len) == 0) {
            target = (const struct sockaddr *)&peer;
        } else {
            return false;
        }
    }

    if (target->sa_family != AF_INET && target->sa_family != AF_INET6) {
        return false;
    }
    if (himalaya_is_loopback_addr(target)) {
        return false;
    }
    const char *no_proxy = getenv(HIMALAYA_ENV_NO_PROXY);
    if (himalaya_no_proxy_match_addr(no_proxy, target)) {
        return false;
    }
    return true;
}

/*
 * Replace fd with a brand-new unconnected socket of identical domain/type/protocol
 * so a failed SOCKS5 handshake never leaks a half-open proxy connection to the caller.
 */
static void reset_socket_after_handshake_failure(
    int fd,
    int orig_family,
    int orig_type,
    int orig_fl_flags,
    int orig_fd_flags
) {
    int fresh = socket(orig_family, orig_type, 0);
    if (fresh < 0) {
        return;
    }
    himalaya_set_nosigpipe(fresh);
    if (orig_fl_flags >= 0) {
        (void)fcntl(fresh, F_SETFL, orig_fl_flags);
    }
    if (orig_fd_flags >= 0) {
        (void)fcntl(fresh, F_SETFD, orig_fd_flags);
    }
    (void)dup2(fresh, fd);
    (void)close(fresh);
}

/* =========================== Interposed Functions =========================== */

static int himalaya_connect(int fd, const struct sockaddr *addr, socklen_t addrlen) {
    if (g_in_interpose > 0 || addr == NULL) {
        return connect(fd, addr, addrlen);
    }
    if (addr->sa_family != AF_INET && addr->sa_family != AF_INET6) {
        return connect(fd, addr, addrlen);
    }

    g_in_interpose++;

    int socktype = 0;
    socklen_t st_len = (socklen_t)sizeof(socktype);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &socktype, &st_len) != 0) {
        g_in_interpose--;
        return connect(fd, addr, addrlen);
    }

    /* Block external UDP/QUIC when requested */
    if (socktype == SOCK_DGRAM) {
        if (should_block_udp_dest(fd, addr)) {
            g_in_interpose--;
            errno = EACCES;
            return -1;
        }
        int rc = connect(fd, addr, addrlen);
        g_in_interpose--;
        return rc;
    }

    if (socktype != SOCK_STREAM) {
        int rc = connect(fd, addr, addrlen);
        g_in_interpose--;
        return rc;
    }

    uint16_t proxy_port = himalaya_parse_port(getenv(HIMALAYA_ENV_PROXY_PORT));
    if (proxy_port == 0) {
        int rc = connect(fd, addr, addrlen);
        g_in_interpose--;
        return rc;
    }

    if (himalaya_is_loopback_addr(addr)) {
        int rc = connect(fd, addr, addrlen);
        g_in_interpose--;
        return rc;
    }

    /* Check FakeIP mapping first */
    char fake_host[FAKEIP_HOST_MAX];
    const char *domain_ptr = NULL;
    if (addr->sa_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)addr;
        uint32_t ip_h = ntohl(sin->sin_addr.s_addr);
        if (fakeip_reverse_lookup(ip_h, fake_host, sizeof(fake_host))) {
            domain_ptr = fake_host;
        }
    }

    const char *no_proxy = getenv(HIMALAYA_ENV_NO_PROXY);
    if (domain_ptr == NULL && himalaya_no_proxy_match_addr(no_proxy, addr)) {
        int rc = connect(fd, addr, addrlen);
        g_in_interpose--;
        return rc;
    }

    struct sockaddr_storage proxy_ss;
    socklen_t proxy_len = 0;
    const char *proxy_host = getenv(HIMALAYA_ENV_PROXY_HOST);
    if (himalaya_fill_proxy_sockaddr(proxy_host, proxy_port, &proxy_ss, &proxy_len) != 0) {
        g_in_interpose--;
        errno = ECONNREFUSED;
        return -1;
    }

    int orig_fl = fcntl(fd, F_GETFL, 0);
    int orig_fd_flags = fcntl(fd, F_GETFD, 0);
    bool was_nonblock = (orig_fl >= 0 && (orig_fl & O_NONBLOCK) != 0);

    /* If caller socket is AF_INET6 but proxy is AF_INET (or vice-versa), replace fd family */
    int proxy_fd = fd;
    bool swapped_family = false;
    if (addr->sa_family != proxy_ss.ss_family) {
        proxy_fd = socket(proxy_ss.ss_family, SOCK_STREAM, 0);
        if (proxy_fd < 0) {
            g_in_interpose--;
            errno = ECONNREFUSED;
            return -1;
        }
        swapped_family = true;
    } else if (was_nonblock) {
        (void)fcntl(fd, F_SETFL, orig_fl & ~O_NONBLOCK);
    }

    himalaya_set_nosigpipe(proxy_fd);

    int rc = connect(proxy_fd, (const struct sockaddr *)&proxy_ss, proxy_len);
    if (rc != 0) {
        int saved_errno = errno;
        if (swapped_family) {
            (void)close(proxy_fd);
        } else if (was_nonblock) {
            (void)fcntl(fd, F_SETFL, orig_fl);
        }
        g_in_interpose--;
        errno = saved_errno;
        return -1;
    }

    if (himalaya_socks5_connect_on_fd(proxy_fd, addr, domain_ptr, SOCKS5_TIMEOUT_MS) != 0) {
        /* Handshake failed AFTER TCP connect -> NEVER leak raw proxy socket to caller */
        if (swapped_family) {
            (void)close(proxy_fd);
        } else {
            reset_socket_after_handshake_failure(fd, addr->sa_family, SOCK_STREAM, orig_fl, orig_fd_flags);
        }
        g_in_interpose--;
        errno = ECONNREFUSED;
        return -1;
    }

    if (swapped_family) {
        if (orig_fl >= 0) {
            (void)fcntl(proxy_fd, F_SETFL, orig_fl);
        }
        if (orig_fd_flags >= 0) {
            (void)fcntl(proxy_fd, F_SETFD, orig_fd_flags);
        }
        if (dup2(proxy_fd, fd) < 0) {
            (void)close(proxy_fd);
            g_in_interpose--;
            errno = ECONNREFUSED;
            return -1;
        }
        (void)close(proxy_fd);
    } else if (was_nonblock) {
        (void)fcntl(fd, F_SETFL, orig_fl);
    }

    g_in_interpose--;
    return 0;
}

static int himalaya_getaddrinfo(
    const char *node,
    const char *service,
    const struct addrinfo *hints,
    struct addrinfo **res
) {
    if (g_in_interpose > 0 || node == NULL || node[0] == '\0' || res == NULL) {
        return getaddrinfo(node, service, hints, res);
    }

    uint16_t proxy_port = himalaya_parse_port(getenv(HIMALAYA_ENV_PROXY_PORT));
    if (proxy_port == 0) {
        return getaddrinfo(node, service, hints, res);
    }

    if (hints != NULL) {
        if ((hints->ai_flags & AI_NUMERICHOST) != 0 ||
            (hints->ai_flags & AI_PASSIVE) != 0 ||
            hints->ai_family == AF_INET6 ||
            hints->ai_socktype == SOCK_DGRAM) {
            return getaddrinfo(node, service, hints, res);
        }
    }

    if (is_numeric_ip(node)) {
        return getaddrinfo(node, service, hints, res);
    }

    const char *no_proxy = getenv(HIMALAYA_ENV_NO_PROXY);
    if (himalaya_no_proxy_match_host(no_proxy, node)) {
        return getaddrinfo(node, service, hints, res);
    }

    g_in_interpose++;
    uint32_t fake_ip = fakeip_alloc_or_lookup(node);
    uint16_t port = parse_service_port(service);

    struct addrinfo *ai = (struct addrinfo *)calloc(1, sizeof(struct addrinfo));
    struct sockaddr_in *sin = (struct sockaddr_in *)calloc(1, sizeof(struct sockaddr_in));
    if (ai == NULL || sin == NULL) {
        free(ai);
        free(sin);
        g_in_interpose--;
        return EAI_MEMORY;
    }

    sin->sin_len = (uint8_t)sizeof(*sin);
    sin->sin_family = AF_INET;
    sin->sin_port = htons(port);
    sin->sin_addr.s_addr = htonl(fake_ip);

    ai->ai_family = AF_INET;
    ai->ai_socktype = (hints != NULL && hints->ai_socktype != 0) ? hints->ai_socktype : SOCK_STREAM;
    ai->ai_protocol = (hints != NULL && hints->ai_protocol != 0) ? hints->ai_protocol : IPPROTO_TCP;
    ai->ai_addrlen = (socklen_t)sizeof(*sin);
    ai->ai_addr = (struct sockaddr *)sin;
    ai->ai_next = NULL;

    if (!synth_track_add(ai)) {
        free(sin);
        free(ai);
        g_in_interpose--;
        return getaddrinfo(node, service, hints, res);
    }

    *res = ai;
    g_in_interpose--;
    return 0;
}

static void himalaya_freeaddrinfo(struct addrinfo *ai) {
    if (ai == NULL) {
        return;
    }
    if (synth_track_remove(ai)) {
        free(ai->ai_addr);
        free(ai->ai_canonname);
        free(ai);
        return;
    }
    freeaddrinfo(ai);
}

static ssize_t himalaya_sendto(
    int fd,
    const void *buf,
    size_t len,
    int flags,
    const struct sockaddr *dest_addr,
    socklen_t addrlen
) {
    if (g_in_interpose == 0 && should_block_udp_dest(fd, dest_addr)) {
        errno = EACCES;
        return -1;
    }
    return sendto(fd, buf, len, flags, dest_addr, addrlen);
}

static ssize_t himalaya_sendmsg(int fd, const struct msghdr *msg, int flags) {
    if (g_in_interpose == 0 && msg != NULL) {
        const struct sockaddr *dest = (const struct sockaddr *)msg->msg_name;
        if (should_block_udp_dest(fd, dest)) {
            errno = EACCES;
            return -1;
        }
    }
    return sendmsg(fd, msg, flags);
}

/* Darwin sendmsg_x ABI (exported by libsystem_kernel) */
struct himalaya_msghdr_x {
    void *msg_name;
    socklen_t msg_namelen;
    struct iovec *msg_iov;
    int msg_iovlen;
    void *msg_control;
    socklen_t msg_controllen;
    int msg_flags;
    size_t msg_datalen;
};
extern ssize_t sendmsg_x(int s, const struct himalaya_msghdr_x *msgp, u_int cnt, int flags);

static ssize_t himalaya_sendmsg_x(int fd, const struct himalaya_msghdr_x *msgp, u_int cnt, int flags) {
    if (g_in_interpose == 0 && msgp != NULL) {
        for (u_int i = 0; i < cnt; i++) {
            const struct sockaddr *dest = (const struct sockaddr *)msgp[i].msg_name;
            if (should_block_udp_dest(fd, dest)) {
                errno = EACCES;
                return -1;
            }
        }
    }
    return sendmsg_x(fd, msgp, cnt, flags);
}

/* Mach-O __DATA,__interpose table */
typedef struct {
    const void *replacement;
    const void *original;
} HimalayaInterposeEntry;

__attribute__((used, section("__DATA,__interpose")))
static const HimalayaInterposeEntry g_himalaya_interpose_table[] = {
    { (const void *)himalaya_connect, (const void *)connect },
    { (const void *)himalaya_getaddrinfo, (const void *)getaddrinfo },
    { (const void *)himalaya_freeaddrinfo, (const void *)freeaddrinfo },
    { (const void *)himalaya_sendto, (const void *)sendto },
    { (const void *)himalaya_sendmsg, (const void *)sendmsg },
    { (const void *)himalaya_sendmsg_x, (const void *)sendmsg_x }
};
