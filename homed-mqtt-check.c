#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <netdb.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <time.h>

typedef struct {
    unsigned char *data;
    size_t len;
    size_t cap;
} Buf;

static int buf_add(Buf *b, const void *p, size_t n)
{
    if (b->len + n > b->cap) {
        size_t cap = b->cap ? b->cap : 256;
        while (cap < b->len + n)
            cap *= 2;
        unsigned char *d = realloc(b->data, cap);
        if (!d)
            return -1;
        b->data = d;
        b->cap = cap;
    }
    memcpy(b->data + b->len, p, n);
    b->len += n;
    return 0;
}

static int buf_byte(Buf *b, unsigned char v)
{
    return buf_add(b, &v, 1);
}

static int buf_u16(Buf *b, unsigned v)
{
    unsigned char t[2] = { (unsigned char)(v >> 8), (unsigned char)(v & 0xff) };
    return buf_add(b, t, 2);
}

static int buf_str(Buf *b, const char *s)
{
    size_t n = strlen(s);
    if (n > 65535)
        return -1;
    if (buf_u16(b, (unsigned)n) < 0)
        return -1;
    return buf_add(b, s, n);
}

static int buf_remaining(Buf *b, size_t n)
{
    do {
        unsigned char d = (unsigned char)(n % 128);
        n /= 128;
        if (n)
            d |= 0x80;
        if (buf_byte(b, d) < 0)
            return -1;
    } while (n);
    return 0;
}

static int set_timeout(int fd, int ms)
{
    struct timeval tv;
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv)) < 0)
        return -1;
    if (setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv)) < 0)
        return -1;
    return 0;
}

static int connect_tcp(const char *host, const char *port)
{
    struct addrinfo hints, *res = NULL, *ai;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host, port, &hints, &res) != 0)
        return -1;
    int fd = -1;
    for (ai = res; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0)
            continue;
        set_timeout(fd, 4000);
        if (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0)
            break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

static int send_all(int fd, const unsigned char *p, size_t n)
{
    while (n > 0) {
        ssize_t r = send(fd, p, n, 0);
        if (r <= 0) {
            if (r < 0 && errno == EINTR)
                continue;
            return -1;
        }
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static int recv_exact(int fd, unsigned char *p, size_t n)
{
    while (n > 0) {
        ssize_t r = recv(fd, p, n, 0);
        if (r <= 0) {
            if (r < 0 && errno == EINTR)
                continue;
            return -1;
        }
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static int read_packet(int fd, unsigned char *type, unsigned char **payload, size_t *plen)
{
    unsigned char c;
    ssize_t r = recv(fd, &c, 1, 0);
    if (r != 1)
        return 0;
    size_t mult = 1, len = 0;
    for (int i = 0; i < 4; i++) {
        unsigned char b;
        if (recv_exact(fd, &b, 1) < 0)
            return 0;
        len += (size_t)(b & 0x7f) * mult;
        if (!(b & 0x80))
            break;
        mult *= 128;
        if (i == 3)
            return -1;
    }
    if (len > 1024 * 1024)
        return -1;
    unsigned char *buf = NULL;
    if (len > 0) {
        buf = malloc(len);
        if (!buf)
            return -1;
        if (recv_exact(fd, buf, len) < 0) {
            free(buf);
            return 0;
        }
    }
    *type = (unsigned char)(c >> 4);
    *payload = buf;
    *plen = len;
    return 1;
}

static int send_disconnect(int fd)
{
    unsigned char d[2] = { 0xE0, 0x00 };
    return send_all(fd, d, sizeof(d));
}

int main(int argc, char **argv)
{
    if (argc < 6) {
        fprintf(stderr, "usage: %s HOST PORT USER PASS PREFIX\n", argv[0]);
        return 2;
    }
    const char *host = argv[1];
    const char *port = argv[2];
    const char *user = argv[3];
    const char *pass = argv[4];
    const char *prefix = argv[5];
    if (!*prefix) {
        fprintf(stderr, "empty prefix\n");
        return 2;
    }

    signal(SIGPIPE, SIG_IGN);
    alarm(10);

    int fd = connect_tcp(host, port);
    if (fd < 0) {
        fprintf(stderr, "connect %s:%s: %s\n", host, port, strerror(errno));
        return 2;
    }

    Buf body = { 0 };
    Buf pkt = { 0 };
    char client_id[32];
    snprintf(client_id, sizeof(client_id), "homedchk-%ld", (long)getpid());

    unsigned char flags = 0x02;
    int has_user = (*user != 0);
    int has_pass = (*pass != 0);
    if (has_user || has_pass) {
        flags |= 0x80;
        has_user = 1;
    }
    if (has_pass)
        flags |= 0x40;

    if (buf_str(&body, "MQTT") < 0 ||
        buf_byte(&body, 4) < 0 ||
        buf_byte(&body, flags) < 0 ||
        buf_u16(&body, 10) < 0 ||
        buf_str(&body, client_id) < 0 ||
        (has_user && buf_str(&body, user) < 0) ||
        (has_pass && buf_str(&body, pass) < 0) ||
        buf_byte(&pkt, 0x10) < 0 ||
        buf_remaining(&pkt, body.len) < 0 ||
        buf_add(&pkt, body.data, body.len) < 0 ||
        send_all(fd, pkt.data, pkt.len) < 0) {
        fprintf(stderr, "failed to send CONNECT\n");
        free(body.data); free(pkt.data); close(fd);
        return 2;
    }
    free(body.data); free(pkt.data); body.data = NULL; pkt.data = NULL;

    unsigned char type = 0;
    unsigned char *payload = NULL;
    size_t plen = 0;
    int r = read_packet(fd, &type, &payload, &plen);
    if (r <= 0 || type != 2 || plen < 2) {
        fprintf(stderr, "no CONNACK\n");
        free(payload); close(fd);
        return 2;
    }
    if (payload[1] != 0) {
        fprintf(stderr, "CONNACK rc=%u\n", (unsigned)payload[1]);
        free(payload); close(fd);
        return 2;
    }
    free(payload); payload = NULL;

    char subtopic[1024];
    snprintf(subtopic, sizeof(subtopic), "%s/#", prefix);
    Buf subbody = { 0 };
    Buf subpkt = { 0 };
    if (buf_u16(&subbody, 1) < 0 ||
        buf_str(&subbody, subtopic) < 0 ||
        buf_byte(&subbody, 0) < 0 ||
        buf_byte(&subpkt, 0x82) < 0 ||
        buf_remaining(&subpkt, subbody.len) < 0 ||
        buf_add(&subpkt, subbody.data, subbody.len) < 0 ||
        send_all(fd, subpkt.data, subpkt.len) < 0) {
        fprintf(stderr, "failed to send SUBSCRIBE\n");
        free(subbody.data); free(subpkt.data); close(fd);
        return 2;
    }
    free(subbody.data); free(subpkt.data);

    int subacked = 0;
    int occupied = 0;
    char found_topic[512] = "";
    size_t prefix_len = strlen(prefix);
    int loops = 0;
    while (loops < 200) {
        set_timeout(fd, subacked ? 300 : 2000);
        payload = NULL;
        plen = 0;
        r = read_packet(fd, &type, &payload, &plen);
        if (r < 0)
            break;
        if (r == 0) {
            if (subacked)
                break;
            loops++;
            continue;
        }
        if (type == 3 && plen >= 2) {
            unsigned tl = ((unsigned)payload[0] << 8) | payload[1];
            if (tl <= plen - 2 && tl < sizeof(found_topic)) {
                char topic[512];
                memcpy(topic, payload + 2, tl);
                topic[tl] = 0;
                if (strncmp(topic, prefix, prefix_len) == 0 &&
                    strncmp(topic + prefix_len, "/service/", 9) == 0) {
                    size_t off = 2 + (size_t)tl;
                    size_t bodylen = plen > off ? plen - off : 0;
                    char *txt = malloc(bodylen + 1);
                    if (txt) {
                        memcpy(txt, payload + off, bodylen);
                        txt[bodylen] = 0;
                        if (strstr(txt, "online") && !strstr(txt, "offline")) {
                            int fresh = 1;
                            char *tp = strstr(txt, "\"timestamp\":");
                            if (tp) {
                                long long ts = strtoll(tp + 12, NULL, 10);
                                long long now = (long long)time(NULL);
                                if (ts > 0 && now - ts > 90)
                                    fresh = 0;
                            }
                            if (fresh) {
                                occupied = 1;
                                strncpy(found_topic, topic, sizeof(found_topic) - 1);
                                found_topic[sizeof(found_topic) - 1] = 0;
                            }
                        }
                        free(txt);
                    }
                }
            }
        } else if (type == 9 && plen >= 3) {
            if (payload[plen - 1] == 0x80) {
                fprintf(stderr, "SUBACK rejected\n");
                free(payload);
                send_disconnect(fd);
                close(fd);
                return 2;
            }
            subacked = 1;
        }
        free(payload);
        loops++;
        if (occupied)
            break;
    }

    send_disconnect(fd);
    close(fd);
    if (!subacked) {
        fprintf(stderr, "no SUBACK\n");
        return 2;
    }
    if (occupied) {
        printf("occupied %s\n", found_topic);
        return 1;
    }
    printf("free\n");
    return 0;
}
