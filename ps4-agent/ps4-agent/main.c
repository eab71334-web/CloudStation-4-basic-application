/*
 * CloudStation Agent (PS4 homebrew, OpenOrbis toolchain).
 *
 * A tiny read-only HTTP server on the local network. The CloudStation host phone asks it for the
 * installed games (name, title id, cover) instead of guessing folders over FTP.
 *
 *   GET /ping            -> {"ok":true,...}
 *   GET /games           -> {"games":[{"titleId","name","icon"}],"roots":[...]}
 *   GET /icon/<TITLEID>  -> icon0.png of that game
 *   GET /ls?path=/user   -> directory names (diagnostics; only below /user, /system_data, /data)
 *
 * It only reads files. Nothing is written, nothing is sent anywhere else.
 * Open the app on the PS4, scan from the host phone, then close the app.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <fcntl.h>
#include <dirent.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

#define PORT 8765
#define MAX_GAMES 400

static const char *ROOTS[] = { "/user/appmeta", "/system_data/priv/appmeta", "/user/app", NULL };

typedef struct {
    char id[16];
    char name[160];
    char icon[200];
} Game;

static Game games[MAX_GAMES];
static int ngames = 0;
static char rootsSeen[600];

static unsigned char *read_file(const char *path, size_t *len, size_t cap)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    struct stat st;
    size_t size = 0;
    if (fstat(fd, &st) == 0 && st.st_size > 0) size = (size_t)st.st_size;
    if (size == 0 || size > cap) { close(fd); return NULL; }
    unsigned char *buf = (unsigned char *)malloc(size + 1);
    if (!buf) { close(fd); return NULL; }
    size_t got = 0;
    while (got < size) {
        ssize_t n = read(fd, buf + got, size - got);
        if (n <= 0) break;
        got += (size_t)n;
    }
    close(fd);
    buf[got] = 0;
    *len = got;
    return buf;
}

static unsigned int rd16(const unsigned char *p) { return p[0] | (p[1] << 8); }
static unsigned int rd32(const unsigned char *p) { return p[0] | (p[1] << 8) | (p[2] << 16) | ((unsigned int)p[3] << 24); }

/* Reads a string entry of a param.sfo. Returns 1 when found. */
static int sfo_get(const unsigned char *b, size_t len, const char *key, char *out, size_t outsz)
{
    if (len < 20 || b[0] != 0 || b[1] != 'P' || b[2] != 'S' || b[3] != 'F') return 0;
    unsigned int keyOff = rd32(b + 8), dataOff = rd32(b + 12), count = rd32(b + 16);
    if (count > 200) return 0;
    for (unsigned int i = 0; i < count; i++) {
        size_t e = 20 + (size_t)i * 16;
        if (e + 16 > len) return 0;
        unsigned int kOff = rd16(b + e), dLen = rd32(b + e + 4), dPos = rd32(b + e + 12);
        if ((size_t)keyOff + kOff >= len) continue;
        if (strncmp((const char *)b + keyOff + kOff, key, 32) != 0) continue;
        if ((size_t)dataOff + dPos + dLen > len) return 0;
        size_t n = dLen < outsz - 1 ? dLen : outsz - 1;
        memcpy(out, b + dataOff + dPos, n);
        out[n] = 0;
        return 1;
    }
    return 0;
}

static int looks_like_title_id(const char *s)
{
    if (strlen(s) != 9) return 0;
    for (int i = 0; i < 4; i++) if (s[i] < 'A' || s[i] > 'Z') return 0;
    for (int i = 4; i < 9; i++) if (s[i] < '0' || s[i] > '9') return 0;
    return 1;
}

static int has_game(const char *id)
{
    for (int i = 0; i < ngames; i++) if (strcmp(games[i].id, id) == 0) return 1;
    return 0;
}

static int file_exists(const char *p)
{
    struct stat st;
    return stat(p, &st) == 0;
}

static void scan_games(void)
{
    ngames = 0;
    rootsSeen[0] = 0;
    for (int r = 0; ROOTS[r]; r++) {
        DIR *d = opendir(ROOTS[r]);
        int found = 0;
        if (d) {
            struct dirent *e;
            while ((e = readdir(d)) != NULL && ngames < MAX_GAMES) {
                if (!looks_like_title_id(e->d_name) || has_game(e->d_name)) continue;
                char p[300];
                unsigned char *sfo = NULL;
                size_t sl = 0;
                snprintf(p, sizeof p, "%s/%s/param.sfo", ROOTS[r], e->d_name);
                sfo = read_file(p, &sl, 65536);
                if (!sfo) {
                    snprintf(p, sizeof p, "%s/%s/sce_sys/param.sfo", ROOTS[r], e->d_name);
                    sfo = read_file(p, &sl, 65536);
                }
                char cat[16] = "";
                char title[160] = "";
                if (sfo) {
                    sfo_get(sfo, sl, "CATEGORY", cat, sizeof cat);
                    sfo_get(sfo, sl, "TITLE", title, sizeof title);
                    free(sfo);
                }
                /* only games (gd..), not patches, DLC or system apps */
                if (cat[0] && !(cat[0] == 'g' && cat[1] == 'd')) continue;
                Game *g = &games[ngames];
                snprintf(g->id, sizeof g->id, "%s", e->d_name);
                snprintf(g->name, sizeof g->name, "%s", title[0] ? title : e->d_name);
                g->icon[0] = 0;
                snprintf(p, sizeof p, "%s/%s/icon0.png", ROOTS[r], e->d_name);
                if (file_exists(p)) snprintf(g->icon, sizeof g->icon, "%s", p);
                else {
                    snprintf(p, sizeof p, "%s/%s/sce_sys/icon0.png", ROOTS[r], e->d_name);
                    if (file_exists(p)) snprintf(g->icon, sizeof g->icon, "%s", p);
                }
                ngames++;
                found++;
            }
            closedir(d);
        }
        char line[120];
        snprintf(line, sizeof line, "%s%s:%s%d", rootsSeen[0] ? "," : "", ROOTS[r], d ? "" : "x", found);
        strncat(rootsSeen, line, sizeof rootsSeen - strlen(rootsSeen) - 1);
    }
}

/* ---- tiny HTTP ---- */
static void send_all(int fd, const void *data, size_t len)
{
    const char *p = (const char *)data;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n <= 0) return;
        p += n;
        len -= (size_t)n;
    }
}

static void respond(int fd, int code, const char *type, const void *body, size_t len)
{
    char head[256];
    int n = snprintf(head, sizeof head,
        "HTTP/1.1 %d %s\r\nContent-Type: %s\r\nContent-Length: %zu\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n\r\n",
        code, code == 200 ? "OK" : (code == 404 ? "Not Found" : "Bad Request"), type, len);
    send_all(fd, head, (size_t)n);
    if (len) send_all(fd, body, len);
}

static void respond_text(int fd, int code, const char *text)
{
    respond(fd, code, "application/json", text, strlen(text));
}

/* JSON-escapes src into dst (always terminated). */
static void jesc(char *dst, size_t dsz, const char *src)
{
    size_t o = 0;
    for (size_t i = 0; src[i] && o + 8 < dsz; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') { dst[o++] = '\\'; dst[o++] = (char)c; }
        else if (c < 0x20) { o += (size_t)snprintf(dst + o, dsz - o, "\\u%04x", c); }
        else dst[o++] = (char)c;
    }
    dst[o] = 0;
}

static void handle_games(int fd)
{
    scan_games();
    size_t cap = 64 * 1024 + (size_t)ngames * 512;
    char *out = (char *)malloc(cap);
    if (!out) { respond_text(fd, 500, "{\"error\":\"memory\"}"); return; }
    size_t o = (size_t)snprintf(out, cap, "{\"ok\":true,\"count\":%d,\"games\":[", ngames);
    for (int i = 0; i < ngames && o + 600 < cap; i++) {
        char nm[400];
        jesc(nm, sizeof nm, games[i].name);
        o += (size_t)snprintf(out + o, cap - o, "%s{\"titleId\":\"%s\",\"name\":\"%s\",\"icon\":%s}",
            i ? "," : "", games[i].id, nm, games[i].icon[0] ? "true" : "false");
    }
    char rs[700];
    jesc(rs, sizeof rs, rootsSeen);
    o += (size_t)snprintf(out + o, cap - o, "],\"roots\":\"%s\"}", rs);
    respond(fd, 200, "application/json; charset=utf-8", out, o);
    free(out);
}

static void handle_icon(int fd, const char *id)
{
    if (!looks_like_title_id(id)) { respond_text(fd, 400, "{\"error\":\"bad id\"}"); return; }
    for (int i = 0; i < ngames; i++) {
        if (strcmp(games[i].id, id) == 0 && games[i].icon[0]) {
            size_t len = 0;
            unsigned char *b = read_file(games[i].icon, &len, 2 * 1024 * 1024);
            if (b) { respond(fd, 200, "image/png", b, len); free(b); return; }
        }
    }
    respond_text(fd, 404, "{\"error\":\"no icon\"}");
}

static int path_allowed(const char *p)
{
    if (strstr(p, "..")) return 0;
    return strncmp(p, "/user", 5) == 0 || strncmp(p, "/system_data", 12) == 0 || strncmp(p, "/data", 5) == 0;
}

static void handle_ls(int fd, const char *path)
{
    if (!path_allowed(path)) { respond_text(fd, 400, "{\"error\":\"path not allowed\"}"); return; }
    DIR *d = opendir(path);
    if (!d) {
        char m[160];
        snprintf(m, sizeof m, "{\"ok\":false,\"errno\":%d}", errno);
        respond_text(fd, 200, m);
        return;
    }
    size_t cap = 96 * 1024;
    char *out = (char *)malloc(cap);
    if (!out) { closedir(d); respond_text(fd, 500, "{\"error\":\"memory\"}"); return; }
    size_t o = (size_t)snprintf(out, cap, "{\"ok\":true,\"entries\":[");
    struct dirent *e;
    int first = 1;
    while ((e = readdir(d)) != NULL && o + 400 < cap) {
        char nm[300];
        jesc(nm, sizeof nm, e->d_name);
        o += (size_t)snprintf(out + o, cap - o, "%s\"%s\"", first ? "" : ",", nm);
        first = 0;
    }
    closedir(d);
    o += (size_t)snprintf(out + o, cap - o, "]}");
    respond(fd, 200, "application/json; charset=utf-8", out, o);
    free(out);
}

static void handle_client(int fd)
{
    char req[1500];
    ssize_t n = read(fd, req, sizeof req - 1);
    if (n <= 0) return;
    req[n] = 0;
    if (strncmp(req, "GET ", 4) != 0) { respond_text(fd, 400, "{\"error\":\"GET only\"}"); return; }
    char *path = req + 4;
    char *end = strchr(path, ' ');
    if (end) *end = 0;
    if (strcmp(path, "/ping") == 0) {
        respond_text(fd, 200, "{\"ok\":true,\"agent\":\"cloudstation\",\"version\":1}");
    } else if (strcmp(path, "/games") == 0) {
        handle_games(fd);
    } else if (strncmp(path, "/icon/", 6) == 0) {
        handle_icon(fd, path + 6);
    } else if (strncmp(path, "/ls?path=", 9) == 0) {
        handle_ls(fd, path + 9);
    } else {
        respond_text(fd, 404, "{\"error\":\"not found\"}");
    }
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) for (;;) sleep(1);
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_ANY);
    a.sin_port = htons(PORT);
    if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 4) != 0) for (;;) sleep(1);
    scan_games();
    for (;;) {
        struct sockaddr_in c;
        socklen_t cl = sizeof c;
        int fd = accept(s, (struct sockaddr *)&c, &cl);
        if (fd < 0) { sleep(1); continue; }
        handle_client(fd);
        close(fd);
    }
    return 0;
}
