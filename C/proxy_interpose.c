#include "proxy_common.h"

#include <crt_externs.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <paths.h>
#include <pthread.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stddef.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/un.h>

/*
 * libhimalaya_proxy.dylib
 * Mach-O __DATA,__interpose zero-TUN proxy & UDP/QUIC blocker for macOS 14+.
 */

#define FAKEIP_TABLE_SIZE 16384
#define FAKEIP_HOST_MAX 256
#define SYNTH_AI_SLOTS 8192
#define SOCKS5_CONNECT_TIMEOUT_MS 3000
#define SOCKS5_TIMEOUT_MS 5000

typedef struct {
    uint32_t ip_host_order;
    char host[FAKEIP_HOST_MAX];
} FakeIPEntry;

typedef struct {
    struct addrinfo ai;
    struct sockaddr_in sin;
    char canonname[FAKEIP_HOST_MAX];
    bool in_use;
} SynthAddrInfoSlot;

static pthread_mutex_t g_fakeip_mu = PTHREAD_MUTEX_INITIALIZER;
static FakeIPEntry g_fakeip_table[FAKEIP_TABLE_SIZE];
static uint32_t g_fakeip_cursor = 1;
static size_t g_fakeip_used = 0;

static pthread_mutex_t g_synth_mu = PTHREAD_MUTEX_INITIALIZER;
static SynthAddrInfoSlot g_synth_slots[SYNTH_AI_SLOTS];
static size_t g_synth_cursor = 0;

static _Thread_local int g_in_interpose = 0;
static _Thread_local int g_in_telemetry = 0;

/* ===================== Non-Blocking UDS Telemetry State ===================== */

static bool g_telem_enabled = false;
static struct sockaddr_un g_telem_addr;
static socklen_t g_telem_addr_len = 0;
static uint64_t g_telem_token = 0;
static char g_telem_proc_name[24] = "unknown";

static _Atomic uint64_t g_telem_backoff_until_ns = 0;
static _Atomic uint64_t g_telem_gcra_any_ns = 0;
static _Atomic uint64_t g_telem_gcra_udp_ns = 0;
static _Atomic uint64_t g_telem_gcra_err_ns = 0;
static _Atomic uint32_t g_telem_suppressed = 0;

/* GCRA token bucket parameters: 100 evt/s (burst 32), UDP blocked 10 evt/s (burst 4), Errors 50 evt/s (burst 24) */
#define TELEM_ANY_INTERVAL_NS     10000000ULL
#define TELEM_ANY_BURST_NS       320000000ULL
#define TELEM_UDP_INTERVAL_NS    100000000ULL
#define TELEM_UDP_BURST_NS       400000000ULL
#define TELEM_ERR_INTERVAL_NS     20000000ULL
#define TELEM_ERR_BURST_NS       480000000ULL
#define TELEM_BACKOFF_DISCONN_NS 3000000000ULL
#define TELEM_BACKOFF_ENOBUFS_NS  100000000ULL

/* ===================== Process Boundary Isolation State ===================== */

static char g_self_dylib_path[PATH_MAX];
static size_t g_self_dylib_path_len = 0;
static char g_self_dylib_raw_path[PATH_MAX];
static size_t g_self_dylib_raw_path_len = 0;
static char g_self_dylib_alias[PATH_MAX];
static size_t g_self_dylib_alias_len = 0;
static char g_env_dylib_path[PATH_MAX];
static size_t g_env_dylib_path_len = 0;
static char g_self_dylib_basename[256] = "libhimalaya_proxy.dylib";
static size_t g_self_dylib_basename_len = sizeof("libhimalaya_proxy.dylib") - 1u;

static char g_bundle_root[PATH_MAX];
static size_t g_bundle_root_len = 0;
static char g_allowed_target_bin[PATH_MAX];
static size_t g_allowed_target_bin_len = 0;

static const char kDyldInsertPrefix[] = "DYLD_INSERT_LIBRARIES=";
#define DYLD_INSERT_PREFIX_LEN (sizeof(kDyldInsertPrefix) - 1u)
static const char kTelemSockPrefix[] = HIMALAYA_ENV_TELEMETRY_SOCK "=";
#define TELEM_SOCK_PREFIX_LEN (sizeof(kTelemSockPrefix) - 1u)
static const char kTelemTokenPrefix[] = HIMALAYA_ENV_TELEMETRY_TOKEN "=";
#define TELEM_TOKEN_PREFIX_LEN (sizeof(kTelemTokenPrefix) - 1u)

static int himalaya_connect(int fd, const struct sockaddr *addr, socklen_t addrlen);

static size_t copy_str_bounded(char *dst, size_t dst_cap, const char *src) {
    if (dst == NULL || dst_cap == 0) {
        return 0;
    }
    if (src == NULL) {
        dst[0] = '\0';
        return 0;
    }
    size_t len = strlen(src);
    if (len >= dst_cap) {
        len = dst_cap - 1u;
    }
    memcpy(dst, src, len);
    dst[len] = '\0';
    return len;
}

/* UTF-8 safe bounded copy that never slices a multi-byte sequence in half */
static size_t copy_utf8_bounded(char *dst, size_t dst_cap, const char *src) {
    if (dst == NULL || dst_cap == 0) {
        return 0;
    }
    if (src == NULL) {
        dst[0] = '\0';
        return 0;
    }
    size_t len = strlen(src);
    if (len >= dst_cap) {
        len = dst_cap - 1u;
        while (len > 0 && (((unsigned char)src[len]) & 0xC0u) == 0x80u) {
            len--;
        }
    }
    memcpy(dst, src, len);
    dst[len] = '\0';
    return len;
}

static const char *path_basename_ptr(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return "";
    }
    const char *slash = strrchr(path, '/');
    if (slash != NULL && slash[1] != '\0') {
        return slash + 1;
    }
    return path;
}

static inline bool is_valid_inet_sockaddr(const struct sockaddr *sa, socklen_t len) {
    if (sa == NULL || len < (socklen_t)offsetof(struct sockaddr, sa_data)) {
        return false;
    }
    if (sa->sa_family == AF_INET) {
        return len >= (socklen_t)sizeof(struct sockaddr_in);
    }
    if (sa->sa_family == AF_INET6) {
        return len >= (socklen_t)sizeof(struct sockaddr_in6);
    }
    return false;
}

static inline bool telem_is_backed_off_now(void) {
    if (!g_telem_enabled) {
        return true;
    }
    uint64_t backoff_until = atomic_load_explicit(&g_telem_backoff_until_ns, memory_order_relaxed);
    if (backoff_until == 0) {
        return false;
    }
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < backoff_until;
}

static void format_sockaddr_ip(const struct sockaddr *sa, char *out, size_t cap) {
    if (out == NULL || cap == 0) {
        return;
    }
    out[0] = '\0';
    if (sa == NULL) {
        return;
    }
    uint32_t v4_h = 0;
    if (himalaya_extract_v4(sa, &v4_h)) {
        struct in_addr in4;
        in4.s_addr = htonl(v4_h);
        if (inet_ntop(AF_INET, &in4, out, (socklen_t)cap) != NULL) {
            return;
        }
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
        (void)inet_ntop(AF_INET6, &sin6->sin6_addr, out, (socklen_t)cap);
    }
}

static uint64_t telem_realtime_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0) {
        return 0;
    }
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static bool telem_gcra_allow(_Atomic uint64_t *tat_slot, uint64_t now_ns, uint64_t interval_ns, uint64_t burst_ns) {
    uint64_t tat = atomic_load_explicit(tat_slot, memory_order_relaxed);
    for (int attempt = 0; attempt < 8; attempt++) {
        uint64_t base = (now_ns > tat) ? now_ns : tat;
        if (base - now_ns > burst_ns) {
            return false;
        }
        uint64_t next_tat = base + interval_ns;
        if (atomic_compare_exchange_weak_explicit(
                tat_slot, &tat, next_tat, memory_order_relaxed, memory_order_relaxed)) {
            return true;
        }
    }
    return false;
}

static uint8_t telem_udp_phase_for_port(uint16_t port) {
    if (port == 53u) {
        return HIMALAYA_TELEM_PHASE_UDP_DNS53;
    }
    if (port == 443u) {
        return HIMALAYA_TELEM_PHASE_UDP_QUIC;
    }
    return HIMALAYA_TELEM_PHASE_UDP_OTHER;
}

/*
 * Pure C11, fork-safe, zero-malloc, zero-lock, errno-preserving telemetry emitter.
 * Uses transient non-blocking AF_UNIX SOCK_DGRAM (never holds a persistent FD).
 * When `touch_tls` is false (used by fork+exec* hooks), avoids `_Thread_local` access
 * so dyld's `tlv_get_addr` can NEVER call `calloc()` in a post-fork child process.
 */
static void himalaya_telem_emit_core(
    uint8_t kind,
    uint8_t phase,
    uint8_t flags,
    int32_t err_no,
    uint32_t latency_ms,
    uint32_t fake_ip_v4,
    uint16_t port,
    const char *target,
    const char *detail,
    bool touch_tls
) {
    if (!g_telem_enabled) {
        return;
    }
    if (touch_tls && g_in_telemetry > 0) {
        return;
    }

    int saved_errno = errno;
    if (touch_tls) {
        g_in_telemetry++;
        g_in_interpose++;
    }

    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t backoff_until = atomic_load_explicit(&g_telem_backoff_until_ns, memory_order_relaxed);
    if (backoff_until != 0 && now_ns < backoff_until) {
        atomic_fetch_add_explicit(&g_telem_suppressed, 1u, memory_order_relaxed);
        goto cleanup;
    }

    bool is_error = (kind == HIMALAYA_TELEM_KIND_TCP_ERROR || kind == HIMALAYA_TELEM_KIND_DNS_ERROR);
    if (is_error) {
        if (!telem_gcra_allow(&g_telem_gcra_err_ns, now_ns, TELEM_ERR_INTERVAL_NS, TELEM_ERR_BURST_NS)) {
            atomic_fetch_add_explicit(&g_telem_suppressed, 1u, memory_order_relaxed);
            goto cleanup;
        }
    } else {
        if (kind == HIMALAYA_TELEM_KIND_UDP_BLOCKED) {
            if (!telem_gcra_allow(&g_telem_gcra_udp_ns, now_ns, TELEM_UDP_INTERVAL_NS, TELEM_UDP_BURST_NS)) {
                atomic_fetch_add_explicit(&g_telem_suppressed, 1u, memory_order_relaxed);
                goto cleanup;
            }
        }
        if (!telem_gcra_allow(&g_telem_gcra_any_ns, now_ns, TELEM_ANY_INTERVAL_NS, TELEM_ANY_BURST_NS)) {
            atomic_fetch_add_explicit(&g_telem_suppressed, 1u, memory_order_relaxed);
            goto cleanup;
        }
    }

    uint32_t suppressed = atomic_exchange_explicit(&g_telem_suppressed, 0u, memory_order_relaxed);

    HimalayaTelemPacket pkt;
    memset(&pkt, 0, sizeof(pkt));
    pkt.magic = HIMALAYA_TELEM_MAGIC;
    pkt.version = HIMALAYA_TELEM_VERSION;
    pkt.kind = kind;
    pkt.phase = phase;
    pkt.flags = flags;
    pkt.token = g_telem_token;
    pkt.timestamp_ms = telem_realtime_ms();
    pkt.pid = (int32_t)getpid();
    pkt.err_no = err_no;
    pkt.latency_ms = latency_ms;
    pkt.suppressed_count = suppressed;
    pkt.fake_ip_v4 = fake_ip_v4;
    pkt.port = port;
    copy_utf8_bounded(pkt.proc_name, sizeof(pkt.proc_name), g_telem_proc_name);
    copy_utf8_bounded(pkt.target, sizeof(pkt.target), target);
    copy_utf8_bounded(pkt.detail, sizeof(pkt.detail), detail);

    int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (fd >= 0) {
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
        (void)fcntl(fd, F_SETFL, O_NONBLOCK);
        ssize_t sent = sendto(
            fd,
            &pkt,
            sizeof(pkt),
            0,
            (const struct sockaddr *)&g_telem_addr,
            g_telem_addr_len
        );
        if (sent < 0) {
            int send_err = errno;
            atomic_fetch_add_explicit(&g_telem_suppressed, suppressed + 1u, memory_order_relaxed);
            if (send_err == ENOENT || send_err == ECONNREFUSED || send_err == ENOTDIR ||
                send_err == EPERM || send_err == EACCES) {
                atomic_store_explicit(
                    &g_telem_backoff_until_ns,
                    now_ns + TELEM_BACKOFF_DISCONN_NS,
                    memory_order_relaxed
                );
            } else if (send_err == ENOBUFS || send_err == EAGAIN || send_err == EWOULDBLOCK) {
                atomic_store_explicit(
                    &g_telem_backoff_until_ns,
                    now_ns + TELEM_BACKOFF_ENOBUFS_NS,
                    memory_order_relaxed
                );
            }
        }
        (void)close(fd);
    } else {
        int sock_err = errno;
        atomic_fetch_add_explicit(&g_telem_suppressed, suppressed + 1u, memory_order_relaxed);
        uint64_t delay = (sock_err == EPERM || sock_err == EACCES)
            ? TELEM_BACKOFF_DISCONN_NS
            : TELEM_BACKOFF_ENOBUFS_NS;
        atomic_store_explicit(&g_telem_backoff_until_ns, now_ns + delay, memory_order_relaxed);
    }

cleanup:
    if (touch_tls) {
        g_in_interpose--;
        g_in_telemetry--;
    }
    errno = saved_errno;
}

static void himalaya_telem_emit(
    uint8_t kind,
    uint8_t phase,
    uint8_t flags,
    int32_t err_no,
    uint32_t latency_ms,
    uint32_t fake_ip_v4,
    uint16_t port,
    const char *target,
    const char *detail
) {
    himalaya_telem_emit_core(kind, phase, flags, err_no, latency_ms, fake_ip_v4, port, target, detail, true);
}

static void himalaya_telem_emit_fork_safe(
    uint8_t kind,
    const char *target,
    const char *detail
) {
    himalaya_telem_emit_core(kind, HIMALAYA_TELEM_PHASE_NONE, 0u, 0, 0u, 0u, 0u, target, detail, false);
}

static void telem_emit_udp_blocked(const struct sockaddr *resolved_dest, uint8_t flags) {
    if (telem_is_backed_off_now()) {
        if (g_telem_enabled) {
            atomic_fetch_add_explicit(&g_telem_suppressed, 1u, memory_order_relaxed);
        }
        return;
    }
    int saved_errno = errno;
    char ip_buf[64];
    format_sockaddr_ip(resolved_dest, ip_buf, sizeof(ip_buf));
    uint16_t port = himalaya_sockaddr_port(resolved_dest);
    himalaya_telem_emit(
        HIMALAYA_TELEM_KIND_UDP_BLOCKED,
        telem_udp_phase_for_port(port),
        flags,
        EACCES,
        0u,
        0u,
        port,
        ip_buf[0] != '\0' ? ip_buf : "udp",
        NULL
    );
    errno = saved_errno;
}

__attribute__((constructor))
static void himalaya_interpose_init(void) {
    int saved_errno = errno;

    /* 1. Cache self dylib canonical path & basename once at load time (zero dladdr/malloc in exec*) */
    const char *env_dylib = getenv(HIMALAYA_ENV_DYLIB_PATH);
    if (env_dylib != NULL && env_dylib[0] != '\0') {
        g_env_dylib_path_len = copy_str_bounded(g_env_dylib_path, sizeof(g_env_dylib_path), env_dylib);
    }

    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr((const void *)himalaya_connect, &info) != 0 &&
        info.dli_fname != NULL && info.dli_fname[0] != '\0') {
        g_self_dylib_raw_path_len = copy_str_bounded(
            g_self_dylib_raw_path, sizeof(g_self_dylib_raw_path), info.dli_fname
        );
        char resolved[PATH_MAX];
        if (realpath(info.dli_fname, resolved) != NULL) {
            g_self_dylib_path_len = copy_str_bounded(
                g_self_dylib_path, sizeof(g_self_dylib_path), resolved
            );
        } else {
            g_self_dylib_path_len = copy_str_bounded(
                g_self_dylib_path, sizeof(g_self_dylib_path), info.dli_fname
            );
        }
    } else if (g_env_dylib_path[0] != '\0') {
        char resolved[PATH_MAX];
        if (realpath(g_env_dylib_path, resolved) != NULL) {
            g_self_dylib_path_len = copy_str_bounded(
                g_self_dylib_path, sizeof(g_self_dylib_path), resolved
            );
        } else {
            g_self_dylib_path_len = copy_str_bounded(
                g_self_dylib_path, sizeof(g_self_dylib_path), g_env_dylib_path
            );
        }
    }

    if (g_self_dylib_path[0] != '\0') {
        const char *slash = strrchr(g_self_dylib_path, '/');
        const char *base = (slash != NULL) ? (slash + 1) : g_self_dylib_path;
        if (base[0] != '\0') {
            g_self_dylib_basename_len = copy_str_bounded(
                g_self_dylib_basename, sizeof(g_self_dylib_basename), base
            );
        }

        const char *init_dyld = getenv("DYLD_INSERT_LIBRARIES");
        if (init_dyld != NULL && init_dyld[0] != '\0') {
            const char *p = init_dyld;
            while (*p != '\0') {
                const char *colon = strchr(p, ':');
                size_t tok_len = (colon != NULL) ? (size_t)(colon - p) : strlen(p);
                if (tok_len > 0 && tok_len < PATH_MAX) {
                    char tok_buf[PATH_MAX];
                    memcpy(tok_buf, p, tok_len);
                    tok_buf[tok_len] = '\0';
                    char resolved[PATH_MAX];
                    if (realpath(tok_buf, resolved) != NULL &&
                        strcmp(resolved, g_self_dylib_path) == 0 &&
                        strcmp(tok_buf, g_self_dylib_path) != 0 &&
                        (g_self_dylib_raw_path_len == 0 || strcmp(tok_buf, g_self_dylib_raw_path) != 0)) {
                        g_self_dylib_alias_len = copy_str_bounded(
                            g_self_dylib_alias, sizeof(g_self_dylib_alias), tok_buf
                        );
                        break;
                    }
                }
                if (colon == NULL) {
                    break;
                }
                p = colon + 1;
            }
        }
    }

    /* 2. Cache allowed .app bundle root (canonicalized via realpath) */
    const char *env_root = getenv(HIMALAYA_ENV_APP_BUNDLE_ROOT);
    if (env_root != NULL && env_root[0] != '\0') {
        char resolved[PATH_MAX];
        const char *src = (realpath(env_root, resolved) != NULL) ? resolved : env_root;
        size_t len = copy_str_bounded(g_bundle_root, sizeof(g_bundle_root), src);
        while (len > 1u && g_bundle_root[len - 1u] == '/') {
            g_bundle_root[--len] = '\0';
        }
        if (len <= 1u) {
            g_bundle_root[0] = '\0';
            g_bundle_root_len = 0;
        } else {
            g_bundle_root_len = len;
        }
    } else {
        char exec_buf[4096];
        uint32_t exec_sz = (uint32_t)sizeof(exec_buf);
        if (_NSGetExecutablePath(exec_buf, &exec_sz) == 0) {
            char real_exec[PATH_MAX];
            const char *src_exec = (realpath(exec_buf, real_exec) != NULL) ? real_exec : exec_buf;
            if (himalaya_extract_app_bundle_root(src_exec, g_bundle_root, sizeof(g_bundle_root))) {
                g_bundle_root_len = strlen(g_bundle_root);
            }
        }
    }

    /* 3. Loose-binary launcher compatibility: ONLY when outside any .app bundle */
    if (g_bundle_root_len == 0) {
        const char *env_target = getenv(HIMALAYA_ENV_TARGET_BIN);
        if (env_target != NULL && env_target[0] != '\0') {
            char resolved[PATH_MAX];
            const char *src = (realpath(env_target, resolved) != NULL) ? resolved : env_target;
            g_allowed_target_bin_len = copy_str_bounded(
                g_allowed_target_bin, sizeof(g_allowed_target_bin), src
            );
        }
    }

    /* 4. Cache process name & non-blocking AF_UNIX telemetry endpoint once at load time */
    const char *prog = getprogname();
    if (prog != NULL && prog[0] != '\0') {
        copy_utf8_bounded(g_telem_proc_name, sizeof(g_telem_proc_name), prog);
    } else {
        char exec_buf[4096];
        uint32_t exec_sz = (uint32_t)sizeof(exec_buf);
        if (_NSGetExecutablePath(exec_buf, &exec_sz) == 0) {
            copy_utf8_bounded(g_telem_proc_name, sizeof(g_telem_proc_name), path_basename_ptr(exec_buf));
        }
    }

    const char *telem_sock = getenv(HIMALAYA_ENV_TELEMETRY_SOCK);
    if (telem_sock != NULL && telem_sock[0] != '\0') {
        size_t slen = strlen(telem_sock);
        if (slen < sizeof(g_telem_addr.sun_path)) {
            memset(&g_telem_addr, 0, sizeof(g_telem_addr));
            g_telem_addr.sun_family = AF_UNIX;
            memcpy(g_telem_addr.sun_path, telem_sock, slen + 1u);
            g_telem_addr.sun_len = (unsigned char)sizeof(g_telem_addr);
            g_telem_addr_len = (socklen_t)sizeof(g_telem_addr);

            const char *tok_str = getenv(HIMALAYA_ENV_TELEMETRY_TOKEN);
            if (tok_str != NULL && tok_str[0] != '\0') {
                char *end = NULL;
                unsigned long long parsed = strtoull(tok_str, &end, 16);
                if (end != tok_str && end != NULL && *end == '\0') {
                    g_telem_token = (uint64_t)parsed;
                }
            }
            g_telem_enabled = true;
        }
    }

    errno = saved_errno;
}

static bool is_macho_fd(int fd) {
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        return false;
    }
    uint8_t hdr[4];
    size_t got = 0;
    while (got < sizeof(hdr)) {
        ssize_t n = read(fd, hdr + got, sizeof(hdr) - got);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        got += (size_t)n;
    }
    uint32_t magic = 0;
    memcpy(&magic, hdr, sizeof(magic));
    return magic == 0xFEEDFACEu ||
           magic == 0xCEFAEDFEu ||
           magic == 0xFEEDFACFu ||
           magic == 0xCFFAEDFEu ||
           magic == 0xCAFEBABEu ||
           magic == 0xBEBAFECAu ||
           magic == 0xCAFEBABFu ||
           magic == 0xBFBAFECAu;
}

static bool is_within_bundle_root(const char *resolved_path) {
    if (resolved_path == NULL || resolved_path[0] == '\0') {
        return false;
    }
    if (g_bundle_root_len > 1u) {
        return strncmp(resolved_path, g_bundle_root, g_bundle_root_len) == 0 &&
               resolved_path[g_bundle_root_len] == '/';
    }
    if (g_allowed_target_bin_len > 0 && strcmp(resolved_path, g_allowed_target_bin) == 0) {
        return true;
    }
    return false;
}

/*
 * Pure Darwin syscall, fork-safe, zero-malloc boundary check.
 * Preserves libhimalaya_proxy.dylib ONLY for Mach-O binaries strictly inside g_bundle_root.
 * Excludes all out-of-bundle binaries and all #! scripts (including in-bundle scripts).
 */
static bool should_preserve_dylib(const char *candidate_path) {
    int saved_errno = errno;
    bool preserve = false;

    if (candidate_path != NULL && candidate_path[0] != '\0') {
        int fd = -1;
        do {
            fd = open(candidate_path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        } while (fd < 0 && errno == EINTR);
        if (fd >= 0) {
            char resolved[PATH_MAX];
            if (fcntl(fd, F_GETPATH, resolved) == 0 &&
                is_within_bundle_root(resolved) &&
                is_macho_fd(fd)) {
                preserve = true;
            }
            (void)close(fd);
        }
    }

    errno = saved_errno;
    return preserve;
}

static const char *find_env_value(char *const *envp, const char *key, size_t key_len) {
    if (envp == NULL) {
        return NULL;
    }
    for (size_t i = 0; envp[i] != NULL; i++) {
        const char *entry = envp[i];
        if (strncmp(entry, key, key_len) == 0 && entry[key_len] == '=') {
            return entry + key_len + 1u;
        }
    }
    return NULL;
}

static bool is_executable_regular_file(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) {
        return false;
    }
    return faccessat(AT_FDCWD, path, X_OK, AT_EACCESS) == 0;
}

static bool resolve_executable_in_path(
    const char *file,
    const char *search_path,
    bool use_env_path,
    char *out_path,
    size_t out_cap
) {
    if (file == NULL || file[0] == '\0' || out_path == NULL || out_cap == 0) {
        return false;
    }
    out_path[0] = '\0';

    if (strchr(file, '/') != NULL) {
        size_t flen = strlen(file);
        if (flen >= out_cap) {
            return false;
        }
        memcpy(out_path, file, flen + 1u);
        return true;
    }

    const char *path_list = search_path;
    if (use_env_path) {
        char ***env_ptr = _NSGetEnviron();
        char *const *cur_env = (env_ptr != NULL) ? (char *const *)(*env_ptr) : NULL;
        path_list = find_env_value(cur_env, "PATH", 4u);
        if (path_list == NULL) {
            path_list = _PATH_DEFPATH;
        }
    } else if (path_list == NULL) {
        return false;
    }

    size_t file_len = strlen(file);
    const char *p = path_list;
    for (;;) {
        const char *colon = strchr(p, ':');
        size_t dir_len = (colon != NULL) ? (size_t)(colon - p) : strlen(p);

        char cand[PATH_MAX];
        size_t pos = 0;
        bool ok_len = true;
        if (dir_len == 0) {
            if (file_len + 2u >= sizeof(cand)) {
                ok_len = false;
            } else {
                cand[0] = '.';
                cand[1] = '/';
                memcpy(cand + 2u, file, file_len);
                pos = file_len + 2u;
                cand[pos] = '\0';
            }
        } else {
            bool need_slash = (p[dir_len - 1u] != '/');
            size_t total = dir_len + (need_slash ? 1u : 0u) + file_len;
            if (total >= sizeof(cand)) {
                ok_len = false;
            } else {
                memcpy(cand, p, dir_len);
                pos = dir_len;
                if (need_slash) {
                    cand[pos++] = '/';
                }
                memcpy(cand + pos, file, file_len);
                pos += file_len;
                cand[pos] = '\0';
            }
        }

        if (ok_len && pos < out_cap && is_executable_regular_file(cand)) {
            memcpy(out_path, cand, pos + 1u);
            return true;
        }

        if (colon == NULL) {
            break;
        }
        p = colon + 1;
    }
    return false;
}

static bool is_self_dylib_token(const char *tok, size_t len) {
    if (len == 0) {
        return false;
    }
    if (g_self_dylib_path_len == len && len > 0 &&
        memcmp(tok, g_self_dylib_path, len) == 0) {
        return true;
    }
    if (g_self_dylib_raw_path_len == len && len > 0 &&
        memcmp(tok, g_self_dylib_raw_path, len) == 0) {
        return true;
    }
    if (g_self_dylib_alias_len == len && len > 0 &&
        memcmp(tok, g_self_dylib_alias, len) == 0) {
        return true;
    }
    if (g_env_dylib_path_len == len && len > 0 &&
        memcmp(tok, g_env_dylib_path, len) == 0) {
        return true;
    }
    const char *base = tok + len;
    while (base > tok && base[-1] != '/') {
        base--;
    }
    size_t base_len = (size_t)((tok + len) - base);
    static const char kDefaultName[] = "libhimalaya_proxy.dylib";
    if (base_len == sizeof(kDefaultName) - 1u &&
        memcmp(base, kDefaultName, base_len) == 0) {
        return true;
    }
    if (g_self_dylib_basename_len == base_len && base_len > 0 &&
        memcmp(base, g_self_dylib_basename, base_len) == 0) {
        return true;
    }
    return false;
}

/*
 * Strip self dylib entries from `val` (after "DYLD_INSERT_LIBRARIES=").
 * Returns:
 *   0 -> no self dylib entry present (keep original entry untouched)
 *   1 -> self dylib stripped; remaining entries written as "DYLD_INSERT_LIBRARIES=<rest>" into out_entry
 *   2 -> self dylib stripped and no entries remain (omit DYLD_INSERT_LIBRARIES completely)
 */
static int strip_self_from_dyld_value(
    const char *val,
    char *out_entry,
    size_t out_cap,
    size_t *out_written_len
) {
    bool removed_any = false;
    bool has_remaining = false;
    size_t pos = 0;
    bool overflowed = false;

    if (out_cap > DYLD_INSERT_PREFIX_LEN) {
        memcpy(out_entry, kDyldInsertPrefix, DYLD_INSERT_PREFIX_LEN);
        pos = DYLD_INSERT_PREFIX_LEN;
    } else {
        overflowed = true;
    }

    const char *p = val;
    while (*p != '\0') {
        const char *colon = strchr(p, ':');
        size_t tok_len = (colon != NULL) ? (size_t)(colon - p) : strlen(p);

        if (tok_len > 0) {
            if (is_self_dylib_token(p, tok_len)) {
                removed_any = true;
            } else {
                size_t need = (has_remaining ? 1u : 0u) + tok_len;
                if (!overflowed && pos + need < out_cap) {
                    if (has_remaining) {
                        out_entry[pos++] = ':';
                    }
                    memcpy(out_entry + pos, p, tok_len);
                    pos += tok_len;
                    has_remaining = true;
                } else {
                    overflowed = true;
                }
            }
        }

        if (colon == NULL) {
            break;
        }
        p = colon + 1;
    }

    if (!removed_any) {
        return 0;
    }
    if (!has_remaining || overflowed) {
        return 2;
    }
    out_entry[pos] = '\0';
    if (out_written_len != NULL) {
        *out_written_len = pos + 1u;
    }
    return 1;
}

static size_t count_env_and_check_dyld(char *const *envp, bool *has_strip_target_out) {
    bool has_target = false;
    size_t count = 0;
    if (envp != NULL) {
        while (envp[count] != NULL) {
            if (!has_target &&
                (strncmp(envp[count], kDyldInsertPrefix, DYLD_INSERT_PREFIX_LEN) == 0 ||
                 strncmp(envp[count], kTelemSockPrefix, TELEM_SOCK_PREFIX_LEN) == 0 ||
                 strncmp(envp[count], kTelemTokenPrefix, TELEM_TOKEN_PREFIX_LEN) == 0)) {
                has_target = true;
            }
            count++;
        }
    }
    if (has_strip_target_out != NULL) {
        *has_strip_target_out = has_target;
    }
    return count;
}

static bool filter_env_array(
    char *const *src_env,
    char **dst_env,
    size_t dst_cap,
    char *dyld_buf,
    size_t dyld_buf_cap,
    bool *truncated_out,
    bool *dyld_stripped_out
) {
    if (truncated_out != NULL) {
        *truncated_out = false;
    }
    if (dyld_stripped_out != NULL) {
        *dyld_stripped_out = false;
    }
    if (src_env == NULL || dst_env == NULL || dst_cap == 0) {
        return false;
    }
    bool modified = false;
    bool dyld_stripped = false;
    bool truncated = false;
    size_t out_idx = 0;
    size_t dyld_off = 0;

    for (size_t i = 0; src_env[i] != NULL; i++) {
        char *entry = src_env[i];
        if (strncmp(entry, kTelemSockPrefix, TELEM_SOCK_PREFIX_LEN) == 0 ||
            strncmp(entry, kTelemTokenPrefix, TELEM_TOKEN_PREFIX_LEN) == 0) {
            modified = true;
            continue;
        }
        if (strncmp(entry, kDyldInsertPrefix, DYLD_INSERT_PREFIX_LEN) == 0) {
            size_t written = 0;
            int status = strip_self_from_dyld_value(
                entry + DYLD_INSERT_PREFIX_LEN,
                dyld_buf + dyld_off,
                (dyld_off < dyld_buf_cap) ? (dyld_buf_cap - dyld_off) : 0u,
                &written
            );
            if (status == 2) {
                modified = true;
                dyld_stripped = true;
                continue;
            }
            if (status == 1) {
                modified = true;
                dyld_stripped = true;
                if (out_idx + 1u < dst_cap) {
                    dst_env[out_idx++] = dyld_buf + dyld_off;
                } else {
                    truncated = true;
                }
                dyld_off += written;
                continue;
            }
        }
        if (out_idx + 1u < dst_cap) {
            dst_env[out_idx++] = entry;
        } else {
            truncated = true;
        }
    }
    dst_env[out_idx] = NULL;
    if (truncated_out != NULL) {
        *truncated_out = truncated;
    }
    if (dyld_stripped_out != NULL) {
        *dyld_stripped_out = dyld_stripped;
    }
    return modified;
}

static __attribute__((noinline)) int execve_sh_fallback_slow(
    const char *path,
    char *const argv[],
    char *const envp[]
) {
    size_t argc = 0;
    if (argv != NULL) {
        while (argv[argc] != NULL && argc < 1020u) {
            argc++;
        }
    }
    char *sh_argv[1024];
    size_t idx = 0;
    sh_argv[idx++] = (char *)"/bin/sh";
    sh_argv[idx++] = (char *)path;
    for (size_t i = 1u; i < argc && idx + 1u < 1024u; i++) {
        sh_argv[idx++] = argv[i];
    }
    sh_argv[idx] = NULL;
    return execve("/bin/sh", sh_argv, envp);
}

static int execve_with_sh_fallback(const char *path, char *const argv[], char *const envp[]) {
    int rc = execve(path, argv, envp);
    if (rc < 0 && errno == ENOEXEC) {
        return execve_sh_fallback_slow(path, argv, envp);
    }
    return rc;
}

static __attribute__((noinline)) int execve_filtered_slow(
    const char *path,
    char *const argv[],
    char *const src_env[],
    bool use_sh_fallback,
    bool *executed_out
) {
    char *stack_env[2048];
    char dyld_buf[8192];
    bool truncated = false;
    bool dyld_stripped = false;
    bool modified = filter_env_array(
        src_env,
        stack_env,
        sizeof(stack_env) / sizeof(stack_env[0]),
        dyld_buf,
        sizeof(dyld_buf),
        &truncated,
        &dyld_stripped
    );
    if (!modified) {
        if (executed_out != NULL) {
            *executed_out = false;
        }
        return 0;
    }
    if (executed_out != NULL) {
        *executed_out = true;
    }
    if (truncated) {
        errno = E2BIG;
        return -1;
    }
    if (dyld_stripped) {
        himalaya_telem_emit_fork_safe(
            HIMALAYA_TELEM_KIND_EXEC_STRIPPED,
            path_basename_ptr(path),
            path
        );
    }
    if (use_sh_fallback) {
        return execve_with_sh_fallback(path, argv, stack_env);
    }
    return execve(path, argv, stack_env);
}

static bool normalize_fqdn(const char *hostname, char *out, size_t cap) {
    if (hostname == NULL || out == NULL || cap < 2) {
        return false;
    }
    size_t len = strlen(hostname);
    if (len >= cap) {
        len = cap - 1;
    }
    memcpy(out, hostname, len);
    out[len] = '\0';
    while (len > 0 && out[len - 1] == '.') {
        out[--len] = '\0';
    }
    return len > 0;
}

static uint32_t fakeip_alloc_or_lookup(
    const char *hostname,
    char *out_norm,
    size_t out_norm_cap,
    bool *wrapped_out
) {
    if (wrapped_out != NULL) {
        *wrapped_out = false;
    }
    char norm[FAKEIP_HOST_MAX];
    if (!normalize_fqdn(hostname, norm, sizeof(norm))) {
        return 0;
    }
    if (out_norm != NULL && out_norm_cap > 0) {
        size_t nlen = strlen(norm);
        if (nlen >= out_norm_cap) {
            nlen = out_norm_cap - 1;
        }
        memcpy(out_norm, norm, nlen);
        out_norm[nlen] = '\0';
    }

    pthread_mutex_lock(&g_fakeip_mu);
    for (size_t i = 0; i < g_fakeip_used; i++) {
        if (g_fakeip_table[i].ip_host_order != 0 &&
            strcasecmp(g_fakeip_table[i].host, norm) == 0) {
            uint32_t existing = g_fakeip_table[i].ip_host_order;
            pthread_mutex_unlock(&g_fakeip_mu);
            return existing;
        }
    }

    uint32_t slot = (g_fakeip_cursor - 1u) % FAKEIP_TABLE_SIZE;
    bool wrapped = (g_fakeip_used == FAKEIP_TABLE_SIZE && g_fakeip_table[slot].ip_host_order != 0);
    uint32_t ip = HIMALAYA_FAKEIP_BASE + 1u + slot;
    g_fakeip_cursor++;
    if (g_fakeip_cursor > FAKEIP_TABLE_SIZE) {
        g_fakeip_cursor = 1;
    }
    if ((size_t)slot + 1u > g_fakeip_used) {
        g_fakeip_used = (size_t)slot + 1u;
    }

    g_fakeip_table[slot].ip_host_order = ip;
    size_t len = strlen(norm);
    memcpy(g_fakeip_table[slot].host, norm, len + 1);

    pthread_mutex_unlock(&g_fakeip_mu);
    if (wrapped_out != NULL) {
        *wrapped_out = wrapped;
    }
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

static SynthAddrInfoSlot *synth_slot_alloc(void) {
    pthread_mutex_lock(&g_synth_mu);
    for (size_t i = 0; i < SYNTH_AI_SLOTS; i++) {
        size_t idx = (g_synth_cursor + i) % SYNTH_AI_SLOTS;
        if (!g_synth_slots[idx].in_use) {
            memset(&g_synth_slots[idx], 0, sizeof(SynthAddrInfoSlot));
            g_synth_slots[idx].in_use = true;
            g_synth_cursor = (idx + 1u) % SYNTH_AI_SLOTS;
            pthread_mutex_unlock(&g_synth_mu);
            return &g_synth_slots[idx];
        }
    }
    pthread_mutex_unlock(&g_synth_mu);
    return NULL;
}

static bool synth_slot_free(struct addrinfo *ai) {
    uintptr_t p = (uintptr_t)ai;
    uintptr_t base = (uintptr_t)&g_synth_slots[0];
    uintptr_t end = (uintptr_t)&g_synth_slots[SYNTH_AI_SLOTS];
    if (p < base || p >= end) {
        return false;
    }
    if (((p - base) % sizeof(SynthAddrInfoSlot)) != 0) {
        return false;
    }
    size_t idx = (p - base) / sizeof(SynthAddrInfoSlot);
    pthread_mutex_lock(&g_synth_mu);
    g_synth_slots[idx].in_use = false;
    pthread_mutex_unlock(&g_synth_mu);
    return true;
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

static bool should_block_udp_dest(
    int fd,
    const struct sockaddr *dest,
    socklen_t dest_len,
    struct sockaddr_storage *resolved_out
) {
    if (dest != NULL && !is_valid_inet_sockaddr(dest, dest_len)) {
        return false;
    }
    if (!himalaya_env_flag_enabled(HIMALAYA_ENV_BLOCK_UDP)) {
        return false;
    }
    if (!is_dgram_socket(fd)) {
        return false;
    }

    struct sockaddr_storage peer;
    socklen_t peer_len = (socklen_t)sizeof(peer);
    const struct sockaddr *target = dest;
    socklen_t target_len = dest_len;
    if (target == NULL) {
        if (getpeername(fd, (struct sockaddr *)&peer, &peer_len) == 0 &&
            is_valid_inet_sockaddr((const struct sockaddr *)&peer, peer_len)) {
            target = (const struct sockaddr *)&peer;
            target_len = peer_len;
        } else {
            return false;
        }
    }

    if (himalaya_is_loopback_addr(target)) {
        return false;
    }
    /* Always block non-loopback UDP DNS (port 53), even when destination is in NO_PROXY (e.g., LAN gateway) */
    bool blocked = false;
    if (himalaya_sockaddr_port(target) == 53u) {
        blocked = true;
    } else {
        const char *no_proxy = getenv(HIMALAYA_ENV_NO_PROXY);
        if (!himalaya_no_proxy_match_addr(no_proxy, target)) {
            blocked = true;
        }
    }
    if (blocked && resolved_out != NULL) {
        memset(resolved_out, 0, sizeof(*resolved_out));
        size_t copy_sz = (size_t)target_len;
        if (copy_sz > sizeof(*resolved_out)) {
            copy_sz = sizeof(*resolved_out);
        }
        memcpy(resolved_out, target, copy_sz);
    }
    return blocked;
}

static bool is_proxy_self_addr(
    const struct sockaddr *addr,
    const struct sockaddr *proxy_sa,
    uint16_t proxy_port
) {
    if (himalaya_sockaddr_same_endpoint(addr, proxy_sa)) {
        return true;
    }
    uint16_t dest_port = himalaya_sockaddr_port(addr);
    if (dest_port == 0 || !himalaya_sockaddr_same_ip(addr, proxy_sa)) {
        return false;
    }
    uint16_t http_port = himalaya_parse_port(getenv(HIMALAYA_ENV_HTTP_PORT));
    if (http_port > 0 && http_port != proxy_port && dest_port == http_port) {
        return true;
    }
    uint16_t https_port = himalaya_parse_port(getenv(HIMALAYA_ENV_HTTPS_PORT));
    if (https_port > 0 && https_port != proxy_port && dest_port == https_port) {
        return true;
    }
    return false;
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

static int himalaya_connect_internal(
    int fd,
    const struct sockaddr *addr,
    socklen_t addrlen,
    uint8_t extra_flags
) {
    if (g_in_interpose > 0 || !is_valid_inet_sockaddr(addr, addrlen)) {
        return connect(fd, addr, addrlen);
    }

    g_in_interpose++;

    int socktype = 0;
    socklen_t st_len = (socklen_t)sizeof(socktype);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &socktype, &st_len) != 0) {
        g_in_interpose--;
        return connect(fd, addr, addrlen);
    }

    /* Block external UDP/QUIC and non-loopback UDP DNS when requested */
    if (socktype == SOCK_DGRAM) {
        struct sockaddr_storage blocked_sa;
        if (should_block_udp_dest(fd, addr, addrlen, &blocked_sa)) {
            telem_emit_udp_blocked((const struct sockaddr *)&blocked_sa, extra_flags);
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

    struct sockaddr_storage proxy_ss;
    socklen_t proxy_len = 0;
    const char *proxy_host = getenv(HIMALAYA_ENV_PROXY_HOST);
    bool proxy_resolved = (himalaya_fill_proxy_sockaddr(proxy_host, proxy_port, &proxy_ss, &proxy_len) == 0);

    /* Exempt connections targeting the proxy itself (prevents Tailscale/LAN self-loop deadlock) */
    if (proxy_resolved && is_proxy_self_addr(addr, (const struct sockaddr *)&proxy_ss, proxy_port)) {
        int rc = connect(fd, addr, addrlen);
        g_in_interpose--;
        return rc;
    }

    /* Check FakeIP mapping (unpacking IPv4-mapped IPv6 ::ffff:198.18.x.x as well) */
    char fake_host[FAKEIP_HOST_MAX];
    const char *domain_ptr = NULL;
    uint32_t target_v4 = 0;
    uint32_t fake_ip_for_telem = 0;
    uint8_t telem_flags = extra_flags;
    if (himalaya_extract_v4(addr, &target_v4)) {
        if (fakeip_reverse_lookup(target_v4, fake_host, sizeof(fake_host))) {
            domain_ptr = fake_host;
            fake_ip_for_telem = target_v4;
            telem_flags |= HIMALAYA_TELEM_FLAG_HAS_FAKEIP;
        }
    }

    uint16_t dest_port = himalaya_sockaddr_port(addr);
    char dest_ip_buf[64];
    dest_ip_buf[0] = '\0';
    if (domain_ptr == NULL && !telem_is_backed_off_now()) {
        format_sockaddr_ip(addr, dest_ip_buf, sizeof(dest_ip_buf));
    }
    const char *telem_target = (domain_ptr != NULL) ? domain_ptr : dest_ip_buf;

    const char *no_proxy = getenv(HIMALAYA_ENV_NO_PROXY);
    if (domain_ptr == NULL && himalaya_no_proxy_match_addr(no_proxy, addr)) {
        int rc = connect(fd, addr, addrlen);
        int conn_errno = errno;
        int reported_err = (rc == 0 || conn_errno == EINPROGRESS) ? 0 : conn_errno;
        himalaya_telem_emit(
            HIMALAYA_TELEM_KIND_TCP_DIRECT,
            HIMALAYA_TELEM_PHASE_NO_PROXY,
            telem_flags,
            reported_err,
            0u,
            0u,
            dest_port,
            telem_target,
            NULL
        );
        g_in_interpose--;
        errno = conn_errno;
        return rc;
    }

    if (!proxy_resolved) {
        himalaya_telem_emit(
            HIMALAYA_TELEM_KIND_TCP_ERROR,
            HIMALAYA_TELEM_PHASE_PROXY_RESOLVE,
            telem_flags,
            ECONNREFUSED,
            0u,
            fake_ip_for_telem,
            dest_port,
            telem_target,
            proxy_host
        );
        g_in_interpose--;
        errno = ECONNREFUSED;
        return -1;
    }

    int64_t start_ms = g_telem_enabled ? himalaya_monotonic_ms() : 0;

    int orig_fl = fcntl(fd, F_GETFL, 0);
    int orig_fd_flags = fcntl(fd, F_GETFD, 0);

    /*
     * Prefer connecting directly on the caller's original fd to preserve XNU kqueue knotes
     * and socket options (Go netpoll / libuv). When caller fd is AF_INET6 and proxy is AF_INET,
     * enable dual-stack (IPV6_V6ONLY=0) and connect to ::ffff:<proxy_v4>:proxy_port without dup2.
     */
    struct sockaddr_storage connect_ss;
    socklen_t connect_len = proxy_len;
    memcpy(&connect_ss, &proxy_ss, sizeof(proxy_ss));

    int proxy_fd = fd;
    bool swapped_family = false;
    if (addr->sa_family == AF_INET6 && proxy_ss.ss_family == AF_INET) {
        int zero = 0;
        if (setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, (socklen_t)sizeof(zero)) == 0) {
            struct sockaddr_in6 *mapped = (struct sockaddr_in6 *)&connect_ss;
            memset(mapped, 0, sizeof(*mapped));
            mapped->sin6_len = (uint8_t)sizeof(*mapped);
            mapped->sin6_family = AF_INET6;
            mapped->sin6_port = ((const struct sockaddr_in *)&proxy_ss)->sin_port;
            mapped->sin6_addr.s6_addr[10] = 0xFF;
            mapped->sin6_addr.s6_addr[11] = 0xFF;
            memcpy(
                &mapped->sin6_addr.s6_addr[12],
                &((const struct sockaddr_in *)&proxy_ss)->sin_addr.s_addr,
                4
            );
            connect_len = (socklen_t)sizeof(*mapped);
        } else {
            proxy_fd = socket(proxy_ss.ss_family, SOCK_STREAM, 0);
            if (proxy_fd < 0) {
                himalaya_telem_emit(
                    HIMALAYA_TELEM_KIND_TCP_ERROR,
                    HIMALAYA_TELEM_PHASE_FD_SWAP,
                    telem_flags,
                    ECONNREFUSED,
                    0u,
                    fake_ip_for_telem,
                    dest_port,
                    telem_target,
                    "socket_v6_fallback"
                );
                g_in_interpose--;
                errno = ECONNREFUSED;
                return -1;
            }
            swapped_family = true;
        }
    } else if (addr->sa_family != proxy_ss.ss_family) {
        proxy_fd = socket(proxy_ss.ss_family, SOCK_STREAM, 0);
        if (proxy_fd < 0) {
            himalaya_telem_emit(
                HIMALAYA_TELEM_KIND_TCP_ERROR,
                HIMALAYA_TELEM_PHASE_FD_SWAP,
                telem_flags,
                ECONNREFUSED,
                0u,
                fake_ip_for_telem,
                dest_port,
                telem_target,
                "socket_family_swap"
            );
            g_in_interpose--;
            errno = ECONNREFUSED;
            return -1;
        }
        swapped_family = true;
    }

    himalaya_set_nosigpipe(proxy_fd);

    /* Ensure O_NONBLOCK is enabled during proxy connect & bounded SOCKS5 handshake */
    bool changed_orig_fl = false;
    if (swapped_family) {
        int p_fl = fcntl(proxy_fd, F_GETFL, 0);
        if (p_fl >= 0 && (p_fl & O_NONBLOCK) == 0) {
            (void)fcntl(proxy_fd, F_SETFL, p_fl | O_NONBLOCK);
        }
    } else if (orig_fl >= 0 && (orig_fl & O_NONBLOCK) == 0) {
        if (fcntl(fd, F_SETFL, orig_fl | O_NONBLOCK) == 0) {
            changed_orig_fl = true;
        }
    }

    int rc = connect(proxy_fd, (const struct sockaddr *)&connect_ss, connect_len);
    if (rc < 0 && (errno == EINPROGRESS || errno == EINTR)) {
        int poll_rc = himalaya_poll_wait(proxy_fd, POLLOUT, SOCKS5_CONNECT_TIMEOUT_MS);
        int poll_errno = errno;
        int so_err = 0;
        socklen_t so_len = (socklen_t)sizeof(so_err);
        if (getsockopt(proxy_fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) == 0 && so_err != 0) {
            rc = -1;
            errno = so_err;
        } else if (poll_rc != 0) {
            rc = -1;
            errno = poll_errno;
        } else {
            rc = 0;
        }
    }

    if (rc != 0) {
        int saved_errno = errno;
        if (swapped_family) {
            (void)close(proxy_fd);
        } else if (changed_orig_fl) {
            (void)fcntl(fd, F_SETFL, orig_fl);
        }
        uint32_t elapsed = 0u;
        if (g_telem_enabled) {
            int64_t diff = himalaya_monotonic_ms() - start_ms;
            elapsed = (diff > 0) ? (uint32_t)diff : 0u;
        }
        himalaya_telem_emit(
            HIMALAYA_TELEM_KIND_TCP_ERROR,
            HIMALAYA_TELEM_PHASE_PROXY_TCP_CONNECT,
            telem_flags,
            saved_errno,
            elapsed,
            fake_ip_for_telem,
            dest_port,
            telem_target,
            proxy_host
        );
        g_in_interpose--;
        errno = saved_errno;
        return -1;
    }

    if (himalaya_socks5_connect_on_fd(proxy_fd, addr, domain_ptr, SOCKS5_TIMEOUT_MS) != 0) {
        int hs_errno = (errno == ETIMEDOUT) ? ETIMEDOUT : ECONNREFUSED;
        /* Handshake failed AFTER TCP connect -> NEVER leak raw proxy socket to caller */
        if (swapped_family) {
            (void)close(proxy_fd);
        } else {
            reset_socket_after_handshake_failure(fd, addr->sa_family, SOCK_STREAM, orig_fl, orig_fd_flags);
        }
        uint32_t elapsed = 0u;
        if (g_telem_enabled) {
            int64_t diff = himalaya_monotonic_ms() - start_ms;
            elapsed = (diff > 0) ? (uint32_t)diff : 0u;
        }
        himalaya_telem_emit(
            HIMALAYA_TELEM_KIND_TCP_ERROR,
            HIMALAYA_TELEM_PHASE_SOCKS5_HANDSHAKE,
            telem_flags,
            hs_errno,
            elapsed,
            fake_ip_for_telem,
            dest_port,
            telem_target,
            proxy_host
        );
        g_in_interpose--;
        errno = hs_errno;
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
            int dup_err = errno;
            (void)close(proxy_fd);
            himalaya_telem_emit(
                HIMALAYA_TELEM_KIND_TCP_ERROR,
                HIMALAYA_TELEM_PHASE_FD_SWAP,
                telem_flags,
                dup_err,
                0u,
                fake_ip_for_telem,
                dest_port,
                telem_target,
                "dup2"
            );
            g_in_interpose--;
            errno = ECONNREFUSED;
            return -1;
        }
        (void)close(proxy_fd);
    } else if (changed_orig_fl) {
        (void)fcntl(fd, F_SETFL, orig_fl);
    }

    if (g_telem_enabled) {
        int64_t diff = himalaya_monotonic_ms() - start_ms;
        uint32_t elapsed = (diff > 0) ? (uint32_t)diff : 0u;
        himalaya_telem_emit(
            HIMALAYA_TELEM_KIND_TCP_PROXY,
            HIMALAYA_TELEM_PHASE_SOCKS5_HANDSHAKE,
            telem_flags,
            0,
            elapsed,
            fake_ip_for_telem,
            dest_port,
            telem_target,
            NULL
        );
    }

    g_in_interpose--;
    return 0;
}

static int himalaya_connect(int fd, const struct sockaddr *addr, socklen_t addrlen) {
    return himalaya_connect_internal(fd, addr, addrlen, 0u);
}

static int himalaya_connectx(
    int s,
    const sa_endpoints_t *endpoints,
    sae_associd_t associd,
    unsigned int flags,
    const struct iovec *iov,
    unsigned int iovcnt,
    size_t *len,
    sae_connid_t *connid
) {
    if (g_in_interpose > 0 || endpoints == NULL || endpoints->sae_dstaddr == NULL) {
        return connectx(s, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    const struct sockaddr *dst = endpoints->sae_dstaddr;
    socklen_t dstlen = endpoints->sae_dstaddrlen;
    if (!is_valid_inet_sockaddr(dst, dstlen)) {
        return connectx(s, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    int socktype = 0;
    socklen_t st_len = (socklen_t)sizeof(socktype);
    if (getsockopt(s, SOL_SOCKET, SO_TYPE, &socktype, &st_len) != 0) {
        return connectx(s, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    if (socktype == SOCK_DGRAM) {
        struct sockaddr_storage blocked_sa;
        if (should_block_udp_dest(s, dst, dstlen, &blocked_sa)) {
            g_in_interpose++;
            telem_emit_udp_blocked((const struct sockaddr *)&blocked_sa, HIMALAYA_TELEM_FLAG_CONNECTX);
            g_in_interpose--;
            errno = EACCES;
            return -1;
        }
        return connectx(s, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    if (socktype != SOCK_STREAM) {
        return connectx(s, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    uint16_t proxy_port = himalaya_parse_port(getenv(HIMALAYA_ENV_PROXY_PORT));
    if (proxy_port == 0) {
        return connectx(s, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    int rc = himalaya_connect_internal(s, dst, dstlen, HIMALAYA_TELEM_FLAG_CONNECTX);
    if (rc != 0) {
        return rc;
    }

    if (connid != NULL) {
        *connid = 1;
    }
    if (len != NULL) {
        *len = 0;
    }

    if (iov != NULL && iovcnt > 0) {
        int cnt = (iovcnt > 1024u) ? 1024 : (int)iovcnt;
        ssize_t written = -1;
        do {
            written = writev(s, iov, cnt);
        } while (written < 0 && errno == EINTR);

        if (written < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                if (len != NULL) {
                    *len = 0;
                }
                return 0;
            }
            return -1;
        }
        if (len != NULL) {
            *len = (size_t)written;
        }
    }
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
            (hints->ai_flags & AI_PASSIVE) != 0) {
            return getaddrinfo(node, service, hints, res);
        }
        if (hints->ai_family != AF_UNSPEC &&
            hints->ai_family != AF_INET &&
            hints->ai_family != AF_INET6) {
            return getaddrinfo(node, service, hints, res);
        }
    }

    if (is_numeric_ip(node)) {
        return getaddrinfo(node, service, hints, res);
    }

    const char *no_proxy = getenv(HIMALAYA_ENV_NO_PROXY);
    if (himalaya_no_proxy_match_host(no_proxy, node)) {
        if (!telem_is_backed_off_now()) {
            int saved_errno = errno;
            g_in_interpose++;
            himalaya_telem_emit(
                HIMALAYA_TELEM_KIND_DNS_DIRECT,
                HIMALAYA_TELEM_PHASE_NO_PROXY,
                0u,
                0,
                0u,
                0u,
                parse_service_port(service),
                node,
                NULL
            );
            g_in_interpose--;
            errno = saved_errno;
        }
        return getaddrinfo(node, service, hints, res);
    }

    /* Block explicit AF_INET6 DNS resolution for proxied hosts to prevent AAAA leak & ::/0 reject */
    if (hints != NULL && hints->ai_family == AF_INET6) {
        if (!telem_is_backed_off_now()) {
            int saved_errno = errno;
            g_in_interpose++;
            himalaya_telem_emit(
                HIMALAYA_TELEM_KIND_DNS_BLOCKED_V6,
                HIMALAYA_TELEM_PHASE_NONE,
                0u,
                EAI_NONAME,
                0u,
                0u,
                parse_service_port(service),
                node,
                "AAAA_blocked"
            );
            g_in_interpose--;
            errno = saved_errno;
        }
        return EAI_NONAME;
    }

    if (hints != NULL && hints->ai_socktype == SOCK_DGRAM) {
        return getaddrinfo(node, service, hints, res);
    }

    g_in_interpose++;

    char norm_host[FAKEIP_HOST_MAX];
    bool fakeip_wrapped = false;
    uint32_t fake_ip = fakeip_alloc_or_lookup(node, norm_host, sizeof(norm_host), &fakeip_wrapped);
    if (fake_ip == 0) {
        himalaya_telem_emit(
            HIMALAYA_TELEM_KIND_DNS_ERROR,
            HIMALAYA_TELEM_PHASE_NONE,
            0u,
            EAI_NONAME,
            0u,
            0u,
            0u,
            node,
            "invalid_host"
        );
        g_in_interpose--;
        return EAI_NONAME;
    }

    uint16_t port = parse_service_port(service);

    SynthAddrInfoSlot *slot = synth_slot_alloc();
    if (slot == NULL) {
        /* Fail-Closed: NEVER fall back to system DNS when synthetic slots are exhausted */
        himalaya_telem_emit(
            HIMALAYA_TELEM_KIND_DNS_ERROR,
            HIMALAYA_TELEM_PHASE_SYNTH_EXHAUSTED,
            HIMALAYA_TELEM_FLAG_HAS_FAKEIP,
            EAI_AGAIN,
            0u,
            fake_ip,
            port,
            norm_host,
            "synth_slots_exhausted"
        );
        g_in_interpose--;
        return EAI_AGAIN;
    }

    slot->sin.sin_len = (uint8_t)sizeof(slot->sin);
    slot->sin.sin_family = AF_INET;
    slot->sin.sin_port = htons(port);
    slot->sin.sin_addr.s_addr = htonl(fake_ip);

    slot->ai.ai_family = AF_INET;
    slot->ai.ai_socktype = (hints != NULL && hints->ai_socktype != 0) ? hints->ai_socktype : SOCK_STREAM;
    slot->ai.ai_protocol = (hints != NULL && hints->ai_protocol != 0) ? hints->ai_protocol : IPPROTO_TCP;
    slot->ai.ai_addrlen = (socklen_t)sizeof(slot->sin);
    slot->ai.ai_addr = (struct sockaddr *)&slot->sin;
    slot->ai.ai_next = NULL;

    if (hints != NULL && (hints->ai_flags & AI_CANONNAME) != 0) {
        size_t nlen = strlen(norm_host);
        if (nlen >= sizeof(slot->canonname)) {
            nlen = sizeof(slot->canonname) - 1;
        }
        memcpy(slot->canonname, norm_host, nlen);
        slot->canonname[nlen] = '\0';
        slot->ai.ai_canonname = slot->canonname;
    } else {
        slot->ai.ai_canonname = NULL;
    }

    himalaya_telem_emit(
        HIMALAYA_TELEM_KIND_DNS_FAKEIP,
        fakeip_wrapped ? HIMALAYA_TELEM_PHASE_FAKEIP_WRAP : HIMALAYA_TELEM_PHASE_NONE,
        HIMALAYA_TELEM_FLAG_HAS_FAKEIP,
        0,
        0u,
        fake_ip,
        port,
        norm_host,
        fakeip_wrapped ? "fakeip_ring_wrap" : NULL
    );

    *res = &slot->ai;
    g_in_interpose--;
    return 0;
}

static void himalaya_freeaddrinfo(struct addrinfo *ai) {
    if (ai == NULL) {
        return;
    }
    if (synth_slot_free(ai)) {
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
    if (g_in_interpose == 0 && (dest_addr == NULL || is_valid_inet_sockaddr(dest_addr, addrlen))) {
        struct sockaddr_storage blocked_sa;
        if (should_block_udp_dest(fd, dest_addr, addrlen, &blocked_sa)) {
            g_in_interpose++;
            telem_emit_udp_blocked((const struct sockaddr *)&blocked_sa, 0u);
            g_in_interpose--;
            errno = EACCES;
            return -1;
        }
    }
    return sendto(fd, buf, len, flags, dest_addr, addrlen);
}

static ssize_t himalaya_sendmsg(int fd, const struct msghdr *msg, int flags) {
    if (g_in_interpose == 0 && msg != NULL) {
        const struct sockaddr *dest = (const struct sockaddr *)msg->msg_name;
        socklen_t dest_len = msg->msg_namelen;
        if (dest == NULL || is_valid_inet_sockaddr(dest, dest_len)) {
            struct sockaddr_storage blocked_sa;
            if (should_block_udp_dest(fd, dest, dest_len, &blocked_sa)) {
                g_in_interpose++;
                telem_emit_udp_blocked((const struct sockaddr *)&blocked_sa, 0u);
                g_in_interpose--;
                errno = EACCES;
                return -1;
            }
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
            socklen_t dest_len = msgp[i].msg_namelen;
            if (dest != NULL && !is_valid_inet_sockaddr(dest, dest_len)) {
                continue;
            }
            struct sockaddr_storage blocked_sa;
            if (should_block_udp_dest(fd, dest, dest_len, &blocked_sa)) {
                g_in_interpose++;
                telem_emit_udp_blocked((const struct sockaddr *)&blocked_sa, 0u);
                g_in_interpose--;
                errno = EACCES;
                return -1;
            }
        }
    }
    return sendmsg_x(fd, msgp, cnt, flags);
}

static int himalaya_posix_spawn(
    pid_t * restrict pid,
    const char * restrict path,
    const posix_spawn_file_actions_t *file_actions,
    const posix_spawnattr_t * restrict attrp,
    char *const argv[restrict],
    char *const envp[restrict]
) {
    if (envp == NULL) {
        return posix_spawn(pid, path, file_actions, attrp, argv, envp);
    }
    if (should_preserve_dylib(path)) {
        himalaya_telem_emit_fork_safe(
            HIMALAYA_TELEM_KIND_EXEC_PRESERVED,
            path_basename_ptr(path),
            path
        );
        return posix_spawn(pid, path, file_actions, attrp, argv, envp);
    }

    bool has_strip_target = false;
    size_t count = count_env_and_check_dyld(envp, &has_strip_target);
    if (!has_strip_target) {
        return posix_spawn(pid, path, file_actions, attrp, argv, envp);
    }

    char *stack_env[1024];
    char **target_env = stack_env;
    size_t target_cap = 1024u;
    char **heap_env = NULL;

    if (count + 1u > target_cap) {
        heap_env = (char **)malloc((count + 1u) * sizeof(char *));
        if (heap_env == NULL) {
            return ENOMEM;
        }
        target_env = heap_env;
        target_cap = count + 1u;
    }

    char dyld_buf[8192];
    bool dyld_stripped = false;
    bool modified = filter_env_array(
        envp, target_env, target_cap, dyld_buf, sizeof(dyld_buf), NULL, &dyld_stripped
    );
    char *const *call_env = modified ? (char *const *)target_env : envp;

    int rc = posix_spawn(pid, path, file_actions, attrp, argv, call_env);
    if (rc == 0 && dyld_stripped) {
        himalaya_telem_emit_fork_safe(
            HIMALAYA_TELEM_KIND_EXEC_STRIPPED,
            path_basename_ptr(path),
            path
        );
    }
    if (heap_env != NULL) {
        int saved_errno = errno;
        free(heap_env);
        errno = saved_errno;
    }
    return rc;
}

static int himalaya_posix_spawnp(
    pid_t * restrict pid,
    const char * restrict file,
    const posix_spawn_file_actions_t *file_actions,
    const posix_spawnattr_t * restrict attrp,
    char *const argv[restrict],
    char *const envp[restrict]
) {
    if (envp == NULL) {
        return posix_spawnp(pid, file, file_actions, attrp, argv, envp);
    }

    int saved_errno = errno;
    char candidate[PATH_MAX];
    bool found = resolve_executable_in_path(file, NULL, true, candidate, sizeof(candidate));
    bool preserve = found && should_preserve_dylib(candidate);
    errno = saved_errno;

    if (preserve) {
        himalaya_telem_emit_fork_safe(
            HIMALAYA_TELEM_KIND_EXEC_PRESERVED,
            path_basename_ptr(candidate),
            candidate
        );
        return posix_spawnp(pid, file, file_actions, attrp, argv, envp);
    }

    bool has_strip_target = false;
    size_t count = count_env_and_check_dyld(envp, &has_strip_target);
    if (!has_strip_target) {
        return posix_spawnp(pid, file, file_actions, attrp, argv, envp);
    }

    char *stack_env[1024];
    char **target_env = stack_env;
    size_t target_cap = 1024u;
    char **heap_env = NULL;

    if (count + 1u > target_cap) {
        heap_env = (char **)malloc((count + 1u) * sizeof(char *));
        if (heap_env == NULL) {
            return ENOMEM;
        }
        target_env = heap_env;
        target_cap = count + 1u;
    }

    char dyld_buf[8192];
    bool dyld_stripped = false;
    bool modified = filter_env_array(
        envp, target_env, target_cap, dyld_buf, sizeof(dyld_buf), NULL, &dyld_stripped
    );
    char *const *call_env = modified ? (char *const *)target_env : envp;

    int rc = posix_spawnp(pid, file, file_actions, attrp, argv, call_env);
    if (rc == 0 && dyld_stripped) {
        const char *reported = found ? candidate : file;
        himalaya_telem_emit_fork_safe(
            HIMALAYA_TELEM_KIND_EXEC_STRIPPED,
            path_basename_ptr(reported),
            reported
        );
    }
    if (heap_env != NULL) {
        int err_after = errno;
        free(heap_env);
        errno = err_after;
    }
    return rc;
}

static int himalaya_execve(const char *path, char *const argv[], char *const envp[]) {
    if (envp == NULL) {
        return execve(path, argv, envp);
    }
    if (should_preserve_dylib(path)) {
        himalaya_telem_emit_fork_safe(
            HIMALAYA_TELEM_KIND_EXEC_PRESERVED,
            path_basename_ptr(path),
            path
        );
        return execve(path, argv, envp);
    }

    bool has_dyld = false;
    (void)count_env_and_check_dyld(envp, &has_dyld);
    if (!has_dyld) {
        return execve(path, argv, envp);
    }

    bool executed = false;
    int rc = execve_filtered_slow(path, argv, envp, false, &executed);
    if (executed) {
        return rc;
    }
    return execve(path, argv, envp);
}

static int himalaya_execv(const char *path, char *const argv[]) {
    if (should_preserve_dylib(path)) {
        himalaya_telem_emit_fork_safe(
            HIMALAYA_TELEM_KIND_EXEC_PRESERVED,
            path_basename_ptr(path),
            path
        );
        return execv(path, argv);
    }

    char ***env_ptr = _NSGetEnviron();
    char *const *src_env = (env_ptr != NULL) ? (char *const *)(*env_ptr) : NULL;

    bool has_dyld = false;
    (void)count_env_and_check_dyld(src_env, &has_dyld);
    if (!has_dyld) {
        return execv(path, argv);
    }

    bool executed = false;
    int rc = execve_filtered_slow(path, argv, src_env, false, &executed);
    if (executed) {
        return rc;
    }
    return execv(path, argv);
}

static int himalaya_execvp(const char *file, char *const argv[]) {
    int saved_errno = errno;
    char candidate[PATH_MAX];
    bool found = resolve_executable_in_path(file, NULL, true, candidate, sizeof(candidate));
    if (!found) {
        errno = ENOENT;
        return -1;
    }
    if (should_preserve_dylib(candidate)) {
        himalaya_telem_emit_fork_safe(
            HIMALAYA_TELEM_KIND_EXEC_PRESERVED,
            path_basename_ptr(candidate),
            candidate
        );
        errno = saved_errno;
        return execvp(file, argv);
    }
    errno = saved_errno;

    char ***env_ptr = _NSGetEnviron();
    char *const *src_env = (env_ptr != NULL) ? (char *const *)(*env_ptr) : NULL;

    bool has_dyld = false;
    (void)count_env_and_check_dyld(src_env, &has_dyld);
    if (!has_dyld) {
        return execvp(file, argv);
    }

    bool executed = false;
    int rc = execve_filtered_slow(candidate, argv, src_env, true, &executed);
    if (executed) {
        return rc;
    }
    return execvp(file, argv);
}

static int himalaya_execvP(const char *file, const char *search_path, char *const argv[]) {
    int saved_errno = errno;
    char candidate[PATH_MAX];
    bool found = resolve_executable_in_path(file, search_path, false, candidate, sizeof(candidate));
    if (!found) {
        errno = ENOENT;
        return -1;
    }
    if (should_preserve_dylib(candidate)) {
        himalaya_telem_emit_fork_safe(
            HIMALAYA_TELEM_KIND_EXEC_PRESERVED,
            path_basename_ptr(candidate),
            candidate
        );
        errno = saved_errno;
        return execvP(file, search_path, argv);
    }
    errno = saved_errno;

    char ***env_ptr = _NSGetEnviron();
    char *const *src_env = (env_ptr != NULL) ? (char *const *)(*env_ptr) : NULL;

    bool has_dyld = false;
    (void)count_env_and_check_dyld(src_env, &has_dyld);
    if (!has_dyld) {
        return execvP(file, search_path, argv);
    }

    bool executed = false;
    int rc = execve_filtered_slow(candidate, argv, src_env, true, &executed);
    if (executed) {
        return rc;
    }
    return execvP(file, search_path, argv);
}

/* Mach-O __DATA,__interpose table */
typedef struct {
    const void *replacement;
    const void *original;
} HimalayaInterposeEntry;

__attribute__((used, section("__DATA,__interpose")))
static const HimalayaInterposeEntry g_himalaya_interpose_table[] = {
    { (const void *)himalaya_connect, (const void *)connect },
    { (const void *)himalaya_connectx, (const void *)connectx },
    { (const void *)himalaya_getaddrinfo, (const void *)getaddrinfo },
    { (const void *)himalaya_freeaddrinfo, (const void *)freeaddrinfo },
    { (const void *)himalaya_sendto, (const void *)sendto },
    { (const void *)himalaya_sendmsg, (const void *)sendmsg },
    { (const void *)himalaya_sendmsg_x, (const void *)sendmsg_x },
    { (const void *)himalaya_posix_spawn, (const void *)posix_spawn },
    { (const void *)himalaya_posix_spawnp, (const void *)posix_spawnp },
    { (const void *)himalaya_execve, (const void *)execve },
    { (const void *)himalaya_execv, (const void *)execv },
    { (const void *)himalaya_execvp, (const void *)execvp },
    { (const void *)himalaya_execvP, (const void *)execvP }
};
