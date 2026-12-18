/* SPDX-License-Identifier: GPL-3.0-or-later
 * Copyright (C) 2026 ArchGX contributors - https://github.com/ArchGX/ArchGX */
/*
 * gx-cart icflash - the IncognitoChip "USB Flash HuCard" (V3.0-C), plugged into
 * a console USB port by its own USB-C cable. No GX Reader board needed.
 *
 *   gx-cart icflash detect                 exit 0 when the card is connected
 *   gx-cart icflash write [--invert] <rom> erase + write (1 MB max)
 *
 * The card is an FTDI FT232R (0403:6001) in front of the card's own MCU; it is
 * driven here directly through libusb (the console kernel has no ftdi_sio).
 * Protocol (IncognitoChip "Flash HuCard Protocol Specification V1.0"):
 * 256000 baud 8N1. Packet: 0x5A, address (3 bytes, MSB first), 256 data
 * bytes, checksum = sum of bytes 2..260. Reply: 0xA5, address echo, 0x01 ok /
 * 0x00 error, checksum = sum of bytes 2..5. The first packet starts a chip
 * erase (8-30 s) before its reply. Write only: no read-back over USB (the
 * console checks the card through the cart slot instead).
 *
 * --invert reverses the bits of every byte (what IncognitoChip's flasher calls
 * "Invert data bits for PC Engine", for a Japanese PC Engine). The RetroN GX
 * reads either order.
 *
 * Output: "progress erase|write N", "rom crc <crc32> size <bytes>" (of the
 * game as written, before mirroring/inverting: what the cart slot reads back
 * once normalised). Exit 0 ok, 1 error, 2 card not connected, 4 too big.
 * Test hook: GXC_IC_SIM=<fd-in>,<fd-out> talks to a simulator over two pipes
 * instead of USB (hosttest/icflash_sim.py), in the FTDI framing (2 status
 * bytes at the start of every 64-byte IN packet; each packet sent with a length
 * byte in front, as USB keeps packets apart and a pipe doesn't).
 */
#define IC_VID 0x0403
#define IC_PID 0x6001
#define IC_CHIP 0x100000

static libusb_device_handle *ich;
static int ic_sim_in = -1, ic_sim_out = -1;
static int ic_pace = 1;          /* send no faster than the UART drains (see ic_send) */
static int ic_latency = -1;      /* the FTDI latency timer as read back, ms */

static double ic_clock(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static int ic_ctrl(int req, int value, int index)
{
    if (ic_sim_out >= 0) return 0;
    return libusb_control_transfer(ich, 0x40, req, value, index, NULL, 0, TMO) < 0 ? -1 : 0;
}

static int ic_open(void)
{
    const char *sim = getenv("GXC_IC_SIM");
    if (sim && sscanf(sim, "%d,%d", &ic_sim_in, &ic_sim_out) == 2) return 0;
    if (libusb_init(NULL)) return -1;
    if (!(ich = libusb_open_device_with_vid_pid(NULL, IC_VID, IC_PID))) return -1;
    if (libusb_kernel_driver_active(ich, 0) == 1) libusb_detach_kernel_driver(ich, 0);
    if (libusb_claim_interface(ich, 0)) { fprintf(stderr, "gx-cart: can't claim the card's USB interface\n"); return -1; }
    /* FT232R setup: reset, purge, 256000 baud (3 MHz / 11.75 = 255319, 0.3 % off,
     * the closest the chip gets; value 0x800B index 1), 8N1, no flow control,
     * DTR + RTS on (as a Windows COM port), 2 ms latency */
    if (ic_ctrl(0, 0, 1) || ic_ctrl(0, 1, 1) || ic_ctrl(0, 2, 1) || ic_ctrl(3, 0x800B, 1) ||
        ic_ctrl(4, 0x0008, 1) || ic_ctrl(2, 0, 1) || ic_ctrl(1, 0x0303, 1) || ic_ctrl(9, 2, 1)) {
        fprintf(stderr, "gx-cart: card setup failed\n"); return -1;
    }
    {   /* read the latency timer back; set it again if the chip kept its 16 ms default */
        unsigned char lt = 0;
        int i;
        for (i = 0; i < 3; i++) {
            if (libusb_control_transfer(ich, 0xC0, 0x0A, 0, 1, &lt, 1, TMO) == 1) ic_latency = lt;
            if (ic_latency == 2) break;
            ic_ctrl(9, 2, 1);
        }
    }
    {   const char *e = getenv("GXC_IC_PACE"); if (e && *e == '0') ic_pace = 0; }
    return 0;
}

static int ic_send(const uint8_t *b, int n)
{
    if (ic_sim_out >= 0) return write(ic_sim_out, b, n) == n ? 0 : -1;
    {
        /* The FT232R buffers 128 bytes from USB and sends them at 25.6 bytes/ms
         * (256000 baud 8N1). More than that and it NAKs the rest; behind the
         * console's USB hub each NAK costs several ms (beta19: 40 ms to send
         * one 261-byte packet, ~10 ms of line time). So: 128 bytes at once,
         * then 64 bytes each time the UART has made room for them. */
        int done = 0, k, chunk;
        double t0 = ic_clock();
        while (done < n) {
            chunk = n - done;
            if (ic_pace) {
                if (done < 128) { if (chunk > 128 - done) chunk = 128 - done; }
                else {
                    double due = t0 + (done - 128 + 64) / 25600.0 + 0.0002;   /* room for 64 more */
                    if (chunk > 64) chunk = 64;
                    while (ic_clock() < due) ;
                }
            }
            if (libusb_bulk_transfer(ich, 0x02, (unsigned char *)b + done, chunk, &k, TMO) && k <= 0) return -1;
            done += k;
        }
    }
    return 0;
}

/* read n payload bytes within ms milliseconds; FTDI IN packets carry 2 modem
 * status bytes at the start of every 64 bytes, dropped here */
static int ic_recv(uint8_t *out, int n, int ms)
{
    uint8_t pk[512];
    int got = 0;
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    for (;;) {
        clock_gettime(CLOCK_MONOTONIC, &t1);   /* real time: the FTDI chip sends a 2-byte status packet every latency period (2 ms) even with no data */
        if (got >= n || (t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000 >= ms) break;
        int k = 0, i, rc;
        if (ic_sim_in >= 0) {
            fd_set s; struct timeval tv = { 0, 100000 };
            FD_ZERO(&s); FD_SET(ic_sim_in, &s);
            rc = select(ic_sim_in + 1, &s, NULL, NULL, &tv);
            if (rc > 0) {                       /* one IN packet: a length byte, then the packet */
                uint8_t l;
                if (read(ic_sim_in, &l, 1) != 1 || l > 64) return -1;
                for (k = 0; k < l; ) { int r = read(ic_sim_in, pk + k, l - k); if (r <= 0) return -1; k += r; }
            }
        } else {
            rc = libusb_bulk_transfer(ich, 0x81, pk, sizeof pk, &k, 100);
            if (rc && rc != LIBUSB_ERROR_TIMEOUT) return -1;
        }
        if (k <= 2) continue;                        /* status bytes only: nothing yet */
        for (i = 0; i < k; i += 64) {
            int j, end = i + 64 < k ? i + 64 : k;
            for (j = i + 2; j < end && got < n; j++) out[got++] = pk[j];
        }
    }
    return got;
}

static double ic_now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static int ic_main(int argc, char **argv)
{
    double t_start, t_erase = 0, t_send = 0, t_reply = 0, slowest = 0;
    int retries = 0;
    const char *sub = argc > 2 ? argv[2] : "", *path;
    int invert = 0, a;
    size_t n, len, o;
    uint8_t *rom, *img, pkt[261], rep[6];

    if (!strcmp(sub, "detect")) return ic_open() ? 2 : 0;
    if (strcmp(sub, "write") || argc < 4) { fprintf(stderr, "usage: gx-cart icflash detect | write [--invert] <rom>\n"); return 1; }
    a = 3;
    if (!strcmp(argv[a], "--invert")) { invert = 1; a++; }
    if (a >= argc) return 1;
    path = argv[a];
    if (!(rom = load_rom(path, &n))) return 1;
    if (n > IC_CHIP) { fprintf(stderr, "gx-cart: %s is %zu KB, the card holds 1024 KB\n", path, n / 1024); printf("toobig\n"); return 4; }
    printf("rom crc %08x size %zu\n", crc32_buf(rom, n), n);
    if (!(img = malloc(IC_CHIP))) return 1;
    len = cart_image(rom, n, img, IC_CHIP);
    if (invert) for (o = 0; o < len; o++) {
        uint8_t b = img[o];
        b = (b & 0xF0) >> 4 | (b & 0x0F) << 4; b = (b & 0xCC) >> 2 | (b & 0x33) << 2; b = (b & 0xAA) >> 1 | (b & 0x55) << 1;
        img[o] = b;
    }
    if (ic_open()) { fprintf(stderr, "gx-cart: USB Flash HuCard not found (0403:6001)\n"); return 2; }

    if (ic_sim_out < 0) printf("ftdi latency %d ms, %s\n", ic_latency, ic_pace ? "paced sends" : "unpaced sends");
    printf("progress erase 0\n");
    t_start = ic_now();
    for (o = 0; o < len; o += 256) {
        double tp = ic_now(), ts;
        int i, tries, sum;
        pkt[0] = 0x5A; pkt[1] = o >> 16; pkt[2] = o >> 8; pkt[3] = o;
        for (i = 0; i < 256; i++) pkt[4 + i] = o + i < len ? img[o + i] : 0xFF;
        for (sum = 0, i = 1; i < 260; i++) sum += pkt[i];
        pkt[260] = sum;
        for (tries = 0; ; tries++) {
            int r, ok;
            ts = ic_now();
            if (ic_send(pkt, 261)) { fprintf(stderr, "gx-cart: lost the card (send at %zx)\n", o); return 1; }
            if (o) t_send += ic_now() - ts;
            ts = ic_now();
            r = ic_recv(rep, 6, o == 0 ? 45000 : 3000);   /* the first packet waits for the chip erase */
            if (o) t_reply += ic_now() - ts;
            for (sum = 0, i = 1; i < 5; i++) sum += rep[i];
            ok = r == 6 && rep[0] == 0xA5 && rep[1] == pkt[1] && rep[2] == pkt[2] && rep[3] == pkt[3] &&
                 (uint8_t)sum == rep[5] && rep[4] == 1;
            if (ok) break;
            if (r < 0) { fprintf(stderr, "gx-cart: lost the card at %zx\n", o); return 1; }
            if (tries == 2) {
                fprintf(stderr, "gx-cart: card %s at %zx (%d reply bytes, status %d)\n",
                        r < 6 ? "timeout" : rep[4] == 0 && rep[0] == 0xA5 ? "reported an error" : "reply checksum error", o, r, r == 6 ? rep[4] : -1);
                return 1;
            }
            fprintf(stderr, "gx-cart: retrying the packet at %zx\n", o);
            retries++;
            if (r < 6) { uint8_t junk[64]; ic_recv(junk, sizeof junk, 300); }   /* drop a late reply */
        }
        if (o == 0) { t_erase = ic_now() - t_start; printf("progress erase 100\n"); }
        else if (ic_now() - tp > slowest) slowest = ic_now() - tp;
        if ((o & 0x3FFF) == 0 || o + 256 >= len) printf("progress write %u\n", (unsigned)((o + 256) * 100 / len));
    }
    {
        double pk = len > 256 ? (double)(len / 256 - 1) : 1, all = ic_now() - t_start;
        printf("time erase %.1f s, write %.1f s, %.1f ms per packet (send %.1f, reply %.1f), slowest %.0f ms, %d retries\n",
               t_erase, all - t_erase, (all - t_erase) * 1000 / pk, t_send * 1000 / pk, t_reply * 1000 / pk, slowest * 1000, retries);
    }
    printf("progress write 100\nwrote %zu bytes%s\n", len, invert ? " (bits inverted)" : "");
    return 0;
}
