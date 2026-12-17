/* ------------------------------------------------------------------ Turbo EverDrive (GX Reader fw 1.3+)
 * Works with Turbo EverDrive PRO / CORE and v2. Our own code speaking the documented interfaces
 * (PRO: krikzz turbo-ed-pub FIFO protocol, MIT; v2: TEOS ted2.inc register map, Boost); none of
 * their code is copied. Bench-proven in gx-reader-firmware tools/gxcart.py (2026-12-16).
 *
 *   gx-cart ted detect              "ted pro" | "ted v2" (exit 0) or "ted none" (exit 3); read-only
 *   gx-cart ted ls <dir>            "d <name>" / "f <size> <name>" lines, folders first
 *   gx-cart ted get <path> <out>    copy one file; progress lines "progress copy <pct> <done> <total>"
 *   gx-cart ted getset <path> <dir> [--early]  a game with all its files (.cue + every FILE, .ccd + .img/.sub),
 *                                   --early: "ready" line once a .cue game can start (play while copying),
 *                                   skipping files already there with the same size; checks free space
 *   gx-cart ted speed <path>        KB/s of the first 1 MB (FIFO and memory paths)
 */
#include <sys/statvfs.h>
#include <sys/stat.h>
#include <time.h>
#include <ctype.h>

enum { C_PRO_LOCK = 0x0E, C_PRO_TX, C_PRO_RX, C_TED2_INIT, C_TED2_LBA, C_TED2_READ, C_PRO_MEM_ADDR, C_PRO_MEM_READ, C_STREAM, C_PRO_MEMLOAD, C_PRO_WRITE };
#define PRO_FIFO  0x1FFFF0u
#define PRO_FSTAT 0x1FFFF2u
#define PRO_SSTAT 0x1FFFF3u

static int proto;                       /* board protocol (INFO byte 4) */
static int bulk_if = -1;                /* protocol 4: the bulk interface (INFO byte 15); -1 = control reads */
static int bulk_tried;
static int ted_kind;                    /* 1 PRO, 2 v2 */
static int pro_e;                       /* PRO bus bit order: 1 = reversed */

static uint8_t rv8(uint8_t v) { v = (v & 0xF0) >> 4 | (v & 0x0F) << 4; v = (v & 0xCC) >> 2 | (v & 0x33) << 2; return (v & 0xAA) >> 1 | (v & 0x55) << 1; }
static uint8_t pe(uint8_t v) { return pro_e ? rv8(v) : v; }
static double now_s(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static int cinv(int req, uint8_t *buf, int n, int value) { return libusb_control_transfer(h, 0xC0, req, value, 0, buf, n, TMO); }
static int raw_rd(uint32_t a) { uint8_t b; if (set_addr(a) || cin(C_READ_RAW, &b, 1) != 1) return -1; return b; }
static int raw_wr(uint32_t a, uint8_t v) { if (set_addr(a)) return -1; return cout(C_WRITE_RAW, &v, 1, 1) == 1 ? 0 : -1; }
static int pro_order(int f, int s)
{
    if (f < 0 || s < 0) return -1;
    if ((f & 0x3F) == 0x01 || (s & 0xF0) == 0xA0) return 0;
    if ((rv8(f) & 0x3F) == 0x01 || (rv8(s) & 0xF0) == 0xA0) return 1;
    return -1;
}
static int job(int req, uint32_t *res)          /* background job: 0 ok, else error code */
{
    uint8_t s[12];
    double t0 = now_s();
    if (cout(req, NULL, 0, 0) != 0) return 99;
    while (now_s() - t0 < 15) {
        if (cin(C_STATUS, s, 12) != 12) return 99;
        if (s[0] != 1) { if (res) *res = le32(s + 8); return s[0] == 2 ? 0 : s[1]; }
        usleep(20000);
    }
    return 3;
}
static uint64_t ready_at = UINT64_MAX;  /* getset --early: copied bytes at which the game can start */
static int ready_said;
static void progress(uint64_t done, uint64_t total)
{
    static int last = -1; static double lt;
    if (!ready_said && done >= ready_at && total) { printf("ready\n"); fflush(stdout); ready_said = 1; }
    int pct = total ? (int)(done * 100 / total) : 100;
    if (pct != last || now_s() - lt > 1) { printf("progress copy %d %llu %llu\n", pct, (unsigned long long)done, (unsigned long long)total); last = pct; lt = now_s(); }
}

/* -------- fw 1.4 streaming: the board reads the cart while the previous 4 KB goes out over bulk */
static int bulk_ok(void)
{
    if (!bulk_tried) {
        bulk_tried = 1;
        if (proto >= 4 && !getenv("GX_CART_NOBULK") && libusb_claim_interface(h, bulk_if) == 0) bulk_if |= 0x100;
    }
    return (bulk_if & 0x100) != 0;
}
/* PRO read strobe: bench 2026-12-16 (fw 1.4.1) gave the same speed and CRC ok from 600 down to 100 ns,
 * so 300 ns (3x the shortest that passed). Firmware 1.4.0 ignores the extra bytes. */
#define PRO_STROBE_NS 300
static int stream_open(int src, uint32_t n)
{
    uint8_t a[7] = { src, n, n >> 8, n >> 16, n >> 24, PRO_STROBE_NS & 0xFF, PRO_STROBE_NS >> 8 };
    int len = src == 1 ? 7 : 5;
    return cout(C_STREAM, a, len, 0) == len ? 0 : -1;
}
static void stream_abort(void)
{
    uint8_t a[5] = { 0 }, t[4096];
    int got;
    cout(C_STREAM, a, 5, 0);
    while (libusb_bulk_transfer(h, 0x86, t, sizeof t, &got, 200) == 0 && got > 0) { }
}
static int bulk_in(uint8_t *d, int n)
{
    int got;
    while (n > 0) {
        if (libusb_bulk_transfer(h, 0x86, d, n, &got, 5000) != 0 && got <= 0) return -1;
        if (got <= 0) return -1;
        d += got; n -= got;
    }
    return 0;
}

/* -------- detection (read-only) */
static int ted_detect(void)
{
    static uint8_t b0[0x2000];
    int f = raw_rd(PRO_FSTAT), s = raw_rd(PRO_SSTAT), i, same, rvok;
    if (pro_order(f, s) >= 0) return 1;
    if (set_addr(0)) return 0;
    for (i = 0; i < 0x2000; i += CHUNK) if (cin(C_READ_RAW, b0 + i, CHUNK) != CHUNK) return 0;
    for (same = 0, i = 0x100; i < 0x1000; i++) same += b0[i] == b0[i - 0x100];
    if (same < (0x1000 - 0x100) * 95 / 100) return 0;                 /* registers mirror every 256 bytes */
    for (i = 0x1200; i < 0x2000; i++) if (b0[i] != b0[i - 0x200]) return 0;   /* 512-byte boot code mirrored */
    {   /* and it looks like code: a blank (all FF) or patterned cart also "mirrors" (real v2: 108 values) */
        uint8_t seen[256] = {0}; int d = 0;
        for (i = 0x1000; i < 0x1200; i++) if (!seen[b0[i]]++) d++;
        if (d < 32) return 0;
    }
    rvok = (b0[0x1FFF] & 0xE0) == 0xE0 || (rv8(b0[0x1FFF]) & 0xE0) == 0xE0;  /* reset vector in $E000-$FFFF */
    return rvok ? 2 : 0;
}

/* -------- TED PRO: FIFO command channel */
static uint8_t rxb[8192]; static int rxn;
static int pro_send(const uint8_t *p, int n)
{
    while (n > 0) { int k = n > CHUNK ? CHUNK : n; if (cout(C_PRO_TX, p, k, 0) != k) return -1; p += k; n -= k; }
    return 0;
}
static int pro_cmd(int c, const uint8_t *args, int alen)
{
    uint8_t b[600];
    b[0] = 0x2B; b[1] = 0xD4; b[2] = c; b[3] = c ^ 0xFF;
    if (alen > (int)sizeof b - 4) return -1;
    if (alen) memcpy(b + 4, args, alen);
    return pro_send(b, 4 + alen);
}
static int pro_rx(uint8_t *dst, int n, double timeout)
{
    int got = 0;
    double t0 = now_s();
    if (rxn) { int k = rxn < n ? rxn : n; memcpy(dst, rxb, k); memmove(rxb, rxb + k, rxn - k); rxn -= k; got = k; }
    while (got < n) {
        int want = n - got > CHUNK ? CHUNK : n - got;
        int r = cinv(C_PRO_RX, dst + got, want, 500);
        if (r < 0) return -1;
        if (r > 0) { got += r; t0 = now_s(); }
        else if (now_s() - t0 > timeout) return got;
    }
    return got;
}
static void pro_slurp(void)
{
    if (rxn < (int)sizeof rxb - CHUNK) { int r = cinv(C_PRO_RX, rxb + rxn, CHUNK, 30); if (r > 0) rxn += r; }
}
static void pro_drain(int ms)
{
    uint8_t t[CHUNK];
    rxn = 0;
    while (cinv(C_PRO_RX, t, CHUNK, ms) > 0) { }
}
static int pro_status(uint8_t st[4], double timeout)
{
    if (pro_cmd(0x10, NULL, 0)) return -1;
    return pro_rx(st, 4, timeout) == 4 && st[0] == 0x5A ? 0 : -1;
}
static void pro_wait_idle(double timeout)        /* MCU busy flag: arm bit 1 of $1FF3, the FPGA clears it */
{
    double t0 = now_s();
    raw_wr(PRO_SSTAT, pe(0x02));
    while (now_s() - t0 < timeout) { int s = raw_rd(PRO_SSTAT); if (s < 0 || !(pe(s) & 2)) break; usleep(5000); }
    usleep(50000);
}
static int pro_check(double timeout)             /* status after a command: <0 no reply, else the error code */
{
    uint8_t st[4];
    double t0 = now_s();
    pro_wait_idle(timeout);
    while (now_s() - t0 < timeout) {
        if (pro_status(st, 3.0) == 0) { pro_drain(200); return st[3]; }
        pro_drain(200);
    }
    return -1;
}
static int put_str(uint8_t *b, const char *s) { int n = strlen(s); b[0] = n; b[1] = n >> 8; memcpy(b + 2, s, n); return n + 2; }
static int pro_open(void)
{
    uint32_t res = 0;
    uint8_t st[4];
    int i, e = job(C_PRO_LOCK, &res);
    if (e) { fprintf(stderr, "gx-cart: TED PRO: %s\n", e == 8 ? "not answering" : "region didn't hold"); return -1; }
    pro_e = res & 1;
    for (i = 0; i < 3; i++) { uint8_t z[2] = {0, 0}; pro_send(z, 2); pro_drain(30); if (pro_status(st, 2.0) == 0) { pro_drain(50); return 0; } }
    fprintf(stderr, "gx-cart: TED PRO didn't answer\n");
    return -1;
}
static char pro_path[600];
static int pro_info(const char *path, uint32_t *size, int *isdir)   /* FINFO, with and without a leading '/' */
{
    uint8_t a[600], hdr[9], ln[2], name[300];
    int k, resp = 0;
    while (*path == '/') path++;
    for (k = 0; k < 2; k++) {
        snprintf(pro_path, sizeof pro_path, "%s%s", k ? "/" : "", path);
        if (pro_cmd(0xD0, a, put_str(a, pro_path))) return -1;
        if (pro_rx(a, 1, 5) != 1) return -1;
        resp = a[0];
        if (resp) continue;
        if (pro_rx(hdr, 9, 5) != 9 || pro_rx(ln, 2, 5) != 2) return -1;
        { int n = ln[0] | ln[1] << 8; if (n > 299 || pro_rx(name, n, 5) != n) return -1; }
        *size = le32(hdr); *isdir = (hdr[8] & 0x10) != 0;
        return 0;
    }
    return resp ? resp : -1;
}
typedef struct { char name[300]; uint32_t size; int dir; } ent_t;
static int ent_cmp(const void *a, const void *b)
{
    const ent_t *x = a, *y = b;
    if (x->dir != y->dir) return y->dir - x->dir;
    return strcasecmp(x->name, y->name);
}
static int pro_ls(const char *path, ent_t **out)
{
    uint8_t a[600], n2[2];
    int k, n, i, e = -1;
    ent_t *v;
    const char *cand[2] = { path, "/" };
    while (*path == '/') path++;
    cand[0] = path;
    for (k = 0; k < (*path ? 1 : 2); k++) {
        a[0] = 0x02;                                       /* unsorted, hide system files */
        if (pro_cmd(0xC5, a, 1 + put_str(a + 1, cand[k]))) return -1;
        if ((e = pro_check(30)) == 0) break;
    }
    if (e) { fprintf(stderr, "gx-cart: can't open folder '%s' (error %d)\n", path, e); return -1; }
    if (pro_cmd(0xC6, NULL, 0) || pro_rx(n2, 2, 5) != 2) return -1;
    n = n2[0] | n2[1] << 8;
    if (n == 0x025A || n > 20000) return -1;
    v = calloc(n ? n : 1, sizeof *v);
    for (i = 0; i < n; i += 7) {                          /* 7 records x max 267 bytes < 2 KB FIFO */
        int cnt = n - i < 7 ? n - i : 7, j;
        uint8_t g[6] = { i, i >> 8, cnt, cnt >> 8, 255, 0 };
        if (pro_cmd(0xC8, g, 6)) return -1;
        pro_slurp();
        for (j = 0; j < cnt; j++) {
            uint8_t r, hdr[9], ln[2];
            int len;
            if (pro_rx(&r, 1, 5) != 1 || r) return -1;
            if (pro_rx(hdr, 9, 5) != 9 || pro_rx(ln, 2, 5) != 2) return -1;
            len = ln[0] | ln[1] << 8;
            if (len > 255 || pro_rx((uint8_t *)v[i + j].name, len, 5) != len) return -1;
            v[i + j].name[len] = 0;
            v[i + j].size = le32(hdr); v[i + j].dir = (hdr[8] & 0x10) != 0;
        }
    }
    qsort(v, n, sizeof *v, ent_cmp);
    *out = v;
    return n;
}
/* copy one file: memory path (fw 1.3: the MCU loads it into the cart's PSRAM, we read the memory port) */
/* one memory load (FRD_MEM) of k bytes into RAM0, then the halt handshake; 0 ok, else why in *why */
static int pro_memload(uint32_t k, const char **why)
{
    uint8_t m[12] = { 0x2B, 0xD4, 0xCB, 0x34, 0, 0, 0, 0, k, k >> 8, k >> 16, k >> 24 };   /* to RAM0 (0x0000000) */
    double t0;
    int e;
    if (proto >= 5) {                                      /* fw 1.4.2: command, arm and exec in one request */
        if (cout(C_PRO_MEMLOAD, m, 12, 0) != 12) { *why = "load request refused"; return -1; }
    } else {
        uint8_t z = 0;
        if (pro_cmd(0xCB, m + 4, 8)) { *why = "send failed"; return -1; }
        raw_wr(PRO_SSTAT, pe(0x02));                        /* halt handshake: arm, exec, wait */
        pro_send(&z, 1);
    }
    t0 = now_s();
    for (;;) {
        int st = raw_rd(PRO_SSTAT);
        if (st < 0) { *why = "status read failed"; return -1; }
        if (!(pe(st) & 2)) break;
        if (now_s() - t0 > 30) { *why = "busy for 30 s"; return -1; }
        usleep(2000);
    }
    if ((e = pro_check(10))) { *why = e < 0 ? "no status reply" : "the cart reported an error"; return e; }
    return 0;
}
/* after a failure: stop any stream, re-check the region lock, re-open the file at off */
static int pro_recover(uint64_t off)
{
    uint8_t a[600], st[4];
    uint32_t res = 0;
    int e, i;
    if (bulk_ok()) stream_abort();
    if ((e = job(C_PRO_LOCK, &res))) { fprintf(stderr, "gx-cart: recover: lock failed (%d)\n", e); return -1; }
    if ((res & 1) != (uint32_t)pro_e) fprintf(stderr, "gx-cart: recover: the cart's bit order had changed\n");
    pro_e = res & 1;
    for (i = 0; i < 3; i++) { uint8_t z[2] = { 0, 0 }; pro_send(z, 2); pro_drain(30); if (pro_status(st, 2.0) == 0) break; }
    if (i == 3) { fprintf(stderr, "gx-cart: recover: no status reply\n"); return -1; }
    pro_drain(50);
    pro_cmd(0xCE, NULL, 0); pro_check(5);                  /* close, then open again and seek */
    a[0] = 0x01;
    if (pro_cmd(0xC9, a, 1 + put_str(a + 1, pro_path)) || pro_check(15)) { fprintf(stderr, "gx-cart: recover: can't reopen\n"); return -1; }
    { uint8_t o4[4] = { off, off >> 8, off >> 16, off >> 24 };
      if (pro_cmd(0xCF, o4, 4) || pro_check(5)) { fprintf(stderr, "gx-cart: recover: seek failed\n"); return -1; } }
    return 0;
}
static int pro_get(const char *path, FILE *f, uint64_t limit, uint64_t *done, uint64_t total, uint32_t *crc)
{
    uint8_t a[600], buf[CHUNK];
    uint32_t size, c = 0xFFFFFFFFu;
    uint64_t n, got = 0;
    int isdir, e, tries = 0;
    off_t base = ftello(f);
    if ((e = pro_info(path, &size, &isdir)) || isdir) { fprintf(stderr, "gx-cart: %s: not found (%d)\n", path, e); return -1; }
    n = limit && limit < size ? limit : size;
    a[0] = 0x01;                                           /* FA_READ */
    if (pro_cmd(0xC9, a, 1 + put_str(a + 1, pro_path)) || pro_check(15)) { fprintf(stderr, "gx-cart: can't open %s\n", path); return -1; }
    while (got < n) {
        uint32_t k = n - got > (1u << 20) ? (1u << 20) : (uint32_t)(n - got), o;
        if (proto >= 3) {
            /* one 1 MB block; on any failure: recover and redo the block (up to 3 times) */
            uint8_t ad[4] = { 0, 0, 0, 0 };
            uint32_t c0 = c;
            uint64_t d0 = *done;
            const char *why = NULL;
            if (pro_memload(k, &why) == 0 && cout(C_PRO_MEM_ADDR, ad, 4, 0) == 4) {
                if (bulk_ok()) {
                    static uint8_t big[65536];
                    if (stream_open(1, k)) why = "stream refused";
                    for (o = 0; !why && o < k; ) {
                        uint32_t q = k - o > sizeof big ? sizeof big : k - o, i;
                        if (bulk_in(big, q)) { why = "bulk read failed"; break; }
                        if (fwrite(big, 1, q, f) != q) { stream_abort(); fprintf(stderr, "gx-cart: write failed\n"); return -1; }
                        for (i = 0; i < q; i++) c = crc_tab[(c ^ big[i]) & 0xFF] ^ (c >> 8);
                        o += q; *done += q; progress(*done, total);
                    }
                } else {
                    for (o = 0; !why && o < k; o += CHUNK) {
                        int q = k - o > CHUNK ? CHUNK : (int)(k - o);
                        if (cin(C_PRO_MEM_READ, buf, q) != q) { why = "memory read failed"; break; }
                        if (fwrite(buf, 1, q, f) != (size_t)q) { fprintf(stderr, "gx-cart: write failed\n"); return -1; }
                        { int i; for (i = 0; i < q; i++) c = crc_tab[(c ^ buf[i]) & 0xFF] ^ (c >> 8); }
                        *done += q; progress(*done, total);
                    }
                }
            } else if (!why) why = "memory address refused";
            if (why) {
                fprintf(stderr, "gx-cart: block at %llu MB: %s\n", (unsigned long long)(got >> 20), why);
                if (++tries > 3) { fprintf(stderr, "gx-cart: memory load failed (gave up after 3 retries)\n"); return -1; }
                c = c0; *done = d0;
                if (fseeko(f, base + (off_t)got, SEEK_SET)) { fprintf(stderr, "gx-cart: write failed\n"); return -1; }
                while (pro_recover(got)) {                 /* the cart may need a while to answer again */
                    if (++tries > 3) { fprintf(stderr, "gx-cart: memory load failed (no recovery)\n"); return -1; }
                    sleep(1);
                }
                continue;                                  /* same block again */
            }
            if (tries) { fprintf(stderr, "gx-cart: block at %llu MB copied after %d retr%s\n", (unsigned long long)(got >> 20), tries, tries == 1 ? "y" : "ies"); tries = 0; }
        } else {                                           /* fw 1.2: FIFO path, 1536-byte blocks */
            for (o = 0; o < k; o += 1536) {
                uint32_t q = k - o > 1536 ? 1536 : k - o;
                uint8_t l4[4] = { q, q >> 8, q >> 16, q >> 24 }, blk[1537];
                if (pro_cmd(0xCA, l4, 4) || pro_rx(blk, 1 + q, 5) != (int)(1 + q) || blk[0]) return -1;
                if (fwrite(blk + 1, 1, q, f) != q) return -1;
                { uint32_t i; for (i = 0; i < q; i++) c = crc_tab[(c ^ blk[1 + i]) & 0xFF] ^ (c >> 8); }
                *done += q; progress(*done, total);
            }
        }
        got += k;
    }
    pro_cmd(0xCE, NULL, 0); pro_check(5);
    if (crc) *crc = ~c;
    return 0;
}

/* -------- TED v2: SD card + FAT32 driven by the board (TED2_INIT / TED2_READ) */
static uint32_t fat0, data0, spc, root_clus;
static int v2_sectors(uint32_t lba, int cnt, uint8_t *dst)
{
    if (cnt >= 8 && bulk_ok()) {
        uint8_t l[4] = { lba, lba >> 8, lba >> 16, lba >> 24 };
        if (cout(C_TED2_LBA, l, 4, 0) != 4 || stream_open(2, 512u * cnt)) return -1;
        if (bulk_in(dst, 512 * cnt)) { stream_abort(); return -1; }
        return 0;
    }
    while (cnt > 0) {
        int k = cnt > 8 ? 8 : cnt;
        uint8_t l[4] = { lba, lba >> 8, lba >> 16, lba >> 24 };
        if (cout(C_TED2_LBA, l, 4, 0) != 4 || cin(C_TED2_READ, dst, 512 * k) != 512 * k) return -1;
        lba += k; cnt -= k; dst += 512 * k;
    }
    return 0;
}
static uint8_t fatsec[512]; static uint32_t fatsec_lba = 0xFFFFFFFFu;
static uint32_t v2_next(uint32_t c)
{
    uint32_t lba = fat0 + c * 4 / 512;
    if (lba != fatsec_lba) { if (v2_sectors(lba, 1, fatsec)) return 0x0FFFFFFF; fatsec_lba = lba; }
    return le32(fatsec + c * 4 % 512) & 0x0FFFFFFF;
}
static int v2_open(void)
{
    uint8_t s[512];
    uint32_t part = 0, res;
    int e = job(C_TED2_INIT, &res), i;
    if (e) { fprintf(stderr, "gx-cart: TED v2: %s\n", e == 9 ? "SD card didn't start" : "not answering"); return -1; }
    if (v2_sectors(0, 1, s) || s[510] != 0x55 || s[511] != 0xAA) { fprintf(stderr, "gx-cart: TED v2: no SD card\n"); return -1; }
    if (memcmp(s + 82, "FAT32", 5)) {
        for (i = 0; i < 4; i++) { uint8_t *p = s + 446 + 16 * i; if (p[4] == 0x0B || p[4] == 0x0C) { part = le32(p + 8); break; } }
        if (i == 4) { fprintf(stderr, "gx-cart: TED v2: no FAT32 partition\n"); return -1; }
        if (v2_sectors(part, 1, s)) return -1;
    }
    if ((s[11] | s[12] << 8) != 512 || memcmp(s + 82, "FAT32", 5)) { fprintf(stderr, "gx-cart: TED v2: card isn't FAT32\n"); return -1; }
    spc = s[13];
    fat0 = part + (s[14] | s[15] << 8);
    data0 = fat0 + s[16] * le32(s + 36);
    root_clus = le32(s + 44);
    return 0;
}
static void lfn_put(char *name, int seq, const uint8_t *e)      /* UTF-16 piece -> UTF-8 at 13*(seq-1) chars */
{
    static const int off[13] = { 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
    static uint16_t u[20 * 13];
    int i, base = (seq - 1) * 13;
    if (seq < 1 || seq > 20) return;
    for (i = 0; i < 13; i++) u[base + i] = e[off[i]] | e[off[i] + 1] << 8;
    {   /* rebuild the UTF-8 name from all pieces so far */
        int j = 0, k;
        for (k = 0; k < 20 * 13 && u[k] && u[k] != 0xFFFF && j < 250; k++) {
            uint16_t c = u[k];
            if (c < 0x80) name[j++] = c;
            else if (c < 0x800) { name[j++] = 0xC0 | c >> 6; name[j++] = 0x80 | (c & 0x3F); }
            else { name[j++] = 0xE0 | c >> 12; name[j++] = 0x80 | (c >> 6 & 0x3F); name[j++] = 0x80 | (c & 0x3F); }
        }
        name[j] = 0;
    }
    (void)u;
}
typedef int (*ent_cb)(const ent_t *e, uint32_t first, void *ctx);
static int v2_walk(uint32_t clus, ent_cb cb, void *ctx)
{
    static uint8_t sec[512];
    char lfn[300] = ""; int have = 0;
    uint32_t c;
    for (c = clus; c >= 2 && c < 0x0FFFFFF8; c = v2_next(c)) {
        uint32_t k;
        for (k = 0; k < spc; k++) {
            int o;
            if (v2_sectors(data0 + (c - 2) * spc + k, 1, sec)) return -1;
            for (o = 0; o < 512; o += 32) {
                uint8_t *e = sec + o;
                ent_t en;
                if (e[0] == 0) return 0;
                if (e[0] == 0xE5) { have = 0; continue; }
                if (e[11] == 0x0F) { if (e[0] & 0x40) memset(lfn, 0, sizeof lfn); lfn_put(lfn, e[0] & 0x1F, e); have = 1; continue; }
                if (e[11] & 0x08) { have = 0; continue; }
                if (have && lfn[0]) snprintf(en.name, sizeof en.name, "%.299s", lfn);
                else {
                    int i, j = 0;
                    for (i = 0; i < 8 && e[i] != ' '; i++) en.name[j++] = e[i];
                    if (e[8] != ' ') { en.name[j++] = '.'; for (i = 8; i < 11 && e[i] != ' '; i++) en.name[j++] = e[i]; }
                    en.name[j] = 0;
                }
                have = 0;
                if (!strcmp(en.name, ".") || !strcmp(en.name, "..")) continue;
                en.size = le32(e + 28); en.dir = (e[11] & 0x10) != 0;
                if (cb(&en, (uint32_t)(e[20] | e[21] << 8) << 16 | (e[26] | e[27] << 8), ctx)) return 1;
            }
        }
    }
    return 0;
}
typedef struct { const char *want; ent_t hit; uint32_t first; int found; } find_t;
static int find_cb(const ent_t *e, uint32_t first, void *ctx)
{
    find_t *f = ctx;
    if (strcasecmp(e->name, f->want)) return 0;
    f->hit = *e; f->first = first; f->found = 1;
    return 1;
}
static int v2_find(const char *path, ent_t *out, uint32_t *first)
{
    char buf[600], *p, *save;
    uint32_t clus = root_clus;
    ent_t e = { "/", 0, 1 };
    snprintf(buf, sizeof buf, "%s", path);
    for (p = strtok_r(buf, "/\\", &save); p; p = strtok_r(NULL, "/\\", &save)) {
        find_t f = { p, { "", 0, 0 }, 0, 0 };
        if (!e.dir) return -1;
        v2_walk(clus, find_cb, &f);
        if (!f.found) return -1;
        e = f.hit; clus = f.first;
    }
    *out = e; *first = clus;
    return 0;
}
typedef struct { ent_t *v; int n, cap; } list_t;
static int list_cb(const ent_t *e, uint32_t first, void *ctx)
{
    list_t *l = ctx;
    (void)first;
    if (l->n == l->cap) { l->cap = l->cap ? l->cap * 2 : 64; l->v = realloc(l->v, l->cap * sizeof *l->v); }
    l->v[l->n++] = *e;
    return 0;
}
static int v2_ls(const char *path, ent_t **out)
{
    ent_t e; uint32_t first;
    list_t l = { 0, 0, 0 };
    if (v2_find(path, &e, &first) || !e.dir) { fprintf(stderr, "gx-cart: no folder '%s'\n", path); return -1; }
    v2_walk(first, list_cb, &l);
    if (l.n) qsort(l.v, l.n, sizeof *l.v, ent_cmp);
    *out = l.v ? l.v : calloc(1, sizeof(ent_t));
    return l.n;
}
static int v2_get(const char *path, FILE *f, uint64_t limit, uint64_t *done, uint64_t total, uint32_t *crc)
{
    static uint8_t buf[64 * 512];
    int run = bulk_ok() ? 64 : 8;
    ent_t e; uint32_t first, c, cl = 0xFFFFFFFFu;
    uint64_t n, got = 0;
    if (v2_find(path, &e, &first) || e.dir) { fprintf(stderr, "gx-cart: %s: not found\n", path); return -1; }
    n = limit && limit < e.size ? limit : e.size;
    for (c = first; c >= 2 && c < 0x0FFFFFF8 && got < n; c = v2_next(c)) {
        uint32_t k = 0;
        while (k < spc && got < n) {
            int cnt = (int)(spc - k) > run ? run : (int)(spc - k);
            uint64_t want = (uint64_t)cnt * 512, i;
            if (want > n - got) { want = n - got; cnt = (int)((want + 511) / 512); }
            if (v2_sectors(data0 + (c - 2) * spc + k, cnt, buf)) return -1;
            if (fwrite(buf, 1, want, f) != want) return -1;
            for (i = 0; i < want; i++) cl = crc_tab[(cl ^ buf[i]) & 0xFF] ^ (cl >> 8);
            got += want; *done += want; progress(*done, total);
            k += cnt;
        }
    }
    if (crc) *crc = ~cl;
    return got == n ? 0 : -1;
}

/* -------- common */
static int t_info(const char *path, uint32_t *size, int *isdir)
{
    if (ted_kind == 1) return pro_info(path, size, isdir);
    { ent_t e; uint32_t first; if (v2_find(path, &e, &first)) return -1; *size = e.size; *isdir = e.dir; return 0; }
}
static int t_get(const char *path, FILE *f, uint64_t limit, uint64_t *done, uint64_t total, uint32_t *crc)
{
    return ted_kind == 1 ? pro_get(path, f, limit, done, total, crc) : v2_get(path, f, limit, done, total, crc);
}
static int ted_session(void)
{
    if (proto < 2) { fprintf(stderr, "gx-cart: Turbo EverDrive needs GX Reader firmware 1.3 or later\n"); return 3; }
    if (!(ted_kind = ted_detect())) { fprintf(stderr, "gx-cart: no Turbo EverDrive in the slot\n"); return 3; }
    if (ted_kind == 1 && proto < 3) { fprintf(stderr, "gx-cart: TED PRO needs GX Reader firmware 1.3 or later\n"); return 3; }
    return (ted_kind == 1 ? pro_open() : v2_open()) ? 1 : 0;
}
static const char *base_of(const char *p) { const char *s = strrchr(p, '/'), *b = strrchr(p, '\\'); if (b > s) s = b; return s ? s + 1 : p; }
static int ends_with(const char *s, const char *ext) { size_t a = strlen(s), b = strlen(ext); return a >= b && !strcasecmp(s + a - b, ext); }

/* -------- copy to the EverDrive (TED PRO only: its MCU runs the SD card's file system)
 * gx-cart ted put <folder on the cart> <file>...   gx-cart ted rm <path on the cart>
 * Each file: folders made as needed (DIR_MK, "exists" is fine), skipped if the cart already has it at
 * the same size ("have"), else opened with create-always and written with FWR: the MCU sends one ack
 * byte before every 1 KB block, so its 2 KB FIFO can't overflow (as Krikzz's own driver does it).
 * Then it is read back with our normal read path and the CRC compared.
 * Output: "total <bytes> <files>", "file <name> <size>", "progress write <pct> <done> <total>",
 * "verify <name>", "progress copy ..." (the read-back), "ok <name> <crc>" / "have <name>".
 * Exit 0; 4 the EverDrive's SD card is full ("nospace"); 5 read-back differs; 1 other errors.
 * A file that fails is deleted from the cart. */
#define PUT_PIECE (256u * 1024)                           /* bytes per FWR command */
static int pro_mkdirs(const char *dir)
{
    char p[600], *q;
    int e;
    snprintf(p, sizeof p, "%s", dir);
    for (q = p; ; q++) {
        if (*q == '/' || !*q) {
            char c = *q;
            uint8_t a[620];
            *q = 0;
            if (*p) {
                if (pro_cmd(0xD2, a, put_str(a, p))) return -1;
                e = pro_check(10);
                if (e && e != 8) { fprintf(stderr, "gx-cart: can't make folder %s on the EverDrive (error %d)\n", p, e); return -1; }
            }
            *q = c;
            if (!c) break;
        }
    }
    return 0;
}
static int pro_rm(const char *path)
{
    uint8_t a[620];
    while (*path == '/') path++;
    if (pro_cmd(0xD3, a, put_str(a, path))) return -1;
    return pro_check(10);
}
/* fw 1.5.0: the data of an FWR already sent, over the bulk OUT endpoint; the board reads the PRO's ack
 * before every 1 KB itself. 0 ok; else -1, with the PRO's error (or the board's F1-F3) in *perr */
static int pro_bulk_write(const uint8_t *d, uint32_t n, int *perr)
{
    uint8_t l4[4] = { n, n >> 8, n >> 16, n >> 24 }, s[8] = { 0 };
    int got = 0, rc;
    double t0;
    *perr = 0;
    if (cout(C_PRO_WRITE, l4, 4, 0) != 4) return -1;
    rc = libusb_bulk_transfer(h, 0x05, (uint8_t *)d, (int)n, &got, 30000);
    t0 = now_s();
    for (;;) {                                             /* the last block goes to the PRO after USB is done */
        if (cin(C_PRO_WRITE, s, 8) != 8) return -1;
        if (s[0] != 1) break;
        if (now_s() - t0 > 15) { uint8_t z[4] = { 0 }; cout(C_PRO_WRITE, z, 4, 0); return -1; }
        usleep(500);
    }
    if (s[0] == 2) { *perr = s[1]; return -1; }
    return rc || got != (int)n ? -1 : 0;
}
static int pro_put(const char *src, const char *dst, uint64_t *done, uint64_t total, uint32_t *crc_out)
{
    static uint8_t buf[PUT_PIECE];
    uint8_t a[620];
    uint32_t c = 0xFFFFFFFFu;
    uint64_t size, sent = 0;
    struct stat st;
    FILE *f;
    int e = 0, full = 0, pct = -1;
    double lt = 0;
    if (stat(src, &st) || !(f = fopen(src, "rb"))) { perror(src); return 1; }
    size = (uint64_t)st.st_size;
    if (size > 0xFFFFFFFFull) { fprintf(stderr, "gx-cart: %s is too big for the EverDrive\n", src); fclose(f); return 1; }
    a[0] = 0x0A;                                          /* FA_WRITE | FA_CREATE_ALWAYS */
    if (pro_cmd(0xC9, a, 1 + put_str(a + 1, dst)) || (e = pro_check(15))) {
        fprintf(stderr, "gx-cart: can't create %s on the EverDrive (error %d)\n", dst, e); fclose(f); return e == 7 ? 4 : 1;
    }
    while (sent < size) {
        uint32_t piece = size - sent > PUT_PIECE ? PUT_PIECE : (uint32_t)(size - sent), o;
        uint8_t l4[4] = { piece, piece >> 8, piece >> 16, piece >> 24 };
        if (fread(buf, 1, piece, f) != piece) { perror(src); goto fail; }
        if (pro_cmd(0xCC, l4, 4)) goto fail;
        if (proto >= 6 && bulk_ok()) {                    /* fw 1.5.0: one bulk transfer, acks on the board */
            int pe = 0;
            if (pro_bulk_write(buf, piece, &pe)) {
                if (pe && pe < 0xF0) fprintf(stderr, "gx-cart: EverDrive write error %d on %s\n", pe, dst);
                else fprintf(stderr, "gx-cart: EverDrive stopped answering while writing %s%s\n", dst, pe == 0xF1 ? " (no ack)" : "");
                full = pe == 7; goto fail;
            }
            { uint32_t i; for (i = 0; i < piece; i++) c = crc_tab[(c ^ buf[i]) & 0xFF] ^ (c >> 8); }
        } else for (o = 0; o < piece; o += 1024) {
            uint32_t k = piece - o > 1024 ? 1024 : piece - o, i;
            uint8_t r;
            if (pro_rx(&r, 1, 10) != 1) { fprintf(stderr, "gx-cart: EverDrive stopped answering while writing %s\n", dst); goto fail; }
            if (r) { fprintf(stderr, "gx-cart: EverDrive write error %d on %s\n", r, dst); full = r == 7; goto fail; }
            if (pro_send(buf + o, (int)k)) goto fail;
            for (i = 0; i < k; i++) c = crc_tab[(c ^ buf[o + i]) & 0xFF] ^ (c >> 8);
        }
        if ((e = pro_check(15))) { fprintf(stderr, "gx-cart: EverDrive write of %s ended with error %d\n", dst, e); full = e == 7; goto fail; }
        sent += piece; *done += piece;
        {   int p = total ? (int)(*done * 100 / total) : 100;
            if (p != pct || now_s() - lt > 1) { printf("progress write %d %llu %llu\n", p, (unsigned long long)*done, (unsigned long long)total); fflush(stdout); pct = p; lt = now_s(); } }
    }
    fclose(f);
    pro_cmd(0xCE, NULL, 0);
    if ((e = pro_check(15))) { fprintf(stderr, "gx-cart: closing %s on the EverDrive failed (error %d)\n", dst, e); pro_rm(dst); return e == 7 ? 4 : 1; }
    *crc_out = ~c;
    return 0;
fail:
    fclose(f);
    pro_drain(300);
    pro_cmd(0xCE, NULL, 0); pro_check(15);
    pro_rm(dst);
    return full ? 4 : 1;
}
static int ted_put(int nf, char **files, const char *dir)
{
    uint64_t total = 0, done = 0;
    int k, rc;
    char d[600];
    struct stat st;
    if (ted_kind != 1) { fprintf(stderr, "gx-cart: copying to the EverDrive needs a TED PRO\n"); return 3; }
    snprintf(d, sizeof d, "%s", dir);
    while (*d && d[strlen(d) - 1] == '/') d[strlen(d) - 1] = 0;
    { char *s = d; while (*s == '/') s++; memmove(d, s, strlen(s) + 1); }
    for (k = 0; k < nf; k++) { if (stat(files[k], &st)) { perror(files[k]); return 1; } total += (uint64_t)st.st_size; }
    printf("total %llu %d\n", (unsigned long long)total, nf); fflush(stdout);
    if (pro_mkdirs(d)) return 1;
    for (k = 0; k < nf; k++) {
        char dst[900];
        uint32_t have, crc = 0, back = 0; int isd;
        uint64_t vd = 0;
        FILE *nul;
        double tw, tv;
        snprintf(dst, sizeof dst, "%s%s%s", d, *d ? "/" : "", base_of(files[k]));
        stat(files[k], &st);
        if (!pro_info(dst, &have, &isd) && !isd && have == (uint64_t)st.st_size) {
            printf("have %s\n", base_of(files[k])); done += have; fflush(stdout); continue;
        }
        printf("file %s %llu\n", base_of(files[k]), (unsigned long long)st.st_size); fflush(stdout);
        tw = now_s();
        if ((rc = pro_put(files[k], dst, &done, total, &crc))) { if (rc == 4) { printf("nospace\n"); fflush(stdout); } return rc; }
        printf("verify %s\n", base_of(files[k])); fflush(stdout);
        tw = now_s() - tw; tv = now_s();
        if (!(nul = fopen("/dev/null", "wb"))) return 1;
        rc = t_get(dst, nul, 0, &vd, (uint64_t)st.st_size, &back);
        fclose(nul);
        if (rc || back != crc) {
            fprintf(stderr, "gx-cart: %s on the EverDrive doesn't match (wrote %08x, read %08x)\n", dst, crc, back);
            pro_rm(dst);
            return rc ? 1 : 5;
        }
        tv = now_s() - tv;
        fprintf(stderr, "gx-cart: put %s: %llu KB written in %.1f s (%.0f KB/s, %s), checked in %.1f s\n", base_of(files[k]),
                (unsigned long long)st.st_size / 1024, tw, tw > 0 ? st.st_size / 1024.0 / tw : 0, proto >= 6 && bulk_ok() ? "bulk" : "acks over USB", tv);
        printf("ok %s %08x\n", base_of(files[k]), crc); fflush(stdout);
    }
    return 0;
}

#include "edfs.inc"

static int ted_main(int argc, char **argv)
{
    const char *sub = argc > 2 ? argv[2] : "";
    int rc, n, i;
    if (proto >= 4) {                                      /* a gx-cart killed mid-stream leaves the board streaming */
        uint8_t z[5] = { 0 }, t[4096];
        int got;
        cout(C_STREAM, z, 5, 0);
        if (bulk_ok()) while (libusb_bulk_transfer(h, 0x86, t, sizeof t, &got, 100) == 0 && got > 0) { }
    }
    if (!strcmp(sub, "detect")) {
        int k = proto >= 2 ? ted_detect() : 0;
        printf("ted %s\n", k == 1 ? "pro" : k == 2 ? "v2" : "none");
        return k ? 0 : 3;
    }
    if ((rc = ted_session())) return rc;
    if (!strcmp(sub, "ls")) {
        ent_t *v = NULL;
        n = ted_kind == 1 ? pro_ls(argc > 3 ? argv[3] : "", &v) : v2_ls(argc > 3 ? argv[3] : "", &v);
        if (n < 0) return 1;
        printf("ted %s\n", ted_kind == 1 ? "pro" : "v2");
        for (i = 0; i < n; i++) {
            if (v[i].dir) printf("d %s\n", v[i].name);
            else printf("f %u %s\n", v[i].size, v[i].name);
        }
        return 0;
    }
    if (!strcmp(sub, "put") && argc > 4) return ted_put(argc - 4, argv + 4, argv[3]);
    if (!strcmp(sub, "rm") && argc > 3) {
        if (ted_kind != 1) return 3;
        rc = pro_rm(argv[3]);
        return rc == 0 || rc == 4 ? 0 : 1;                   /* 4: not there, nothing to remove */
    }
    if (!strcmp(sub, "get") && argc > 4) {
        uint32_t size, crc; int isdir; uint64_t done = 0;
        FILE *f;
        if (t_info(argv[3], &size, &isdir) || isdir) { fprintf(stderr, "gx-cart: %s: not found\n", argv[3]); return 1; }
        if (!(f = fopen(argv[4], "wb"))) { perror(argv[4]); return 1; }
        rc = t_get(argv[3], f, 0, &done, size, &crc);
        if (fclose(f) || rc) { remove(argv[4]); fprintf(stderr, "gx-cart: copy failed\n"); return 1; }
        printf("crc %08x size %u\n", crc, size);
        return 0;
    }
    if (!strcmp(sub, "getset") && argc > 4) {           /* a game and the files it names */
        /* --early (a .cue): play while copying. The files are made full size first (the emulator reads
         * the track list from their sizes), then copied front to back, data files first when the cue has
         * one file per track; "ready" is printed once the data tracks (all but a trailing copy of the
         * data track) and the first music track after them are in. A ".archgx-copying" marker in the
         * folder means "not finished": files are then copied again whatever their size. */
        char dir[600], names[64][300], src[700], dst[900], mark[920];
        uint32_t sizes[64];
        int nf = 0, k, early = argc > 5 && !strcmp(argv[5], "--early"), order[64], no = 0, marked;
        uint64_t total = 0, done = 0;
        struct statvfs vs;
        struct { int file, no, audio, ss; long start; } tr[100];
        int nt = 0;
        snprintf(dir, sizeof dir, "%s", argv[3]);
        { char *s = strrchr(dir, '/'), *b = strrchr(dir, '\\'); if (b > s) s = b; if (s) *s = 0; else dir[0] = 0; }
        snprintf(names[nf++], 300, "%s", base_of(argv[3]));
        snprintf(mark, sizeof mark, "%s/.archgx-copying", argv[4]);
        { struct stat sb; marked = stat(mark, &sb) == 0; }
        if (ends_with(argv[3], ".cue")) {                  /* read the cue first */
            FILE *t = tmpfile(); uint32_t sz; int isd; char line[600];
            if (!t || t_info(argv[3], &sz, &isd) || isd || sz > 65536 || t_get(argv[3], t, 0, &done, 0, NULL)) { fprintf(stderr, "gx-cart: can't read %s\n", argv[3]); return 1; }
            done = 0; rewind(t);
            while (fgets(line, sizeof line, t) && nf < 64) {
                char *p = line; while (isspace((unsigned char)*p)) p++;
                if (!strncasecmp(p, "TRACK ", 6) && nt < 100 && nf > 1) {
                    char *m = p + 6; int n = (int)strtol(m, &m, 10);
                    while (*m == ' ') m++;
                    tr[nt].file = nf - 1; tr[nt].no = n; tr[nt].audio = !strncasecmp(m, "AUDIO", 5);
                    tr[nt].ss = strstr(m, "2048") ? 2048 : strstr(m, "2336") ? 2336 : 2352; tr[nt].start = -1; nt++;
                    continue;
                }
                if (!strncasecmp(p, "INDEX ", 6) && nt && tr[nt - 1].start < 0) {
                    int i, mm, ss, ff;
                    if (sscanf(p + 6, "%d %d:%d:%d", &i, &mm, &ss, &ff) == 4) tr[nt - 1].start = ((long)mm * 60 + ss) * 75 + ff;
                    continue;
                }
                if (strncasecmp(p, "FILE ", 5)) continue;
                p += 5; while (*p == ' ') p++;
                if (*p == '"') { char *q = strchr(p + 1, '"'); if (!q) continue; *q = 0; p++; }
                else { char *q = strchr(p, ' '); if (q) *q = 0; }
                snprintf(names[nf++], 300, "%s", base_of(p));
            }
            fclose(t);
        } else if (ends_with(argv[3], ".ccd")) {
            char b[290]; snprintf(b, sizeof b, "%.289s", names[0]); b[strlen(b) - 4] = 0;
            snprintf(names[nf++], 300, "%s.img", b); snprintf(names[nf++], 300, "%s.sub", b);
            early = 0;
        } else early = 0;
        for (k = 0; k < nf; k++) {                         /* sizes; skip files already there */
            int isd; struct stat sb;
            snprintf(src, sizeof src, "%s%s%s", dir, *dir ? "/" : "", names[k]);
            if (t_info(src, &sizes[k], &isd) || isd) { if (k && ends_with(names[k], ".sub")) { sizes[k] = 0xFFFFFFFFu; continue; }
                                                         fprintf(stderr, "gx-cart: missing %s\n", src); return 1; }
            snprintf(dst, sizeof dst, "%s/%s", argv[4], names[k]);
            if (!marked && !stat(dst, &sb) && (uint64_t)sb.st_size == sizes[k]) { printf("have %s\n", names[k]); sizes[k] = 0; continue; }
            total += sizes[k];
        }
        if (!statvfs(argv[4], &vs) && (uint64_t)vs.f_bavail * vs.f_frsize < total + (16u << 20)) {
            printf("nospace %llu %llu\n", (unsigned long long)total, (unsigned long long)vs.f_bavail * vs.f_frsize);
            return 4;
        }
        /* copy order: the cue, then files holding data tracks, then the rest in cue order */
        order[no++] = 0;
        if (early) for (k = 0; k < nt; k++) if (!tr[k].audio) {
            int j, seen = 0;
            for (j = 0; j < no; j++) seen |= order[j] == tr[k].file;
            if (!seen) order[no++] = tr[k].file;
        }
        for (k = 1; k < nf; k++) { int j, seen = 0; for (j = 0; j < no; j++) seen |= order[j] == k; if (!seen) order[no++] = k; }
        ready_at = early ? 0 : UINT64_MAX; ready_said = 0;
        if (early && total) {                              /* where in the copy the game can start */
            int lastdata = nt && !tr[nt - 1].audio, ndata = 0, firstdata = -1, needaudio = 1;
            for (k = 0; k < nt; k++) if (!tr[k].audio) { ndata++; if (firstdata < 0) firstdata = tr[k].no; }
            for (k = 0; k < nt; k++) {
                int need = 0, j, uniform = 1;
                uint64_t before = 0, endb;
                if (!tr[k].audio) need = !(lastdata && k == nt - 1 && ndata > 1);
                else if (needaudio && (firstdata < 0 || tr[k].no > firstdata)) { need = 1; needaudio = 0; }
                if (!need || !sizes[tr[k].file] || sizes[tr[k].file] == 0xFFFFFFFFu) continue;
                for (j = 0; j < no && order[j] != tr[k].file; j++)
                    if (sizes[order[j]] != 0xFFFFFFFFu) before += sizes[order[j]];
                endb = sizes[tr[k].file];
                for (j = 0; j < nt; j++) if (tr[j].file == tr[k].file && tr[j].ss != tr[k].ss) uniform = 0;
                if (uniform && k + 1 < nt && tr[k + 1].file == tr[k].file && tr[k + 1].start > 0)
                    endb = (uint64_t)tr[k + 1].start * tr[k].ss;
                if (before + endb > ready_at) ready_at = before + endb;
            }
        }
        printf("total %llu %d\n", (unsigned long long)total, nf);
        if (early) printf("readyat %llu\n", (unsigned long long)ready_at);
        if (early && total) {                              /* full-size files first: the emulator needs the track list */
            double tp = now_s();
            FILE *m = fopen(mark, "w");
            if (m) fclose(m);
            for (k = 1; k < nf; k++) {
                FILE *f;
                if (!sizes[k] || sizes[k] == 0xFFFFFFFFu) continue;
                snprintf(dst, sizeof dst, "%s/%s", argv[4], names[k]);
                printf("prepare %s %u\n", names[k], sizes[k]); fflush(stdout);
                if (!(f = fopen(dst, "wb")) || ftruncate(fileno(f), sizes[k]) || fclose(f)) { perror(dst); return 1; }
            }
            printf("prepared in %.1f s\n", now_s() - tp);
        }
        if (early && ready_at == 0) { printf("ready\n"); ready_said = 1; }
        for (k = 0; k < no; k++) {
            int i = order[k];
            FILE *f; char tmp[910]; uint32_t crc;
            if (!sizes[i] || sizes[i] == 0xFFFFFFFFu) continue;
            snprintf(src, sizeof src, "%s%s%s", dir, *dir ? "/" : "", names[i]);
            snprintf(dst, sizeof dst, "%s/%s", argv[4], names[i]);
            snprintf(tmp, sizeof tmp, "%s.part", dst);
            printf("file %s %u\n", names[i], sizes[i]);
            if (!(f = fopen(early && i ? dst : tmp, early && i ? "r+b" : "wb"))) { perror(dst); return 1; }
            rc = t_get(src, f, 0, &done, total, &crc);
            if (fclose(f) || rc) { if (!(early && i)) remove(tmp); fprintf(stderr, "gx-cart: copy of %s failed\n", names[i]); return 1; }
            if (!(early && i) && rename(tmp, dst)) { perror(dst); return 1; }
            printf("done %s %08x\n", names[i], crc);
        }
        progress(total, total);
        remove(mark);
        printf("ok %s\n", names[0]);
        return 0;
    }
    if (!strcmp(sub, "mount") && argc > 5) return fb_mount(argv[3], argv[4], argv[5]);   /* instant play (edfs.inc) */
    if (!strcmp(sub, "speed") && argc > 3) {
        uint32_t size; int isdir; uint64_t done = 0, n;
        FILE *f = fopen("/dev/null", "wb");
        double t0;
        if (t_info(argv[3], &size, &isdir) || isdir || !f) return 1;
        n = size < (1u << 20) ? size : (1u << 20);
        t0 = now_s();
        if (t_get(argv[3], f, n, &done, n, NULL)) return 1;
        printf("speed %s%s %.1f KB/s (%llu bytes)\n", ted_kind == 1 ? (proto >= 3 ? "pro-memory" : "pro-fifo") : "v2", bulk_ok() ? "-bulk" : "",
               n / 1024.0 / (now_s() - t0), (unsigned long long)n);
        return 0;
    }
    fprintf(stderr, "usage: gx-cart ted detect|ls <dir>|get <path> <out>|getset <path> <dir> [--early]|mount <cue> <dir> <mnt>|speed <path>\n");
    return 1;
}
