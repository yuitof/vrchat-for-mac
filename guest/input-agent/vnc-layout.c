/* Xvnc creates real RandR outputs through the RFB SetDesktopSize extension.
 * This loopback client requests geometry only, with a one-pixel update for
 * extension discovery. The existing Screen Sharing listener keeps VNC auth.
 * SPDX-License-Identifier: MIT */
#include "display-layout.h"

#include <arpa/inet.h>
#include <errno.h>
#include <openssl/evp.h>
#include <openssl/provider.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

enum { RFB_EXTENDED_DESKTOP_SIZE = -308 };

static bool transfer(int fd, void *bytes, size_t size, bool sending) {
    unsigned char *p = bytes;
    while (size) {
        ssize_t n = sending ? send(fd, p, size, MSG_NOSIGNAL) : recv(fd, p, size, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        p += n;
        size -= n;
    }
    return true;
}

static uint32_t read_be32(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static void write_be16(uint8_t *p, uint16_t value) {
    p[0] = value >> 8;
    p[1] = value;
}

static void write_be32(uint8_t *p, uint32_t value) {
    write_be16(p, value >> 16);
    write_be16(p + 2, value);
}

static bool discard(int fd, size_t size) {
    uint8_t buffer[256];
    while (size) {
        size_t n = size < sizeof buffer ? size : sizeof buffer;
        if (!transfer(fd, buffer, n, false)) return false;
        size -= n;
    }
    return true;
}

static bool vnc_key(uint8_t key[8]) {
    FILE *f = fopen("/proc/cmdline", "r");
    if (!f) return false;
    char line[4096];
    bool found = false;
    if (fgets(line, sizeof line, f)) {
        char *save;
        for (char *arg = strtok_r(line, " \n", &save); arg; arg = strtok_r(NULL, " \n", &save)) {
            if (strncmp(arg, "vfm.vncpass=", 12) || strlen(arg + 12) != 8) continue;
            for (size_t i = 0; i < 8; i++) {
                uint8_t c = arg[i + 12];
                c = ((c & 0x55) << 1) | ((c & 0xaa) >> 1);
                c = ((c & 0x33) << 2) | ((c & 0xcc) >> 2);
                key[i] = (c << 4) | (c >> 4);
            }
            found = true;
            break;
        }
    }
    OPENSSL_cleanse(line, sizeof line);
    fclose(f);
    return found;
}

static bool authenticate(int fd) {
    uint8_t challenge[16], key[8], response[24];
    if (!transfer(fd, challenge, sizeof challenge, false) || !vnc_key(key)) return false;

    /* VNC's DES challenge uses a private library context for its legacy cipher. */
    OSSL_LIB_CTX *lib = OSSL_LIB_CTX_new();
    OSSL_PROVIDER *provider = lib ? OSSL_PROVIDER_load(lib, "legacy") : NULL;
    EVP_CIPHER *cipher = provider ? EVP_CIPHER_fetch(lib, "DES-ECB", NULL) : NULL;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int size = 0, final = 0;
    bool ok = ctx && cipher && EVP_EncryptInit_ex(ctx, cipher, NULL, key, NULL) &&
        EVP_CIPHER_CTX_set_padding(ctx, 0) &&
        EVP_EncryptUpdate(ctx, response, &size, challenge, sizeof challenge) && size == 16 &&
        EVP_EncryptFinal_ex(ctx, response + size, &final) && final == 0 &&
        transfer(fd, response, size, true);
    EVP_CIPHER_CTX_free(ctx);
    EVP_CIPHER_free(cipher);
    if (provider) OSSL_PROVIDER_unload(provider);
    OSSL_LIB_CTX_free(lib);
    OPENSSL_cleanse(key, sizeof key);
    OPENSSL_cleanse(response, sizeof response);
    return ok;
}

static bool handshake(int fd) {
    char version[12], client_version[12] = "RFB 003.008\n";
    uint8_t count, types[255], security = 2, shared = 1, result[4], init[24];
    if (!transfer(fd, version, sizeof version, false) || memcmp(version, client_version, sizeof version) ||
        !transfer(fd, client_version, sizeof client_version, true) ||
        !transfer(fd, &count, 1, false) || !count || !transfer(fd, types, count, false) ||
        !memchr(types, security, count) || !transfer(fd, &security, 1, true) || !authenticate(fd) ||
        !transfer(fd, result, sizeof result, false) || read_be32(result) ||
        !transfer(fd, &shared, 1, true) || !transfer(fd, init, sizeof init, false)) return false;
    uint32_t name_size = read_be32(init + 20);
    return init[4] == 32 && name_size <= 4096 && discard(fd, name_size);
}

/* Read only the negotiated layout rectangles and the one raw pixel requested
 * for discovery. Bound messages, rectangles and clipboard bytes. */
static bool layout_reply(int fd, uint8_t reason) {
    for (unsigned i = 0; i < 8; i++) {
        uint8_t type, head[7];
        if (!transfer(fd, &type, 1, false)) return false;
        if (type == 2) continue; // Bell.
        if (type == 3) { // ServerCutText.
            if (!transfer(fd, head, 7, false)) return false;
            uint32_t size = read_be32(head + 3);
            if (size > 4096 || !discard(fd, size)) return false;
            continue;
        }
        if (type != 0 || !transfer(fd, head, 3, false) || head[1] || head[2] > 16) return false;
        bool matched = false;
        for (unsigned j = 0; j < head[2]; j++) {
            uint8_t rect[12], screens[4];
            if (!transfer(fd, rect, sizeof rect, false)) return false;
            uint32_t encoding = read_be32(rect + 8);
            if (encoding == (uint32_t)RFB_EXTENDED_DESKTOP_SIZE) {
                if (!transfer(fd, screens, sizeof screens, false) ||
                    !discard(fd, (size_t)screens[0] * 16)) return false;
                if (rect[0] == 0 && rect[1] == reason) {
                    if (rect[2] || rect[3]) return false;
                    matched = true;
                }
            } else if (encoding == 0 && rect[4] == 0 && rect[5] == 1 &&
                       rect[6] == 0 && rect[7] == 1) {
                if (!discard(fd, 4)) return false;
            } else {
                return false;
            }
        }
        if (matched) return true;
    }
    return false;
}

bool vfm_vnc_layout(const struct vfm_display *displays, unsigned count, uint16_t width, uint16_t height) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return false;
    struct sockaddr_in addr = { .sin_family = AF_INET, .sin_port = htons(5900),
                                .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    struct timeval timeout = { .tv_sec = 1 };
    uint8_t encodings[8] = { 2, 0, 0, 1 };
    write_be32(encodings + 4, (uint32_t)RFB_EXTENDED_DESKTOP_SIZE);
    uint8_t request[] = { 3, 0, 0, 0, 0, 0, 0, 1, 0, 1 };
    uint8_t layout[8 + 16 * VFM_MAX_DISPLAYS] = { 251 };
    write_be16(layout + 2, width);
    write_be16(layout + 4, height);
    layout[6] = count;
    for (unsigned i = 0; i < count; i++) {
        uint8_t *output = layout + 8 + i * 16;
        write_be32(output, displays[i].id);
        write_be16(output + 4, displays[i].x);
        write_be16(output + 8, displays[i].width);
        write_be16(output + 10, displays[i].height);
    }
    bool ok = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout) == 0 &&
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout) == 0 &&
        connect(fd, (struct sockaddr *)&addr, sizeof addr) == 0 && handshake(fd) &&
        transfer(fd, encodings, sizeof encodings, true) && transfer(fd, request, sizeof request, true) &&
        layout_reply(fd, 0) && transfer(fd, layout, 8 + 16 * count, true);
    // Xvnc queues the resize result for the next requested framebuffer update.
    request[1] = 1;
    if (ok) ok = transfer(fd, request, sizeof request, true) && layout_reply(fd, 1);
    close(fd);
    return ok;
}
