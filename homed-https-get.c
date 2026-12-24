#define _GNU_SOURCE

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <netdb.h>
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/x509v3.h>

#define TIMEOUT_SEC 15
#define MAX_REDIRECTS 5

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} Buf;

static int buf_add(Buf *b, const char *p, size_t n)
{
    if (b->len + n + 1 > b->cap) {
        size_t cap = b->cap ? b->cap : 4096;
        while (cap < b->len + n + 1)
            cap *= 2;
        char *d = realloc(b->data, cap);
        if (!d)
            return -1;
        b->data = d;
        b->cap = cap;
    }
    memcpy(b->data + b->len, p, n);
    b->len += n;
    b->data[b->len] = 0;
    return 0;
}

static void buf_free(Buf *b)
{
    free(b->data);
    b->data = NULL;
    b->len = b->cap = 0;
}

static int find_header_end(const char *raw, size_t len, size_t *pos)
{
    for (size_t i = 0; i + 3 < len; i++) {
        if (raw[i] == '\r' && raw[i + 1] == '\n' && raw[i + 2] == '\r' && raw[i + 3] == '\n') {
            *pos = i + 4;
            return 0;
        }
    }
    return -1;
}

static int header_has(const char *headers, const char *name, const char *value)
{
    size_t nlen = strlen(name);
    const char *p = headers;
    while (p && *p) {
        const char *e = strstr(p, "\r\n");
        if (!e)
            e = p + strlen(p);
        if ((size_t)(e - p) >= nlen && strncasecmp(p, name, nlen) == 0 && p[nlen] == ':') {
            const char *v = p + nlen + 1;
            while (v < e && (*v == ' ' || *v == '\t'))
                v++;
            if (!value)
                return 1;
            if ((size_t)(e - v) >= strlen(value) && strncasecmp(v, value, strlen(value)) == 0)
                return 1;
        }
        p = *e ? e + 2 : NULL;
    }
    return 0;
}

static char *header_value(const char *headers, const char *name)
{
    size_t nlen = strlen(name);
    const char *p = headers;
    while (p && *p) {
        const char *e = strstr(p, "\r\n");
        if (!e)
            e = p + strlen(p);
        if ((size_t)(e - p) >= nlen && strncasecmp(p, name, nlen) == 0 && p[nlen] == ':') {
            const char *v = p + nlen + 1;
            while (v < e && (*v == ' ' || *v == '\t'))
                v++;
            size_t l = (size_t)(e - v);
            char *s = malloc(l + 1);
            if (!s)
                return NULL;
            memcpy(s, v, l);
            s[l] = 0;
            return s;
        }
        p = *e ? e + 2 : NULL;
    }
    return NULL;
}

static int decode_chunked(const char *src, size_t len, Buf *out)
{
    size_t pos = 0;
    while (pos < len) {
        const char *eol = memmem(src + pos, len - pos, "\r\n", 2);
        if (!eol)
            return -1;
        size_t l = (size_t)(eol - (src + pos));
        char tmp[32];
        if (l >= sizeof(tmp))
            return -1;
        memcpy(tmp, src + pos, l);
        tmp[l] = 0;
        char *end = NULL;
        unsigned long sz = strtoul(tmp, &end, 16);
        if (end == tmp)
            return -1;
        pos = (size_t)(eol - src) + 2;
        if (sz == 0)
            break;
        if (pos + sz > len)
            return -1;
        if (buf_add(out, src + pos, sz) < 0)
            return -1;
        pos += sz;
        if (pos + 2 <= len && src[pos] == '\r' && src[pos + 1] == '\n')
            pos += 2;
    }
    return 0;
}

static SSL_CTX *make_ctx(void)
{
    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (!ctx)
        return NULL;
    SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
    if (SSL_CTX_load_verify_locations(ctx, "/etc/ssl/certs/ca-certificates.crt", NULL) != 1) {
        if (SSL_CTX_set_default_verify_paths(ctx) != 1) {
            SSL_CTX_free(ctx);
            return NULL;
        }
    }
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
    return ctx;
}

static int tcp_connect(const char *host, const char *port)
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
        struct timeval tv = { TIMEOUT_SEC, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        if (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0)
            break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

static int fetch(SSL_CTX *ctx, const char *url, int depth, Buf *out)
{
    if (depth > MAX_REDIRECTS) {
        fprintf(stderr, "too many redirects\n");
        return 1;
    }
    if (strncasecmp(url, "https://", 8) != 0) {
        fprintf(stderr, "only https:// supported\n");
        return 1;
    }

    const char *p = url + 8;
    const char *slash = strchr(p, '/');
    char host[256], port[16] = "443";
    if (slash) {
        size_t hl = (size_t)(slash - p);
        if (hl >= sizeof(host)) {
            fprintf(stderr, "host too long\n");
            return 1;
        }
        memcpy(host, p, hl);
        host[hl] = 0;
    } else {
        if (strlen(p) >= sizeof(host)) {
            fprintf(stderr, "host too long\n");
            return 1;
        }
        strcpy(host, p);
    }
    char *colon = strrchr(host, ':');
    if (colon) {
        *colon = 0;
        snprintf(port, sizeof(port), "%s", colon + 1);
    }
    const char *path = slash ? slash : "/";

    int fd = tcp_connect(host, port);
    if (fd < 0) {
        fprintf(stderr, "connect %s:%s: %s\n", host, port, strerror(errno));
        return 1;
    }

    SSL *ssl = SSL_new(ctx);
    if (!ssl) {
        close(fd);
        return 1;
    }
    SSL_set_fd(ssl, fd);
    SSL_set_tlsext_host_name(ssl, host);
    SSL_set1_host(ssl, host);

    if (SSL_connect(ssl) != 1) {
        fprintf(stderr, "TLS connect failed\n");
        ERR_print_errors_fp(stderr);
        SSL_free(ssl);
        close(fd);
        return 1;
    }
    if (SSL_get_verify_result(ssl) != X509_V_OK) {
        fprintf(stderr, "certificate verification failed\n");
        SSL_free(ssl);
        close(fd);
        return 1;
    }

    char req[2048];
    int rn = snprintf(req, sizeof(req),
        "GET %s HTTP/1.1\r\n"
        "Host: %s\r\n"
        "User-Agent: homed-https-get/1.0\r\n"
        "Accept: application/vnd.github+json\r\n"
        "Connection: close\r\n\r\n",
        path, host);
    if (SSL_write(ssl, req, rn) != rn) {
        fprintf(stderr, "send failed\n");
        SSL_free(ssl);
        close(fd);
        return 1;
    }

    Buf raw = {0};
    char tmp[4096];
    int n;
    while ((n = SSL_read(ssl, tmp, sizeof(tmp))) > 0) {
        if (buf_add(&raw, tmp, (size_t)n) < 0) {
            buf_free(&raw);
            SSL_free(ssl);
            close(fd);
            return 1;
        }
    }
    SSL_free(ssl);
    close(fd);

    if (!raw.data || raw.len == 0) {
        fprintf(stderr, "empty response\n");
        buf_free(&raw);
        return 1;
    }

    size_t body_pos = 0;
    if (find_header_end(raw.data, raw.len, &body_pos) != 0) {
        fprintf(stderr, "bad response\n");
        buf_free(&raw);
        return 1;
    }
    size_t hdr_len = body_pos - 4;
    char *headers = malloc(hdr_len + 1);
    if (!headers) {
        buf_free(&raw);
        return 1;
    }
    memcpy(headers, raw.data, hdr_len);
    headers[hdr_len] = 0;

    int code = 0;
    char httpver[16];
    if (sscanf(headers, "%15s %d", httpver, &code) != 2 || code == 0) {
        fprintf(stderr, "bad status line\n");
        free(headers);
        buf_free(&raw);
        return 1;
    }

    if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
        char *loc = header_value(headers, "Location");
        if (loc && strncasecmp(loc, "https://", 8) == 0) {
            int rc = fetch(ctx, loc, depth + 1, out);
            free(loc);
            free(headers);
            buf_free(&raw);
            return rc;
        }
        free(loc);
    }

    if (code < 200 || code >= 300) {
        fprintf(stderr, "HTTP %d\n", code);
        free(headers);
        buf_free(&raw);
        return 2;
    }

    const char *body = raw.data + body_pos;
    size_t body_len = raw.len - body_pos;
    int rc = 0;
    if (header_has(headers, "Transfer-Encoding", "chunked")) {
        if (decode_chunked(body, body_len, out) != 0)
            rc = 1;
    } else {
        if (buf_add(out, body, body_len) < 0)
            rc = 1;
    }
    free(headers);
    buf_free(&raw);
    return rc;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s URL\n", argv[0]);
        return 1;
    }
    signal(SIGPIPE, SIG_IGN);
    alarm(TIMEOUT_SEC * 3);

    SSL_CTX *ctx = make_ctx();
    if (!ctx) {
        fprintf(stderr, "SSL_CTX init failed\n");
        ERR_print_errors_fp(stderr);
        return 1;
    }
    Buf out = {0};
    int rc = fetch(ctx, argv[1], 0, &out);
    SSL_CTX_free(ctx);
    if (rc == 0 && out.data)
        fwrite(out.data, 1, out.len, stdout);
    buf_free(&out);
    return rc;
}
