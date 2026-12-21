/* desk test of the census (binary named micommanager_userspace; shim built with CENSUS_EVERY=2).
 * argv: tty flag census_file outdir. Writes a scripted burst free / own (3gen flag) / free again,
 * copies the census file to outdir/snap1, snap3, snap3b, snap4 at fixed points (each check has at
 * least 0.5 s margin against the 2 s interval and the 3 s flag freshness), and leaves outdir/input.bin (every
 * byte given to write()) and outdir/expect.bin (what the normal filter should let through). */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static int tty, fin, fexp, own;
static const char *census, *outdir, *flagp;

static size_t frame(uint8_t *f, uint8_t op, uint16_t id, const uint8_t *d, uint8_t dl) {
    size_t k = 0;
    f[k++] = 0xAA; f[k++] = 0x04; f[k++] = op;
    f[k++] = op == 0x00 ? 0x0B : (uint8_t)(2 + 1 + dl + 1);
    f[k++] = id >> 8; f[k++] = id & 0xFF; f[k++] = op == 0x00 ? 8 : dl;
    memcpy(f + k, d, dl); k += dl;
    if (op == 0x03) f[k++] = 0;
    uint8_t x = 0;
    for (size_t i = 0; i < k; i++) x ^= f[i];
    f[k++] = x;
    return k;
}

static int nav3(const uint8_t *f) {
    uint16_t id = (uint16_t)(f[4] << 8 | f[5]);
    if (f[0] != 0xAA || f[1] != 4) return 0;
    if (f[2] == 0) return id == 0x4CC || id == 0x4E8 || id == 0x63E || id == 0x640 || id == 0x641 || id == 0x642;
    if (f[2] == 3) return id == 0x6E7 || id == 0x680 || id == 0x681;
    return 0;
}

/* one write(); frames = 1 if b is whole micom frames (for expect.bin) */
static void w(const uint8_t *b, size_t n, int frames) {
    (void)!write(tty, b, n);
    (void)!write(fin, b, n);
    if (!frames || !own) { (void)!write(fexp, b, n); return; }
    for (size_t i = 0; i < n;) {
        size_t len = (size_t)b[i + 3] + 5;
        if (!nav3(b + i)) (void)!write(fexp, b + i, len);
        i += len;
    }
}

static void snap(int k) {
    char p[600], buf[65536];
    snprintf(p, sizeof p, "%s/snap%d", outdir, k);
    int s = open(census, O_RDONLY);
    if (s < 0) return;
    ssize_t n = read(s, buf, sizeof buf);
    close(s);
    int d = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (n > 0) (void)!write(d, buf, (size_t)n);
    close(d);
}

static void flag_on(void) { FILE *f = fopen(flagp, "w"); fputs("1", f); fclose(f); own = 1; }

int main(int argc, char **argv) {
    if (argc < 5) return 2;
    flagp = argv[2]; census = argv[3]; outdir = argv[4];
    tty = open(argv[1], O_WRONLY | O_NOCTTY);
    if (tty < 0) { perror("open tty"); return 1; }
    struct termios tio;
    tcgetattr(tty, &tio); cfmakeraw(&tio); tcsetattr(tty, TCSANOW, &tio);
    char p[600];
    snprintf(p, sizeof p, "%s/input.bin", outdir);
    fin = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    snprintf(p, sizeof p, "%s/expect.bin", outdir);
    fexp = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    unlink(flagp);

    const uint8_t p1[8] = {8, 0, 0, 0x1e, 0, 0, 0, 0}, p2[8] = {8, 0, 0, 0x2d, 0, 0, 0, 0};
    const uint8_t p3[8] = {1, 2, 3, 4, 5, 6, 7, 8}, q[8] = {0xff, 0x13, 0xff, 0xff, 0x7f, 0xff, 0xff, 0xff};
    const uint8_t e[8] = {0xff, 0xff, 0xff, 0x1e, 0xff, 0xff, 0x60, 0}, txt[3] = {0xF0, 0, 0};
    uint8_t long20[20], f[64], g[128], msg[5] = {0xAA, 0x02, 0x9D, 0x00, 0xAA ^ 0x02 ^ 0x9D};
    for (int i = 0; i < 20; i++) long20[i] = (uint8_t)(0xA0 + i);
    size_t n, m;

    /* A: free */
    n = frame(g, 0, 0x4CC, p1, 8); n += frame(g + n, 0, 0x4D8, q, 8);
    w(g, n, 1);
    snap(1);                                              /* none yet: the first one is 2 s after load */
    n = frame(f, 0, 0x4CC, p2, 8); w(f, n, 1);
    n = frame(f, 3, 0x6E7, txt, 3); w(f, n, 1);
    n = frame(f, 3, 0x680, long20, 20); w(f, n, 1);
    w((const uint8_t *)"hello", 5, 0);
    w(msg, 5, 1);
    /* B: own (3gen) */
    flag_on();
    n = frame(f, 0, 0x4CC, p3, 8);
    w(f, n, 1); w(f, n, 1); w(f, n, 1);
    n = frame(g, 0, 0x4E8, e, 8); n += frame(g + n, 0, 0x4D8, q, 8); n += frame(g + n, 0, 0x507, p3, 8);
    w(g, n, 1);
    n = frame(f, 3, 0x6E7, txt, 3); w(f, n, 1);
    usleep(2500 * 1000);
    flag_on();                                            /* fresh again */
    m = frame(f, 0, 0x4D8, q, 8); w(f, m, 1);              /* 2.5 s after load: first file */
    snap(3);
    w(f, m, 1);                                           /* counted (own), but no rewrite yet */
    snap(33);
    /* C: free again */
    unlink(flagp); own = 0;
    n = frame(f, 0, 0x4CC, p1, 8); w(f, n, 1);
    usleep(2800 * 1000);
    m = frame(f, 0, 0x4D8, q, 8); w(f, m, 1);              /* 2.8 s after the first: rewrite */
    snap(4);
    close(fin); close(fexp);
    return 0;
}
