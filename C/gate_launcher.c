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
 * - When pre-launch gate is enabled, runs SOCKS5 handshake probe and fails closed.
 * - Injects DYLD_INSERT_LIBRARIES + proxy env + Chromium flags (UDP flags only when HIMALAYA_BLOCK_UDP=1).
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

    char line[4096];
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

    if (orig_fl >= 0) {
        (void)fcntl(fd, F_SETFL, orig_fl & ~O_NONBLOCK);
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
    char *exec_dir = dirname(exec_dir_buf);

    /* 1. Load external proxy.env first (hot update without touching signed bundle) */
    const char *explicit_env_file = getenv(HIMALAYA_ENV_FILE);
    bool loaded_env = false;
    if (explicit_env_file != NULL && explicit_env_file[0] != '\0') {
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

    const char *proxy_host = getenv(HIMALAYA_ENV_PROXY_HOST);
    if (proxy_host == NULL || proxy_host[0] == '\0') {
        proxy_host = "127.0.0.1";
    }
    uint16_t socks_port = himalaya_parse_port(getenv(HIMALAYA_ENV_PROXY_PORT));
    uint16_t http_port = himalaya_parse_port(getenv(HIMALAYA_ENV_HTTP_PORT));
    uint16_t https_port = himalaya_parse_port(getenv(HIMALAYA_ENV_HTTPS_PORT));
    if (http_port == 0) {
        http_port = socks_port;
    }
    if (https_port == 0) {
        https_port = http_port;
    }

    /* 2. Pre-launch fail-closed gate */
    if (himalaya_env_flag_enabled(HIMALAYA_ENV_GATE_ENABLED)) {
        if (socks_port == 0) {
            fprintf(stderr, "[HimalayaGateLauncher] Gate blocked: no SOCKS5 port configured\n");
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
            fprintf(
                stderr,
                "[HimalayaGateLauncher] Pre-launch gate blocked launch (host=%s port=%u reason=%d)\n",
                proxy_host,
                (unsigned)socks_port,
                reason
            );
            if (reason == HIMALAYA_PROBE_HTTP_ONLY) {
                return 72;
            }
            if (reason == HIMALAYA_PROBE_AUTH_REQUIRED) {
                return 73;
            }
            return 71;
        }
    }

    /* 3. Export standard proxy environment variables */
    if (socks_port > 0) {
        char socks_url[256];
        char http_url[256];
        char https_url[256];
        bool is_v6 = strchr(proxy_host, ':') != NULL && proxy_host[0] != '[';
        if (is_v6) {
            snprintf(socks_url, sizeof(socks_url), "socks5h://[%s]:%u", proxy_host, (unsigned)socks_port);
            snprintf(http_url, sizeof(http_url), "http://[%s]:%u", proxy_host, (unsigned)http_port);
            snprintf(https_url, sizeof(https_url), "http://[%s]:%u", proxy_host, (unsigned)https_port);
        } else {
            snprintf(socks_url, sizeof(socks_url), "socks5h://%s:%u", proxy_host, (unsigned)socks_port);
            snprintf(http_url, sizeof(http_url), "http://%s:%u", proxy_host, (unsigned)http_port);
            snprintf(https_url, sizeof(https_url), "http://%s:%u", proxy_host, (unsigned)https_port);
        }
        (void)setenv("ALL_PROXY", socks_url, 1);
        (void)setenv("all_proxy", socks_url, 1);
        (void)setenv("HTTP_PROXY", http_url, 1);
        (void)setenv("http_proxy", http_url, 1);
        (void)setenv("HTTPS_PROXY", https_url, 1);
        (void)setenv("https_proxy", https_url, 1);
    }

    const char *no_proxy = getenv(HIMALAYA_ENV_NO_PROXY);
    if (no_proxy != NULL && no_proxy[0] != '\0') {
        (void)setenv("NO_PROXY", no_proxy, 1);
        (void)setenv("no_proxy", no_proxy, 1);
    }

    /* 4. Locate & inject libhimalaya_proxy.dylib */
    char dylib_path[4096];
    dylib_path[0] = '\0';
    const char *env_dylib = getenv(HIMALAYA_ENV_DYLIB_PATH);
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
        const char *existing_dyld = getenv("DYLD_INSERT_LIBRARIES");
        if (existing_dyld != NULL && existing_dyld[0] != '\0') {
            if (strstr(existing_dyld, dylib_path) == NULL) {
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
        fprintf(stderr, "[HimalayaGateLauncher] Target binary missing: %s\n", target_bin);
        return 74;
    }

    /* 6. Assemble argv (inject Chromium flags unless explicitly skipped) */
    bool skip_chromium = himalaya_env_flag_enabled(HIMALAYA_ENV_SKIP_CHROMIUM_FLAGS);
    bool block_udp = himalaya_env_flag_enabled(HIMALAYA_ENV_BLOCK_UDP);

    char flag_proxy[300];
    char flag_bypass[2048];
    char bypass_list[1900];
    flag_proxy[0] = '\0';
    flag_bypass[0] = '\0';

    if (!skip_chromium && socks_port > 0) {
        bool is_v6 = strchr(proxy_host, ':') != NULL && proxy_host[0] != '[';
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
    for (int i = 1; i < argc; i++) {
        new_argv[idx++] = argv[i];
    }
    if (flag_proxy[0] != '\0') {
        new_argv[idx++] = flag_proxy;
        new_argv[idx++] = flag_bypass;
    }
    /* Inject QUIC/WebRTC UDP disable flags ONLY when HIMALAYA_BLOCK_UDP=1 */
    if (!skip_chromium && block_udp) {
        new_argv[idx++] = (char *)"--disable-quic";
        new_argv[idx++] = (char *)"--force-webrtc-ip-handling-policy=disable_non_proxied_udp";
    }
    new_argv[idx] = NULL;

    execv(target_bin, new_argv);
    fprintf(stderr, "[HimalayaGateLauncher] execv(%s) failed: %s\n", target_bin, strerror(errno));
    free(new_argv);
    return 76;
}
