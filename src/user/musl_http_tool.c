#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define CHECK(cond, msg)                                                      \
    do {                                                                      \
        if (!(cond)) {                                                        \
            fprintf(stderr, "[MUSL_HTTP_FAIL] %s (errno=%d)\n", (msg), errno); \
            return 1;                                                         \
        }                                                                     \
    } while (0)

static int connect_host(const char *ip, int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, ip, &sa.sin_addr) != 1) {
        close(fd);
        return -1;
    }
    if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int read_all(int fd, char *buf, size_t cap) {
    size_t off = 0;
    while (off + 1 < cap) {
        ssize_t n = read(fd, buf + off, cap - 1 - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) break;
        off += (size_t)n;
    }
    buf[off] = '\0';
    return (int)off;
}

int main(int argc, char **argv) {
    CHECK(argc >= 2, "usage: musl_http_tool <host_port>");
    int port = atoi(argv[1]);
    CHECK(port > 0 && port <= 65535, "valid port");

    /* 1. Outbound GET /api/info using musl sendmsg/recvmsg */
    {
        int fd = connect_host("10.0.3.2", port);
        CHECK(fd >= 0, "connect GET /api/info");

        const char part1[] = "GET /api/info HTTP/1.1\r\nHost: ";
        char part2[64];
        snprintf(part2, sizeof(part2), "10.0.3.2:%d\r\nConnection: close\r\n\r\n", port);
        struct iovec siov[2] = {
            { .iov_base = (void *)part1, .iov_len = sizeof(part1) - 1 },
            { .iov_base = part2, .iov_len = strlen(part2) },
        };
        struct msghdr smsg;
        memset(&smsg, 0, sizeof(smsg));
        smsg.msg_iov = siov;
        smsg.msg_iovlen = 2;
        ssize_t expected_tx = (ssize_t)((sizeof(part1) - 1) + strlen(part2));
        CHECK(sendmsg(fd, &smsg, 0) == expected_tx, "sendmsg GET");

        char rbuf1[256], rbuf2[1024];
        memset(rbuf1, 0, sizeof(rbuf1));
        memset(rbuf2, 0, sizeof(rbuf2));
        struct iovec riov[2] = {
            { .iov_base = rbuf1, .iov_len = sizeof(rbuf1) - 1 },
            { .iov_base = rbuf2, .iov_len = sizeof(rbuf2) - 1 },
        };
        struct msghdr rmsg;
        memset(&rmsg, 0, sizeof(rmsg));
        rmsg.msg_iov = riov;
        rmsg.msg_iovlen = 2;
        ssize_t rn = recvmsg(fd, &rmsg, 0);
        CHECK(rn > 0, "recvmsg GET");

        char combined[1400];
        size_t pos = 0;
        if (rn > 0) {
            size_t ur = (size_t)rn;
            size_t c1 = ur < riov[0].iov_len ? ur : riov[0].iov_len;
            memcpy(combined, rbuf1, c1);
            pos = c1;
            if (ur > c1) {
                size_t c2 = ur - c1;
                if (c2 > riov[1].iov_len) c2 = riov[1].iov_len;
                memcpy(combined + pos, rbuf2, c2);
                pos += c2;
            }
        }
        int tail_n = read_all(fd, combined + pos, sizeof(combined) - pos);
        CHECK(tail_n >= 0, "read remaining GET");
        pos += (size_t)tail_n;
        combined[pos] = '\0';
        close(fd);

        CHECK(strstr(combined, "200 OK") != NULL, "GET 200 OK");
        CHECK(strstr(combined, "tinux-http-harness") != NULL, "GET payload");
        printf("[MUSL_HTTP_S1] Outbound HTTP GET /api/info via sendmsg/recvmsg OK\n");
    }

    /* 2. Outbound POST /api/echo with half-close shutdown(SHUT_WR) */
    {
        int fd = connect_host("10.0.3.2", port);
        CHECK(fd >= 0, "connect POST /api/echo");
        const char body[] = "TINUX_MUSL_HTTP_ECHO_V1\n"; /* 24 bytes */
        char hdr[160];
        int hlen = snprintf(
            hdr, sizeof(hdr),
            "POST /api/echo HTTP/1.1\r\nHost: 10.0.3.2:%d\r\nConnection: close\r\n\r\n",
            port);
        CHECK(write(fd, hdr, (size_t)hlen) == hlen, "write POST hdr");
        CHECK(write(fd, body, sizeof(body) - 1) == (ssize_t)(sizeof(body) - 1), "write POST body");
        CHECK(shutdown(fd, SHUT_WR) == 0, "shutdown SHUT_WR");

        char resp[1024];
        CHECK(read_all(fd, resp, sizeof(resp)) > 0, "read POST resp");
        close(fd);

        CHECK(strstr(resp, "200 OK") != NULL, "POST 200 OK");
        CHECK(strstr(resp, "ECHO:TINUX_MUSL_HTTP_ECHO_V1\n") != NULL, "POST echo payload");
        printf("[MUSL_HTTP_S2] Outbound HTTP POST /api/echo & SHUT_WR OK\n");
    }

    /* 3. Multi-connection HTTP/1.1 server with host /trigger_inbound */
    {
        int srv = socket(AF_INET, SOCK_STREAM, 0);
        CHECK(srv >= 0, "socket server");
        int yes = 1;
        CHECK(setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) == 0, "SO_REUSEADDR");

        struct sockaddr_in laddr;
        memset(&laddr, 0, sizeof(laddr));
        laddr.sin_family = AF_INET;
        laddr.sin_port = htons(8080);
        laddr.sin_addr.s_addr = INADDR_ANY;
        CHECK(bind(srv, (struct sockaddr *)&laddr, sizeof(laddr)) == 0, "bind :8080");
        CHECK(listen(srv, 16) == 0, "listen :8080");

        int trig = connect_host("10.0.3.2", port);
        CHECK(trig >= 0, "connect /trigger_inbound");
        char treq[160];
        int tlen = snprintf(
            treq, sizeof(treq),
            "GET /trigger_inbound HTTP/1.1\r\nHost: 10.0.3.2:%d\r\nConnection: close\r\n\r\n",
            port);
        CHECK(write(trig, treq, (size_t)tlen) == tlen, "write /trigger_inbound");
        char tresp[512];
        CHECK(read_all(trig, tresp, sizeof(tresp)) > 0, "read /trigger_inbound");
        close(trig);
        CHECK(strstr(tresp, "200 OK") != NULL, "trigger 200 OK");

        int served = 0;
        while (served < 4) {
            struct pollfd pfd = { .fd = srv, .events = POLLIN, .revents = 0 };
            int pr = poll(&pfd, 1, 10000);
            CHECK(pr > 0 && (pfd.revents & POLLIN) != 0, "poll accept");
            int cli = accept(srv, NULL, NULL);
            CHECK(cli >= 0, "accept");

            char req[1024];
            ssize_t rlen = read(cli, req, sizeof(req) - 1);
            CHECK(rlen > 0, "read client req");
            req[rlen] = '\0';

            int worker_id = served;
            char *wp = strstr(req, "/worker/");
            if (wp != NULL) {
                worker_id = atoi(wp + 8);
            }

            char rbody[64];
            int rblen = snprintf(rbody, sizeof(rbody), "worker=%d;musl=ok;\n", worker_id);
            char reply[256];
            int reply_len = snprintf(
                reply, sizeof(reply),
                "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
                rblen, rbody);
            CHECK(write(cli, reply, (size_t)reply_len) == reply_len, "write client reply");
            close(cli);
            served++;
        }
        close(srv);
        printf("[MUSL_HTTP_S3] Multi-connection HTTP/1.1 server served=%d OK\n", served);
    }

    printf("[TINUX_MUSL_HTTP] ALL_TESTS_PASS\n");
    fflush(stdout);
    return 0;
}
