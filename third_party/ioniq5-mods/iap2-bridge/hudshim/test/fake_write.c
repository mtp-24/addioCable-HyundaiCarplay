/* desk test: linked after the shim, so the shim's dlsym(RTLD_NEXT, "write") lands here. For the fd
 * named by fw_fd it records the bytes instead of writing them, at most fw_chunk per call and fw_budget
 * in all; past the budget it fails with EAGAIN (fw_zero = 0) or returns 0 (fw_zero = 1). */
#define _GNU_SOURCE
#include <errno.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

int fw_fd = -1, fw_zero;
size_t fw_chunk = (size_t)-1, fw_budget = (size_t)-1, fw_len;
unsigned char fw_got[8192];

ssize_t write(int fd, const void *b, size_t n) {
    if (fd != fw_fd)
        return syscall(SYS_write, fd, b, n);
    if (fw_budget == 0) {
        if (fw_zero)
            return 0;
        errno = EAGAIN;
        return -1;
    }
    size_t k = n;
    if (k > fw_chunk) k = fw_chunk;
    if (k > fw_budget) k = fw_budget;
    if (k > sizeof fw_got - fw_len) k = sizeof fw_got - fw_len;
    memcpy(fw_got + fw_len, b, k);
    fw_len += k;
    fw_budget -= k;
    return (ssize_t)k;
}
