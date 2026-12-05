/* SPDX-License-Identifier: GPL-2.0-only
 * Copyright (C) 2026 André Valentin <avalentin@marcant.net>
 */
#ifndef RSIM_SYSIO_H
#define RSIM_SYSIO_H

#include <stddef.h>
#include <stdint.h>
#include <time.h>

/* Monotonic milliseconds, and every deadline built from them, are 64-bit:
 * in a 32-bit long the product tv_sec * 1000 wraps after 24.8 days of
 * uptime (2^31 ms) — the 32-bit MIPS and ARM routers this runs on stay up
 * longer than that, and a wrapped deadline is in the past or weeks away. */
int64_t rsim_ms_of(const struct timespec *ts);
int64_t rsim_now_ms(void);

/* All n bytes to a non-blocking socket within timeout_ms IN TOTAL — a
 * deadline for the whole send, not per wait: a peer that takes a byte now
 * and then would otherwise hold the helper, and the stdin it serves, for
 * as long as it likes. 0 sent, -1 not (errno: ETIMEDOUT, EPIPE for a peer
 * that hung up or errored, or send's own). */
int rsim_send_all(int fd, const void *buf, size_t n, int timeout_ms);

/* May rsim-card open this serial port? `real` is its resolved path. A
 * serial port by its name — /dev/tty<letters…> (ttyUSB, ttyACM, ttyS, ttyAMA,
 * a vendor's ttyXRUSB) or /dev/rfcomm* — that is not the system console.
 * Refused: /dev/pts/N (another login's session), /dev/ttyN (a virtual
 * console), /dev/tty, /dev/console and the console's port (/dev/ttyMSM0 on
 * the Chateau). The backends read what arrives on the port and write AT
 * commands to it, so on somebody's terminal they would read the keystrokes
 * typed there (a password at a sudo prompt) and write onto that screen.
 * /dev/pts is allowed for the tests only (RSIM_TEST_PTY, honoured outside an
 * SSH session, like every RSIM_TEST_ hook). 1: allowed; 0: not. */
int rsim_port_name_ok(const char *real);

/* The same for an open descriptor: a character device, a terminal, its path
 * (from /proc/self/fd, not the name it was opened by — a symlink in /dev
 * proves nothing) passes rsim_port_name_ok, and no process holds it as its
 * controlling terminal (a getty on a second UART, a login on a USB serial
 * console — what the name cannot tell). 1: allowed; 0: not. */
int rsim_port_fd_ok(int fd);

#endif
