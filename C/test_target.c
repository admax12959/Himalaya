#include "proxy_common.h"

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

static int run_dump_args(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        printf("ARG:%s\n", argv[i]);
    }
    const char *keys[] = {
        "ALL_PROXY", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
        "HIMALAYA_PROXY_HOST", "HIMALAYA_PROXY_PORT", "HIMALAYA_BLOCK_UDP", "DYLD_INSERT_LIBRARIES"
    };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        const char *v = getenv(keys[i]);
        printf("ENV:%s=%s\n", keys[i], v != NULL ? v : "");
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "--dump-args") == 0) {
        return run_dump_args(argc, argv);
    }
    if (argc >= 4 && strcmp(argv[1], "--tcp") == 0) {
        return run_tcp(argv[2], himalaya_parse_port(argv[3]));
    }
    if (argc >= 4 && strcmp(argv[1], "--resolve-tcp") == 0) {
        return run_resolve_tcp(argv[2], argv[3]);
    }
    if (argc >= 4 && strcmp(argv[1], "--udp") == 0) {
        return run_udp(argv[2], himalaya_parse_port(argv[3]));
    }
    fprintf(stderr, "Usage: himalaya_test_target [--tcp ip port | --resolve-tcp host port | --udp ip port | --dump-args]\n");
    return 1;
}
