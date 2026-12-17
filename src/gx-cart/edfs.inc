/* ------------------------------------------------------------------ instant play (FUSE)
 * gx-cart ted mount <game.cue on the cart> <library folder> <mount point>
 *
 * A CD game on a Turbo EverDrive played at once: the mount point shows the .cue and every file it
 * names at full size. Reads the emulator makes are served from the library folder when already
 * copied, else fetched from the cart there and then (128 KB blocks, with read-ahead) and kept in a
 * side file. Meanwhile the game is copied into the library folder front to back. The kernel's FUSE
 * protocol is spoken directly over /dev/fuse (the console's kernel has FUSE built in; no libfuse).
 *
 * Output: "mounted", then "progress copy <pct> <done> <total>" lines, "copied" when the library copy
 * is complete (".archgx-copying" marker removed). Serves until SIGTERM/SIGINT or <mount point>.stop
 * appears, then unmounts. Exit 0, or 1 on error (unfinished copies keep the marker).
 */
#include <sys/mount.h>
#include <sys/uio.h>
#include <poll.h>
#include <signal.h>
#include <fcntl.h>
#include <errno.h>

#define FB_BLK   (128u * 1024)       /* cache block */
#define FB_BG    2                   /* blocks per background step (256 KB) */
#define FB_FILES 64

/* FUSE protocol 7.23 (what the console's 4.4 kernel speaks; newer kernels accept it) */
struct f_in { uint32_t len, opcode; uint64_t unique, nodeid; uint32_t uid, gid, pid, pad; };
struct f_out { uint32_t len; int32_t error; uint64_t unique; };
struct f_attr { uint64_t ino, size, blocks, atime, mtime, ctime; uint32_t atimens, mtimens, ctimens, mode, nlink, uid, gid, rdev, blksize, pad; };
struct f_entry { uint64_t nodeid, generation, entry_valid, attr_valid; uint32_t entry_valid_ns, attr_valid_ns; struct f_attr attr; };
struct f_attr_out { uint64_t attr_valid; uint32_t attr_valid_ns, dummy; struct f_attr attr; };
struct f_init_out { uint32_t major, minor, max_readahead, flags; uint16_t max_background, congestion; uint32_t max_write, time_gran, unused[9]; };
struct f_open_out { uint64_t fh; uint32_t open_flags, pad; };
struct f_read_in { uint64_t fh, offset; uint32_t size, read_flags; };
struct f_statfs { uint64_t blocks, bfree, bavail, files, ffree; uint32_t bsize, namelen, frsize, pad, spare[6]; };
enum { F_LOOKUP = 1, F_FORGET = 2, F_GETATTR = 3, F_OPEN = 14, F_READ = 15, F_STATFS = 17, F_RELEASE = 18,
       F_FLUSH = 25, F_INIT = 26, F_OPENDIR = 27, F_READDIR = 28, F_RELEASEDIR = 29, F_ACCESS = 34,
       F_INTERRUPT = 36, F_DESTROY = 38, F_BATCH_FORGET = 42 };

static struct fb_file {
    char name[300];          /* as the cue names it (index 0 = the .cue) */
    char cart[700];          /* path on the cart */
    uint64_t size, done;     /* done: bytes written to the library file, front to back */
    int64_t *side;           /* per block: offset in the side file, or -1 */
    uint32_t v2first;        /* TED v2: first cluster */
    int lib;                 /* library file (write + read) */
} fb[FB_FILES];
static int fb_n, fb_side = -1, fb_cur = -1;      /* fb_cur: file open on the PRO */
static uint64_t fb_sidelen, fb_pos = UINT64_MAX; /* PRO file pointer after the last read */
static volatile sig_atomic_t fb_stop;
static unsigned fb_nfetch, fb_nahead;          /* blocks fetched for the emulator / read ahead */
static void fb_sig(int s) { (void)s; fb_stop = 1; }

/* read len bytes at off of cart file i into buf */
static int fb_cart_read(int i, uint64_t off, uint32_t len, uint8_t *buf)
{
    if (ted_kind == 1) {
        int tries;
        for (tries = 0; tries <= 3; tries++) {
            const char *why = NULL;
            uint8_t a[600], ad[4] = { 0, 0, 0, 0 };
            uint32_t o;
            if (tries) {
                fprintf(stderr, "gx-cart: mount: retry %d at %s +%llu\n", tries, fb[i].name, (unsigned long long)off);
                if (pro_recover(off)) { sleep(1); continue; }
                fb_pos = off;
            }
            if (fb_cur != i) {                              /* open this file on the cart */
                uint32_t sz; int isd;
                if (fb_cur >= 0) { pro_cmd(0xCE, NULL, 0); pro_check(5); }
                fb_cur = -1;
                if (pro_info(fb[i].cart, &sz, &isd)) { why = "not found"; goto fail; }
                a[0] = 0x01;
                if (pro_cmd(0xC9, a, 1 + put_str(a + 1, pro_path)) || pro_check(15)) { why = "open failed"; goto fail; }
                fb_cur = i; fb_pos = 0;
            }
            if (fb_pos != off) {                            /* seek */
                uint8_t o4[4] = { off, off >> 8, off >> 16, off >> 24 };
                if (pro_cmd(0xCF, o4, 4) || pro_check(5)) { why = "seek failed"; goto fail; }
                fb_pos = off;
            }
            if (pro_memload(len, &why)) goto fail;
            fb_pos = off + len;
            if (cout(C_PRO_MEM_ADDR, ad, 4, 0) != 4) { why = "memory address refused"; goto fail; }
            if (bulk_ok()) {
                if (stream_open(1, len) || bulk_in(buf, len)) { why = "bulk read failed"; goto fail; }
            } else for (o = 0; o < len; o += CHUNK) {
                int q = len - o > CHUNK ? CHUNK : (int)(len - o);
                if (cin(C_PRO_MEM_READ, buf + o, q) != q) { why = "memory read failed"; goto fail; }
            }
            return 0;
fail:
            fprintf(stderr, "gx-cart: mount: %s +%llu: %s\n", fb[i].name, (unsigned long long)off, why);
            fb_pos = UINT64_MAX;
        }
        return -1;
    } else {                                                /* TED v2: our FAT32 */
        static uint8_t sec[64 * 512];
        uint64_t cbytes = (uint64_t)spc * 512, p = off;
        uint32_t c = fb[i].v2first, k, got = 0;
        static uint32_t lc_file = UINT32_MAX, lc_clus; static uint64_t lc_idx;   /* chain position cache */
        uint64_t idx = off / cbytes;
        if (lc_file == (uint32_t)i && lc_idx <= idx) { c = lc_clus; k = (uint32_t)lc_idx; } else k = 0;
        for (; k < idx && c >= 2 && c < 0x0FFFFFF8; k++) c = v2_next(c);
        while (got < len && c >= 2 && c < 0x0FFFFFF8) {
            uint32_t inoff = (uint32_t)(p % cbytes), s0 = inoff / 512, ns = (uint32_t)((cbytes - inoff + 511) / 512);
            if (ns > 64) ns = 64;
            if (v2_sectors(data0 + (c - 2) * spc + s0, (int)ns, sec)) return -1;
            {   uint32_t from = inoff % 512, n = ns * 512 - from;
                if (n > len - got) n = len - got;
                if (n > cbytes - inoff) n = (uint32_t)(cbytes - inoff);
                memcpy(buf + got, sec + from, n); got += n; p += n; }
            if (p % cbytes == 0) { lc_file = i; lc_idx = p / cbytes; c = v2_next(c); lc_clus = c; }
        }
        return got == len ? 0 : -1;
    }
}
static uint32_t fb_blen(int i, uint64_t b) { uint64_t o = b * FB_BLK; return (uint32_t)(fb[i].size - o < FB_BLK ? fb[i].size - o : FB_BLK); }
static int fb_have(int i, uint64_t b) { return (b + 1) * FB_BLK <= fb[i].done || fb[i].done == fb[i].size || fb[i].side[b] >= 0; }
/* fetch blocks b..b+n-1 (all missing) from the cart into the side file */
static int fb_fetch(int i, uint64_t b, int n)
{
    static uint8_t buf[FB_BG * 4 * FB_BLK];
    uint64_t off = b * FB_BLK, k;
    uint32_t len = 0;
    for (k = 0; k < (uint64_t)n; k++) len += fb_blen(i, b + k);
    if (fb_cart_read(i, off, len, buf)) return -1;
    if (pwrite(fb_side, buf, len, (off_t)fb_sidelen) != (ssize_t)len) return -1;
    for (k = 0; k < (uint64_t)n; k++) fb[i].side[b + k] = (int64_t)(fb_sidelen + k * FB_BLK);
    fb_sidelen += len;
    return 0;
}
/* read-ahead queue (blocks the emulator will probably want next) */
static struct { int i; uint64_t b; } fb_q[16];
static int fb_qn;
static void fb_queue(int i, uint64_t b)
{
    int k;
    if (b * FB_BLK >= fb[i].size || fb_have(i, b)) return;
    for (k = 0; k < fb_qn; k++) if (fb_q[k].i == i && fb_q[k].b == b) return;
    if (fb_qn < 16) { fb_q[fb_qn].i = i; fb_q[fb_qn].b = b; fb_qn++; }
}
/* serve len bytes at off of file i (a READ) */
static int fb_read(int i, uint64_t off, uint32_t len, uint8_t *dst)
{
    uint32_t got = 0;
    if (off >= fb[i].size) return 0;
    if (off + len > fb[i].size) len = (uint32_t)(fb[i].size - off);
    while (got < len) {
        uint64_t p = off + got, b = p / FB_BLK, inb = p % FB_BLK;
        uint32_t n = (uint32_t)(FB_BLK - inb);
        if (n > len - got) n = len - got;
        if (p + n <= fb[i].done) { if (pread(fb[i].lib, dst + got, n, (off_t)p) != (ssize_t)n) return -1; }
        else {
            if (fb[i].side[b] < 0) {
                if (fb_fetch(i, b, 1)) return -1;
                fb_nfetch++;
                fb_queue(i, b + 1); fb_queue(i, b + 2);        /* sequential reads: stay ahead */
            }
            if (pread(fb_side, dst + got, n, (off_t)(fb[i].side[b] + (int64_t)inb)) != (ssize_t)n) return -1;
        }
        got += n;
    }
    return (int)got;
}
/* one background step: extend the library copy of the first unfinished file */
static int fb_bg(uint64_t *done, uint64_t total)
{
    static uint8_t buf[FB_BG * FB_BLK];
    int i;
    for (i = 0; i < fb_n && fb[i].done == fb[i].size; i++) { }
    if (i == fb_n) return 1;                               /* all copied */
    {
        uint64_t b = fb[i].done / FB_BLK, k, n = 0;
        uint32_t len = 0;
        if (fb[i].side[b] >= 0) {                           /* already fetched for the emulator */
            len = fb_blen(i, b);
            if (pread(fb_side, buf, len, (off_t)fb[i].side[b]) != (ssize_t)len) return -1;
        } else {
            for (k = b; k < b + FB_BG && k * FB_BLK < fb[i].size && fb[i].side[k] < 0; k++) { len += fb_blen(i, k); n++; }
            if (fb_cart_read(i, b * FB_BLK, len, buf)) return -1;
        }
        if (pwrite(fb[i].lib, buf, len, (off_t)fb[i].done) != (ssize_t)len) return -1;
        fb[i].done += len; *done += len;
        progress(*done, total);
    }
    return 0;
}
static void fb_attr(struct f_attr *a, uint64_t ino)
{
    memset(a, 0, sizeof *a);
    a->ino = ino;
    if (ino == 1) { a->mode = 040555; a->nlink = 2; }
    else { a->mode = 0100444; a->nlink = 1; a->size = fb[ino - 2].size; a->blocks = (a->size + 511) / 512; }
    a->blksize = 4096;
}
static void fb_reply(int fd, uint64_t unique, int err, const void *p, size_t n)
{
    struct f_out o = { (uint32_t)(sizeof o + n), err, unique };
    struct iovec v[2] = { { &o, sizeof o }, { (void *)p, n } };
    if (writev(fd, v, n ? 2 : 1) < 0 && errno != ENOENT) { /* the request was interrupted */ }
}
static int fb_serve(int fd, uint8_t *req, ssize_t rl)
{
    struct f_in *h = (struct f_in *)req;
    uint8_t *arg = req + sizeof *h;
    static uint8_t out[FB_BG * 4 * FB_BLK + 4096];
    (void)rl;
    switch (h->opcode) {
    case F_INIT: {
        struct f_init_out o; memset(&o, 0, sizeof o);
        o.major = 7; o.minor = 23; o.max_readahead = FB_BLK; o.max_background = 16; o.congestion = 12;
        o.max_write = 4096; o.time_gran = 1;
        fb_reply(fd, h->unique, 0, &o, sizeof o);
        break; }
    case F_LOOKUP: {
        int i;
        struct f_entry e;
        for (i = 0; i < fb_n && strcmp(fb[i].name, (char *)arg); i++) { }
        if (h->nodeid != 1 || i == fb_n) { fb_reply(fd, h->unique, -ENOENT, NULL, 0); break; }
        memset(&e, 0, sizeof e);
        e.nodeid = (uint64_t)i + 2; e.entry_valid = e.attr_valid = 3600;
        fb_attr(&e.attr, e.nodeid);
        fb_reply(fd, h->unique, 0, &e, sizeof e);
        break; }
    case F_GETATTR: {
        struct f_attr_out a; memset(&a, 0, sizeof a);
        if (h->nodeid != 1 && (h->nodeid < 2 || h->nodeid >= (uint64_t)fb_n + 2)) { fb_reply(fd, h->unique, -ENOENT, NULL, 0); break; }
        a.attr_valid = 3600; fb_attr(&a.attr, h->nodeid);
        fb_reply(fd, h->unique, 0, &a, sizeof a);
        break; }
    case F_OPEN: case F_OPENDIR: {
        struct f_open_out o = { h->nodeid, h->opcode == F_OPEN ? 2u /* FOPEN_KEEP_CACHE */ : 0u, 0 };
        fb_reply(fd, h->unique, 0, &o, sizeof o);
        break; }
    case F_READ: {
        struct f_read_in *r = (struct f_read_in *)arg;
        uint32_t n = r->size > sizeof out ? (uint32_t)sizeof out : r->size;
        int got;
        if (h->nodeid < 2 || h->nodeid >= (uint64_t)fb_n + 2) { fb_reply(fd, h->unique, -EBADF, NULL, 0); break; }
        if (getenv("GX_EDFS_DEBUG")) fprintf(stderr, "edfs: READ %s +%llu %u (copied %llu)\n", fb[h->nodeid - 2].name, (unsigned long long)r->offset, n, (unsigned long long)fb[h->nodeid - 2].done);
        got = fb_read((int)h->nodeid - 2, r->offset, n, out);
        if (got < 0) fb_reply(fd, h->unique, -EIO, NULL, 0); else fb_reply(fd, h->unique, 0, out, (size_t)got);
        break; }
    case F_READDIR: {
        struct f_read_in *r = (struct f_read_in *)arg;
        size_t used = 0;
        uint64_t k;
        for (k = r->offset; k < (uint64_t)fb_n + 2; k++) {
            const char *nm = k == 0 ? "." : k == 1 ? ".." : fb[k - 2].name;
            size_t nl = strlen(nm), rec = (24 + nl + 7) & ~(size_t)7;
            uint8_t *d = out + used;
            if (used + rec > r->size) break;
            memset(d, 0, rec);
            *(uint64_t *)d = k < 2 ? 1 : k; *(uint64_t *)(d + 8) = k + 1;
            *(uint32_t *)(d + 16) = (uint32_t)nl; *(uint32_t *)(d + 20) = k < 2 ? 4 : 8;   /* DT_DIR / DT_REG */
            memcpy(d + 24, nm, nl);
            used += rec;
        }
        fb_reply(fd, h->unique, 0, out, used);
        break; }
    case F_STATFS: {
        struct f_statfs s; memset(&s, 0, sizeof s);
        s.bsize = s.frsize = 4096; s.namelen = 255; s.files = (uint64_t)fb_n;
        fb_reply(fd, h->unique, 0, &s, sizeof s);
        break; }
    case F_RELEASE: case F_RELEASEDIR: case F_FLUSH: case F_ACCESS:
        fb_reply(fd, h->unique, 0, NULL, 0); break;
    case F_FORGET: case F_BATCH_FORGET: case F_INTERRUPT: break;   /* no reply */
    case F_DESTROY: fb_reply(fd, h->unique, 0, NULL, 0); return 1;
    default: fb_reply(fd, h->unique, -ENOSYS, NULL, 0);
    }
    return 0;
}

static int fb_mount(const char *cue, const char *libdir, const char *mnt)
{
    char dir[600], line[600], p2[1000], mark[920], stopf[700];
    FILE *t;
    uint32_t sz; int isd, fd, k, rc = 1, copied = 0;
    uint64_t total = 0, done = 0;
    static uint8_t req[FB_BG * 4 * FB_BLK + 8192];
    struct sigaction sa;

    snprintf(dir, sizeof dir, "%s", cue);
    { char *s = strrchr(dir, '/'), *b = strrchr(dir, '\\'); if (b > s) s = b; if (s) *s = 0; else dir[0] = 0; }
    snprintf(stopf, sizeof stopf, "%s.stop", mnt);
    remove(stopf);
    memset(fb, 0, sizeof fb);                               /* fresh state for every mount */
    fb_side = -1; fb_cur = -1; fb_sidelen = 0; fb_pos = UINT64_MAX; fb_qn = 0; fb_stop = 0; fb_nfetch = fb_nahead = 0;
    /* the cue: read it, list the files it names */
    snprintf(fb[0].name, sizeof fb[0].name, "%s", base_of(cue));
    snprintf(fb[0].cart, sizeof fb[0].cart, "%s", cue);
    fb_n = 1;
    if (!(t = tmpfile()) || t_info(cue, &sz, &isd) || isd || sz > 65536 || t_get(cue, t, 0, &done, 0, NULL)) { fprintf(stderr, "gx-cart: can't read %s\n", cue); return 1; }
    done = 0; rewind(t);
    while (fgets(line, sizeof line, t) && fb_n < FB_FILES) {
        char *p = line; while (isspace((unsigned char)*p)) p++;
        if (strncasecmp(p, "FILE ", 5)) continue;
        p += 5; while (*p == ' ') p++;
        if (*p == '"') { char *q = strchr(p + 1, '"'); if (!q) continue; *q = 0; p++; }
        else { char *q = strchr(p, ' '); if (q) *q = 0; }
        snprintf(fb[fb_n].name, sizeof fb[fb_n].name, "%s", base_of(p));
        snprintf(fb[fb_n].cart, sizeof fb[fb_n].cart, "%s%s%s", dir, *dir ? "/" : "", base_of(p));
        fb_n++;
    }
    {   /* mkdir -p */
        char d[600], *q;
        snprintf(d, sizeof d, "%s", libdir);
        for (q = d + 1; *q; q++) if (*q == '/') { *q = 0; mkdir(d, 0777); *q = '/'; }
        mkdir(d, 0777);
    }
    snprintf(mark, sizeof mark, "%s/.archgx-copying", libdir);
    { FILE *m = fopen(mark, "w"); if (m) fclose(m); }
    for (k = 0; k < fb_n; k++) {                            /* sizes, library files, block maps */
        uint64_t nb;
        if (t_info(fb[k].cart, &sz, &isd) || isd) { fprintf(stderr, "gx-cart: missing %s\n", fb[k].cart); return 1; }
        fb[k].size = sz; total += sz;
        if (ted_kind == 2) { ent_t e; if (v2_find(fb[k].cart, &e, &fb[k].v2first)) return 1; }
        snprintf(p2, sizeof p2, "%s/%s", libdir, fb[k].name);
        if ((fb[k].lib = open(p2, O_RDWR | O_CREAT | O_TRUNC, 0666)) < 0) { perror(p2); return 1; }
        nb = (fb[k].size + FB_BLK - 1) / FB_BLK + 1;
        fb[k].side = malloc(nb * sizeof *fb[k].side);
        { uint64_t b; for (b = 0; b < nb; b++) fb[k].side[b] = -1; }
    }
    {   /* the cue goes into the library at once (it's tiny) */
        rewind(t);
        while ((k = (int)fread(req, 1, 4096, t)) > 0) { if (write(fb[0].lib, req, k) != k) return 1; }
        fb[0].done = fb[0].size; done = fb[0].size;
        fclose(t);
    }
    snprintf(p2, sizeof p2, "%s/.archgx-blocks", libdir);
    if ((fb_side = open(p2, O_RDWR | O_CREAT | O_TRUNC, 0666)) < 0) { perror(p2); return 1; }
    {
        struct statvfs vs;
        if (!statvfs(libdir, &vs) && (uint64_t)vs.f_bavail * vs.f_frsize < total + (32u << 20)) {
            printf("nospace %llu %llu\n", (unsigned long long)total, (unsigned long long)vs.f_bavail * vs.f_frsize);
            return 4;
        }
    }
    /* mount */
    if ((fd = open("/dev/fuse", O_RDWR)) < 0) { perror("/dev/fuse"); return 1; }
    mkdir(mnt, 0755);
    snprintf(p2, sizeof p2, "fd=%d,rootmode=40000,user_id=0,group_id=0,allow_other,max_read=%u", fd, FB_BG * 4 * FB_BLK);
    if (mount("gxedfs", mnt, "fuse", MS_NOSUID | MS_NODEV | MS_RDONLY, p2)) { perror("gx-cart: mount"); close(fd); return 1; }
    memset(&sa, 0, sizeof sa); sa.sa_handler = fb_sig;
    sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL);
    printf("total %llu %d\nmounted\n", (unsigned long long)total, fb_n); fflush(stdout);
    progress(done, total);
    while (!fb_stop) {
        struct pollfd pf = { fd, POLLIN, 0 };
        int busy = fb_qn || !copied;
        struct stat sb;
        int pr = poll(&pf, 1, busy ? 0 : 500);
        if (pr > 0 && (pf.revents & POLLIN)) {
            ssize_t n = read(fd, req, sizeof req);
            if (n < 0) { if (errno == EINTR || errno == ENOENT || errno == EAGAIN) continue; if (errno == ENODEV) break; perror("gx-cart: /dev/fuse"); break; }
            if (fb_serve(fd, req, n)) break;
            continue;                                      /* the emulator first */
        }
        if (pr > 0 && (pf.revents & (POLLERR | POLLHUP))) break;
        if (fb_qn) {                                       /* read-ahead */
            int i = fb_q[0].i; uint64_t b = fb_q[0].b;
            memmove(fb_q, fb_q + 1, --fb_qn * sizeof fb_q[0]);
            if (!fb_have(i, b)) { if (fb_fetch(i, b, 1)) fprintf(stderr, "gx-cart: mount: read-ahead failed\n"); else fb_nahead++; }
            continue;
        }
        if (!copied) {
            int r;
            if (getenv("GX_EDFS_BG_DELAY_MS")) usleep(1000 * atoi(getenv("GX_EDFS_BG_DELAY_MS")));   /* tests: a slow copy */
            r = fb_bg(&done, total);
            if (r < 0) { fprintf(stderr, "gx-cart: mount: copy failed\n"); break; }
            if (r == 1) {
                copied = 1;
                for (k = 0; k < fb_n; k++) fsync(fb[k].lib);
                close(fb_side); fb_side = -1;               /* every read now comes from the library */
                snprintf(p2, sizeof p2, "%s/.archgx-blocks", libdir);
                remove(p2); remove(mark);
                progress(total, total);
                printf("copied\n"); fflush(stdout);
            }
        }
        if (!stat(stopf, &sb)) break;
    }
    printf("served %u blocks fetched for the game, %u read ahead\n", fb_nfetch, fb_nahead);
    umount2(mnt, MNT_DETACH);
    close(fd);
    remove(stopf);
    if (fb_cur >= 0 && ted_kind == 1) { pro_cmd(0xCE, NULL, 0); pro_check(5); }
    for (k = 0; k < fb_n; k++) close(fb[k].lib);
    if (copied) rc = 0;
    else { printf("stopped %llu %llu\n", (unsigned long long)done, (unsigned long long)total); rc = 0; }
    return rc;
}
