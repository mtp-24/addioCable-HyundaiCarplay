/* desk test of write()'s return value after partial writes on the micom UART (binary named
 * micommanager_userspace; links shim, then fake_write.c's write(), then libc). */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

extern int fw_fd, fw_zero;
extern size_t fw_chunk, fw_budget, fw_len;
extern unsigned char fw_got[];

static size_t frame(uint8_t *f, uint16_t id, uint8_t d0) {
    size_t k = 0;
    f[k++] = 0xAA; f[k++] = 0x04; f[k++] = 0x00; f[k++] = 0x0B;
    f[k++] = id >> 8; f[k++] = id & 0xFF; f[k++] = 8;
    for (int i = 0; i < 8; i++) f[k++] = (uint8_t)(d0 + i);
    uint8_t x = 0;
    for (size_t i = 0; i < k; i++) x ^= f[i];
    f[k++] = x;
    return k; /* 16 */
}

static int fails;
static void check(const char *what, ssize_t got, ssize_t want, int err_want, size_t len_want) {
    int e = errno;
    int ok = got == want && (err_want < 0 || e == err_want) && fw_len == len_want;
    printf("%s %s: returned %zd (want %zd) errno %d recorded %zu (want %zu)\n", ok ? "PASS" : "FAIL", what,
           got, want, e, fw_len, len_want);
    fails += !ok;
}

static void reset(size_t chunk, size_t budget, int zero) {
    fw_len = 0; fw_chunk = chunk; fw_budget = budget; fw_zero = zero; errno = 0;
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    int fd = open(argv[1], O_WRONLY | O_NOCTTY);
    if (fd < 0) { perror("open tty"); return 1; }
    fw_fd = fd;
    uint8_t nav[16], o1[16], o2[16], buf[64];
    frame(nav, 0x4CC, 0x10); frame(o1, 0x4D8, 0x20); frame(o2, 0x4D8, 0x30);
    size_t n = 0;                      /* nav | other | nav | other */
    memcpy(buf + n, nav, 16); n += 16; memcpy(buf + n, o1, 16); n += 16;
    memcpy(buf + n, nav, 16); n += 16; memcpy(buf + n, o2, 16); n += 16;
    ssize_t r;

    /* without the flag: passed through, the fake's partial count comes back as is */
    unlink(argv[2]);
    reset(5, (size_t)-1, 0);
    r = write(fd, buf, n);
    check("no flag: plain partial write passed on", r, 5, -1, 5);

    FILE *f = fopen(argv[2], "w"); fputs("1", f); fclose(f);
    reset(7, (size_t)-1, 0);
    r = write(fd, buf, n);
    check("flag, all kept frames out in pieces", r, (ssize_t)n, -1, 32);
    reset((size_t)-1, 16 + 3, 0);
    r = write(fd, buf, n);
    check("flag, first kept frame out, second cut 3 bytes in: exact position 48+3", r, 51, -1, 19);
    reset((size_t)-1, 16, 0);
    r = write(fd, buf, n);
    check("flag, exactly the first kept frame out", r, 48, -1, 16);
    reset(4, 9, 0);
    r = write(fd, buf, n);
    check("flag, leading nav left out, next frame cut 9 bytes in: 16+9", r, 25, -1, 9);
    reset(4, 9, 0);
    r = write(fd, buf + 16, n - 16);
    check("flag, first (kept) frame cut 9 bytes in, EAGAIN: 9 (no -1 after progress)", r, 9, -1, 9);
    reset((size_t)-1, 0, 0);
    r = write(fd, buf + 16, n - 16);
    check("flag, nothing written, EAGAIN: -1 with EAGAIN", r, -1, EAGAIN, 0);
    reset((size_t)-1, (size_t)-1, 0);
    errno = 4242;
    r = write(fd, buf, n);
    check("flag, full write: errno left as it was (owned()/log errno restored)", r, (ssize_t)n, 4242, 32);
    unlink(argv[2]);
    reset((size_t)-1, (size_t)-1, 0);
    errno = 4242;
    r = write(fd, buf, n);
    check("no flag, nav frames passed: errno left as it was", r, (ssize_t)n, 4242, (size_t)n);
    f = fopen(argv[2], "w"); fputs("1", f); fclose(f);
    reset((size_t)-1, 0, 1);
    r = write(fd, buf + 16, n - 16);
    check("flag, write returns 0 at once: 0, not -1", r, 0, -1, 0);
    reset((size_t)-1, 20, 1);
    r = write(fd, buf, n);
    check("flag, cut 4 bytes into the second kept frame, then 0: 48+4", r, 52, -1, 20);
    reset((size_t)-1, 0, 0);
    r = write(fd, nav, 16);
    check("flag, only nav frames: all left out, n back", r, 16, -1, 0);

    /* per profile: 2D | 3gen | 2D | other; the flag is still there */
    uint8_t d1[16], d2[16], buf2[64];
    frame(d1, 0x507, 0x40); frame(d2, 0x115, 0x50);
    n = 0;
    memcpy(buf2 + n, d1, 16); n += 16; memcpy(buf2 + n, nav, 16); n += 16;
    memcpy(buf2 + n, d2, 16); n += 16; memcpy(buf2 + n, o2, 16); n += 16;
    reset((size_t)-1, (size_t)-1, 0);
    r = write(fd, buf2, n);
    check("3gen: the 2D ids 0x507/0x115 kept, 0x4CC left out", r, (ssize_t)n, -1, 48);
    char mk[512];
    snprintf(mk, sizeof mk, "%s.2d", argv[2]);
    f = fopen(mk, "w"); fputs("2d", f); fclose(f);
    reset((size_t)-1, (size_t)-1, 0);
    r = write(fd, buf2, n);
    check("2d marker: 0x4CC kept, 0x507/0x115 left out", r, (ssize_t)n, -1, 32);
    reset((size_t)-1, 16 + 3, 0);
    r = write(fd, buf2, n);
    check("2d marker, 0x4CC out, last frame cut 3 bytes in: exact position 48+3", r, 51, -1, 19);
    reset((size_t)-1, (size_t)-1, 0);
    r = write(fd, nav, 16);
    check("2d marker, only a 3gen nav frame: written whole", r, 16, -1, 16);
    unlink(argv[2]);
    reset((size_t)-1, (size_t)-1, 0);
    r = write(fd, buf2, n);
    check("2d marker but no flag: everything written", r, (ssize_t)n, -1, (size_t)n);
    unlink(mk);
    return fails ? 1 : 0;
}
