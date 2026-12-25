// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 André Valentin <avalentin@marcant.net>
// wwand-rsim — a SIM card in a reader on the router, used by the modem as if
// it sat in the modem's own slot. A wwand plugin (plugins.uc: installed at
// /usr/share/ucode/wwand/plugins/rsim.uc).
//
// The modem side is the QMI UIM Remote service (UIMRMT, 0x32): the modem hands
// every card command to its client and takes the answer back. The card side is
// rsim-card, a small helper that owns the reader (Phoenix/Smartmouse serial or
// PC/SC) and speaks one JSON object per line on stdin/stdout. The helper is a
// separate process because a card exchange blocks for up to seconds and the
// daemon is single-threaded. docs/plan.md has the whole design.
//
// Exportless plain script: require() returns the plugin object wwand expects
// (name, options, create), plus the pure pieces the tests reach.

'use strict';

import * as uloop from 'uloop';
import * as fs from 'fs';
import * as libuci from 'uci';

// The card-side helper. It is its own package (rsim-card) so that a SIM host
// — another router with the reader — can install it without wwand; there it
// sits in /usr/bin, where an SSH reader's `rsim-card` is found by name. The
// old place inside wwand-rsim is still looked at, for an installation from
// before the split. Looked up at every start, not once: an upgrade moves it
// under a running daemon, which keeps this module loaded.
const HELPER_PATHS = [ '/usr/bin/rsim-card', '/usr/lib/wwand/rsim-card' ];
const HELPER = HELPER_PATHS[0];

function helper_found()
{
	return filter(HELPER_PATHS, (p) => fs.access(p))[0] ?? HELPER_PATHS[0];
}

// A reader on another machine: `ssh:<user>@<host>:<reader>`. The helper runs
// there and its lines travel over SSH, so nothing but the command line
// changes (docs/plan.md §3.3). The router's key lives here; `wwandctl rsim
// ssh-key` creates it.
const SSH_KEY_DIR = '/etc/wwand/rsim';
// rspro: a card in an osmo-remsim SIM bank; the helper is the remsim client
// and reaches the server itself, so it is never run over SSH
const LOCAL_READER = /^((phoenix|pcsc|at|bt):.|wbsm:)/;
const RSPRO_READER = /^rspro:(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+)(:[0-9]{1,5})?(\/[0-9]{1,5}:[0-9]{1,5})?$/;

// the numbers too, as rsim-card checks them: a port 1..65535, an id or a
// slot 0..65535 — a value it refuses would fail every start of the reader
function port_ok(v)
{
	return match(v ?? '', /^[0-9]{1,5}$/) && +v >= 1 && +v <= 65535;
}

function rspro_ok(r)
{
	let m = match(r ?? '', RSPRO_READER);

	if (!m)
		return false;
	if (m[2] && !port_ok(substr(m[2], 1)))
		return false;

	return !m[3] || length(filter(split(substr(m[3], 1), ':'), (x) => +x > 65535)) == 0;
}

// <client id>[:<slot>]
function rspro_client_ok(v)
{
	return !!match(v ?? '', /^[0-9]{1,5}(:[0-9]{1,5})?$/) && length(filter(split(v, ':'), (x) => +x > 65535)) == 0;
}

// Who a SIM bank sees: the remsim-server (host, port) and the client slot
// we announce there (--rspro-client, rsim-card's default 0:0, a bare id
// meaning slot 0 — main.c 'I'). Two modems announcing the same one would
// each be the other to the server: its mapping for that client goes to
// whichever connected last, and the bankd hands the card to both. So that is
// what two modems must not share, whatever the reader sections are called.
// null for any other reader.
function rspro_claim(cfg)
{
	let m = match(cfg?.local_reader ?? '', RSPRO_READER);

	if (!m)
		return null;

	let c = split(cfg.rspro_client ?? '0:0', ':');

	return sprintf('rspro:%s:%d#%d:%d', lc(m[1]), m[2] ? +substr(m[2], 1) : 9998, +c[0], +(c[1] ?? 0));
}

// wwand-rsim-provider's module: installed or not, for the status (whether
// another router can be served)
const PROVIDER_PATH = '/usr/share/ucode/wwand/ctl/rsim_provider.uc';
// a modem's card on another wwand router: `wwand:<modem>` or
// `wwand:iccid:<ICCID>` — only over SSH (here it is `modem:<name>`)
const WWAND_READER = /^wwand:([A-Za-z0-9_]+|iccid:[0-9A-Fa-f]{18,20})$/;

// 'ssh:user@host:reader' -> { dest, reader }, or null
function ssh_split(r)
{
	let m = match(r, /^ssh:([A-Za-z0-9._-]+@[A-Za-z0-9._-]+):((phoenix|pcsc|wbsm|at|bt|wwand):.*)$/);

	return (m && (match(m[2], LOCAL_READER) || match(m[2], WWAND_READER))) ? { dest: m[1], reader: m[2] } : null;
}

// one word for the remote shell, whatever it contains (a PC/SC reader name
// has spaces)
function shq(s)
{
	return "'" + replace(s, /'/g, "'\\''") + "'";
}

// which ssh this box has: OpenWrt's /usr/bin/ssh is usually dropbear's
// dbclient, whose options differ from OpenSSH's (no -o; -y instead of
// StrictHostKeyChecking, -K for keepalives)
function ssh_flavor()
{
	let l = fs.readlink('/usr/bin/ssh');

	if ((l && index(l, 'dbclient') >= 0) || (l && index(l, 'dropbear') >= 0))
		return 'dropbear';

	return fs.access('/usr/bin/ssh') ? 'openssh' : (fs.access('/usr/bin/dbclient') ? 'dropbear' : null);
}

// QMI UIM Remote, IDL 1.x. Message and TLV ids are interface facts, checked
// against the one public client implementation that runs on real modems
// (SIMComHub softsim, src/qmi_remotesim.c) and against the service's IDL
// tables; they must be re-verified on the wire on the first hardware run
// (docs/plan.md §8). Enumerations are 4 bytes on the wire, except the APDU
// status, which is QMI's 2-byte result type.
const UIMRMT = {
	service: 0x32,
	messages: {
		RESET: { id: 0x0020, req: {}, resp: {} },
		EVENT: { id: 0x0021, req: {
			info:        { t: 0x01, f: { event: 'u32', slot: 'u32' } },
			atr:         { t: 0x10, f: { n: 'u8', of: 'u8' } },
			wakeup:      { t: 0x11, f: 'u8' },
			error_cause: { t: 0x12, f: 'u32' },
		}, resp: {} },
		APDU: { id: 0x0022, req: {
			status:   { t: 0x01, f: 'u16' },
			slot:     { t: 0x02, f: 'u32' },
			apdu_id:  { t: 0x03, f: 'u32' },
			info:     { t: 0x10, f: { total: 'u32', offset: 'u32' } },
			response: { t: 0x11, f: { n: 'u16', of: 'u8' } },
		}, resp: {} },
		// the indication shares 0x0022 with the request; client.uc keys
		// indications by message, so it needs its own entry
		APDU_IND: { id: 0x0022, ind: {
			slot:    { t: 0x01, f: 'u32' },
			apdu_id: { t: 0x02, f: 'u32' },
			command: { t: 0x03, f: { n: 'u16', of: 'u8' } },
		} },
		CONNECT_IND:         { id: 0x0023, ind: { slot: { t: 0x01, f: 'u32' } } },
		DISCONNECT_IND:      { id: 0x0024, ind: { slot: { t: 0x01, f: 'u32' } } },
		CARD_POWER_UP_IND:   { id: 0x0025, ind: { slot: { t: 0x01, f: 'u32' },
		                                          timeout: { t: 0x10, f: 'u32' },
		                                          voltage: { t: 0x11, f: 'u32' } } },
		CARD_POWER_DOWN_IND: { id: 0x0026, ind: { slot: { t: 0x01, f: 'u32' },
		                                          mode: { t: 0x10, f: 'u32' } } },
		CARD_RESET_IND:      { id: 0x0027, ind: { slot: { t: 0x01, f: 'u32' } } },
	},
};

// The UIM service describing itself, for `wwandctl rsim probe`: which of its
// messages this firmware has, and which TLVs each takes. GET_SUPPORTED_MSGS
// answers a bitmask, bit n = message id n (libqmi 1.38.0
// qmi-service-uim.json "Get Supported Messages", TLV 0x10, u16 length).
// GET_SUPPORTED_FIELDS is not in libqmi; its answer is kept raw (bytes per
// TLV) and read on the hardware.
const UIM_PROBE = {
	service: 0x0B,
	messages: {
		GET_SUPPORTED_MSGS:   { id: 0x001E, req: {}, resp: { list: { t: 0x10, f: { n: 'u16', of: 'u8' } } } },
		GET_SUPPORTED_FIELDS: { id: 0x001F, req: { msg: { t: 0x01, f: 'u16' } },
		                        resp: { req_f: { t: 0x10, f: 'bytes' }, resp_f: { t: 0x11, f: 'bytes' },
		                                ind_f: { t: 0x12, f: 'bytes' } } },
	},
};

// A modem lending its own card: the SIM Access Profile server side of the
// UIM service. Layout from Qualcomm's Gobi API (BSD-3, shipped in the libqmi
// 1.38.0 tarball, gobi-api/GobiAPI_2013-07-31-1347:
// GobiConnectionMgmtAPIStructs.h ~24450, Enums.h, GobiConnectionMgmtAPI.h
// :13173/:13202) — libqmi itself implements none of it. Every enum is ONE
// byte there (`: UINT8`), unlike UIM Remote's 4-byte IDL enums.
const UIM_SAP = {
	service: 0x0B,
	messages: {
		SAP_CONNECTION: { id: 0x003C, req: {
			conn: { t: 0x01, f: { op: 'u8', slot: 'u8' } },   // 0 disconnect, 1 connect, 2 status
			mode: { t: 0x10, f: 'u8' },                       // 0 immediate, 1 graceful
			igr:  { t: 0x11, f: 'u8' },                       // intermediate GET RESPONSE
			cond: { t: 0x12, f: 'u8' },                       // 3 = allow always
		}, resp: { state: { t: 0x10, f: 'u8' } } },
		SAP_REQUEST: { id: 0x003D, req: {
			req:  { t: 0x01, f: { op: 'u8', slot: 'u8' } },   // 0 ATR, 1 APDU, 2 off, 3 on, 4 reset, 5 reader status
			apdu: { t: 0x10, f: { n: 'u16', of: 'u8' } },
		}, resp: {
			atr:    { t: 0x10, f: { n: 'u8', of: 'u8' } },
			rapdu:  { t: 0x11, f: { n: 'u16', of: 'u8' } },
			reader: { t: 0x12, f: { n: 'u8', of: 'u8' } },
		} },
		SAP_CONNECTION_IND: { id: 0x003E, ind: { st: { t: 0x10, f: { state: 'u8', slot: 'u8' } } } },
		REGISTER_EVENTS: { id: 0x002E, req: { mask: { t: 0x01, f: 'u32' } }, resp: {} },
	},
};
// For the APDU donor mode: the card's ATR and plain APDUs through the donor's
// UIM service. GET_ATR 0x0041 from the Gobi API (Structs.h:17082-17095:
// request TLV 0x01 slot, response TLV 0x10 u8-length ATR); SEND_APDU 0x003B as
// wwand's own codec/schema/uim.uc has it (libqmi 1.38: u16-prefixed APDUs).
const UIM_APDU = {
	service: 0x0B,
	messages: {
		GET_ATR:   { id: 0x0041, req: { slot: { t: 0x01, f: 'u8' } }, resp: { atr: { t: 0x10, f: { n: 'u8', of: 'u8' } } } },
		SEND_APDU: { id: 0x003B, req: { slot: { t: 0x01, f: 'u8' }, apdu: { t: 0x02, f: { n: 'u16', of: 'u8' } } },
		             resp: { response: { t: 0x10, f: { n: 'u16', of: 'u8' } },
		                     long_response: { t: 0x11, f: { total_length: 'u16', token: 'u32' } } } },
	},
};

const SAP_STATES = [ 'not enabled', 'connecting', 'connected', 'connection error', 'disconnecting', 'disconnected' ];

// AT+CSIM (3GPP TS 27.007 §8.17): `AT+CSIM=<length>,"<command>"` with the
// length in hex CHARACTERS, answered `+CSIM: <length>,"<response>"`. The
// generic path to a donor's card when it has no QMI UIM (NCM, MBIM without
// passthrough) or refuses SEND_APDU.
function csim_cmd(apdu_hex)
{
	return sprintf('AT+CSIM=%d,"%s"', length(apdu_hex), apdu_hex);
}

function csim_answer(lines)
{
	for (let l in (lines ?? [])) {
		let m = match(l, /^\+CSIM:\s*(\d+)\s*,\s*"?([0-9A-Fa-f]*)"?\s*$/);

		if (m && length(m[2]) == +m[1])
			return uc(m[2]);
	}

	return null;
}

// Over plain AT there is no standard way to read the ATR. The target modem
// needs one to know the card speaks T=0; TS 3B (direct convention) with T0 00
// (no interface bytes, no historical bytes) says exactly that and nothing
// else (ISO/IEC 7816-3:2006 §8.2).
const ATR_T0_MINIMAL = '3B00';

// bit n set in a byte array -> [ n, ... ]
function bits_of(bytes)
{
	let out = [];

	for (let i = 0; i < length(bytes ?? []); i++)
		for (let b = 0; b < 8; b++)
			if (bytes[i] & (1 << b))
				push(out, i * 8 + b);

	return out;
}

const EV_CONN_UNAVAILABLE = 0, EV_CONN_AVAILABLE = 1, EV_CARD_INSERTED = 2,
      EV_CARD_REMOVED = 3, EV_CARD_ERROR = 4, EV_CARD_RESET = 5;
const ERR_UNKNOWN = 0, ERR_NO_LINK = 1, ERR_TIMEOUT = 2;

// Power-ups the modem may ask for, without one APDU between them, before the
// card is offered anew the other way (offer_inserted). A modem that takes the
// card sends its first APDU right after the first card-reset; one that
// rejects it asks again within ~150 ms and gives up after five or six
// (EG06-E, 2026-12-23), so three is past any retry a working modem makes
// and still before that one stops asking.
const LOOP_POWER_UPS = 3;

// the largest response segment the IDL accepts; a T=0 response (256 + SW) is
// always one, the segmenting is there for correctness, not for practice
const SEG_MAX = 1024;

// after a failed bring-up; doubles up to the cap
const BACKOFF_MIN = 10, BACKOFF_MAX = 300;

// a helper answer that does not come: power-up includes the reset retries of
// a Phoenix reader, a TPDU the card's work waiting time
const HELPER_TIMEOUT_MS = 15000;

// A phone's SIM over Bluetooth (bt:): the helper looks up the SAP channel,
// connects and waits for the phone to grant SIM access — which may ask its
// user — before the first power-up can be answered. A card on another wwand
// router (wwand:) likewise: SSH, then that router's SIM Access link and the
// park of its radio. A SIM bank (rspro:) too: the mapping over REST, the
// remsim-server's answer, then the bankd and its ATR. And another modem's AT
// port (at:): its open deregisters that modem from the network (AT+COPS=2,
// the network's detach) before its radio goes off.
const BT_FIRST_TIMEOUT_MS = 60000;

// A card lent to another router (`wwandctl rsim proxy`, run here over SSH):
// a proxy killed hard cannot say goodbye, so its process is watched and the
// card goes home when it is gone. An ended lend stays readable (a late call
// hears why) this long.
const LEND_KEEP_S = 60;

// Lending a card over the SIM Access Profile is a service of Qualcomm's UIM,
// behind an EFS item that denies it until set (HW-observed on the RG650E,
// 2026-09-26: SAP_CONNECTION -> ACCESS_DENIED while the item is absent). It is
// read at modem boot, so it belongs in the AT init sequence as a SETTING
// (written only when it differs, then one modem reset — atcmd run_sequence).
// Only the vendor's AT command reaches EFS; Quectel's is known. Another
// Qualcomm vendor gets nothing rather than a failing command on every start.
const EFS_SAP = '/nv/item_files/modem/qmi/uim/sap_security_restrictions';
const SAP_EFS_WRITERS = [
	{ manufacturer: /quectel/i,
	  step: { check: sprintf('AT+QNVFR="%s"', EFS_SAP), want: '^\\+QNVFR: *"?00"?[[:space:]]*$',
	          set: sprintf('AT+QNVFW="%s",00', EFS_SAP), reset: true,
	          note: 'SIM Access lending allowed (EFS sap_security_restrictions = 00)' } },
];

// The modem states in which its QMI services are up (modem.uc, the init
// chain after INIT_SERVICES), so a UIM Remote client can be had.
const READY_FOR_REMOTE = [ 'SIM_UNLOCK', 'SIM_BLOCKED', 'SET_OPMODE', 'REGISTERING', 'CONFIGURE_NET', 'READY' ];

// A command's own answer may take long: an eUICC works through a profile
// download or deletion in single STORE DATA commands that take seconds each,
// with the card's NULL procedure bytes keeping the line open meanwhile
// (ISO/IEC 7816-3:2006 §10.3.3), and a remote reader adds the SSH round trip.
// Giving up early restarts the reader in the middle of such an operation.
const TPDU_TIMEOUT_MS = 30000;

// READ/UPDATE BINARY with an SFI in P1 (b8 set), READ/UPDATE RECORD with
// one in P2 (b8-b4 not zero) — ETSI TS 102 221 §11.1.3, 11.1.5-11.1.6
function sfi_access(apdu)
{
	let ins = apdu?.[1], p1 = apdu?.[2], p2 = apdu?.[3];

	if (ins == 0xB0 || ins == 0xD6)
		return !!(p1 & 0x80);
	if (ins == 0xB2 || ins == 0xDC)
		return (p2 >> 3) != 0;

	return false;
}

function hexs(a)
{
	let s = '';

	for (let b in (a ?? []))
		s += sprintf('%02X', b);

	return s;
}

function bytes(h)
{
	let out = [];

	if (type(h) != 'string' || length(h) % 2 || match(h, /[^0-9A-Fa-f]/))
		return null;

	for (let i = 0; i < length(h); i += 2)
		push(out, hex(substr(h, i, 2)));

	return out;
}

// The typed plugin options. `reader` is `phoenix:/dev/ttyUSB0`, `wbsm:`
// (WB Electronics Smartmouse USB, optionally `wbsm:<USB serial>`: the helper
// sets its clock and mode and finds its tty) or `pcsc:<name or index>`; null
// means the modem has no remote card.
// A named SIM reader (`config wwand_simreader '<name>'` in /etc/config/
// network) as the plugin options a modem would carry, so a modem can say
// `option rsim '<name>'` instead of spelling the reader out — and the reader
// is defined once, however often it is moved between modems.
//   type    wbsm | phoenix | pcsc | at | bt | modem | wwand | rspro
//   device  tty (phoenix, at), reader name/index (pcsc), USB serial (wbsm),
//           the phone's Bluetooth address (bt), the modem or iccid:<ICCID>
//           on the other router (wwand), the remsim-server[:port] (rspro)
//   bank    (rspro) <bank>:<slot>: the helper maps that slot to us while
//           it runs; unset: whatever the server's operator mapped to client
//   client  (rspro) our <client id>[:<slot>] at the server, default 0:0
//   host    user@host: the reader is on that machine, reached over SSH
//   donor   (type modem) the modem that lends its card; donor_mode sap|apdu
//           (unset: SIM Access, APDU over AT+CSIM on a donor without QMI UIM)
// Returns the options, or { error } for a section that cannot work.
function reader_options(r)
{
	if (type(r) != 'object')
		return { error: 'not defined' };

	// absent means the default the LuCI page offers (Smartmouse USB): a
	// ListValue left at its default is not written
	let t = r.type ?? 'wbsm';
	let spec;

	if (t == 'modem') {
		if (!r.donor)
			return { error: 'type modem needs `option donor`' };

		spec = 'modem:' + r.donor;
	}
	else if (t == 'wwand') {
		// a modem's card on another wwand router: by modem name there, or by
		// the card's ICCID (stable when the card moves between its modems)
		if (!length(r.host ?? ''))
			return { error: 'a SIM on another wwand router needs `option host` (user@host)' };
		if (!match('wwand:' + (r.device ?? ''), WWAND_READER))
			return { error: 'a SIM on another wwand router needs `option device` (its modem there, or iccid:<ICCID>)' };

		spec = sprintf('ssh:%s:wwand:%s', r.host, r.device);
	}
	else if (t == 'rspro') {
		// a card in an osmo-remsim SIM bank, the server reached directly
		spec = 'rspro:' + (r.device ?? '') + (length(r.bank ?? '') ? '/' + r.bank : '');

		if (!length(r.device ?? '') || !rspro_ok(spec))
			return { error: 'a SIM bank needs `option device` (the remsim-server, host[:port]) and optionally `option bank` (<bank>:<slot>)' };
		if (length(r.host ?? ''))
			return { error: 'a SIM bank is reached directly, not over SSH (`option host` is not for it)' };
	}
	else if (t == 'wbsm' || t == 'pcsc' || t == 'phoenix' || t == 'at' || t == 'bt') {
		if (t == 'phoenix' && !length(r.device ?? ''))
			return { error: 'a Phoenix reader needs `option device` (its serial port)' };

		// a modem that is not wwand's (on a SIM host, or here but not
		// managed): its card through its AT port
		if (t == 'at' && !length(r.device ?? ''))
			return { error: 'an AT modem needs `option device` (its AT port, e.g. /dev/ttyUSB2)' };

		// a paired phone's SIM over the Bluetooth SIM Access Profile
		if (t == 'bt' && !match(r.device ?? '', /^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$/))
			return { error: 'a phone needs `option device` (its Bluetooth address, AA:BB:CC:DD:EE:FF)' };

		spec = t + ':' + ((t == 'pcsc' && !length(r.device ?? '')) ? '0' : (r.device ?? ''));

		if (length(r.host ?? ''))
			spec = sprintf('ssh:%s:%s', r.host, spec);
	}
	else
		return { error: sprintf('unknown type %s', t ?? '(none)') };

	return {
		rsim_reader: spec,
		rsim_clock: r.clock, rsim_mode: r.mode, rsim_reset: r.reset, rsim_detect: r.detect,
		rsim_at_radio: r.radio, rsim_at_baud: r.baud,
		rsim_bt_channel: r.channel, rsim_bt_security: r.security, rsim_bt_apdu: r.apdu,
		rsim_rspro_client: r.client, rsim_rspro_rest_port: r.rest_port,
		rsim_ssh_port: r.port, rsim_ssh_key: r.key, rsim_ssh_helper: r.helper,
		rsim_donor_mode: r.donor_mode, rsim_donor_slot: r.donor_slot,
		rsim_donor_cond: r.donor_cond, rsim_donor_apdu: r.donor_apdu,
	};
}

// What a modem with a remote SIM assigned runs on while that SIM is not
// connected (option rsim_fallback on its wwand_modem):
//   off    nothing — its radio is held off (the default: one card, the one
//          configured; a modem that silently dials on its own card instead
//          bills the wrong subscription and hides a broken remote SIM)
//   local  the card in its own slot. For a remote SIM reached OVER this
//          modem's own connection — a SIM bank (rspro:), a reader or
//          another router over SSH (ssh:, wwand:) with this modem as the
//          only WAN: held off, the modem could never reach its remote SIM
//          again, and the router would be locked out for good.
// -> { mode, bad } — bad: the value given when it is none of these (taken
// as off, the safe side, and warned about).
function fallback_of(ext)
{
	let v = ext?.rsim_fallback;

	if (v == null || v == '' || v == 'off')
		return { mode: 'off', bad: null };
	if (v == 'local')
		return { mode: 'local', bad: null };

	return { mode: 'off', bad: sprintf('%s', v) };
}

// How a sponsor lends: 'sap' or 'apdu' as configured, 'auto' when nothing
// is — SIM Access, or APDU over AT+CSIM on a donor without QMI UIM (an NCM
// modem), which has no SIM Access to offer
function donor_mode(v)
{
	return (index([ 'sap', 'apdu' ], v) >= 0) ? v : 'auto';
}

// what a lend does now: its card knows once an 'auto' one settled
function lend_mode(card, configured)
{
	return card?.mode?.() ?? configured;
}

function cfg_of(ext)
{
	let r = ext?.rsim_reader;

	if (type(r) != 'string')
		return null;

	let remote = null;
	let donor = null;
	let proxy = false;

	if (substr(r, 0, 6) == 'modem:') {
		donor = substr(r, 6);

		if (!match(donor, /^[A-Za-z0-9_]+$/))
			return null;
	}
	else if (substr(r, 0, 4) == 'ssh:') {
		remote = ssh_split(r);

		if (!remote)
			return null;

		// a modem's card on ANOTHER wwand router, lent by its wwand-rsim
		proxy = (substr(remote.reader, 0, 6) == 'wwand:');
	}
	else if (!match(r, LOCAL_READER) && !rspro_ok(r))
		return null;

	let slot = +(ext.rsim_slot ?? 1);

	return {
		reader: r,
		local_reader: remote?.reader ?? r,
		ssh: remote ? {
			dest: remote.dest,
			port: ext.rsim_ssh_port ?? null,
			key: ext.rsim_ssh_key ?? null,
			helper: ext.rsim_ssh_helper ?? 'rsim-card',
		} : null,
		// 1..3: the service decodes anything else to "not applicable", and
		// its event handler serves only real slots
		slot: (slot >= 1 && slot <= 3) ? slot : 1,
		clock: ext.rsim_clock ?? null,
		reset: ext.rsim_reset ?? null,
		detect: ext.rsim_detect ?? null,
		mode: ext.rsim_mode ?? null,
		at_radio: (index([ 'off', 'keep' ], ext.rsim_at_radio) >= 0) ? ext.rsim_at_radio : null,
		at_baud: (+ext.rsim_at_baud > 0) ? +ext.rsim_at_baud : null,
		bt_channel: (+ext.rsim_bt_channel >= 1 && +ext.rsim_bt_channel <= 30) ? +ext.rsim_bt_channel : null,
		bt_security: (ext.rsim_bt_security == 'high') ? 'high' : null,
		bt_apdu: (ext.rsim_bt_apdu == '7816') ? '7816' : null,
		rspro_client: rspro_client_ok(ext.rsim_rspro_client) ? ext.rsim_rspro_client : null,
		rspro_rest_port: port_ok(ext.rsim_rspro_rest_port) ? +ext.rsim_rspro_rest_port : null,
		// a modem's card on another wwand router: lent the way a donor here
		// lends it (the same options), by `wwandctl rsim proxy` over there
		proxy: proxy ? {
			mode: donor_mode(ext.rsim_donor_mode),
			slot: (+ext.rsim_donor_slot >= 1 && +ext.rsim_donor_slot <= 5) ? +ext.rsim_donor_slot : null,
			cond: ext.rsim_donor_cond ?? null,
			apdu: (index([ 'qmi', 'at' ], ext.rsim_donor_apdu) >= 0) ? ext.rsim_donor_apdu : null,
		} : null,
		// another wwand modem lending its card (docs/plan.md §3.5)
		donor: donor ? {
			ref: donor,
			mode: donor_mode(ext.rsim_donor_mode),
			// the PHYSICAL slot, as the slot list numbers it; null: the one the
			// donor runs on. donor_card maps it to the logical slot QMI takes.
			slot: (+ext.rsim_donor_slot >= 1 && +ext.rsim_donor_slot <= 5) ? +ext.rsim_donor_slot : null,
			cond: ext.rsim_donor_cond ?? null,
			apdu: (index([ 'qmi', 'at' ], ext.rsim_donor_apdu) >= 0) ? ext.rsim_donor_apdu : 'auto',
		} : null,
	};
}

// the helper's argv for a configuration; `sys` (tests) overrides the ssh
// flavour and which key files exist
function helper_argv(cfg, path, sys)
{
	let reader = cfg.local_reader ?? cfg.reader;
	let argv = [ cfg.ssh ? (cfg.ssh.helper ?? 'rsim-card') : (path ?? HELPER), reader ];

	// the other router's wwand lends the card: its proxy speaks the helper's
	// protocol, so only the command differs
	if (cfg.proxy) {
		// no --mode: the proxy there decides (an older one: SIM Access)
		argv = [ 'wwandctl', 'rsim', 'proxy', substr(reader, 6) ];

		if (cfg.proxy.mode != 'auto')
			push(argv, '--mode', cfg.proxy.mode);

		if (cfg.proxy.slot != null)
			push(argv, '--slot', sprintf('%d', cfg.proxy.slot));
		if (cfg.proxy.apdu != null)
			push(argv, '--apdu', cfg.proxy.apdu);
		if (cfg.proxy.cond != null)
			push(argv, '--cond', cfg.proxy.cond);
	}

	let wbsm = (substr(reader, 0, 5) == 'wbsm:');

	if (wbsm || substr(reader, 0, 8) == 'phoenix:') {
		if (cfg.clock != null)
			push(argv, '--clock', sprintf('%d', +cfg.clock));
		if (cfg.reset != null)
			push(argv, '--reset', cfg.reset);
		if (cfg.detect != null)
			push(argv, '--detect', cfg.detect);
	}

	if (wbsm && cfg.mode != null)
		push(argv, '--wbsm-mode', cfg.mode);

	// another modem's card over its AT port: the helper switches that
	// modem's radio off unless told to keep it (one card, one registration)
	if (substr(reader, 0, 3) == 'at:') {
		if (cfg.at_radio != null)
			push(argv, '--at-radio', cfg.at_radio);
		if (cfg.at_baud != null)
			push(argv, '--at-baud', sprintf('%d', +cfg.at_baud));
	}

	// a phone over Bluetooth SAP: the helper finds its channel over SDP
	// unless told
	if (substr(reader, 0, 3) == 'bt:') {
		if (cfg.bt_channel != null)
			push(argv, '--bt-channel', sprintf('%d', +cfg.bt_channel));
		if (cfg.bt_security != null)
			push(argv, '--bt-security', cfg.bt_security);
		if (cfg.bt_apdu != null)
			push(argv, '--bt-apdu', cfg.bt_apdu);
	}

	// a SIM bank: who we are at the remsim-server, and its REST port for
	// the mapping the helper makes when the spec names a bank slot
	if (substr(reader, 0, 6) == 'rspro:') {
		if (cfg.rspro_client != null)
			push(argv, '--rspro-client', cfg.rspro_client);
		if (cfg.rspro_rest_port != null)
			push(argv, '--rspro-rest-port', sprintf('%d', cfg.rspro_rest_port));
	}

	if (!cfg.ssh)
		return argv;

	let flavor = sys?.flavor ?? ssh_flavor();
	let exists = sys?.exists ?? ((p) => fs.access(p));
	let key = cfg.ssh.key ?? sprintf('%s/%s', SSH_KEY_DIR, (flavor == 'dropbear') ? 'id_dropbear' : 'id_ed25519');
	let cmd = join(' ', map(argv, shq));

	// -T: no terminal, the lines must pass unchanged. Host keys are
	// accepted on first use and checked after that. Keepalives, so a dead
	// link ends the session (a helper exit to the plugin) instead of
	// leaving the modem waiting on a card that is gone.
	let ssh = (flavor == 'dropbear')
		? [ '/usr/bin/ssh', '-T', '-y', '-K', '15' ]
		: [ '/usr/bin/ssh', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=accept-new',
		    '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3' ];

	if (cfg.ssh.port != null)
		push(ssh, '-p', sprintf('%d', +cfg.ssh.port));

	if (cfg.ssh.key != null || exists(key))
		push(ssh, '-i', key);

	push(ssh, cfg.ssh.dest, cmd);

	return ssh;
}

// Split a card response into APDU requests' segment fields.
function segments(resp)
{
	let out = [];
	let total = length(resp);

	for (let off = 0; off < total || (!total && !length(out)); off += SEG_MAX) {
		push(out, { info: { total: total, offset: off },
		            response: slice(resp, off, off + SEG_MAX) });

		if (!total)
			break;
	}

	return out;
}

// The production helper channel: rsim-card spawned with pipes (wwand_io
// spawn, the same primitive esim_bridge uses for lpac), stdout read line by
// line from uloop. open(argv, on_line, on_exit) -> { write(line), close() }.
function spawn_helper(argv, on_line, on_exit)
{
	let io = require('wwand_io');
	let h = io.spawn(argv);

	if (!h)
		return null;

	let buf = '', uh = null, wq = '', wtimer = null, gone = false;

	let finish = () => {
		if (gone)
			return;

		gone = true;
		wtimer?.cancel();
		uh?.delete();
		h.close();
		on_exit();
	};

	let pump;
	pump = () => {
		wtimer = null;

		while (length(wq)) {
			let n = h.write(wq);

			if (n === false)
				return finish();

			if (n === null || n === 0)
				return (wtimer = uloop.timer(20, pump));

			wq = substr(wq, n);
		}
	};

	uh = uloop.handle(h.fileno(), () => {
		for (;;) {
			let chunk = h.read();

			if (chunk === false)
				return finish();

			if (chunk == null || chunk === '')
				break;

			buf += chunk;
		}

		let i;

		while ((i = index(buf, '\n')) >= 0) {
			let line = substr(buf, 0, i);

			buf = substr(buf, i + 1);

			if (length(line))
				on_line(line);
		}
	}, uloop.ULOOP_READ);

	return {
		write: (line) => {
			if (gone)
				return;

			wq += line;

			if (!wtimer)
				pump();
		},
		// EOF on its stdin makes rsim-card power the card down and exit; the
		// kill is for one that does not
		close: () => {
			if (gone)
				return;

			let hh = h;

			uh?.delete();
			uh = null;
			gone = true;
			wtimer?.cancel();
			uloop.timer(2000, () => { hh.kill(); hh.close(); });
		},
	};
}

// One JSON request at a time to the helper, answers matched in order; lines
// with "event" are the helper's own news (card removed/inserted).
// The card of ANOTHER wwand modem on this router, as the same card channel
// the helper gives: call({op}, cb(err, msg)) with power_up / reset /
// power_down / tpdu, and close(). Two ways to borrow it (docs/plan.md §3.5):
//
// - 'sap': the donor's UIM service lends its card through the SIM Access
//   Profile server (SAP_CONNECTION connect, then SAP_REQUEST for ATR, APDU,
//   power and reset). The donor stops using the card itself for as long as
//   the link stands — its own connection goes down, which is the point:
//   one card must not be registered by two modems.
// - 'apdu': the card stays with the donor, which must have its radio off;
//   APDUs go through its UIM SEND_APDU on the basic channel, the ATR is the
//   one it reports, and power/reset cannot really be done — they answer
//   with that ATR. A fallback for firmware without SAP.
//
// Requests are served one at a time, in order, like the helper does.
// Donors whose SIM Access takes the card away and never answers the connect
// (the release() comment below): by default they lend in APDU mode. A model
// known for it, and any donor whose connect timed out once (deps.sap_wedged,
// one per plugin instance: until the daemon restarts — the modem needs a
// reset after it anyway).
const SAP_WEDGES = /^E392/;

function donor_card(deps, donor, dcfg, on_event, on_exit, log)
{
	let sap = (dcfg.mode != 'apdu');
	// SIM Access asked for only by default: a donor without it lends in
	// APDU mode instead
	let mode_auto = (index([ 'sap', 'apdu' ], dcfg.mode) < 0);

	if (sap && mode_auto) {
		let model = deps.modem_of?.(donor)?.modem?.info?.model ?? '';

		if (deps.sap_wedged?.[donor] || match(model, SAP_WEDGES)) {
			log('notice', sprintf('rsim: %s (%s) %s — lending in APDU mode', donor, length(model) ? model : '?',
				deps.sap_wedged?.[donor] ? 'did not answer a SIM Access connect before' : 'hangs on a SIM Access connect'));
			sap = false;
		}
	}
	// the physical slot asked for (null: the active one), and the LOGICAL
	// slot every QMI UIM request takes, resolved from the slot list first
	let phys = dcfg.slot;
	let slot = null;
	// the APDU path: QMI UIM SEND_APDU, or AT+CSIM; 'auto' starts with QMI
	// and moves to AT when the donor has no UIM client or refuses the command
	let via = (dcfg.apdu == 'at') ? 'at' : 'qmi';
	// the instructions its UIM would not pass on, noted once each
	let refused_ins = {};
	let at_only = (dcfg.apdu == 'at');
	let c = null, dead = false, ready = false, busy = false, atr = null;
	let queue = [];
	let poll = null;
	// APDU mode: the logical channels the borrower opened on the donor's card
	// and has not closed (number -> true), and an open answered 61xx whose
	// channel number the GET RESPONSE that follows carries. See close_channels.
	let channels = {};
	let open_pending = false;
	// declared here, assigned after serve: serve's reset path names it, and a
	// closure only sees a `let` declared before it
	let close_channels;
	// The hand-back waits for the request in flight: its answer may still
	// record a channel (an open on its way), and the closes must not share
	// the client with it — next() runs this instead of the queue once idle.
	// APDU mode only: over SIM Access the donor gets its card back at once.
	let on_idle = null;
	let when_idle = (then) => { if (busy && !sap) on_idle = then; else then(); };

	let reply = (r, err, msg) => r.cb(err, msg);

	let fail_all = (why) => {
		let q = queue;

		queue = [];
		for (let r in q)
			reply(r, { error: why }, null);
	};

	// set once a SAP connect has been SENT: from then on the donor may have
	// handed its card over whether or not it said so
	let connect_sent = false;
	// we parked the sponsor's radio, and wake it at the end
	let parked = false;
	// set while the SAP disconnect is on its way (busy() on daemon exit)
	let releasing = false;
	// up() is entered once: over SIM Access both the state indication and the
	// status poll can report the link up
	let upping = false;
	// the SAP connect is asked a second time once, after a busy refusal
	let retried_busy = false;
	let without_cond = false;

	// The SPONSOR's side of a card change. Over SIM Access it hands its card
	// over and gets it back: both times it runs wwand's card-change process
	// (forget the identity and the per-SIM override, re-read the card when it
	// is back) — the same one the target runs. In APDU mode the card never
	// leaves it; instead its radio has to be off while another modem uses
	// the card, or two modems register with one IMSI.
	let sponsor_back = () => {
		if (sap && connect_sent)
			deps.sim_changed?.(donor, 'card back from SIM Access');

		if (parked) {
			parked = false;
			deps.modem_radio?.(donor, true, (e) =>
				e ? log('warn', sprintf('rsim: waking the radio of %s failed: %J', donor, e)) : null);
		}
	};

	// Give the client back — and, if a SAP connect went out, end the link
	// first, on EVERY path. A connect that timed out may still have been
	// carried out: a Huawei E392 took its card away (it lost registration the
	// moment the connect arrived) and never answered; the client was then
	// released with the link still standing, the card stayed lent to nobody,
	// and every later retry piled another connect on top until the modem's
	// UIM and all its AT ports hung (HW-observed on 245, 2026-09-26; only a
	// modem reset cleared it). Releasing the CID does not end the link.
	// `graceful` for an orderly hand-back; immediate for a failure, where the
	// donor must get its card back now.
	let release = (graceful) => {
		poll?.cancel();
		poll = null;

		// no client — the AT path, or none got — but a parked radio all the
		// same: it is woken here too, or it stays off for good
		if (!c)
			return sponsor_back();

		let cl = c;

		c = null;

		if (!sap || !connect_sent) {
			deps.qmi_release(donor, cl);
			return sponsor_back();
		}

		releasing = true;
		cl.request('SAP_CONNECTION', { conn: { op: 0, slot: slot }, mode: graceful ? 1 : 0 }, () => {
			releasing = false;
			deps.qmi_release(donor, cl);
			sponsor_back();
		}, { no_recovery: true, timeout: 3000 });
	};

	// the session hears the reason first (and whether to hold off retrying),
	// before the waiting requests fail with it — otherwise a pending
	// power-up's generic "no card" would win the race to the status
	let finish = (why, hold) => {
		if (dead)
			return;

		dead = true;
		// APDU mode: the borrower's channels first, after the request in
		// flight (a restarted donor has no client left, which close_channels
		// skips); over SIM Access the card goes back at once
		if (sap)
			release(false);
		else {
			releasing = true;
			when_idle(() => close_channels(() => { releasing = false; release(false); }));
		}
		on_exit(why, hold);
		fail_all(why);
	};

	let hexb = (a) => hexs(a ?? []);
	let q_opts = { no_recovery: true, timeout: 10000 };

	// Only the card the donor RUNS ON can be lent. QMI UIM addresses logical
	// slots, and on a single-standby modem both physical slots map to logical
	// slot 1 with the inactive one switched off: HW-observed on the RG502Q
	// (NR7101, 242) and the RG650E (245), 2026-09-26 — SEND_APDU on slot 2 is
	// refused NOT_SUPPORTED (94), a logical channel "on slot 2" is opened on
	// the active card, and AT+QUIMSLOT only switches between the two. So a
	// modem cannot use one slot and lend the other; asking for an inactive
	// slot is refused with that, once, not retried.
	let resolve_slot = (then) => {
		if (!deps.sim_slots) {
			slot = phys ?? 1;
			return then();
		}

		deps.sim_slots(donor, (e, r) => {
			if (dead)
				return;

			let list = filter(r?.slots ?? [], (x) => !x.inferred);

			// no slot map (one slot, or a backend that cannot say): the
			// card the modem runs on, which is all a slot 1 can mean
			if (e || !length(list)) {
				if (phys != null && phys != 1)
					return finish(sprintf('%s does not report its SIM slots, so slot %d cannot be told from the card it runs on',
						donor, phys), true);

				slot = 1;
				return then();
			}

			let cur = filter(list, (x) => x.active)[0];
			let want = (phys != null) ? filter(list, (x) => x.physical == phys)[0] : cur;

			if (!want)
				return finish((phys != null) ? sprintf('%s has no SIM slot %d', donor, phys)
				                             : sprintf('%s reports no active SIM slot', donor), true);

			if (want.card == 'absent')
				return finish(sprintf('slot %d of %s holds no card', want.physical, donor), true);

			if (!want.active)
				return finish(sprintf('slot %d of %s is not active%s: an inactive slot is switched off and cannot be reached, so %s cannot use one card and lend the other. Lend the card it runs on, or switch it to slot %d first',
					want.physical, donor, cur ? sprintf(' (it runs on slot %d)', cur.physical) : '', donor, want.physical), true);

			slot = want.logical_slot ?? 1;
			phys = want.physical;
			then();
		});
	};

	// The donor as it was when the link began. Its restart ends what this
	// link rests on — the SAP link, the parked radio, the UIM client — and a
	// session that goes on regardless serves a card the donor is using again.
	let m0 = deps.modem_of?.(donor)?.modem;
	let gen0 = m0?._gen;
	let reparking = false;

	let check = () => {
		if (dead)
			return null;

		let m = deps.modem_of?.(donor)?.modem;

		if (!m || m !== m0 || m._gen != gen0 || (c && c.destroyed)) {
			let why = sprintf('the lending modem %s restarted', donor);

			finish(why);
			return why;
		}

		// woken by something that does not know the card is lent (a
		// settings change, the recovery ladder's opmode cycle): park again
		if (parked && !m.lowpower_parked && !reparking && deps.modem_radio) {
			reparking = true;
			log('notice', sprintf('rsim: the radio of %s came back on while its card is lent — parking it again', donor));
			deps.modem_radio(donor, false, (e) => {
				reparking = false;
				if (e)
					log('warn', sprintf('rsim: parking the radio of %s again failed: %J', donor, e));
			});
		}

		return null;
	};

	// Every SAP continuation checks `c`: an answer can arrive after finish()
	// has released the client, and a member call on null throws inside a
	// uloop callback — which ends the daemon, not just this session.
	let read_atr = (cb) => {
		if (sap && !c)
			return cb({ error: 'closed' }, null);

		if (sap)
			return c.request('SAP_REQUEST', { req: { op: 0, slot: slot } }, (e, d) =>
				cb(e ? { error: 'atr', detail: e } : null, e ? null : hexb(d.atr)), q_opts);

		if (!c)
			return cb(null, ATR_T0_MINIMAL);

		c.request('GET_ATR', { slot: slot }, (e, d) =>
			cb(null, (e || !length(d?.atr ?? [])) ? ATR_T0_MINIMAL : hexb(d.atr)), q_opts);
	};

	// Through the core's modem_at: the donor's AT channel whichever it is, a
	// tty or AT carried inside MBIM. A core without that dep: the modem's own
	// `at`, which is only there once wwand has opened a tty for it.
	let at_apdu = (hex, done) => {
		let answer = (e, res) => {
			let r = e ? null : csim_answer(res?.lines);

			(r == null || length(r) < 4)
				? done({ error: 'io', detail: e ?? 'no +CSIM answer' }, null)
				: done(null, { ok: true, data: r });
		};

		if (deps.modem_at)
			return deps.modem_at(donor, csim_cmd(hex), answer, 10000);

		let at = deps.modem_of?.(donor)?.modem?.at;

		if (!at)
			return done({ error: 'io', detail: 'the donor has no AT channel' }, null);

		at.send(csim_cmd(hex), answer, { timeout: 10000 });
	};

	// MANAGE CHANNEL (INS 70, ETSI TS 102 221 §11.1.17): P1 00 opens, P1 80
	// closes the channel in P2. An open with P2 00 lets the card pick the
	// number and returns it as the one data byte, or — on T=0 without Le —
	// answers 61 01 and hands it to the GET RESPONSE (INS C0) that follows.
	let track_channel = (apdu, resp) => {
		let n = length(resp ?? []);
		let sw1 = (n >= 2) ? resp[n - 2] : null, sw2 = (n >= 2) ? resp[n - 1] : null;
		let ok = (sw1 == 0x90 && sw2 == 0x00);
		let ins = apdu[1], p1 = apdu[2], p2 = apdu[3];

		if (open_pending && ins == 0xC0) {
			open_pending = false;
			if (ok && n == 3 && resp[0] > 0)
				channels[sprintf('%d', resp[0])] = true;
			return;
		}

		open_pending = false;

		if (ins != 0x70)
			return;

		if (p1 == 0x80) {
			if (ok)
				delete channels[sprintf('%d', p2)];
			return;
		}

		if (p1 != 0x00)
			return;

		if (p2 > 0 && (ok || sw1 == 0x61))
			channels[sprintf('%d', p2)] = true;
		else if (ok && n == 3 && resp[0] > 0)
			channels[sprintf('%d', resp[0])] = true;
		else if (sw1 == 0x61)
			open_pending = true;
	};

	let serve = (r, done) => {
		let op = r.req.op;

		if (op == 'status')
			return done(null, { ok: true, present: ready, powered: ready, backend: 'donor-' + (sap ? 'sap' : 'apdu'),
			                    reader: donor, atr: atr });

		if (op == 'power_up' || op == 'reset') {
			let after = (e) => read_atr((ae, a) => {
				if (ae || !length(a ?? ''))
					return done(ae ?? { error: 'no_card' }, null);
				atr = a;
				done(null, { ok: true, atr: a });
			});

			// a real reset closes every logical channel; the borrower counts
			// on that and opens new ones, so the ones it left go now
			if (!sap)
				return close_channels(() => after(null));

			if (!c)
				return done({ error: 'closed' }, null);

			// power on is refused for a card that is already on: harmless
			return c.request('SAP_REQUEST', { req: { op: (op == 'reset') ? 4 : 3, slot: slot } },
				() => after(null), q_opts);
		}

		if (op == 'power_down') {
			if (!sap)
				return close_channels(() => done(null, { ok: true }));

			if (!c)
				return done({ error: 'closed' }, null);

			return c.request('SAP_REQUEST', { req: { op: 2, slot: slot } }, () => done(null, { ok: true }), q_opts);
		}

		if (op == 'tpdu') {
			let apdu = bytes(r.req.data);

			if (apdu == null || length(apdu) < 4)
				return done({ error: 'bad_request' }, null);

			if (!sap) {
				let inner = done;

				done = (e, m) => {
					// an error answers nothing: a GET RESPONSE that failed
					// leaves no open waiting for the next one
					if (e)
						open_pending = false;
					else
						track_channel(apdu, bytes(m?.data ?? ''));
					inner(e, m);
				};
			}

			if (sap && !c)
				return done({ error: 'closed' }, null);

			if (sap)
				return c.request('SAP_REQUEST', { req: { op: 1, slot: slot }, apdu: apdu }, (e, d) =>
					(e || length(d.rapdu ?? []) < 2)
						? done({ error: 'io', detail: e ?? 'no response APDU' }, null)
						: done(null, { ok: true, data: hexb(d.rapdu) }), q_opts);

			if (via == 'at' || !c)
				return at_apdu(uc(r.req.data), done);

			return c.request('SEND_APDU', { slot: slot, apdu: apdu }, (e, d) => {
				// a donor that does not take APDUs this way: the AT channel,
				// from now on (auto only; an explicit 'qmi' reports the error).
				// 71 INVALID_QMI_COMMAND, 82 ACCESS_DENIED, 94 NOT_SUPPORTED
				// (libqmi 1.38.0 qmi-errors.h:298/309/317)
				if (e?.error == 'qmi' && dcfg.apdu != 'qmi' && (e.code == 71 || e.code == 82 || e.code == 94)) {
					log('notice', sprintf('rsim: %s refuses SEND_APDU (QMI error %d) — using AT+CSIM', donor, e.code));
					via = 'at';
					return at_apdu(uc(r.req.data), done);
				}

				// A command the donor's UIM refuses as an internal error (3)
				// without it ever reaching the card: the E392 does so for a
				// file access by short file identifier (SFI in P1 of READ/
				// UPDATE BINARY, P2 of READ/UPDATE RECORD) and for SEARCH
				// RECORD. Passed on as an I/O error it made the target
				// power-cycle the card again and again, and drop its
				// registration. The card's own answer for a command it does
				// not do is 6A81, function not supported (ETSI TS 102 221
				// §10.2.1.2): the terminal then SELECTs the file and asks
				// without the SFI, or reads the records one by one.
				if (e?.error == 'qmi' && e.code == 3) {
					if (!refused_ins[apdu[1]]) {
						refused_ins[apdu[1]] = true;
						log('notice', sprintf('rsim: %s does not pass INS %02X%s (QMI error 3) — answered 6A81, function not supported',
							donor, apdu[1], sfi_access(apdu) ? ' by SFI' : ''));
					}
					return done(null, { ok: true, data: '6A81' });
				}

				(e || length(d.response ?? []) < 2)
					? done({ error: 'io', detail: e ?? (d?.long_response ? 'response too long' : 'no response') }, null)
					: done(null, { ok: true, data: hexb(d.response) });
			}, q_opts);
		}

		done({ error: 'bad_request' }, null);
	};

	// In APDU mode the card stays with the donor, and nothing on the way
	// closes what the borrower opened: no card reset exists there, and the
	// borrower's own closes die with the lend. The channels stayed open on
	// the donor's card — the donor's IMS then found every channel taken
	// (MANAGE CHANNEL 6A81 in its AKA, no calls; HW-observed on the
	// Chateau's E392 after APDU lends, 2026-12-09). They are closed on a
	// reset or power-down the borrower asks for and when the lend ends,
	// each on the basic channel, best effort, one after the other.
	close_channels = (then) => {
		let open = sort(map(keys(channels), (k) => +k));

		channels = {};
		open_pending = false;

		if (sap || !length(open) || c?.destroyed)
			return then();

		log('notice', sprintf('rsim: %s — closing the logical channel%s %s the borrower left open',
			donor, (length(open) > 1) ? 's' : '', join(', ', open)));

		let step;
		step = (i) => {
			if (i >= length(open))
				return then();

			serve({ req: { op: 'tpdu', data: sprintf('007080%02X', open[i]) } }, (e, m) => {
				if (e || !match(m?.data ?? '', /9000$/i))
					log('warn', sprintf('rsim: %s — closing channel %d: %s', donor, open[i],
						e ? sprintf('%J', e) : (m?.data ?? '?')));
				step(i + 1);
			});
		};
		step(0);
	};

	let next;
	next = () => {
		if (dead || !ready || busy || !length(queue))
			return;

		let r = shift(queue);

		busy = true;
		serve(r, (err, msg) => {
			// every command and its answer, for `set_log_level debug`
			if (r.req.op == 'tpdu')
				log('debug', sprintf('rsim: %s %s -> %s', donor, uc(r.req.data ?? ''),
					err ? sprintf('%J', err) : (msg?.data ?? '?')));

			busy = false;
			reply(r, err, msg);

			if (on_idle) {
				let f = on_idle;

				on_idle = null;
				return f();
			}

			next();
		});
	};

	let open_for_use = () => {
		ready = true;
		log('notice', sprintf('rsim: %s lends its card (%s, slot %d%s)', donor,
			sap ? 'SIM Access Profile' : sprintf('APDU over %s', (via == 'at') ? 'AT+CSIM' : 'QMI UIM'),
			phys ?? slot, parked ? ', radio off' : ''));
		next();
	};

	// The sponsor's radio goes off in both modes. In APDU mode the card is
	// used only once that is CONFIRMED: serving first and parking alongside
	// let two modems register with one IMSI for as long as parking took — or
	// for good, when it failed; a sponsor whose radio cannot be parked does
	// not lend. Over SIM Access the card has left the sponsor, so it cannot
	// register anyway — but a modem that lost its card counts the lost
	// registration as a fault, and its recovery ladder resets it (rung 16),
	// which ends the link. Parked, the loss is intended. Failing to park is
	// therefore only a warning there.
	// The daemon owns the park (modem_radio): a radio the operator already
	// parked is left as it is, and the hand-back wakes it only when its
	// policy (`option lowpower`, the interfaces wanted up) says so.
	let up = () => {
		if (upping || dead)
			return;

		upping = true;

		if (sap)
			deps.sim_changed?.(donor, 'card lent over SIM Access');

		// parked before the connect (deregister_then): nothing more to do
		if (parked)
			return open_for_use();


		if (!deps.modem_radio) {
			if (sap)
				return open_for_use();

			return finish(sprintf('cannot switch off the radio of %s (this wwand has no modem_radio) — it must not register while its card is used elsewhere', donor), true);
		}

		deps.modem_radio(donor, false, (e) => {
			// the link ended while the radio was being parked: the hand-back
			// found nothing parked to wake, so the answer does it here
			if (dead) {
				if (!e)
					deps.modem_radio(donor, true, () => null);
				return;
			}

			if (e && sap) {
				log('warn', sprintf('rsim: cannot park the radio of %s (%J) — its recovery may reset it while the card is lent, which ends the link', donor, e));
				return open_for_use();
			}

			if (e)
				return finish(sprintf('cannot switch off the radio of %s (%J) — it must not register while its card is used elsewhere', donor, e), true);

			parked = true;
			log('notice', sprintf('rsim: radio of %s parked while its card is used elsewhere', donor));
			open_for_use();
		});
	};


	// DEREGISTER FIRST. A card that goes over SIM Access leaves the sponsor
	// at once — registered, it would drop off the network without a detach,
	// and the target may attach with the same IMSI while the network still
	// holds the sponsor's. So its radio goes off BEFORE the connect: low
	// power / CFUN=4, which the modem carries out with a detach before it
	// reports the new mode, through the daemon's modem_radio — i.e. the
	// modem's set_opmode, which QMI (modem.uc) and NCM/AT (modem_ncm.uc)
	// have. An MBIM modem has one only with the wwand core that gives
	// modem_mbim a set_opmode (radio state off); before that modem_radio
	// answers `unsupported`, and a SIM Access sponsor on MBIM is lent
	// WITHOUT the detach (the warning below), an APDU one not at all (up()
	// refuses a donor whose radio cannot be parked). APDU mode parks before
	// the first command anyway (up()).
	let deregister_then = (then) => {
		if (parked || !deps.modem_radio)
			return then();

		deps.modem_radio(donor, false, (pe) => {
			if (dead || !c) {
				if (!pe)
					deps.modem_radio(donor, true, () => null);
				return;
			}

			if (pe) {
				log('warn', sprintf('rsim: cannot park %s before lending its card (%J) — it loses its registration with the card instead', donor, pe));
				return then();
			}

			parked = true;
			log('notice', sprintf('rsim: %s deregistered (radio off) before its card goes over SIM Access', donor));
			then();
		});
	};

	// the SAP connect proper, once the client is registered for its news
	let connect;
	connect = () => {
		// cond 3: lend it even while the donor has a call or data session —
		// taking it over is what was configured
		let conn = { conn: { op: 1, slot: slot } };

		// TLV 0x12 first appears in the 2013 Gobi drop; older firmware may
		// not know it, so it can be left out (rsim_donor_cond 'none')
		if (dcfg.cond != 'none' && !without_cond)
			conn.cond = +(dcfg.cond ?? 3);

		connect_sent = true;
		c.request('SAP_CONNECTION', conn, (e) => {
			// No answer at all is the dangerous one: the donor may have
			// handed its card over anyway (release() ends the link). Not
			// retried automatically — each retry costs the donor its
			// registration — until the configuration changes or
			// `wwandctl rsim restart`.
			if (e?.error == 'timeout') {
				if (mode_auto && deps.sap_wedged)
					deps.sap_wedged[donor] = true;

				return finish(sprintf('the donor %s does not answer the SIM Access connect — %s', donor,
					mode_auto ? 'it lends in APDU mode from now on; it may need a reset first (wwandctl reset)'
					          : 'use rsim_donor_mode apdu'), true);
			}

			// 52 DEVICE_NOT_READY (libqmi 1.38.0 qmi-errors.h:279): the
			// donor is busy with its card — a data session. Without the
			// condition TLV (rsim_donor_cond none, firmware that refuses it
			// as malformed) the firmware's default refuses the link while
			// one is up (HW-seen on an RG502Q, 2026-09-27). Park its radio,
			// which ends the session, and ask once more.
			// Parked already (deregister_then): its data session may still be
			// tearing down — asked once more after a moment, as before
			if (e?.error == 'qmi' && e?.code == 52 && parked && !retried_busy) {
				retried_busy = true;
				log('notice', sprintf('rsim: %s is still busy with its card — asking again in 3 s', donor));
				return uloop.timer(3000, () => (dead || !c) ? null : connect());
			}

			if (e?.error == 'qmi' && e?.code == 52 && !parked && !retried_busy && deps.modem_radio) {
				retried_busy = true;
				log('notice', sprintf('rsim: %s is busy with its card — parking its radio, then asking again', donor));
				return deps.modem_radio(donor, false, (pe) => {
					// ended while the park was on its way: the hand-back
					// found nothing parked to wake, so this answer does it
					// (else the sponsor stays off the network for good)
					if (dead || !c) {
						if (!pe)
							deps.modem_radio(donor, true, () => null);
						return;
					}
					if (pe)
						return finish(sprintf('the donor %s refused the SIM Access link while busy, and its radio could not be parked (%J)', donor, pe));
					parked = true;
					uloop.timer(3000, () => (dead || !c) ? null : connect());
				});
			}

			// 1 MALFORMED_MESSAGE (libqmi 1.38.0 qmi-errors.h:231) to a connect
			// that carried the condition TLV: firmware that does not know it
			// refuses the whole request (HW-seen on the ZyXEL NR7101's RG502Q,
			// RG502QEAACR13A04M4G_ZYXEL, 2026-10-30, every lend). Asked once
			// more without it — what rsim_donor_cond 'none' does by hand. Not
			// when a condition was configured: that one was asked for.
			if (e?.error == 'qmi' && e?.code == 1 && conn.cond != null && dcfg.cond == null && !without_cond) {
				without_cond = true;
				log('notice', sprintf('rsim: %s refuses the SIM Access condition TLV as malformed — asking without it (rsim_donor_cond none)', donor));
				return connect();
			}

			if (e)
				return finish(sprintf('the donor %s refused the SIM Access link (%J)', donor, e));

			// the indication may not come (not registered on every
			// firmware): poll the state as well, bounded
			let tries = 0;
			let poll_state;

			poll_state = () => {
				poll = null;
				if (dead || ready || !c)
					return;

				c.request('SAP_CONNECTION', { conn: { op: 2, slot: slot } }, (se, sd) => {
					if (dead || ready)
						return;
					if (!se && sd.state == 2)
						return up();
					if (++tries >= 20)
						return finish(sprintf('the donor %s did not connect the SIM Access link (state %s)',
							donor, se ? 'unknown' : (SAP_STATES[sd.state] ?? sd.state)));
					poll = uloop.timer(500, poll_state);
				}, q_opts);
			};
			poll = uloop.timer(300, poll_state);
		}, q_opts);
	};

	let schema = { service: 0x0B, messages: sap ? UIM_SAP.messages : UIM_APDU.messages };

	// AT only: no QMI client at all
	if (!sap && at_only) {
		uloop.timer(0, () => dead ? null : resolve_slot(up));

		return {
			call: (req, cb) => { if (dead) return cb({ error: 'helper_exit' }, null); push(queue, { req: req, cb: cb }); next(); },
			close: () => {
				if (dead)
					return;
				dead = true;
				fail_all('closed');
				releasing = true;
				when_idle(() => close_channels(() => { releasing = false; sponsor_back(); }));
			},
			check: check,
			busy: () => releasing,
			mode: () => 'apdu',
		};
	}

	resolve_slot(() => deps.qmi_client(donor, schema, (err, cl) => {
		if (dead) {
			if (cl)
				deps.qmi_release(donor, cl);
			return;
		}

		// APDU mode without QMI UIM on the donor (NCM, MBIM without the
		// passthrough): the AT channel carries everything
		if (err && !sap && dcfg.apdu != 'qmi') {
			log('notice', sprintf('rsim: %s has no QMI UIM client (%s) — using AT+CSIM', donor, err.error ?? '?'));
			via = 'at';
			return up();
		}

		// ...and without it there is no SIM Access either: by default the
		// card stays and is used through AT+CSIM (HW-seen: a MeiG SLM770A
		// on NCM, 2026-09-27)
		if (err && sap && mode_auto && dcfg.apdu != 'qmi') {
			log('notice', sprintf('rsim: %s has no QMI UIM client (%s), so no SIM Access — lending in APDU mode over AT+CSIM', donor, err.error ?? '?'));
			sap = false;
			via = 'at';
			return up();
		}

		if (err)
			return finish(sprintf('no UIM client on the donor %s (%s)', donor, err.error ?? '?'));

		c = cl;

		if (!sap)
			return up();

		// the link's own news: lost while in use means the card is gone
		c.on('SAP_CONNECTION_IND', (d) => {
			if (+(d?.st?.slot ?? slot) != slot)
				return;

			let st = +(d?.st?.state ?? -1);

			if (!ready && st == 2) {
				poll?.cancel();
				poll = null;
				return up();
			}

			if (ready && (st == 3 || st == 5))
				finish(sprintf('the donor %s ended the SIM Access link (%s)', donor, SAP_STATES[st]));
		});

		c.request('REGISTER_EVENTS', { mask: 0x2 }, () => {
			// torn down while the registration was on its way
			if (dead || !c)
				return;

			// a link left standing by a daemon that died without ending it
			// (killed, crashed): a connect on top of it is refused or piles
			// up (the E392 wedge above). End it first, at once.
			c.request('SAP_CONNECTION', { conn: { op: 2, slot: slot } }, (se, sd) => {
				if (dead || !c)
					return;

				if (se || +(sd?.state ?? -1) != 2)
					return deregister_then(connect);

				log('notice', sprintf('rsim: %s still has a SIM Access link from before — ending it first', donor));
				c.request('SAP_CONNECTION', { conn: { op: 0, slot: slot }, mode: 0 }, () =>
					(dead || !c) ? null : deregister_then(connect), q_opts);
			}, q_opts);
		}, q_opts);
	}));

	return {
		call: (req, cb) => {
			if (dead)
				return cb({ error: 'helper_exit' }, null);

			push(queue, { req: req, cb: cb });
			next();
		},
		// how it lends now: an 'auto' one settles once the donor answered
		mode: () => sap ? 'sap' : 'apdu',
		// hand the card back: graceful disconnect, then the client
		close: () => {
			if (dead)
				return;

			dead = true;
			fail_all('closed');

			// the channels go while the client still stands
			releasing = true;
			when_idle(() => close_channels(() => { releasing = false; release(ready); }));
		},
		// per tick: null while the link stands, else why it ended
		check: check,
		// the hand-back still on its way
		busy: () => releasing,
	};
}

function helper_rpc(open, argv, on_event, on_exit, log)
{
	let queue = [], busy = null, timer = null, dead = false;
	let ch;

	let fail_all = (err) => {
		let q = busy ? [ busy, ...queue ] : queue;

		busy = null;
		queue = [];
		timer?.cancel();
		timer = null;

		for (let r in q)
			r.cb({ error: err }, null);
	};

	let next;
	next = () => {
		if (busy || !length(queue) || dead)
			return;

		busy = shift(queue);
		timer = uloop.timer(busy.timeout ?? HELPER_TIMEOUT_MS, () => {
			timer = null;
			log('warn', sprintf('rsim: card reader did not answer %s — restarting it', busy?.req?.op));
			dead = true;
			fail_all('timeout');
			ch?.close();
			on_exit('timeout');
		});
		ch.write(sprintf('%J\n', busy.req));
	};

	ch = open(argv, (line) => {
		// json() throws on a line that is not JSON (an SSH login banner, a
		// stray print on the far side), and an exception here, inside a
		// uloop handle callback, ends the daemon
		let msg = null;

		try { msg = json(line); } catch (e) { msg = null; }

		if (type(msg) != 'object')
			return log('debug', sprintf('rsim: helper said: %s', line));

		if (msg.event != null)
			return on_event(msg);

		if (!busy)
			return log('debug', sprintf('rsim: unexpected helper answer: %s', line));

		let r = busy;

		busy = null;
		timer?.cancel();
		timer = null;
		r.cb(msg.ok ? null : { error: msg.error ?? 'helper', detail: msg.detail }, msg);
		next();
	}, () => {
		if (dead)
			return;

		dead = true;
		fail_all('helper_exit');
		on_exit('exit');
	});

	if (!ch)
		return null;

	return {
		call: (req, cb, timeout) => {
			if (dead)
				return cb({ error: 'helper_exit' }, null);

			push(queue, { req: req, cb: cb, timeout: timeout });
			next();
		},
		close: () => {
			if (dead)
				return;

			dead = true;
			fail_all('closed');
			ch.close();
		},
	};
}

// create(deps): deps from the daemon (plugins.uc) — qmi_client, qmi_release,
// log — plus, for tests, open_helper (the helper channel) and now.
function create(deps)
{
	// what this instance learned about its donors (donor_card)
	deps = { ...deps, sap_wedged: {} };

	let log = deps.log ?? ((l, m) => null);
	let open = deps.open_helper ?? spawn_helper;
	let now = deps.now ?? (() => time());
	let helper_path = () => deps.helper_path ?? helper_found();

	// The named readers (wwand_simreader) and the modems' own rsim options
	// (wwand_modem, for the hold that must stand before any session does),
	// both from /etc/config/network — the same view of the config the daemon
	// builds `ext` from (main.uc): LuCI's staged edits live in rpcd's
	// per-session save directory, not here, so they are not seen until
	// applied.
	//
	// Parsed again only when the file changed. radio_hold is asked on every
	// registration and interface bring-up, status() is what LuCI polls every
	// second per modem, and each resolves every modem's reader; a uci load
	// per call was the price. `uci commit` writes a new file and renames it
	// over the old one (uci file.c:792-822 uci_file_commit, uci 2025.12.02),
	// so its inode changes with every commit — mtime alone
	// has one-second steps and would miss a second commit within the same
	// second. No stamp (the file missing): read every time.
	// Injectable for the tests: readers, modem_sections, config_file.
	let config_stamp = deps.config_stamp ?? (() => {
		let st = fs.stat(deps.config_file ?? '/etc/config/network');

		return st ? sprintf('%d/%d/%d', st.inode, st.mtime, st.size) : null;
	});
	let load_network = (type) => {
		let out = {};
		let c = libuci.cursor();

		c.load('network');
		c.foreach('network', type, (sec) => { out[sec['.name']] = sec; });

		return out;
	};
	let read_modems = deps.modem_sections ?? (() => load_network('wwand_modem'));
	let read_readers = deps.readers ?? (() => load_network('wwand_simreader'));
	let read_sims = deps.sim_sections ?? (() => load_network('wwand_sim'));
	let conf_cache = null, conf_stamp = null;
	let conf = () => {
		let st = config_stamp();

		if (conf_cache == null || st == null || st !== conf_stamp) {
			conf_cache = { modems: read_modems() ?? {}, readers: read_readers() ?? {}, sims: read_sims() ?? {} };
			conf_stamp = st;
		}

		return conf_cache;
	};
	let modem_sections = () => conf().modems;
	let readers = () => conf().readers;
	let sim_sections = () => conf().sims;

	// ext -> { cfg } (null cfg: no remote SIM) or { error } for a modem that
	// names a reader which is not there or cannot work
	let resolve = (ext) => {
		let name = ext?.rsim;

		if (type(name) != 'string' || !length(name))
			return { cfg: cfg_of(ext) };

		let o = reader_options(readers()[name]);

		if (o.error)
			return { error: sprintf('SIM reader %s: %s', name, o.error) };

		// the slot is the modem's own business; the rest comes from the reader
		let cfg = cfg_of({ ...o, rsim_slot: ext.rsim_slot });

		if (!cfg)
			return { error: sprintf('SIM reader %s: cannot use %s', name, o.rsim_reader) };

		cfg.reader_name = name;
		return { cfg: cfg };
	};

	// registered on the network, i.e. its radio is on and using its card
	let registered = (ref) => {
		let m = deps.modem_of?.(ref)?.modem;

		return !!(m && m.state == 'READY' && !m.lowpower_parked);
	};

	// what two modems must not share: a SIM bank's client, a named reader, a
	// lending modem, or a directly spelled reader
	let claim_of = (cfg) => rspro_claim(cfg) ?? (cfg.reader_name ? 'reader:' + cfg.reader_name
		: cfg.donor ? 'donor:' + cfg.donor.ref : 'spec:' + cfg.reader);

	// per modem: the session with the modem and the card
	let sessions = {};
	// the configured PIN per modem (option pincode on its wwand_modem),
	// refreshed by every tick — the card's, entered at most once per card
	// power-up (pin_offer below)
	let pins = {};

	// A refused PIN is never tried again — PERSISTENTLY, per card and per
	// PIN. The card's counter is a one-way ratchet (three wrong CHV1
	// entries end in PUK, and only a correct entry resets it; the count is
	// not even readable over AT on every firmware — the RG502Q answers
	// AT+CPINR with ERROR), and the manager world stores no PIN to enter
	// at all: ModemManager and oFono expose explicit SendPin-style calls
	// and read the counters from the card. This plugin chooses to enter a
	// CONFIGURED one (a headless router has nobody to ask), so it owes the
	// choice a memory: after a refusal, that (card, PIN) pair is refused
	// forever — across daemon restarts, reboots and new sessions — until
	// the PIN configured for that card changes, or the operator clears
	// the ledger (`wwandctl rsim <modem> pin-clear`). Without this, every
	// reboot would quietly spend another of the card's three attempts.
	// Keyed by the card's ICCID where it is known (the reader's info
	// event, or the power-up EF-ICCID read), else by the reader it came
	// through. The file holds the refused PIN — the same secret the
	// config already carries, on the same box, root-readable like it.
	// The rule, for any automation that sends a credential: bind the
	// credential to the identity it belongs to (pin_of below), latch the
	// attempt before it leaves (pin_done, set before the command runs),
	// and remember refusals across restarts (this ledger).
	let PIN_LEDGER = deps.pin_ledger ?? '/etc/wwand/rsim/pin-refused';
	let pin_ledger = null;

	let pin_ledger_of = () => {
		if (pin_ledger == null) {
			try { pin_ledger = json(fs.readfile(PIN_LEDGER) ?? '') ?? {}; }
			catch (e) { pin_ledger = {}; }

			if (type(pin_ledger) != 'object')
				pin_ledger = {};
		}

		return pin_ledger;
	};

	let pin_ledger_save = () => {
		// the ledger's own directory (mkdir of an existing dir answers
		// EEXIST — tolerate it)
		try { fs.mkdir(replace(PIN_LEDGER, /\/[^/]*$/, '')); } catch (e) { }

		// it holds the refused PIN, the same secret as the config: readable
		// by root only, like /etc/config/network on OpenWrt. Made private
		// while still empty, then renamed over the old one, so no reader
		// ever sees it with the umask's 0644 or half written
		let tmp = PIN_LEDGER + '.new';

		try {
			// created 0600 (open's third argument; chmod again for a .new
			// left over with another mode)
			let f = fs.open(tmp, 'w', 0600);

			if (!f || !fs.chmod(tmp, 0600))
				die(fs.error());
			if (f.write(sprintf('%J', pin_ledger_of())) == null || !f.close())
				die(fs.error());
			if (!fs.rename(tmp, PIN_LEDGER))
				die(fs.error());
		}
		catch (e) {
			// never leave the secret behind in a half-written file
			fs.unlink(tmp);
			log('warn', sprintf('rsim: the refused-PIN ledger could not be written (%s) — the pair is refused for this session only', e));
		}
	};

	// The digits of an ICCID — the ledger's key for a card
	let iccid_digits = (v) => replace(sprintf('%s', v ?? ''), /[^0-9]/g, '');

	// The PIN for the card this modem is being offered: the card's own
	// first — a `wwand_sim` section (the same per-card settings the core
	// matches for its local unlock) carries a pincode bound to that ICCID,
	// so one card's PIN is never offered to another (a stored PIN reaching
	// the wrong SIM is a real failure of the tooling elsewhere:
	// openwrt/packages#28540). The modem-wide `pincode` stays the
	// fallback for cards without a section of their own.
	//
	// Matched the way the core matches its sections (modem_common
	// match_sim_override): the section's `option iccid`, the whole number,
	// a trailing F tolerated. A prefix match would bind a section to every
	// card that starts with its digits — ten of them are about one issuer
	// — and the plugin and the core would disagree on which section a card
	// is.
	let pin_of = (s) => {
		let norm = (v) => replace(uc(sprintf('%s', v ?? '')), /F+$/, '');
		let id = norm(s.card_iccid);

		if (id != '')
			for (let name, sec in sim_sections())
				if (sec?.iccid != null && norm(sec.iccid) == id)
					return sec.pincode
						? { pin: sprintf('%s', sec.pincode), from: sprintf('wwand_sim %s', name) }
						: (pins[s.ref] ? { pin: sprintf('%s', pins[s.ref]), from: 'pincode' } : null);

		return pins[s.ref] ? { pin: sprintf('%s', pins[s.ref]), from: 'pincode' } : null;
	};
	// per modem: the session whose teardown is still in flight. Its
	// card-removed / connection-unavailable reach the modem asynchronously,
	// so a new session started meanwhile would be withdrawn by the old one's
	// connection-unavailable arriving AFTER the new offer.
	let stopping = {};
	// per modem: what the status shows after a session is gone
	let notes = {};
	// donor links whose hand-back is still on its way
	let draining = [];

	// Cards lent to ANOTHER router: `wwandctl rsim proxy` here, run there
	// over SSH by that router's wwand-rsim, borrows a modem's card through
	// the same donor_card a local sponsor uses — SIM Access or APDU, the
	// radio parked meanwhile. id -> { id, ref, card, mode, client, pid,
	// since, commands, ended, why }
	let lends = {};
	let lend_seq = 0;
	// modems whose card was taken back (LuCI, `wwandctl rsim take-back`): not
	// lent again until allowed — else the other router's retry would take it
	// again at once. Kept in memory: a daemon restart allows it again.
	let lend_hold = {};
	// per modem: does its UIM have the SIM Access service? true / false /
	// absent (not asked yet) — asked once per modem object, cheaply (a SAP
	// status query changes nothing), so at_init can leave out a modem that
	// cannot lend this way. Keyed by modem, not by its object: the answer
	// is the firmware's and holds across restarts.
	let sap_known = {};
	let sap_asked = {};
	let pid_alive = deps.pid_alive ?? ((pid) => fs.access(sprintf('/proc/%d', pid)));

	let lend_of = (ref) => {
		for (let id, l in lends)
			if (l.ref == ref && !l.ended)
				return l;

		return null;
	};

	let end_lend = (l, why) => {
		if (l.ended)
			return;

		l.ended = now();
		l.why = why;
		log('notice', sprintf('rsim %s: card lent to %s comes back: %s', l.ref, l.client, why));
		l.card.close();

		// the hand-back is asynchronous: the radio stays held, the card
		// taken, and the daemon's exit waits until it is done
		if (l.card.busy())
			push(draining, { ref: 'lend:' + l.id, cfg: { donor: { ref: l.ref, mode: l.mode } }, rpc: l.card });
	};

	// per modem: a withdrawal that parked the radio first is still on its
	// way (stop_session) — held meanwhile, whatever the fallback
	let withdrawing = {};
	// per modem: the fallback its configuration last named (tick), for the
	// indications, which come without the modem's options
	let fallbacks = {};
	// per modem: the unknown rsim_fallback value already warned about
	let fallback_warned = {};
	// The physical slot the modem runs on decides whether it uses the remote
	// card at all: the RG502Q-EA takes UIM Remote slot 1 only while it runs on
	// physical slot 1. On slot 2 (its own card, option sim_slot '2') it did one
	// SELECT MF on the remote card, got a correct 61xx / 9000 answer, sent
	// nothing more and powered the card down 7 s later, for ever; on slot 1
	// it read the card completely (NR7101, an RG650E eUICC and a plain UICC
	// lent over SSH, 2026-11-21). So a session first puts the modem on the
	// physical slot its remote card is offered on, and answers sim_slot so a
	// modem reset does not switch it back; once no remote card is wanted, or a
	// failed one waits for its retry with rsim_fallback local, it goes back.
	//   switched[ref]  { from, to }: the plugin moved the modem from `from`
	//   slot_ok[ref]   the remote card's slot, once the modem is known to have
	//                  that physical slot (the hook answers only then)
	//   restore_at_exit[ref]  the daemon stops with rsim_fallback local: put
	//                  the modem back once its session has let go (busy())
	let switched = {}, slot_ok = {}, restore_at_exit = {};

	// A lend of a card the lending modem does NOT run on — another physical
	// slot, or an eSIM profile not enabled — with option rsim_lend_switch '1'
	// on that modem (off by default: the switch costs the lending modem its
	// own connection, on the internet fallback that is the router's link).
	// lend_prepare takes it there one step at a time (wwand's sim_bring: the
	// slot, then the profile, as an ICCID-bound interface does) and records
	// the card it ran on; once no lend of it is running any more, the tick
	// takes it back to that card the same way.
	//   lend_switch[ref] { want, prev, state: 'switching'|'ready'|'restoring',
	//                      steps, busy, since, used, what }
	let lend_switch = {};
	// steps out; a ready card no lend took within UNUSED_S goes back; a switch
	// nobody asks about for LEASE_S (the proxy asks every 3 s) is abandoned;
	// the way back retries with a backoff up to BACK_MAX_S and is never given
	// up — a modem left on a lent card is the one thing this must not do
	const LEND_SWITCH_STEPS = 4, LEND_SWITCH_UNUSED_S = 120, LEND_SWITCH_LEASE_S = 30, LEND_SWITCH_BACK_MAX_S = 900;
	let to_restoring = (st) => {
		st.state = 'restoring';
		st.back_steps = 0;
		st.back_fail = 0;
		st.next_try = 0;
	};
	let iccid_of = (v) => {
		let x = uc(replace(sprintf('%s', v ?? ''), /[^0-9A-Fa-f]/g, ''));

		if (substr(x, -1) == 'F')
			x = substr(x, 0, length(x) - 1);

		return (length(x) >= 18) ? x : null;
	};
	let lent_now = (ref) => {
		for (let id, l in lends)
			if (l.ref == ref && !l.ended)
				return true;
		for (let d in draining)
			if (d.cfg.donor?.ref == ref && d.rpc.busy())
				return true;
		return false;
	};
	// one step back to the card the modem ran on before (tick). The record
	// goes only when the modem runs that card again; a refusal or too many
	// steps back off and try again later, visible in the status meanwhile.
	let lend_switch_back = (ref) => {
		let st = lend_switch[ref];

		if (!st || st.busy || st.state != 'restoring' || lent_now(ref) || now() < (st.next_try ?? 0))
			return;

		let later = (why) => {
			st.back_fail = (st.back_fail ?? 0) + 1;
			st.back_steps = 0;

			let wait = 60;
			for (let i = 1; i < st.back_fail && wait < LEND_SWITCH_BACK_MAX_S; i++)
				wait *= 2;

			st.next_try = now() + ((wait > LEND_SWITCH_BACK_MAX_S) ? LEND_SWITCH_BACK_MAX_S : wait);
			st.what = why;
			log('warn', sprintf('rsim %s: back to card %s: %s — trying again in %d s', ref, st.prev, why, st.next_try - now()));
		};

		if (st.back_steps >= LEND_SWITCH_STEPS + 2)
			return later(sprintf('still not on it after %d steps', st.back_steps));

		st.busy = true;
		deps.sim_bring(ref, st.prev, (e, p) => {
			st.busy = false;

			if (lend_switch[ref] !== st)
				return;
			if (e)
				return later(sprintf('%J', e));
			if (p?.action == 'ok') {
				log('notice', sprintf('rsim %s: back on card %s, the one it ran on before the lend', ref, st.prev));
				return delete lend_switch[ref];
			}
			if (p?.action == 'refuse')
				return later(p.detail ?? 'not reachable');
			if (p?.action == 'slot' || p?.action == 'enable') {
				st.back_steps++;
				st.what = (p.action == 'slot') ? sprintf('switching to SIM slot %d', p.slot) : 'enabling its eSIM profile';
				log('notice', sprintf('rsim %s: back to card %s: %s', ref, st.prev, st.what));
			}
		});
	};

	// back to the slot the modem ran on before its remote card took it over.
	// The record stays until the switch went through — a modem that is
	// resetting refuses it, and a forgotten record left the modem on the
	// remote card's slot for good (Codex review) — and one request at a time.
	let restore_slot = (ref) => {
		let sw = switched[ref];

		if (!sw || sw.busy || type(deps.sim_switch_slot) != 'function')
			return;

		sw.busy = true;
		log('notice', sprintf('rsim %s: back to physical slot %d, the modem\'s own card', ref, sw.from));
		deps.sim_switch_slot(ref, sw.from, (e) => {
			sw.busy = false;

			if (e)
				return log('warn', sprintf('rsim %s: switching back to slot %d failed: %J — trying again', ref, sw.from, e));

			if (switched[ref] === sw)
				delete switched[ref];
		});
	};

	// null, or why this modem's card cannot be lent to another router now
	let lend_refusal = (ref, ext) => {
		let s = sessions[ref];

		if (lend_hold[ref])
			return 'lending was stopped here (allow it again: LuCI, or `wwandctl rsim MODEM lend-allow`)';

		if (s && s.state != 'failed')
			return 'this modem uses a remote card itself';

		// Assigned one and not (yet) connected to it — failed, retrying, or
		// its reader misconfigured — is not "free to lend": the card in its
		// slot is not what it is meant to run on, the hold keeps its radio
		// off for that remote card, and a lend would park it for another
		// router's sake and be torn down the moment the remote card comes.
		let r = ext?.rsim ?? ext?.rsim_reader;

		if (type(r) == 'string' && length(r))
			return 'this modem is configured for a remote card itself';

		for (let other, os in sessions)
			if (os.state != 'failed' && os.cfg.donor?.ref == ref)
				return sprintf('its card is lent to %s', other);

		for (let d in draining)
			if (d.cfg.donor?.ref == ref && d.rpc.busy())
				return 'its card is still being handed back';

		let l = lend_of(ref);

		if (l)
			return sprintf('its card is lent to %s', l.client);

		// a sponsor configured for a modem here keeps its card for that one
		for (let other, sec in modem_sections())
			if (other != ref && resolve(sec).cfg?.donor?.ref == ref)
				return sprintf('it is the SIM sponsor of %s', other);

		return null;
	};

	// null, or why a modem with a remote SIM assigned must stay off the card
	// in its own slot: it runs on the remote card or not at all — until the
	// modem has taken that card (CONNECT_IND), also when the remote SIM
	// failed, its reader cannot work, or the modem let go of it (it falls
	// back to the local card then). No session yet is not connected: the
	// hold stands from the daemon's first moment.
	//
	// The release point is CONNECT_IND, not the powered card, on purpose: a
	// CARD_POWER_DOWN_IND takes a working session back to `connected`, and a
	// hold there would park a modem that is only power-cycling its card. A
	// power-up that FAILED (no ATR, EV_CARD_ERROR sent) is different: the
	// modem has no card at all then, so the hold stands again until one is
	// powered.
	//
	// rsim_fallback local (fallback_of): no hold while the remote SIM is not
	// connected, nor for a card that cannot be powered — the modem's own
	// card is the configured way out, and holding the radio would cut off
	// the link the remote SIM may be reached over. The one hold left is the
	// withdrawal in flight: the radio parked before it (stop_session) must
	// not be woken on the local card before the modem has let go of ours.
	let own_hold = (ref, ext) => {
		let assigned = ext?.rsim ?? ext?.rsim_reader;

		if (withdrawing[ref] && type(assigned) == 'string' && length(assigned))
			return 'its remote SIM is being withdrawn — the radio stays off until the modem has let go of it';

		if (fallback_of(ext).mode == 'local')
			return null;

		let rs = resolve(ext);

		if (rs.error)
			return sprintf('its remote SIM cannot be used (%s)', rs.error);

		// spelled wrongly is still assigned: not a reason to use the local card
		if (!rs.cfg) {
			let r = ext?.rsim_reader;

			return (type(r) == 'string' && length(r))
				? sprintf('its remote SIM cannot be used (%s is not a reader)', r) : null;
		}

		let s = sessions[ref];
		let name = rs.cfg.reader_name ?? rs.cfg.reader;

		// a failed power-up or reset: the state stays what it was
		// (`powered` after a failed reset), the card is gone all the same
		if (s && (s.state == 'connected' || s.state == 'powered') && s.card_failed)
			return sprintf('its remote SIM %s is connected, but its card cannot be powered (%s)', name, s.card_failed);

		if (s && (s.state == 'connected' || s.state == 'powered'))
			return null;

		let n = notes[ref] ?? {};

		if (!s && n.hold)
			return sprintf('its remote SIM %s failed (%s) and is not retried until the configuration changes or `wwandctl rsim restart`',
				name, n.last_error ?? '?');

		if (!s && n.conflict)
			return sprintf('its remote SIM %s is not used: %s', name, n.conflict);

		return sprintf('its remote SIM %s is not connected yet', name);
	};

	// parks in flight (own_hold in tick), so a tick does not ask twice
	let parking = {};
	// per modem: a failed tick park — { modem (the object it failed on),
	// fails, retry_at, unsupported }
	let park_state = {};

	// The radio of a modem whose remote SIM goes away, parked when it still
	// runs — so it deregisters with the card that is leaving instead of
	// dropping off the network with it (the network would hold that IMSI's
	// registration, and a modem, or a bank's next client, attaching with it
	// meets a stale one). cb() once parked, or at once when there is
	// nothing to park or no way to; a park that fails is logged and cb()
	// runs anyway: the withdrawal must not hang on it.
	let park_radio = (ref, why, cb) => {
		let m = deps.modem_of?.(ref)?.modem;

		if (!deps.modem_radio || !m || m.lowpower_parked)
			return cb();

		let done = false;
		let once = () => { if (!done) { done = true; cb(); } };

		log('notice', sprintf('rsim %s: %s — switching its radio off first', ref, why));
		deps.modem_radio(ref, false, (e) => {
			if (e)
				log('warn', sprintf('rsim %s: switching the radio off failed: %J', ref, e));
			once();
		});
		// set_opmode answers within its own timeout; this is for one that
		// does not, so the modem is not left offered a card that is gone
		uloop.timer(20000, once);
	};

	let stop_session;

	let new_session = (ref, cfg) => ({
		ref: ref, cfg: cfg, key: sprintf('%J', cfg),
		state: 'starting',     // starting | waiting | connected | powered | failed
		rpc: null, client: null, atr: null, card_gen: 0,
		// the card's ICCID as known from the reader (the info event, or the
		// power-up EF-ICCID read) — the identity a configured PIN binds to
		// and the refusal ledger is keyed by
		card_iccid: null,
		// the PIN dance's latch: pin_epoch counts card power-ups (each one
		// may re-arm the card's PIN), pin_done the epoch it last entered
		// the PIN for, pin_bad a refusal (a wrong PIN) — never again then
		pin_epoch: 0, pin_done: null, pin_bad: false, pin_force: false, pin_count: null,
		modem_had: false,      // the modem took the card at least once
		apdus: 0, power_ups: 0, inserted_offer: false, last_sw: null, last_error: null, since: now(),
		queue: [], busy: false,
	});

	let note = (ref, patch) => {
		notes[ref] = { ...(notes[ref] ?? {}), ...patch };
	};

	let fail = (s, why, hold) => {
		s.last_error = why;
		note(s.ref, { last_error: why, error_at: now(), failures: +(notes[s.ref]?.failures ?? 0) + 1 });

		// a failure that retrying makes worse: wait for the operator
		if (hold) {
			// the configuration it failed on: another one is tried afresh
			note(s.ref, { retry_at: null, hold: true, hold_key: s.key });
			log('warn', sprintf('rsim %s: %s — not retrying until the configuration changes or `wwandctl rsim restart`', s.ref, why));
			return stop_session(s, false, true);
		}

		let f = notes[s.ref].failures;
		let wait = BACKOFF_MIN;

		for (let i = 1; i < f && wait < BACKOFF_MAX; i++)
			wait *= 2;

		note(s.ref, { retry_at: now() + ((wait > BACKOFF_MAX) ? BACKOFF_MAX : wait) });
		log('warn', sprintf('rsim %s: %s — trying again in %d s', s.ref, why,
			notes[s.ref].retry_at - now()));
		stop_session(s, false, true);
	};

	// a start that could not even begin — the modem is between two lives
	// (not_ready, no_modem) or tore the request down (cancelled) — is tried
	// again on the next tick and not counted: counting it would put a
	// minutes-long backoff on a modem that is ready ten seconds later
	// Three in a row are not "between two lives" any more: each start
	// borrows the donor's card (or restarts the reader) first, so an endless
	// soft loop would take a sponsor's card every ten seconds. From the
	// fourth on it counts, and backs off.
	let soft = (s, why) => {
		let n = +(notes[s.ref]?.soft ?? 0) + 1;

		note(s.ref, { soft: n });
		if (n > 3)
			return fail(s, why);

		log('info', sprintf('rsim %s: %s — trying again shortly', s.ref, why));
		stop_session(s, false, true);
	};

	let event = (s, ev, extra, cb) => {
		if (!s.client || s.client.destroyed)
			return cb ? cb({ error: 'no_client' }) : null;

		s.client.request('EVENT', { info: { event: ev, slot: s.cfg.slot }, ...(extra ?? {}) },
			(err) => {
				if (err)
					log('warn', sprintf('rsim %s: event %d refused by the modem: %J', s.ref, ev, err));
				if (cb)
					cb(err);
			}, { no_recovery: true });
	};

	// The identity of the card this modem runs remotely, published through
	// the core's card-identity interface (deps.reader_card): the core's
	// unlock and identity reads (sim.uc) adopt it for a card that never
	// appears in the modem's own UIM slots. Never written onto the modem
	// object from here — that object is the daemon's, and its shape is the
	// core's to change. A core without the interface (older than
	// ddimension/wwand#97) gets no identity, and says so once.
	let card_seam_missing = false;
	let publish_card = (ref, card) => {
		if (deps.reader_card)
			return deps.reader_card(ref, card);

		if (card != null && !card_seam_missing) {
			card_seam_missing = true;
			log('err', 'rsim: this wwand cannot take a remote card\'s identity (it has no deps.reader_card) — update wwand');
		}

		return false;
	};

	// The remote card's identity goes to the core only once the modem has
	// used the card: until its first command was served, it is staged on the
	// session. Published at once, the core adopted it (sim.uc reads the
	// reader card's identity instead of the modem's) while the modem ran on
	// its own card — `wwand status` then showed the remote card's ICCID and
	// IMSI for a modem that had never sent it a command (Quectel EG06-E,
	// EG06ELAR04A04M4G, QMI mode, 2026-12-25), and the own-card check in
	// tick() could not see the modem's real card either.
	// A reader with no identity of its own (a phone relay, the BT helper)
	// is not held up by it: the modem reads the card with its own commands
	// whatever the core's state, and the first of them publishes it — the
	// wedge fixed in 7739a05 was the core waiting while the card already
	// served APDUs.
	let stage_card = (s, card) => {
		s.staged_card = card;

		return (s.apdus > 0) ? publish_card(s.ref, card) : false;
	};

	// Both ICCIDs as digits, compared on the first 18: the Luhn digit and a
	// trailing F are reported by some sources and not by others. Unknown on
	// either side is "cannot tell", never "different".
	let iccid_differs = (a, b) => {
		let da = replace(sprintf('%s', a ?? ''), /[^0-9]/g, ''), db = replace(sprintf('%s', b ?? ''), /[^0-9]/g, '');

		return length(da) >= 18 && length(db) >= 18 && substr(da, 0, 18) != substr(db, 0, 18);
	};

	// The PIN entry for the card this modem runs remotely — the half of the
	// PIN story the core deliberately has none of (ddimension/wwand#80: PIN
	// entry belongs in the plugin). The card never appears in the modem's
	// UIM slots, so the core's unlock cannot offer the configured pincode to
	// it; the modem's own SIM manager asks on its AT layer, which the core's
	// modem_at dep reaches.
	//
	// ONCE, by design, per card power-up: every entry attempt burns one of
	// the card's three attempts and the third ends in PUK — so the entry is
	// latched BEFORE the command leaves (an answer that never comes back may
	// still have reached the card), a refused entry (a wrong PIN) is never
	// repeated for the life of the session, and only the QUESTION (AT+CPIN?,
	// which burns nothing) is asked again, a few times, while it fails to
	// answer. A card power cycle genuinely re-arms the card's PIN and allows
	// one fresh entry — a power cycle is not an error, it is the card being
	// offered again ("once, with no retry on any error that may have reached
	// the card"). A PUK the plugin never touches: that is the operator's to
	// unblock, off-router.
	let PIN_SETTLE = +(deps.pin_settle_ms ?? 5000);
	let PIN_ASK_WAIT = +(deps.pin_ask_wait_ms ?? 5000);
	let PIN_ASKS = 3;

	let ask;
	ask = (s, epoch, tries) => {
		// the session moved on: a later card power-up owns the next ask,
		// a completed or refused entry ends the dance (a pin-force vouches
		// past a refusal of THIS session too)
		if (s.state == 'failed' || s.pin_epoch != epoch || s.pin_done == epoch || (s.pin_bad && !s.pin_force))
			return;

		// CPIN? answers the modem's SIM manager, which holds the card only
		// once the modem connected: wait for that, quietly (no AT traffic)
		if (!s.modem_had)
			return uloop.timer(PIN_ASK_WAIT, () => ask(s, epoch, tries));

		if (!deps.modem_at)
			return;

		deps.modem_at(s.ref, 'AT+CPIN?', (e, r) => {
			if (s.state == 'failed' || s.pin_epoch != epoch || s.pin_done == epoch || s.pin_bad)
				return;

			let st = null;

			for (let l in (r?.lines ?? [])) {
				let m = match(l, /^\+CPIN:\s*(.+?)\s*$/);

				if (m) {
					st = trim(m[1]) || null;
					break;
				}
			}

			if (e || st == null) {
				// the question burnt nothing; asked again a few times, then
				// left alone — never answered by entering anything blind
				if (++tries < PIN_ASKS)
					return uloop.timer(PIN_ASK_WAIT, () => ask(s, epoch, tries));

				return log('warn', sprintf('rsim %s: the card\'s PIN state stayed unreadable (%s) — nothing entered', s.ref, e?.error ?? 'no +CPIN answer'));
			}

			if (st != 'SIM PIN') {
				// READY, PH-NET PIN, ...: nothing of ours to enter. A PUK
				// means the attempts are spent already; only its operator
				// can unblock the card, never this router
				if (st == 'SIM PUK')
					log('err', sprintf('rsim %s: the card asks for its PUK — not entered; the card must be unblocked off-router', s.ref));
				return;
			}

			// The card's own retry count — read from the VERIFY (INS 20)
			// responses in the reader's APDU stream. A fresh card answers
			// 63C3 (three remaining); one burned elsewhere shows 63C2 or
			// less. The operator's one-shot pin-force overrides this.
			if (!s.pin_force && s.pin_count != null && s.pin_count < 3) {
				return log('err', sprintf('rsim %s: the card%s reports %d PIN attempts remaining — not entering (burned elsewhere?); wwandctl rsim %s pin-force to override',
					s.ref, s.card_iccid ? sprintf(' %s…', substr(iccid_digits(s.card_iccid), 0, 6)) : '', s.pin_count, s.ref));
			}

			let p = pin_of(s);

			if (!p) {
				// the card asks for a PIN and none is bound to it: say so
				// and touch nothing — a PIN we do not have is never guessed
				return log('err', sprintf('rsim %s: the card%s asks for its PIN and none is configured for it — not entered (a wwand_sim section or option pincode)',
					s.ref, s.card_iccid ? sprintf(' %s…', substr(iccid_digits(s.card_iccid), 0, 6)) : ''));
			}

			// the ledger key: the card where it is known, else the reader
			// it came through (an identity-less relay)
			let key = iccid_digits(s.card_iccid) || sprintf('reader:%s', s.cfg.reader);
			let refused = pin_ledger_of()[key];

			// a refused (card, PIN) pair is never tried again — not by this
			// session, not by the next one, not after a reboot. The session
			// latch stays UNSET: the block is per (card, pin), so a pin
			// that CHANGES gets its own one chance on the next power-up.
			// The operator's one-shot pin-force vouches past this too.
			if (refused?.pin == p.pin && !s.pin_force)
				return log('err', sprintf('rsim %s: the card%s asks for its PIN and the configured one was REFUSED before — not tried again; fix the pin, then `wwandctl rsim %s pin-clear`',
					s.ref, s.card_iccid ? sprintf(' %s…', substr(iccid_digits(s.card_iccid), 0, 6)) : '', s.ref));

			// The one-shot force: the operator explicitly asked for this
			// entry despite the guards (retry count, ledger). Consumed
			// HERE — where an entry is actually about to leave — so a
			// force that never reaches a send is not spent.
			if (s.pin_force) {
				s.pin_force = false;
				log('notice', sprintf('rsim %s: pin-force — the operator asked for this entry despite the guards', s.ref));
			}

			// the configured PIN changed since the refusal: the refused
			// pair is gone, the new one gets its one chance
			if (refused) {
				delete pin_ledger_of()[key];
				pin_ledger_save();
			}

			// 27.007 types <pin> as a string: quoted is the portable form.
			// Digits only — anything else in the config would end up inside
			// an AT command line
			if (!match(p.pin, /^[0-9]{4,8}$/))
				return log('err', sprintf('rsim %s: the configured PIN (%s) is not 4-8 digits — not entered', s.ref, p.from));

			// ONE entry, latched before the command leaves: whatever comes
			// back — OK, a refusal, nothing — this card power-up is done
			s.pin_done = epoch;
			s.pin_entering = true;
			s.pin_verify_refused = false;
			// what a VERIFY carrying this PIN sends: its digits in ASCII,
			// 'FF'-padded to 8 bytes (ETSI TS 102 221 9.5.1)
			s.pin_verify_data = substr(hexs(map(split(p.pin, ''), (c) => ord(c))) + 'FFFFFFFFFFFFFFFF', 0, 16);
			deps.modem_at(s.ref, sprintf('AT+CPIN="%s"', p.pin), (e2) => {
				s.pin_entering = false;

				if (e2) {
					// whatever it was, not again this session: the entry may
					// have reached the card
					s.pin_bad = true;

					// The card REFUSED it: CME 16 (incorrect password), CME 12
					// (the refusal spent the last attempt: PUK required), or
					// a VERIFY with our PIN answered 63Cx in the APDU stream.
					// Only that goes into the ledger, which blocks the pair
					// across reboots. A timeout, CME 3/14 or a bare ERROR (a
					// modem that wants another syntax) may never have reached
					// the card: recorded as refused, the right PIN would stay
					// blocked for good
					let refusal = (e2.error == 'cme' && (+e2.code == 16 || +e2.code == 12)) || s.pin_verify_refused;

					if (!refusal)
						return log('warn', sprintf('rsim %s: the PIN entry failed (%s) — the outcome is unknown; not tried again until the card is offered anew',
							s.ref, (e2.error == 'cme') ? sprintf('CME %s', e2.code) : e2.error));

					let l = pin_ledger_of();

					l[key] = { pin: p.pin, at: now(), count: +(l[key]?.count ?? 0) + 1 };
					pin_ledger_save();

					return log('err', sprintf('rsim %s: the card%s REFUSED the configured PIN (%s) — never tried again; fix the pin, then `wwandctl rsim %s pin-clear`',
						s.ref, s.card_iccid ? sprintf(' %s…', substr(iccid_digits(s.card_iccid), 0, 6)) : '',
						(e2.error == 'cme') ? sprintf('CME %s', e2.code) : 'VERIFY 63Cx', s.ref));
				}

				log('notice', sprintf('rsim %s: the card\'s PIN entered (AT+CPIN)', s.ref));

				// this pair is good; forget any older refusal of it
				if (pin_ledger_of()[key]) {
					delete pin_ledger_of()[key];
					pin_ledger_save();
				}

				// a modem that had stopped for want of a usable card takes
				// it from here (the core's dep; a modem mid-init ignores it)
				deps.retry_sim?.(s.ref);
			}, 10000);
		}, 10000);
	};

	let pin_offer = (s) => {
		let epoch = s.pin_epoch = +(s.pin_epoch ?? 0) + 1;

		// the modem's SIM manager needs a moment with the card before its
		// PIN state is there to ask about
		uloop.timer(PIN_SETTLE, () => ask(s, epoch, 0));
	};

	// the card's ATR to the modem, after it (re)powered or reset the card
	// Every card operation the modem asks for supersedes the ones before it:
	// a power-up still on its way when a power-down (or a disconnect) comes
	// in must not answer afterwards with an ATR the modem no longer wants.
	// The helper runs them in order; `card_gen` decides whose answer counts.
	// forward: card_up holds the modem's APDUs while its ICCID read runs
	let pump_apdu;

	// `ev` is the event that carries the ATR: card-reset, the answer to the
	// modem's power-up, unless offer_inserted reports the card inserted
	let card_up = (s, op, ev) => {
		let gen = ++s.card_gen;

		// commands for the card before the reset belong to the session it ended
		s.queue = [];

		s.rpc.call({ op: op }, (err, res) => {
			if (s.state == 'failed' || s.card_gen != gen)
				return;

			if (err || !bytes(res?.atr)) {
				log('warn', sprintf('rsim %s: card %s failed: %s', s.ref, op, err?.error ?? 'no ATR'));
				// the modem is connected to a card that is not there:
				// held again until one is powered (own_hold)
				s.card_failed = sprintf('%s: %s', op, err?.error ?? 'no ATR');
				return event(s, EV_CARD_ERROR, { error_cause: (err?.error == 'timeout') ? ERR_TIMEOUT : ERR_NO_LINK });
			}

			s.atr = res.atr;
			s.card_failed = null;
			s.state = 'powered';
			s.powered_at ??= now();

			// A reader that sends no info event (a phone relay, the BT
			// helper) gives the card no identity, and without one the core
			// never adopts the card: the modem stays REGISTERING with an
			// empty identity. The ICCID is read through the channel then.
			let m = deps.modem_of?.(s.ref)?.modem;
			let card = s.staged_card ?? m?.reader_card ?? { iccid: null, imsi: null };

			// the card's identity for this session: already published (the
			// reader's info event, an earlier session of the same reader),
			// or the channel read below fills it
			s.card_iccid ??= (card.iccid != null) ? sprintf('%s', card.iccid) : null;

			stage_card(s, card);

			// the card goes to the modem only once the read is done: the
			// modem's APDUs and ours share the card's basic channel, whose
			// current file is one per channel — a modem SELECT landing
			// between our SELECT and READ would make the READ answer from
			// the modem's file, and ours would move the modem's
			let offer = () => {
				// a card power-up is the offering the PIN rule keys on (the
				// card re-arms its PIN each time); nothing configured -> a no-op
				pin_offer(s);

				log('notice', sprintf('rsim %s: card %s, ATR %s', s.ref,
					(op == 'reset') ? 'reset' : 'powered up', s.atr));
				event(s, ev ?? EV_CARD_RESET, { atr: bytes(s.atr) });
			};

			if (card.iccid != null)
				return offer();

			// SELECT MF, SELECT EF-ICCID (2FE2), READ BINARY 10, then
			// SELECT MF again: a selected DF has no current EF (ISO/IEC
			// 7816-4 7.1.1), so the modem finds the card as an ATR leaves
			// it. Each step must answer 9000: after a card power cycle a
			// SELECT can fail, and a READ then answers from whatever file
			// was current — such a read once replaced a good identity
			// (HW-found 2026-11-22).
			let gone = () => s.state == 'failed' || s.card_gen != gen;
			let found = { iccid: null, imsi: null };
			let finish = () => {
				// only this read's hold: a later power-up runs its own
				if (s.reading == gen)
					s.reading = null;
				if (gone())
					return pump_apdu(s);

				if (found.iccid != null) {
					stage_card(s, { iccid: found.iccid, imsi: found.imsi ?? card.imsi ?? null });
					s.card_iccid = found.iccid;
					log('notice', sprintf('rsim %s: channel-read ICCID %s%s (through the reader)', s.ref, found.iccid,
						(found.imsi != null) ? sprintf(', IMSI %s…', substr(found.imsi, 0, 5)) : ''));
				}

				offer();
				pump_apdu(s);
			};

			// one command; cb(body) on 9000, cb(null, sw) otherwise. The
			// two T=0 procedure answers are followed once: 6Cxx (Le wrong,
			// xx the right one: ISO/IEC 7816-3 10.3.3) repeats the command
			// with xx, 61xx fetches the answer with GET RESPONSE.
			let tx;

			tx = (apdu, cb, followed) => s.rpc.call({ op: 'tpdu', data: apdu }, (e, r) => {
				if (gone())
					return finish();
				if (e)
					return cb(null, null);

				let d = uc(r?.data ?? '');
				let sw = substr(d, -4);

				// only a command that is just a header and Le (case 2,
				// ISO/IEC 7816-4 5.1): one with data must not lose it
				if (!followed && substr(sw, 0, 2) == '6C' && length(apdu) == 10)
					return tx(substr(apdu, 0, 8) + substr(sw, 2, 2), cb, true);
				if (!followed && substr(sw, 0, 2) == '61')
					return tx('00C00000' + substr(sw, 2, 2), cb, true);

				cb((sw == '9000') ? substr(d, 0, length(d) - 4) : null, sw);
			});

			let mf_again = () => tx('00A4000C023F00', () => finish());

			// EF-IMSI (6F07) lives in the USIM application, so the read
			// needs its AID first: EF-DIR (2F00, under the MF) holds one
			// record per application, a 61 template with the AID in tag
			// 4F (ETSI TS 102 221 13.1); the USIM's starts A0000000871002
			// (TS 101 220 annex E). The IMSI is then read like any EF. A
			// card with its PIN on answers that READ with 6982 (security
			// status not satisfied) until the PIN is verified — the ICCID
			// is published without it, as before.
			let read_imsi;

			read_imsi = (rec) => tx(sprintf('00B2%02X0400', rec), (body) => {
				// the 61 template's objects one by one (short lengths: a
				// template is at most a few dozen bytes), the AID is tag 4F
				let id = null;

				if (body != null && substr(body, 0, 2) == '61') {
					let end = 4 + hex(substr(body, 2, 2)) * 2;

					for (let o = 4; o + 4 <= end && o + 4 <= length(body); ) {
						let tag = substr(body, o, 2), n = hex(substr(body, o + 2, 2)) * 2;

						if (tag == '4F') {
							id = (n >= 14 && o + 4 + n <= length(body)) ? substr(body, o + 4, n) : null;
							break;
						}
						o += 4 + n;
					}
				}

				if (id == null || substr(id, 0, 14) != 'A0000000871002')
					return (length(body ?? '') > 0 && rec < 4) ? read_imsi(rec + 1) : mf_again();

				tx(sprintf('00A4040C%02X%s', length(id) / 2, id), (b1) => {
					if (b1 == null)
						return mf_again();

					tx('00A4000C026F07', (b2) => {
						if (b2 == null)
							return mf_again();

						tx('00B0000009', (b3) => {
							// TS 31.102 4.2.2: a length byte, then the
							// digits in swapped BCD; the first nibble
							// is the parity/type, not a digit
							let l = (b3 != null && length(b3) >= 18) ? hex(substr(b3, 0, 2)) : 0;

							if (l >= 1 && l <= 8) {
								let raw = substr(b3, 2, l * 2), digits = '';

								for (let i = 0; i < length(raw); i += 2)
									digits += substr(raw, i + 1, 1) + substr(raw, i, 1);

								// the type is 001 (IMSI) with the parity bit above
								// it: 1 for an even, 9 for an odd number of digits
								let pty = substr(digits, 0, 1);

								digits = replace(substr(digits, 1), /F+$/, '');

								if ((pty == '1' || pty == '9') && match(digits, /^[0-9]{6,15}$/) &&
								    (length(digits) % 2 == 1) == (pty == '9'))
									found.imsi = digits;
							}

							mf_again();
						});
					});
				});
			});

			let read_iccid = () => tx('00A4000C023F00', (b0) => {
				if (b0 == null)
					return mf_again();

				tx('00A4000C022FE2', (b1) => {
					if (b1 == null)
						return mf_again();

					tx('00B000000A', (hexv) => {
						if (hexv == null || length(hexv) < 20)
							return mf_again();

						// EF-ICCID is 10 swapped-BCD bytes, 'F'-padded, with no
						// length byte (ETSI TS 102 221 13.2): 98 44 05 21 43 65
						// 87 09 21 F3 is 8944501234567890123
						let raw = substr(hexv, 0, 20);
						let iccid = '';

						for (let i = 0; i < length(raw); i += 2)
							iccid += substr(raw, i + 1, 1) + substr(raw, i, 1);

						iccid = replace(iccid, /F+$/, '');

						if (!match(iccid, /^[0-9]{18,20}$/)) {
							log('warn', sprintf('rsim %s: the EF-ICCID read answered something that is not an ICCID (%s...) — the identity is not published',
								s.ref, substr(iccid, 0, 6)));
							return mf_again();
						}

						found.iccid = iccid;

						// the IMSI from the reader wins when it sent one
						if (card.imsi != null)
							return mf_again();

						tx('00A4000C022F00', (b2) => (b2 == null) ? mf_again() : read_imsi(1));
					});
				});
			});

			// held apart from `busy`, which is the APDU pump's own: the
			// read must not depend on how the pump uses it
			s.reading = gen;
			read_iccid();
		});
	};

	// The other way to give the modem its card, for a firmware that loops on
	// the first: the Quectel EG06-E (EG06ELAR04A04M4G, UIM Remote 1.0,
	// HW-observed 2026-12-23; EG06ELAR03A07M4G in ddimension/wwand-rsim#4)
	// connects on connection-available, asks for a power-up, and answers
	// every card-reset with the next power-up, never an APDU. No ATR, delay
	// or wakeup flag changes that, in MBIM or QMI mode. What it takes is the
	// service's RESET, connection-available again, and the card reported
	// inserted WITH its ATR: it then reads the card and registers, with no
	// CONNECT_IND in between. It cannot be the first way: on the RG650E the
	// RESET drops the calling client and the next EVENT fails with
	// QMI_ERR_INTERNAL (HW-observed 2026-09-26), and both modems report the
	// same service version (1.0), so only the loop tells them apart.
	let offer_inserted = (s) => {
		s.inserted_offer = true;
		// a power-up answer still on its way belongs to the loop; a
		// power-down or disconnect while this runs supersedes it in turn
		let gen = ++s.card_gen;
		s.queue = [];
		log('notice', sprintf('rsim %s: the modem asks for the card %d times without using it — offering it anew: service reset, the card inserted with its ATR',
			s.ref, s.power_ups));

		let gone = () => s.state == 'failed' || sessions[s.ref] != s || s.card_gen != gen;

		s.client.request('RESET', {}, (e) => {
			if (gone())
				return;
			if (e)
				log('warn', sprintf('rsim %s: the service reset failed: %J', s.ref, e));

			event(s, EV_CONN_AVAILABLE, null, (e2) => {
				if (gone())
					return;
				if (e2)
					return fail(s, sprintf('the modem refused the renewed offer: %J', e2));

				card_up(s, 'power_up', EV_CARD_INSERTED);
			});
		}, { no_recovery: true });
	};

	// APDUs go to the card one at a time, in the order the modem sent them
	pump_apdu = (s) => {
		if (s.busy || s.reading != null || !length(s.queue) || s.state == 'failed' || !s.rpc)
			return;

		let a = shift(s.queue);

		// queued for a card session that has ended since
		if (a.gen != s.card_gen)
			return pump_apdu(s);

		let t0 = clock(true);
		let elapsed_ms = () => {
			let t1 = clock(true);

			return int((t1[0] - t0[0]) * 1000 + (t1[1] - t0[1]) / 1000000);
		};

		// an answer that comes back after the modem powered the card down or
		// disconnected belongs to a card session that no longer exists
		let gen = a.gen;

		s.busy = true;
		s.rpc.call({ op: 'tpdu', data: hexs(a.command) }, (err, res) => {
			s.busy = false;

			if (s.state == 'failed')
				return;

			if (s.card_gen != gen)
				return pump_apdu(s);

			let resp = err ? null : bytes(res?.data);
			let ms = elapsed_ms();

			if (resp == null || length(resp) < 2) {
				// with the reader's detail: over a lending modem that is the
				// QMI error of its SEND_APDU, the one thing to know
				log('warn', sprintf('rsim %s: apdu %d (INS %02X) failed on the card: %s%s (command %s)', s.ref,
					a.apdu_id, a.command[1] ?? 0, err?.error ?? 'short response',
					(err?.detail != null) ? sprintf(' — %J', err.detail) : '', hexs(a.command)));
				s.client?.request('APDU', { status: 1, slot: s.cfg.slot, apdu_id: a.apdu_id },
					() => null, { no_recovery: true });
				event(s, EV_CARD_ERROR, { error_cause: (err?.error == 'timeout') ? ERR_TIMEOUT : ERR_UNKNOWN });
				return pump_apdu(s);
			}

			s.apdus++;
			s.last_sw = sprintf('%02X%02X', resp[length(resp) - 2], resp[length(resp) - 1]);

			// the modem uses the card: now its identity is the modem's
			if (s.apdus == 1 && s.staged_card)
				publish_card(s.ref, s.staged_card);
			log('debug', sprintf('rsim %s: apdu %d INS %02X -> SW %s, %d bytes, %d ms', s.ref,
				a.apdu_id, a.command[1] ?? 0, s.last_sw, length(resp) - 2, ms));

			// Track the card's remaining PIN attempts: every VERIFY (INS
			// 20) response carries them in SW 63CX (X = remaining). A
			// successful verify (9000) resets to 3 — the card is open.
			// P2 says WHICH password was verified — 00/01 is the (first)
			// PIN across both card generations (GSM 11.11 CHV1, TS 31.102
			// PIN1); 81 is the second (fixed dialing). A refused PIN2 says
			// nothing about OUR PIN's counter, so it is not tracked —
			// without the filter, a burned PIN2 elsewhere would block the
			// PIN1 entry here.
			if ((a.command[1] ?? 0) == 0x20 && (a.command[3] ?? 0) <= 1) {
				if (s.last_sw == '9000')
					s.pin_count = 3;
				else if (substr(s.last_sw, 0, 2) == '63') {
					// 63Cx: the count is the LOW NIBBLE of SW2 (63C1 = one
					// attempt left) — read as a NUMBER: hexdec() is a hex
					// to BINARY string function here, and the whole SW2
					// would read "C1" as 193 attempts
					s.pin_count = int(substr(s.last_sw, 3, 1), 16);

					// a VERIFY carrying the PIN we entered, while that entry
					// is out: the card refused it. Compared byte for byte —
					// a VERIFY of some other PIN (the modem's cached one)
					// says nothing about ours; one without data only asks
					// the count
					if (s.pin_entering && uc(hexs(slice(a.command, 5, 5 + (a.command[4] ?? 0)))) == s.pin_verify_data)
						s.pin_verify_refused = true;
				}
			}

			for (let seg in segments(resp))
				s.client?.request('APDU', { status: 0, slot: s.cfg.slot, apdu_id: a.apdu_id, ...seg },
					(e) => e ? log('warn', sprintf('rsim %s: modem refused apdu %d answer: %J', s.ref, a.apdu_id, e)) : null,
					{ no_recovery: true });

			pump_apdu(s);
		}, TPDU_TIMEOUT_MS);
	};

	let wire = (s) => {
		let c = s.client;
		// A session that has ended ignores its client: the modem still
		// indicates on it until the release completes (a power-down answers
		// our connection-unavailable), and the helper is already gone. An
		// exception in an indication handler ends the whole daemon
		// (HW-observed on 245, 2026-09-26: `rsim restart` killed wwand).
		let mine = (d) => (s.state != 'failed' && s.rpc != null && +(d?.slot ?? -1) == s.cfg.slot);

		c.on('CONNECT_IND', (d) => {
			if (!mine(d))
				return;

			s.state = 'connected';
			s.card_failed = null;
			s.modem_had = true;
			log('notice', sprintf('rsim %s: the modem connected to the remote card (slot %d)', s.ref, s.cfg.slot));
			card_up(s, 'power_up');

			// the modem now works on another card: wwand's card-change
			// process (the one a slot switch runs) forgets the local card —
			// identity, per-SIM override, eSIM caches — and re-reads this one
			if (!s.swapped) {
				s.swapped = true;
				deps.sim_changed?.(s.ref, 'remote SIM in use');
			}
		});
		c.on('DISCONNECT_IND', (d) => {
			if (!mine(d))
				return;

			// the card as well, not only our state: a Phoenix card would stay
			// released from reset and a PC/SC card held exclusively
			s.card_gen++;
			s.queue = [];
			s.rpc.call({ op: 'power_down' }, (err) => err
				? log('warn', sprintf('rsim %s: powering the card down failed: %s', s.ref, err.error ?? '?'))
				: null);
			s.state = 'waiting';
			s.card_failed = null;
			log('notice', sprintf('rsim %s: the modem disconnected from the remote card', s.ref));

			// It let go on its own: the card is gone from under its
			// registration, and with no fallback it must not carry on — nor
			// register anew — on the card in its own slot. The core parks
			// only a NEW registration; this one is still standing.
			if (fallbacks[s.ref] != 'local')
				park_radio(s.ref, 'the modem let go of its remote SIM', () => null);
		});
		c.on('CARD_POWER_UP_IND', (d) => {
			if (!mine(d))
				return;

			// once only: a modem that loops on the other way as well gives
			// up on its own, and a card it has used is no loop
			if (!s.apdus && !s.inserted_offer && ++s.power_ups >= LOOP_POWER_UPS)
				return offer_inserted(s);

			card_up(s, 'power_up');
		});
		c.on('CARD_RESET_IND', (d) => mine(d) ? card_up(s, (s.state == 'powered') ? 'reset' : 'power_up') : null);
		c.on('CARD_POWER_DOWN_IND', (d) => {
			if (!mine(d))
				return;

			s.card_gen++;
			s.queue = [];
			s.powered_at = null;
			s.rpc.call({ op: 'power_down' }, () => null);
			if (s.state == 'powered')
				s.state = 'connected';
			log('notice', sprintf('rsim %s: the modem powered the card down', s.ref));
		});
		c.on('APDU_IND', (d) => {
			if (!mine(d))
				return;

			push(s.queue, { apdu_id: d.apdu_id, command: d.command ?? [], gen: s.card_gen });
			pump_apdu(s);
		});
	};

	// A borrowed card's settings, as the lender dials it, become this
	// router's wwand_sim for that ICCID (origin rsim): kept for good, so the
	// next dial with that card — now or after a restart — uses them. One the
	// user wrote for the card is never touched (sim_upsert's rule).
	let keep_settings = (ref, iccid, sim) => {
		if (!deps.sim_upsert || !iccid || type(sim) != 'object' || sim.apn == null || sim.apn == '')
			return;

		let r = deps.sim_upsert(sprintf('%s', iccid), {
			apn: sim.apn, pdp_type: sim.pdp_type, auth: sim.auth,
			username: sim.username, password: sim.password,
		}, 'rsim');

		if (r?.written)
			log('notice', sprintf('rsim %s: the lender\'s settings for card %s (APN %s, from its %s) kept as %s',
				ref, iccid, sim.apn, (sim.source == 'interface') ? 'interface' : 'SIM entry', r.section));
		else if (r?.reason == 'foreign')
			log('debug', sprintf('rsim %s: card %s has a wwand_sim of its own here (%s) — the lender\'s settings are not used',
				ref, iccid, r.section));
	};

	let start_session = (ref, cfg) => {
		let s = new_session(ref, cfg);

		sessions[ref] = s;

		// the configuration is wrong, and trying again does not make it right
		if (cfg.donor?.ref == ref)
			return fail(s, 'a modem cannot lend its card to itself', true);

		// defined before the card channel exists: a donor card can report its
		// end synchronously (no such modem), during its own construction
		let on_card_event, on_card_exit;

		on_card_event = (ev) => {
			if (s.state == 'failed')
				return;

			// what the reader is (sysfs, USB, the phone, the modem lending
			// its card): sent once after the open, kept for the status
			if (ev.event == 'info') {
				let i = { ...ev };

				delete i.event;
				// the lending router's settings for the card: kept here as
				// its wwand_sim, not in the status (the password)
				delete i.sim;
				s.reader_info = i;

				// the reader's card identity, for the core: the modem's own
				// identity reads (UIM EF, DMS cache, AT) cannot see a card
				// that rides a reader session — it never appears in the
				// modem's UIM slots (`wwandctl slots` shows the active remote
				// slot as absent while its APDU session runs; RG502Q-EA,
				// 2026-11-14). sim.uc's unlock and read_identity adopt it.
				stage_card(s, { iccid: i.iccid ?? null, imsi: i.imsi ?? null });
				s.card_iccid = (i.iccid != null && i.iccid != '') ? sprintf('%s', i.iccid) : s.card_iccid;

				keep_settings(ref, ev.iccid, ev.sim);
				return;
			}

			if (ev.event == 'removed') {
				log('notice', sprintf('rsim %s: card removed from the reader', ref));
				s.atr = null;
				// the next card is not this one: its identity — and the PIN
				// bound to it — start over
				s.card_iccid = null;
				s.staged_card = null;
				publish_card(ref, null);
				// nothing for that card is answered any more; the modem
				// stays connected and powers the next card up itself
				s.card_gen++;
				s.queue = [];
				s.powered_at = null;
				if (s.state == 'powered')
					s.state = 'connected';
				event(s, EV_CARD_REMOVED);
			}
			else if (ev.event == 'inserted') {
				// the service takes card-inserted only WITH the ATR: without
				// it the request falls through every branch of its event
				// decoder and is refused as malformed (QMI error 1,
				// HW-observed on the RG650E, 2026-09-26)
				log('notice', sprintf('rsim %s: card inserted in the reader', ref));

				// The modem is not on the remote card (offered and not yet
				// connected, or disconnected): it runs on its own card, and
				// telling it about ours — or wiping its identity — would be
				// wrong. It powers the card up itself when it connects.
				if (s.state != 'connected' && s.state != 'powered')
					return;

				let gen = ++s.card_gen;

				s.rpc.call({ op: 'power_up' }, (err, res) => {
					if (s.state == 'failed' || s.card_gen != gen || err || !bytes(res?.atr))
						return;

					s.atr = res.atr;
					s.card_failed = null;
					s.state = 'powered';
					event(s, EV_CARD_INSERTED, { atr: bytes(s.atr) });

					// it may be another card than the one taken out: the
					// modem forgets the old one's identity and reads this one
					deps.sim_changed?.(ref, 'card inserted in the reader');
				});
			}
		};

		on_card_exit = (why, hold) => {
			if (s.state == 'failed')
				return;

			fail(s, (why == 'timeout') ? 'the card reader stopped answering'
			      : (why == 'exit') ? 'the card reader helper exited'
			      : why, hold);
		};

		// a modem here lends its card: what is known about it is the
		// daemon's own view of that modem
		if (cfg.donor) {
			let dm = deps.modem_of?.(cfg.donor.ref)?.modem;
			let inf = dm?.info ?? {};

			s.reader_info = { backend: 'donor', reader: cfg.donor.ref, mode: cfg.donor.mode,
			                  modem_manufacturer: inf.manufacturer, modem_model: inf.model,
			                  modem_revision: inf.revision, iccid: inf.iccid };
			// Not for a sponsor on THIS router: its card's wwand_sim applies
			// to both modems as it is, and a copy of the sponsor's interface
			// settings would outrank that interface for the sponsor itself
			// once it has its card back — a later edit of its APN silently
			// overridden (found by audit, 2026-09-27).
		}

		// Three steps: the modem's UIM Remote client, the card from the
		// source, the offer to the modem.
		let with_client = (then) => deps.qmi_client(ref, UIMRMT, (qerr, c) => {
			if (s.state == 'failed' || sessions[ref] != s) {
				if (c)
					deps.qmi_release(ref, c);
				return;
			}

			if (qerr && index([ 'not_ready', 'no_modem', 'cancelled' ], qerr.error) >= 0)
				return soft(s, sprintf('the modem is not ready for a UIM Remote client (%s)', qerr.error));

			if (qerr)
				return fail(s, (qerr.error == 'service_unavailable')
					? 'the modem does not offer UIM Remote — switch it on with `wwandctl rsim enable` and reset the modem'
					: sprintf('no UIM Remote client (%s)', qerr.error ?? '?'));

			s.client = c;
			then();
		});

		let with_card = (then) => {
			s.rpc = cfg.donor ? donor_card(deps, cfg.donor.ref, cfg.donor, on_card_event, on_card_exit, log)
			                  : helper_rpc(open, helper_argv(cfg, helper_path(), deps.ssh_sys), on_card_event, on_card_exit, log);

			if (!s.rpc)
				return fail(s, sprintf('cannot start %s', helper_path()));

			s.rpc.call({ op: 'power_up' }, (err, res) => {
				if (s.state == 'failed')
					return;

				// A helper that exits before answering never reached a card: the
				// reader is missing, busy or not permitted (its own message is
				// in the log). Only an answer without an ATR means "no card".
				if (err?.error == 'helper_exit' || err?.error == 'timeout')
					return fail(s, sprintf('cannot use the reader %s (%s; the helper\'s reason is in the log)',
						cfg.reader, err.error));

				if (err || !bytes(res?.atr))
					return fail(s, sprintf('no card in %s (%s)', cfg.reader, err?.error ?? 'no ATR'));

				s.atr = res.atr;
				then();
			}, (index([ 'bt:', 'at:' ], substr(cfg.local_reader ?? '', 0, 3)) >= 0 ||
			    substr(cfg.local_reader ?? '', 0, 6) == 'rspro:' || cfg.proxy)
				? BT_FIRST_TIMEOUT_MS : null);
		};

		let offer = () => {
			wire(s);

			// NO RESET first. The service's RESET handler runs its own
			// disconnect callback on the calling client, which takes that
			// client out of its registry — the next EVENT then finds no
			// client and fails with QMI_ERR_INTERNAL (HW-observed on the
			// RG650E, 2026-09-26: error 3 on connection-available right
			// after RESET). What a previous client of ours left behind is
			// cleared when its CID is released, which runs the same
			// disconnect.
			s.offered = true;
			event(s, EV_CONN_AVAILABLE, null, (e) => {
				// stopped while the offer was on its way: its answer
				// must neither revive the session nor clear its backoff
				if (s.state == 'failed' || sessions[ref] != s)
					return;

				if (e?.error == 'cancelled')
					return soft(s, 'the modem tore the client down during the offer');

				if (e)
					return fail(s, sprintf('the modem refused the remote card: %J', e));

				delete notes[ref]?.soft;

				s.state = 'waiting';
				// the failure count is NOT cleared here: a reader that
				// offers and then fails every time would never back off.
				// A session that has worked for a minute clears it (tick).
				note(ref, { retry_at: null, last_error: null });
				log('notice', sprintf('rsim %s: remote card offered to the modem (slot %d, reader %s, ATR %s)',
					ref, cfg.slot, cfg.reader, s.atr));

				// Nothing more until the modem connects (CONNECT_IND):
				// then the card is powered and its ATR goes as card-reset.
				// That is the sequence proven on the RG650E (2026-09-26);
				// a card-inserted here, without the ATR, is refused.
			});
		};

		// A reader here: the card first — without one, the modem is not even
		// asked for the service. A LENT card (a sponsor here, a modem of
		// another router): the client first — getting one costs nothing,
		// while the lending parks the lender's radio, and a start that then
		// found no client (an MBIM modem whose QMI passthrough was not up)
		// did that on every retry for nothing (HW-seen on the GL-X3000,
		// 2026-09-27).
		// the modem on the remote card's physical slot first (switched,
		// above); a switch ends this attempt, the next one finds the slot right
		let ensure_slot = (go) => {
			if (type(deps.sim_slots) != 'function' || type(deps.sim_switch_slot) != 'function')
				return go();

			deps.sim_slots(ref, (e, r) => {
				if (s.state == 'failed' || sessions[ref] != s)
					return;

				let list = e ? [] : (r?.slots ?? []);
				let want = cfg.slot;
				let has = filter(list, (x) => +x.physical == want && !x.inferred)[0];
				let cur = filter(list, (x) => x.active)[0];

				// one slot, an unreadable list, or no such slot: as before
				if (!has || !cur || length(list) < 2)
					return go();

				slot_ok[ref] = want;

				if (+cur.physical == want) {
					// already there and no record: a daemon that restarted after
					// moving it. The slot to go back to is the configured one
					let own = +(deps.modem_of?.(ref)?.modem?.config?.sim_slot ?? 0);

					if (!switched[ref] && own > 0 && own != want &&
					    filter(list, (x) => +x.physical == own && !x.inferred)[0])
						switched[ref] = { from: own, to: want };

					return go();
				}

				log('notice', sprintf('rsim %s: the modem runs on physical slot %d and the remote card is offered on slot %d, which it uses only from that slot — switching it to slot %d while the remote card is in use',
					ref, +cur.physical, want, want));
				// a second move (rsim_slot changed) keeps where it all began
				let before = switched[ref];

				switched[ref] = { from: before?.from ?? +cur.physical, to: want };
				deps.sim_switch_slot(ref, want, (e2) => {
					if (s.state == 'failed' || sessions[ref] != s)
						return;
					if (e2) {
						// the modem did not move: what it ran on before still holds
						if (before)
							switched[ref] = before;
						else
							delete switched[ref];
						log('warn', sprintf('rsim %s: switching to slot %d failed: %J — offering the remote card anyway', ref, want, e2));
						return go();
					}
					soft(s, sprintf('switched the modem to physical slot %d for the remote card', want));
				});
			});
		};

		if (cfg.donor || cfg.proxy)
			ensure_slot(() => with_client(() => with_card(offer)));
		else
			ensure_slot(() => with_card(() => with_client(offer)));
	};

	// polite: tell the modem the card is gone and the connection with it, so
	// it goes back to its own SIM; `polite` false after a failure where the
	// client may be what failed.
	// park: the configuration still assigns a remote SIM (a failure, a
	// restart, another reader, the daemon's exit — not the remote SIM
	// switched off). A modem on the remote card then has its radio parked
	// BEFORE it hears that the card goes (park_radio): without a fallback it
	// stays off (own_hold); with rsim_fallback local the hold ends once the
	// modem has let go, and the core wakes it on its own card. At the
	// daemon's exit nothing wakes it: without a fallback it stays off until
	// the next start, whose init hold keeps it so until the remote card is
	// connected — rather than dropping off the network with the card and
	// registering on its own one unattended. With local, stop() passes no
	// park: parked there it would stay off, which that option rules out.
	stop_session = (s, polite, park) => {
		if (sessions[s.ref] == s)
			delete sessions[s.ref];

		let was = s.state;

		s.state = 'failed';
		s.queue = [];

		// the reader card is gone: withdraw the identity published for it,
		// or the core would keep adopting a card the modem no longer has
		publish_card(s.ref, null);

		let c = s.client;

		s.client = null;


		// the modem goes back to its own card: the same card-change process
		// as on the way in, once the modem has let go of ours
		let back = () => {
			if (s.swapped) {
				s.swapped = false;
				deps.sim_changed?.(s.ref, 'remote SIM off, own card back');
			}
		};

		// a client that never offered a card (the source failed first):
		// nothing to tell the modem, only its CID to give back
		if (c && !c.destroyed && !s.offered) {
			deps.qmi_release(s.ref, c);
			c = null;
		}

		if (c && !c.destroyed) {
			stopping[s.ref] = s;

			let rel = () => {
				deps.qmi_release(s.ref, c);
				back();

				if (stopping[s.ref] == s)
					delete stopping[s.ref];
				if (withdrawing[s.ref] && !stopping[s.ref])
					delete withdrawing[s.ref];
			};

			let withdraw = () => {
				if (c.destroyed)
					return rel();

				if (polite && was != 'starting') {
					c.request('EVENT', { info: { event: EV_CARD_REMOVED, slot: s.cfg.slot } }, () =>
						c.request('EVENT', { info: { event: EV_CONN_UNAVAILABLE, slot: s.cfg.slot } }, () => rel(),
							{ no_recovery: true, timeout: 3000 }),
						{ no_recovery: true, timeout: 3000 });
				}
				else {
					c.request('EVENT', { info: { event: EV_CONN_UNAVAILABLE, slot: s.cfg.slot } }, () => rel(),
						{ no_recovery: true, timeout: 3000 });
				}
			};

			// on the remote card (connected; powered or power-cycling it)
			if (park && (was == 'connected' || was == 'powered')) {
				withdrawing[s.ref] = true;
				park_radio(s.ref, 'its remote SIM goes away', withdraw);
			}
			else
				withdraw();
		}

		let r = s.rpc;

		s.rpc = null;
		r?.close();

		// a donor link hands its card back asynchronously — the close above
		// starts it; until it is done the donor is still taken (tick claim
		// check), its radio still held, and the daemon's exit waits (busy)
		if (r?.busy?.())
			push(draining, { ref: s.ref, cfg: s.cfg, rpc: r });
	};

	return {
		// every 10 s per modem (plugins.uc): bring the session in line with
		// the configuration and the modem's life
		tick: (ref, ext) => {
			// the PIN the card may ask for (option pincode, the modem's own —
			// the core's unlock never sees this card, so it is entered here)
			pins[ref] = ext?.pincode ?? null;

			let rs = resolve(ext);
			let cfg = rs.cfg;
			let s = sessions[ref];
			let fb = fallback_of(ext);

			fallbacks[ref] = fb.mode;
			if (fb.bad != null && fallback_warned[ref] !== fb.bad)
				log('warn', sprintf('rsim %s: rsim_fallback \'%s\' is not off or local — taken as off: the radio stays off while the remote SIM is not connected', ref, fb.bad));
			fallback_warned[ref] = fb.bad;

			draining = filter(draining, (d) => d.rpc.busy());

			// once per modem object: has its UIM the SIM Access service? Only
			// a modem on its own card can lend one — and one that is being
			// offered a remote card must hear nothing else first
			let mo = deps.modem_of?.(ref)?.modem;

			// Offered, powered, not one command served, and registered on a
			// card whose ICCID is not the remote one's: the modem went back
			// to its own card. It does so silently — the session stays
			// "powered" and own_hold() keeps the radio on, whatever the
			// fallback says (Quectel EG06-E, EG06ELAR04A04M4G, after the
			// renewed offer, MBIM and QMI mode, 2026-12-25; wwand-rsim#4).
			// A failure like any other: the identity is withdrawn, the
			// fallback decides about the radio below, and it is retried
			// with backoff. Only a registration made during this session
			// counts (the modem was seen unregistered first): the identity
			// on the modem object can be the previous card's until the modem
			// registers anew and the core reads it again. Zero commands is
			// what makes it safe: no modem registers on a card it has not
			// read (EF-IMSI, AUTHENTICATE), so with none served the
			// registration cannot be on the remote card, whatever the stale
			// identity says.
			if (s && !registered(ref))
				s.seen_unregistered = true;

			if (s && s.seen_unregistered && s.state == 'powered' && !s.apdus && registered(ref) &&
			    iccid_differs(mo?.info?.iccid, s.card_iccid)) {
				let own = replace(sprintf('%s', mo.info.iccid), /[^0-9]/g, '');

				fail(s, sprintf('the modem registered on its own card (ICCID …%s), not on the remote one — no command reached the remote card',
					substr(own, length(own) - 4)));
				s = sessions[ref];
			}

			if (!cfg && !s && mo && sap_asked[ref] !== mo && mo.state == 'READY' && deps.qmi_client) {
				sap_asked[ref] = mo;
				deps.qmi_client(ref, { service: 0x0B, messages: UIM_SAP.messages }, (qe, qc) => {
					if (qe || !qc)
						return;
					qc.request('SAP_CONNECTION', { conn: { op: 2, slot: 1 } }, (se) => {
						deps.qmi_release(ref, qc);
						// 71 INVALID_QMI_COMMAND: no SAP in this firmware
						sap_known[ref] = !(se?.error == 'qmi' && se?.code == 71);
					}, { no_recovery: true, timeout: 5000 });
				});
			}

			// a card switched to for a lend goes back once no lend of it runs
			// any more — or when the proxy never opened one
			let ls = lend_switch[ref];

			if (ls && ls.state == 'ready' && !lent_now(ref) &&
			    (ls.used || now() - ls.since >= LEND_SWITCH_UNUSED_S))
				to_restoring(ls);
			// abandoned on the way there: the proxy gave up or died
			if (ls && ls.state == 'switching' && !ls.busy && now() - (ls.touched ?? ls.since) >= LEND_SWITCH_LEASE_S)
				to_restoring(ls);
			if (ls && ls.state == 'restoring')
				lend_switch_back(ref);

			// a card lent to another router: its proxy must still be there
			for (let id, l in lends) {
				if (l.ref != ref)
					continue;

				if (l.ended) {
					if (now() - l.ended >= LEND_KEEP_S)
						delete lends[id];
					continue;
				}

				if (!pid_alive(l.pid))
					end_lend(l, 'the proxy process is gone');
				else
					l.card.check();
			}

			// Held off its own card (own_hold) but registered on it: the core
			// parks only at a new registration or an interface bring-up, so a
			// remote SIM configured while the modem is online, or one the
			// modem let go of without registering anew, left it on its local
			// card. Parked here; the core wakes it once the hold is gone.
			// A modem that cannot be parked (`unsupported`: no set_opmode,
			// an MBIM modem before wwand's MBIM backend has one) is not asked
			// again every tick — only once it is a new modem object (a
			// restart, an upgraded daemon). Other failures back off.
			let pk = park_state[ref];

			if (pk && pk.modem !== mo)
				pk = park_state[ref] = null;

			if (deps.modem_radio && !parking[ref] && registered(ref) && !pk?.unsupported
			    && !(pk?.retry_at && now() < pk.retry_at)) {
				let why = own_hold(ref, ext);

				if (why) {
					parking[ref] = true;
					log('notice', sprintf('rsim %s: registered on its own card although %s — switching its radio off', ref, why));
					deps.modem_radio(ref, false, (e) => {
						delete parking[ref];

						if (!e)
							return delete park_state[ref];

						let st = park_state[ref] ?? { modem: mo, fails: 0 };

						st.modem = mo;
						st.fails++;
						park_state[ref] = st;

						if (e?.error == 'unsupported') {
							st.unsupported = true;
							return log('warn', sprintf('rsim %s: its radio cannot be switched off here (%J) — it stays on its own card; not tried again until the modem restarts', ref, e));
						}

						let wait = BACKOFF_MIN;

						for (let i = 1; i < st.fails && wait < BACKOFF_MAX; i++)
							wait *= 2;
						st.retry_at = now() + ((wait > BACKOFF_MAX) ? BACKOFF_MAX : wait);
						log('warn', sprintf('rsim %s: switching the radio off failed: %J — trying again in %d s', ref, e, st.retry_at - now()));
					});
				}
			}

			// a hold is for the configuration that failed; a changed one
			// (another slot, another mode) is tried afresh
			if (!s && notes[ref]?.hold && (!cfg || notes[ref].hold_key != sprintf('%J', cfg)))
				delete notes[ref];

			// a new configuration starts on a later tick, once the old
			// session has let go (stopping): its card-removed and
			// connection-unavailable must not reach the modem after the
			// new offer
			if (s && (!cfg || s.key != sprintf('%J', cfg))) {
				log('notice', sprintf('rsim %s: %s', ref, cfg ? 'reader configuration changed' : 'remote card switched off'));
				stop_session(s, true, !!cfg);
				delete notes[ref];
				return;
			}

			// the modem restarted under us: its teardown destroyed the client
			if (s && s.client && s.client.destroyed) {
				log('notice', sprintf('rsim %s: the modem restarted — offering the remote card again', ref));
				stop_session(s, false);
				return;
			}

			// the lending modem restarted (the link ends and is retried), or
			// its radio came back on (parked again) — donor_card check()
			if (s && s.rpc?.check && s.rpc.check())
				return;

			// a session that has worked for a minute is proof enough: the
			// next failure starts the backoff from the bottom again
			if (s && s.state == 'powered' && s.powered_at != null && now() - s.powered_at >= 60 && notes[ref]?.failures)
				note(ref, { failures: 0 });

			// back to the slot the modem ran on before its remote card took it
			// over: no remote card wanted any more, or a failed one waiting for
			// its retry (or held) with rsim_fallback local — the local card is
			// the way out meanwhile. The next session switches again.
			if (switched[ref] && !s && !stopping[ref] && (!cfg || (fb.mode == 'local' &&
			    (notes[ref]?.hold || (notes[ref]?.retry_at != null && now() < notes[ref].retry_at)))))
				restore_slot(ref);

			if (!cfg || s || stopping[ref])
				return;

			// one reader, one modem: whoever holds it keeps it — including a
			// session still letting go, which holds it until it has
			let claim = claim_of(cfg);
			let holders = [];

			for (let other, os in sessions)
				push(holders, [ other, os ]);
			for (let other, os in stopping)
				push(holders, [ other, os ]);
			for (let d in draining)
				push(holders, [ d.ref, { state: 'draining', cfg: d.cfg } ]);

			for (let h in holders)
				if ((h[0] != ref || h[1].state == 'draining') && (h[1].state != 'failed' || stopping[h[0]] == h[1])
				    && claim_of(h[1].cfg) == claim) {
					note(ref, { conflict: (h[1].state == 'draining')
						? sprintf('%s: the previous link is still being handed back', cfg.reader_name ?? cfg.reader)
						: (rspro_claim(cfg) && (h[1].cfg.reader_name ?? h[1].cfg.reader) != (cfg.reader_name ?? cfg.reader))
						? sprintf('%s: modem %s is client %s at that SIM bank already — give each modem its own client id (option client, or rsim_rspro_client)',
							cfg.reader_name ?? cfg.reader, h[0], cfg.rspro_client ?? '0:0')
						: sprintf('%s is in use by modem %s', cfg.reader_name ?? cfg.reader, h[0]) });
					return;
				}

			// nor while its card, or the one it would use, is lent to
			// another router
			let lent = lend_of(ref) ?? (cfg.donor ? lend_of(cfg.donor.ref) : null);

			if (lent) {
				note(ref, { conflict: sprintf('the card of %s is lent to %s', lent.ref, lent.client) });
				return;
			}

			// a modem cannot use a card it is lending out itself
			for (let other, os in sessions)
				if (os.state != 'failed' && os.cfg.donor?.ref == ref) {
					note(ref, { conflict: sprintf('this modem lends its card to %s', other) });
					return;
				}

			// nor lend a card that is not its own: a donor on a remote card
			// would pass on a card that already has a user
			if (cfg.donor && sessions[cfg.donor.ref] && sessions[cfg.donor.ref].state != 'failed') {
				note(ref, { conflict: sprintf('%s uses a remote card itself and cannot lend one', cfg.donor.ref) });
				return;
			}

			if (notes[ref]?.conflict)
				delete notes[ref].conflict;

			if (notes[ref]?.hold || (notes[ref]?.retry_at && now() < notes[ref].retry_at))
				return;

			// Its QMI services must be up before a UIM Remote client can be
			// had; before that a start would spawn the reader every ten
			// seconds for nothing. With a card missing the modem stops in
			// SIM_BLOCKED — the state a remote card is most wanted in.
			let m = deps.modem_of?.(ref)?.modem;

			if (!m || index(READY_FOR_REMOTE, m.state) < 0)
				return;

			// ...and so must the SPONSOR's, which is parked and lends through
			// them: started while it is still coming up (a daemon restart),
			// the park had no client and refused the whole lending for good
			// (HW-seen on 245 with the E392, 2026-09-27)
			if (cfg.donor && cfg.donor.ref != ref) {
				let dm = deps.modem_of?.(cfg.donor.ref)?.modem;

				if (!dm || index(READY_FOR_REMOTE, dm.state) < 0)
					return;
			}

			start_session(ref, cfg);
		},

		// plugins.uc at_init: allow this modem to lend its card over the SIM
		// Access Profile — a Qualcomm modem (QMI, or MBIM with its QMI
		// passthrough) whose UIM is not known to lack SAP, from a vendor whose
		// EFS command is known. Off with `option rsim_sap_auto '0'`.
		at_init: (ref, ext, info) => {
			if (ext?.rsim_sap_auto == '0' || ext?.rsim_sap_auto === false)
				return [];
			if (info?.protocol != 'qmi' && info?.protocol != 'mbim')
				return [];
			if (sap_known[ref] === false)
				return [];

			for (let w in SAP_EFS_WRITERS)
				if (match(info?.manufacturer ?? '', w.manufacturer))
					return [ { ...w.step } ];

			return [];
		},

		// Why a modem's radio must stay off (plugins.uc radio_hold): it lends
		// its card, or waits for its remote one — and an interface bring-up
		// must not switch it back on.
		// the physical slot the modem must run on while its remote card is in
		// use (switched, above) — asserted by the core at every bring-up
		// Answered while a remote card is WANTED, not only while a session
		// object exists: a modem reset ends the session ("the modem restarted
		// — offering the remote card again") and the next one starts a tick
		// later, and the bring-up in between asserted option sim_slot — the
		// slot switched 1 -> 2 -> 1 on every reset (NR7101, 2026-11-21).
		// Not answered while a failed card waits for its retry, or is held,
		// with rsim_fallback local: the local card is the way out then.
		sim_slot: (ref, ext) => {
			let cfg = resolve(ext).cfg;

			if (!cfg || slot_ok[ref] != cfg.slot)
				return null;

			if (fallback_of(ext).mode == 'local' && !sessions[ref] &&
			    (notes[ref]?.hold || (notes[ref]?.retry_at != null && now() < notes[ref].retry_at)))
				return null;

			return { slot: cfg.slot, why: sprintf('the remote card is offered on slot %d, which the modem uses only from physical slot %d', cfg.slot, cfg.slot) };
		},

		radio_hold: (ref, ext) => {
			for (let other, os in sessions)
				if (os.state != 'failed' && os.cfg.donor?.ref == ref)
					return sprintf('its card is lent to %s', other);

			let l = lend_of(ref);

			if (l)
				return sprintf('its card is lent to %s', l.client);

			// still on its way back
			for (let d in draining)
				if (d.cfg.donor?.ref == ref && d.rpc.busy())
					return sprintf('its card is being handed back from %s', d.ref);

			// CONFIGURED as a sponsor, whether a link stands right now or not.
			// The hold has to stand from the daemon's first moment: after a
			// restart there is no session yet, and a sponsor that registers
			// meanwhile does so with a card another modem is about to use
			// (the core parks any registration while this answers). A modem
			// set up as another's SIM source is that modem's, for good.
			for (let other, sec in modem_sections()) {
				if (other == ref)
					continue;

				let rs = resolve(sec);

				if (rs.cfg?.donor?.ref == ref)
					return sprintf('it is the SIM sponsor of %s', other);
			}

			// ...and a modem waiting for its own remote SIM: else it
			// registers, and dials, with the card in its own slot
			return own_hold(ref, ext);
		},

		// Where the modem's active card really is (plugins.uc card_source),
		// for wwand's SIM inventory: the reader, or the lending modem, while
		// the modem is on the remote card — and nothing otherwise, so a card
		// the modem reads before the link is up stays filed under the modem.
		card_source: (ref, ext) => {
			let s = sessions[ref];

			if (!s || (s.state != 'powered' && s.state != 'connected'))
				return null;

			return s.cfg.reader_name ?? (s.cfg.donor ? sprintf('modem %s', s.cfg.donor.ref) : s.cfg.reader);
		},

		// One row for the modem's status page (plugins.uc plugins_status):
		// polled every second, so built from what is already known — no I/O.
		status: (ref, ext) => {
			let rs = resolve(ext);
			let cfg = rs.cfg;

			if (rs.error)
				return { label: 'remote SIM', text: rs.error, level: 'error' };

			// a PIN the card refused: never tried again until the pin
			// changes or `pin-clear` — say so, or the silence reads as a
			// broken reader
			{
				let ps = sessions[ref];
				let pp = ps ? pin_of(ps) : null;
				let pk = ps ? (iccid_digits(ps.card_iccid) || sprintf('reader:%s', ps.cfg.reader)) : null;

				if (pp && pk && pin_ledger_of()[pk]?.pin == pp.pin)
					return { label: 'remote SIM', level: 'error',
					         text: sprintf('the card%s refused the configured PIN — not tried again; fix the pin, then `wwandctl rsim %s pin-clear`',
					                       ps.card_iccid ? sprintf(' %s…', substr(iccid_digits(ps.card_iccid), 0, 6)) : '', ref) };
			}

			let l = lend_of(ref);

			if (l)
				return { label: 'SIM sponsor', level: 'ok',
				         text: sprintf('lends its card to %s (%s, radio off)%s', l.client,
				                       (lend_mode(l.card, l.mode) == 'apdu') ? 'APDU' : 'SIM Access',
				                       l.commands ? sprintf(' · %d commands', l.commands) : '') };

			// a modem lending its card to another one says so, whatever it
			// is configured to use itself
			for (let other, os in sessions)
				if (os.state != 'failed' && os.cfg.donor?.ref == ref) {
					let apdu = (lend_mode(os.rpc, os.cfg.donor.mode) == 'apdu');

					return { label: 'SIM sponsor', level: (apdu && registered(ref)) ? 'warn' : 'ok',
					         text: sprintf('lends its card to %s (%s)%s', other,
					                       apdu ? 'APDU, radio off' : 'SIM Access',
					                       (apdu && registered(ref))
					                           ? ' — but it is registered on the network: its radio must stay off (take its interfaces down)' : '') };
				}

			// assigned but spelled wrongly: the radio is held, so say why
			if (!cfg) {
				let why = own_hold(ref, ext);

				return why ? { label: 'remote SIM', text: why + ' — radio off', level: 'error' } : null;
			}

			let s = sessions[ref];
			let n = notes[ref] ?? {};
			let name = cfg.reader_name ? sprintf('%s (%s)', cfg.reader_name, cfg.reader) : cfg.reader;

			if (n.conflict)
				return { label: 'remote SIM', text: sprintf('%s · not used: %s', name, n.conflict), level: 'error' };
			let what = {
				starting: 'starting', waiting: 'offered, waiting for the modem',
				connected: 'modem connected, card not powered', powered: 'in use by the modem',
			};

			// the modem is held off its own card until the remote one is in
			// use (own_hold): the row says so, the interfaces only fail
			let off = own_hold(ref, ext) ? ' · radio off until it is in use' : '';

			if (s && s.state != 'failed')
				return { label: 'remote SIM',
				         text: sprintf('%s · %s%s%s', name, what[s.state] ?? s.state,
				                       s.apdus ? sprintf(' · %d commands', s.apdus) : '', off),
				         level: (s.state == 'powered') ? 'ok' : 'warn' };

			if (n.last_error)
				return { label: 'remote SIM',
				         text: sprintf('%s · %s%s%s', name, n.last_error,
				                       (n.retry_at && n.retry_at > now()) ? sprintf(' (retry in %d s)', n.retry_at - now()) : '', off),
				         level: 'error' };

			return { label: 'remote SIM', text: sprintf('%s · waiting to start%s', name, off), level: 'warn' };
		},

		ops: {
			// ---- lending to another router: `wwandctl rsim proxy` ----------
			// Read-only: null, or why this modem's card cannot be lent now.
			// For a lend of a card the modem does not run on (rsim_lend_switch,
			// lend_switch above): one step towards it per call. args: { iccid }.
			// -> { ready: true } once the modem runs it, { ready: false, step }
			// while it is on its way (ask again in a few seconds), or an error
			// naming why not.
			lend_prepare: (ref, ext, args, cb) => {
				let want = iccid_of(args?.iccid);

				if (!want)
					return cb({ error: 'bad_request', detail: 'no ICCID' });
				if (ext?.rsim_lend_switch != '1' && ext?.rsim_lend_switch !== true)
					return cb({ error: 'not_allowed', detail: sprintf('%s does not run on card %s — option rsim_lend_switch \'1\' on its wwand_modem lets it switch to that card for a lend, and back after', ref, want) });
				if (type(deps.sim_bring) != 'function')
					return cb({ error: 'unsupported', detail: 'wwand here is too old to switch to a card for a lend (needs sim_bring)' });

				let why = lend_refusal(ref, ext);

				if (why)
					return cb({ error: 'busy', detail: why });

				let st = lend_switch[ref];

				// on its way back while the same card is asked for again: the
				// switch is picked up again (the tick and this would otherwise
				// pull the modem two ways); another card waits until it is back
				if (st && st.state == 'restoring') {
					if (st.want != want || st.busy)
						return cb({ error: 'busy', detail: sprintf('it is going back to card %s after a lend', st.prev) });
					st.state = 'switching';
					st.used = false;
					st.since = now();
				}

				// one switched card at a time, ready or not: another one waits
				// until the modem is back (a ready card taken away before its
				// lend opened would hand that lend the wrong card)
				if (st && st.want != want)
					return cb({ error: 'busy', detail: sprintf('it runs on, or switches to, card %s for another lend', st.want) });

				if (!st) {
					let cur = iccid_of(deps.modem_of?.(ref)?.modem?.info?.iccid);

					// the card to go back to must be known before anything moves
					if (!cur)
						return cb(null, { ready: false, step: 'its current card is being read' });

					st = lend_switch[ref] = { want: want, prev: cur, state: 'switching',
					                          steps: 0, busy: false, since: now(), used: false, what: null };
				}

				// the lease: a switch nobody asks about any more goes back (tick)
				st.touched = now();

				if (st.state == 'ready')
					return cb(null, { ready: true });
				if (st.busy)
					return cb(null, { ready: false, step: st.what ?? 'switching' });
				if (st.steps >= LEND_SWITCH_STEPS) {
					to_restoring(st);
					return cb({ error: 'switch_failed', detail: sprintf('card %s not in use after %d steps', want, st.steps) });
				}

				st.busy = true;
				deps.sim_bring(ref, want, (e, p) => {
					st.busy = false;

					if (lend_switch[ref] !== st)
						return cb({ error: 'busy', detail: 'the switch was given up meanwhile' });

					// a step that failed, or a card that cannot be reached:
					// the modem goes back to what it ran on (the tick)
					if (e || p?.action == 'refuse') {
						to_restoring(st);
						return cb({ error: 'switch_failed', detail: e ? sprintf('%J', e) : (p.detail ?? 'not reachable') });
					}

					if (p?.action == 'ok') {
						st.state = 'ready';
						// the unused-ready time counts from here, not from the
						// start: a switch may take most of the 150 s
						st.since = now();
						log('notice', sprintf('rsim %s: runs on card %s now, for a lend (it ran on %s)', ref, want, st.prev ?? '?'));
						return cb(null, { ready: true });
					}

					if (p?.action == 'slot' || p?.action == 'enable') {
						st.steps++;
						st.what = (p.action == 'slot') ? sprintf('switching to SIM slot %d', p.slot)
							: sprintf('enabling eSIM profile %s', want);
						log('notice', sprintf('rsim %s: for a lend of card %s: %s', ref, want, st.what));
					}

					cb(null, { ready: false, step: st.what ?? 'the card is being read' });
				});
			},

			lend_check: (ref, ext, args, cb) => {
				let why = lend_refusal(ref, ext);

				// how it can lend: APDU always; SIM Access when its UIM
				// has the service (the QMI probe, once per modem object;
				// null until asked)
				cb(null, { lendable: !why, why: why, sap: sap_known[ref] ?? null });
			},

			// Take the card over for a proxy. args: { mode, slot, apdu,
			// cond, client, pid }. Answers at once with the id; the first
			// request waits until the card is ready (as with a helper).
			lend_open: (ref, ext, args, cb) => {
				let why = lend_refusal(ref, ext);

				if (why)
					return cb({ error: 'busy', detail: why });

				// a switched card is lent only to the lend it was switched for,
				// and only once it is in use: not while switching or going back,
				// and not to a lend of another card (or of "the modem")
				let ls = lend_switch[ref];

				if (ls && (ls.state != 'ready' || iccid_of(args?.iccid) != ls.want))
					return cb({ error: 'busy', detail: (ls.state == 'ready')
						? sprintf('it runs on card %s for another lend', ls.want)
						: sprintf('it is %s card %s', (ls.state == 'restoring') ? 'going back to' : 'switching to',
							(ls.state == 'restoring') ? ls.prev : ls.want) });

				// its process is what tells a proxy that is gone from one
				// that is idle — the only sign of life it gives
				if (!(+args?.pid > 0))
					return cb({ error: 'bad_request', detail: 'the proxy\'s pid is missing' });

				let id = sprintf('%d-%d', now(), ++lend_seq);
				let l = {
					id: id, ref: ref, mode: donor_mode(args?.mode),
					client: length(args?.client ?? '') ? sprintf('%s', args.client) : 'another router',
					pid: +args.pid, since: now(), commands: 0, ended: null, why: null, card: null,
				};

				lends[id] = l;
				// on_exit may come during construction (no such slot)
				l.card = donor_card(deps, ref, {
					mode: l.mode,
					slot: (+args?.slot >= 1 && +args?.slot <= 5) ? +args.slot : null,
					cond: args?.cond ?? null,
					apdu: (index([ 'qmi', 'at' ], args?.apdu) >= 0) ? args.apdu : 'auto',
				}, () => null, (w) => {
					if (l.card)
						return end_lend(l, w);

					l.ended = now();
					l.why = w;
				}, log);

				if (l.ended) {
					delete lends[id];
					return cb({ error: 'refused', detail: l.why });
				}

				if (lend_switch[ref]?.state == 'ready')
					lend_switch[ref].used = true;

				log('notice', sprintf('rsim %s: lending the card to %s (%s)', ref, l.client,
					{ sap: 'SIM Access', apdu: 'APDU' }[l.mode] ?? 'SIM Access, or APDU without it'));
				cb(null, { id: id, mode: l.mode });
			},

			// One request of the helper protocol through the lent card:
			// { id, req } -> { answer } (the helper's answer line), or
			// { ended, why } once the card has gone home.
			lend_call: (ref, ext, args, cb) => {
				let l = lends[args?.id ?? ''];

				if (!l || l.ref != ref)
					return cb({ error: 'no_such_lend' });

				if (l.ended)
					return cb(null, { ended: true, why: l.why });

				let req = args.req;

				if (type(req) != 'object' || type(req.op) != 'string')
					return cb(null, { answer: { ok: false, error: 'bad_request', detail: 'not a request object with an op' } });

				if (req.op == 'tpdu')
					l.commands++;

				l.card.call(req, (err, msg) => {
					if (err && l.ended)
						return cb(null, { ended: true, why: l.why });

					cb(null, { answer: err ? { ok: false, error: err.error ?? 'io', detail: err.detail } : msg });
				});
			},

			// Take the card back from another router, and lend it no more
			// until allowed: the other router's retry would take it again.
			lend_end: (ref, ext, args, cb) => {
				let l = lend_of(ref);

				lend_hold[ref] = true;

				if (l)
					end_lend(l, 'taken back here');

				cb(null, { ended: !!l, held: true });
			},

			lend_allow: (ref, ext, args, cb) => {
				delete lend_hold[ref];
				cb(null, { held: false });
			},

			// the proxy is done: the card goes home
			lend_close: (ref, ext, args, cb) => {
				let l = lends[args?.id ?? ''];

				if (!l || l.ref != ref)
					return cb({ error: 'no_such_lend' });

				end_lend(l, 'the proxy is done');
				delete lends[l.id];
				cb(null, { closed: true });
			},

			// Can this modem lend its card? Takes it over through the SIM
			// Access link (its own connection drops meanwhile), reads the ATR,
			// sends SELECT MF, and hands it back. args: { slot, cond, mode }.
			donor_test: (ref, ext, args, cb) => {
				// A test on a card that is lent right now would end that
				// link (it finds it standing and ends it as a leftover) and
				// hand the card back under the modem using it.
				for (let other, os in sessions)
					if (os.state != 'failed' && (other == ref || os.cfg.donor?.ref == ref))
						return cb({ error: 'busy', detail: (other == ref)
							? 'this modem uses a remote card right now'
							: sprintf('this modem lends its card to %s right now', other) });

				for (let d in draining)
					if (d.cfg.donor?.ref == ref && d.rpc.busy())
						return cb({ error: 'busy', detail: 'this modem\'s card is still being handed back' });

				if (lend_of(ref))
					return cb({ error: 'busy', detail: sprintf('this modem lends its card to %s right now', lend_of(ref).client) });

				let steps = [];
				let answered = false;
				let card;
				let out = (err) => {
					if (answered)
						return;
					answered = true;
					card?.close();
					uloop.timer(1500, () => cb(null, { ok: !err, error: err, steps: steps }));
				};

				card = donor_card(deps, ref, { mode: donor_mode(args?.mode), slot: (args?.slot != null) ? +args.slot : null,
				                               cond: args?.cond, apdu: args?.apdu ?? 'auto' },
					() => null, (why) => { push(steps, sprintf('link ended: %s', why)); out(why); },
					(l, m) => push(steps, m));

				card.call({ op: 'power_up' }, (e, r) => {
					push(steps, e ? sprintf('ATR failed: %J', e) : sprintf('ATR %s', r.atr));
					if (e)
						return out('atr');

					// UICC class 00: a USIM refuses the GSM class A0 (6E00)
					card.call({ op: 'tpdu', data: '00A40004023F00' }, (e2, r2) => {
						push(steps, e2 ? sprintf('SELECT MF failed: %J', e2) : sprintf('SELECT MF -> %s', r2.data));
						out(e2 ? 'apdu' : null);
					});
				});
			},

			// Read-only: what this modem's UIM service offers (message ids,
			// and the raw field lists of the ones asked for). No state on the
			// modem changes; the client is given back at the end.
			probe: (ref, ext, args, cb) => {
				// one client, both schemas' messages: the probe and SAP status
				let schema = { service: 0x0B, messages: { ...UIM_PROBE.messages, ...UIM_SAP.messages } };

				deps.qmi_client(ref, schema, (err, c) => {
					if (err)
						return cb({ error: 'no_uim_client', detail: err });

					let slot = +(args?.slot ?? 1);

					// and whether the modem offers UIM Remote at all — the
					// service a remote card needs (off until the firmware
					// switch is on and the modem reset): a client asked for
					// and given back at once, nothing sent on it
					let done = (e, r) => {
						deps.qmi_release(ref, c);
						if (e)
							return cb(e, r);

						// a remote card in use says the rest; a second
						// client given back could run the service's
						// disconnect under the live session
						let live = sessions[ref] && sessions[ref].state != 'failed';

						if (live)
							return cb(null, { ...r, uim_remote: 'available' });

						deps.qmi_client(ref, UIMRMT, (re, rc) => {
							if (rc)
								deps.qmi_release(ref, rc);
							cb(null, { ...r, uim_remote: re ? (re.error ?? 'error') : 'available' });
						});
					};

					// SAP "check status" changes nothing; firmware without SAP
					// answers INVALID_QMI_COMMAND (71)
					let sap = (then) => c.request('SAP_CONNECTION', { conn: { op: 2, slot: slot } }, (se, sd) => {
						then(se ? { supported: !(se.error == 'qmi' && se.code == 71), error: se }
						        : { supported: true, state: sd.state, state_name: SAP_STATES[sd.state ?? 99] ?? null });
					}, { no_recovery: true, timeout: 5000 });

					c.request('GET_SUPPORTED_MSGS', {}, (e, d) => {
						if (e)
							return sap((s) => done(null, { service: 0x0B, msgs: null, msgs_error: e, sap: s }));

						let ids = bits_of(d.list);
						let want = (type(args?.msgs) == 'array') ? args.msgs : [];
						let fields = {};
						let next;

						next = (i) => {
							if (i >= length(want))
								return sap((s) => done(null, { service: 0x0B, msgs: ids, fields: fields, sap: s }));

							c.request('GET_SUPPORTED_FIELDS', { msg: +want[i] }, (fe, fd) => {
								fields[sprintf('0x%04X', +want[i])] = fe ? { error: fe } : {
									req: hexs(map(split(fd.req_f ?? '', ''), (ch) => ord(ch))),
									resp: hexs(map(split(fd.resp_f ?? '', ''), (ch) => ord(ch))),
									ind: hexs(map(split(fd.ind_f ?? '', ''), (ch) => ord(ch))),
								};
								next(i + 1);
							}, { no_recovery: true, timeout: 5000 });
						};
						next(0);
					}, { no_recovery: true, timeout: 5000 });
				});
			},

			// the refused-PIN ledger: forget every refused (card, PIN)
			// pair — the operator's explicit "I fixed the pin", the only
			// way back in besides changing the configured pin itself
			pin_clear: (ref, ext, args, cb) => {
				let l = pin_ledger_of();
				let n = length(keys(l));

				for (let k in keys(l))
					delete l[k];

				pin_ledger_save();

				for (let other, os in sessions)
					os.pin_bad = false;

				log('notice', sprintf('rsim %s: refused-PIN ledger cleared (%d) — the next card power-up tries again', ref, n));
				cb(null, { ok: true, cleared: n });
			},

			// one-shot: the operator asks for exactly one PIN entry
			// despite the guards (ledger, retry count) — their vouch
			pin_force: (ref, ext, args, cb) => {
				let found = false;

				for (let other, os in sessions) {
					if (os.ref != ref)
						continue;

					os.pin_force = true;
					os.pin_bad = false;  // release the session latch too
					found = true;
				}

				if (!found)
					return cb({ error: 'no_session' });

				log('notice', sprintf('rsim %s: pin-force armed — the next card offering enters the configured PIN once regardless of the ledger or retry count', ref));
				cb(null, { ok: true });
			},

			status: (ref, ext, args, cb) => {
				let s = sessions[ref];
				let rs = resolve(ext);
				let cfg = rs.cfg;
				let n = notes[ref] ?? {};

				// whom this modem lends its card to right now: a modem here
				// (SIM sponsor), or another router through the proxy
				let lent = lend_of(ref);
				let to = null;

				for (let other, os in sessions)
					if (os.state != 'failed' && os.cfg.donor?.ref == ref)
						to = { to: other, mode: lend_mode(os.rpc, os.cfg.donor.mode), remote: false };

				if (lent)
					to = { to: lent.client, mode: lend_mode(lent.card, lent.mode), remote: true, commands: lent.commands, since: lent.since };

				let refused = lend_refusal(ref, ext);
				let held = own_hold(ref, ext);
				let fb = fallback_of(ext);

				cb(null, {
					lent_to: to,
					// can another router borrow its card now, and is that
					// stopped here
					lendable: !refused,
					lend_why: refused,
					lend_hold: !!lend_hold[ref],
					// a card switched to for a lend, and the one it goes back to
					lend_switch: lend_switch[ref] ? { card: lend_switch[ref].want, back_to: lend_switch[ref].prev,
					                                  state: lend_switch[ref].state, step: lend_switch[ref].what } : null,
					lend_switch_allowed: ext?.rsim_lend_switch == '1',
					// whether another router can be served at all: the
					// proxy is package wwand-rsim-provider's
					lend_provider: !!fs.access(PROVIDER_PATH),
					enabled: !!cfg,
					reader_name: cfg?.reader_name ?? ext?.rsim ?? null,
					reader: cfg?.reader ?? null,
					conflict: n.conflict ?? null,
					// a reader that cannot work, named or spelled out
					config_error: rs.error ?? (cfg ? null : held),
					// the modem is held off its own card until the remote one
					// is in use: its radio is off meanwhile — and why
					radio_held: !!held,
					radio_why: held,
					// what it runs on while the remote SIM is not connected
					// (rsim_fallback): 'off' or 'local', and a value given
					// that is neither (taken as off)
					fallback: fb.mode,
					fallback_invalid: fb.bad,
					slot: cfg?.slot ?? null,
					state: s?.state ?? (cfg ? 'idle' : 'off'),
					atr: s?.atr ?? null,
					// what the reader in use is (its info event)
					reader_info: (s?.reader_info?.backend == 'donor')
						? { ...s.reader_info, mode: lend_mode(s.rpc, s.reader_info.mode) } : (s?.reader_info ?? null),
					apdus: s?.apdus ?? 0,
					last_sw: s?.last_sw ?? null,
					since: s?.since ?? null,
					last_error: s?.last_error ?? n.last_error ?? null,
					// when it failed, on the router's clock: a caller that
					// changed the reader tells an old failure from a new one
					error_at: n.error_at ?? null,
					retry_at: n.retry_at ?? null,
					now: now(),
				});
			},
			// give the modem its own card back now, and offer ours again
			restart: (ref, ext, args, cb) => {
				if (sessions[ref])
					stop_session(sessions[ref], true, true);
				delete notes[ref];
				cb(null, { restarted: true });
			},
		},
		read_ops: [ 'status', 'lend_check' ],

		// plugins.uc plugins_busy: a withdrawal or a hand-back still on its way
		busy: () => {
			draining = filter(draining, (d) => d.rpc.busy());

			// the slot back once the session let go of the remote card
			for (let ref in keys(restore_at_exit)) {
				if (!switched[ref])
					delete restore_at_exit[ref];
				else if (!stopping[ref] && !sessions[ref])
					restore_slot(ref);
			}

			return length(keys(stopping)) > 0 || length(draining) > 0 || length(keys(restore_at_exit)) > 0;
		},

		// the daemon exits (plugins.uc plugins_stop): every modem gets its
		// own card back, every lent card goes home. True while requests for
		// that are on their way — the daemon then runs its loop a moment
		// longer instead of dropping them.
		stop: () => {
			let pending = false;

			for (let id, l in lends)
				if (!l.ended) {
					end_lend(l, 'wwand stops');
					pending = true;
				}

			// With rsim_fallback local not parked: nothing is left to wake
			// it once the daemon is gone, and the fallback promises the
			// modem its own card whenever the remote one is not there.
			for (let ref, s in sessions) {
				pending = true;
				stop_session(s, true, fallbacks[ref] != 'local');
			}

			// ...and on the slot that card is in: busy() switches it back once
			// the session has let go (without a fallback the radio stays off
			// and the next start's bring-up decides)
			for (let ref, sw in switched)
				if (fallbacks[ref] == 'local') {
					restore_at_exit[ref] = true;
					pending = true;
				}

			return pending;
		},
	};
}

return {
	UIMRMT: UIMRMT,
	cfg_of: cfg_of,
	helper_argv: helper_argv,
	helper_found: helper_found,
	shq: shq,
	bits_of: bits_of,
	UIM_SAP: UIM_SAP,
	UIM_APDU: UIM_APDU,
	reader_options: reader_options,
	csim_cmd: csim_cmd,
	sfi_access: sfi_access,
	csim_answer: csim_answer,
	ssh_split: ssh_split,
	rspro_ok: rspro_ok,
	rspro_client_ok: rspro_client_ok,
	rspro_claim: rspro_claim,
	fallback_of: fallback_of,
	port_ok: port_ok,
	SSH_KEY_DIR: SSH_KEY_DIR,
	segments: segments,
	hexs: hexs,
	bytes: bytes,

	name: 'rsim',
	options: [ 'rsim_reader', 'rsim_slot', 'rsim_clock', 'rsim_reset', 'rsim_detect', 'rsim_mode', 'rsim_at_radio', 'rsim_at_baud',
	           'rsim_bt_channel', 'rsim_bt_security', 'rsim_bt_apdu', 'rsim_sap_auto', 'rsim_rspro_client', 'rsim_rspro_rest_port',
	           'rsim_ssh_port', 'rsim_ssh_key', 'rsim_ssh_helper', 'rsim_donor_mode', 'rsim_donor_slot', 'rsim_donor_cond', 'rsim_donor_apdu',
	           // off | local: what the modem runs on while its remote SIM is not connected
	           'rsim_fallback',
	           // '1': a lend may switch this modem to the card asked for (another
	           // slot, an eSIM profile) and back after
	           'rsim_lend_switch',
	           // a named SIM reader (config wwand_simreader) instead of the above
	           'rsim',
	           // the modem's own option, read here too: the PIN of the card it
	           // runs remotely — that card never reaches the core's unlock
	           // (it does not appear in the modem's UIM slots), so the plugin
	           // enters it: once per card power-up, never retried on a
	           // refusal (pin_offer)
	           'pincode' ],
	create: create,
};
