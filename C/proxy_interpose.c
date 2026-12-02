#include "proxy_common.h"

#include <crt_externs.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/uio.h>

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
            path_list = "/usr/bin:/bin";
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

static size_t count_env_and_check_dyld(char *const *envp, bool *has_dyld_out) {
    bool has_dyld = false;
    size_t count = 0;
    if (envp != NULL) {
        while (envp[count] != NULL) {
            if (!has_dyld && strncmp(envp[count], kDyldInsertPrefix, DYLD_INSERT_PREFIX_LEN) == 0) {
                has_dyld = true;
            }
            count++;
        }
    }
    if (has_dyld_out != NULL) {
        *has_dyld_out = has_dyld;
    }
    return count;
}

static bool filter_env_array(
    char *const *src_env,
    char **dst_env,
    size_t dst_cap,
    char *dyld_buf,
    size_t dyld_buf_cap,
    bool *truncated_out
) {
    if (truncated_out != NULL) {
        *truncated_out = false;
    }
    if (src_env == NULL || dst_env == NULL || dst_cap == 0) {
        return false;
    }
    bool modified = false;
    bool truncated = false;
    size_t out_idx = 0;
    size_t dyld_off = 0;

    for (size_t i = 0; src_env[i] != NULL; i++) {
        char *entry = src_env[i];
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
                continue;
            }
            if (status == 1) {
                modified = true;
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
    bool modified = filter_env_array(
        src_env,
        stack_env,
        sizeof(stack_env) / sizeof(stack_env[0]),
        dyld_buf,
        sizeof(dyld_buf),
        &truncated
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

static uint32_t fakeip_alloc_or_lookup(const char *hostname, char *out_norm, size_t out_norm_cap) {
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
    /* Always block non-loopback UDP DNS (port 53), even when destination is in NO_PROXY (e.g., LAN gateway) */
    if (himalaya_sockaddr_port(target) == 53u) {
        return true;
    }
    const char *no_proxy = getenv(HIMALAYA_ENV_NO_PROXY);
    if (himalaya_no_proxy_match_addr(no_proxy, target)) {
        return false;
    }
    return true;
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

    /* Block external UDP/QUIC and non-loopback UDP DNS when requested */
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
    if (himalaya_extract_v4(addr, &target_v4)) {
        if (fakeip_reverse_lookup(target_v4, fake_host, sizeof(fake_host))) {
            domain_ptr = fake_host;
        }
    }

    const char *no_proxy = getenv(HIMALAYA_ENV_NO_PROXY);
    if (domain_ptr == NULL && himalaya_no_proxy_match_addr(no_proxy, addr)) {
        int rc = connect(fd, addr, addrlen);
        g_in_interpose--;
        return rc;
    }

    if (!proxy_resolved) {
        g_in_interpose--;
        errno = ECONNREFUSED;
        return -1;
    }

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
                g_in_interpose--;
                errno = ECONNREFUSED;
                return -1;
            }
            swapped_family = true;
        }
    } else if (addr->sa_family != proxy_ss.ss_family) {
        proxy_fd = socket(proxy_ss.ss_family, SOCK_STREAM, 0);
        if (proxy_fd < 0) {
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
            (void)close(proxy_fd);
            g_in_interpose--;
            errno = ECONNREFUSED;
            return -1;
        }
        (void)close(proxy_fd);
    } else if (changed_orig_fl) {
        (void)fcntl(fd, F_SETFL, orig_fl);
    }

    g_in_interpose--;
    return 0;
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
    if (dst->sa_family != AF_INET && dst->sa_family != AF_INET6) {
        return connectx(s, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    int socktype = 0;
    socklen_t st_len = (socklen_t)sizeof(socktype);
    if (getsockopt(s, SOL_SOCKET, SO_TYPE, &socktype, &st_len) != 0) {
        return connectx(s, endpoints, associd, flags, iov, iovcnt, len, connid);
    }

    if (socktype == SOCK_DGRAM) {
        if (should_block_udp_dest(s, dst)) {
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

    int rc = himalaya_connect(s, dst, dstlen);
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
        return getaddrinfo(node, service, hints, res);
    }

    /* Block explicit AF_INET6 DNS resolution for proxied hosts to prevent AAAA leak & ::/0 reject */
    if (hints != NULL && hints->ai_family == AF_INET6) {
        return EAI_NONAME;
    }

    if (hints != NULL && hints->ai_socktype == SOCK_DGRAM) {
        return getaddrinfo(node, service, hints, res);
    }

    g_in_interpose++;

    char norm_host[FAKEIP_HOST_MAX];
    uint32_t fake_ip = fakeip_alloc_or_lookup(node, norm_host, sizeof(norm_host));
    if (fake_ip == 0) {
        g_in_interpose--;
        return EAI_NONAME;
    }

    uint16_t port = parse_service_port(service);

    SynthAddrInfoSlot *slot = synth_slot_alloc();
    if (slot == NULL) {
        /* Fail-Closed: NEVER fall back to system DNS when synthetic slots are exhausted */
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

static int himalaya_posix_spawn(
    pid_t * restrict pid,
    const char * restrict path,
    const posix_spawn_file_actions_t *file_actions,
    const posix_spawnattr_t * restrict attrp,
    char *const argv[restrict],
    char *const envp[restrict]
) {
    if (envp == NULL || should_preserve_dylib(path)) {
        return posix_spawn(pid, path, file_actions, attrp, argv, envp);
    }

    bool has_dyld = false;
    size_t count = count_env_and_check_dyld(envp, &has_dyld);
    if (!has_dyld) {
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
    bool modified = filter_env_array(envp, target_env, target_cap, dyld_buf, sizeof(dyld_buf), NULL);
    char *const *call_env = modified ? (char *const *)target_env : envp;

    int rc = posix_spawn(pid, path, file_actions, attrp, argv, call_env);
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
        return posix_spawnp(pid, file, file_actions, attrp, argv, envp);
    }

    bool has_dyld = false;
    size_t count = count_env_and_check_dyld(envp, &has_dyld);
    if (!has_dyld) {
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
    bool modified = filter_env_array(envp, target_env, target_cap, dyld_buf, sizeof(dyld_buf), NULL);
    char *const *call_env = modified ? (char *const *)target_env : envp;

    int rc = posix_spawnp(pid, file, file_actions, attrp, argv, call_env);
    if (heap_env != NULL) {
        int err_after = errno;
        free(heap_env);
        errno = err_after;
    }
    return rc;
}

static int himalaya_execve(const char *path, char *const argv[], char *const envp[]) {
    if (envp == NULL || should_preserve_dylib(path)) {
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
        errno = saved_errno;
        return execvp(file, argv);
    }
    if (should_preserve_dylib(candidate)) {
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
        errno = saved_errno;
        return execvP(file, search_path, argv);
    }
    if (should_preserve_dylib(candidate)) {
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
