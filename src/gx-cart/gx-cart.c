/* SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (C) 2026 ArchGX contributors - https://github.com/ArchGX/ArchGX */
/*
 * gx-cart - talk to the GX Reader upgrade board (protocol v1) from the console.
 *
 *   gx-cart info                 board, firmware and cart
 *   gx-cart id                   "flash <state> <mfr> <dev> <size> <reversed|straight> <gpg|retroblaster>"
 *   gx-cart dump <out>           save the cart
 *   gx-cart write <rom>          erase + program + verify a flash cart, then refresh
 *   gx-cart verify <rom>         compare a flash cart with a ROM file
 *   gx-cart erase                erase the whole flash chip, then refresh
 *   gx-cart refresh              make the reader re-read the cart
 *   gx-cart ted ...              Turbo EverDrive (GX Reader firmware 1.3+): see ted.inc
 *   gx-cart icflash ...          IncognitoChip USB Flash HuCard on a console USB port: see icflash.inc
 *
 * Progress lines on stdout for the UI: "progress <stage> <percent>"
 * (stage = erase, write, verify, read). Exit 0 ok, 1 error, 2 no GX board,
 * 3 not a flash cart / no cart. Works with the stock reader absent only:
 * the stock BTE reader does not answer these requests (exit 2).
 *
 * The ROM is laid out like a real HuCard of its size and mirrored across the
 * chip (384 KB: 256K, 256K again, then 128K four times), so the reader's size
 * scan and consoles see the right size.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <sys/select.h>
#include <sys/time.h>
#include <time.h>
#include <libusb-1.0/libusb.h>

enum { C_INFO = 1, C_SET_ADDR, C_READ, C_READ_RAW, C_WRITE_RAW, C_FLASH_ID, C_ERASE_SECT,
       C_ERASE_CHIP, C_PROGRAM, C_CRC, C_STATUS, C_REFRESH, C_BOOTSEL };
#define CHUNK 4096
#define TMO   5000

static libusb_device_handle *h;
static uint32_t crc_tab[256];

static void crc_init(void)
{
    uint32_t i, c; int k;
    for (i = 0; i < 256; i++) { c = i; for (k = 0; k < 8; k++) c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1; crc_tab[i] = c; }
}
static uint32_t crc32_buf(const uint8_t *p, size_t n)
{
    uint32_t c = 0xFFFFFFFFu;
    while (n--) c = crc_tab[(c ^ *p++) & 0xFF] ^ (c >> 8);
    return ~c;
}
static uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

static int cin(int req, uint8_t *buf, int n)
{
    return libusb_control_transfer(h, 0xC0, req, 0, 0, buf, n, TMO);
}
static int cout(int req, const uint8_t *buf, int n, int value)
{
    return libusb_control_transfer(h, 0x40, req, value, 0, (unsigned char *)buf, n, TMO);
}
static int set_addr(uint32_t a)
{
    uint8_t b[4] = { a, a >> 8, a >> 16, a >> 24 };
    return cout(C_SET_ADDR, b, 4, 0) == 4 ? 0 : -1;
}

/* wait for a background job; returns the STATUS result, exits on error */
static uint32_t wait_job(const char *stage, uint32_t total)
{
    uint8_t s[12];
    int last = -1;
    for (;;) {
        if (cin(C_STATUS, s, 12) != 12) { fprintf(stderr, "gx-cart: lost the reader\n"); exit(1); }
        if (s[0] == 3) { fprintf(stderr, "gx-cart: %s failed (error %d)\n", stage, s[1]); exit(1); }
        if (s[0] != 1) return le32(s + 8);
        if (total) {
            int pct = (int)((uint64_t)le32(s + 4) * 100 / total);
            if (pct != last) { printf("progress %s %d\n", stage, pct); fflush(stdout); last = pct; }
        }
        usleep(50000);
    }
}

static int open_board(void)
{
    static const uint16_t ids[][2] = { { 0x2E25, 0x988C }, { 0x1209, 0x0001 } };
    uint8_t b[32];
    unsigned i;
    if (libusb_init(NULL)) return -1;
    for (i = 0; i < 2 && !h; i++) h = libusb_open_device_with_vid_pid(NULL, ids[i][0], ids[i][1]);
    if (!h) return -1;
    if (cin(C_INFO, b, 32) < 16 || memcmp(b, "GXRD", 4)) return -1;   /* stock reader: no answer */
    return 0;
}

static uint8_t *load_rom(const char *path, size_t *n)
{
    FILE *f = fopen(path, "rb");
    uint8_t *d;
    long sz;
    if (!f) { perror(path); return NULL; }
    fseek(f, 0, SEEK_END); sz = ftell(f); fseek(f, 0, SEEK_SET);
    if (sz <= 0 || sz > 4 * 1024 * 1024) { fclose(f); fprintf(stderr, "gx-cart: %s: bad size\n", path); return NULL; }
    d = malloc(sz);
    if (!d || fread(d, 1, sz, f) != (size_t)sz) { fclose(f); free(d); return NULL; }
    fclose(f);
    if (sz % 1024 == 512) { memmove(d, d + 512, sz - 512); sz -= 512; }   /* copier header */
    *n = sz;
    return d;
}

/* real-cart layout, mirrored to fill the chip; returns the image length */
static size_t cart_image(const uint8_t *rom, size_t n, uint8_t *img, size_t chip)
{
    size_t o, len = chip;
    if (n == 0x60000) {
        for (o = 0; o < chip; o++) img[o] = o < 0x80000 ? rom[o & 0x3FFFF] : rom[0x40000 + (o & 0x1FFFF)];
    } else if (n == 0xC0000) {
        for (o = 0; o < chip; o++) img[o] = o < 0xC0000 ? rom[o] : rom[0x80000 + (o & 0x3FFFF)];
    } else if (n && !(n & (n - 1)) && n <= chip) {
        for (o = 0; o < chip; o++) img[o] = rom[o % n];
    } else {
        len = (n + 0xFFFF) & ~(size_t)0xFFFF;
        if (len > chip) len = chip;
        memset(img, 0xFF, len);
        memcpy(img, rom, n < len ? n : len);
    }
    return len;
}

#include "ted.inc"
#include "icflash.inc"

static int flash_id(uint8_t *mfr, uint8_t *dev, uint32_t *size, int *wiring)
{
    uint8_t b[8];
    if (cin(C_FLASH_ID, b, 8) != 8) return -1;
    *mfr = b[1]; *dev = b[2]; *wiring = b[3]; *size = le32(b + 4);
    return b[0];
}

int main(int argc, char **argv)
{
    uint8_t info[32], mfr = 0, dev = 0;
    uint32_t size = 0;
    int wiring = 0, st;
    const char *cmd = argc > 1 ? argv[1] : "";

    crc_init();
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (!*cmd) { fprintf(stderr, "usage: gx-cart info|id|dump <out>|write <rom>|verify <rom>|erase|refresh|bootsel|ted ...|icflash ...\n"); return 1; }
    if (!strcmp(cmd, "icflash")) return ic_main(argc, argv);   /* no GX Reader board needed */
    if (open_board()) { fprintf(stderr, "gx-cart: no GX Reader board (stock reader or not connected)\n"); return 2; }
    cin(C_INFO, info, 32);
    proto = info[4];
    bulk_if = info[15]; bulk_tried = 0;

    if (!strcmp(cmd, "info")) {
        printf("board %c mode %s fw %.16s cart %d size %u mapper %s\n", info[5], info[6] ? "standalone" : "console",
               (char *)info + 16, info[7], le32(info + 8), info[12] ? "sf2" : "none");
        return 0;
    }
    if (!strcmp(cmd, "refresh")) return cout(C_REFRESH, NULL, 0, 0) == 0 ? 0 : 1;
    if (!strcmp(cmd, "bootsel")) return cout(C_BOOTSEL, NULL, 0, 0) == 0 ? 0 : 1;   /* restart into the RP2350 UF2 loader (gx-reader-update) */
    if (!info[7]) { fprintf(stderr, "gx-cart: no cart in the slot\n"); return 3; }
    if (!strcmp(cmd, "ted")) return ted_main(argc, argv);

    if (!strcmp(cmd, "dump") && argc == 3) {
        uint32_t n = le32(info + 8), done = 0;
        uint8_t *d = malloc(n);
        FILE *f;
        if (!d || set_addr(0)) return 1;
        while (done < n) {
            int k = n - done > CHUNK ? CHUNK : n - done;
            if (cin(C_READ, d + done, k) != k) { fprintf(stderr, "gx-cart: read failed\n"); return 1; }
            done += k;
            printf("progress read %u\n", (unsigned)((uint64_t)done * 100 / n));
        }
        if (!(f = fopen(argv[2], "wb")) || fwrite(d, 1, n, f) != n) { perror(argv[2]); return 1; }
        fclose(f);
        printf("crc %08x size %u\n", crc32_buf(d, n), n);
        return 0;
    }

    st = flash_id(&mfr, &dev, &size, &wiring);
    if (!strcmp(cmd, "id")) {
        printf("flash %d %02x %02x %u %s %s\n", st, mfr, dev, size, wiring & 1 ? "reversed" : "straight",
               wiring & 2 ? "retroblaster" : "gpg");
        return st == 1 ? 0 : 3;
    }
    if (st != 1) { fprintf(stderr, "gx-cart: not a flash cart\n"); return 3; }
    if (!size) { fprintf(stderr, "gx-cart: unknown flash chip %02x/%02x, not touching it\n", mfr, dev); return 3; }

    if (!strcmp(cmd, "erase")) {
        if (cout(C_ERASE_CHIP, NULL, 0, 0) != 0) return 1;
        printf("progress erase 0\n");
        wait_job("erase", 0);
        printf("progress erase 100\n");
        cout(C_REFRESH, NULL, 0, 0);
        return 0;
    }

    if ((!strcmp(cmd, "write") || !strcmp(cmd, "verify")) && argc == 3) {
        size_t n, len, o;
        uint8_t *rom = load_rom(argv[2], &n), *img;
        uint32_t want, got;
        if (!rom) return 1;
        if (n > size) { fprintf(stderr, "gx-cart: %s is %zu KB, the chip holds %u KB\n", argv[2], n / 1024, size / 1024); return 1; }
        img = malloc(size);
        if (!img) return 1;
        len = cart_image(rom, n, img, size);
        if (!strcmp(cmd, "write")) {
            printf("progress erase 0\n");
            if (len >= size / 2 || (wiring & 2)) {            /* RetroBlaster: chip erase only */
                if (cout(C_ERASE_CHIP, NULL, 0, 0) != 0) return 1;
                wait_job("erase", 0);
            } else {
                for (o = 0; o < len; o += 0x10000) {
                    if (set_addr(o) || cout(C_ERASE_SECT, NULL, 0, 0) != 0) return 1;
                    wait_job("erase", 0);
                    printf("progress erase %u\n", (unsigned)((o + 0x10000) * 100 / len));
                }
            }
            printf("progress erase 100\n");
            for (o = 0; o < len; o += CHUNK) {
                int k = len - o > CHUNK ? CHUNK : (int)(len - o);
                if (set_addr(o) || cout(C_PROGRAM, img + o, k, 0) != k) { fprintf(stderr, "gx-cart: write failed at %zx\n", o); return 1; }
                wait_job("write", 0);
                printf("progress write %u\n", (unsigned)((o + k) * 100 / len));
            }
        }
        want = crc32_buf(img, len);
        {
            uint8_t b[4] = { len, len >> 8, len >> 16, len >> 24 };
            if (set_addr(0) || cout(C_CRC, b, 4, 0) != 4) return 1;
        }
        got = wait_job("verify", len);
        printf("progress verify 100\n");
        printf("verify file %08x cart %08x %s\n", want, got, want == got ? "ok" : "MISMATCH");
        if (!strcmp(cmd, "write")) cout(C_REFRESH, NULL, 0, 0);
        return want == got ? 0 : 1;
    }

    fprintf(stderr, "gx-cart: unknown command %s\n", cmd);
    return 1;
}
