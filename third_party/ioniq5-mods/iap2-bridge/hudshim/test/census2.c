/* desk test of the census edge cases (binary named micommanager_userspace; shim built with
 * CENSUS_EVERY=2 and CENSUS_TEST_HOOK). argv: tty flag census_file outdir mode
 *   missed: the census lock held by the test (as by a busy writer) -> writes go out but are counted
 *           as missed, and the due rewrite is skipped while it is held
 *   big:    400 TP ids free and own (more than the 384 kept, rows past 60 KiB) -> cut rows,
 *           whole timeline */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

void hudshim_census_hold(int on);

static int tty;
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

/* the whole buffer, also after a short write (the pty fills up in the big burst) */
static void wr(const uint8_t *b, size_t n) {
    while (n) {
        ssize_t w = write(tty, b, n);
        if (w <= 0) { usleep(1000); continue; }
        b += w; n -= (size_t)w;
    }
}

static void snap(const char *name) {
    char p[600], buf[70000];
    snprintf(p, sizeof p, "%s/%s", outdir, name);
    int s = open(census, O_RDONLY);
    if (s < 0) return;
    ssize_t n = read(s, buf, sizeof buf);
    close(s);
    int d = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (n > 0) (void)!write(d, buf, (size_t)n);
    close(d);
}

int main(int argc, char **argv) {
    if (argc < 6) return 2;
    flagp = argv[2]; census = argv[3]; outdir = argv[4];
    tty = open(argv[1], O_WRONLY | O_NOCTTY);
    if (tty < 0) { perror("open tty"); return 1; }
    struct termios tio;
    tcgetattr(tty, &tio); cfmakeraw(&tio); tcsetattr(tty, TCSANOW, &tio);
    unlink(flagp);
    uint8_t f[64], d[16];
    size_t n;
    if (!strcmp(argv[5], "missed")) {
        const uint8_t q[8] = {0xff, 0x13, 0xff, 0xff, 0x7f, 0xff, 0xff, 0xff};
        n = frame(f, 0, 0x4D8, q, 8);
        hudshim_census_hold(1);
        (void)!write(tty, f, n); (void)!write(tty, f, n); (void)!write(tty, f, n);
        usleep(2500 * 1000);
        (void)!write(tty, f, n);                  /* rewrite due, but the lock is busy: skipped */
        snap("snapA");
        hudshim_census_hold(0);
        (void)!write(tty, f, n); (void)!write(tty, f, n);
        usleep(2500 * 1000);
        (void)!write(tty, f, n);                  /* rewrite due */
        snap("snapB");
        return 0;
    }
    for (int i = 0; i < 16; i++) d[i] = (uint8_t)(0xC0 + i);
    for (uint16_t id = 0x100; id < 0x100 + 400; id++) {
        n = frame(f, 3, id, d, 16);
        wr(f, n);
    }
    FILE *fl = fopen(flagp, "w"); fputs("1", fl); fclose(fl);
    for (uint16_t id = 0x100; id < 0x100 + 400; id++) {
        n = frame(f, 3, id, d, 16);
        wr(f, n);
    }
    usleep(2300 * 1000);
    fl = fopen(flagp, "w"); fputs("1", fl); fclose(fl);
    n = frame(f, 3, 0x100, d, 16);
    wr(f, n);                      /* rewrite due */
    snap("snapC");
    unlink(flagp);
    return 0;
}
