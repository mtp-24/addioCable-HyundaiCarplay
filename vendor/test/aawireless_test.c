/* Desk test of vendor/aawireless.c's fd and PTY handling (Linux host, gcc): the file is included,
 * so its statics are reachable; cpaac.c's helpers are stubbed. Needs to bind 127.0.0.1:5288 and :7000.
 *   docker run --rm -v "$PWD":/src:ro gcc:13 sh /src/vendor/test/run.sh */
#define _GNU_SOURCE
#include <stdarg.h>
#include "../aawireless.c"

void cpaac_log_ext(const char *fmt, ...) { va_list ap; va_start(ap, fmt); vfprintf(stderr, fmt, ap); va_end(ap); fputc('\n', stderr); }
int cpaac_carplay_session_active(void) { return 0; }
int cpaac_teardown_wireless_session(void) { return 0; }

/* std::string stand-ins (heap copy) for cxx_str_init / cxx_str_destroy */
static void *t_replace(CxxString *s, size_t pos, size_t n1, const char *c, size_t n2)
{
	(void)pos; (void)n1;
	char *p = malloc(n2 + 1); memcpy(p, c, n2); p[n2] = 0;
	s->ptr = p; s->len = n2; s->u.cap = n2;
	return s;
}
static void t_delete(void *p) { free(p); }

static int fails;
#define CHECK(c, msg) do { if (c) printf("PASS  %s\n", msg); else { printf("FAIL  %s\n", msg); fails++; } } while (0)

static int listen_on(int port)
{
	int s = socket(AF_INET, SOCK_STREAM, 0), one = 1;
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 4) != 0) { perror("listen"); exit(2); }
	return s;
}
/* a connected pair on `port`: *srv = the accepted (server-side, local port = port) end */
static int pair_on(int lfd, int port, int *srv)
{
	int c = socket(AF_INET, SOCK_STREAM, 0);
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
	if (connect(c, (struct sockaddr *)&a, sizeof a) != 0) { perror("connect"); exit(2); }
	*srv = accept(lfd, NULL, NULL);   /* the interposer above (hooks off here) */
	return c;
}
static int peer_sees_eof(int c)
{
	struct pollfd p = { c, POLLIN, 0 };
	char b;
	return poll(&p, 1, 200) > 0 && read(c, &b, 1) == 0;
}

int main(void)
{
	AawSyms syms; memset(&syms, 0, sizeof syms);
	syms.cxx_str_replace = t_replace; syms.cxx_delete = t_delete;
	int rf = -1, pm = -1, ps = -1, est = 0; double dl = 0; char path[128] = "";
	FwdBuf a = { {0}, 0, 0 }, b = { {0}, 0, 0 };

	int l7000 = listen_on(7000), l5288 = listen_on(5288);
	int s7000, c7000 = pair_on(l7000, 7000, &s7000);
	int s5288, c5288 = pair_on(l5288, 5288, &s5288);

	CHECK(is_aa_tcp_client(s5288), "is_aa_tcp_client: the accepted :5288 connection");
	CHECK(!is_aa_tcp_client(s7000), "is_aa_tcp_client: a :7000 (CarPlay) connection is not");
	CHECK(!is_aa_tcp_client(l5288), "is_aa_tcp_client: the :5288 listener is not (no peer)");

	/* H1: a stale tracked fd whose number now belongs to a CarPlay socket is never shut down */
	g_aa_tcp_fd = s7000;
	int r = force_teardown_aa(&syms, NULL, &rf, &pm, &ps, path, sizeof path, &est, &dl, &a, &b);
	CHECK(r == 0, "force_teardown_aa: nothing AA left (tracked fd is :7000) -> early return");
	CHECK(g_aa_tcp_fd == -1, "force_teardown_aa: the stale tracked fd is forgotten");
	CHECK(!peer_sees_eof(c7000) && write(s7000, "x", 1) == 1, "force_teardown_aa: the :7000 socket is left working");

	/* a live :5288 session socket is shut down */
	g_aa_tcp_fd = s5288;
	r = force_teardown_aa(&syms, NULL, &rf, &pm, &ps, path, sizeof path, &est, &dl, &a, &b);
	CHECK(r == 1 && peer_sees_eof(c5288), "force_teardown_aa: the tracked :5288 connection is shut down");
	CHECK(g_aa_tcp_fd == -1, "force_teardown_aa: tracked fd cleared after the shutdown");

	/* teardown_pty (session ended / handover timeout) forgets the fd and closes our slave */
	char sp[128] = "";
	pm = open_raw_pty(sp, sizeof sp);
	ps = open(sp, O_RDWR | O_NOCTTY | O_CLOEXEC | O_NONBLOCK);
	snprintf(path, sizeof path, "%s", sp);
	g_aa_tcp_fd = 12345;
	teardown_pty(&syms, NULL, &rf, &pm, &ps, path, sizeof path, &est, &dl, &a, &b);
	CHECK(g_aa_tcp_fd == -1 && pm == -1 && ps == -1 && path[0] == '\0', "teardown_pty: tracked fd forgotten, master and our slave closed");

	/* M2: with our slave held the master does not report POLLHUP (no busy poll loop) */
	pm = open_raw_pty(sp, sizeof sp);
	struct pollfd p = { pm, POLLIN, 0 };
	int once = open(sp, O_RDWR | O_NOCTTY);   /* AppProjection opened the slave, then closed it */
	close(once);
	int n0 = poll(&p, 1, 0);
	CHECK(n0 == 1 && (p.revents & POLLHUP), "PTY master after the only slave closed: POLLHUP at once (the old spin)");
	close(pm);
	pm = open_raw_pty(sp, sizeof sp);
	p.fd = pm;
	ps = open(sp, O_RDWR | O_NOCTTY | O_CLOEXEC | O_NONBLOCK);
	once = open(sp, O_RDWR | O_NOCTTY);
	close(once);
	p.revents = 0;
	int n1 = poll(&p, 1, 50);
	CHECK(ps >= 0 && n1 == 0, "PTY master with our slave held: quiet after the other opener closed (no spin)");
	int app = open(sp, O_RDWR | O_NOCTTY);   /* AppProjection's own open */
	(void)!write(app, "hi", 2);
	p.revents = 0;
	char buf[8];
	CHECK(poll(&p, 1, 200) == 1 && read(pm, buf, sizeof buf) == 2, "PTY master still gets the other opener's bytes");
	(void)!write(pm, "yo", 2);
	struct pollfd pa = { app, POLLIN, 0 };
	CHECK(poll(&pa, 1, 200) == 1 && read(app, buf, sizeof buf) == 2, "the other opener still gets the master's bytes");
	close(app); close(ps); close(pm);

	/* M3: no DeviceManager via the callback -> NULL, no raw offset read */
	void *cb = NULL;
	char fake_main[16] = {0};
	CHECK(get_device_manager(fake_main, &cb) == NULL, "get_device_manager: callback not set -> NULL");
	CHECK(get_device_manager(fake_main, NULL) == NULL, "get_device_manager: symbol missing -> NULL");
	void *dm_obj[2] = { NULL, (void *)0x1234 }; void *cbp = dm_obj;
	CHECK(get_device_manager(fake_main, &cbp) == (void *)0x1234, "get_device_manager: callback +8 -> the DeviceManager");

	/* L8: the SO_RCVBUF interposer only touches :5288 sockets */
	g_aaw_hooks_active = 1;
	int before, after; socklen_t sl = sizeof before;
	getsockopt(s7000, SOL_SOCKET, SO_RCVBUF, &before, &sl);
	int small = 4096;
	setsockopt(s7000, SOL_SOCKET, SO_RCVBUF, &small, sizeof small);
	sl = sizeof after; getsockopt(s7000, SOL_SOCKET, SO_RCVBUF, &after, &sl);
	CHECK(after != before && after <= 2 * 4096 + 4096, "setsockopt: a :7000 socket gets the SO_RCVBUF it asks for");
	int s2, c2 = pair_on(l5288, 5288, &s2);
	sl = sizeof before; getsockopt(s2, SOL_SOCKET, SO_RCVBUF, &before, &sl);
	g_aa_tcp_fd = -1;
	setsockopt(s2, SOL_SOCKET, SO_RCVBUF, &small, sizeof small);
	sl = sizeof after; getsockopt(s2, SOL_SOCKET, SO_RCVBUF, &after, &sl);
	CHECK(after == before && g_aa_tcp_fd == s2, "setsockopt: the :5288 client keeps autotuning and is tracked");
	close(c2); close(s2);

	/* M2 (260319): TcpServer::setSocketOption sets SO_RCVBUF 16 KB before bind(). Deferred: the AA
	 * listener keeps autotuning, any other port gets what it asked for at bind / connect */
	{
		int def, got; socklen_t gl;
		int p = socket(AF_INET, SOCK_STREAM, 0);
		gl = sizeof def; getsockopt(p, SOL_SOCKET, SO_RCVBUF, &def, &gl);
		int ask = 16384;
		CHECK(setsockopt(p, SOL_SOCKET, SO_RCVBUF, &ask, sizeof ask) == 0 && g_rcvbuf_n == 1, "setsockopt before bind: SO_RCVBUF deferred");
		gl = sizeof got; getsockopt(p, SOL_SOCKET, SO_RCVBUF, &got, &gl);
		CHECK(got == def, "  ...and not applied yet");
		close(l5288);
		int one = 1; setsockopt(p, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
		struct sockaddr_in a5 = { .sin_family = AF_INET, .sin_port = htons(5288), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
		CHECK(bind(p, (struct sockaddr *)&a5, sizeof a5) == 0, "bind :5288 through the interposer");
		gl = sizeof got; getsockopt(p, SOL_SOCKET, SO_RCVBUF, &got, &gl);
		CHECK(got == def && g_rcvbuf_n == 0, "the :5288 listener keeps autotuning (no 16 KB lock), slot freed");
		close(p);

		int q = socket(AF_INET, SOCK_STREAM, 0);
		setsockopt(q, SOL_SOCKET, SO_RCVBUF, &ask, sizeof ask);
		struct sockaddr_in a9 = { .sin_family = AF_INET, .sin_port = htons(7099), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
		CHECK(bind(q, (struct sockaddr *)&a9, sizeof a9) == 0, "bind :7099 through the interposer");
		gl = sizeof got; getsockopt(q, SOL_SOCKET, SO_RCVBUF, &got, &gl);
		CHECK(got != def && got >= ask, "a non-AA port gets its SO_RCVBUF at bind");
		close(q);

		int c = socket(AF_INET, SOCK_STREAM, 0);
		setsockopt(c, SOL_SOCKET, SO_RCVBUF, &ask, sizeof ask);
		struct sockaddr_in a7 = { .sin_family = AF_INET, .sin_port = htons(7000), .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
		aaw_before_connect(c);   /* what cpaac.c's connect() interposer calls first */
		CHECK(connect(c, (struct sockaddr *)&a7, sizeof a7) == 0, "connect after aaw_before_connect");
		gl = sizeof got; getsockopt(c, SOL_SOCKET, SO_RCVBUF, &got, &gl);
		CHECK(got != def && got >= ask && g_rcvbuf_n == 0, "an outgoing connection gets its SO_RCVBUF at connect");
		close(c);

		/* a socket closed before bind: its fd number reused by a new socket picks up nothing */
		int z = socket(AF_INET, SOCK_STREAM, 0);
		setsockopt(z, SOL_SOCKET, SO_RCVBUF, &ask, sizeof ask);
		close(z);
		int z2 = socket(AF_INET, SOCK_STREAM, 0);
		gl = sizeof def; getsockopt(z2, SOL_SOCKET, SO_RCVBUF, &def, &gl);
		CHECK(z2 == z && bind(z2, (struct sockaddr *)&a9, sizeof a9) == 0, "fd number reused for a new socket");
		gl = sizeof got; getsockopt(z2, SOL_SOCKET, SO_RCVBUF, &got, &gl);
		CHECK(got == def && g_rcvbuf_n == 0, "  ...which does not get the closed socket's request");
		close(z2);

		/* 16 stale slots (sockets closed before bind) never block a new request */
		int st[RCVBUF_SLOTS];
		for (int i = 0; i < RCVBUF_SLOTS; i++) {
			st[i] = socket(AF_INET, SOCK_STREAM, 0);
			setsockopt(st[i], SOL_SOCKET, SO_RCVBUF, &ask, sizeof ask);
		}
		CHECK(g_rcvbuf_n == RCVBUF_SLOTS, "16 unbound sockets: table full");
		for (int i = 0; i < RCVBUF_SLOTS; i++) close(st[i]);
		int L = socket(AF_INET, SOCK_STREAM, 0);
		gl = sizeof def; getsockopt(L, SOL_SOCKET, SO_RCVBUF, &def, &gl);
		errno = 1234;
		int rr = setsockopt(L, SOL_SOCKET, SO_RCVBUF, &ask, sizeof ask);
		CHECK(rr == 0 && errno == 1234 && g_rcvbuf_n == 1, "after 16 stale slots: the next request is deferred (stale slots swept), errno unchanged");
		setsockopt(L, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
		CHECK(bind(L, (struct sockaddr *)&a5, sizeof a5) == 0, "  ...bind :5288");
		gl = sizeof got; getsockopt(L, SOL_SOCKET, SO_RCVBUF, &got, &gl);
		CHECK(got == def && g_rcvbuf_n == 0, "  ...the :5288 listener keeps autotuning");
		close(L);

		/* a fallthrough to the real setsockopt leaves errno alone */
		int b = socket(AF_INET, SOCK_STREAM, 0);
		bind(b, (struct sockaddr *)&a9, sizeof a9);
		errno = 4321;
		CHECK(setsockopt(b, SOL_SOCKET, SO_RCVBUF, &ask, sizeof ask) == 0 && errno == 4321, "setsockopt on a bound non-AA socket: real call, errno unchanged");
		close(b);

		/* a failed bind keeps the held request for the retry */
		int f = socket(AF_INET, SOCK_STREAM, 0);
		setsockopt(f, SOL_SOCKET, SO_RCVBUF, &ask, sizeof ask);
		int fr = bind(f, (struct sockaddr *)&a7, sizeof a7);   /* :7000 is still listening: EADDRINUSE */
		int fe = errno;
		CHECK(fr != 0 && fe == EADDRINUSE && g_rcvbuf_n == 1, "failed bind (EADDRINUSE): errno kept, request still held");
		CHECK(bind(f, (struct sockaddr *)&a9, sizeof a9) == 0, "  ...retry bind :7099");
		gl = sizeof got; getsockopt(f, SOL_SOCKET, SO_RCVBUF, &got, &gl);
		CHECK(got >= ask && got != def && g_rcvbuf_n == 0, "  ...gets the SO_RCVBUF it asked for");
		close(f);
	}
	g_aaw_hooks_active = 0;

	printf("%s\n", fails ? "SOME TESTS FAILED" : "ALL PASS");
	return fails != 0;
}
