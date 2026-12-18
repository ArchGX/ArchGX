/* ------------------------------------------------------------------ instant play (FUSE)
 * gx-cart ted mount <game.cue on the cart> <library folder> <mount point>
 *
 * A CD game on a Turbo EverDrive played without waiting for the copy: the mount point shows the .cue
 * and every file it names at full size. The kernel's FUSE protocol is spoken directly over /dev/fuse
 * (the console's kernel has FUSE built in; no libfuse).
 *
 * Two threads, so a read the emulator makes never waits behind cart traffic it didn't ask for:
 *  - the main thread answers FUSE requests. Data already here (library file, or the side file of
 *    blocks fetched out of order) is returned at once; a block not here yet is handed to the worker
 *    as urgent, and the read waits for that block alone.
 *  - the worker does all the cart I/O, in this order: the urgent block; keeping each stream the
 *    game reads (CD music, data) up to 4 MB ahead; the head start; then the library copy, front to
 *    back. Once the game runs, every fetch is a single 128 KB block, so a block the game is waiting
 *    for never queues behind more than one other block.
 * Head start: before "ready", the start of every data track (2 MB) and of every music track (256 KB)
 * is fetched in 512 KB pieces, at most 6 MB or 20 s, so the game's first reads and the first
 * second or so of each tune are already here.
 *
 * Output: "total", "mounted", "progress head <pct> <done> <total>" lines, "ready", then
 * "progress copy <pct> <done> <total>" lines and "copied" when the library copy is complete
 * (".archgx-copying" marker removed). Statistics every 30 s on stderr, and a summary at the end.
 * Serves until SIGTERM/SIGINT or <mount point>.stop appears, then unmounts. Exit 0, 1 on error,
 * 4 no space (unfinished copies keep the marker).
 */
#include <sys/mount.h>
#include <sys/uio.h>
#include <poll.h>
#include <signal.h>
#include <fcntl.h>
#include <errno.h>
#include <pthread.h>

#define FB_BLK        (128u * 1024)  /* cache block */
#define FB_HSTEP      4              /* blocks per fetch for the head start (512 KB, before the game runs) */
#define FB_FILES      64
#define FB_TRACKS     100
#define FB_NS         3              /* streams followed at once */
#define FB_AHEAD      (4u << 20)     /* read-ahead per stream (~24 s of CD music) */
#define FB_HEAD_DATA  (2u << 20)
#define FB_HEAD_AUDIO (256u * 1024)  /* ~1.5 s of music, until stream-ahead takes over */
#define FB_HEAD_MAX   (6u << 20)
#define FB_HEAD_SECS  20
#define FB_MAXREAD    (512u * 1024)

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
    int ntr;                 /* tracks that start in this file */
    struct { uint64_t off; int audio; } tr[FB_TRACKS];
} fb[FB_FILES];
static int fb_n, fb_side = -1, fb_cur = -1;      /* fb_cur: file open on the PRO (worker only) */
static uint64_t fb_sidelen, fb_pos = UINT64_MAX; /* worker only */
static volatile sig_atomic_t fb_stop;
static void fb_sig(int s) { (void)s; fb_stop = 1; }

/* shared between the threads, under fb_mx */
static pthread_mutex_t fb_mx = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t fb_cv_work = PTHREAD_COND_INITIALIZER, fb_cv_got = PTHREAD_COND_INITIALIZER;
static int fb_urg_i = -1, fb_err, fb_wstop, fb_copied, fb_dirty, fb_ready;
static uint64_t fb_urg_b, fb_total, fb_tdone;
static struct { int i; uint64_t pos, seq; double t; } fb_s[FB_NS];
static struct { int i; uint64_t off, end; } fb_h[2 * FB_TRACKS];
static int fb_hn, fb_hk;
static uint64_t fb_htotal, fb_hdone;
/* statistics */
static unsigned fb_nurg, fb_nstream, fb_nhead, fb_nreads, fb_nwaits, fb_iv_reads, fb_iv_waits;
static double fb_wait_tot, fb_wait_max, fb_iv_wait_max;
static double fb_tlast = -1e9;                       /* when the game last read */
static unsigned fb_iv_nf, fb_iv_sw, fb_nsw;          /* cart fetches / file switches (30 s, all) */
static double fb_iv_fms, fb_iv_fmax, fb_iv_umax;     /* fetch time: sum, longest, longest urgent */
#define FB_QUIET 3                                   /* s without game reads before the copy may switch files */

static double fb_now(void) { return now_s(); }

/* read len bytes at off of cart file i into buf (worker thread only) */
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
static uint64_t fb_nblk(int i) { return (fb[i].size + FB_BLK - 1) / FB_BLK; }
static uint32_t fb_blen(int i, uint64_t b) { uint64_t o = b * FB_BLK; return (uint32_t)(fb[i].size - o < FB_BLK ? fb[i].size - o : FB_BLK); }
/* under fb_mx */
static int fb_have(int i, uint64_t b) { return b >= fb_nblk(i) || (b + 1) * FB_BLK <= fb[i].done || fb[i].done == fb[i].size || fb[i].side[b] >= 0; }
static int fb_run(int i, uint64_t b, int max)          /* missing blocks from b, contiguous, at most max */
{
    int n = 0;
    while (n < max && !fb_have(i, b + n)) n++;
    return n;
}

/* the game read len bytes at off of file i: follow it as a stream (under fb_mx) */
static void fb_touch(int i, uint64_t off, uint32_t len)
{
    int k, old = 0;
    double t = fb_now();
    fb_tlast = t;
    for (k = 0; k < FB_NS; k++) {
        if (fb_s[k].i == i && off + FB_BLK * 4 >= fb_s[k].pos && off <= fb_s[k].pos + FB_AHEAD) {
            if (off + len > fb_s[k].pos) { if (off <= fb_s[k].pos + FB_BLK) fb_s[k].seq += off + len - fb_s[k].pos; fb_s[k].pos = off + len; }
            fb_s[k].t = t;
            return;
        }
        if (fb_s[k].t < fb_s[old].t) old = k;
    }
    fb_s[old].i = i; fb_s[old].pos = off + len; fb_s[old].seq = 0; fb_s[old].t = t;   /* a new stream */
}

/* worker: what to fetch next (under fb_mx). 1 = cart fetch of n blocks from (i, b); 2 = move block b
 * of file i from the side file into the library; 0 = nothing to do. *why: U urgent, S stream, H head, C copy */
static int fb_pick(int *pi, uint64_t *pb, int *pn, char *why)
{
    int k, best = -1;
    uint64_t bestbuf = UINT64_MAX, bb = 0;
    double t = fb_now();
    if (fb_urg_i >= 0 && !fb_have(fb_urg_i, fb_urg_b)) {
        *pi = fb_urg_i; *pb = fb_urg_b; *pn = 1; *why = 'U'; return 1;
    }
    for (k = 0; k < FB_NS; k++) {                           /* the stream closest to running dry */
        int i = fb_s[k].i;
        uint64_t depth, b, last;
        if (i < 0 || t - fb_s[k].t > 5) continue;
        depth = FB_BLK * 2 + 2 * fb_s[k].seq; if (depth > FB_AHEAD) depth = FB_AHEAD;
        b = fb_s[k].pos / FB_BLK; last = (fb_s[k].pos + depth) / FB_BLK;
        while (b <= last && fb_have(i, b)) b++;
        if (b > last || b >= fb_nblk(i)) continue;
        if (b * FB_BLK - (fb_s[k].pos / FB_BLK) * FB_BLK < bestbuf) { bestbuf = b * FB_BLK - (fb_s[k].pos / FB_BLK) * FB_BLK; best = k; bb = b; }
    }
    if (best >= 0) { *pi = fb_s[best].i; *pb = bb; *pn = 1; *why = 'S'; return 1; }
    while (fb_hk < fb_hn) {                                 /* head start */
        int i = fb_h[fb_hk].i;
        uint64_t b = fb_h[fb_hk].off / FB_BLK, e = (fb_h[fb_hk].end + FB_BLK - 1) / FB_BLK;
        while (b < e && fb_have(i, b)) b++;
        if (b < e) { int n = fb_run(i, b, fb_ready ? 1 : FB_HSTEP); if ((uint64_t)n > e - b) n = (int)(e - b); *pi = i; *pb = b; *pn = n; *why = 'H'; return 1; }
        fb_hk++;
    }
    if (!fb_copied) {                                       /* the library copy, front to back */
        for (k = 0; k < fb_n && fb[k].done == fb[k].size; k++) { }
        if (k < fb_n) {
            uint64_t b = fb[k].done / FB_BLK;
            if (fb[k].side[b] < 0 && fb_ready && ted_kind == 1 && k != fb_cur && t - fb_tlast < FB_QUIET)
                return 0;      /* the game is reading: don't move the cart off its file for the copy */
            *pi = k; *pb = b; *pn = 1; *why = 'C';
            return fb[k].side[b] >= 0 ? 2 : 1;
        }
    }
    return 0;
}

static void fb_copied_now(const char *libdir)
{
    char p[1000];
    int k;
    for (k = 0; k < fb_n; k++) fsync(fb[k].lib);
    snprintf(p, sizeof p, "%s/.archgx-blocks", libdir); remove(p);   /* still open: reads keep working */
    snprintf(p, sizeof p, "%s/.archgx-copying", libdir); remove(p);
    progress(fb_total, fb_total);
    printf("copied\n"); fflush(stdout);
}

static const char *fb_libdir;
static void *fb_worker(void *arg)
{
    static uint8_t buf[FB_HSTEP * FB_BLK];
    (void)arg;
    pthread_mutex_lock(&fb_mx);
    while (!fb_wstop) {
        int i, n, kind;
        uint64_t b, off;
        uint32_t len = 0;
        char why;
        if (fb_err || !(kind = fb_pick(&i, &b, &n, &why))) {
            struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_nsec += 200000000; if (ts.tv_nsec >= 1000000000) { ts.tv_sec++; ts.tv_nsec -= 1000000000; }
            pthread_cond_timedwait(&fb_cv_work, &fb_mx, &ts);
            continue;
        }
        off = b * FB_BLK;
        { int k; for (k = 0; k < n; k++) len += fb_blen(i, b + k); }
        if (kind == 2) {                                    /* fetched earlier for the game: side file -> library */
            int64_t so = fb[i].side[b];
            pthread_mutex_unlock(&fb_mx);
            if (pread(fb_side, buf, len, (off_t)so) != (ssize_t)len || pwrite(fb[i].lib, buf, len, (off_t)off) != (ssize_t)len) {
                pthread_mutex_lock(&fb_mx); fb_err = 1; pthread_cond_broadcast(&fb_cv_got); continue;
            }
            pthread_mutex_lock(&fb_mx);
            fb[i].done += len; fb_tdone += len; fb_dirty = 1;
        } else {
            int front;
            if (why == 'C' && getenv("GX_EDFS_BG_DELAY_MS")) {      /* tests: a slow copy */
                pthread_mutex_unlock(&fb_mx); usleep(1000 * atoi(getenv("GX_EDFS_BG_DELAY_MS"))); pthread_mutex_lock(&fb_mx);
                if (fb_urg_i >= 0 && !fb_have(fb_urg_i, fb_urg_b)) continue;   /* the game asked meanwhile */
            }
            front = off == fb[i].done;                      /* the next bytes of the library copy */
            pthread_mutex_unlock(&fb_mx);
            { double tf = fb_now(); int sw = ted_kind == 1 && fb_cur != i;
            if (fb_cart_read(i, off, len, buf)) { pthread_mutex_lock(&fb_mx); fb_err = 1; pthread_cond_broadcast(&fb_cv_got); fprintf(stderr, "gx-cart: mount: cart read failed\n"); continue; }
            if (front ? pwrite(fb[i].lib, buf, len, (off_t)off) != (ssize_t)len
                      : pwrite(fb_side, buf, len, (off_t)fb_sidelen) != (ssize_t)len) {
                pthread_mutex_lock(&fb_mx); fb_err = 1; pthread_cond_broadcast(&fb_cv_got); fprintf(stderr, "gx-cart: mount: write failed\n"); continue;
            }
            tf = fb_now() - tf;
            pthread_mutex_lock(&fb_mx);
            fb_iv_nf++; fb_iv_sw += sw; fb_nsw += sw; fb_iv_fms += tf;
            if (tf > fb_iv_fmax) fb_iv_fmax = tf;
            if (why == 'U' && tf > fb_iv_umax) fb_iv_umax = tf;
            }
            if (front) { fb[i].done += len; fb_tdone += len; fb_dirty = 1; }
            else { int k; for (k = 0; k < n; k++) fb[i].side[b + k] = (int64_t)(fb_sidelen + (uint64_t)k * FB_BLK); fb_sidelen += len; }
            if (why == 'U') fb_nurg += n; else if (why == 'S') fb_nstream += n; else if (why == 'H') { fb_nhead += n; fb_hdone += len; }
        }
        pthread_cond_broadcast(&fb_cv_got);
        if (fb_dirty) {
            int k;
            fb_dirty = 0;
            progress(fb_tdone, fb_total);
            for (k = 0; k < fb_n && fb[k].done == fb[k].size; k++) { }
            if (k == fb_n && !fb_copied) {
                fb_copied = 1;
                pthread_mutex_unlock(&fb_mx); fb_copied_now(fb_libdir); pthread_mutex_lock(&fb_mx);   /* fsync: don't hold up reads */
            }
        }
    }
    pthread_mutex_unlock(&fb_mx);
    return NULL;
}

/* serve len bytes at off of file i (a READ, main thread) */
static int fb_read(int i, uint64_t off, uint32_t len, uint8_t *dst)
{
    uint32_t got = 0;
    int waited = 0;
    double w = 0;
    if (off >= fb[i].size) return 0;
    if (off + len > fb[i].size) len = (uint32_t)(fb[i].size - off);
    while (got < len) {
        uint64_t p = off + got, b = p / FB_BLK, inb = p % FB_BLK;
        uint32_t n = (uint32_t)(FB_BLK - inb);
        int fromlib;
        int64_t so = 0;
        if (n > len - got) n = len - got;
        pthread_mutex_lock(&fb_mx);
        if (!fb_have(i, b)) {                               /* not here yet: ask the worker, wait for it */
            double t0 = fb_now();
            fb_touch(i, p, n);
            fb_urg_i = i; fb_urg_b = b;
            pthread_cond_signal(&fb_cv_work);
            while (!fb_have(i, b) && !fb_err && !fb_stop) {
                struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_nsec += 100000000; if (ts.tv_nsec >= 1000000000) { ts.tv_sec++; ts.tv_nsec -= 1000000000; }
                pthread_cond_timedwait(&fb_cv_got, &fb_mx, &ts);
            }
            fb_urg_i = -1;
            waited = 1; w += fb_now() - t0;
            if (!fb_have(i, b)) { pthread_mutex_unlock(&fb_mx); return -1; }
        }
        fromlib = p + n <= fb[i].done;
        if (!fromlib) so = fb[i].side[b];
        pthread_mutex_unlock(&fb_mx);
        if (fromlib ? pread(fb[i].lib, dst + got, n, (off_t)p) != (ssize_t)n
                    : pread(fb_side, dst + got, n, (off_t)(so + (int64_t)inb)) != (ssize_t)n) return -1;
        got += n;
    }
    pthread_mutex_lock(&fb_mx);
    fb_touch(i, off, len);
    fb_nreads++; fb_iv_reads++;
    if (waited) { fb_nwaits++; fb_iv_waits++; fb_wait_tot += w; if (w > fb_wait_max) fb_wait_max = w; if (w > fb_iv_wait_max) fb_iv_wait_max = w; }
    pthread_cond_signal(&fb_cv_work);                       /* the streams moved on */
    pthread_mutex_unlock(&fb_mx);
    return (int)got;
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
    static uint8_t out[FB_MAXREAD + 4096];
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
        uint32_t n = r->size > FB_MAXREAD ? FB_MAXREAD : r->size;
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

/* the cue: the files it names, and where each track starts in its file */
static int fb_parse_cue(FILE *t, const char *dir)
{
    char line[600];
    int secsz = 2352, audio = 0;
    while (fgets(line, sizeof line, t)) {
        char *p = line; while (isspace((unsigned char)*p)) p++;
        if (!strncasecmp(p, "FILE ", 5)) {
            if (fb_n >= FB_FILES) break;
            p += 5; while (*p == ' ') p++;
            if (*p == '"') { char *q = strchr(p + 1, '"'); if (!q) continue; *q = 0; p++; }
            else { char *q = strchr(p, ' '); if (q) *q = 0; }
            snprintf(fb[fb_n].name, sizeof fb[fb_n].name, "%s", base_of(p));
            snprintf(fb[fb_n].cart, sizeof fb[fb_n].cart, "%s%s%s", dir, *dir ? "/" : "", base_of(p));
            fb_n++;
        } else if (!strncasecmp(p, "TRACK ", 6)) {
            audio = strcasestr(p, "AUDIO") != NULL;
            secsz = strstr(p, "/2048") ? 2048 : strstr(p, "/2336") ? 2336 : 2352;
        } else if (!strncasecmp(p, "INDEX 01 ", 9) && fb_n > 1) {
            int m, s, f;
            struct fb_file *fl = &fb[fb_n - 1];
            if (sscanf(p + 9, "%d:%d:%d", &m, &s, &f) == 3 && fl->ntr < FB_TRACKS) {
                fl->tr[fl->ntr].off = ((uint64_t)m * 60 * 75 + (uint64_t)s * 75 + (uint64_t)f) * (uint64_t)secsz;
                fl->tr[fl->ntr].audio = audio; fl->ntr++;
            }
        }
    }
    return 0;
}
/* head start ranges: data tracks first, then the start of each music track, at most FB_HEAD_MAX */
static void fb_plan_head(void)
{
    int pass, i, k;
    fb_hn = fb_hk = 0; fb_htotal = fb_hdone = 0;
    for (pass = 0; pass < 2; pass++)
        for (i = 1; i < fb_n; i++)
            for (k = 0; k < fb[i].ntr; k++) {
                uint64_t off = fb[i].tr[k].off, want = pass ? FB_HEAD_AUDIO : FB_HEAD_DATA, end;
                if (fb[i].tr[k].audio != pass || off >= fb[i].size || fb_hn >= 2 * FB_TRACKS) continue;
                if (fb_htotal + want > FB_HEAD_MAX) want = FB_HEAD_MAX - fb_htotal;
                end = off + want > fb[i].size ? fb[i].size : off + want;
                if (k + 1 < fb[i].ntr && fb[i].tr[k + 1].off > off && end > fb[i].tr[k + 1].off) end = fb[i].tr[k + 1].off;   /* this track only */
                if (end <= off) continue;
                fb_h[fb_hn].i = i; fb_h[fb_hn].off = off; fb_h[fb_hn].end = end; fb_hn++;
                fb_htotal += end - off;
            }
}

static int fb_mount(const char *cue, const char *libdir, const char *mnt)
{
    char dir[600], p2[1000], mark[920], stopf[700];
    FILE *t;
    uint32_t sz; int isd, fd, k, rc = 1, headsaid = 0;
    uint64_t done = 0;
    static uint8_t req[FB_MAXREAD + 8192];
    struct sigaction sa;
    pthread_t wt;
    double t0, tstat, tstop = 0, thead = -1;

    snprintf(dir, sizeof dir, "%s", cue);
    { char *s = strrchr(dir, '/'), *b = strrchr(dir, '\\'); if (b > s) s = b; if (s) *s = 0; else dir[0] = 0; }
    snprintf(stopf, sizeof stopf, "%s.stop", mnt);
    remove(stopf);
    memset(fb, 0, sizeof fb);                               /* fresh state for every mount */
    fb_side = -1; fb_cur = -1; fb_sidelen = 0; fb_pos = UINT64_MAX; fb_stop = 0;
    fb_urg_i = -1; fb_err = fb_wstop = fb_copied = fb_dirty = fb_ready = 0; fb_total = fb_tdone = 0;
    for (k = 0; k < FB_NS; k++) { fb_s[k].i = -1; fb_s[k].t = 0; }
    fb_nurg = fb_nstream = fb_nhead = fb_nreads = fb_nwaits = fb_iv_reads = fb_iv_waits = 0;
    fb_wait_tot = fb_wait_max = fb_iv_wait_max = 0;
    fb_tlast = -1e9; fb_iv_nf = fb_iv_sw = fb_nsw = 0; fb_iv_fms = fb_iv_fmax = fb_iv_umax = 0;
    fb_libdir = libdir;
    snprintf(fb[0].name, sizeof fb[0].name, "%s", base_of(cue));
    snprintf(fb[0].cart, sizeof fb[0].cart, "%s", cue);
    fb_n = 1;
    if (!(t = tmpfile()) || t_info(cue, &sz, &isd) || isd || sz > 65536 || t_get(cue, t, 0, &done, 0, NULL)) { fprintf(stderr, "gx-cart: can't read %s\n", cue); return 1; }
    done = 0; rewind(t);
    fb_parse_cue(t, dir);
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
        fb[k].size = sz; fb_total += sz;
        if (ted_kind == 2) { ent_t e; if (v2_find(fb[k].cart, &e, &fb[k].v2first)) return 1; }
        snprintf(p2, sizeof p2, "%s/%s", libdir, fb[k].name);
        if ((fb[k].lib = open(p2, O_RDWR | O_CREAT | O_TRUNC, 0666)) < 0) { perror(p2); return 1; }
        nb = fb_nblk(k) + 1;
        fb[k].side = malloc(nb * sizeof *fb[k].side);
        { uint64_t b; for (b = 0; b < nb; b++) fb[k].side[b] = -1; }
    }
    {   /* the cue goes into the library at once (it's tiny) */
        rewind(t);
        while ((k = (int)fread(req, 1, 4096, t)) > 0) { if (write(fb[0].lib, req, k) != k) return 1; }
        fb[0].done = fb[0].size; fb_tdone = fb[0].size;
        fclose(t);
    }
    snprintf(p2, sizeof p2, "%s/.archgx-blocks", libdir);
    if ((fb_side = open(p2, O_RDWR | O_CREAT | O_TRUNC, 0666)) < 0) { perror(p2); return 1; }
    {
        struct statvfs vs;
        if (!statvfs(libdir, &vs) && (uint64_t)vs.f_bavail * vs.f_frsize < fb_total + (32u << 20)) {
            printf("nospace %llu %llu\n", (unsigned long long)fb_total, (unsigned long long)vs.f_bavail * vs.f_frsize);
            return 4;
        }
    }
    fb_plan_head();
    /* mount */
    if ((fd = open("/dev/fuse", O_RDWR)) < 0) { perror("/dev/fuse"); return 1; }
    mkdir(mnt, 0755);
    snprintf(p2, sizeof p2, "fd=%d,rootmode=40000,user_id=0,group_id=0,allow_other,max_read=%u", fd, FB_MAXREAD);
    if (mount("gxedfs", mnt, "fuse", MS_NOSUID | MS_NODEV | MS_RDONLY, p2)) { perror("gx-cart: mount"); close(fd); return 1; }
    memset(&sa, 0, sizeof sa); sa.sa_handler = fb_sig;
    sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL);
    printf("total %llu %d\nhead %llu %d\nmounted\n", (unsigned long long)fb_total, fb_n, (unsigned long long)fb_htotal, fb_hn); fflush(stdout);
    pthread_mutex_lock(&fb_mx); progress(fb_tdone, fb_total); pthread_mutex_unlock(&fb_mx);
    if (pthread_create(&wt, NULL, fb_worker, NULL)) { perror("gx-cart: thread"); umount2(mnt, MNT_DETACH); close(fd); return 1; }
    t0 = tstat = fb_now();
    while (!fb_stop) {
        struct pollfd pf = { fd, POLLIN, 0 };
        int pr = poll(&pf, 1, 100);
        double tn = fb_now();
        if (pr > 0 && (pf.revents & POLLIN)) {
            ssize_t n = read(fd, req, sizeof req);
            if (n < 0) { if (errno == EINTR || errno == ENOENT || errno == EAGAIN) continue; if (errno == ENODEV) break; perror("gx-cart: /dev/fuse"); break; }
            if (fb_serve(fd, req, n)) break;
        } else if (pr > 0 && (pf.revents & (POLLERR | POLLHUP))) break;
        if (!headsaid) {                                    /* head start: say how far, then "ready" */
            int hd; uint64_t a, b;
            pthread_mutex_lock(&fb_mx); hd = fb_hk >= fb_hn; a = fb_hdone; b = fb_htotal; pthread_mutex_unlock(&fb_mx);
            if (hd || tn - t0 > FB_HEAD_SECS) {
                headsaid = 1; thead = tn - t0;
                pthread_mutex_lock(&fb_mx); fb_ready = 1; pthread_mutex_unlock(&fb_mx);   /* game reads now: one block per fetch */
                printf("ready\n"); fflush(stdout);
                fprintf(stderr, "edfs: head start %s after %.1f s (%llu of %llu KB)\n", hd ? "done" : "cut short", thead,
                        (unsigned long long)a / 1024, (unsigned long long)b / 1024);
            } else if (b) { printf("progress head %d %llu %llu\n", (int)(a * 100 / b), (unsigned long long)a, (unsigned long long)b); fflush(stdout); }
        }
        if (tn - tstat >= 30) {                             /* what the game saw in the last 30 s */
            uint64_t ahead = 0; int k2;
            pthread_mutex_lock(&fb_mx);
            for (k2 = 0; k2 < FB_NS; k2++) if (fb_s[k2].i >= 0 && tn - fb_s[k2].t < 5) {
                uint64_t b = fb_s[k2].pos / FB_BLK; int i = fb_s[k2].i;
                while (b < fb_nblk(i) && fb_have(i, b) && (b * FB_BLK - fb_s[k2].pos / FB_BLK * FB_BLK) < FB_AHEAD * 2) b++;
                if (b * FB_BLK > fb_s[k2].pos && b * FB_BLK - fb_s[k2].pos > ahead) ahead = b * FB_BLK - fb_s[k2].pos;
            }
            if (fb_iv_reads) fprintf(stderr, "edfs: %u reads in 30 s, %u waited for the cart (longest %.0f ms), %llu KB buffered ahead, copy %d%%; "
                                     "cart: %u fetches, %u file switches, %.0f ms avg, longest %.0f ms (urgent %.0f ms)\n",
                                     fb_iv_reads, fb_iv_waits, fb_iv_wait_max * 1000, (unsigned long long)ahead / 1024, fb_total ? (int)(fb_tdone * 100 / fb_total) : 100,
                                     fb_iv_nf, fb_iv_sw, fb_iv_nf ? fb_iv_fms * 1000 / fb_iv_nf : 0, fb_iv_fmax * 1000, fb_iv_umax * 1000);
            fb_iv_reads = fb_iv_waits = 0; fb_iv_wait_max = 0;
            fb_iv_nf = fb_iv_sw = 0; fb_iv_fms = fb_iv_fmax = fb_iv_umax = 0;
            pthread_mutex_unlock(&fb_mx);
            tstat = tn;
        }
        if (tn - tstop >= 0.5) { struct stat sb; tstop = tn; if (!stat(stopf, &sb)) break; }
        pthread_mutex_lock(&fb_mx); k = fb_err; pthread_mutex_unlock(&fb_mx);
        if (k) { fprintf(stderr, "gx-cart: mount: copy failed\n"); break; }
    }
    pthread_mutex_lock(&fb_mx); fb_wstop = 1; pthread_cond_broadcast(&fb_cv_work); pthread_cond_broadcast(&fb_cv_got); pthread_mutex_unlock(&fb_mx);
    umount2(mnt, MNT_DETACH);                               /* nothing new arrives; the worker finishes its step */
    pthread_join(wt, NULL);
    printf("served %u game reads, %u waited for the cart (longest %.0f ms, %.1f s in all); blocks: %u on demand, %u streamed ahead, %u head start\n",
           fb_nreads, fb_nwaits, fb_wait_max * 1000, fb_wait_tot, fb_nurg, fb_nstream, fb_nhead);
    if (ted_kind == 1) fprintf(stderr, "edfs: %u file switches on the cart\n", fb_nsw);
    close(fd);
    close(fb_side);
    remove(stopf);
    if (fb_cur >= 0 && ted_kind == 1) { pro_cmd(0xCE, NULL, 0); pro_check(5); }
    for (k = 0; k < fb_n; k++) { close(fb[k].lib); free(fb[k].side); }
    if (!fb_copied) printf("stopped %llu %llu\n", (unsigned long long)fb_tdone, (unsigned long long)fb_total);
    rc = fb_err && !fb_copied ? 1 : 0;
    (void)thead;
    return rc;
}
