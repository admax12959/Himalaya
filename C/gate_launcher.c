#include "proxy_common.h"

#include <libgen.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <sys/stat.h>

/*
 * HimalayaGateLauncher
 * - Ignores SIGPIPE.
 * - Loads external ~/Library/Application Support/Himalaya/proxy.env first
 *   (so hot updates never modify signed bundle contents).
 * - When pre-launch gate is enabled, runs SOCKS5 handshake probe and fails closed,
 *   persisting atomic 0600 diagnostics to logs/gate-last-error.json.
 * - Exports ALL_PROXY and (only when > 0) HTTP_PROXY / HTTPS_PROXY.
 * - Injects canonicalized DYLD_INSERT_LIBRARIES + prepended Chromium flags
 *   (skipped automatically when ELECTRON_RUN_AS_NODE is enabled).
 * - execv() real target binary.
 */

static void trim_inplace(char *s) {
    size_t len = strlen(s);
    while (len > 0 && (s[len - 1] == '\n' || s[len - 1] == '\r' || isspace((unsigned char)s[len - 1]))) {
        s[--len] = '\0';
    }
    char *start = s;
    while (*start != '\0' && isspace((unsigned char)*start)) {
        start++;
    }
    if (start != s) {
        memmove(s, start, strlen(start) + 1);
    }
}

static bool load_env_file(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return false;
    }
    FILE *fp = fopen(path, "r");
    if (fp == NULL) {
        return false;
    }

    char line[16384];
    while (fgets(line, (int)sizeof(line), fp) != NULL) {
        trim_inplace(line);
        if (line[0] == '\0' || line[0] == '#') {
            continue;
        }
        char *eq = strchr(line, '=');
        if (eq == NULL || eq == line) {
            continue;
        }
        *eq = '\0';
        char *key = line;
        char *val = eq + 1;
        trim_inplace(key);
        trim_inplace(val);

        size_t vlen = strlen(val);
        if (vlen >= 2 && ((val[0] == '"' && val[vlen - 1] == '"') ||
                          (val[0] == '\'' && val[vlen - 1] == '\''))) {
            val[vlen - 1] = '\0';
            val++;
        }
        if (key[0] != '\0') {
            (void)setenv(key, val, 1);
        }
    }

    (void)fclose(fp);
    return true;
}

static size_t json_escape_string(const char *src, char *dst, size_t dst_cap) {
    if (dst == NULL || dst_cap == 0) {
        return 0;
    }
    if (src == NULL) {
        dst[0] = '\0';
        return 0;
    }
    size_t out = 0;
    for (size_t i = 0; src[i] != '\0'; i++) {
        unsigned char c = (unsigned char)src[i];
        const char *esc = NULL;
        char ubuf[8];
        if (c == '"') {
            esc = "\\\"";
        } else if (c == '\\') {
            esc = "\\\\";
        } else if (c == '\b') {
            esc = "\\b";
        } else if (c == '\f') {
            esc = "\\f";
        } else if (c == '\n') {
            esc = "\\n";
        } else if (c == '\r') {
            esc = "\\r";
        } else if (c == '\t') {
            esc = "\\t";
        } else if (c < 0x20u) {
            snprintf(ubuf, sizeof(ubuf), "\\u%04x", (unsigned)c);
            esc = ubuf;
        }
        if (esc != NULL) {
            size_t elen = strlen(esc);
            if (out + elen >= dst_cap) {
                break;
            }
            memcpy(dst + out, esc, elen);
            out += elen;
        } else {
            if (out + 1 >= dst_cap) {
                break;
            }
            dst[out++] = (char)c;
        }
    }
    dst[out] = '\0';
    return out;
}

static bool write_all_fd(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        off += (size_t)n;
    }
    return true;
}

static void write_gate_last_error(
    const char *env_dir,
    const char *launch_id,
    int code,
    const char *reason,
    const char *host,
    uint16_t port,
    const char *message
) {
    if (env_dir == NULL || env_dir[0] == '\0') {
        return;
    }

    char logs_dir[4096];
    int n_dir = snprintf(logs_dir, sizeof(logs_dir), "%s/logs", env_dir);
    if (n_dir <= 0 || (size_t)n_dir >= sizeof(logs_dir)) {
        return;
    }
    if (mkdir(logs_dir, 0700) != 0 && errno != EEXIST) {
        return;
    }
    (void)chmod(logs_dir, 0700);

    char esc_launch_id[512];
    char esc_reason[128];
    char esc_host[512];
    char esc_message[2048];
    (void)json_escape_string(launch_id != NULL ? launch_id : "", esc_launch_id, sizeof(esc_launch_id));
    (void)json_escape_string(reason != NULL ? reason : "", esc_reason, sizeof(esc_reason));
    (void)json_escape_string(host != NULL ? host : "", esc_host, sizeof(esc_host));
    (void)json_escape_string(message != NULL ? message : "", esc_message, sizeof(esc_message));

    char payload[4096];
    long long ts = (long long)time(NULL);
    int plen = snprintf(
        payload,
        sizeof(payload),
        "{\"launchId\":\"%s\",\"code\":%d,\"reason\":\"%s\",\"host\":\"%s\",\"port\":%u,\"message\":\"%s\",\"timestamp\":%lld}\n",
        esc_launch_id,
        code,
        esc_reason,
        esc_host,
        (unsigned)port,
        esc_message,
        ts
    );
    if (plen <= 0 || (size_t)plen >= sizeof(payload)) {
        return;
    }

    char tmp_path[4096];
    char final_path[4096];
    int n_tmp = snprintf(tmp_path, sizeof(tmp_path), "%s/.gate-last-error.%ld.tmp", logs_dir, (long)getpid());
    int n_fin = snprintf(final_path, sizeof(final_path), "%s/gate-last-error.json", logs_dir);
    if (n_tmp <= 0 || (size_t)n_tmp >= sizeof(tmp_path) || n_fin <= 0 || (size_t)n_fin >= sizeof(final_path)) {
        return;
    }

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    if (fd < 0) {
        return;
    }
    (void)fchmod(fd, 0600);

    bool ok = write_all_fd(fd, payload, (size_t)plen);
    if (ok) {
        (void)fsync(fd);
    }
    (void)close(fd);

    if (!ok || rename(tmp_path, final_path) != 0) {
        (void)unlink(tmp_path);
    }
}

static int probe_socks5_gate(const char *host, uint16_t port, int timeout_ms, int *out_reason) {
    struct sockaddr_storage ss;
    socklen_t slen = 0;
    if (himalaya_fill_proxy_sockaddr(host, port, &ss, &slen) != 0) {
        *out_reason = HIMALAYA_PROBE_UNREACHABLE;
        return -1;
    }

    int fd = socket(ss.ss_family, SOCK_STREAM, 0);
    if (fd < 0) {
        *out_reason = HIMALAYA_PROBE_UNREACHABLE;
        return -1;
    }
    himalaya_set_nosigpipe(fd);

    int orig_fl = fcntl(fd, F_GETFL, 0);
    if (orig_fl >= 0) {
        (void)fcntl(fd, F_SETFL, orig_fl | O_NONBLOCK);
    }

    int rc = connect(fd, (const struct sockaddr *)&ss, slen);
    if (rc < 0 && errno != EINPROGRESS) {
        (void)close(fd);
        *out_reason = HIMALAYA_PROBE_UNREACHABLE;
        return -1;
    }

    if (rc < 0) {
        if (himalaya_poll_wait(fd, POLLOUT, timeout_ms) != 0) {
            (void)close(fd);
            *out_reason = HIMALAYA_PROBE_UNREACHABLE;
            return -1;
        }
        int so_err = 0;
        socklen_t so_len = (socklen_t)sizeof(so_err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) != 0 || so_err != 0) {
            (void)close(fd);
            *out_reason = HIMALAYA_PROBE_UNREACHABLE;
            return -1;
        }
    }

    uint8_t greet[3] = {0x05, 0x01, 0x00};
    if (himalaya_send_all(fd, greet, sizeof(greet), timeout_ms) != 0) {
        (void)close(fd);
        *out_reason = HIMALAYA_PROBE_UNREACHABLE;
        return -1;
    }

    uint8_t rep[2] = {0, 0};
    if (himalaya_recv_all(fd, rep, sizeof(rep), timeout_ms) != 0) {
        (void)close(fd);
        *out_reason = HIMALAYA_PROBE_UNREACHABLE;
        return -1;
    }
    (void)close(fd);

    if (rep[0] != 0x05) {
        if (rep[0] == 'H' || rep[0] == '<') {
            *out_reason = HIMALAYA_PROBE_HTTP_ONLY;
        } else {
            *out_reason = HIMALAYA_PROBE_UNREACHABLE;
        }
        return -1;
    }
    if (rep[1] != 0x00) {
        *out_reason = HIMALAYA_PROBE_AUTH_REQUIRED;
        return -1;
    }

    *out_reason = HIMALAYA_PROBE_OK;
    return 0;
}

static void build_semicolon_bypass(const char *no_proxy, char *out, size_t cap) {
    if (no_proxy == NULL || no_proxy[0] == '\0') {
        snprintf(out, cap, "localhost;127.0.0.1;[::1]");
        return;
    }
    size_t j = 0;
    for (size_t i = 0; no_proxy[i] != '\0' && j + 1 < cap; i++) {
        char c = no_proxy[i];
        if (c == ',') {
            out[j++] = ';';
        } else if (!isspace((unsigned char)c)) {
            out[j++] = c;
        }
    }
    out[j] = '\0';
}

static bool file_exists(const char *path) {
    struct stat st;
    return path != NULL && path[0] != '\0' && stat(path, &st) == 0;
}

static bool dyld_list_contains(const char *list, const char *canonical_target) {
    if (list == NULL || list[0] == '\0' || canonical_target == NULL || canonical_target[0] == '\0') {
        return false;
    }
    const char *p = list;
    while (*p != '\0') {
        const char *sep = strchr(p, ':');
        size_t len = (sep != NULL) ? (size_t)(sep - p) : strlen(p);
        if (len > 0 && len < 4096) {
            char tok[4096];
            memcpy(tok, p, len);
            tok[len] = '\0';
            if (strcmp(tok, canonical_target) == 0) {
                return true;
            }
            char tok_real[4096];
            if (realpath(tok, tok_real) != NULL && strcmp(tok_real, canonical_target) == 0) {
                return true;
            }
        }
        if (sep == NULL) {
            break;
        }
        p = sep + 1;
    }
    return false;
}

static void copy_env_string(const char *key, const char *fallback, char *out, size_t cap) {
    const char *v = getenv(key);
    const char *src = (v != NULL && v[0] != '\0') ? v : fallback;
    if (src == NULL) {
        out[0] = '\0';
        return;
    }
    size_t len = strlen(src);
    if (len >= cap) {
        len = cap - 1;
    }
    memcpy(out, src, len);
    out[len] = '\0';
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    /* Resolve own executable path */
    char exec_path[4096];
    uint32_t exec_sz = (uint32_t)sizeof(exec_path);
    if (_NSGetExecutablePath(exec_path, &exec_sz) != 0) {
        fprintf(stderr, "[HimalayaGateLauncher] Failed to resolve executable path\n");
        return 70;
    }
    char real_exec[4096];
    if (realpath(exec_path, real_exec) == NULL) {
        strncpy(real_exec, exec_path, sizeof(real_exec) - 1);
        real_exec[sizeof(real_exec) - 1] = '\0';
    }

    char exec_dir_buf[4096];
    strncpy(exec_dir_buf, real_exec, sizeof(exec_dir_buf) - 1);
    exec_dir_buf[sizeof(exec_dir_buf) - 1] = '\0';
    char exec_dir[4096];
    const char *exec_dir_ptr = dirname(exec_dir_buf);
    if (exec_dir_ptr != NULL) {
        strncpy(exec_dir, exec_dir_ptr, sizeof(exec_dir) - 1);
        exec_dir[sizeof(exec_dir) - 1] = '\0';
    } else {
        exec_dir[0] = '\0';
    }

    /* 1. Determine external env dir & load proxy.env first (hot update without touching signed bundle) */
    char explicit_env_file[4096];
    copy_env_string(HIMALAYA_ENV_FILE, "", explicit_env_file, sizeof(explicit_env_file));

    char env_dir[4096];
    env_dir[0] = '\0';
    if (explicit_env_file[0] != '\0') {
        char tmp_dir_buf[4096];
        strncpy(tmp_dir_buf, explicit_env_file, sizeof(tmp_dir_buf) - 1);
        tmp_dir_buf[sizeof(tmp_dir_buf) - 1] = '\0';
        const char *d = dirname(tmp_dir_buf);
        if (d != NULL) {
            strncpy(env_dir, d, sizeof(env_dir) - 1);
            env_dir[sizeof(env_dir) - 1] = '\0';
        }
    } else {
        const char *home = getenv("HOME");
        if (home != NULL && home[0] != '\0') {
            snprintf(env_dir, sizeof(env_dir), "%s/Library/Application Support/Himalaya", home);
        }
    }

    bool loaded_env = false;
    if (explicit_env_file[0] != '\0') {
        loaded_env = load_env_file(explicit_env_file);
    }
    if (!loaded_env) {
        const char *home = getenv("HOME");
        if (home != NULL && home[0] != '\0') {
            char external_env[4096];
            snprintf(
                external_env,
                sizeof(external_env),
                "%s/Library/Application Support/Himalaya/proxy.env",
                home
            );
            loaded_env = load_env_file(external_env);
        }
    }
    if (!loaded_env) {
        char bundled_env[4096];
        snprintf(bundled_env, sizeof(bundled_env), "%s/../Resources/proxy.env", exec_dir);
        (void)load_env_file(bundled_env);
    }

    char launch_id[256];
    copy_env_string(HIMALAYA_ENV_LAUNCH_ID, "", launch_id, sizeof(launch_id));

    char proxy_host[256];
    copy_env_string(HIMALAYA_ENV_PROXY_HOST, "127.0.0.1", proxy_host, sizeof(proxy_host));

    uint16_t socks_port = himalaya_parse_port(getenv(HIMALAYA_ENV_PROXY_PORT));
    uint16_t http_port = himalaya_parse_port(getenv(HIMALAYA_ENV_HTTP_PORT));
    uint16_t https_port = himalaya_parse_port(getenv(HIMALAYA_ENV_HTTPS_PORT));

    /* 2. Pre-launch fail-closed gate */
    if (himalaya_env_flag_enabled(HIMALAYA_ENV_GATE_ENABLED)) {
        if (socks_port == 0) {
            const char *msg = "Gate blocked: no SOCKS5 port configured";
            fprintf(stderr, "[HimalayaGateLauncher] %s\n", msg);
            write_gate_last_error(env_dir, launch_id, 71, "no_socks_port", proxy_host, 0, msg);
            return 71;
        }
        int reason = HIMALAYA_PROBE_UNREACHABLE;
        bool ok = false;
        for (int attempt = 0; attempt < 3; attempt++) {
            if (probe_socks5_gate(proxy_host, socks_port, 2000, &reason) == 0) {
                ok = true;
                break;
            }
            if (reason == HIMALAYA_PROBE_HTTP_ONLY || reason == HIMALAYA_PROBE_AUTH_REQUIRED) {
                break;
            }
            usleep(120000);
        }
        if (!ok) {
            int exit_code = 71;
            const char *reason_str = "unreachable";
            if (reason == HIMALAYA_PROBE_HTTP_ONLY) {
                exit_code = 72;
                reason_str = "http_only";
            } else if (reason == HIMALAYA_PROBE_AUTH_REQUIRED) {
                exit_code = 73;
                reason_str = "auth_required";
            }
            char msg[512];
            snprintf(
                msg,
                sizeof(msg),
                "Pre-launch gate blocked launch (host=%s port=%u reason=%s)",
                proxy_host,
                (unsigned)socks_port,
                reason_str
            );
            fprintf(stderr, "[HimalayaGateLauncher] %s\n", msg);
            write_gate_last_error(env_dir, launch_id, exit_code, reason_str, proxy_host, socks_port, msg);
            return exit_code;
        }
    }

    /* 3. Export standard proxy environment variables (pure SOCKS5 never exports HTTP_PROXY) */
    bool is_v6 = strchr(proxy_host, ':') != NULL && proxy_host[0] != '[';
    if (socks_port > 0) {
        char socks_url[300];
        if (is_v6) {
            snprintf(socks_url, sizeof(socks_url), "socks5h://[%s]:%u", proxy_host, (unsigned)socks_port);
        } else {
            snprintf(socks_url, sizeof(socks_url), "socks5h://%s:%u", proxy_host, (unsigned)socks_port);
        }
        (void)setenv("ALL_PROXY", socks_url, 1);
        (void)setenv("all_proxy", socks_url, 1);
    }

    if (http_port > 0) {
        char http_url[300];
        if (is_v6) {
            snprintf(http_url, sizeof(http_url), "http://[%s]:%u", proxy_host, (unsigned)http_port);
        } else {
            snprintf(http_url, sizeof(http_url), "http://%s:%u", proxy_host, (unsigned)http_port);
        }
        (void)setenv("HTTP_PROXY", http_url, 1);
        (void)setenv("http_proxy", http_url, 1);
    } else if (socks_port > 0) {
        (void)unsetenv("HTTP_PROXY");
        (void)unsetenv("http_proxy");
    }

    if (https_port > 0) {
        char https_url[300];
        if (is_v6) {
            snprintf(https_url, sizeof(https_url), "http://[%s]:%u", proxy_host, (unsigned)https_port);
        } else {
            snprintf(https_url, sizeof(https_url), "http://%s:%u", proxy_host, (unsigned)https_port);
        }
        (void)setenv("HTTPS_PROXY", https_url, 1);
        (void)setenv("https_proxy", https_url, 1);
    } else if (socks_port > 0) {
        (void)unsetenv("HTTPS_PROXY");
        (void)unsetenv("https_proxy");
    }

    char no_proxy[4096];
    copy_env_string(HIMALAYA_ENV_NO_PROXY, "", no_proxy, sizeof(no_proxy));
    if (no_proxy[0] != '\0') {
        (void)setenv("NO_PROXY", no_proxy, 1);
        (void)setenv("no_proxy", no_proxy, 1);
    }

    /* 4. Export canonical .app bundle root (when launched inside an .app bundle),
     *    locate, canonicalize via realpath(), deduplicate & inject libhimalaya_proxy.dylib */
    char bundle_root[PATH_MAX];
    if (himalaya_extract_app_bundle_root(real_exec, bundle_root, sizeof(bundle_root))) {
        (void)setenv(HIMALAYA_ENV_APP_BUNDLE_ROOT, bundle_root, 1);
    }

    char dylib_path[4096];
    dylib_path[0] = '\0';
    const char *env_dylib = getenv(HIMALAYA_ENV_DYLIB_PATH);
    bool env_dylib_was_set = (env_dylib != NULL && env_dylib[0] != '\0');
    if (file_exists(env_dylib)) {
        strncpy(dylib_path, env_dylib, sizeof(dylib_path) - 1);
        dylib_path[sizeof(dylib_path) - 1] = '\0';
    } else {
        char cand1[4096];
        snprintf(cand1, sizeof(cand1), "%s/../Resources/libhimalaya_proxy.dylib", exec_dir);
        char cand2[4096];
        snprintf(cand2, sizeof(cand2), "%s/libhimalaya_proxy.dylib", exec_dir);
        if (file_exists(cand1)) {
            strncpy(dylib_path, cand1, sizeof(dylib_path) - 1);
        } else if (file_exists(cand2)) {
            strncpy(dylib_path, cand2, sizeof(dylib_path) - 1);
        }
        dylib_path[sizeof(dylib_path) - 1] = '\0';
    }

    if (dylib_path[0] != '\0') {
        char real_dylib[4096];
        if (realpath(dylib_path, real_dylib) != NULL) {
            strncpy(dylib_path, real_dylib, sizeof(dylib_path) - 1);
            dylib_path[sizeof(dylib_path) - 1] = '\0';
        }
        if (!env_dylib_was_set) {
            (void)setenv(HIMALAYA_ENV_DYLIB_PATH, dylib_path, 1);
        }
        const char *existing_dyld = getenv("DYLD_INSERT_LIBRARIES");
        if (existing_dyld != NULL && existing_dyld[0] != '\0') {
            if (!dyld_list_contains(existing_dyld, dylib_path)) {
                char merged[8192];
                snprintf(merged, sizeof(merged), "%s:%s", dylib_path, existing_dyld);
                (void)setenv("DYLD_INSERT_LIBRARIES", merged, 1);
            }
        } else {
            (void)setenv("DYLD_INSERT_LIBRARIES", dylib_path, 1);
        }
    }

    /* 5. Resolve target binary */
    char target_bin[4096];
    const char *env_target = getenv(HIMALAYA_ENV_TARGET_BIN);
    if (env_target != NULL && env_target[0] != '\0') {
        strncpy(target_bin, env_target, sizeof(target_bin) - 1);
        target_bin[sizeof(target_bin) - 1] = '\0';
    } else {
        snprintf(target_bin, sizeof(target_bin), "%s.real", real_exec);
    }

    if (!file_exists(target_bin)) {
        char msg[4608];
        snprintf(msg, sizeof(msg), "Target binary missing: %s", target_bin);
        fprintf(stderr, "[HimalayaGateLauncher] %s\n", msg);
        write_gate_last_error(env_dir, launch_id, 74, "target_missing", proxy_host, socks_port, msg);
        return 74;
    }

    /* 6. Assemble argv (prepend Chromium flags before argv[1], unless skipped or ELECTRON_RUN_AS_NODE) */
    bool skip_chromium = himalaya_env_flag_enabled(HIMALAYA_ENV_SKIP_CHROMIUM_FLAGS) ||
                         himalaya_env_flag_enabled("ELECTRON_RUN_AS_NODE");
    bool block_udp = himalaya_env_flag_enabled(HIMALAYA_ENV_BLOCK_UDP);

    char flag_proxy[320];
    char bypass_list[4096];
    char flag_bypass[4200];
    flag_proxy[0] = '\0';
    flag_bypass[0] = '\0';

    if (!skip_chromium && socks_port > 0) {
        if (is_v6) {
            snprintf(flag_proxy, sizeof(flag_proxy), "--proxy-server=socks5://[%s]:%u", proxy_host, (unsigned)socks_port);
        } else {
            snprintf(flag_proxy, sizeof(flag_proxy), "--proxy-server=socks5://%s:%u", proxy_host, (unsigned)socks_port);
        }
        build_semicolon_bypass(no_proxy, bypass_list, sizeof(bypass_list));
        snprintf(flag_bypass, sizeof(flag_bypass), "--proxy-bypass-list=%s", bypass_list);
    }

    size_t max_args = (size_t)argc + 8;
    char **new_argv = (char **)calloc(max_args, sizeof(char *));
    if (new_argv == NULL) {
        return 75;
    }

    size_t idx = 0;
    new_argv[idx++] = target_bin;
    if (flag_proxy[0] != '\0') {
        new_argv[idx++] = flag_proxy;
        new_argv[idx++] = flag_bypass;
    }
    /* Inject QUIC/WebRTC UDP disable flags ONLY when HIMALAYA_BLOCK_UDP=1 */
    if (!skip_chromium && block_udp) {
        new_argv[idx++] = (char *)"--disable-quic";
        new_argv[idx++] = (char *)"--force-webrtc-ip-handling-policy=disable_non_proxied_udp";
    }
    for (int i = 1; i < argc; i++) {
        new_argv[idx++] = argv[i];
    }
    new_argv[idx] = NULL;

    execv(target_bin, new_argv);
    int exec_err = errno;
    char msg[4608];
    snprintf(msg, sizeof(msg), "execv(%s) failed: %s", target_bin, strerror(exec_err));
    fprintf(stderr, "[HimalayaGateLauncher] %s\n", msg);
    write_gate_last_error(env_dir, launch_id, 76, "exec_failed", proxy_host, socks_port, msg);
    free(new_argv);
    return 76;
}
