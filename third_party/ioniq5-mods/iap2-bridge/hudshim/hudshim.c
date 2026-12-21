/* libhudshim.so - keeps the built-in navigation's own cluster/HUD frames off the micom UART while
 * CarPlay directions are on the cluster/HUD (iap2bt src/hud.rs).
 *
 * The built-in nav hands its cluster frames to micommanager (D-Bus NavigationTxMessageRequest),
 * which writes them to /dev/ttyS1 in the micom's framing; iap2bt writes CarPlay's frames to the same
 * UART itself. While the nav is idle it still sends "no guidance" (0x4CC 08 ..., 0x4E8 ff ff ff ..)
 * on every heading change, and whatever reached the cluster last is drawn: the CarPlay arrow blinks.
 *
 * micommanager_userspace imports write() and loads libdlt.so.2 before libpthread, so this library,
 * bind-mounted over libdlt.so.2.17.0 just while micommanager restarts, interposes write(). It
 * carries none of libdlt itself: it needs a copy of the genuine file by absolute path (the same
 * trick as libcpaac.so), which provides every dlt_* symbol. In micommanager only, a write to the
 * micom UART is split into frames (AA <cat> <op> <n> <n bytes> <xor>); while iap2bt keeps the flag
 * file fresh (touched every second while it guides), frames for the nav's own CAN ids are left
 * out: the 3gen ids, or the 2D (Inster) ids while the marker <flag>.2d exists next to the flag
 * (iap2bt creates it for profile 2d only) - never both, so one cluster's ids never filter the
 * other's frames. Anything that does not parse as whole frames is written untouched. In every other process
 * that loads it during that window it only passes write() on.
 * Log: /run/iap2bt/hud-shim.log (the first UART writes in hex, then what was left out).
 * Census (opt-in, record only): if /rw_data/om/iap2/hudcensus exists when micommanager starts, every
 * UART frame is also counted per id and state (own/free) into /rw_data/om/hud-census.txt, rewritten
 * every 30 s at most. If /rw_data/om/iap2/hudcensus's first line is "record-only", nothing is left out and the
 * census counts what would have been (would_drop). See the census block below. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>

#ifndef SHIM_FLAG
#define SHIM_FLAG "/run/om_hud_own"
#endif
#ifndef SHIM_2D
#define SHIM_2D SHIM_FLAG ".2d" /* iap2bt's profile is 2d (Classic2D, Inster) */
#endif
#ifndef SHIM_OFF
#define SHIM_OFF "/run/iap2bt/hudshim.off"
#endif
#ifndef SHIM_LOG
#define SHIM_LOG "/run/iap2bt/hud-shim.log"
#endif
#ifndef SHIM_TTY
#define SHIM_TTY "/dev/ttyS1"
#endif
#ifndef SHIM_CENSUS_ON
#define SHIM_CENSUS_ON "/rw_data/om/iap2/hudcensus" /* census on: this exists when micommanager starts */
#endif
#ifndef SHIM_CENSUS
#define SHIM_CENSUS "/rw_data/om/hud-census.txt"
#endif
#ifndef CENSUS_EVERY
#define CENSUS_EVERY 30 /* seconds between rewrites of SHIM_CENSUS, at most */
#endif
#define FRESH_S 3      /* the flag counts while touched within this many seconds */
#define SHOW_WRITES 40 /* UART writes logged in hex after loading */
#define LOG_MAX (256u * 1024u)
#define MAX_BUF 4096

#define EXPORT __attribute__((visibility("default")))

typedef ssize_t (*write_fn)(int, const void *, size_t);
static write_fn real_write;
static int active;
static dev_t tty_rdev;
static int logfd = -1;
static unsigned shown, unparsed, owned_now;
static unsigned long dropped, passed;
static time_t last_summary;
static int census_on;          /* set once in the constructor, never changed afterwards */
static int record_only;        /* census file says record-only: nothing is left out at all */
static struct timespec load_ts; /* CLOCK_MONOTONIC at load */

/* Per profile, only one set is left out at a time (MODE_3GEN or MODE_2D; MODE_ANY only to find out
 * whether a write has any nav frame at all before the flag is looked at):
 * 3gen (IONIQ 5/6, EV6, also Kia Sportage NQ5 260319): 0x4CC/0x4E8/0x63E/0x640/0x641/0x642
 *                                                      + TP 0x6E7/0x680/0x681
 * 2D classic (Inster): 0x115/0x123/0x1E7/0x1E8/0x507/0x3CA + TP 0x49B/0x4E1/0x4CF
 * Note: 0x4E8 is NOT in a TP list because on 2D it carries radio text TP. */
#define MODE_3GEN 1
#define MODE_2D 2
#define MODE_ANY (MODE_3GEN | MODE_2D)
static const uint16_t CAN_3GEN[] = {0x4CC, 0x4E8, 0x63E, 0x640, 0x641, 0x642};
static const uint16_t TP_3GEN[] = {0x6E7, 0x680, 0x681};
static const uint16_t CAN_2D[] = {0x115, 0x123, 0x1E7, 0x1E8, 0x507, 0x3CA};
static const uint16_t TP_2D[] = {0x49B, 0x4E1, 0x4CF};
#define N(a) (sizeof a / sizeof *a)

/* stat/fstat as system calls: the unit's glibc 2.25 exports only __xstat/__fxstat (its stat() is
 * an inline wrapper in libc_nonshared.a); on x86-64 the kernel's struct stat is glibc's */
static int st_path(const char *p, struct stat *st) { return (int)syscall(SYS_stat, p, st); }
static int st_fd(int fd, struct stat *st) { return (int)syscall(SYS_fstat, fd, st); }

/* real_write is resolved once in the constructor, in every process (no dlsym inside write()) */
static ssize_t raw_write(int fd, const void *b, size_t n) {
    write_fn fn = __atomic_load_n(&real_write, __ATOMIC_ACQUIRE);
    if (fn)
        return fn(fd, b, n);
    return syscall(SYS_write, fd, b, n);
}

static void lg(const char *fmt, ...) {
    if (logfd < 0)
        return;
    off_t sz = lseek(logfd, 0, SEEK_END);
    if (sz >= (off_t)LOG_MAX)
        return;
    char b[600];
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    gmtime_r(&ts.tv_sec, &tm); /* UTC: no time zone file or lock inside write() */
    int n = snprintf(b, sizeof b, "[%02d:%02d:%02dZ] ", tm.tm_hour, tm.tm_min, tm.tm_sec);
    va_list ap;
    va_start(ap, fmt);
    n += vsnprintf(b + n, sizeof b - n - 1, fmt, ap);
    va_end(ap);
    if (n > (int)sizeof b - 2)
        n = sizeof b - 2;
    b[n++] = '\n';
    syscall(SYS_write, logfd, b, n);
}

static void hexlog(const char *what, const uint8_t *b, size_t n) {
    char h[3 * 64 + 8];
    size_t m = n < 64 ? n : 64, k = 0;
    for (size_t i = 0; i < m; i++)
        k += snprintf(h + k, sizeof h - k, "%02x ", b[i]);
    lg("%s %zu bytes: %s%s", what, n, h, n > m ? "..." : "");
}

__attribute__((constructor)) static void init(void) {
    write_fn fn = (write_fn)dlsym(RTLD_NEXT, "write");
    if (fn)
        __atomic_store_n(&real_write, fn, __ATOMIC_RELEASE);
    char exe[256];
    ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (n <= 0)
        return;
    exe[n] = 0;
    const char *base = strrchr(exe, '/');
    if (!base || strcmp(base + 1, "micommanager_userspace") != 0)
        return;
    struct stat st;
    logfd = open(SHIM_LOG, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    if (st_path(SHIM_TTY, &st) != 0 || !S_ISCHR(st.st_mode)) {
        lg("loaded into pid %d but %s is not there - passing everything on", getpid(), SHIM_TTY);
        return;
    }
    tty_rdev = st.st_rdev;
    clock_gettime(CLOCK_MONOTONIC, &load_ts);
    census_on = st_path(SHIM_CENSUS_ON, &st) == 0;
    if (census_on) {
        /* first line "record-only" (spaces/CR/tabs around it ignored): count, but filter nothing */
        char c[64] = {0};
        int cfd = open(SHIM_CENSUS_ON, O_RDONLY | O_CLOEXEC);
        ssize_t cn = cfd >= 0 ? read(cfd, c, sizeof c - 1) : 0;
        if (cfd >= 0)
            close(cfd);
        c[cn > 0 ? cn : 0] = 0;
        char *a = c, *e;
        while (*a == ' ' || *a == '\t')
            a++;
        for (e = a; *e && *e != '\n'; e++)
            ;
        while (e > a && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\r'))
            e--;
        record_only = e - a == 11 && memcmp(a, "record-only", 11) == 0;
    }
    active = 1;
    lg("loaded into micommanager_userspace pid %d: %s (%u:%u); nav frames are left out while %s is fresh",
       getpid(), SHIM_TTY, major(tty_rdev), minor(tty_rdev), SHIM_FLAG);
    if (census_on)
        lg("census on (%s is there): every UART frame is counted per id into %s every %d s%s", SHIM_CENSUS_ON,
           SHIM_CENSUS, CENSUS_EVERY,
           record_only ? "; RECORD-ONLY: nothing is left out, would-be drops are only counted"
                       : "; filtering as usual");
}

/* iap2bt guides right now: 0, or which ids to leave out (MODE_2D while the marker is there) */
static int owned(void) {
    struct stat st;
    if (st_path(SHIM_OFF, &st) == 0)
        return 0;
    if (st_path(SHIM_FLAG, &st) != 0)
        return 0;
    time_t now = time(NULL);
    if (now - st.st_mtime > FRESH_S || st.st_mtime - now > FRESH_S)
        return 0;
    /* the marker only counts under a fresh flag, so a stale one left behind cannot filter */
    return st_path(SHIM_2D, &st) == 0 ? MODE_2D : MODE_3GEN;
}

static int listed(uint16_t id, const uint16_t *ids, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (ids[i] == id)
            return 1;
    return 0;
}

/* the nav's own cluster frame (CAN or the micom's ISO-TP text) for the profile(s) in mode */
static int nav_frame(const uint8_t *f, size_t len, int mode) {
    if (len < 7 || f[1] != 0x04)
        return 0;
    uint16_t id = (uint16_t)(f[4] << 8 | f[5]);
    if (f[2] == 0x00)
        return ((mode & MODE_3GEN) && listed(id, CAN_3GEN, N(CAN_3GEN))) ||
               ((mode & MODE_2D) && listed(id, CAN_2D, N(CAN_2D)));
    if (f[2] == 0x03)
        return ((mode & MODE_3GEN) && listed(id, TP_3GEN, N(TP_3GEN))) ||
               ((mode & MODE_2D) && listed(id, TP_2D, N(TP_2D)));
    return 0;
}

/* length of the whole frame AA <cat> <op> <n> <n bytes> <xor of all before> at b, 0 if none */
static size_t frame_len(const uint8_t *b, size_t n) {
    if (n < 5 || b[0] != 0xAA)
        return 0;
    size_t len = (size_t)b[3] + 5;
    if (len > n)
        return 0;
    uint8_t x = 0;
    for (size_t j = 0; j < len - 1; j++)
        x ^= b[j];
    return x == b[len - 1] ? len : 0;
}

/* b is nothing but whole frames (and at most MAX_BUF bytes) */
static int whole_frames(const uint8_t *b, size_t n) {
    if (n == 0 || n > MAX_BUF)
        return 0;
    for (size_t i = 0, len; i < n; i += len)
        if (!(len = frame_len(b + i, n - i)))
            return 0;
    return 1;
}

/* the filter itself, also used by the desk test: returns the bytes to write in out (*out_n).
 * own: 0 = keep everything, MODE_2D (2) = leave the 2D ids out, any other value the 3gen ids. */
EXPORT int hudshim_filter(const uint8_t *b, size_t n, int own, uint8_t *out, size_t *out_n) {
    int mode = !own ? 0 : own == MODE_2D ? MODE_2D : MODE_3GEN;
    if (!whole_frames(b, n))
        return -1;
    size_t o = 0;
    int left_out = 0;
    for (size_t i = 0, len; i < n; i += len) {
        len = frame_len(b + i, n - i);
        if (mode && nav_frame(b + i, len, mode)) {
            left_out++;
        } else {
            memcpy(out + o, b + i, len);
            o += len;
        }
    }
    *out_n = o;
    return left_out;
}

/* Writes the kept frames out (out_n bytes of out, filtered from b/n). Returns n when all went out;
 * after a partial write, the exact input position reached: frames left out count as covered once
 * every kept frame before them is out, and a kept frame cut short counts the bytes of it already
 * sent - the caller's retry then resumes mid-frame, does not parse as whole frames and is passed on
 * verbatim, which completes the frame. With nothing written and no leading frame left out: -1 with
 * the write's own errno, or 0 if it returned 0. */
static ssize_t write_kept(int fd, const uint8_t *b, size_t n, const uint8_t *out, size_t out_n, int mode) {
    size_t done = 0;
    ssize_t w = 0;
    int err = 0;
    while (done < out_n) {
        w = raw_write(fd, out + done, out_n - done);
        if (w < 0 && errno == EINTR)
            continue;
        if (w <= 0) {
            if (w < 0)
                err = errno;
            break;
        }
        done += (size_t)w;
    }
    if (done >= out_n)
        return (ssize_t)n;
    /* walk the input: o = out bytes the frames so far take */
    size_t covered = 0, o = 0;
    for (size_t i = 0, len; i < n; i += len) {
        len = frame_len(b + i, n - i);
        if (nav_frame(b + i, len, mode)) {
            covered = i + len;
            continue;
        }
        if (o + len > done) {
            covered = i + (done - o);
            break;
        }
        o += len;
        covered = i + len;
    }
    if (covered)
        return (ssize_t)covered;
    if (w < 0) {
        errno = err;
        return -1;
    }
    return 0;
}

/* ---- census (record only; on while SHIM_CENSUS_ON existed at load) ----
 * Counts every UART frame micommanager writes, per id and per state (own = CarPlay guides, the
 * flag is fresh; free = not), so the filter lists can be set from what this car's software sends.
 * Nothing here changes what is written, and no file is touched before a frame goes out: counting
 * happens before the write (memory only, a lock that is never waited on for long), the file is
 * rewritten only after write_kept()/raw_write() returned, CENSUS_EVERY s after load at the earliest.
 * Static memory only. */
#define C_ENTRIES 384   /* ids kept; more are counted in ids_not_kept */
#define C_SLOT_BITS 10  /* hash slots -> entry index + 1 */
#define C_SLOTS (1u << C_SLOT_BITS)
#define C_HASHES 16     /* distinct payloads told apart per id and state; more shows as "16+" */
#define C_PAY 16        /* payload bytes kept (first and last) */
#define C_TIMELINE 64   /* last own/free transitions */
#define C_TRIES 128     /* lock attempts before a write is left uncounted (missed) */
#define C_FILE_MAX (60u * 1024u)
_Static_assert(C_ENTRIES < 65535, "c_slot / ord hold an entry index + 1 in 16 bits");
_Static_assert(C_SLOTS >= 2 * C_ENTRIES, "the hash table must stay at most half full");
enum { K_CAN, K_TP, K_MSG }; /* K_MSG: any other whole frame, id = cat << 8 | op */
static const char *const KIND[] = {"can", "tp", "msg"};

struct cstate {
    uint32_t count, dropped, first_ms, last_ms;
    uint32_t hs[C_HASHES];
    uint8_t nh, more, first_n, last_n;
    uint8_t first[C_PAY], last[C_PAY];
};
struct centry {
    uint16_t id;
    uint8_t kind;
    struct cstate s[2]; /* 0 = own, 1 = free */
};
struct cmeta {
    unsigned used, overflow;
    unsigned long frames, writes, unparsed_writes, unparsed_bytes;
    struct {
        uint32_t ms;
        uint8_t own;
    } tl[C_TIMELINE];
    unsigned tl_n; /* transitions so far (the ring holds the last C_TIMELINE) */
    int state;     /* last state seen: -1 none yet, 0 free, MODE_3GEN, MODE_2D */
};
static struct centry c_tab[C_ENTRIES];
static uint16_t c_slot[C_SLOTS];
static struct cmeta c_meta = {.state = -1};
static char c_lock, c_dumping;
static unsigned long c_missed;   /* writes not counted: the lock was busy */
static uint32_t c_last_dump;     /* ms since load of the last rewrite (load = 0) */
static int c_dump_failed;
/* the dump's own copies, formatted with the lock released */
static struct centry c_snap[C_ENTRIES];
static struct cmeta c_snap_meta;
static char c_buf[C_FILE_MAX + 1024];
static size_t c_len;

static uint32_t since_load_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)((ts.tv_sec - load_ts.tv_sec) * 1000 + (ts.tv_nsec - load_ts.tv_nsec) / 1000000);
}

/* never blocks for long: 0 after C_TRIES busy attempts */
static int c_take(void) {
    for (int i = 0; i < C_TRIES; i++) {
        if (!__atomic_test_and_set(&c_lock, __ATOMIC_ACQUIRE))
            return 1;
        sched_yield();
    }
    return 0;
}
static void c_give(void) { __atomic_clear(&c_lock, __ATOMIC_RELEASE); }

static struct centry *c_find(uint8_t kind, uint16_t id) {
    uint32_t key = (uint32_t)kind << 16 | id;
    uint32_t h = (key * 2654435761u) >> (32 - C_SLOT_BITS);
    for (unsigned k = 0; k < C_SLOTS; k++, h = (h + 1) & (C_SLOTS - 1)) {
        uint16_t s = c_slot[h];
        if (!s) {
            if (c_meta.used >= C_ENTRIES)
                return NULL;
            struct centry *e = &c_tab[c_meta.used++];
            e->id = id;
            e->kind = kind;
            c_slot[h] = (uint16_t)c_meta.used;
            return e;
        }
        if (c_tab[s - 1].id == id && c_tab[s - 1].kind == kind)
            return &c_tab[s - 1];
    }
    return NULL;
}

static void c_note(struct cstate *s, const uint8_t *p, size_t pn, int drop, uint32_t ms) {
    uint32_t h = 2166136261u; /* FNV-1a of the whole payload */
    for (size_t i = 0; i < pn; i++)
        h = (h ^ p[i]) * 16777619u;
    uint8_t keep = (uint8_t)(pn < C_PAY ? pn : C_PAY);
    if (!s->count) {
        s->first_ms = ms;
        s->first_n = keep;
        memcpy(s->first, p, keep);
    }
    s->count++;
    s->dropped += drop;
    s->last_ms = ms;
    s->last_n = keep;
    memcpy(s->last, p, keep);
    for (unsigned i = 0; i < s->nh; i++)
        if (s->hs[i] == h)
            return;
    if (s->nh < C_HASHES)
        s->hs[s->nh++] = h;
    else
        s->more = 1;
}

/* appenders into c_buf, bounded (hand-rolled for the rows; snprintf only for the header) */
static void c_ch(char c) {
    if (c_len < sizeof c_buf - 1)
        c_buf[c_len++] = c;
}
static void c_str(const char *s) {
    while (*s)
        c_ch(*s++);
}
static void c_u(unsigned long v) {
    char t[24];
    int k = 0;
    do
        t[k++] = (char)('0' + v % 10);
    while (v /= 10);
    while (k)
        c_ch(t[--k]);
}
static void c_ms(uint32_t ms) { /* seconds with 3 decimals */
    c_u(ms / 1000);
    c_ch('.');
    c_ch((char)('0' + ms / 100 % 10));
    c_ch((char)('0' + ms / 10 % 10));
    c_ch((char)('0' + ms % 10));
}
static const char HEX[] = "0123456789abcdef";
static void c_hex(const uint8_t *p, unsigned n) {
    c_ch(' ');
    if (!n)
        c_ch('.');
    for (unsigned i = 0; i < n; i++) {
        c_ch(HEX[p[i] >> 4]);
        c_ch(HEX[p[i] & 15]);
    }
}
static void c_put(const char *fmt, ...) {
    if (c_len >= sizeof c_buf - 1)
        return;
    va_list ap;
    va_start(ap, fmt);
    int k = vsnprintf(c_buf + c_len, sizeof c_buf - c_len, fmt, ap);
    va_end(ap);
    if (k > 0)
        c_len += (size_t)k < sizeof c_buf - c_len ? (size_t)k : sizeof c_buf - c_len - 1;
}
static void c_put_state(const struct cstate *s) {
    if (!s->count) {
        c_str(" - - - - -");
        return;
    }
    c_ch(' ');
    c_ms(s->first_ms);
    c_ch(' ');
    c_ms(s->last_ms);
    c_ch(' ');
    c_u(s->nh);
    if (s->more)
        c_ch('+');
    c_hex(s->first, s->first_n);
    c_hex(s->last, s->last_n);
}
static const char *c_state_name(int st) { return st < 0 ? "-" : st ? "own" : "free"; }
static const char *c_profile(int st) { return st == MODE_2D ? "2d" : st ? "3gen" : "-"; }
static uint32_t c_key(const struct centry *e) { /* can/tp by id (then kind), msg after them */
    return (uint32_t)(e->kind == K_MSG) << 24 | (uint32_t)e->id << 8 | e->kind;
}

/* formats the snapshot (c_snap, c_snap_meta) into c_buf; no lock held */
static void c_build(uint32_t now) {
    const struct cmeta *m = &c_snap_meta;
    c_len = 0;
    struct stat st;
    c_put("# hud-census pid %d uptime_s %u.%03u mode %s state %s profile %s marker_2d %s every_s %d\n",
          getpid(), now / 1000, now % 1000, record_only ? "record-only" : "filter", c_state_name(m->state),
          c_profile(m->state), st_path(SHIM_2D, &st) == 0 ? "yes" : "no", CENSUS_EVERY);
    c_put("# writes %lu frames %lu unparsed_writes %lu unparsed_bytes %lu ids %u ids_not_kept %u missed %lu\n",
          m->writes, m->frames, m->unparsed_writes, m->unparsed_bytes, m->used, m->overflow,
          __atomic_load_n(&c_missed, __ATOMIC_RELAXED));
    c_put("# filter 3gen can");
    for (size_t i = 0; i < N(CAN_3GEN); i++)
        c_put(" 0x%03X", CAN_3GEN[i]);
    c_put(" tp");
    for (size_t i = 0; i < N(TP_3GEN); i++)
        c_put(" 0x%03X", TP_3GEN[i]);
    c_put(" | 2d can");
    for (size_t i = 0; i < N(CAN_2D); i++)
        c_put(" 0x%03X", CAN_2D[i]);
    c_put(" tp");
    for (size_t i = 0; i < N(TP_2D); i++)
        c_put(" 0x%03X", TP_2D[i]);
    c_ch('\n');
    /* the timeline before the rows, so a cut (C_FILE_MAX) can only shorten the rows */
    unsigned n = m->tl_n < C_TIMELINE ? m->tl_n : C_TIMELINE;
    c_put("# timeline (last %u of %u): T seconds state profile\n", n, m->tl_n);
    for (unsigned i = m->tl_n - n; i < m->tl_n; i++) {
        unsigned r = i % C_TIMELINE;
        c_str("T ");
        c_ms(m->tl[r].ms);
        c_ch(' ');
        c_str(c_state_name(m->tl[r].own));
        c_ch(' ');
        c_str(c_profile(m->tl[r].own));
        c_ch('\n');
    }
    c_put("# id kind own_count free_count %s", record_only ? "would_drop" : "dropped");
    c_put(" own_first_s own_last_s own_distinct own_first_payload own_last_payload"
          " free_first_s free_last_s free_distinct free_first_payload free_last_payload\n");
    static uint16_t ord[C_ENTRIES];
    for (unsigned i = 0; i < m->used; i++) { /* insertion sort, a few hundred at most */
        unsigned j = i;
        uint32_t ki = c_key(&c_snap[i]);
        for (; j > 0 && c_key(&c_snap[ord[j - 1]]) > ki; j--)
            ord[j] = ord[j - 1];
        ord[j] = (uint16_t)i;
    }
    unsigned rows = 0;
    for (; rows < m->used && c_len < C_FILE_MAX; rows++) {
        const struct centry *e = &c_snap[ord[rows]];
        if (e->kind == K_MSG) {
            c_ch(HEX[e->id >> 12 & 15]);
            c_ch(HEX[e->id >> 8 & 15]);
            c_ch(':');
            c_ch(HEX[e->id >> 4 & 15]);
            c_ch(HEX[e->id & 15]);
            c_str(" msg ");
        } else {
            c_str("0x");
            for (int sh = e->id > 0xFFF ? 12 : 8; sh >= 0; sh -= 4)
                c_ch("0123456789ABCDEF"[e->id >> sh & 15]);
            c_ch(' ');
            c_str(KIND[e->kind]);
            c_ch(' ');
        }
        c_u(e->s[0].count);
        c_ch(' ');
        c_u(e->s[1].count);
        c_ch(' ');
        c_u((unsigned long)e->s[0].dropped + e->s[1].dropped);
        c_put_state(&e->s[0]);
        c_put_state(&e->s[1]);
        c_ch('\n');
    }
    if (rows < m->used)
        c_put("# truncated: %u more ids not shown\n", m->used - rows);
}

/* called only after the UART write returned: every CENSUS_EVERY s at most (the first one
 * CENSUS_EVERY s after load), c_buf goes to SHIM_CENSUS.new, then is renamed over SHIM_CENSUS */
static __attribute__((noinline)) void census_dump(void) {
    uint32_t now = since_load_ms();
    uint32_t prev = __atomic_load_n(&c_last_dump, __ATOMIC_RELAXED);
    if (now - prev < (uint32_t)CENSUS_EVERY * 1000u)
        return;
    if (!__atomic_compare_exchange_n(&c_last_dump, &prev, now, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
        return;
    if (__atomic_test_and_set(&c_dumping, __ATOMIC_ACQUIRE))
        return;
    if (!c_take()) { /* busy: no file this round */
        __atomic_clear(&c_dumping, __ATOMIC_RELEASE);
        return;
    }
    memcpy(&c_snap_meta, &c_meta, sizeof c_meta);
    memcpy(c_snap, c_tab, c_meta.used * sizeof *c_tab);
    c_give();
    c_build(now);
    int err = 0;
    int fd = open(SHIM_CENSUS ".new", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0)
        err = errno;
    else {
        syscall(SYS_fchmod, fd, 0644);
        for (size_t o = 0; !err && o < c_len;) {
            long w = syscall(SYS_write, fd, c_buf + o, c_len - o);
            if (w < 0 && errno == EINTR)
                continue;
            if (w < 0)
                err = errno;
            else if (w == 0)
                err = ENOSPC;
            else
                o += (size_t)w;
        }
        close(fd);
        if (!err && rename(SHIM_CENSUS ".new", SHIM_CENSUS) != 0)
            err = errno;
        if (err)
            unlink(SHIM_CENSUS ".new"); /* no partial file left on a full /rw_data */
    }
    if (err && !c_dump_failed) {
        c_dump_failed = 1;
        lg("census: cannot write %s (errno %d) - not written, counting goes on", SHIM_CENSUS, err);
    }
    __atomic_clear(&c_dumping, __ATOMIC_RELEASE);
}

#ifdef CENSUS_TEST_HOOK
/* desk test only (never in the car build): hold the census lock, as a busy writer would */
EXPORT void hudshim_census_hold(int on) {
    if (on)
        while (__atomic_test_and_set(&c_lock, __ATOMIC_ACQUIRE))
            ;
    else
        c_give();
}
#endif

/* one write of whole frames: state = owned() for it, drop = the mode the filter used (0 = none) */
static __attribute__((noinline)) void census_frames(const uint8_t *b, size_t n, int state, int drop) {
    uint32_t now = since_load_ms();
    if (!c_take()) {
        __atomic_add_fetch(&c_missed, 1ul, __ATOMIC_RELAXED);
        return;
    }
    c_meta.writes++;
    if (state != c_meta.state) {
        unsigned r = c_meta.tl_n++ % C_TIMELINE;
        c_meta.tl[r].ms = now;
        c_meta.tl[r].own = (uint8_t)state;
        c_meta.state = state;
    }
    for (size_t i = 0, len; i < n; i += len) {
        const uint8_t *f = b + i;
        len = frame_len(f, n - i);
        if (!len)
            break;
        c_meta.frames++;
        uint8_t kind = K_MSG;
        uint16_t id = (uint16_t)(f[1] << 8 | f[2]);
        const uint8_t *p = f + 4;
        size_t pn = len - 5;
        if (len >= 7 && f[1] == 0x04 && (f[2] == 0x00 || f[2] == 0x03)) { /* as nav_frame() sees them */
            /* AA 04 op n idH idL dl <dl bytes> [00] xor: payload = the dl bytes (len - 8 at most) */
            kind = f[2] == 0x00 ? K_CAN : K_TP;
            id = (uint16_t)(f[4] << 8 | f[5]);
            p = f + 7;
            pn = len < 8 ? 0 : f[6] < len - 8 ? f[6] : len - 8;
        }
        struct centry *e = c_find(kind, id);
        if (!e) {
            c_meta.overflow++;
            continue;
        }
        c_note(&e->s[state ? 0 : 1], p, pn, drop && nav_frame(f, len, drop), now);
    }
    c_give();
}

static __attribute__((noinline)) void census_unparsed(size_t n) {
    if (!c_take()) {
        __atomic_add_fetch(&c_missed, 1ul, __ATOMIC_RELAXED);
        return;
    }
    c_meta.unparsed_writes++;
    c_meta.unparsed_bytes += n;
    c_give();
}

/* everything past write()'s cheap checks: kept out of write() so its own frame stays small */
static __attribute__((noinline)) ssize_t uart_send(int fd, const uint8_t *b, size_t n) {
    /* the flag checks and the log must not leave their errno behind a successful write */
    int saved_errno = errno;
    if (__atomic_load_n(&shown, __ATOMIC_RELAXED) < SHOW_WRITES &&
        __atomic_fetch_add(&shown, 1u, __ATOMIC_RELAXED) < SHOW_WRITES)
        hexlog("uart write", b, n);
    if (!whole_frames(b, n)) {
        if (__atomic_load_n(&unparsed, __ATOMIC_RELAXED) < 10 &&
            __atomic_fetch_add(&unparsed, 1u, __ATOMIC_RELAXED) < 10)
            hexlog("not whole micom frames, written as is:", b, n);
        if (census_on)
            census_unparsed(n);
        errno = saved_errno;
        return raw_write(fd, b, n);
    }
    /* census: the flag is looked at for every write, and that one look also decides the filter */
    int cs = census_on ? owned() : -1;
    if (record_only) { /* census only: what the filter would leave out is counted, all is written */
        census_frames(b, n, cs, cs);
        errno = saved_errno;
        return raw_write(fd, b, n);
    }
    /* any nav frame of either profile? only then look at the flag */
    const uint8_t *first_nav = NULL;
    for (size_t i = 0, len; i < n; i += len) {
        len = frame_len(b + i, n - i);
        if (nav_frame(b + i, len, MODE_ANY)) {
            first_nav = b + i;
            break;
        }
    }
    if (!first_nav) {
        if (cs >= 0)
            census_frames(b, n, cs, 0);
        errno = saved_errno;
        return raw_write(fd, b, n);
    }
    int own = cs >= 0 ? cs : owned(); /* 0, MODE_3GEN or MODE_2D */
    unsigned prev_own = __atomic_exchange_n(&owned_now, (unsigned)own, __ATOMIC_ACQ_REL);
    if (own != (int)prev_own) {
        if (own)
            lg("CarPlay guides (profile %s): the built-in nav's %s cluster frames are left out",
               own == MODE_2D ? "2d" : "3gen", own == MODE_2D ? "2D" : "3gen");
        else
            lg("CarPlay stopped guiding: the built-in nav's cluster frames go through again");
    }
    if (!own) {
        __atomic_add_fetch(&passed, 1ul, __ATOMIC_RELAXED);
        if (cs >= 0)
            census_frames(b, n, 0, 0);
        errno = saved_errno;
        return raw_write(fd, b, n);
    }
    /* the first frame of this profile; none (only the other profile's ids): written as is */
    first_nav = NULL;
    for (size_t i = 0, len; i < n; i += len) {
        len = frame_len(b + i, n - i);
        if (nav_frame(b + i, len, own)) {
            first_nav = b + i;
            break;
        }
    }
    if (!first_nav) {
        if (cs >= 0)
            census_frames(b, n, own, 0);
        errno = saved_errno;
        return raw_write(fd, b, n);
    }
    uint8_t out[MAX_BUF];
    size_t out_n = 0;
    int left_out = hudshim_filter(b, n, own, out, &out_n);
    if (__atomic_fetch_add(&dropped, 1ul, __ATOMIC_RELAXED) < 20)
        lg("left out %d nav frame(s) of 0x%02x%02x (%zu bytes written of %zu)",
           left_out, first_nav[4], first_nav[5], out_n, n);
    time_t now = time(NULL);
    time_t prev_sum = __atomic_load_n(&last_summary, __ATOMIC_RELAXED);
    if (now - prev_sum >= 60 &&
        __atomic_compare_exchange_n(&last_summary, &prev_sum, now, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
        unsigned long d_total = __atomic_load_n(&dropped, __ATOMIC_RELAXED);
        unsigned long p_total = __atomic_load_n(&passed, __ATOMIC_RELAXED);
        lg("%lu nav write(s) left out so far, %lu passed while CarPlay was not guiding", d_total, p_total);
    }
    if (cs >= 0)
        census_frames(b, n, own, own);
    errno = saved_errno;
    ssize_t r = write_kept(fd, b, n, out, out_n, own);
    if (r >= 0)
        errno = saved_errno; /* an EINTR retried inside write_kept is not the caller's business */
    return r;
}

/* the census file, if due, only once the write is done (and uart_send's frame is gone) */
static __attribute__((noinline)) ssize_t uart_write(int fd, const uint8_t *b, size_t n) {
    ssize_t r = uart_send(fd, b, n);
    if (census_on) {
        int e = errno;
        census_dump();
        errno = e;
    }
    return r;
}

EXPORT ssize_t write(int fd, const void *buf, size_t n) {
    if (!active || n < 5)
        return raw_write(fd, buf, n);
    struct stat st;
    if (st_fd(fd, &st) != 0 || !S_ISCHR(st.st_mode) || st.st_rdev != tty_rdev)
        return raw_write(fd, buf, n);
    return uart_write(fd, buf, n);
}
