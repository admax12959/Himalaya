#include "proxy_common.h"

#include <crt_externs.h>
#include <spawn.h>
#include <sys/event.h>
#include <sys/uio.h>
#include <sys/wait.h>

/*
 * himalaya_test_target
 * Sandboxed MockTarget binary used exclusively by HimalayaE2ETests.
 */

static int run_tcp(const char *ip, uint16_t port) {
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_len = (uint8_t)sizeof(sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(port);
    if (inet_pton(AF_INET, ip, &sin.sin_addr) != 1) {
        fprintf(stderr, "invalid ipv4: %s\n", ip);
        return 2;
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket");
        return 3;
    }
    himalaya_set_nosigpipe(fd);

    if (connect(fd, (const struct sockaddr *)&sin, (socklen_t)sizeof(sin)) != 0) {
        fprintf(stderr, "connect failed errno=%d\n", errno);
        (void)close(fd);
        return 4;
    }

    const char *msg = "HIMALAYA_PING\n";
    if (himalaya_send_all(fd, (const uint8_t *)msg, strlen(msg), 3000) != 0) {
        fprintf(stderr, "send failed errno=%d\n", errno);
        (void)close(fd);
        return 5;
    }

    char buf[512];
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    (void)close(fd);
    if (n <= 0) {
        fprintf(stderr, "recv failed n=%zd errno=%d\n", n, errno);
        return 6;
    }
    buf[n] = '\0';
    printf("%s", buf);
    return 0;
}

static int run_tcp_v4mapped(const char *ip, uint16_t port) {
    struct in_addr v4;
    if (inet_pton(AF_INET, ip, &v4) != 1) {
        fprintf(stderr, "invalid ipv4: %s\n", ip);
        return 2;
    }

    struct sockaddr_in6 sin6;
    memset(&sin6, 0, sizeof(sin6));
    sin6.sin6_len = (uint8_t)sizeof(sin6);
    sin6.sin6_family = AF_INET6;
    sin6.sin6_port = htons(port);
    sin6.sin6_addr.s6_addr[10] = 0xFF;
    sin6.sin6_addr.s6_addr[11] = 0xFF;
    memcpy(&sin6.sin6_addr.s6_addr[12], &v4.s_addr, 4);

    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket");
        return 3;
    }
    himalaya_set_nosigpipe(fd);
    int zero = 0;
    (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, (socklen_t)sizeof(zero));

    if (connect(fd, (const struct sockaddr *)&sin6, (socklen_t)sizeof(sin6)) != 0) {
        fprintf(stderr, "v4mapped connect failed errno=%d\n", errno);
        (void)close(fd);
        return 4;
    }

    const char *msg = "HIMALAYA_PING\n";
    if (himalaya_send_all(fd, (const uint8_t *)msg, strlen(msg), 3000) != 0) {
        fprintf(stderr, "send failed errno=%d\n", errno);
        (void)close(fd);
        return 5;
    }

    char buf[512];
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    (void)close(fd);
    if (n <= 0) {
        fprintf(stderr, "recv failed n=%zd errno=%d\n", n, errno);
        return 6;
    }
    buf[n] = '\0';
    printf("%s", buf);
    return 0;
}

static int run_resolve_tcp(const char *host, const char *port_str) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    int gai = getaddrinfo(host, port_str, &hints, &res);
    if (gai != 0 || res == NULL) {
        fprintf(stderr, "getaddrinfo failed: %s\n", gai_strerror(gai));
        return 10;
    }

    int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (fd < 0) {
        freeaddrinfo(res);
        return 11;
    }
    himalaya_set_nosigpipe(fd);

    int rc = connect(fd, res->ai_addr, res->ai_addrlen);
    freeaddrinfo(res);
    if (rc != 0) {
        fprintf(stderr, "resolve connect failed errno=%d\n", errno);
        (void)close(fd);
        return 12;
    }

    const char *msg = "HIMALAYA_FAKEIP_PING\n";
    if (himalaya_send_all(fd, (const uint8_t *)msg, strlen(msg), 3000) != 0) {
        (void)close(fd);
        return 13;
    }

    char buf[512];
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    (void)close(fd);
    if (n <= 0) {
        return 14;
    }
    buf[n] = '\0';
    printf("%s", buf);
    return 0;
}

static int run_v4mapped_fakeip(const char *host, const char *port_str) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_CANONNAME;

    struct addrinfo *res = NULL;
    int gai = getaddrinfo(host, port_str, &hints, &res);
    if (gai != 0 || res == NULL) {
        fprintf(stderr, "getaddrinfo failed: %s\n", gai_strerror(gai));
        return 30;
    }
    if (res->ai_family != AF_INET) {
        fprintf(stderr, "expected AF_INET FakeIP, got family=%d\n", res->ai_family);
        freeaddrinfo(res);
        return 31;
    }

    if (res->ai_canonname != NULL) {
        printf("CANONNAME:%s\n", res->ai_canonname);
    }

    const struct sockaddr_in *sin = (const struct sockaddr_in *)res->ai_addr;
    struct sockaddr_in6 dest6;
    memset(&dest6, 0, sizeof(dest6));
    dest6.sin6_len = (uint8_t)sizeof(dest6);
    dest6.sin6_family = AF_INET6;
    dest6.sin6_port = sin->sin_port;
    dest6.sin6_addr.s6_addr[10] = 0xFF;
    dest6.sin6_addr.s6_addr[11] = 0xFF;
    memcpy(&dest6.sin6_addr.s6_addr[12], &sin->sin_addr.s_addr, 4);
    freeaddrinfo(res);

    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket(AF_INET6)");
        return 32;
    }
    himalaya_set_nosigpipe(fd);

    int zero = 0;
    if (setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, (socklen_t)sizeof(zero)) != 0) {
        perror("setsockopt(IPV6_V6ONLY)");
        (void)close(fd);
        return 33;
    }

    int orig_fl = fcntl(fd, F_GETFL, 0);
    if (orig_fl < 0 || fcntl(fd, F_SETFL, orig_fl | O_NONBLOCK) != 0) {
        perror("fcntl(O_NONBLOCK)");
        (void)close(fd);
        return 34;
    }

    int kq = kqueue();
    if (kq < 0) {
        perror("kqueue");
        (void)close(fd);
        return 35;
    }

    /* Register kqueue knotes BEFORE connect() — dup2() would silently destroy them in XNU */
    struct kevent reg[2];
    EV_SET(&reg[0], (uintptr_t)fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, NULL);
    EV_SET(&reg[1], (uintptr_t)fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
    if (kevent(kq, reg, 2, NULL, 0, NULL) < 0) {
        perror("kevent(register)");
        (void)close(kq);
        (void)close(fd);
        return 36;
    }

    int rc = connect(fd, (const struct sockaddr *)&dest6, (socklen_t)sizeof(dest6));
    if (rc < 0 && errno != EINPROGRESS) {
        fprintf(stderr, "v4mapped fakeip connect failed errno=%d\n", errno);
        (void)close(kq);
        (void)close(fd);
        return 37;
    }

    /* Verify caller's O_NONBLOCK flag was preserved */
    int post_fl = fcntl(fd, F_GETFL, 0);
    if (post_fl < 0 || (post_fl & O_NONBLOCK) == 0) {
        fprintf(stderr, "O_NONBLOCK lost after connect\n");
        (void)close(kq);
        (void)close(fd);
        return 38;
    }

    /* Wait for EVFILT_WRITE on the ORIGINAL pre-connect knote */
    struct kevent ev;
    struct timespec ts;
    ts.tv_sec = 2;
    ts.tv_nsec = 0;
    int nev = kevent(kq, NULL, 0, &ev, 1, &ts);
    if (nev <= 0 || ev.filter != EVFILT_WRITE) {
        fprintf(stderr, "KQUEUE_BROKEN nev=%d filter=%d\n", nev, nev > 0 ? (int)ev.filter : 0);
        (void)close(kq);
        (void)close(fd);
        return 39;
    }

    const char *msg = "HIMALAYA_V4MAPPED_PING\n";
    if (himalaya_send_all(fd, (const uint8_t *)msg, strlen(msg), 3000) != 0) {
        fprintf(stderr, "v4mapped send failed errno=%d\n", errno);
        (void)close(kq);
        (void)close(fd);
        return 40;
    }

    /* Wait for EVFILT_READ on the ORIGINAL pre-connect knote */
    nev = kevent(kq, NULL, 0, &ev, 1, &ts);
    if (nev <= 0 || ev.filter != EVFILT_READ) {
        fprintf(stderr, "KQUEUE_READ_BROKEN nev=%d filter=%d\n", nev, nev > 0 ? (int)ev.filter : 0);
        (void)close(kq);
        (void)close(fd);
        return 41;
    }

    char buf[512];
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    (void)close(kq);
    (void)close(fd);
    if (n <= 0) {
        fprintf(stderr, "v4mapped recv failed n=%zd errno=%d\n", n, errno);
        return 43;
    }
    buf[n] = '\0';
    printf("KQUEUE_ALIVE=1\n");
    printf("%s", buf);
    return 0;
}

static int run_connectx(const char *ip, uint16_t port) {
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_len = (uint8_t)sizeof(sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(port);
    if (inet_pton(AF_INET, ip, &sin.sin_addr) != 1) {
        fprintf(stderr, "invalid ipv4: %s\n", ip);
        return 50;
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket");
        return 51;
    }
    himalaya_set_nosigpipe(fd);

    sa_endpoints_t endpoints;
    memset(&endpoints, 0, sizeof(endpoints));
    endpoints.sae_dstaddr = (const struct sockaddr *)&sin;
    endpoints.sae_dstaddrlen = (socklen_t)sizeof(sin);

    const char *msg = "HIMALAYA_CONNECTX_PING\n";
    struct iovec iov;
    iov.iov_base = (void *)msg;
    iov.iov_len = strlen(msg);

    size_t bytes_sent = 0;
    sae_connid_t connid = 0;
    int rc = connectx(
        fd,
        &endpoints,
        SAE_ASSOCID_ANY,
        CONNECT_DATA_IDEMPOTENT,
        &iov,
        1,
        &bytes_sent,
        &connid
    );
    if (rc != 0) {
        fprintf(stderr, "connectx failed errno=%d\n", errno);
        (void)close(fd);
        return 52;
    }

    char buf[512];
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    (void)close(fd);
    if (n <= 0) {
        fprintf(stderr, "connectx recv failed n=%zd errno=%d\n", n, errno);
        return 53;
    }
    buf[n] = '\0';
    printf("CONNECTX_SENT=%zu\n", bytes_sent);
    printf("%s", buf);
    return 0;
}

static int run_udp(const char *ip, uint16_t port) {
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_len = (uint8_t)sizeof(sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(port);
    if (inet_pton(AF_INET, ip, &sin.sin_addr) != 1) {
        return 20;
    }

    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        return 21;
    }

    const char *payload = "QUIC_TEST";
    ssize_t n = sendto(fd, payload, strlen(payload), 0, (const struct sockaddr *)&sin, (socklen_t)sizeof(sin));
    int saved_errno = errno;
    (void)close(fd);

    if (n < 0) {
        printf("UDP_BLOCKED errno=%d\n", saved_errno);
        return saved_errno == EACCES ? 42 : 22;
    }
    printf("UDP_SENT bytes=%zd\n", n);
    return 0;
}

static int run_udp_lan_dns(const char *ip, uint16_t port) {
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_len = (uint8_t)sizeof(sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(port);
    if (inet_pton(AF_INET, ip, &sin.sin_addr) != 1) {
        return 60;
    }

    const char *payload = "DNS_QUERY_TEST";

    int fd1 = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd1 < 0) {
        return 61;
    }
    ssize_t n1 = sendto(fd1, payload, strlen(payload), 0, (const struct sockaddr *)&sin, (socklen_t)sizeof(sin));
    int err1 = (n1 < 0) ? errno : 0;
    (void)close(fd1);

    int fd2 = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd2 < 0) {
        return 62;
    }
    int rc2 = connect(fd2, (const struct sockaddr *)&sin, (socklen_t)sizeof(sin));
    int err2 = (rc2 < 0) ? errno : 0;
    (void)close(fd2);

    int fd3 = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd3 < 0) {
        return 63;
    }
    sa_endpoints_t ep;
    memset(&ep, 0, sizeof(ep));
    ep.sae_dstaddr = (const struct sockaddr *)&sin;
    ep.sae_dstaddrlen = (socklen_t)sizeof(sin);
    int rc3 = connectx(fd3, &ep, SAE_ASSOCID_ANY, 0, NULL, 0, NULL, NULL);
    int err3 = (rc3 < 0) ? errno : 0;
    (void)close(fd3);

    if (n1 < 0 && err1 == EACCES && rc2 < 0 && err2 == EACCES && rc3 < 0 && err3 == EACCES) {
        printf("UDP_LAN_DNS_BLOCKED sendto=%d connect=%d connectx=%d\n", err1, err2, err3);
        return 42;
    }
    printf("UDP_LAN_DNS_LEAKED sendto_err=%d connect_err=%d connectx_err=%d\n", err1, err2, err3);
    return 64;
}

static int run_check_gai(const char *host, const char *port_str) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_CANONNAME;

    struct addrinfo *res = NULL;
    int gai = getaddrinfo(host, port_str, &hints, &res);
    if (gai != 0 || res == NULL) {
        fprintf(stderr, "getaddrinfo(AI_CANONNAME) failed: %s\n", gai_strerror(gai));
        return 70;
    }

    char ip_str[INET_ADDRSTRLEN] = "";
    if (res->ai_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)res->ai_addr;
        (void)inet_ntop(AF_INET, &sin->sin_addr, ip_str, sizeof(ip_str));
    }
    printf("CANONNAME:%s\n", res->ai_canonname != NULL ? res->ai_canonname : "");
    printf("FAKEIP:%s\n", ip_str);
    freeaddrinfo(res);

    struct addrinfo hints6;
    memset(&hints6, 0, sizeof(hints6));
    hints6.ai_family = AF_INET6;
    hints6.ai_socktype = SOCK_STREAM;
    struct addrinfo *res6 = NULL;
    int gai6 = getaddrinfo(host, port_str, &hints6, &res6);
    if (res6 != NULL) {
        freeaddrinfo(res6);
    }
    printf("V6_GAI_RC:%d\n", gai6);
    printf("V6_EAI_NONAME:%d\n", gai6 == EAI_NONAME ? 1 : 0);
    return 0;
}

static int run_dump_args(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        printf("ARG:%s\n", argv[i]);
    }
    const char *keys[] = {
        "ALL_PROXY", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
        "HIMALAYA_PROXY_HOST", "HIMALAYA_PROXY_PORT", "HIMALAYA_HTTP_PORT", "HIMALAYA_HTTPS_PORT",
        "HIMALAYA_BLOCK_UDP", "DYLD_INSERT_LIBRARIES", "ELECTRON_RUN_AS_NODE"
    };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        const char *v = getenv(keys[i]);
        printf("ENV:%s=%s\n", keys[i], v != NULL ? v : "");
    }
    return 0;
}

static void print_json_escaped(const char *s) {
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p != '\0'; p++) {
        unsigned char c = *p;
        if (c == '"') {
            fputs("\\\"", stdout);
        } else if (c == '\\') {
            fputs("\\\\", stdout);
        } else if (c == '\b') {
            fputs("\\b", stdout);
        } else if (c == '\f') {
            fputs("\\f", stdout);
        } else if (c == '\n') {
            fputs("\\n", stdout);
        } else if (c == '\r') {
            fputs("\\r", stdout);
        } else if (c == '\t') {
            fputs("\\t", stdout);
        } else if (c < 0x20u) {
            printf("\\u%04x", (unsigned)c);
        } else {
            putchar((int)c);
        }
    }
    putchar('"');
}

static int run_dump_dyld(void) {
    const char *dyld = getenv("DYLD_INSERT_LIBRARIES");
    const char *all_proxy = getenv("ALL_PROXY");
    fputs("{\"DYLD_INSERT_LIBRARIES\":", stdout);
    print_json_escaped(dyld != NULL ? dyld : "UNSET");
    fputs(",\"ALL_PROXY\":", stdout);
    print_json_escaped(all_proxy != NULL ? all_proxy : "UNSET");
    fputs("}\n", stdout);
    (void)fflush(stdout);
    return 0;
}

static int wait_child_exit_code(pid_t pid) {
    int status = 0;
    for (;;) {
        pid_t w = waitpid(pid, &status, 0);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            fprintf(stderr, "waitpid failed errno=%d\n", errno);
            return 98;
        }
        break;
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return 99;
}

static int run_spawn_env(const char *mode, const char *target, int extra_argc, char **extra_argv) {
    size_t child_argc = (size_t)extra_argc + 1u;
    char **child_argv = (char **)calloc(child_argc + 1u, sizeof(char *));
    if (child_argv == NULL) {
        return 90;
    }
    child_argv[0] = (char *)target;
    for (int i = 0; i < extra_argc; i++) {
        child_argv[i + 1] = extra_argv[i];
    }
    child_argv[child_argc] = NULL;

    char ***env_ptr = _NSGetEnviron();
    char **cur_env = (env_ptr != NULL) ? *env_ptr : NULL;

    (void)fflush(stdout);
    (void)fflush(stderr);

    if (strcmp(mode, "posix_spawn") == 0 || strcmp(mode, "posix_spawn_null_env") == 0) {
        char *const *spawn_env = (strcmp(mode, "posix_spawn_null_env") == 0) ? NULL : cur_env;
        pid_t pid = 0;
        int rc = posix_spawn(&pid, target, NULL, NULL, child_argv, spawn_env);
        free(child_argv);
        if (rc != 0) {
            fprintf(stderr, "%s(%s) failed: %d (%s)\n", mode, target, rc, strerror(rc));
            return 91;
        }
        return wait_child_exit_code(pid);
    }

    if (strcmp(mode, "posix_spawnp") == 0 || strcmp(mode, "posix_spawnp_null_env") == 0) {
        char *const *spawn_env = (strcmp(mode, "posix_spawnp_null_env") == 0) ? NULL : cur_env;
        pid_t pid = 0;
        int rc = posix_spawnp(&pid, target, NULL, NULL, child_argv, spawn_env);
        free(child_argv);
        if (rc != 0) {
            fprintf(stderr, "%s(%s) failed: %d (%s)\n", mode, target, rc, strerror(rc));
            return 92;
        }
        return wait_child_exit_code(pid);
    }

    if (strcmp(mode, "execve") == 0 ||
        strcmp(mode, "execve_null_env") == 0 ||
        strcmp(mode, "execv") == 0 ||
        strcmp(mode, "execvp") == 0 ||
        strcmp(mode, "execvP") == 0) {
        pid_t pid = fork();
        if (pid < 0) {
            int err = errno;
            free(child_argv);
            fprintf(stderr, "fork failed: %d (%s)\n", err, strerror(err));
            return 93;
        }
        if (pid == 0) {
            if (strcmp(mode, "execve") == 0) {
                (void)execve(target, child_argv, cur_env);
            } else if (strcmp(mode, "execve_null_env") == 0) {
                (void)execve(target, child_argv, NULL);
            } else if (strcmp(mode, "execv") == 0) {
                (void)execv(target, child_argv);
            } else if (strcmp(mode, "execvp") == 0) {
                (void)execvp(target, child_argv);
            } else {
                const char *sp = getenv("PATH");
                (void)execvP(target, sp != NULL ? sp : "/usr/bin:/bin", child_argv);
            }
            _exit(127);
        }
        free(child_argv);
        return wait_child_exit_code(pid);
    }

    free(child_argv);
    fprintf(stderr, "unknown spawn-env mode: %s\n", mode);
    return 94;
}

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "dump-dyld") == 0 || strcmp(argv[i], "--dump-dyld") == 0) {
            return run_dump_dyld();
        }
        if ((strcmp(argv[i], "spawn-env") == 0 || strcmp(argv[i], "--spawn-env") == 0) && i + 2 < argc) {
            return run_spawn_env(
                argv[i + 1],
                argv[i + 2],
                argc - (i + 3),
                (i + 3 < argc) ? &argv[i + 3] : NULL
            );
        }
        if (strcmp(argv[i], "--dump-args") == 0) {
            return run_dump_args(argc, argv);
        }
        if (strcmp(argv[i], "--tcp") == 0 && i + 2 < argc) {
            return run_tcp(argv[i + 1], himalaya_parse_port(argv[i + 2]));
        }
        if (strcmp(argv[i], "--tcp-v4mapped") == 0 && i + 2 < argc) {
            return run_tcp_v4mapped(argv[i + 1], himalaya_parse_port(argv[i + 2]));
        }
        if (strcmp(argv[i], "--resolve-tcp") == 0 && i + 2 < argc) {
            return run_resolve_tcp(argv[i + 1], argv[i + 2]);
        }
        if (strcmp(argv[i], "--v4mapped-fakeip") == 0 && i + 2 < argc) {
            return run_v4mapped_fakeip(argv[i + 1], argv[i + 2]);
        }
        if (strcmp(argv[i], "--connectx") == 0 && i + 2 < argc) {
            return run_connectx(argv[i + 1], himalaya_parse_port(argv[i + 2]));
        }
        if (strcmp(argv[i], "--udp") == 0 && i + 2 < argc) {
            return run_udp(argv[i + 1], himalaya_parse_port(argv[i + 2]));
        }
        if (strcmp(argv[i], "--udp-lan-dns") == 0 && i + 2 < argc) {
            return run_udp_lan_dns(argv[i + 1], himalaya_parse_port(argv[i + 2]));
        }
        if (strcmp(argv[i], "--check-gai") == 0 && i + 2 < argc) {
            return run_check_gai(argv[i + 1], argv[i + 2]);
        }
    }
    fprintf(
        stderr,
        "Usage: himalaya_test_target [--tcp ip port | --tcp-v4mapped ip port | --resolve-tcp host port | "
        "--v4mapped-fakeip host port | --connectx ip port | --udp ip port | --udp-lan-dns ip port | "
        "--check-gai host port | --dump-args | dump-dyld | spawn-env mode target [args...]]\n"
    );
    return 1;
}
