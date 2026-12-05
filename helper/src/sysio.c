/* SPDX-License-Identifier: GPL-2.0-only
 * Copyright (C) 2026 André Valentin <avalentin@marcant.net>
 */
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>

#include "sysio.h"

int64_t rsim_ms_of(const struct timespec *ts)
{
	return (int64_t)ts->tv_sec * 1000 + ts->tv_nsec / 1000000;
}

int64_t rsim_now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return rsim_ms_of(&ts);
}

int rsim_send_all(int fd, const void *buf, size_t n, int timeout_ms)
{
	const uint8_t *b = buf;
	int64_t deadline = rsim_now_ms() + timeout_ms;

	while (n) {
		ssize_t w = send(fd, b, n, MSG_NOSIGNAL);

		if (w > 0) {
			b += w;
			n -= (size_t)w;
			continue;
		}
		if (w < 0 && errno == EINTR)
			continue;
		if (w == 0 || (errno != EAGAIN && errno != EWOULDBLOCK))
			return -1;

		for (;;) {
			struct pollfd pfd = { .fd = fd, .events = POLLOUT };
			int64_t left = deadline - rsim_now_ms();
			int r;

			if (left <= 0) {
				errno = ETIMEDOUT;
				return -1;
			}
			r = poll(&pfd, 1, (int)left);
			if (r < 0 && errno == EINTR)
				continue;
			if (r < 0)
				return -1;
			if (!r)
				continue;	/* the deadline decides, above */
			/* a peer that hung up or a socket in error does not
			 * become writable: said now, not after the timeout */
			if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
				errno = EPIPE;
				return -1;
			}
			break;
		}
	}
	return 0;
}

/* Is `name` among the console's ttys, as the kernel lists them ("ttyMSM0
 * tty1")? Unreadable counts as yes: a security check that cannot look
 * refuses, rather than letting the console through. */
static int is_console(const char *name)
{
	char buf[256], *tok, *save = NULL;
	FILE *f = fopen("/sys/class/tty/console/active", "r");
	size_t n;

	if (!f)
		return 1;
	n = fread(buf, 1, sizeof(buf) - 1, f);
	fclose(f);
	buf[n] = 0;
	for (tok = strtok_r(buf, " \t\n", &save); tok; tok = strtok_r(NULL, " \t\n", &save))
		if (!strcmp(tok, name))
			return 1;
	return 0;
}

/* Is this terminal somebody's? A process holding it as its controlling
 * terminal — a getty on a UART, a login's shell — reads what is typed there.
 * /proc/<pid>/stat field 7 is tty_nr (proc(5)): major in bits 15..8, minor
 * in bits 7..0 and 31..20. 1: some process has it, or /proc cannot be
 * read (refused rather than guessed); 0: none found. */
static int has_session(dev_t rdev)
{
	DIR *d = opendir("/proc");
	struct dirent *e;
	int found = 0;

	if (!d)
		return 1;
	while (!found && (e = readdir(d))) {
		char path[300], buf[512], *p;
		unsigned long nr;
		FILE *f;
		size_t n;
		int i;

		if (e->d_name[0] < '1' || e->d_name[0] > '9')
			continue;
		snprintf(path, sizeof(path), "/proc/%s/stat", e->d_name);
		f = fopen(path, "r");
		if (!f)
			continue;
		n = fread(buf, 1, sizeof(buf) - 1, f);
		fclose(f);
		buf[n] = 0;
		/* the name in ( ) may hold spaces and parentheses: after the last ) */
		p = strrchr(buf, ')');
		if (!p)
			continue;
		/* ") state ppid pgrp session tty_nr" */
		for (i = 0; i < 5 && p; i++)
			p = strchr(p + 1, ' ');
		if (!p)
			continue;
		nr = strtoul(p + 1, NULL, 10);
		if (nr && ((nr >> 8) & 0xfff) == major(rdev) &&
		    ((nr & 0xff) | ((nr >> 12) & 0xfff00)) == minor(rdev))
			found = 1;
	}
	closedir(d);
	return found;
}

int rsim_port_name_ok(const char *real)
{
	const char *n;

	if (!real || strncmp(real, "/dev/", 5))
		return 0;
	n = real + 5;
	if (!strncmp(n, "pts/", 4))
		/* the tests' openpty(): never inside SSH, where the client may
		 * set the environment (AcceptEnv) */
		return getenv("RSIM_TEST_PTY") && !getenv("SSH_CONNECTION") && !getenv("SSH_CLIENT");
	if (strchr(n, '/'))
		return 0;
	/* /dev/tty<name>: a serial port; /dev/tty, /dev/ttyN (a virtual
	 * console) and /dev/console are not, nor is the console's own port */
	if (!strncmp(n, "rfcomm", 6)) {
		if (!n[6] || strspn(n + 6, "0123456789") != strlen(n + 6))
			return 0;
	} else if (strncmp(n, "tty", 3) || !((n[3] >= 'A' && n[3] <= 'Z') || (n[3] >= 'a' && n[3] <= 'z')))
		return 0;
	return !is_console(n);
}

int rsim_port_fd_ok(int fd)
{
	char link[64], real[PATH_MAX];
	struct stat st;
	ssize_t n;

	if (fstat(fd, &st) || !S_ISCHR(st.st_mode) || !isatty(fd))
		return 0;
	snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
	n = readlink(link, real, sizeof(real) - 1);
	if (n <= 0)
		return 0;
	real[n] = 0;
	return rsim_port_name_ok(real) && !has_session(st.st_rdev);
}
