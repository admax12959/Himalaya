#ifndef HIMALAYA_PROXY_COMMON_H
#define HIMALAYA_PROXY_COMMON_H

#define _DARWIN_C_SOURCE 1

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

/* FakeIP range: 198.18.0.0/15 (RFC 2544 benchmark space) */
#define HIMALAYA_FAKEIP_BASE 0xC6120000u
#define HIMALAYA_FAKEIP_MASK 0xFFFE0000u

/* Environment variable keys */
#define HIMALAYA_ENV_PROXY_HOST "HIMALAYA_PROXY_HOST"
#define HIMALAYA_ENV_PROXY_PORT "HIMALAYA_PROXY_PORT"
#define HIMALAYA_ENV_HTTP_PORT "HIMALAYA_HTTP_PORT"
#define HIMALAYA_ENV_HTTPS_PORT "HIMALAYA_HTTPS_PORT"
#define HIMALAYA_ENV_NO_PROXY "HIMALAYA_NO_PROXY"
#define HIMALAYA_ENV_BLOCK_UDP "HIMALAYA_BLOCK_UDP"
#define HIMALAYA_ENV_GATE_ENABLED "HIMALAYA_GATE_ENABLED"
#define HIMALAYA_ENV_FILE "HIMALAYA_ENV_FILE"
#define HIMALAYA_ENV_TARGET_BIN "HIMALAYA_TARGET_BIN"
#define HIMALAYA_ENV_DYLIB_PATH "HIMALAYA_DYLIB_PATH"
#define HIMALAYA_ENV_APP_BUNDLE_ROOT "HIMALAYA_APP_BUNDLE_ROOT"
#define HIMALAYA_ENV_SKIP_CHROMIUM_FLAGS "HIMALAYA_SKIP_CHROMIUM_FLAGS"
#define HIMALAYA_ENV_LAUNCH_ID "HIMALAYA_LAUNCH_ID"
#define HIMALAYA_ENV_TELEMETRY_SOCK "HIMALAYA_TELEMETRY_SOCK"
#define HIMALAYA_ENV_TELEMETRY_TOKEN "HIMALAYA_TELEMETRY_TOKEN"

/* Fixed-size 256-byte C11 binary telemetry packet (AF_UNIX SOCK_DGRAM, little-endian Darwin ABI) */
#define HIMALAYA_TELEM_MAGIC   0x484D5431u /* "HMT1" */
#define HIMALAYA_TELEM_VERSION 1u

enum {
    HIMALAYA_TELEM_KIND_TCP_PROXY      = 1,
    HIMALAYA_TELEM_KIND_TCP_DIRECT     = 2,
    HIMALAYA_TELEM_KIND_TCP_ERROR      = 3,
    HIMALAYA_TELEM_KIND_DNS_FAKEIP     = 4,
    HIMALAYA_TELEM_KIND_DNS_DIRECT     = 5,
    HIMALAYA_TELEM_KIND_DNS_BLOCKED_V6 = 6,
    HIMALAYA_TELEM_KIND_DNS_ERROR      = 7,
    HIMALAYA_TELEM_KIND_UDP_BLOCKED    = 8,
    HIMALAYA_TELEM_KIND_EXEC_PRESERVED = 9,
    HIMALAYA_TELEM_KIND_EXEC_STRIPPED  = 10
};

enum {
    HIMALAYA_TELEM_PHASE_NONE              = 0,
    HIMALAYA_TELEM_PHASE_PROXY_RESOLVE     = 1,
    HIMALAYA_TELEM_PHASE_PROXY_TCP_CONNECT = 2,
    HIMALAYA_TELEM_PHASE_SOCKS5_HANDSHAKE  = 3,
    HIMALAYA_TELEM_PHASE_FD_SWAP           = 4,
    HIMALAYA_TELEM_PHASE_FAKEIP_WRAP       = 5,
    HIMALAYA_TELEM_PHASE_SYNTH_EXHAUSTED   = 6,
    HIMALAYA_TELEM_PHASE_UDP_DNS53         = 7,
    HIMALAYA_TELEM_PHASE_UDP_QUIC          = 8,
    HIMALAYA_TELEM_PHASE_UDP_OTHER         = 9,
    HIMALAYA_TELEM_PHASE_NO_PROXY          = 10
};

#define HIMALAYA_TELEM_FLAG_CONNECTX   (1u << 0)
#define HIMALAYA_TELEM_FLAG_HAS_FAKEIP (1u << 1)

typedef struct {
    uint32_t magic;
    uint8_t version;
    uint8_t kind;
    uint8_t phase;
    uint8_t flags;
    uint64_t token;
    uint64_t timestamp_ms;
    int32_t pid;
    int32_t err_no;
    uint32_t latency_ms;
    uint32_t suppressed_count;
    uint32_t fake_ip_v4;
    uint16_t port;
    uint16_t reserved;
    char proc_name[24];
    char target[128];
    char detail[56];
} HimalayaTelemPacket;

_Static_assert(sizeof(HimalayaTelemPacket) == 256, "HimalayaTelemPacket must be exactly 256 bytes");

/* SOCKS5 probe failure reasons */
enum {
    HIMALAYA_PROBE_OK = 0,
    HIMALAYA_PROBE_UNREACHABLE = 1,
    HIMALAYA_PROBE_HTTP_ONLY = 2,
    HIMALAYA_PROBE_AUTH_REQUIRED = 3
};

static inline bool himalaya_is_fakeip_v4(uint32_t host_order_ip) {
    return (host_order_ip & HIMALAYA_FAKEIP_MASK) == HIMALAYA_FAKEIP_BASE;
}

static inline void himalaya_set_nosigpipe(int fd) {
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, (socklen_t)sizeof(one));
#else
    (void)fd;
#endif
}

static inline bool himalaya_extract_v4(const struct sockaddr *sa, uint32_t *out_host_order) {
    if (sa == NULL) {
        return false;
    }
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
        if (out_host_order != NULL) {
            *out_host_order = ntohl(sin->sin_addr.s_addr);
        }
        return true;
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
        if (IN6_IS_ADDR_V4MAPPED(&sin6->sin6_addr)) {
            uint32_t v4_net = 0;
            memcpy(&v4_net, &sin6->sin6_addr.s6_addr[12], 4);
            if (out_host_order != NULL) {
                *out_host_order = ntohl(v4_net);
            }
            return true;
        }
    }
    return false;
}

static inline uint16_t himalaya_sockaddr_port(const struct sockaddr *sa) {
    if (sa == NULL) {
        return 0;
    }
    if (sa->sa_family == AF_INET) {
        return ntohs(((const struct sockaddr_in *)sa)->sin_port);
    }
    if (sa->sa_family == AF_INET6) {
        return ntohs(((const struct sockaddr_in6 *)sa)->sin6_port);
    }
    return 0;
}

static inline bool himalaya_sockaddr_same_ip(const struct sockaddr *a, const struct sockaddr *b) {
    if (a == NULL || b == NULL) {
        return false;
    }
    uint32_t v4a = 0;
    uint32_t v4b = 0;
    bool is_v4a = himalaya_extract_v4(a, &v4a);
    bool is_v4b = himalaya_extract_v4(b, &v4b);
    if (is_v4a && is_v4b) {
        return v4a == v4b;
    }
    if (is_v4a != is_v4b) {
        return false;
    }
    if (a->sa_family == AF_INET6 && b->sa_family == AF_INET6) {
        const struct sockaddr_in6 *sa6 = (const struct sockaddr_in6 *)a;
        const struct sockaddr_in6 *sb6 = (const struct sockaddr_in6 *)b;
        return memcmp(&sa6->sin6_addr, &sb6->sin6_addr, sizeof(struct in6_addr)) == 0;
    }
    return false;
}

static inline bool himalaya_sockaddr_same_endpoint(const struct sockaddr *a, const struct sockaddr *b) {
    uint16_t pa = himalaya_sockaddr_port(a);
    uint16_t pb = himalaya_sockaddr_port(b);
    if (pa == 0 || pa != pb) {
        return false;
    }
    return himalaya_sockaddr_same_ip(a, b);
}

static inline bool himalaya_is_loopback_v4(uint32_t host_order_ip) {
    return ((host_order_ip >> 24) & 0xFFu) == 127u || host_order_ip == 0u;
}

static inline bool himalaya_is_loopback_addr(const struct sockaddr *sa) {
    if (sa == NULL) {
        return true;
    }
    if (sa->sa_family == AF_UNIX) {
        return true;
    }
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
        uint32_t ip = ntohl(sin->sin_addr.s_addr);
        return himalaya_is_loopback_v4(ip);
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
        if (IN6_IS_ADDR_LOOPBACK(&sin6->sin6_addr) || IN6_IS_ADDR_UNSPECIFIED(&sin6->sin6_addr)) {
            return true;
        }
        if (IN6_IS_ADDR_V4MAPPED(&sin6->sin6_addr)) {
            uint32_t v4 = 0;
            memcpy(&v4, &sin6->sin6_addr.s6_addr[12], 4);
            return himalaya_is_loopback_v4(ntohl(v4));
        }
        return false;
    }
    return true;
}

static inline bool himalaya_env_flag_enabled(const char *key) {
    const char *v = getenv(key);
    if (v == NULL || v[0] == '\0') {
        return false;
    }
    return strcmp(v, "1") == 0 || strcasecmp(v, "true") == 0 || strcasecmp(v, "yes") == 0;
}

static inline uint16_t himalaya_parse_port(const char *s) {
    if (s == NULL || s[0] == '\0') {
        return 0;
    }
    char *end = NULL;
    long val = strtol(s, &end, 10);
    if (end == s || *end != '\0' || val < 1 || val > 65535) {
        return 0;
    }
    return (uint16_t)val;
}

static inline int64_t himalaya_monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

/*
 * Poll helper:
 * - Only treats POLLHUP as ready when POLLIN was requested (never for POLLOUT).
 * - Fails on POLLERR / POLLNVAL or timeout.
 * - Enforces monotonic deadline across EINTR retries.
 */
static inline int himalaya_poll_wait(int fd, short events, int timeout_ms) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = events;
    pfd.revents = 0;

    int64_t deadline = (timeout_ms >= 0) ? (himalaya_monotonic_ms() + (int64_t)timeout_ms) : -1;

    for (;;) {
        int wait_ms = timeout_ms;
        if (deadline >= 0) {
            int64_t rem = deadline - himalaya_monotonic_ms();
            if (rem <= 0) {
                errno = ETIMEDOUT;
                return -1;
            }
            wait_ms = (rem > 2147483647LL) ? 2147483647 : (int)rem;
        }

        int rc = poll(&pfd, 1, wait_ms);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (rc == 0) {
            errno = ETIMEDOUT;
            return -1;
        }
        if ((pfd.revents & (POLLERR | POLLNVAL)) != 0) {
            errno = ECONNRESET;
            return -1;
        }
        if ((events & POLLIN) != 0) {
            if ((pfd.revents & (POLLIN | POLLHUP)) != 0) {
                return 0;
            }
        }
        if ((events & POLLOUT) != 0) {
            if ((pfd.revents & POLLOUT) != 0 && (pfd.revents & POLLHUP) == 0) {
                return 0;
            }
            if ((pfd.revents & POLLHUP) != 0) {
                errno = ECONNRESET;
                return -1;
            }
        }
        errno = EIO;
        return -1;
    }
}

static inline int himalaya_send_all(int fd, const uint8_t *buf, size_t len, int timeout_ms) {
    int64_t deadline = (timeout_ms >= 0) ? (himalaya_monotonic_ms() + (int64_t)timeout_ms) : -1;
    size_t sent = 0;
    while (sent < len) {
        int rem_ms = timeout_ms;
        if (deadline >= 0) {
            int64_t rem = deadline - himalaya_monotonic_ms();
            if (rem <= 0) {
                errno = ETIMEDOUT;
                return -1;
            }
            rem_ms = (rem > 2147483647LL) ? 2147483647 : (int)rem;
        }
        if (himalaya_poll_wait(fd, POLLOUT, rem_ms) != 0) {
            return -1;
        }
        ssize_t n = send(fd, buf + sent, len - sent, 0);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue;
            }
            return -1;
        }
        if (n == 0) {
            errno = ECONNRESET;
            return -1;
        }
        sent += (size_t)n;
    }
    return 0;
}

static inline int himalaya_recv_all(int fd, uint8_t *buf, size_t len, int timeout_ms) {
    int64_t deadline = (timeout_ms >= 0) ? (himalaya_monotonic_ms() + (int64_t)timeout_ms) : -1;
    size_t got = 0;
    while (got < len) {
        int rem_ms = timeout_ms;
        if (deadline >= 0) {
            int64_t rem = deadline - himalaya_monotonic_ms();
            if (rem <= 0) {
                errno = ETIMEDOUT;
                return -1;
            }
            rem_ms = (rem > 2147483647LL) ? 2147483647 : (int)rem;
        }
        if (himalaya_poll_wait(fd, POLLIN, rem_ms) != 0) {
            return -1;
        }
        ssize_t n = recv(fd, buf + got, len - got, 0);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue;
            }
            return -1;
        }
        if (n == 0) {
            errno = ECONNRESET;
            return -1;
        }
        got += (size_t)n;
    }
    return 0;
}

/* CIDR matching for IPv4 & IPv6 (preserves [addr]/prefix form for IPv6) */
static inline bool himalaya_cidr_match_v4(const char *pattern, uint32_t addr_host_order) {
    const char *slash = strchr(pattern, '/');
    char ip_buf[64];
    int prefix = 32;
    if (slash != NULL) {
        size_t ip_len = (size_t)(slash - pattern);
        if (ip_len == 0 || ip_len >= sizeof(ip_buf)) {
            return false;
        }
        memcpy(ip_buf, pattern, ip_len);
        ip_buf[ip_len] = '\0';
        char *end = NULL;
        long p = strtol(slash + 1, &end, 10);
        if (end == slash + 1 || *end != '\0' || p < 0 || p > 32) {
            return false;
        }
        prefix = (int)p;
    } else {
        size_t len = strlen(pattern);
        if (len == 0 || len >= sizeof(ip_buf)) {
            return false;
        }
        memcpy(ip_buf, pattern, len + 1);
    }

    struct in_addr net;
    if (inet_pton(AF_INET, ip_buf, &net) != 1) {
        return false;
    }
    uint32_t net_h = ntohl(net.s_addr);
    if (prefix == 0) {
        return true;
    }
    uint32_t mask = (~0u) << (32 - prefix);
    return (addr_host_order & mask) == (net_h & mask);
}

static inline bool himalaya_cidr_match_v6(const char *pattern, const struct in6_addr *addr) {
    char work[128];
    size_t plen = strlen(pattern);
    if (plen == 0 || plen >= sizeof(work)) {
        return false;
    }
    memcpy(work, pattern, plen + 1);

    char *ip_str = work;
    char *slash = NULL;
    int prefix = 128;

    if (work[0] == '[') {
        char *close_br = strchr(work, ']');
        if (close_br == NULL) {
            return false;
        }
        *close_br = '\0';
        ip_str = work + 1;
        if (close_br[1] == '/') {
            slash = close_br + 1;
        } else if (close_br[1] != '\0') {
            return false;
        }
    } else {
        slash = strchr(work, '/');
        if (slash != NULL) {
            *slash = '\0';
        }
    }

    if (slash != NULL) {
        char *end = NULL;
        long p = strtol(slash + 1, &end, 10);
        if (end == slash + 1 || *end != '\0' || p < 0 || p > 128) {
            return false;
        }
        prefix = (int)p;
    }

    struct in6_addr net;
    if (inet_pton(AF_INET6, ip_str, &net) != 1) {
        return false;
    }

    int full_bytes = prefix / 8;
    int rem_bits = prefix % 8;
    if (full_bytes > 0 && memcmp(addr->s6_addr, net.s6_addr, (size_t)full_bytes) != 0) {
        return false;
    }
    if (rem_bits > 0) {
        uint8_t mask = (uint8_t)(0xFFu << (8 - rem_bits));
        if ((addr->s6_addr[full_bytes] & mask) != (net.s6_addr[full_bytes] & mask)) {
            return false;
        }
    }
    return true;
}

static inline bool himalaya_trim_token(const char *start, const char *end, char *out, size_t out_cap) {
    while (start < end && isspace((unsigned char)*start)) {
        start++;
    }
    while (end > start && isspace((unsigned char)*(end - 1))) {
        end--;
    }
    size_t len = (size_t)(end - start);
    if (len == 0 || len >= out_cap) {
        return false;
    }
    memcpy(out, start, len);
    out[len] = '\0';
    return true;
}

static inline bool himalaya_no_proxy_match_host(const char *no_proxy, const char *host) {
    if (host == NULL || host[0] == '\0') {
        return false;
    }
    if (strcasecmp(host, "localhost") == 0 || strcasecmp(host, "localhost.") == 0) {
        return true;
    }
    if (no_proxy == NULL || no_proxy[0] == '\0') {
        return false;
    }

    /* Strip trailing dot from host */
    char norm_host[256];
    size_t hlen = strlen(host);
    if (hlen >= sizeof(norm_host)) {
        return false;
    }
    memcpy(norm_host, host, hlen + 1);
    if (hlen > 1 && norm_host[hlen - 1] == '.') {
        norm_host[hlen - 1] = '\0';
        hlen--;
    }

    const char *p = no_proxy;
    while (*p != '\0') {
        const char *sep = p;
        while (*sep != '\0' && *sep != ',' && *sep != ';') {
            sep++;
        }
        char tok[256];
        if (himalaya_trim_token(p, sep, tok, sizeof(tok))) {
            if (strcmp(tok, "*") == 0) {
                return true;
            }
            /* Strip optional :port for hostname patterns (only if not IPv6/CIDR) */
            if (tok[0] != '[' && strchr(tok, '/') == NULL) {
                char *colon = strchr(tok, ':');
                if (colon != NULL && strchr(colon + 1, ':') == NULL) {
                    *colon = '\0';
                }
            }
            const char *pat = tok;
            if (pat[0] == '*') {
                pat++;
            }
            if (pat[0] == '.') {
                pat++;
            }
            size_t pat_len = strlen(pat);
            if (pat_len > 0) {
                if (strcasecmp(norm_host, pat) == 0) {
                    return true;
                }
                if (hlen > pat_len &&
                    norm_host[hlen - pat_len - 1] == '.' &&
                    strcasecmp(norm_host + (hlen - pat_len), pat) == 0) {
                    return true;
                }
            }
        }
        p = (*sep == '\0') ? sep : (sep + 1);
    }
    return false;
}

static inline bool himalaya_no_proxy_match_addr(const char *no_proxy, const struct sockaddr *sa) {
    if (sa == NULL) {
        return true;
    }
    if (himalaya_is_loopback_addr(sa)) {
        return true;
    }
    if (no_proxy == NULL || no_proxy[0] == '\0') {
        return false;
    }

    const char *p = no_proxy;
    while (*p != '\0') {
        const char *sep = p;
        while (*sep != '\0' && *sep != ',' && *sep != ';') {
            sep++;
        }
        char tok[128];
        if (himalaya_trim_token(p, sep, tok, sizeof(tok))) {
            if (strcmp(tok, "*") == 0) {
                return true;
            }
            if (sa->sa_family == AF_INET) {
                const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
                if (himalaya_cidr_match_v4(tok, ntohl(sin->sin_addr.s_addr))) {
                    return true;
                }
            } else if (sa->sa_family == AF_INET6) {
                const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
                if (himalaya_cidr_match_v6(tok, &sin6->sin6_addr)) {
                    return true;
                }
                uint32_t mapped_v4 = 0;
                if (himalaya_extract_v4(sa, &mapped_v4) && himalaya_cidr_match_v4(tok, mapped_v4)) {
                    return true;
                }
            }
        }
        p = (*sep == '\0') ? sep : (sep + 1);
    }
    return false;
}

static inline int himalaya_fill_proxy_sockaddr(
    const char *proxy_host,
    uint16_t proxy_port,
    struct sockaddr_storage *out_ss,
    socklen_t *out_len
) {
    memset(out_ss, 0, sizeof(*out_ss));
    const char *host = (proxy_host != NULL && proxy_host[0] != '\0') ? proxy_host : "127.0.0.1";

    struct in_addr v4;
    if (inet_pton(AF_INET, host, &v4) == 1) {
        struct sockaddr_in *sin = (struct sockaddr_in *)out_ss;
        sin->sin_len = (uint8_t)sizeof(*sin);
        sin->sin_family = AF_INET;
        sin->sin_port = htons(proxy_port);
        sin->sin_addr = v4;
        *out_len = (socklen_t)sizeof(*sin);
        return 0;
    }

    struct in6_addr v6;
    char clean[128];
    const char *hptr = host;
    if (host[0] == '[') {
        size_t len = strlen(host);
        if (len >= 3 && host[len - 1] == ']' && len - 2 < sizeof(clean)) {
            memcpy(clean, host + 1, len - 2);
            clean[len - 2] = '\0';
            hptr = clean;
        }
    }
    if (inet_pton(AF_INET6, hptr, &v6) == 1) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)out_ss;
        sin6->sin6_len = (uint8_t)sizeof(*sin6);
        sin6->sin6_family = AF_INET6;
        sin6->sin6_port = htons(proxy_port);
        sin6->sin6_addr = v6;
        *out_len = (socklen_t)sizeof(*sin6);
        return 0;
    }

    /* Fallback to 127.0.0.1 if host is "localhost" */
    if (strcasecmp(host, "localhost") == 0) {
        struct sockaddr_in *sin = (struct sockaddr_in *)out_ss;
        sin->sin_len = (uint8_t)sizeof(*sin);
        sin->sin_family = AF_INET;
        sin->sin_port = htons(proxy_port);
        sin->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        *out_len = (socklen_t)sizeof(*sin);
        return 0;
    }

    return -1;
}

static inline int himalaya_remaining_ms(int64_t deadline, int fallback_ms) {
    if (deadline < 0) {
        return fallback_ms;
    }
    int64_t rem = deadline - himalaya_monotonic_ms();
    if (rem <= 0) {
        return 0;
    }
    return (rem > 2147483647LL) ? 2147483647 : (int)rem;
}

static inline int himalaya_socks5_connect_on_fd(
    int fd,
    const struct sockaddr *dest,
    const char *fake_host,
    int timeout_ms
) {
    int64_t deadline = (timeout_ms >= 0) ? (himalaya_monotonic_ms() + (int64_t)timeout_ms) : -1;

    /* 1. Greeting: VER=5, NMETHODS=1, METHOD=NOAUTH(0) */
    uint8_t greet[3] = {0x05, 0x01, 0x00};
    int rem = himalaya_remaining_ms(deadline, timeout_ms);
    if (rem <= 0 && deadline >= 0) {
        errno = ETIMEDOUT;
        return -1;
    }
    if (himalaya_send_all(fd, greet, sizeof(greet), rem) != 0) {
        return -1;
    }

    uint8_t greet_rep[2] = {0, 0};
    rem = himalaya_remaining_ms(deadline, timeout_ms);
    if (rem <= 0 && deadline >= 0) {
        errno = ETIMEDOUT;
        return -1;
    }
    if (himalaya_recv_all(fd, greet_rep, sizeof(greet_rep), rem) != 0) {
        return -1;
    }
    if (greet_rep[0] != 0x05 || greet_rep[1] != 0x00) {
        errno = ECONNREFUSED;
        return -1;
    }

    /* 2. CONNECT request */
    uint8_t req[300];
    size_t req_len = 0;
    req[req_len++] = 0x05; /* VER */
    req[req_len++] = 0x01; /* CMD=CONNECT */
    req[req_len++] = 0x00; /* RSV */

    uint16_t port_net = 0;
    if (dest->sa_family == AF_INET) {
        port_net = ((const struct sockaddr_in *)dest)->sin_port;
    } else if (dest->sa_family == AF_INET6) {
        port_net = ((const struct sockaddr_in6 *)dest)->sin6_port;
    } else {
        errno = EAFNOSUPPORT;
        return -1;
    }

    if (fake_host != NULL && fake_host[0] != '\0') {
        size_t hlen = strlen(fake_host);
        if (hlen > 255) {
            errno = ENAMETOOLONG;
            return -1;
        }
        req[req_len++] = 0x03; /* DOMAINNAME */
        req[req_len++] = (uint8_t)hlen;
        memcpy(req + req_len, fake_host, hlen);
        req_len += hlen;
    } else if (dest->sa_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)dest;
        req[req_len++] = 0x01; /* IPv4 */
        memcpy(req + req_len, &sin->sin_addr.s_addr, 4);
        req_len += 4;
    } else if (dest->sa_family == AF_INET6 &&
               IN6_IS_ADDR_V4MAPPED(&((const struct sockaddr_in6 *)dest)->sin6_addr)) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)dest;
        req[req_len++] = 0x01; /* IPv4 unpacked from IPv4-mapped IPv6 */
        memcpy(req + req_len, &sin6->sin6_addr.s6_addr[12], 4);
        req_len += 4;
    } else {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)dest;
        req[req_len++] = 0x04; /* IPv6 */
        memcpy(req + req_len, &sin6->sin6_addr.s6_addr, 16);
        req_len += 16;
    }

    memcpy(req + req_len, &port_net, 2);
    req_len += 2;

    rem = himalaya_remaining_ms(deadline, timeout_ms);
    if (rem <= 0 && deadline >= 0) {
        errno = ETIMEDOUT;
        return -1;
    }
    if (himalaya_send_all(fd, req, req_len, rem) != 0) {
        return -1;
    }

    /* 3. Reply header */
    uint8_t rep_hdr[4] = {0};
    rem = himalaya_remaining_ms(deadline, timeout_ms);
    if (rem <= 0 && deadline >= 0) {
        errno = ETIMEDOUT;
        return -1;
    }
    if (himalaya_recv_all(fd, rep_hdr, sizeof(rep_hdr), rem) != 0) {
        return -1;
    }
    if (rep_hdr[0] != 0x05 || rep_hdr[1] != 0x00) {
        errno = ECONNREFUSED;
        return -1;
    }

    /* Consume BND.ADDR + BND.PORT */
    uint8_t discard[260];
    rem = himalaya_remaining_ms(deadline, timeout_ms);
    if (rem <= 0 && deadline >= 0) {
        errno = ETIMEDOUT;
        return -1;
    }
    if (rep_hdr[3] == 0x01) {
        if (himalaya_recv_all(fd, discard, 4 + 2, rem) != 0) {
            return -1;
        }
    } else if (rep_hdr[3] == 0x04) {
        if (himalaya_recv_all(fd, discard, 16 + 2, rem) != 0) {
            return -1;
        }
    } else if (rep_hdr[3] == 0x03) {
        uint8_t dlen = 0;
        if (himalaya_recv_all(fd, &dlen, 1, rem) != 0) {
            return -1;
        }
        rem = himalaya_remaining_ms(deadline, timeout_ms);
        if (rem <= 0 && deadline >= 0) {
            errno = ETIMEDOUT;
            return -1;
        }
        if (himalaya_recv_all(fd, discard, (size_t)dlen + 2, rem) != 0) {
            return -1;
        }
    } else {
        errno = EPROTO;
        return -1;
    }
    return 0;
}

static inline bool himalaya_extract_app_bundle_root(
    const char *exec_path,
    char *out,
    size_t out_cap
) {
    if (exec_path == NULL || out == NULL || out_cap == 0) {
        return false;
    }
    out[0] = '\0';
    const char *marker = strstr(exec_path, ".app/Contents/");
    if (marker == NULL || marker == exec_path || marker[-1] == '/') {
        return false;
    }
    size_t root_len = (size_t)(marker - exec_path) + 4u; /* include ".app" */
    if (root_len >= PATH_MAX || root_len >= out_cap) {
        return false;
    }
    char raw_root[PATH_MAX];
    memcpy(raw_root, exec_path, root_len);
    raw_root[root_len] = '\0';

    char resolved[PATH_MAX];
    const char *src = (realpath(raw_root, resolved) != NULL) ? resolved : raw_root;
    size_t slen = strlen(src);
    while (slen > 1u && src[slen - 1u] == '/') {
        slen--;
    }
    if (slen <= 1u || slen >= out_cap) {
        return false;
    }
    memcpy(out, src, slen);
    out[slen] = '\0';
    return true;
}

#endif /* HIMALAYA_PROXY_COMMON_H */
