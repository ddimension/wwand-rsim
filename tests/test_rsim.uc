// wwand-rsim tests — the plugin: the UIM Remote wire format, and the session
// with the modem and the card, against a scripted modem client and a
// simulated card reader.

'use strict';

import * as uloop from 'uloop';
import * as fs from 'fs';
import * as struct from 'struct';
import * as tlv from 'wwand.codec.tlv';
import { eq, ok, done } from './lib/check.uc';

let rsim = require('wwand.plugins.rsim');

// the core's card-identity interface (daemon.uc deps.reader_card), on the
// modem object each instance's modem_of hands out
{
	let create0 = rsim.create;

	rsim.create = (d) => create0({
		reader_card: (ref, card) => {
			let m = d.modem_of?.(ref)?.modem;

			if (!m)
				return false;
			m.reader_card = card;
			return true;
		},
		...d,
	});
}

// one modem object per name, like the daemon's: the plugin tells a restarted
// modem by a different object, so a stub handing out a fresh one per call
// would look like a modem restarting on every look
let modems_by_ref = {};
let modem_obj = (ref) => (modems_by_ref[ref ?? '?'] ??= { state: 'READY' });
// a modem using another's card, as the core leaves it before the card is in
// use: parked at its registration (radio_hold), so not registered on its own
let held_objs = {};
let held_obj = (ref) => (ref == 'm0') ? (held_objs[ref] ??= { state: 'READY', lowpower_parked: true }) : modem_obj(ref);
let M = rsim.UIMRMT.messages;

uloop.init();

// --- the wire format, against hand-built buffers -----------------------------
//
// A wrong TLV id or width decodes garbage without an error, so every message
// the plugin sends or reads is checked byte by byte here.
{
	let tl = (t, v) => struct.pack('<BH', t, length(v)) + v;

	eq(tlv.pack(M.EVENT.req, { info: { event: 1, slot: 1 } }),
	   tl(0x01, struct.pack('<II', 1, 1)),
	   'wire: EVENT connection available = TLV 0x01 {u32 event, u32 slot}');
	eq(tlv.pack(M.EVENT.req, { info: { event: 5, slot: 1 }, atr: [ 0x3B, 0x9F, 0x96 ] }),
	   tl(0x01, struct.pack('<II', 5, 1)) + tl(0x10, chr(3, 0x3B, 0x9F, 0x96)),
	   'wire: EVENT card reset carries the ATR in 0x10 with a u8 length');
	eq(tlv.pack(M.EVENT.req, { info: { event: 4, slot: 2 }, error_cause: 2 }),
	   tl(0x01, struct.pack('<II', 4, 2)) + tl(0x12, struct.pack('<I', 2)),
	   'wire: EVENT card error carries the cause in 0x12 as u32');
	eq(tlv.pack(M.APDU.req, { status: 0, slot: 1, apdu_id: 7,
	                          info: { total: 2, offset: 0 }, response: [ 0x90, 0x00 ] }),
	   tl(0x01, struct.pack('<H', 0)) + tl(0x02, struct.pack('<I', 1)) + tl(0x03, struct.pack('<I', 7)) +
	   tl(0x10, struct.pack('<II', 2, 0)) + tl(0x11, struct.pack('<H', 2) + chr(0x90, 0x00)),
	   'wire: APDU answer = status u16, slot u32, id u32, {total, offset}, u16-length segment');

	let ind = tl(0x01, struct.pack('<I', 1)) + tl(0x02, struct.pack('<I', 42)) +
	          tl(0x03, struct.pack('<H', 7) + chr(0xA0, 0xA4, 0x00, 0x00, 0x02, 0x3F, 0x00));
	let d = tlv.unpack(M.APDU_IND.ind, ind);

	eq(d.slot, 1, 'wire: APDU indication slot');
	eq(d.apdu_id, 42, 'wire: APDU indication id');
	eq(d.command, [ 0xA0, 0xA4, 0x00, 0x00, 0x02, 0x3F, 0x00 ], 'wire: APDU indication command, u16 length');
	eq(M.APDU_IND.id, M.APDU.id, 'wire: the indication shares 0x0022 with the answer');

	eq(tlv.unpack(M.CARD_POWER_DOWN_IND.ind, tl(0x01, struct.pack('<I', 1)) + tl(0x10, struct.pack('<I', 1))).mode, 1,
	   'wire: power-down mode is 0x10 u32');
	eq(M.CONNECT_IND.id, 0x23, 'wire: connect 0x23');
	eq(M.DISCONNECT_IND.id, 0x24, 'wire: disconnect 0x24');
	eq(M.CARD_POWER_UP_IND.id, 0x25, 'wire: power-up 0x25');
	eq(M.CARD_POWER_DOWN_IND.id, 0x26, 'wire: power-down 0x26');
	eq(M.CARD_RESET_IND.id, 0x27, 'wire: reset 0x27');
	eq(rsim.UIMRMT.service, 0x32, 'wire: service 0x32');
}

// --- configuration -------------------------------------------------------------
{
	eq(rsim.cfg_of({}), null, 'cfg: no reader, no remote card');
	eq(rsim.cfg_of({ rsim_reader: '/dev/ttyUSB0' }), null, 'cfg: a reader needs its backend named');
	eq(rsim.cfg_of({ rsim_reader: 'phoenix:/dev/ttyUSB0' })?.slot, 1, 'cfg: slot 1 by default');

	// the SIM of a modem that is not wwand's, over its AT port
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'at:/dev/ttyUSB2' }), '/x'), [ '/x', 'at:/dev/ttyUSB2' ],
	   'cfg at: the modem\'s AT port; its radio goes off by the helper\'s default');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'at:/dev/ttyUSB2', rsim_at_radio: 'keep', rsim_at_baud: '9600',
	                                  rsim_clock: '6000' }), '/x'),
	   [ '/x', 'at:/dev/ttyUSB2', '--at-radio', 'keep', '--at-baud', '9600' ],
	   'cfg at: radio and baud reach the helper, the reader\'s clock does not');
	eq(rsim.cfg_of({ rsim_reader: 'ssh:root@simhost:at:/dev/ttyUSB2' })?.local_reader, 'at:/dev/ttyUSB2',
	   'cfg at: on a SIM host over SSH too');
	eq(rsim.reader_options({ type: 'at', device: '/dev/ttyUSB3', host: 'root@simhost', radio: 'keep' }).rsim_reader,
	   'ssh:root@simhost:at:/dev/ttyUSB3', 'reader at: a named one on another router');
	ok(index(rsim.reader_options({ type: 'at' }).error ?? '', 'AT port') >= 0, 'reader at: without its device, refused');

	// a paired phone's SIM over the Bluetooth SIM Access Profile
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'bt:00:11:22:AA:BB:CC' }), '/x'), [ '/x', 'bt:00:11:22:AA:BB:CC' ],
	   'cfg bt: the phone\'s address; its channel from SDP by the helper\'s default');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'bt:00:11:22:AA:BB:CC', rsim_bt_channel: '8', rsim_bt_security: 'high',
	                                  rsim_bt_apdu: '7816', rsim_at_radio: 'keep', rsim_clock: '6000' }), '/x'),
	   [ '/x', 'bt:00:11:22:AA:BB:CC', '--bt-channel', '8', '--bt-security', 'high', '--bt-apdu', '7816' ],
	   'cfg bt: channel, security and APDU format reach the helper, other readers\' options do not');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'bt:00:11:22:AA:BB:CC', rsim_bt_channel: '99', rsim_bt_security: 'x' }), '/x'),
	   [ '/x', 'bt:00:11:22:AA:BB:CC' ], 'cfg bt: values out of range are left out');
	eq(rsim.cfg_of({ rsim_reader: 'ssh:u@pc.lan:bt:00:11:22:AA:BB:CC' })?.local_reader, 'bt:00:11:22:AA:BB:CC',
	   'cfg bt: a phone paired with a SIM host, over SSH');
	let rbt = rsim.reader_options({ type: 'bt', device: '00:11:22:aa:bb:cc', host: 'u@pc.lan', channel: '8' });
	eq([ rbt.rsim_reader, rbt.rsim_bt_channel ], [ 'ssh:u@pc.lan:bt:00:11:22:aa:bb:cc', '8' ], 'reader bt: a named phone on a SIM host');
	ok(index(rsim.reader_options({ type: 'bt', device: 'phone' }).error ?? '', 'Bluetooth address') >= 0,
	   'reader bt: a device that is no address, refused');

	// a card in an osmo-remsim SIM bank: the helper is the remsim client
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'rspro:bank.lan' }), '/x'), [ '/x', 'rspro:bank.lan' ],
	   'cfg rspro: the server; client 0:0 and the REST port by the helper\'s default');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'rspro:[fd00::1]:9998/1:4', rsim_rspro_client: '12:1',
	                                  rsim_rspro_rest_port: '8997', rsim_clock: '6000' }), '/x'),
	   [ '/x', 'rspro:[fd00::1]:9998/1:4', '--rspro-client', '12:1', '--rspro-rest-port', '8997' ],
	   'cfg rspro: a bank slot, the client and the REST port reach the helper, other readers\' options do not');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'rspro:bank.lan', rsim_rspro_client: '1:x', rsim_rspro_rest_port: '0' }), '/x'),
	   [ '/x', 'rspro:bank.lan' ], 'cfg rspro: values out of range are left out');
	eq(rsim.cfg_of({ rsim_reader: 'rspro:bank.lan;reboot' }), null, 'cfg rspro: a server is a host name or address');
	eq(rsim.cfg_of({ rsim_reader: 'rspro:bank.lan/1' }), null, 'cfg rspro: a bank slot is <bank>:<slot>');
	eq([ rsim.cfg_of({ rsim_reader: 'rspro:bank.lan:0' }), rsim.cfg_of({ rsim_reader: 'rspro:bank.lan:99999' }),
	     rsim.cfg_of({ rsim_reader: 'rspro:bank.lan/70000:0' }) ], [ null, null, null ],
	   'cfg rspro: numbers rsim-card would refuse (a port 1..65535, bank and slot 0..65535)');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'rspro:bank.lan', rsim_rspro_client: '70000' }), '/x'), [ '/x', 'rspro:bank.lan' ],
	   'cfg rspro: a client id over 65535 is left out');
	eq(rsim.cfg_of({ rsim_reader: 'ssh:u@h:rspro:bank.lan' }), null, 'cfg rspro: not over SSH');
	let rb = rsim.reader_options({ type: 'rspro', device: 'bank.lan:9998', bank: '2:7', client: '5' });
	eq([ rb.rsim_reader, rb.rsim_rspro_client ], [ 'rspro:bank.lan:9998/2:7', '5' ], 'reader rspro: a named bank slot');
	eq(rsim.reader_options({ type: 'rspro', device: 'bank.lan' }).rsim_reader, 'rspro:bank.lan',
	   'reader rspro: without a bank slot, whatever the server maps to us');
	ok(index(rsim.reader_options({ type: 'rspro' }).error ?? '', 'remsim-server') >= 0, 'reader rspro: without a server, refused');
	ok(index(rsim.reader_options({ type: 'rspro', device: 'bank.lan', bank: 'x' }).error ?? '', 'bank') >= 0,
	   'reader rspro: a bank slot that is none, refused');
	ok(index(rsim.reader_options({ type: 'rspro', device: 'bank.lan', host: 'u@h' }).error ?? '', 'SSH') >= 0,
	   'reader rspro: not over SSH');

	// a modem's card on another wwand router, lent by its wwand-rsim
	let pc = rsim.cfg_of({ rsim_reader: 'ssh:root@simhost:wwand:wwmodem0' });

	eq([ pc?.local_reader, pc?.proxy ], [ 'wwand:wwmodem0', { mode: 'auto', slot: null, cond: null, apdu: null } ],
	   'cfg wwand: a modem on another router, its proxy decides how by default');
	eq(rsim.helper_argv(pc, '/x', { flavor: 'dropbear', exists: () => true })[8],
	   "'wwandctl' 'rsim' 'proxy' 'wwmodem0'", 'cfg wwand: over SSH, the proxy there instead of rsim-card (no --mode: it decides)');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'ssh:root@simhost:wwand:wwmodem0', rsim_donor_mode: 'sap' }),
	                   '/x', { flavor: 'dropbear', exists: () => true })[8],
	   "'wwandctl' 'rsim' 'proxy' 'wwmodem0' '--mode' 'sap'", 'cfg wwand: SIM Access set explicitly, passed on');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'ssh:root@simhost:wwand:iccid:89490200001022832490',
	                                  rsim_donor_mode: 'apdu', rsim_donor_slot: '2', rsim_donor_apdu: 'at', rsim_ssh_helper: '/opt/x' }),
	                   '/x', { flavor: 'dropbear', exists: () => true })[8],
	   "'wwandctl' 'rsim' 'proxy' 'iccid:89490200001022832490' '--mode' 'apdu' '--slot' '2' '--apdu' 'at'",
	   'cfg wwand: by ICCID, with the sponsor options; the rsim-card path does not apply');
	eq(rsim.cfg_of({ rsim_reader: 'wwand:wwmodem0' }), null, 'cfg wwand: only over SSH (here it is modem:<name>)');
	eq(rsim.cfg_of({ rsim_reader: 'ssh:root@simhost:wwand:m0;reboot' }), null, 'cfg wwand: a modem name is a name');
	eq(rsim.reader_options({ type: 'wwand', host: 'root@simhost', device: 'iccid:89490200001022832490', donor_mode: 'apdu' }).rsim_reader,
	   'ssh:root@simhost:wwand:iccid:89490200001022832490', 'reader wwand: a named one');
	ok(index(rsim.reader_options({ type: 'wwand', device: 'm0' }).error ?? '', 'host') >= 0, 'reader wwand: needs its host');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'phoenix:/dev/ttyUSB0', rsim_clock: '6000', rsim_reset: 'rts_inv' }), '/x'),
	   [ '/x', 'phoenix:/dev/ttyUSB0', '--clock', '6000', '--reset', 'rts_inv' ],
	   'cfg: Phoenix options reach the helper');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'pcsc:0', rsim_clock: '6000' }), '/x'),
	   [ '/x', 'pcsc:0' ], 'cfg: ...and are not handed to a PC/SC reader');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'wbsm:', rsim_clock: '3680', rsim_mode: 'smartmouse' }), '/x'),
	   [ '/x', 'wbsm:', '--clock', '3680', '--wbsm-mode', 'smartmouse' ],
	   'cfg: a Smartmouse USB gets its clock and mode, which the helper sets on the reader');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'phoenix:/dev/ttyUSB0', rsim_mode: 'smartmouse' }), '/x'),
	   [ '/x', 'phoenix:/dev/ttyUSB0' ], 'cfg: ...a plain Phoenix reader has no mode to set');

	// a reader on another machine
	eq(rsim.cfg_of({ rsim_reader: 'ssh:rsim@pc.lan:wbsm:' })?.local_reader, 'wbsm:', 'ssh: the remote reader');
	eq(rsim.cfg_of({ rsim_reader: 'ssh:rsim@pc.lan:/dev/ttyUSB0' }), null, 'ssh: the remote reader needs its backend too');
	eq(rsim.cfg_of({ rsim_reader: 'ssh:pc.lan:wbsm:' }), null, 'ssh: a user is required');
	eq(rsim.cfg_of({ rsim_reader: 'ssh:u@h;rm -rf /:wbsm:' }), null, 'ssh: a host is a host name, nothing else');

	let db = { flavor: 'dropbear', exists: (p) => true };
	let os = { flavor: 'openssh', exists: (p) => false };

	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'ssh:rsim@pc.lan:wbsm:', rsim_mode: 'phoenix' }), '/x', db),
	   [ '/usr/bin/ssh', '-T', '-y', '-K', '15', '-i', '/etc/wwand/rsim/id_dropbear',
	     'rsim@pc.lan', "'rsim-card' 'wbsm:' '--wbsm-mode' 'phoenix'" ],
	   'ssh: dropbear runs the helper over there, with the router\'s key and keepalives');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: "ssh:rsim@pc.lan:pcsc:ACS ACR38U 00 'x'",
	                                  rsim_ssh_port: '2222', rsim_ssh_helper: '/opt/rsim-card' }), '/x', os),
	   [ '/usr/bin/ssh', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=accept-new',
	     '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3', '-p', '2222',
	     'rsim@pc.lan', "'/opt/rsim-card' 'pcsc:ACS ACR38U 00 '\\''x'\\'''" ],
	   'ssh: OpenSSH options, a port, a helper path, and a reader name with spaces and quotes kept one word');
	eq(rsim.helper_argv(rsim.cfg_of({ rsim_reader: 'ssh:rsim@pc.lan:wbsm:', rsim_ssh_key: '/root/k' }), '/x', os)[10],
	   '-i', 'ssh: a configured key is used even when the default does not exist');

	let seg = rsim.segments([ 1, 2, 3 ]);

	eq(seg, [ { info: { total: 3, offset: 0 }, response: [ 1, 2, 3 ] } ], 'segments: a card answer is one segment');

	let big = [];

	for (let i = 0; i < 1500; i++)
		push(big, i & 0xff);

	seg = rsim.segments(big);
	eq(length(seg), 2, 'segments: over 1024 bytes it is split');
	eq(seg[1].info, { total: 1500, offset: 1024 }, 'segments: ...with the offset of each part');
}

// --- the session ------------------------------------------------------------------

// A scripted modem client: records what the plugin sends, lets the test fire
// indications. `refuse` makes EVENT fail.
function fake_client(opt)
{
	let c = { service: 0x32, cid: 9, destroyed: false, handlers: {}, sent: [], refuse: opt?.refuse };

	c.on = (name, cb) => { c.handlers[name] = c.handlers[name] ?? []; push(c.handlers[name], cb); };
	c.request = (name, args, cb, o) => {
		push(c.sent, { name: name, args: args });
		if (opt?.answer) {
			let a = opt.answer(name, args);

			return uloop.timer(opt?.delay ?? 0, () => cb(a?.__err ?? null, a ?? {}));
		}
		if (opt?.wire)
			push(opt.wire, sprintf('%s:%d', c.tag ?? '?', args?.info?.event ?? -1));
		uloop.timer(opt?.delay ?? 0, () => cb((c.refuse && name == 'EVENT') ? { error: 'qmi', code: 3 } : null, {}));
	};
	c.fire = (name, data) => { for (let h in (c.handlers[name] ?? [])) h(data); };
	c.events = () => map(filter(c.sent, (s) => s.name == 'EVENT'), (s) => s.args.info.event);

	return c;
}

// A simulated reader: answers the helper protocol from a tiny card model.
function fake_reader(card)
{
	let r = { lines: [], open: 0, closed: 0, on_line: null, on_exit: null, card: card };

	r.open_helper = (argv, on_line, on_exit) => {
		r.argv = argv;
		r.open++;
		r.on_line = on_line;
		r.on_exit = on_exit;

		return {
			write: (line) => {
				let req = json(line);

				push(r.lines, req);

				let ans;

				if (r.card.dead)
					return uloop.timer(0, () => on_exit());
				if (!r.card.present)
					ans = { ok: false, error: 'no_card' };
				else if (req.op == 'power_up' || req.op == 'reset')
					ans = { ok: true, atr: r.card.atr };
				else if (req.op == 'power_down')
					ans = { ok: true };
				else if (req.op == 'tpdu')
					ans = r.card.hang ? null : { ok: true, data: r.card.answer(req.data) };

				if (ans)
					uloop.timer((req.op == 'power_up') ? (r.card.up_delay ?? 0)
						: (req.op == 'tpdu') ? (r.card.tpdu_delay ?? 0) : 0,
						() => on_line(sprintf('%J', ans)));
			},
			close: () => { r.closed++; },
		};
	};

	return r;
}

function run_for(ms)
{
	uloop.timer(ms, () => uloop.end());
	uloop.run();
}

const ATR = '3B9F96801FC78031A073BE21136743200718000001A5';

let card_model = () => ({
	present: true, atr: ATR, hang: false,
	// SELECT MF / SELECT 2FE2 answer 9000 by default; READ BINARY (the
	// power-up EF-ICCID read) answers an ICCID: 98 10 21 43 ... swaps to
	// 89011234567890123421 (10 swapped BCD bytes, no length byte) — the
	// marker publishes once, later power-ups skip it
	answer: (d) => (substr(d, 0, 10) == 'A0A4000002') ? '9F17'
		: (d == '00B000000A') ? '981021436587092143129000'
		: '9000',
});

let changes = [];
let MK_LEDGER = '/tmp/test-rsim-pin-ledger-mk.json';
let mk = (reader, client_of, t, more) => rsim.create({
	// the refusal ledger: a per-run path, so the suite never touches
	// /etc and a refusal in one scenario cannot silence the next run
	pin_ledger: MK_LEDGER,
	...(more ?? {}),
	...(more ?? {}),
	log: (l, m) => null,
	sim_changed: (ref, why) => push(changes, why),
	open_helper: reader.open_helper,
	helper_path: '/usr/lib/wwand/rsim-card',
	modem_of: (ref) => ({ modem: modem_obj(ref) }),
	qmi_client: client_of,
	qmi_release: (ref, c) => { c.released = true; },
	now: () => t.now,
});

const EXT = { rsim_reader: 'phoenix:/dev/ttyUSB0' };

// the whole sequence
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => { client.schema = schema; cb(null, client); }, t);

	p.tick('m0', EXT);
	run_for(20);

	eq(reader.lines[0]?.op, 'power_up', 'session: the card is powered before the modem is asked for anything');
	eq(client.schema?.service, 0x32, 'session: the UIM Remote client is asked for');
	eq(length(filter(client.sent, (x) => x.name == 'RESET')), 0,
	   'session: no RESET — the modem would drop the client it came from, and the offer fails');
	eq(client.sent[0]?.name, 'EVENT', 'session: the offer is the first thing the modem hears');
	eq(client.events(), [ 1 ],
	   'session: connection available, and nothing more until the modem connects');

	eq(changes, [], 'card change: nothing before the modem has taken the remote card');

	client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);

	eq(changes, [ 'remote SIM in use' ],
	   'card change: once the modem connects, wwand re-reads the SIM (the slot-switch process)');

	let last = client.sent[length(client.sent) - 1];

	eq(last.args?.info?.event, 5, 'session: on connect the card is reset...');

	// a card put into the reader later goes to the modem WITH its ATR
	reader.on_line('{"event":"inserted"}');
	run_for(20);

	let ins = client.sent[length(client.sent) - 1];

	eq(ins.args?.info?.event, 2, 'session: a card inserted in the reader is reported...');
	eq(rsim.hexs(ins.args?.atr), ATR, '...with its ATR, which the modem requires for that event');
	eq(changes, [ 'remote SIM in use', 'card inserted in the reader' ],
	   'card change: a card inserted in the reader may be another one — the modem reads it again');
	eq(rsim.hexs(last.args?.atr), ATR, '...and its ATR goes to the modem');

	client.fire('APDU_IND', { slot: 1, apdu_id: 11, command: rsim.bytes('A0A40000023F00') });
	client.fire('APDU_IND', { slot: 1, apdu_id: 12, command: rsim.bytes('A0C0000017') });
	run_for(20);

	let answers = filter(client.sent, (s) => s.name == 'APDU');

	eq(length(answers), 2, 'session: every command is answered');
	eq(answers[0].args.apdu_id, 11, 'session: in the order the modem sent them');
	eq(rsim.hexs(answers[0].args.response), '9F17', 'session: with what the card said, 9Fxx included (the modem does GET RESPONSE)');
	eq(answers[0].args.info, { total: 2, offset: 0 }, 'session: in one segment');
	eq(answers[0].args.status, 0, 'session: status success');
	eq(map(filter(reader.lines, (l) => l.op == 'tpdu'), (l) => l.data),
	   [ '00A4000C023F00', '00A4000C022FE2', '00B000000A', '00A4000C022F00', '00B2010400', '00A4000C023F00', 'A0A40000023F00', 'A0C0000017' ],
	   'session: the TPDUs reach the card unchanged (the first six are the power-up identity read)');
	eq(modem_obj('m0').reader_card?.iccid, '89011234567890123421',
	   'session: the card\'s ICCID, read through the reader at power-up — the identity the core adopts');

	client.fire('APDU_IND', { slot: 2, apdu_id: 13, command: rsim.bytes('A0F2000016') });
	run_for(20);
	eq(length(filter(client.sent, (s) => s.name == 'APDU')), 2, 'session: another slot\'s command is not ours');

	client.fire('CARD_POWER_DOWN_IND', { slot: 1, mode: 1 });
	run_for(20);
	eq(reader.lines[length(reader.lines) - 1].op, 'power_down', 'session: power-down reaches the card');

	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	run_for(20);
	eq(client.sent[length(client.sent) - 1].args?.info?.event, 5, 'session: after power-up the ATR goes again');

	let st;

	eq(p.status('m0', EXT), { label: 'remote SIM', text: 'phoenix:/dev/ttyUSB0 · in use by the modem · 2 commands', level: 'ok' },
	   'status row: in use, with the commands served');
	eq(p.status('m0', {}), null, 'status row: none for a modem without a reader');

	p.ops.status('m0', EXT, {}, (e, r) => { st = r; });
	eq(st.state, 'powered', 'status: in use');
	eq(st.apdus, 2, 'status: two commands served');
	eq(st.last_sw, '9000', 'status: the last status word');

	// the reader removed from the configuration: the modem gets its own card back
	let before = length(client.sent);

	p.tick('m0', {});
	run_for(20);

	let tail = map(slice(client.sent, before), (s) => s.args?.info?.event);

	eq(tail, [ 3, 0 ], 'leave: card removed, then connection unavailable — the modem goes back to its own SIM');

	// ...and the modem answers that on the old client before it is released
	let died = null;

	try {
		client.fire('CARD_POWER_DOWN_IND', { slot: 1, mode: 1 });
		client.fire('CARD_POWER_UP_IND', { slot: 1 });
		client.fire('APDU_IND', { slot: 1, apdu_id: 99, command: rsim.bytes('A0A40000023F00') });
		run_for(20);
	} catch (e) { died = e.message; }
	eq(died, null, 'leave: indications for an ended session are ignored, not a crash of the daemon');
	ok(client.released, 'leave: the client is given back to the modem');
	eq(changes, [ 'remote SIM in use', 'card inserted in the reader', 'remote SIM off, own card back' ],
	   'card change: and again once the modem has its own card back');
	changes = [];
	eq(reader.closed, 1, 'leave: the helper is closed');
}

// a modem that loops on the card-reset (EG06-E, 2026-12-23): it asks for a
// power-up again and again and never sends an APDU — the card is offered anew,
// service reset, connection available, card inserted WITH its ATR, once
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);
	let resets = () => length(filter(client.sent, (x) => x.name == 'RESET'));

	p.tick('m0', EXT);
	run_for(20);
	client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);
	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	run_for(20);
	client.fire('CARD_POWER_DOWN_IND', { slot: 1, mode: 1 });
	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	run_for(20);
	eq(resets(), 0, 'loop: two power-ups without a command are still the normal way');
	eq(client.events(), [ 1, 5, 5, 5 ], 'loop: each answered with card-reset and the ATR');

	let before = length(client.sent);

	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	run_for(20);

	let tail = slice(client.sent, before);

	eq(map(tail, (x) => (x.name == 'EVENT') ? x.args.info.event : x.name), [ 'RESET', 1, 2 ],
	   'loop: the third one — service reset, connection available, card inserted');
	eq(rsim.hexs(tail[2]?.args?.atr), ATR, 'loop: inserted WITH the ATR, which that event requires');

	client.fire('APDU_IND', { slot: 1, apdu_id: 1, command: rsim.bytes('A0A40000023F00') });
	run_for(20);
	eq(length(filter(client.sent, (x) => x.name == 'APDU')), 1, 'loop: the modem then uses the card');

	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	run_for(20);
	eq(resets(), 1, 'loop: once per session, and never for a card the modem has used');
	eq(client.events()[length(client.events()) - 1], 5, 'loop: later power-ups the normal way');
	p.tick('m0', {});
	run_for(20);
}

// the card powered down while the renewed offer is on its way: the offer
// that is left over must not power the card for a modem that let it go
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client({ delay: 30 });
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);

	p.tick('m0', EXT);
	run_for(80);
	client.fire('CONNECT_IND', { slot: 1 });
	run_for(80);
	for (let i = 0; i < 2; i++) {
		client.fire('CARD_POWER_UP_IND', { slot: 1 });
		run_for(80);
	}
	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	run_for(5);
	// the RESET is out, its answer 30 ms away
	let ups = length(filter(reader.lines, (l) => l.op == 'power_up'));
	client.fire('CARD_POWER_DOWN_IND', { slot: 1, mode: 1 });
	run_for(200);
	eq(length(filter(client.sent, (x) => x.name == 'RESET')), 1, 'loop race: the renewed offer was started');
	eq(length(filter(reader.lines, (l) => l.op == 'power_up')), ups,
	   'loop race: a power-down during it — the card is not powered again for it');
	eq(index(client.events(), 2), -1, 'loop race: and no card-inserted goes to the modem');
	p.tick('m0', {});
	run_for(200);
}

// a modem that has used the card is no loop, however often it powers it
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);

	p.tick('m0', EXT);
	run_for(20);
	client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);
	client.fire('APDU_IND', { slot: 1, apdu_id: 1, command: rsim.bytes('A0A40000023F00') });
	run_for(20);
	for (let i = 0; i < 4; i++) {
		client.fire('CARD_POWER_UP_IND', { slot: 1 });
		run_for(20);
	}
	eq(length(filter(client.sent, (x) => x.name == 'RESET')), 0, 'loop: power-ups after a served command are not one');
	p.tick('m0', {});
	run_for(20);
}

// --- the channel-read ICCID: decoded the way EF-ICCID is laid out -------------
//
// EF-ICCID is 10 swapped BCD bytes with no length byte, 'F'-padded. A first
// decode dropped digits 1-2 and kept the F — on a real card the per-card PIN
// binding never matched (HW-found 2026-11-21) — and a SELECT that failed after
// a power cycle let the READ answer from another file and overwrite a good
// identity (HW-found 2026-11-22). The fixture above holds 98 10 21 43 ..., the
// card 89011234567890123421; the other shapes run on their own modems (the read
// happens once per modem).
{
	const MODEM_CMD = 'A0F2000016';
	// the read happens once the modem connects to the offered card
	let chans = (answer) => {
		let logs = [];
		let t = { now: 1000 };
		let reader = fake_reader({ ...card_model(), answer: answer });
		let client = fake_client();
		let p = rsim.create({
			pin_ledger: MK_LEDGER,
			log: (l, m) => push(logs, l + ': ' + m),
			sim_changed: () => null,
			open_helper: reader.open_helper,
			helper_path: '/usr/lib/wwand/rsim-card',
			modem_of: (ref) => ({ modem: modem_obj(ref) }),
			qmi_client: (ref, schema, cb) => cb(null, client),
			qmi_release: (ref, c) => null,
			now: () => t.now,
		});
		// the identity reaches the core with the modem's first command
		// (MODEM_CMD, a STATUS; the identity reads are the plugin's own)
		let connect = (ref) => {
			p.tick(ref, EXT);
			run_for(20);
			client.fire('CONNECT_IND', { slot: 1 });
			run_for(20);
			client.fire('APDU_IND', { slot: 1, apdu_id: 1, command: rsim.bytes(MODEM_CMD) });
			run_for(20);
		};

		return { logs: logs, reader: reader, connect: connect };
	};

	// a 19-digit card: digits 1-2 are the card's own, the F padding is gone
	let a = chans((d) => (d == '00B000000A') ? '984405214365870921F39000' : '9000');

	a.connect('mi19');
	eq(modem_obj('mi19').reader_card?.iccid, '8944501234567890123',
		'EF-ICCID: 98 44 05 21 43 65 87 09 21 F3 is 8944501234567890123');

	// a SELECT that failed: the READ answers from whatever file is current,
	// which is not an identity
	let b = chans((d) => (d == '00A4000C022FE2') ? '6A82'
			: (d == '00B000000A') ? '70FE29A1ACC0000000009000' : '9000');

	b.connect('mfail');
	eq(modem_obj('mfail').reader_card?.iccid, null,
		'EF-ICCID: a failed SELECT publishes nothing');
	eq(length(filter(b.logs, (m) => index(m, 'channel-read ICCID') >= 0)), 0,
		'EF-ICCID: ...and the log does not claim one');

	// every step answers 9000, but the bytes are not BCD digits
	let c = chans((d) => (d == '00B000000A') ? '70FE29A1ACC0000000009000' : '9000');

	c.connect('mgarb');
	eq(modem_obj('mgarb').reader_card?.iccid, null,
		'EF-ICCID: bytes that are not an ICCID publish nothing');
	eq(length(filter(c.logs, (m) => index(m, 'warn: rsim mgarb: the EF-ICCID read answered something that is not an ICCID') >= 0)), 1,
		'EF-ICCID: ...and the log says so, once');

	// a known identity (the reader's info event) is not read again
	let known = { iccid: '8944000000000000001', imsi: null };
	let d = chans(card_model().answer);

	modem_obj('mknown').reader_card = known;
	d.connect('mknown');
	eq(filter(d.reader.lines, (l) => l.op == 'tpdu' && l.data != MODEM_CMD), [],
		'EF-ICCID: no file operation goes to a card whose identity is known');
	eq(modem_obj('mknown').reader_card?.iccid, known.iccid,
		'EF-ICCID: the known identity stays');

	// the IMSI: EF-DIR names the applications, the USIM's AID opens EF-IMSI.
	// Record 1 is the ISIM (skipped) and asks for its length the T=0 way
	// (6C), the IMSI comes with a 61 (GET RESPONSE). 08 29 26 10 21 43 65 87
	// 09: length 8, parity nibble 9, digits 262011234567890 (TS 31.102 4.2.2)
	let USIM = 'A0000000871002FF49FF0589000000FF';
	let ISIM = 'A0000000871004FFFFFFFF8906190000';
	let imsi_card = (pin_on) => (d) => (d == '00B000000A') ? '981021436587092143129000'
		: (d == '00B2010400') ? '6C14'
		: (d == '00B2010414') ? '61124F10' + ISIM + '9000'
		: (d == '00B2020400') ? '61124F10' + USIM + '9000'
		: (d == '00B0000009') ? (pin_on ? '6982' : '6109')
		: (d == '00C0000009') ? '0829261021436587099000'
		: '9000';
	let e = chans(imsi_card(false));

	e.connect('mimsi');
	eq(modem_obj('mimsi').reader_card, { iccid: '89011234567890123421', imsi: '262011234567890' },
		'EF-IMSI: read through the USIM named in EF-DIR, published with the ICCID');
	eq(map(filter(e.reader.lines, (l) => l.op == 'tpdu' && l.data != MODEM_CMD), (l) => l.data),
		[ '00A4000C023F00', '00A4000C022FE2', '00B000000A', '00A4000C022F00',
		  '00B2010400', '00B2010414', '00B2020400', '00A4040C10' + USIM,
		  '00A4000C026F07', '00B0000009', '00C0000009', '00A4000C023F00' ],
		'EF-IMSI: EF-DIR record by record (6C followed), the ADF by AID, 6F07, GET RESPONSE, MF again');
	eq(length(filter(e.logs, (m) => index(m, 'IMSI 26201…') >= 0)), 1,
		'EF-IMSI: the log shows only MCC and MNC');

	// a card with its PIN on refuses the IMSI until the PIN is verified
	let f = chans(imsi_card(true));

	f.connect('mpin');
	eq(modem_obj('mpin').reader_card, { iccid: '89011234567890123421', imsi: null },
		'EF-IMSI: a PIN-protected IMSI (6982) leaves it out; the ICCID is published');
	let own_reads = filter(f.reader.lines, (l) => l.data != MODEM_CMD);

	eq(own_reads[length(own_reads) - 1]?.data, '00A4000C023F00',
		'EF-IMSI: ...and the MF is selected again at the end');

	// a label (tag 50) before the AID is still a USIM template; an IMSI whose
	// type nibble is not 001 is not taken
	let g = chans((d) => (d == '00B000000A') ? '981021436587092143129000'
		: (d == '00B2010400') ? '611A50045553494D4F10' + USIM + '9000'
		: (d == '00B0000009') ? '0822261021436587099000'
		: '9000');

	g.connect('mlabel');
	ok(length(filter(g.reader.lines, (l) => l.data == '00A4040C10' + USIM)) == 1,
		'EF-DIR: the AID is found behind a label object');
	eq(modem_obj('mlabel').reader_card?.imsi, null,
		'EF-IMSI: a first nibble that is not type 001 with its parity is not an IMSI');
}

// --- the channel-read ICCID and the modem: one basic channel, one at a time ------
//
// The modem's APDUs and the read share the card's basic channel, whose current
// file is one per channel. Offered the card before the read is done, the
// modem's first SELECT could land between our SELECT 2FE2 and READ BINARY (the
// READ then answers from the modem's file), and ours would move the modem's.
{
	let wire = [];
	let reader = fake_reader({ ...card_model(), tpdu_delay: 10,
		answer: (d) => { push(wire, 'card:' + d); return card_model().answer(d); } });
	let client = fake_client({ wire: wire });
	let p = rsim.create({
		pin_ledger: MK_LEDGER,
		log: () => null,
		sim_changed: () => null,
		open_helper: reader.open_helper,
		helper_path: '/usr/lib/wwand/rsim-card',
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, client),
		qmi_release: (ref, c) => null,
		now: () => 1000,
	});

	client.tag = 'modem';
	p.tick('mrace', EXT);
	run_for(20);
	client.fire('CONNECT_IND', { slot: 1 });
	// an APDU the modem sends while the read is still running (a modem
	// that does not wait for the ATR, or a stale one): it waits its turn
	run_for(5);
	client.fire('APDU_IND', { slot: 1, apdu_id: 1, command: rsim.bytes('A0A40000027F20') });
	run_for(100);

	let cards = filter(wire, (w) => substr(w, 0, 5) == 'card:');
	let last_read = index(wire, 'card:00B000000A') + 1;

	eq(slice(cards, 0, 7), [ 'card:00A4000C023F00', 'card:00A4000C022FE2', 'card:00B000000A', 'card:00A4000C022F00', 'card:00B2010400', 'card:00A4000C023F00', 'card:A0A40000027F20' ],
	   'EF-ICCID read: SELECT MF, SELECT 2FE2, READ BINARY, SELECT MF again — and the modem APDU sent meanwhile only after them');
	ok(index(wire, 'modem:5') > last_read,
	   'EF-ICCID read: the card reaches the modem (its ATR) only once the read is done');
	eq(modem_obj('mrace').reader_card?.iccid, '89011234567890123421',
	   'EF-ICCID read: ...and the identity is the card\'s');
	p.stop?.();
}

// --- the identity waits for the modem's first command; a modem on its own card ---
// The remote card's identity is the core's only once the modem uses the card,
// and a modem that registers on another card without having sent one command
// is a failed session — its radio parked by the fallback (wwand-rsim#4, EG06-E).
{
	let mk = (ref, info, no_park) => {
		let logs = [], radio = [];
		let t = { now: 1000 };
		let reader = fake_reader(card_model());
		let client = fake_client();
		let mo = { state: 'READY', info: info };

		modems_by_ref[ref] = mo;
		let p = rsim.create({
			pin_ledger: MK_LEDGER,
			log: (l, m) => push(logs, l + ': ' + m),
			sim_changed: () => null,
			open_helper: reader.open_helper,
			helper_path: '/usr/lib/wwand/rsim-card',
			modem_of: (r) => ({ modem: modem_obj(r) }),
			qmi_client: (r, schema, cb) => cb(null, client),
			qmi_release: (r, c) => null,
			modem_radio: (r, on, cb) => { push(radio, [ r, on ]); if (!no_park) mo.lowpower_parked = !on; cb?.(null); },
			now: () => t.now,
		});

		return { p: p, t: t, logs: logs, radio: radio, client: client, mo: mo, reader: reader };
	};
	// the session starts with the radio parked (seen unregistered), then the
	// modem registers again — on whatever card it then uses
	let up = (x, ref, stay_registered) => {
		x.p.tick(ref, EXT);
		run_for(20);
		x.client.fire('CONNECT_IND', { slot: 1 });
		run_for(60);
		if (stay_registered)
			x.mo.lowpower_parked = false;
		x.p.tick(ref, EXT);
		run_for(20);
		// powered: own_hold() lets the core bring the radio up again
		x.mo.lowpower_parked = false;
	};

	let a = mk('mstage', { iccid: null, imsi: null });

	up(a, 'mstage');
	eq(modem_obj('mstage').reader_card, null, 'identity: staged while the modem has not used the card');
	a.client.fire('APDU_IND', { slot: 1, apdu_id: 1, command: rsim.bytes('A0F2000016') });
	run_for(20);
	eq(modem_obj('mstage').reader_card?.iccid, '89011234567890123421', 'identity: published with the first command served');
	a.reader.on_line('{"event":"removed"}');
	run_for(20);
	eq(modem_obj('mstage').reader_card, null, 'identity: withdrawn when the card leaves the reader — the next one is another card');

	let b = mk('mown', { iccid: '8988239000176000890', imsi: '901281234567890' });

	up(b, 'mown');
	b.t.now += 10;
	b.p.tick('mown', EXT);
	run_for(20);
	eq(length(filter(b.logs, (m) => index(m, 'registered on its own card (ICCID …0890)') >= 0)), 1,
	   'own card: registered on another ICCID with no command served is a failure, logged once');
	eq(modem_obj('mown').reader_card, null, 'own card: no remote identity left for the core');
	b.p.tick('mown', EXT);
	run_for(20);
	eq(length(filter(b.radio, (r) => r[1] === false)) >= 1, true, 'own card: the radio is parked (fallback off)');

	// the same ICCID, or one that is not known, is not taken for another card
	let c = mk('msame', { iccid: '89011234567890123421', imsi: null });

	up(c, 'msame');
	c.p.tick('msame', EXT);
	run_for(20);
	eq(length(filter(c.logs, (m) => index(m, 'not on the remote one') >= 0)), 0, 'own card: the remote card\'s own ICCID is not another card');

	// registered all along (a radio that does not park) on an ICCID from
	// before the session: possibly stale, not taken for the card it now uses
	let st = mk('mstale', { iccid: '8988239000176000890', imsi: null }, true);

	up(st, 'mstale', true);
	st.p.tick('mstale', EXT);
	run_for(20);
	eq(length(filter(st.logs, (m) => index(m, 'not on the remote one') >= 0)), 0,
	   'own card: an identity from before any new registration in this session decides nothing');

	let d = mk('munk', { iccid: null, imsi: null });

	up(d, 'munk');
	d.p.tick('munk', EXT);
	run_for(20);
	eq(length(filter(d.logs, (m) => index(m, 'not on the remote one') >= 0)), 0, 'own card: an unknown modem ICCID decides nothing');
}

// --- a core without the card-identity interface ----------------------------------
// The modem object is the daemon's: without deps.reader_card the identity is
// not written onto it from here; the log says once what is missing.
{
	let logs = [];
	let reader = fake_reader(card_model());
	let client = fake_client();
	let p = rsim.create({
		reader_card: null,
		pin_ledger: MK_LEDGER,
		log: (l, m) => push(logs, l + ': ' + m),
		sim_changed: () => null,
		open_helper: reader.open_helper,
		helper_path: '/usr/lib/wwand/rsim-card',
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, client),
		qmi_release: (ref, c) => null,
		now: () => 1000,
	});

	p.tick('mnoseam', EXT);
	run_for(20);
	client.fire('CONNECT_IND', { slot: 1 });
	run_for(60);
	client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(60);
	client.fire('APDU_IND', { slot: 1, apdu_id: 1, command: rsim.bytes('A0F2000016') });
	run_for(20);
	eq(modem_obj('mnoseam').reader_card, null, 'no deps.reader_card: the daemon\'s modem object is left alone');
	eq(length(filter(logs, (m) => index(m, 'no deps.reader_card') >= 0)), 1, 'no deps.reader_card: ...and the log says so, once');
}

// --- review findings (Codex, 2026-09-26) ------------------------------------------

// A reader change while the old session's goodbye is still on its way: the old
// connection-unavailable must reach the modem BEFORE the new offer, or it
// withdraws the new session's card.
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let wire = [];
	let n = 0;
	let p = mk(reader, (ref, schema, cb) => {
		let c = fake_client({ delay: 30, wire: wire });

		c.tag = sprintf('c%d', ++n);
		cb(null, c);
	}, t);

	p.tick('m0', EXT);
	run_for(80);
	p.tick('m0', { rsim_reader: 'phoenix:/dev/ttyUSB1' });
	p.tick('m0', { rsim_reader: 'phoenix:/dev/ttyUSB1' });
	run_for(150);
	p.tick('m0', { rsim_reader: 'phoenix:/dev/ttyUSB1' });
	run_for(150);

	let old_off = index(wire, 'c1:0'), new_on = index(wire, 'c2:1');

	ok(old_off >= 0 && new_on > old_off,
	   'teardown: the old connection-unavailable goes out before the new offer, not after it');
}

// a power-up still on its way when the modem powers the card down: its ATR
// must not go to the modem afterwards
{
	let t = { now: 1000 };
	let cm = card_model();
	let reader = fake_reader(cm);
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);

	p.tick('m0', EXT);
	run_for(20);
	client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);

	cm.up_delay = 50;
	let before = length(client.sent);

	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	client.fire('CARD_POWER_DOWN_IND', { slot: 1, mode: 1 });
	run_for(120);

	eq(filter(slice(client.sent, before), (x) => x.name == 'EVENT' && x.args.info.event == 5), [],
	   'stale power-up: no card-reset/ATR after the modem has powered the card down');

	let st;

	p.ops.status('m0', EXT, {}, (e, r) => { st = r; });
	eq(st.state, 'connected', 'stale power-up: ...and the state stays what the last request left');

	// a disconnect powers the card down too, not only our state
	cm.up_delay = 0;
	client.fire('CARD_POWER_UP_IND', { slot: 1 });
	run_for(20);
	client.fire('DISCONNECT_IND', { slot: 1 });
	run_for(20);
	eq(reader.lines[length(reader.lines) - 1].op, 'power_down', 'disconnect: the card is powered down');
}

// ...nor an APDU answer that comes back after a disconnect, nor a card
// inserted in the reader whose power-up the modem has overtaken
{
	let t = { now: 1000 };
	let cm = card_model();
	let reader = fake_reader(cm);
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);

	p.tick('m0', EXT);
	run_for(20);
	client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);

	let slow = reader.open_helper;
	let before = length(client.sent);

	cm.hang = true;   // the TPDU is on the card and does not come back yet
	client.fire('APDU_IND', { slot: 1, apdu_id: 77, command: rsim.bytes('A0B0000002') });
	run_for(10);
	client.fire('DISCONNECT_IND', { slot: 1 });
	cm.hang = false;
	reader.on_line('{"ok":true,"data":"12349000"}');   // the late answer
	run_for(20);
	eq(filter(slice(client.sent, before), (x) => x.name == 'APDU'), [],
	   'stale apdu: an answer after the disconnect is not sent to the modem');

	cm.up_delay = 50;
	before = length(client.sent);
	reader.on_line('{"event":"inserted"}');
	run_for(10);
	client.fire('CARD_POWER_DOWN_IND', { slot: 1, mode: 1 });
	run_for(120);
	eq(filter(slice(client.sent, before), (x) => x.name == 'EVENT' && x.args.info.event == 2), [],
	   'stale insert: no card-inserted after the modem has powered the card down');
}

// --- another modem's card (donor) -------------------------------------------------

// A scripted donor UIM with the SIM Access Profile server: connect, then the
// state becomes 2 (connected); ATR, APDU, power and reset through SAP_REQUEST.
function sap_donor(log)
{
	let st = 0;

	return fake_client({ wire: log, answer: (name, a) => {
		if (name == 'SAP_CONNECTION') {
			if (a.conn.op == 1) st = 2;
			if (a.conn.op == 0) st = 5;
			return { state: st };
		}
		if (name == 'SAP_REQUEST') {
			if (st != 2) return { __err: { error: 'qmi', code: 1 } };
			if (a.req.op == 0) return { atr: rsim.bytes(ATR) };
			if (a.req.op == 1) return { rapdu: rsim.bytes((a.apdu[1] == 0xA4) ? '9F17' : '9000') };
			return {};
		}
		return {};
	} });
}

{
	let t = { now: 1000 };
	let target = fake_client();
	let donor_log = [];
	let donor = sap_donor(donor_log);
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: (ref, c) => { c.released = true; },
		now: () => t.now,
	});
	let ext = { rsim_reader: 'modem:m1' };

	eq(rsim.cfg_of(ext).donor, { ref: 'm1', mode: 'auto', slot: null, cond: null, apdu: 'auto' },
	   'donor: SIM Access Profile by default (auto), the slot the donor runs on');

	p.tick('m0', ext);
	run_for(1200);

	let donor_ops = map(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION'), (x) => x.args.conn.op);

	eq(slice(donor_ops, 0, 2), [ 2, 1 ],
	   'donor: a link left from before is looked for first, then the donor is asked to lend its card (SAP connect)');
	ok(length(filter(donor.sent, (x) => x.name == 'SAP_REQUEST' && x.args.req.op == 0)) >= 1,
	   'donor: its ATR is read through the link');
	eq(target.events(), [ 1 ], 'donor: the card is offered to the target modem');

	target.fire('CONNECT_IND', { slot: 1 });
	run_for(50);
	target.fire('APDU_IND', { slot: 1, apdu_id: 5, command: rsim.bytes('A0A40000023F00') });
	run_for(50);

	let ans = filter(target.sent, (x) => x.name == 'APDU');

	eq(rsim.hexs(ans[0]?.args?.response), '9F17', 'donor: the target\'s command is answered by the donor\'s card');
	ok(length(filter(donor.sent, (x) => x.name == 'SAP_REQUEST' && x.args.req.op == 1 &&
	                                    rsim.hexs(x.args.apdu) == 'A0A40000023F00')) == 1,
	   'donor: ...sent unchanged through SAP_REQUEST');

	p.tick('m0', {});
	run_for(50);

	let last = donor.sent[length(donor.sent) - 1];

	eq([ last?.name, last?.args?.conn?.op, last?.args?.mode ], [ 'SAP_CONNECTION', 0, 1 ],
	   'donor: leaving hands the card back gracefully');
	ok(donor.released, 'donor: ...and releases the donor client');

	// a modem lending to itself is refused
	p.tick('m1', { rsim_reader: 'modem:m1' });
	run_for(20);
	ok(index(p.status('m1', { rsim_reader: 'modem:m1' })?.text ?? '', 'itself') >= 0,
	   'donor: a modem cannot lend its card to itself');
}

// A donor that carries out the connect but never answers it (the E392 on
// 245): the link must be ended before the client goes back, or the card stays
// lent to nobody and the next retry stacks another connect on top.
{
	let t = { now: 1000 };
	let donor = fake_client({ answer: (name, a) =>
		(name == 'SAP_CONNECTION' && a.conn.op == 1) ? { __err: { error: 'timeout' } } : {} });
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : fake_client()),
		qmi_release: (ref, c) => { c.released = true; push(c.sent, { name: 'RELEASED' }); },
		now: () => t.now,
	});

	p.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(50);

	let seq = map(donor.sent, (x) => (x.name == 'SAP_CONNECTION') ? sprintf('SAP:%d', x.args.conn.op) : x.name);
	let i_conn = index(seq, 'SAP:1'), i_disc = index(seq, 'SAP:0'), i_rel = index(seq, 'RELEASED');

	ok(i_conn >= 0 && i_disc > i_conn && i_rel > i_disc,
	   'donor: a connect that went unanswered is ended (disconnect) before the client is given back');
	eq(donor.sent[i_disc]?.args?.mode, 0, 'donor: ...immediately, so the donor gets its card back now');

	let n = length(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION' && x.args.conn.op == 1));

	t.now += 1000;
	p.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(50);
	eq(length(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION' && x.args.conn.op == 1)), n,
	   'donor: an unanswered connect is not retried on its own — each retry costs the donor its registration');
	ok(index(p.status('m0', { rsim_reader: 'modem:m1' })?.text ?? '', 'APDU mode from now on') >= 0,
	   'donor: ...and the status says it lends in APDU mode from now on');

	p.ops.restart('m0', {}, {}, () => null);
	p.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(50);
	eq(length(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION' && x.args.conn.op == 1)), n,
	   'donor: `wwandctl rsim restart` does not try SIM Access on it again (auto: APDU now)');

	// SIM Access set explicitly: the old way — say what to use, retry on restart
	let p2 = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : fake_client()),
		qmi_release: (ref, c) => { c.released = true; },
		now: () => t.now,
	});
	let ext2 = { rsim_reader: 'modem:m1', rsim_donor_mode: 'sap' };

	p.stop();
	run_for(50);
	p2.tick('m0', ext2);
	run_for(50);
	ok(index(p2.status('m0', ext2)?.text ?? '', 'rsim_donor_mode apdu') >= 0,
	   'donor, SIM Access set: the status says what to use instead');

	let n2 = length(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION' && x.args.conn.op == 1));

	p2.ops.restart('m0', {}, {}, () => null);
	p2.tick('m0', ext2);
	run_for(50);
	ok(length(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION' && x.args.conn.op == 1)) > n2,
	   'donor, SIM Access set: `wwandctl rsim restart` tries again');
	p2.stop();
	run_for(50);
}

// The donor ends the link while an answer is still on its way: the late
// answer must find no client and do nothing — a member call on null inside a
// uloop callback would end the whole daemon.
{
	let t = { now: 1000 };
	let donor_log = [];
	let donor = sap_donor(donor_log);
	let target = fake_client();
	let slow = false;
	let req = donor.request;

	// power-up answers late; the link breaks before it does
	donor.request = (name, a, cb, o) => (slow && name == 'SAP_REQUEST')
		? uloop.timer(60, () => cb(null, {}))
		: req(name, a, cb, o);

	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: (ref, c) => null,
		now: () => t.now,
	});

	p.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(1200);
	slow = true;
	target.fire('CARD_POWER_UP_IND', { slot: 1 });
	run_for(10);
	donor.fire('SAP_CONNECTION_IND', { st: { state: 5, slot: 1 } });

	let died = null;

	try { run_for(150); } catch (e) { died = e.message; }
	eq(died, null, 'donor: an answer that arrives after the link ended does nothing, and no crash');
	ok(index(p.status('m0', { rsim_reader: 'modem:m1' })?.text ?? '', 'ended the SIM Access link') >= 0,
	   'donor: the status says the donor ended the link');
}

// torn down while the event registration is still on its way: the late
// answer must not send a connect on a released client (nor crash)
{
	let t = { now: 1000 };
	let held = null;
	let donor = sap_donor([]);
	let req = donor.request;

	donor.request = (name, a, cb, o) => (name == 'REGISTER_EVENTS') ? (held = cb) : req(name, a, cb, o);

	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : fake_client()),
		qmi_release: (ref, c) => null,
		now: () => t.now,
	});

	p.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(20);
	p.tick('m0', {});
	run_for(20);

	let died = null;

	try { held?.(null, {}); run_for(20); } catch (e) { died = e.message; }
	eq(died, null, 'donor: a registration answer after teardown does nothing, and no crash');
	eq(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION' && x.args.conn.op == 1), [],
	   'donor: ...and no connect goes out on the released client');
}

// the APDU fallback: ATR and APDUs through the donor's UIM, no SAP link
{
	let t = { now: 1000 };
	let target = fake_client();
	let donor = fake_client({ answer: (name, a) =>
		(name == 'GET_ATR') ? { atr: rsim.bytes(ATR) }
		: (name == 'SEND_APDU') ? { response: rsim.bytes('9000') } : {} });
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: (ref, c) => { c.released = true; },
		modem_radio: (ref, on, cb) => cb?.(null),
		now: () => t.now,
	});
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' };

	p.tick('m0', ext);
	run_for(50);
	target.fire('CONNECT_IND', { slot: 1 });
	run_for(50);
	target.fire('APDU_IND', { slot: 1, apdu_id: 6, command: rsim.bytes('A0B0000002') });
	run_for(50);

	eq(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION'), [], 'apdu donor: no SIM Access link');
	ok(length(filter(donor.sent, (x) => x.name == 'GET_ATR')) >= 1, 'apdu donor: the ATR the donor reports');
	eq(map(filter(donor.sent, (x) => x.name == 'SEND_APDU'), (x) => rsim.hexs(x.args?.apdu)),
	   [ '00A4000C023F00', '00A4000C022FE2', '00B000000A', '00A4000C023F00', 'A0B0000002' ],
	   'apdu donor: the command goes through SEND_APDU unchanged (after the power-up EF-ICCID read)');
	eq(rsim.hexs(filter(target.sent, (x) => x.name == 'APDU')[0]?.args?.response), '9000',
	   'apdu donor: and its answer back to the target');
}

// APDU mode leaves the card with the donor: the logical channels the borrower
// opens are closed again on a card reset and when the lend ends, or the
// donor's own IMS finds every channel taken (MANAGE CHANNEL 6A81)
{
	let t = { now: 1000 };
	let target = fake_client();
	let answers = {
		'0070000001': '019000',   // the card picks channel 1
		'0070000300': '9000',     // channel 3 asked for by number
		'0070000000': '6101',     // T=0: the number comes with GET RESPONSE
		'00C0000001': '029000',   // ...channel 2
		'0070800300': '9000',     // the borrower closes 3 itself
	};
	let donor = fake_client({ answer: (name, a) =>
		(name == 'GET_ATR') ? { atr: rsim.bytes(ATR) }
		: (name == 'SEND_APDU') ? { response: rsim.bytes(answers[rsim.hexs(a?.apdu)] ?? '9000') } : {} });
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: (ref, c) => { c.released = true; },
		modem_radio: (ref, on, cb) => cb?.(null),
		now: () => t.now,
	});
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' };
	let id = 10;
	let send = (hex) => { target.fire('APDU_IND', { slot: 1, apdu_id: ++id, command: rsim.bytes(hex) }); run_for(50); };
	let closes = () => map(filter(donor.sent, (x) => x.name == 'SEND_APDU' && substr(rsim.hexs(x.args?.apdu), 0, 6) == '007080'),
		(x) => rsim.hexs(x.args?.apdu));

	p.tick('m0', ext);
	run_for(50);
	target.fire('CONNECT_IND', { slot: 1 });
	run_for(50);

	send('0070000001');
	send('0070000300');
	send('0070000000');
	send('00C0000001');
	send('0070800300');
	eq(closes(), [ '0070800300' ], 'apdu channels: nothing closed while the lend stands, only the borrower\'s own close');

	target.fire('CARD_RESET_IND', { slot: 1 });
	run_for(50);
	eq(closes(), [ '0070800300', '00708001', '00708002' ],
	   'apdu channels: a card reset closes the ones the borrower left open (1 by data byte, 2 by GET RESPONSE), not the one it closed');

	send('0070000001');
	p.tick('m0', {});
	run_for(50);
	eq(closes(), [ '0070800300', '00708001', '00708002', '00708001' ],
	   'apdu channels: the end of the lend closes what is still open');
	ok(donor.released, 'apdu channels: ...before the donor\'s client is given back');

	// the lend ends while an open is still on its way: its answer is waited
	// for, and the channel it opened is closed with the rest
	let p2 = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: (ref, c) => { c.released = true; },
		modem_radio: (ref, on, cb) => cb?.(null),
		now: () => t.now,
	});
	donor.sent = [];
	donor.released = false;
	p2.tick('m0', ext);
	run_for(50);
	target.fire('CONNECT_IND', { slot: 1 });
	run_for(50);
	target.fire('APDU_IND', { slot: 1, apdu_id: 99, command: rsim.bytes('0070000001') });
	p2.tick('m0', {});
	run_for(50);
	eq(closes(), [ '00708001' ], 'apdu channels: an open in flight at the end is waited for and closed');
}

// the AT channel: AT+CSIM (TS 27.007 §8.17), length in hex characters
{
	eq(rsim.csim_cmd('A0A40000023F00'), 'AT+CSIM=14,"A0A40000023F00"', 'csim: the length counts hex characters');
	eq(rsim.csim_answer([ '+CSIM: 4,"9F17"', 'OK' ]), '9F17', 'csim: the answer');
	eq(rsim.csim_answer([ '+CSIM: 6,"9F17"' ]), null, 'csim: a length that does not match is not an answer');

	// a donor whose UIM refuses SEND_APDU (auto): the AT channel from then on;
	// and one with no QMI UIM at all: AT from the start, with the minimal ATR
	let mk_at = (at_log) => ({ send: (cmd, cb) => {
		push(at_log, cmd);
		uloop.timer(0, () => cb(null, { lines: [ '+CSIM: 4,"9000"', 'OK' ] }));
	} });

	for (let variant in [ 'refuses', 'no_qmi' ]) {
		let t = { now: 1000 };
		let target = fake_client();
		let at_log = [];
		let donor_modem = { state: 'READY', at: mk_at(at_log) };
		let donor = fake_client({ answer: (name) =>
			(name == 'SEND_APDU') ? { __err: { error: 'qmi', code: 71 } } : (name == 'GET_ATR') ? { atr: rsim.bytes(ATR) } : {} });
		let p = rsim.create({
			log: (l, m) => null, sim_changed: () => null,
			modem_of: (ref) => ({ modem: (ref == 'm1') ? donor_modem : modem_obj(ref) }),
			qmi_client: (ref, schema, cb) => (ref == 'm1')
				? ((variant == 'no_qmi') ? cb({ error: 'unsupported' }, null) : cb(null, donor))
				: cb(null, target),
			qmi_release: (ref, c) => null,
			modem_radio: (ref, on, cb) => cb?.(null),
			now: () => t.now,
		});

		p.tick('m0', { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' });
		run_for(50);
		target.fire('CONNECT_IND', { slot: 1 });
		run_for(50);

		let ev = filter(target.sent, (x) => x.name == 'EVENT' && x.args.info.event == 5)[0];

		eq(rsim.hexs(ev?.args?.atr), (variant == 'no_qmi') ? '3B00' : ATR,
		   sprintf('at donor (%s): the ATR the donor reports, or the minimal T=0 one', variant));

		target.fire('APDU_IND', { slot: 1, apdu_id: 9, command: rsim.bytes('A0B0000002') });
		run_for(50);

		eq(at_log, [ 'AT+CSIM=14,"00A4000C023F00"', 'AT+CSIM=14,"00A4000C022FE2"', 'AT+CSIM=10,"00B000000A"', 'AT+CSIM=14,"00A4000C023F00"',
		             'AT+CSIM=10,"A0B0000002"' ],
		   sprintf('at donor (%s): the command goes over AT+CSIM (after the power-up EF-ICCID read)', variant));
		eq(rsim.hexs(filter(target.sent, (x) => x.name == 'APDU')[0]?.args?.response), '9000',
		   sprintf('at donor (%s): and its answer back to the target', variant));
	}
}

// --- named SIM readers (config wwand_simreader) -----------------------------------
{
	eq(rsim.reader_options({ type: 'wbsm', mode: 'phoenix' }).rsim_reader, 'wbsm:', 'reader: Smartmouse USB, the first one');
	eq(rsim.reader_options({ type: 'wbsm', host: 'rsim@pc.lan' }).rsim_reader, 'ssh:rsim@pc.lan:wbsm:', 'reader: ...on another machine');
	eq(rsim.reader_options({ type: 'pcsc' }).rsim_reader, 'pcsc:0', 'reader: PC/SC reader 0 by default');
	eq(rsim.reader_options({ type: 'modem', donor: 'wwmodem1', donor_mode: 'apdu' }).rsim_donor_mode, 'apdu', 'reader: a lending modem');
	ok(index(rsim.reader_options({ type: 'phoenix' }).error ?? '', 'serial port') >= 0, 'reader: a Phoenix reader without its port says why');
	ok(index(rsim.reader_options({ type: 'modem' }).error ?? '', 'donor') >= 0, 'reader: a lending modem without a donor says why');
	ok(rsim.reader_options(null).error, 'reader: a missing section is an error');
	eq(rsim.reader_options({ host: 'u@h' }).rsim_reader, 'ssh:u@h:wbsm:',
	   'reader: no type is the page\'s default, the Smartmouse USB');

	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let targets = { m0: fake_client(), m2: fake_client() };
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		open_helper: reader.open_helper,
		readers: () => ({ sm: { type: 'phoenix', device: '/dev/ttyUSB9' } }),
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, targets[ref]),
		qmi_release: () => null,
		now: () => t.now,
	});

	p.tick('m0', { rsim: 'sm' });
	run_for(30);
	eq(reader.argv?.[1], 'phoenix:/dev/ttyUSB9', 'named reader: the modem uses the reader the section defines');
	ok(index(p.status('m0', { rsim: 'sm' }).text, 'sm (phoenix:/dev/ttyUSB9)') == 0, 'named reader: the status names it');
	eq(p.card_source('m0', { rsim: 'sm' }), null, 'card source: not while the modem has not connected to it');
	targets.m0.fire('CONNECT_IND', { slot: 1 });
	run_for(30);
	eq(p.card_source('m0', { rsim: 'sm' }), 'sm', 'card source: the reader, once the modem uses its card');

	p.tick('m2', { rsim: 'sm' });
	run_for(30);
	eq(targets.m2.sent, [], 'one reader, one modem: the second modem does not take it');
	ok(index(p.status('m2', { rsim: 'sm' }).text, 'in use by modem m0') >= 0, '...and the status says who has it');

	eq(p.status('m0', { rsim: 'nope' }).level, 'error', 'named reader: an undefined reader is an error row');
	ok(index(p.status('m0', { rsim: 'nope' }).text, 'nope') >= 0, '...naming it');
}

// the sponsor: its radio parked while its card is used elsewhere (APDU), its
// identity re-read when it lends and gets back its card (SIM Access)
{
	let t = { now: 1000 };
	let target = fake_client();
	let radio = [], changed = [];
	let donor = fake_client({ answer: (name) =>
		(name == 'GET_ATR') ? { atr: rsim.bytes(ATR) } : (name == 'SEND_APDU') ? { response: rsim.bytes('9000') } : {} });
	let mods = { m0: { state: 'READY', lowpower_parked: true }, m1: { state: 'READY', lowpower_parked: false } };
	let p = rsim.create({
		log: (l, m) => null,
		sim_changed: (ref, why) => push(changed, [ ref, why ]),
		modem_radio: (ref, on, cb) => { push(radio, [ ref, on ]); cb?.(null); },
		modem_of: (ref) => ({ modem: mods[ref] ?? modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: () => null,
		now: () => t.now,
	});
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' };

	p.tick('m0', ext);
	run_for(50);
	eq(radio, [ [ 'm1', false ] ], 'sponsor (APDU): its radio is parked while its card is used elsewhere');
	ok(index(p.status('m1', {}).text, 'must stay off') >= 0 && p.status('m1', {}).level == 'warn',
	   'sponsor (APDU): still registered -> the status warns that its radio must stay off');

	mods.m1.lowpower_parked = true;
	eq(p.status('m1', {}).level, 'ok', 'sponsor (APDU): parked -> no warning');

	p.tick('m0', {});
	run_for(50);
	eq(radio[length(radio) - 1], [ 'm1', true ], 'sponsor (APDU): woken again when the lending ends');

	// SIM Access: the sponsor loses and regains its card
	changed = [];
	let sap = sap_donor([]);
	let p2 = rsim.create({
		log: (l, m) => null,
		sim_changed: (ref, why) => push(changed, [ ref, why ]),
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? sap : fake_client()),
		qmi_release: () => null,
		now: () => t.now,
	});

	p2.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(1200);
	ok(length(filter(changed, (c) => c[0] == 'm1' && index(c[1], 'lent') >= 0)) == 1,
	   'sponsor (SIM Access): lending its card runs its card-change process');

	p2.tick('m0', {});
	run_for(50);
	ok(length(filter(changed, (c) => c[0] == 'm1' && index(c[1], 'back') >= 0)) == 1,
	   'sponsor (SIM Access): ...and so does getting it back');
}

// an APDU sponsor whose radio cannot be switched off does not lend: two
// modems must never register with one card
{
	let t = { now: 1000 };
	let target = fake_client();
	let donor = fake_client({ answer: (name) =>
		(name == 'GET_ATR') ? { atr: rsim.bytes(ATR) } : (name == 'SEND_APDU') ? { response: rsim.bytes('9000') } : {} });
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: () => null,
		modem_radio: (ref, on, cb) => cb?.({ error: 'unsupported' }),
		now: () => t.now,
	});
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' };

	p.tick('m0', ext);
	run_for(50);
	eq(filter(target.sent, (x) => x.name == 'EVENT' && x.args.info.event == 1), [],
	   'apdu sponsor: its radio could not be parked, so the card is not offered to anyone');
	eq(filter(donor.sent, (x) => x.name == 'SEND_APDU'), [], 'apdu sponsor: ...and not one command reaches it');
	ok(index(p.status('m0', ext).text, 'cannot switch off the radio') >= 0, 'apdu sponsor: the status says why');

	t.now += 1000;
	p.tick('m0', ext);
	run_for(50);
	eq(filter(target.sent, (x) => x.name == 'EVENT' && x.args.info.event == 1), [],
	   'apdu sponsor: and it is not retried on its own');
}

// slots are 1..3
{
	eq(rsim.cfg_of({ rsim_reader: 'pcsc:0', rsim_slot: '0' }).slot, 1, 'slot 0 is not a slot the service serves');
	eq(rsim.cfg_of({ rsim_reader: 'pcsc:0', rsim_slot: '2' }).slot, 2, 'slot 2 is');
}

// every quote, not only the first (OpenWrt ucode replace() with /g is global;
// this pins it, since a string pattern would not be)
{
	let a = rsim.helper_argv(rsim.cfg_of({ rsim_reader: "ssh:u@h:pcsc:a'b'c;x" }), '/x', { flavor: 'openssh', exists: () => false });

	eq(a[length(a) - 1], "'rsim-card' 'pcsc:a'\\''b'\\''c;x'", 'quoting: two quotes and a metacharacter stay one word');
}

// no card in the reader: the modem's own SIM is never taken away
{
	let t = { now: 1000 };
	let cm = card_model();

	cm.present = false;

	let reader = fake_reader(cm);
	let asked = 0;
	let p = mk(reader, (ref, schema, cb) => { asked++; cb(null, fake_client()); }, t);

	p.tick('m0', EXT);
	run_for(20);

	eq(asked, 0, 'no card: the modem is not asked for the service at all');

	let st;

	p.ops.status('m0', EXT, {}, (e, r) => { st = r; });
	ok(index(st.last_error ?? '', 'no card') >= 0, 'no card: the status says so');
	eq(p.status('m0', EXT)?.level, 'error', 'status row: a failure shows as an error...');
	ok(index(p.status('m0', EXT)?.text ?? '', 'retry in') >= 0, '...with when it tries again');

	cm.present = true;
	p.tick('m0', EXT);
	run_for(20);
	eq(asked, 0, 'no card: nothing again before the backoff has passed');

	t.now += 11;
	p.tick('m0', EXT);
	run_for(20);
	eq(asked, 1, 'no card: tried again after the backoff, and the card is found');
}

// a reader the helper cannot open is not "no card"
{
	let t = { now: 1000 };
	let cm = card_model();

	cm.dead = true;

	let p = mk(fake_reader(cm), (ref, schema, cb) => cb(null, fake_client()), t);

	p.tick('m0', EXT);
	run_for(20);
	ok(index(p.status('m0', EXT)?.text ?? '', 'cannot use the reader') >= 0,
	   'dead helper: says the reader could not be used, not that there is no card');
}

// a modem without the service
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let p = mk(reader, (ref, schema, cb) => cb({ error: 'service_unavailable' }, null), t);
	let st;

	p.tick('m0', EXT);
	run_for(20);
	p.ops.status('m0', EXT, {}, (e, r) => { st = r; });
	ok(index(st.last_error ?? '', 'wwandctl rsim enable') >= 0,
	   'service missing: the status names the command that switches it on');
	eq(reader.closed, 1, 'service missing: the helper is not left running');
}

// the modem restarts: its teardown destroyed our client
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let clients = [];
	let p = mk(reader, (ref, schema, cb) => { let c = fake_client(); push(clients, c); cb(null, c); }, t);

	p.tick('m0', EXT);
	run_for(20);
	clients[0].destroyed = true;
	p.tick('m0', EXT);
	run_for(20);
	p.tick('m0', EXT);
	run_for(20);

	eq(length(clients), 2, 'modem restart: a new client, the card offered again');
	eq(clients[1].events(), [ 1 ], 'modem restart: ...offered again');
}

// a card that stops answering: the command fails and the modem hears about it
{
	let t = { now: 1000 };
	let cm = card_model();
	let reader = fake_reader(cm);
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);

	p.tick('m0', EXT);
	run_for(20);
	client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);

	cm.answer = (d) => '9';   // a response too short to carry a status word
	client.fire('APDU_IND', { slot: 1, apdu_id: 21, command: rsim.bytes('A0B0000010') });
	run_for(20);

	let a = filter(client.sent, (s) => s.name == 'APDU');

	eq(a[0]?.args?.status, 1, 'bad answer: the command is answered with status failure');
	eq(a[0]?.args?.response, null, 'bad answer: ...and no response bytes');
	eq(client.sent[length(client.sent) - 1].args?.info?.event, 4, 'bad answer: and a card error event follows');
}

// the helper dies: the session goes, the modem gets its SIM back, a retry follows
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);

	p.tick('m0', EXT);
	run_for(20);
	reader.on_exit();
	run_for(20);

	eq(client.events()[length(client.events()) - 1], 0,
	   'helper exit: connection unavailable, so the modem does not wait on a card that is gone');

	t.now += 11;
	p.tick('m0', EXT);
	run_for(20);
	eq(reader.open, 2, 'helper exit: started again after the backoff');
}

// --- which card a donor can lend: the slot it runs on ---------------------------
// The NR7101 (RG502Q) shape, HW-read on 242, 2026-09-26: two physical slots,
// both mapped to logical slot 1, the second one active.
let slots_242 = [
	{ physical: 1, active: false, logical_slot: 1, card: 'present', iccid: '89882390001186977790' },
	{ physical: 2, active: true,  logical_slot: 1, card: 'present', iccid: '89490200001022832490' },
];

let apdu_donor = () => fake_client({ answer: (name) =>
	(name == 'GET_ATR') ? { atr: rsim.bytes(ATR) } : (name == 'SEND_APDU') ? { response: rsim.bytes('9000') } : {} });

// the target m0 is held off its own card until the lent one is in use: the
// core parked it at its registration, so the plugin has none to park
let donor_plugin = (o) => { let targets = {}; return rsim.create({
	log: (l, m) => null, sim_changed: () => null,
	modem_of: (ref) => ({ modem: o.mods?.[ref]
		?? ((ref == 'm0') ? (targets[ref] ??= { state: 'READY', lowpower_parked: true }) : modem_obj(ref)) }),
	qmi_client: o.qmi_client ?? ((ref, schema, cb) => cb(null, (ref == 'm1') ? o.donor : o.target)),
	qmi_release: () => null,
	modem_radio: (ref, on, cb) => { push(o.radio ?? [], [ ref, on ]); if (o.mods?.[ref]) o.mods[ref].lowpower_parked = !on; cb?.(null); },
	sim_slots: o.sim_slots,
	sim_bring: o.sim_bring,
	modem_sections: o.modem_sections ?? (() => ({})),
	pid_alive: o.pid_alive,
	now: () => o.t.now,
}); };

// --- the CLIENT's physical slot: the RG502Q-EA uses UIM Remote slot 1 only
// while it runs on physical slot 1 (NR7101, 2026-11-21: on slot 2 one SELECT
// MF, then a power-down every 7 s). The session puts it there first, answers
// sim_slot for the bring-ups meanwhile, and puts it back once no remote card
// is wanted.
{
	let t = { now: 1000 };
	let target = fake_client(), donor = apdu_donor();
	let m0_active = 2, switches = [];
	let slots_of = (ref) => (ref == 'm0')
		? [ { physical: 1, active: m0_active == 1, logical_slot: 1, card: 'absent' },
		    { physical: 2, active: m0_active == 2, logical_slot: 1, card: 'present', iccid: '89490200001022832490' } ]
		: slots_242;
	let p = donor_plugin({ t: t, target: target, donor: donor,
		sim_slots: (ref, cb) => cb(null, { slots: slots_of(ref) }) });
	// sim_switch_slot is a dep the fake does not give by default
	p = null;
	let targets = {};
	p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: (ref == 'm0') ? (targets[ref] ??= { state: 'READY', lowpower_parked: true }) : modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: () => null,
		modem_radio: (ref, on, cb) => cb?.(null),
		sim_slots: (ref, cb) => cb(null, { slots: slots_of(ref) }),
		sim_switch_slot: (ref, phys, cb) => { push(switches, [ ref, phys ]); if (ref == 'm0') m0_active = phys; cb(null, {}); },
		modem_sections: () => ({}),
		now: () => t.now,
	});
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu', rsim_donor_slot: '2', rsim_fallback: 'local' };

	p.tick('m0', ext);
	run_for(50);
	eq(switches, [ [ 'm0', 1 ] ], 'client slot: the modem is switched to the remote card\'s physical slot first');
	eq(target.events(), [], 'client slot: ...and that attempt ends there, nothing offered yet');

	t.now += 30;
	p.tick('m0', ext);
	run_for(50);
	ok(length(target.events()) > 0, 'client slot: on the right slot the remote card is offered');
	eq(p.sim_slot('m0', ext)?.slot, 1, 'client slot: sim_slot answers the remote card\'s slot for the bring-ups');
	eq(length(switches), 1, 'client slot: no second switch while it is right');

	// the modem restarted: the session ends and the next starts a tick later —
	// the bring-up in between must still hear the remote card's slot
	target.destroyed = true;
	p.tick('m0', ext);
	run_for(50);
	eq(p.sim_slot('m0', ext)?.slot, 1, 'client slot: between two sessions (a modem restart) still the remote card\'s slot');
	target.destroyed = false;

	// the remote card switched off: back to the modem's own card's slot
	let off = { rsim_fallback: 'local' };
	p.tick('m0', off);
	run_for(50);
	t.now += 30;
	p.tick('m0', off);
	run_for(50);
	eq(switches[length(switches) - 1], [ 'm0', 2 ], 'client slot: back to physical slot 2 once no remote card is wanted');
	eq(p.sim_slot('m0', off), null, 'client slot: ...and sim_slot answers nothing any more');
}

// the switch back, made robust (Codex review): retried when refused, the
// first slot kept over a second move, rebuilt from option sim_slot after a
// daemon restart, and done at the daemon's exit with rsim_fallback local
let slot_client = (o) => {
	let st = { active: o.active ?? 2, switches: [], fail_back: o.fail_back ?? 0, t: { now: 1000 } };
	let target = fake_client(), donor = apdu_donor();
	let targets = {};
	st.target = target;
	st.p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: (ref == 'm0')
			? (targets[ref] ??= { state: 'READY', lowpower_parked: true, config: { sim_slot: o.sim_slot ?? 2 } })
			: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: () => null,
		modem_radio: (ref, on, cb) => cb?.(null),
		sim_slots: (ref, cb) => cb(null, { slots: (ref == 'm0')
			? [ { physical: 1, active: st.active == 1, logical_slot: 1, card: 'absent' },
			    { physical: 2, active: st.active == 2, logical_slot: 1, card: 'present', iccid: '89490200001022832490' } ]
			: slots_242 }),
		sim_switch_slot: (ref, phys, cb) => {
			push(st.switches, phys);
			if (phys != 1 && st.fail_back > 0) { st.fail_back--; return cb({ error: 'busy' }); }
			if (ref == 'm0') st.active = phys;
			cb(null, {});
		},
		modem_sections: () => ({}),
		now: () => st.t.now,
	});
	st.tick = (ext) => { st.p.tick('m0', ext); run_for(50); st.t.now += 30; };
	return st;
};
let on_ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu', rsim_donor_slot: '2', rsim_fallback: 'local' };
let off_ext = { rsim_fallback: 'local' };
{
	let c = slot_client({ fail_back: 1 });
	c.tick(on_ext); c.tick(on_ext);
	c.tick(off_ext); c.tick(off_ext);
	eq(c.switches, [ 1, 2 ], 'switch back: tried once the remote card is off');
	eq(c.active, 1, 'switch back: ...refused by the modem');
	c.tick(off_ext);
	eq([ c.switches, c.active ], [ [ 1, 2, 2 ], 2 ], 'switch back: tried again on the next tick, and done');
}
{
	// rsim_slot changed to 2 after a 2 -> 1 move, and that second move is
	// refused: the first record stays, so switching off still finds slot 2
	let c = slot_client({ fail_back: 1 });
	c.tick(on_ext); c.tick(on_ext);
	let on2 = { ...on_ext, rsim_slot: '2' };
	c.tick(on2); c.tick(on2); c.tick(on2);
	eq(c.switches[1], 2, 'second move: tried');
	c.tick(off_ext); c.tick(off_ext); c.tick(off_ext);
	eq(c.active, 2, 'second move refused: switching off still goes back to the first slot');
}
{
	// a daemon that restarted after moving it: the modem is on slot 1 already
	let c = slot_client({ active: 1, sim_slot: 2 });
	c.tick(on_ext); c.tick(on_ext);
	eq(c.switches, [], 'restart: already on the remote card\'s slot, nothing switched');
	c.tick(off_ext); c.tick(off_ext);
	eq(c.active, 2, 'restart: switching it off goes back to option sim_slot');
}
{
	// the daemon stops with rsim_fallback local: the modem gets its own slot back
	let c = slot_client({});
	c.tick(on_ext); c.tick(on_ext);
	eq(c.active, 1, 'exit: on the remote card\'s slot');
	ok(c.p.stop(), 'exit: stop has work on its way');
	for (let i = 0; i < 5 && c.p.busy(); i++)
		run_for(50);
	eq([ c.active, c.p.busy() ], [ 2, false ], 'exit: back on slot 2 before the daemon is let go');
}

{
	let t = { now: 1000 };
	let target = fake_client(), donor = apdu_donor();
	let p = donor_plugin({ t: t, target: target, donor: donor, sim_slots: (ref, cb) => cb(null, { slots: slots_242 }) });
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu', rsim_donor_slot: '2' };

	p.tick('m0', ext);
	run_for(50);
	target.fire('CONNECT_IND', { slot: 1 });
	run_for(20);
	target.fire('APDU_IND', { slot: 1, apdu_id: 1, command: rsim.bytes('00A40004023F00') });
	run_for(20);

	let sa = filter(donor.sent, (x) => x.name == 'SEND_APDU')[0];

	eq(sa?.args?.slot, 1, 'donor slot: physical slot 2, the active one, is logical slot 1 — which QMI takes');
}

{
	let t = { now: 1000 };
	let target = fake_client(), donor = apdu_donor();
	let p = donor_plugin({ t: t, target: target, donor: donor, sim_slots: (ref, cb) => cb(null, { slots: slots_242 }) });
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu', rsim_donor_slot: '1' };

	p.tick('m0', ext);
	run_for(50);
	eq(target.events(), [], 'donor slot: the inactive slot is not lent — it is switched off');
	ok(index(p.status('m0', ext).text, 'is not active (it runs on slot 2)') >= 0,
	   'donor slot: ...the status says so, and which slot the donor runs on');

	t.now += 1000;
	p.tick('m0', ext);
	run_for(50);
	eq(target.events(), [], 'donor slot: ...and it is not retried: the hardware will not change its mind');
}

{
	let t = { now: 1000 };
	let target = fake_client(), donor = apdu_donor();
	let p = donor_plugin({ t: t, target: target, donor: donor, sim_slots: (ref, cb) => cb({ error: 'sim_transport' }, null) });
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu', rsim_donor_slot: '2' };

	p.tick('m0', ext);
	run_for(50);
	ok(index(p.status('m0', ext).text, 'does not report its SIM slots') >= 0,
	   'donor slot: a slot other than 1 on a donor without a slot list cannot be told apart — refused');
}

// --- SIM Access: a stale link ended first; the sponsor parked; exit ---------------
{
	let t = { now: 1000 };
	let target = fake_client();
	let st = 2;   // a link left standing by a daemon that died
	let donor = fake_client({ answer: (name, a) => {
		if (name == 'SAP_CONNECTION') {
			if (a.conn.op == 1) st = 2;
			if (a.conn.op == 0) st = 5;
			return { state: st };
		}
		if (name == 'SAP_REQUEST')
			return (a.req.op == 0) ? { atr: rsim.bytes(ATR) } : {};
		return {};
	} });
	let radio = [];
	let mods = { m1: { state: 'READY', lowpower_parked: false } };
	let p = donor_plugin({ t: t, target: target, donor: donor, radio: radio, mods: mods });
	let ext = { rsim_reader: 'modem:m1' };

	p.tick('m0', ext);
	run_for(1200);

	let ops = map(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION'), (x) => [ x.args.conn.op, x.args.mode ]);

	eq(slice(ops, 0, 3), [ [ 2, null ], [ 0, 0 ], [ 1, null ] ],
	   'SAP: a link from before is ended at once, then connected anew');
	eq(radio, [ [ 'm1', false ] ], 'SAP: the sponsor is parked too — its recovery must not reset it over the lost card');
	eq(p.radio_hold('m1', {}), 'its card is lent to m0', 'radio hold: an ifup on the sponsor must not wake it');
	eq(p.radio_hold('m0', ext), 'its remote SIM modem:m1 is not connected yet',
	   'radio hold: ...the modem using the card is held too, until the modem has taken it');
	target.fire('CONNECT_IND', { slot: 1 });
	run_for(20);
	eq(p.radio_hold('m0', ext), null, 'radio hold: ...and free once it has');

	// woken behind the plugin's back: parked again on the next tick
	mods.m1.lowpower_parked = false;
	p.tick('m0', ext);
	run_for(20);
	eq(radio, [ [ 'm1', false ], [ 'm1', false ] ], 'SAP: a sponsor woken by something else is parked again');

	eq(p.stop(), true, 'exit: a lent card is on its way home — the daemon keeps its loop a moment');
	run_for(50);
	eq(radio[length(radio) - 1], [ 'm1', true ], 'exit: ...and the sponsor is woken');
	eq(p.stop(), false, 'exit: nothing left to wait for');
}

// --- the lending modem restarts under the link ----------------------------------
{
	let t = { now: 1000 };
	let target = fake_client(), donor = apdu_donor();
	let mods = { m1: { state: 'READY', lowpower_parked: false } };
	let p = donor_plugin({ t: t, target: target, donor: donor, mods: mods });
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' };

	p.tick('m0', ext);
	run_for(50);
	eq(target.events(), [ 1 ], 'donor restart: first the card is offered');

	mods.m1 = { state: 'READY', lowpower_parked: false };   // a new modem object
	p.tick('m0', ext);
	run_for(50);

	let st;

	p.ops.status('m0', ext, {}, (e, r) => { st = r; });
	ok(index(st.last_error ?? '', 'restarted') >= 0 && st.retry_at != null,
	   'donor restart: the link ends with the reason, and is tried again');
	eq(target.events(), [ 1, 0 ], 'donor restart: the target is told the card is no longer there');
}

// an AT-only donor (no QMI client at all) that restarts: its radio is woken
// even though no client was ever given back
{
	let t = { now: 1000 };
	let target = fake_client();
	let radio = [];
	let mods = { m1: { state: 'READY', lowpower_parked: false, at: { send: (c, cb) => cb(null, { lines: [] }) } } };
	let p = donor_plugin({ t: t, target: target, radio: radio, mods: mods,
		qmi_client: (ref, schema, cb) => (ref == 'm1') ? cb({ error: 'unsupported' }, null) : cb(null, target) });
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu', rsim_donor_apdu: 'at' };

	p.tick('m0', ext);
	run_for(50);
	eq(radio, [ [ 'm1', false ] ], 'AT donor: parked');

	let old = mods.m1;

	mods.m1 = { state: 'READY', lowpower_parked: false, at: { send: (c, cb) => cb(null, { lines: [] }) } };
	p.tick('m0', ext);
	run_for(50);
	eq(radio, [ [ 'm1', false ], [ 'm1', true ] ], 'AT donor: the link ends on its restart and the radio is woken, client or not');
	ok(old != null, 'AT donor: (the old object was replaced)');
}

// a donor without QMI UIM (NCM) and no mode set: SIM Access is not there,
// so it lends in APDU mode over AT+CSIM; SIM Access set explicitly is refused
{
	for (let mode in [ null, 'sap' ]) {
		let t = { now: 1000 };
		let target = fake_client();
		let radio = [];
		let sent = [];
		let mods = { m1: { state: 'READY', lowpower_parked: false,
		                   at: { send: (c, cb) => { push(sent, c); cb(null, { lines: [ '+CSIM: 4,"9000"' ] }); } } } };
		let p = donor_plugin({ t: t, target: target, radio: radio, mods: mods,
			qmi_client: (ref, schema, cb) => (ref == 'm1') ? cb({ error: 'unsupported' }, null) : cb(null, target) });
		let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: mode };

		p.tick('m0', ext);
		run_for(200);

		let st;

		p.ops.status('m0', ext, {}, (e, r) => { st = r; });

		if (mode == null) {
			eq(radio, [ [ 'm1', false ] ], 'NCM donor, auto: its radio is parked (APDU mode)');
			eq(target.events(), [ 1 ], 'NCM donor, auto: the card is offered to the target modem');
			eq(st.reader_info?.mode, 'apdu', 'NCM donor, auto: the status says APDU, not the configured auto');

			target.fire('CONNECT_IND', { slot: 1 });
			run_for(50);
			target.fire('APDU_IND', { slot: 1, apdu_id: 5, command: rsim.bytes('00A40004023F00') });
			run_for(50);

			let ans = filter(target.sent, (x) => x.name == 'APDU');

			eq(sent, [ 'AT+CSIM=14,"00A4000C023F00"', 'AT+CSIM=14,"00A4000C022FE2"', 'AT+CSIM=10,"00B000000A"', 'AT+CSIM=14,"00A4000C023F00"',
			           'AT+CSIM=14,"00A40004023F00"' ],
			   'NCM donor, auto: the command goes over AT+CSIM (after the power-up EF-ICCID read)');
			eq(rsim.hexs(ans[0]?.args?.response), '9000', 'NCM donor, auto: ...and its answer back to the target');
		}
		else {
			eq(sent, [], 'NCM donor, SIM Access set: nothing sent over AT');
			ok(index(st.last_error ?? '', 'no UIM client') >= 0,
			   sprintf('NCM donor, SIM Access set: refused with the reason (%s)', st.last_error));
		}
	}
}

// an E392 hangs on a SIM Access connect: by default it lends in APDU mode,
// and never gets a connect; SIM Access set explicitly is still tried
{
	for (let mode in [ null, 'sap' ]) {
		let t = { now: 1000 };
		let target = fake_client();
		let donor = apdu_donor();
		let mods = { m1: { state: 'READY', lowpower_parked: false, info: { model: 'E392' } } };
		let p = donor_plugin({ t: t, donor: donor, target: target, radio: [], mods: mods });
		let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: mode };

		p.tick('m0', ext);
		run_for(300);

		let connects = filter(donor.sent, (x) => x.name == 'SAP_CONNECTION' && x.args?.conn?.op == 1);

		if (mode == null) {
			eq(length(connects), 0, 'E392, auto: no SIM Access connect is sent');
			eq(target.events(), [ 1 ], 'E392, auto: its card is offered in APDU mode');
		}
		else
			eq(length(connects), 1, 'E392, SIM Access set: it is asked all the same');

		p.stop();
		run_for(50);
	}
}

// a sponsor still coming up (a daemon restart): nothing is started until it
// is ready — started early, its park had no client and refused for good
{
	let t = { now: 1000 };
	let target = fake_client();
	let donor = apdu_donor();
	let radio = [];
	let mods = { m0: { state: 'READY', lowpower_parked: true }, m1: { state: 'INIT_SERVICES', lowpower_parked: false } };
	let p = donor_plugin({ t: t, donor: donor, target: target, radio: radio, mods: mods });
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' };

	p.tick('m0', ext);
	run_for(100);
	eq([ radio, target.events() ], [ [], [] ], 'sponsor not ready: nothing started, nothing parked');

	mods.m1.state = 'READY';
	t.now += 20;
	p.tick('m0', ext);
	run_for(100);
	eq([ radio, target.events() ], [ [ [ 'm1', false ] ], [ 1 ] ], 'sponsor ready: parked, and its card offered');
	p.stop();
	run_for(50);
}

// an SFI access the donor's UIM refuses as an internal error (E392): the
// card's answer 6A81, not an I/O error that makes the target reset the card
{
	let t = { now: 1000 };
	let target = fake_client();
	let donor = fake_client({ answer: (name, a) =>
		(name == 'GET_ATR') ? { atr: rsim.bytes(ATR) }
		: (name == 'SEND_APDU') ? (((a.apdu[1] == 0xB0 && (a.apdu[2] & 0x80)) || a.apdu[1] == 0xA2) ? { __err: { error: 'qmi', code: 3 } } : { response: rsim.bytes('9000') })
		: {} });
	let p = donor_plugin({ t: t, donor: donor, target: target, radio: [] });
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' };

	p.tick('m0', ext);
	run_for(100);
	target.fire('CONNECT_IND', { slot: 1 });
	run_for(50);
	target.fire('APDU_IND', { slot: 1, apdu_id: 7, command: rsim.bytes('00B0830004') });
	run_for(50);
	target.fire('APDU_IND', { slot: 1, apdu_id: 8, command: rsim.bytes('00B0000004') });
	run_for(50);
	target.fire('APDU_IND', { slot: 1, apdu_id: 9, command: rsim.bytes('00A2010403FFFFFF') });
	run_for(50);

	let ans = map(filter(target.sent, (x) => x.name == 'APDU'), (x) => rsim.hexs(x.args?.response));

	eq(ans, [ '6A81', '9000', '6A81' ], 'refused by the donor\'s UIM (SFI read, SEARCH RECORD): answered 6A81; a plain read goes through');
	eq(rsim.sfi_access(rsim.bytes('00B2010C00')), true, 'sfi_access: READ RECORD with an SFI in P2');
	eq(rsim.sfi_access(rsim.bytes('00B2010400')), false, 'sfi_access: READ RECORD of the current EF');
	p.stop();
	run_for(50);
}

// DEREGISTER FIRST: over SIM Access the card leaves the sponsor at once, so
// its radio is parked (a detach) BEFORE the connect — not after, when it had
// already dropped off the network without one
{
	let t = { now: 1000 };
	let donor = sap_donor([]);
	let order = [];
	let req = donor.request;

	donor.request = (name, a, cb, o) => {
		if (name == 'SAP_CONNECTION' && a?.conn?.op == 1)
			push(order, 'connect');
		return req(name, a, cb, o);
	};

	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: held_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : fake_client()),
		qmi_release: () => null,
		modem_radio: (ref, on, cb) => { push(order, sprintf('%s radio %s', ref, on ? 'on' : 'off')); cb?.(null); },
		now: () => t.now,
	});

	p.tick('m0', { rsim_reader: 'modem:m1', rsim_donor_mode: 'sap' });
	run_for(300);
	eq(slice(order, 0, 2), [ 'm1 radio off', 'connect' ], 'SIM Access: the sponsor is parked (deregistered) before the connect');
	eq(length(filter(order, (x) => x == 'm1 radio off')), 1, 'SIM Access: ...once — the link coming up does not park it again');
	p.stop();
	run_for(50);
}

// the sponsor parked (deregistered) before a connect it then refuses (busy,
// QMI 52): the lending ends, and its radio comes back on
{
	let t = { now: 1000 };
	let radio = [];
	let donor = fake_client({ answer: (name, a) =>
		(name == 'SAP_CONNECTION' && a.conn.op == 1) ? { __err: { error: 'qmi', code: 52 } }
		: (name == 'SAP_CONNECTION') ? { state: 0 } : {} });
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: held_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : fake_client()),
		qmi_release: () => null,
		modem_radio: (ref, on, cb) => { push(radio, [ ref, on ]); cb?.(null); },
		now: () => t.now,
	});

	p.tick('m0', { rsim_reader: 'modem:m1', rsim_donor_mode: 'sap' });
	run_for(100);
	eq(radio, [ [ 'm1', false ] ], 'busy after the deregister: parked, and asked again after a moment');
	run_for(3300);
	eq(length(filter(donor.sent, (x) => x.name == 'SAP_CONNECTION' && x.args.conn.op == 1)), 2,
	   '...once (its data session may still be tearing down)');
	eq(radio, [ [ 'm1', false ], [ 'm1', true ] ], 'still refused: the lending ends and the sponsor\'s radio is woken again');
	p.stop();
	run_for(50);
}

// a sponsor whose firmware refuses the condition TLV as malformed (QMI 1, the
// NR7101's RG502Q): asked once more without it, and the link comes up; with a
// condition configured there is no second ask
{
	let mk = () => {
		let st = 0;
		return fake_client({ answer: (name, a) => {
			if (name == 'SAP_CONNECTION' && a.conn.op == 1) {
				if (a.cond != null) return { __err: { error: 'qmi', code: 1 } };
				st = 2;
			}
			if (name == 'SAP_REQUEST' && st == 2) {
				if (a.req.op == 0) return { atr: rsim.bytes(ATR) };
				if (a.req.op == 1) return { rapdu: rsim.bytes((a.apdu[1] == 0xA4) ? '9F17' : '9000') };
			}
			return (name == 'SAP_CONNECTION') ? { state: st } : {};
		} });
	};
	let connects = (d) => map(filter(d.sent, (x) => x.name == 'SAP_CONNECTION' && x.args.conn.op == 1), (x) => x.args.cond);

	let t = { now: 1000 }, donor = mk(), radio = [];
	let p = donor_plugin({ t: t, donor: donor, target: fake_client(), radio: radio });
	p.tick('m0', { rsim_reader: 'modem:m1', rsim_donor_mode: 'sap' });
	run_for(1500);
	eq(connects(donor), [ 3, null ], 'condition TLV refused as malformed: asked once more without it');
	eq(radio, [ [ 'm1', false ] ], '...and the link stands: the sponsor stays parked, nothing handed back');
	p.stop();
	run_for(50);

	t = { now: 1000 }; donor = mk(); radio = [];
	p = donor_plugin({ t: t, donor: donor, target: fake_client(), radio: radio });
	p.tick('m0', { rsim_reader: 'modem:m1', rsim_donor_mode: 'sap', rsim_donor_cond: '3' });
	run_for(1500);
	eq(connects(donor), [ 3 ], 'a configured condition is not dropped: one connect, refused');
	eq(radio, [ [ 'm1', false ], [ 'm1', true ] ], '...the lending ends and the sponsor is woken again');
	p.stop();
	run_for(50);
}

// a lent card: the target's client first — without one the sponsor is not
// touched (no park, no connect), where it used to be on every retry
{
	let t = { now: 1000 };
	let donor = sap_donor([]);
	let radio = [];
	let p = donor_plugin({ t: t, donor: donor, radio: radio,
		qmi_client: (ref, schema, cb) => (ref == 'm1') ? cb(null, donor) : cb({ error: 'unsupported' }, null) });

	p.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(200);
	eq([ radio, length(donor.sent) ], [ [], 0 ], 'no client on the target: the sponsor is left alone');
	p.stop();
	run_for(50);
}

// --- a modem that is not ready yet --------------------------------------------------
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let mods = { m0: { state: 'INIT_SERVICES' } };
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		open_helper: reader.open_helper, helper_path: '/x',
		modem_of: (ref) => ({ modem: mods[ref] }),
		qmi_client: (ref, schema, cb) => cb({ error: 'not_ready' }, null),
		qmi_release: () => null,
		now: () => t.now,
	});

	p.tick('m0', EXT);
	run_for(20);
	eq(reader.open, 0, 'not ready: no reader is started for a modem still bringing up its services');

	mods.m0.state = 'READY';
	p.tick('m0', EXT);
	run_for(20);

	let st;

	p.ops.status('m0', EXT, {}, (e, r) => { st = r; });
	eq([ st.last_error, st.retry_at ], [ null, null ],
	   'not ready: a client refused as not_ready is tried again on the next tick, not counted as a failure');
}

// --- commands for a card session that has ended ---------------------------------------
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);

	p.tick('m0', EXT);
	run_for(20);
	client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);

	let before = length(filter(reader.lines, (l) => l.op == 'tpdu'));

	// two commands, then a reset before any of them is answered
	client.fire('APDU_IND', { slot: 1, apdu_id: 21, command: rsim.bytes('A0A40000023F00') });
	client.fire('APDU_IND', { slot: 1, apdu_id: 22, command: rsim.bytes('A0C0000017') });
	client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(20);

	eq(length(filter(reader.lines, (l) => l.op == 'tpdu')) - before, 1,
	   'stale commands: the one waiting behind a reset never reaches the card');
	eq(filter(client.sent, (x) => x.name == 'APDU' && (x.args.apdu_id == 21 || x.args.apdu_id == 22)), [],
	   'stale commands: ...and nothing from before the reset is answered to the modem');

	// a card put into the reader starts a new card session without the
	// modem asking: what was queued for the old card is dropped as well
	before = length(filter(reader.lines, (l) => l.op == 'tpdu'));
	client.fire('APDU_IND', { slot: 1, apdu_id: 31, command: rsim.bytes('A0A40000023F00') });
	client.fire('APDU_IND', { slot: 1, apdu_id: 32, command: rsim.bytes('A0C0000017') });
	reader.on_line('{"event":"inserted"}');
	run_for(20);
	eq(length(filter(reader.lines, (l) => l.op == 'tpdu')) - before, 1,
	   'stale commands: a card inserted meanwhile — the command queued for the old one is dropped');
}

// --- the card's PIN, entered once when the card is offered ---------------------------
// The shape the wwand#80 review asked for, plugin-side: AT+CPIN? over the core's
// modem_at once the modem has the card; AT+CPIN="<pin>" ONCE per card power-up,
// latched before the command leaves; a refusal never again this session;
// deps.retry_sim once the card took it.
{
	fs.unlink(MK_LEDGER);
	let t = { now: 1000 };
	let at = [], resumed = [];
	let cpin_state = 'SIM PIN', cpin_ok = true;
	let reader = fake_reader(card_model());
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t, {
		pin_settle_ms: 20, pin_ask_wait_ms: 20,
		modem_at: (ref, cmd, cb) => {
			push(at, cmd);

			if (cmd == 'AT+CPIN?')
				return cb(null, { lines: [ sprintf('+CPIN: %s', cpin_state), 'OK' ] });

			cb(cpin_ok ? null : { error: 'cme', code: 16 }, cpin_ok ? { lines: [ 'OK' ] } : null);
		},
		retry_sim: (ref) => push(resumed, ref),
	});

	p.tick('m0', { ...EXT, pincode: '2345' });
	run_for(20);
	client.fire('CONNECT_IND', { slot: 1 });
	run_for(50);

	eq(at, [ 'AT+CPIN?', 'AT+CPIN="2345"' ], 'pin: offered, and SIM PIN -> the configured PIN entered, once');
	eq(resumed, [ 'm0' ], 'pin: ...and the core asked to resume the modem that had waited for the card');

	// a card power cycle genuinely re-arms the card's PIN: one fresh entry
	at = [];
	client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(50);
	eq(at, [ 'AT+CPIN?', 'AT+CPIN="2345"' ], 'pin: a power cycle offers the card again -> one fresh entry');

	// READY: nothing of ours to enter
	cpin_state = 'READY';
	at = [];
	client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(50);
	eq(at, [ 'AT+CPIN?' ], 'pin: a READY card is only asked');

	// a PUK is never touched: the attempts are spent, unblocking is the
	// operator's
	cpin_state = 'SIM PUK';
	at = [];
	client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(50);
	eq(at, [ 'AT+CPIN?' ], 'pin: a PUK card is sent nothing but the question');

	// an unreadable PIN state: the question repeats a few times, then stops —
	// never answered by entering anything blind
	cpin_state = '';
	at = [];
	client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(150);
	eq(at, [ 'AT+CPIN?', 'AT+CPIN?', 'AT+CPIN?' ], 'pin: no +CPIN answer -> asked three times, nothing entered');

	// a refused entry (a wrong PIN) burns its attempt and latches: this
	// power cycle's entry goes out — and is refused
	cpin_state = 'SIM PIN';
	cpin_ok = false;
	at = [];
	client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(50);
	eq(at, [ 'AT+CPIN?', 'AT+CPIN="2345"' ], 'pin: the entry of its power cycle is sent — and refused');
	at = [];
	client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(50);
	eq(at, [], 'pin: ...then never again this session, not even the question');
	at = [];
	client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(50);
	eq(at, [], 'pin: ...nor after another');

	// nothing configured: the card is asked (the question costs nothing),
	// its PIN is never guessed
	{
		let at2 = [], logs2 = [];
		let reader2 = fake_reader(card_model());
		let client2 = fake_client();
		let p2 = rsim.create({
			pin_settle_ms: 20, pin_ask_wait_ms: 20, pin_ledger: MK_LEDGER,
			log: (l, m) => push(logs2, m),
			sim_changed: () => null,
			open_helper: reader2.open_helper, helper_path: '/usr/lib/wwand/rsim-card',
			modem_of: (ref) => ({ modem: modem_obj(ref) }),
			qmi_client: (ref, schema, cb) => cb(null, client2),
			qmi_release: (ref, c) => { c.released = true; },
			now: () => 5000,
			modem_at: (ref, cmd, cb) => {
				push(at2, cmd);
				cb(null, { lines: [ '+CPIN: SIM PIN', 'OK' ] });
			},
		});

		p2.tick('m9', EXT);
		run_for(20);
		client2.fire('CONNECT_IND', { slot: 1 });
		run_for(50);
		eq(at2, [ 'AT+CPIN?' ], 'pin: no pincode configured -> asked, nothing entered');
		ok(length(filter(logs2, (m) => index(m, 'none is configured for it') >= 0)) == 1,
		   'pin: ...and the log says what is missing');
	}
}

// --- the refusal ledger: a refused (card, PIN) pair is never tried again -----------
// The reboot case is the one that bricks cards: a session-scoped latch resets
// with every restart, and each restart spends one of the card's three attempts
// on the same wrong PIN. The ledger persists the refusal, keyed by the card's
// ICCID (the power-up EF-ICCID read supplies it here).
{
	let LED = '/tmp/test-rsim-pin-ledger.json';

	fs.unlink(LED);
	fs.unlink(MK_LEDGER);

	let mkp = (t0, more) => {
		let r = { at: [], logs: [], cpin: 'SIM PIN', ok: true,
			reader: fake_reader(card_model()), client: fake_client() };

		r.p = rsim.create({
			pin_settle_ms: 20, pin_ask_wait_ms: 20, pin_ledger: LED,
			log: (l, m) => push(r.logs, m),
			sim_changed: () => null,
			open_helper: r.reader.open_helper, helper_path: '/usr/lib/wwand/rsim-card',
			modem_of: (ref) => ({ modem: modem_obj(ref) }),
			qmi_client: (ref, schema, cb) => cb(null, r.client),
			qmi_release: (ref, c) => { c.released = true; },
			now: () => t0.now,
			modem_at: (ref, cmd, cb) => {
				push(r.at, cmd);

				if (cmd == 'AT+CPIN?')
					return cb(null, { lines: [ sprintf('+CPIN: %s', r.cpin), 'OK' ] });

				cb(r.ok ? null : { error: 'cme', code: 16 }, r.ok ? { lines: [ 'OK' ] } : null);
			},
			retry_sim: () => null,
			...(more ?? {}),
		});

		return r;
	};

	// one refusal, persisted
	let a = mkp({ now: 1000 });
	a.ok = false;
	a.p.tick('m0', { ...EXT, pincode: '2345' });
	run_for(20);
	a.client.fire('CONNECT_IND', { slot: 1 });
	run_for(60);

	eq(a.at, [ 'AT+CPIN?', 'AT+CPIN="2345"' ], 'ledger: the session sends its one entry — and the card refuses it');
	let led = json(fs.readfile(LED) ?? '{}');
	ok(led['89011234567890123421']?.pin == '2345', 'ledger: the refusal is persisted, keyed by the card\'s ICCID');
	eq(fs.stat(LED)?.mode & 0077, 0, 'ledger: the file holding the PIN is readable by its owner only');
	ok(!fs.access(LED + '.new'), 'ledger: ...written in full before it replaces the old one');
	ok(length(filter(a.logs, (m) => index(m, 'never tried again') >= 0)) == 1,
	   'ledger: ...and the log says so, with the way out');

	// THE REBOOT CASE: a fresh instance, the same ledger — the question may
	// be asked, the PIN is never sent again
	let b = mkp({ now: 9000 });
	b.p.tick('m0', { ...EXT, pincode: '2345' });
	run_for(20);
	b.client.fire('CONNECT_IND', { slot: 1 });
	run_for(60);

	eq(b.at, [ 'AT+CPIN?' ], 'ledger: after a restart, the refused PIN is never sent again');
	let row = b.p.status('m0', { ...EXT, pincode: '2345' });
	ok(row?.level == 'error' && index(row?.text ?? '', 'pin-clear') >= 0,
	   'ledger: the status row says the card refused the pin, and how to clear it');

	// the operator fixes the pin: the CHANGED pair gets exactly one chance
	b.p.tick('m0', { ...EXT, pincode: '9999' });
	b.client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(60);
	eq(b.at, [ 'AT+CPIN?', 'AT+CPIN?', 'AT+CPIN="9999"' ], 'ledger: a changed pin re-arms one fresh entry');
	ok(json(fs.readfile(LED) ?? '{}')['89011234567890123421'] == null,
	   'ledger: the successful entry forgets the old refusal');

	// the card's own binding wins: a wwand_sim section with a pincode is
	// entered INSTEAD of the modem-wide one — one card's pin never reaches
	// another card
	let c = mkp({ now: 20000 }, { sim_sections: () => ({
		// a section of another card of the same issuer: its pin is not this card's
		wwsim_8901123456: { iccid: '8901123456', pincode: '4444' },
		wwsim_89011234567890123421: { iccid: '89011234567890123421', pincode: '1111' },
	}) });
	c.p.tick('m0', { ...EXT, pincode: '2345' });
	run_for(20);
	c.client.fire('CONNECT_IND', { slot: 1 });
	run_for(60);
	eq(filter(c.at, (x) => substr(x, 0, 8) == 'AT+CPIN='), [ 'AT+CPIN="1111"' ],
	   'ledger: the card\'s wwand_sim pincode is entered, not the modem-wide one');

	// only another card of the issuer has a section: its pin never reaches
	// this card (a 10-digit prefix is about one issuer) — the modem-wide one does
	{
		fs.unlink(LED);
		let e = mkp({ now: 30000 }, { sim_sections: () => ({ wwsim_x: { iccid: '8901123456', pincode: '4444' } }) });
		e.p.tick('m0', { ...EXT, pincode: '2345' });
		run_for(20);
		e.client.fire('CONNECT_IND', { slot: 1 });
		run_for(60);
		eq(filter(e.at, (x) => substr(x, 0, 8) == 'AT+CPIN='), [ 'AT+CPIN="2345"' ],
		   'pin binding: a section whose iccid is only a prefix of the card\'s is not the card\'s');
		e.p.stop?.();
	}

	// the explicit way back in: pin_clear
	c.ok = false;
	c.client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(60);
	eq(json(fs.readfile(LED) ?? '{}')['89011234567890123421']?.pin, '1111',
	   'ledger: the refused card-bound pin is persisted too');
	let cleared = null;
	c.p.ops.pin_clear('m0', { ...EXT, pincode: '2345' }, {}, (e, r2) => { cleared = r2; });
	ok(cleared?.ok == true && +cleared?.cleared >= 1, 'ledger: pin_clear answers');
	eq(json(fs.readfile(LED) ?? '{}'), {}, 'ledger: ...and empties the ledger');
	c.ok = true;
	c.client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(60);
	eq(filter(c.at, (x) => substr(x, 0, 8) == 'AT+CPIN='), [ 'AT+CPIN="1111"', 'AT+CPIN="1111"', 'AT+CPIN="1111"' ],
	   'ledger: after pin-clear the configured pin is tried again — once per power-up, as always (success, refusal, retry)');

	// the one-shot force vouches past the ledger — and is consumed by the
	// one entry it buys
	let d = mkp({ now: 40000 });
	d.ok = false;
	d.p.tick('m0', { ...EXT, pincode: '2345' });
	run_for(20);
	d.client.fire('CONNECT_IND', { slot: 1 });
	run_for(60);
	eq(d.at, [ 'AT+CPIN?', 'AT+CPIN="2345"' ], 'ledger: (d) the first refusal');
	d.at = [];

	d.p.ops.pin_force('m0', { ...EXT, pincode: '2345' }, {}, (e, r2) => { cleared = r2; });
	d.client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(60);
	eq(d.at, [ 'AT+CPIN?', 'AT+CPIN="2345"' ], 'ledger: pin-force buys exactly one entry past the refusal');
	d.at = [];
	d.client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(60);
	eq(d.at, [], 'ledger: ...and is spent: the session latches, the next power-up sends nothing');

	fs.unlink(LED);
}

// --- the ledger holds refusals only ---------------------------------------------
// The ledger blocks a (card, PIN) pair across reboots, so only an answer that
// says the CARD refused the PIN may go in: CME 16, CME 12 (that refusal spent
// the last attempt), or a VERIFY carrying our PIN answered 63Cx in the APDU
// stream. A timeout or a bare ERROR may never have reached the card — written
// as a refusal, the right PIN would stay blocked for good.
{
	let LED = '/tmp/test-rsim-pin-ledger-only.json';

	let run = (answer, opts) => {
		fs.unlink(LED);

		let r = { at: [], logs: [] };
		let card = card_model();

		card.answer = (d) => (substr(d, 0, 4) == '0020' && length(d) > 10) ? '63C2'
			: card_model().answer(d);
		r.reader = fake_reader(card);
		r.client = fake_client();
		r.p = rsim.create({
			pin_settle_ms: 20, pin_ask_wait_ms: 20, pin_ledger: LED,
			log: (l, m) => push(r.logs, l + ': ' + m),
			sim_changed: () => null,
			open_helper: r.reader.open_helper, helper_path: '/usr/lib/wwand/rsim-card',
			modem_of: (ref) => ({ modem: modem_obj(ref) }),
			qmi_client: (ref, schema, cb) => cb(null, r.client),
			qmi_release: (ref, c) => null,
			now: () => 1000,
			modem_at: (ref, cmd, cb) => {
				push(r.at, cmd);

				if (cmd == 'AT+CPIN?')
					return cb(null, { lines: [ '+CPIN: SIM PIN', 'OK' ] });

				// the modem's own VERIFY with the PIN, through the card,
				// before its AT answer comes back
				if (opts?.verify)
					r.client.fire('APDU_IND', { slot: 1, apdu_id: 77, command: rsim.bytes('002000010832333435FFFFFFFF') });
				uloop.timer(20, () => cb(answer, null));
			},
			retry_sim: () => null,
		});
		r.p.tick('m0', { ...EXT, pincode: opts?.pin ?? '2345' });
		run_for(20);
		r.client.fire('CONNECT_IND', { slot: 1 });
		run_for(80);
		r.led = json(fs.readfile(LED) ?? '{}');
		r.client.fire('CARD_RESET_IND', { slot: 1 });
		run_for(60);

		return r;
	};
	let entries = (r) => filter(r.at, (x) => substr(x, 0, 8) == 'AT+CPIN=');
	let refused = (r) => r.led['89011234567890123421']?.pin == '2345';

	let a = run({ error: 'timeout' });
	ok(!refused(a), 'ledger only: a timeout is not a refusal — nothing persisted');
	eq(entries(a), [ 'AT+CPIN="2345"' ], 'ledger only: ...but not entered again this session');
	ok(length(filter(a.logs, (m) => index(m, 'outcome is unknown') >= 0)) == 1,
	   'ledger only: ...and the log says the outcome is unknown');

	let b = run({ error: 'ERROR' });
	ok(!refused(b), 'ledger only: a bare ERROR (a modem that wants another syntax) is not a refusal');

	let c = run({ error: 'cme', code: '3' });
	ok(!refused(c), 'ledger only: CME 3 (operation not allowed) is not a refusal');

	let d = run({ error: 'cme', code: '12' });
	ok(refused(d), 'ledger only: CME 12 (PUK required after the entry) is one');

	let e = run({ error: 'cme', code: '16' });
	ok(refused(e), 'ledger only: CME 16 (incorrect password) is one');

	let f = run({ error: 'ERROR' }, { verify: true });
	ok(refused(f), 'ledger only: a bare ERROR with our VERIFY answered 63Cx by the card is one');

	let f2 = run({ error: 'ERROR' }, { verify: true, pin: '9876' });
	ok(!(f2.led['89011234567890123421']?.pin), 'ledger only: a VERIFY of ANOTHER pin answered 63Cx is not a refusal of ours');

	let g = run(null, { pin: '23"45' });
	eq(entries(g), [], 'pin syntax: a configured PIN that is not 4-8 digits is never put into an AT command');

	fs.unlink(LED);
}

// --- the card-side retry guard: 63Cn read from the card's own VERIFY answers ---
// The count the card itself reports guards the entry: a PIN1 burned elsewhere
// (63C1 = one attempt left) is not entered — and a PIN2 (fixed dialing) refusal
// says nothing about PIN1's counter, so it must NOT block (the P2 filter).
{
	let LED = '/tmp/test-rsim-pin-guard.json';

	fs.unlink(LED);

	let mk_guard = (t0, card) => {
		let r = { at: [], logs: [], cpin: 'SIM PIN', ok: true,
			reader: fake_reader(card), client: fake_client() };

		r.p = rsim.create({
			pin_settle_ms: 20, pin_ask_wait_ms: 20, pin_ledger: LED,
			log: (l, m) => push(r.logs, m),
			sim_changed: () => null,
			open_helper: r.reader.open_helper, helper_path: '/usr/lib/wwand/rsim-card',
			modem_of: (ref) => ({ modem: modem_obj(ref) }),
			qmi_client: (ref, schema, cb) => cb(null, r.client),
			qmi_release: (ref, c) => { c.released = true; },
			now: () => t0.now,
			modem_at: (ref, cmd, cb) => {
				push(r.at, cmd);

				if (cmd == 'AT+CPIN?')
					return cb(null, { lines: [ sprintf('+CPIN: %s', r.cpin), 'OK' ] });

				cb(r.ok ? null : { error: 'cme', code: 16 }, r.ok ? { lines: [ 'OK' ] } : null);
			},
			retry_sim: () => null,
		});

		return r;
	};

	// a card whose VERIFY answers 63C1 (one attempt left), whatever P2 it names
	let burned = () => {
		let base = card_model();

		return { ...base, answer: (d) => (substr(d, 2, 2) == '20') ? '63C1' : base.answer(d) };
	};

	// a PIN1 VERIFY burned elsewhere: the entry is refused here, with the way out
	let g1 = mk_guard({ now: 1000 }, burned());
	g1.p.tick('m0', { ...EXT, pincode: '2345' });
	run_for(20);
	g1.client.fire('CONNECT_IND', { slot: 1 });
	run_for(10);
	g1.client.fire('APDU_IND', { slot: 1, apdu_id: 50, command: rsim.bytes('00200001083132333435363738') });
	run_for(60);

	eq(g1.at, [ 'AT+CPIN?' ], 'guard: one PIN attempt left on the card -> asked, not entered');
	ok(length(filter(g1.logs, (m) => index(m, 'attempts remaining') >= 0)) == 1,
	   'guard: ...and the log says so, with pin-force as the way out');

	// a PIN2 (fixed dialing) VERIFY burned: PIN1's counter is untouched
	let g2 = mk_guard({ now: 9000 }, burned());
	g2.p.tick('m0', { ...EXT, pincode: '2345' });
	run_for(20);
	g2.client.fire('CONNECT_IND', { slot: 1 });
	run_for(10);
	g2.client.fire('APDU_IND', { slot: 1, apdu_id: 51, command: rsim.bytes('00200081083132333435363738') });
	run_for(60);

	eq(g2.at, [ 'AT+CPIN?', 'AT+CPIN="2345"' ], 'guard: a refused PIN2 does not block the PIN1 entry');

	fs.unlink(LED);
}

// --- review round: races and leftovers ----------------------------------------------

// the link ends while the sponsor's radio is still being parked: the late
// park answer must be undone, not leave the radio off for good
{
	let t = { now: 1000 };
	let target = fake_client(), donor = apdu_donor();
	let radio = [], pending = null;
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		modem_of: (ref) => ({ modem: held_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: () => null,
		modem_radio: (ref, on, cb) => { push(radio, [ ref, on ]); if (on) cb?.(null); else pending = cb; },
		sim_slots: (ref, cb) => cb(null, { slots: [] }),
		now: () => t.now,
	});
	let ext = { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' };

	p.tick('m0', ext);
	run_for(30);
	ok(pending != null, 'park in flight: the park request is out');
	p.tick('m0', {});          // the remote card switched off meanwhile
	run_for(20);
	pending(null);             // ...and then the park succeeds
	eq(radio[length(radio) - 1], [ 'm1', true ], 'park in flight: the late park is undone — the radio is woken');
}

// a helper line that is not JSON (an SSH banner) is logged, not fatal
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);
	let died = null;

	p.tick('m0', EXT);
	run_for(20);
	try { reader.on_line('Welcome to pc.lan!'); } catch (e) { died = e.message; }
	eq(died, null, 'helper: a line that is not JSON does not throw (it would end the daemon)');
}

// a hold is for the configuration that failed: a changed one is tried
{
	let t = { now: 1000 };
	let target = fake_client(), donor = apdu_donor();
	let p = donor_plugin({ t: t, target: target, donor: donor, sim_slots: (ref, cb) => cb(null, { slots: slots_242 }) });

	p.tick('m0', { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu', rsim_donor_slot: '1' });
	run_for(50);
	eq(target.events(), [], 'hold: the inactive slot is held');

	p.tick('m0', { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu', rsim_donor_slot: '2' });
	run_for(50);
	eq(target.events(), [ 1 ], 'hold: switched to the active slot, the card is offered without a restart');
}

// SIM Access: the state indication and the status poll both report the link
// up — it is taken up once
{
	let t = { now: 1000 };
	let target = fake_client();
	let changed = [], radio = [];
	let st = 0;
	// every answer takes 250 ms: the state poll's request is in flight when
	// the indication arrives — the window a second up() would come through
	let donor = fake_client({ delay: 250, answer: (name, a) => {
		if (name == 'SAP_CONNECTION') {
			if (a.conn.op == 1) st = 2;
			return { state: st };
		}
		return (name == 'SAP_REQUEST' && a.req.op == 0) ? { atr: rsim.bytes(ATR) } : {};
	} });
	let p = rsim.create({
		log: (l, m) => null, sim_changed: (ref, why) => push(changed, ref),
		modem_of: (ref) => ({ modem: held_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, (ref == 'm1') ? donor : target),
		qmi_release: () => null,
		// answered later, like the real one: the window the second report
		// lands in
		modem_radio: (ref, on, cb) => { push(radio, [ ref, on ]); uloop.timer(400, () => cb?.(null)); },
		now: () => t.now,
	});

	p.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(1100);
	donor.fire('SAP_CONNECTION_IND', { st: { slot: 1, state: 2 } });
	run_for(1500);
	eq([ length(filter(changed, (r) => r == 'm1')), length(radio) ], [ 1, 1 ],
	   'SAP: the link is taken up once — one card change, one park — however it is reported');
}

// donor_test on a card lent right now is refused
{
	let t = { now: 1000 };
	let target = fake_client(), donor = apdu_donor();
	let p = donor_plugin({ t: t, target: target, donor: donor });
	let res = null;

	p.tick('m0', { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' });
	run_for(50);
	p.ops.donor_test('m1', {}, {}, (e, r) => { res = e; });
	eq(res?.error, 'busy', 'donor test: refused while the card is lent — it would end the live link');
}

// the offer's answer arriving after the session has failed does not revive it
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client({ delay: 50 });
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);

	p.tick('m0', EXT);
	run_for(10);               // the offer is on its way
	reader.on_exit();          // ...when the helper dies
	run_for(100);

	let st;

	p.ops.status('m0', EXT, {}, (e, r) => { st = r; });
	ok(st.retry_at != null && st.state != 'waiting',
	   'late offer answer: the failed session stays failed, its backoff stands');
}

// a card inserted while the modem is not on the remote card changes nothing
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client();

	changes = [];
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t);

	p.tick('m0', EXT);
	run_for(20);               // offered, not connected
	reader.on_line('{"event":"inserted"}');
	run_for(20);
	eq([ changes, client.events() ], [ [], [ 1 ] ],
	   'inserted while only offered: the modem runs on its own card — no card-inserted, no identity wipe');
}

// soft retries are not free for ever
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let p = mk(reader, (ref, schema, cb) => cb({ error: 'not_ready' }, null), t);

	for (let i = 0; i < 4; i++) {
		p.tick('m0', EXT);
		run_for(20);
	}

	let st;

	p.ops.status('m0', EXT, {}, (e, r) => { st = r; });
	ok(st.retry_at != null, 'soft: the fourth not-ready in a row counts, and backs off');
}

// the hand-back of a SIM Access link takes its time: until it is done the
// sponsor's radio stays held and the daemon's exit waits for it
{
	let t = { now: 1000 };
	let target = fake_client();
	let st = 0;
	let donor = fake_client({ delay: 200, answer: (name, a) => {
		if (name == 'SAP_CONNECTION') {
			if (a.conn.op == 1) st = 2;
			if (a.conn.op == 0) st = 5;
			return { state: st };
		}
		return (name == 'SAP_REQUEST' && a.req.op == 0) ? { atr: rsim.bytes(ATR) } : {};
	} });
	let p = donor_plugin({ t: t, target: target, donor: donor });

	p.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(2500);
	ok(p.radio_hold('m1', {}) != null, 'hand-back: lending — held');

	eq(p.stop(), true, 'hand-back: the stop has work in flight');
	ok(p.busy(), 'hand-back: ...the SAP disconnect is on its way, the exit waits');
	ok(index(p.radio_hold('m1', {}) ?? '', 'handed back') >= 0, 'hand-back: ...and the radio stays held meanwhile');
	run_for(600);
	eq([ p.busy(), p.radio_hold('m1', {}) ], [ false, null ], 'hand-back: once it is back, neither');
}

// a sponsor is held from its configuration, before any link stands: after a
// daemon restart there is no session yet, and it must not register meanwhile
{
	let t = { now: 1000 };
	let secs = { m0: { rsim_reader: 'modem:m1', rsim_donor_mode: 'apdu' }, m1: {} };
	let p = donor_plugin({ t: t, target: fake_client(), donor: apdu_donor(), modem_sections: () => secs });

	eq(p.radio_hold('m1', {}), 'it is the SIM sponsor of m0', 'config hold: the sponsor is held with no session yet');
	eq(p.radio_hold('m0', secs.m0), 'its remote SIM modem:m1 is not connected yet',
	   'config hold: the modem using the card is held as well — not on its own card either');

	secs = { m0: {}, m1: {} };
	t.now++;
	eq(p.radio_hold('m1', {}), null, 'config hold: configured away, the hold goes');
	eq(p.radio_hold('m0', secs.m0), null, 'config hold: ...for both');
}

// --- the AT init step that allows a Qualcomm modem to lend its card over SAP --------
{
	let t = { now: 100 };
	let p = donor_plugin({ t: t, target: fake_client(), donor: fake_client() });
	let q = { protocol: 'qmi', manufacturer: 'Quectel', model: 'RG502Q-EA' };
	let st = p.at_init('m1', {}, q);

	eq(length(st), 1, 'sap init: a Qualcomm (QMI) modem from Quectel gets the step');
	eq([ st[0].check, st[0].set, st[0].reset ],
	   [ 'AT+QNVFR="/nv/item_files/modem/qmi/uim/sap_security_restrictions"',
	     'AT+QNVFW="/nv/item_files/modem/qmi/uim/sap_security_restrictions",00', true ],
	   'sap init: read the EFS item, write 00 only when it differs, then one reset');
	ok(match('+QNVFR: 00', regexp(st[0].want)) && match('+QNVFR: "00"', regexp(st[0].want)) && !match('+QNVFR: 01', regexp(st[0].want)),
	   'sap init: "already set" is 00, quoted or not, and nothing else');
	eq(length(p.at_init('m1', {}, { ...q, protocol: 'mbim' })), 1, 'sap init: MBIM too (Qualcomm with the QMI passthrough)');
	eq(p.at_init('m1', {}, { ...q, protocol: 'ncm' }), [], 'sap init: not an NCM modem (not Qualcomm UIM)');
	eq(p.at_init('m1', {}, { protocol: 'qmi', manufacturer: 'Huawei Technologies Co., Ltd.' }), [],
	   'sap init: a Qualcomm modem of a vendor whose EFS command is unknown: nothing (no failing command every start)');
	eq(p.at_init('m1', { rsim_sap_auto: '0' }, q), [], 'sap init: off with rsim_sap_auto 0');

	// a UIM without the SIM Access service (error 71): left out once known
	let mods = { m1: { state: 'READY' } };
	let p2 = donor_plugin({ t: t, target: fake_client(), mods: mods,
		qmi_client: (ref, schema, cb) => cb(null, fake_client({ answer: () => ({ __err: { error: 'qmi', code: 71 } }) })) });

	p2.tick('m1', {});
	run_for(50);
	eq(p2.at_init('m1', {}, q), [], 'sap init: a UIM that has no SAP is left out');
}

// --- what the reader is: the helper's info event, kept for the status ------------
{
	let t = { now: 3000 };
	let reader = fake_reader(card_model());
	let p = mk(reader, (ref, schema, cb) => cb(null, fake_client()), t);

	p.tick('m0', EXT);
	run_for(50);
	reader.on_line('{"event":"info","backend":"phoenix","reader":"/dev/ttyUSB0","usb_product":"CP2102","clock_khz":3579}');

	let st = null;

	p.ops.status('m0', EXT, {}, (e, r) => { st = r; });
	eq(st?.reader_info, { backend: 'phoenix', reader: '/dev/ttyUSB0', usb_product: 'CP2102', clock_khz: 3579 },
	   'info: the reader\'s info event is kept for the status');
	ok(st?.state != 'failed', 'info: ...and is not taken for an answer');
	p.stop();
	run_for(50);
}

// the lending router's settings for its card: kept here as the card's
// wwand_sim (sim_upsert, origin rsim), and not in the status
{
	let t = { now: 3000 };
	let reader = fake_reader(card_model());
	let ups = [];
	let p = mk(reader, (ref, schema, cb) => cb(null, fake_client()), t,
		{ sim_upsert: (iccid, f, origin) => { push(ups, [ iccid, f, origin ]); return { written: true, section: 'wwsim_' + iccid }; } });

	p.tick('m0', EXT);
	run_for(50);
	reader.on_line('{"event":"info","backend":"wwand","reader":"m1","iccid":"89882390001760008921","sim":{"apn":"apn.global-m2m.net","pdp_type":null,"auth":"both","username":"gdsp","password":"gdsp","source":"sim"}}');

	let st = null;

	p.ops.status('m0', EXT, {}, (e, r) => { st = r; });
	eq(ups, [ [ '89882390001760008921', { apn: 'apn.global-m2m.net', pdp_type: null, auth: 'both', username: 'gdsp', password: 'gdsp' }, 'rsim' ] ],
	   'lender settings: kept as the card\'s wwand_sim, origin rsim');
	eq(st?.reader_info?.sim, null, 'lender settings: ...not in the status (the password)');
	eq(st?.reader_info?.iccid, '89882390001760008921', 'lender settings: (the rest of the info is kept)');

	// no APN: nothing to keep
	reader.on_line('{"event":"info","backend":"wwand","reader":"m1","iccid":"89882390001760008921","sim":null}');
	eq(length(ups), 1, 'lender settings: none sent, nothing written');
	p.stop();
	run_for(50);
}

// --- a lend of a card the modem does not run on (rsim_lend_switch) -------------
// Another slot or an eSIM profile: lend_prepare takes the modem there one
// step at a time (wwand's sim_bring), only with the option set; once no lend
// of it runs any more, the tick takes it back to the card it ran on.
{
	let t = { now: 1000 };
	let A = '89490200001022832490', B = '89882390001598474352';
	let brings = [];
	let mo = modem_obj('m1');
	mo.info = { iccid: A };
	// B is in slot 2 as an eSIM profile: a slot switch, the card read, the
	// profile enabled, then the modem runs it; and back: the slot switch only
	let bring = (ref, iccid, cb) => {
		push(brings, iccid);
		let n = length(filter(brings, (x) => x == iccid));
		if (iccid == B)
			return (n == 1) ? cb(null, { action: 'slot', slot: 2 })
				: (n == 2) ? cb(null, { action: 'enable', slot: 2 })
				: ((mo.info.iccid = B), cb(null, { action: 'ok' }));
		if (n == 1)
			return cb(null, { action: 'slot', slot: 1 });
		mo.info.iccid = A;
		cb(null, { action: 'ok' });
	};
	let p = donor_plugin({ t: t, target: fake_client(), donor: sap_donor([]), sim_bring: bring });
	let op = (name, ref, ext, args) => {
		let res = null;
		p.ops[name](ref, ext, args, (e, r) => { res = e ? { err: e } : r; });
		run_for(200);
		return res;
	};
	let on = { rsim_lend_switch: '1' };

	eq(op('lend_prepare', 'm1', {}, { iccid: B })?.err?.error, 'not_allowed',
		'lend switch: refused without option rsim_lend_switch');
	eq(brings, [], 'lend switch: ...and nothing switched');

	eq(op('lend_prepare', 'm1', on, { iccid: B + 'F' }), { ready: false, step: 'switching to SIM slot 2' },
		'lend switch: the first step, the slot');
	eq(op('lend_prepare', 'm1', on, { iccid: B }), { ready: false, step: 'enabling eSIM profile ' + B },
		'lend switch: the next step, the profile');
	eq(op('lend_prepare', 'm1', on, { iccid: B }), { ready: true }, 'lend switch: then the modem runs it');
	eq(op('lend_prepare', 'm1', on, { iccid: B }), { ready: true }, 'lend switch: asked again, nothing more to do');
	eq(length(brings), 3, 'lend switch: three steps, no more');

	eq(op('lend_open', 'm1', on, { mode: 'sap', client: '10.0.0.8', pid: 4799 })?.err?.error, 'busy',
		'lend switch: a lend that does not name the switched card is refused');
	let o = op('lend_open', 'm1', on, { mode: 'sap', client: '10.0.0.9', pid: 4800, iccid: B });
	ok(o?.id, 'lend switch: the lend of the card it was switched for opens');
	p.tick('m1', on); run_for(50);
	eq(length(brings), 3, 'lend switch: no way back while it is lent');

	eq(op('lend_close', 'm1', on, { id: o.id }), { closed: true }, 'lend switch: the lend ends');
	for (let i = 0; i < 4; i++) { t.now += 10; p.tick('m1', on); run_for(200); }
	eq(slice(brings, 3), [ A, A ], 'lend switch: back to the card it ran on, step by step');
	eq(mo.info.iccid, A, 'lend switch: ...and it runs on it again');

	// a switch the proxy never used goes back too
	brings = [];
	let mo2 = modem_obj('m2');
	mo2.info = { iccid: A };
	let used = 0;
	let p2 = donor_plugin({ t: t, target: fake_client(), donor: sap_donor([]),
		sim_bring: (ref, iccid, cb) => { push(brings, iccid); used++; mo2.info.iccid = iccid; cb(null, { action: 'ok' }); } });
	let r = null;
	p2.ops.lend_prepare('m2', on, { iccid: B }, (e, x) => { r = x; });
	eq(r, { ready: true }, 'unused switch: the card was in reach at once');
	t.now += 130;
	p2.tick('m2', on); run_for(200);
	eq(brings, [ B, A ], 'unused switch: no lend opened within 120 s — back to the card it ran on');
}

// the lend switch's way back, made safe (Codex review)
{
	let t = { now: 5000 };
	let A = '89490200001022832490', B = '89882390001598474352', C = '89882390001598474360';
	let on = { rsim_lend_switch: '1' };
	let mk = (ref, bring) => donor_plugin({ t: t, target: fake_client(), donor: sap_donor([]), sim_bring: bring });
	let prep = (p, ref, iccid) => { let r = null; p.ops.lend_prepare(ref, on, { iccid: iccid }, (e, x) => { r = e ? { err: e } : x; }); run_for(50); return r; };

	// the current card unknown (being read): nothing starts
	let m3 = modem_obj('m3');
	m3.info = { iccid: null };
	let b3 = [];
	let p3 = mk('m3', (ref, iccid, cb) => { push(b3, iccid); cb(null, { action: 'ok' }); });
	eq(prep(p3, 'm3', B), { ready: false, step: 'its current card is being read' }, 'safe: no switch while its own card is unknown');
	eq(b3, [], 'safe: ...nothing moved');

	// abandoned on the way there: back after the lease
	let m4 = modem_obj('m4');
	m4.info = { iccid: A };
	let b4 = [];
	let p4 = mk('m4', (ref, iccid, cb) => { push(b4, iccid); (iccid == A) ? cb(null, { action: 'ok' }) : cb(null, { action: 'slot', slot: 2 }); });
	eq(prep(p4, 'm4', B)?.ready, false, 'safe: on the way there');
	t.now += 35;
	p4.tick('m4', on); run_for(50);
	eq(b4, [ B, A ], 'safe: a switch nobody asks about for 30 s goes back');

	// another card while one is ready: busy, until it is back
	let m5 = modem_obj('m5');
	m5.info = { iccid: A };
	let p5 = mk('m5', (ref, iccid, cb) => { m5.info.iccid = iccid; cb(null, { action: 'ok' }); });
	eq(prep(p5, 'm5', B), { ready: true }, 'safe: card B ready');
	eq(prep(p5, 'm5', C)?.err?.error, 'busy', 'safe: card C waits — B is not taken away before its lend');

	// the way back refused: kept, tried again later
	let m6 = modem_obj('m6');
	m6.info = { iccid: A };
	let refuse = 1, b6 = [];
	let p6 = mk('m6', (ref, iccid, cb) => {
		push(b6, iccid);
		if (iccid == A && refuse-- > 0) return cb(null, { action: 'refuse', detail: 'inventory not read yet' });
		m6.info.iccid = iccid; cb(null, { action: 'ok' });
	});
	eq(prep(p6, 'm6', B), { ready: true }, 'safe: card B ready on m6');
	t.now += 130;
	p6.tick('m6', on); run_for(50);
	eq([ slice(b6, 1), m6.info.iccid ], [ [ A ], B ], 'safe: the way back refused once — still on B');
	t.now += 30;
	p6.tick('m6', on); run_for(50);
	eq(length(b6), 2, 'safe: ...not hammered before its backoff');
	t.now += 40;
	p6.tick('m6', on); run_for(50);
	eq(m6.info.iccid, A, 'safe: tried again after the backoff, and back on A');
}

// --- a card lent to another router (wwandctl rsim proxy) -------------------------
{
	let t = { now: 1000 };
	let donor_log = [];
	let donor = sap_donor(donor_log);
	let radio = [];
	let alive = true;
	let secs = { m0: {}, m1: {} };
	let p = donor_plugin({ t: t, target: fake_client(), donor: donor, radio: radio,
	                       modem_sections: () => secs, pid_alive: (pid) => alive });
	let op = (name, ref, args) => {
		let res = null;

		p.ops[name](ref, {}, args, (e, r) => { res = e ? { err: e } : r; });
		run_for(700);
		return res;
	};

	eq(op('lend_check', 'm1'), { lendable: true, why: null, sap: null }, 'lend: a modem\'s card can be lent (SIM Access not asked yet)');

	let o = op('lend_open', 'm1', { mode: 'sap', client: '10.0.0.2', pid: 4711 });

	ok(o?.id, 'lend: opened, an id');
	eq(p.radio_hold('m1', {}), 'its card is lent to 10.0.0.2', 'lend: the radio is held while lent');
	ok(length(filter(radio, (x) => x[0] == 'm1' && !x[1])), 'lend: ...and parked');
	ok(index(p.status('m1', {})?.text ?? '', 'lends its card to 10.0.0.2 (SIM Access') == 0, 'lend: the status says to whom');

	let a = op('lend_call', 'm1', { id: o.id, req: { op: 'power_up' } });

	eq(a?.answer?.atr, ATR, 'lend: power_up through the lent card, its ATR');
	a = op('lend_call', 'm1', { id: o.id, req: { op: 'tpdu', data: 'A0A40000023F00' } });
	eq(a?.answer, { ok: true, data: '9F17' }, 'lend: a command, the card\'s answer');
	eq(op('lend_call', 'm1', { id: o.id, req: 'x' })?.answer?.error, 'bad_request', 'lend: not a request');
	let st = op('status', 'm1');

	eq([ st?.enabled, st?.lent_to?.to, st?.lent_to?.remote, st?.lent_to?.mode, st?.lent_to?.commands ],
	   [ false, '10.0.0.2', true, 'sap', 1 ], 'lend: the status op says whom the card is lent to (LuCI shows it)');
	eq(op('lend_call', 'm0', { id: o.id, req: { op: 'status' } })?.err?.error, 'no_such_lend',
	   'lend: an id is only good for its modem');

	eq(op('lend_open', 'm1', { client: 'x' })?.err?.detail, 'its card is lent to 10.0.0.2', 'lend: one at a time');
	eq(op('lend_check', 'm1')?.lendable, false, 'lend: ...and the check says so');

	// a modem here that wants the same card as a sponsor waits
	secs = { m0: { rsim_reader: 'modem:m1' }, m1: {} };
	t.now++;
	p.tick('m0', { rsim_reader: 'modem:m1' });
	run_for(20);
	ok(index(p.status('m0', { rsim_reader: 'modem:m1' })?.text ?? '', 'lent to 10.0.0.2') >= 0,
	   'lend: a modem here that wants the card waits, and says why');
	secs = { m0: {}, m1: {} };
	t.now++;

	// the proxy dies hard: the next tick sends the card home
	alive = false;
	t.now += 10;
	p.tick('m1', {});
	run_for(700);
	eq(op('lend_call', 'm1', { id: o.id, req: { op: 'status' } }), { ended: true, why: 'the proxy process is gone' },
	   'lend: a proxy that is gone ends the lend, and a late call hears why');
	let last = filter(donor.sent, (x) => x.name == 'SAP_CONNECTION');

	eq(last[length(last) - 1]?.args?.conn?.op, 0, 'lend: ...the SIM Access link is ended');
	eq(p.radio_hold('m1', {}), null, 'lend: ...and the radio is free again');
	ok(length(filter(radio, (x) => x[0] == 'm1' && x[1])), 'lend: ...and woken');

	// taken back here: ended, and not lent again until allowed
	let o4 = op('lend_open', 'm1', { mode: 'apdu', client: '10.0.0.4', pid: 77 });

	eq(op('lend_end', 'm1'), { ended: true, held: true }, 'take back: the lend ends');
	eq(op('lend_call', 'm1', { id: o4.id, req: { op: 'status' } }), { ended: true, why: 'taken back here' },
	   'take back: the proxy hears why');
	ok(index(op('lend_open', 'm1', { client: 'x', pid: 78 })?.err?.detail ?? '', 'stopped here') >= 0,
	   'take back: the other router\'s retry is refused');
	eq([ op('status', 'm1')?.lend_hold, op('status', 'm1')?.lendable ], [ true, false ], 'take back: the status says so');
	eq(type(op('status', 'm1')?.lend_provider), 'bool', 'status: whether wwand-rsim-provider is installed (another router can be served)');
	op('lend_allow', 'm1');
	eq(op('status', 'm1')?.lendable, true, 'take back: allowed again');

	// again, closed properly this time
	alive = true;
	let o2 = op('lend_open', 'm1', { mode: 'apdu', client: '10.0.0.3', pid: 4712 });

	ok(o2?.id && o2.id != o.id, 'lend: lent again, a new id');
	eq(op('lend_close', 'm1', { id: o2.id }), { closed: true }, 'lend: closed by the proxy');
	eq(op('lend_call', 'm1', { id: o2.id, req: { op: 'status' } })?.err?.error, 'no_such_lend', 'lend: ...and gone');
	eq(p.radio_hold('m1', {}), null, 'lend: ...the radio free');

	// a sponsor configured for a modem here keeps its card for that one
	secs = { m0: { rsim_reader: 'modem:m1' }, m1: {} };
	t.now++;
	eq(op('lend_open', 'm1', { client: 'x' })?.err?.detail, 'it is the SIM sponsor of m0',
	   'lend: a sponsor configured here is not lent elsewhere');
	secs = { m0: {}, m1: {} };
	t.now++;

	// a lend without the proxy's pid could not be watched: refused
	eq(op('lend_open', 'm1', { mode: 'apdu', client: 'y' })?.err?.error, 'bad_request', 'lend: no pid, no lend');
	eq(p.radio_hold('m1', {}), null, 'lend: ...and nothing held');

	// an idle proxy that is alive keeps the card, however long
	let o3 = op('lend_open', 'm1', { mode: 'apdu', client: 'y', pid: 99 });

	t.now += 600;
	p.tick('m1', {});
	run_for(20);
	ok(index(p.radio_hold('m1', {}) ?? '', 'lent to y') >= 0, 'lend: an idle proxy that is alive keeps the card');
	op('lend_close', 'm1', { id: o3.id });

	eq(p.stop(), false, 'lend: nothing left to hand back at the exit');
}

// the proxy (wwandctl rsim proxy) against the plugin, through the daemon's
// modem_plugin envelope ({ ok: false, ...err } / { ok: true, ...res })
{
	let ctl = require('wwand.ctl.rsim');
	let t = { now: 5000 };
	let donor = sap_donor([]);
	let radio = [];
	let p = donor_plugin({ t: t, target: fake_client(), donor: donor, radio: radio });
	let call = (m, a) => {
		if (m == 'status')
			return { modems: { m1: {} } };
		if (m == 'sim_inventory')
			return { cards: [ { iccid: '89490200001022832490', present: true, active: true, modem: 'm1' } ] };

		let res = null;

		p.ops[a.op](a.modem, {}, a.args ?? {}, (e, r) => { res = e ? { ok: false, ...e } : { ok: true, ...(r ?? {}) }; });
		for (let i = 0; res == null && i < 40; i++)
			run_for(50);
		return res;
	};
	let lines = [ '{"op":"power_up"}', '{"op":"tpdu","data":"A0A40000023F00"}', '{"op":"power_down"}' ];
	let out = [];
	let rc = ctl.proxy({}, [ 'iccid:89490200001022832490' ], {
		call: call, pid: 1, client: '10.0.0.2', sims: [],
		read_line: () => {
			if (length(lines) == 1)
				push(radio, [ 'held', p.radio_hold('m1', {}) ]);
			return length(lines) ? shift(lines) : null;
		},
		write: (l) => push(out, json(l)),
	});

	run_for(700);
	eq(rc, 0, 'proxy+plugin: a whole lend, clean end');
	eq([ out[0].event, out[0].backend, out[0].reader, out[0].iccid ], [ 'info', 'wwand', 'm1', null ],
	   'proxy+plugin: the info event comes first, like rsim-card\'s');
	eq(map(slice(out, 1), (x) => x.atr ?? x.data ?? x.ok), [ ATR, '9F17', true ], 'proxy+plugin: ATR, the answer, power-down');
	eq(filter(radio, (x) => x[0] == 'held')[0][1], 'its card is lent to 10.0.0.2', 'proxy+plugin: the radio held meanwhile');
	eq(p.radio_hold('m1', {}), null, 'proxy+plugin: ...and free afterwards');
	ok(length(filter(radio, (x) => x[0] == 'm1' && x[1])), 'proxy+plugin: the radio woken at the end');
}

// a modem with a remote SIM assigned does not run on its local card: its radio
// is held until the modem has taken the remote one, and again once it lets go
{
	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let client = fake_client();
	let p = mk(reader, (ref, schema, cb) => cb(null, client), t, { readers: () => ({}) });

	eq(p.radio_hold('m7', EXT), 'its remote SIM phoenix:/dev/ttyUSB0 is not connected yet',
	   'own hold: held from the start, before any session');
	eq(p.radio_hold('m7', {}), null, 'own hold: a modem without a remote SIM is not');
	eq(p.radio_hold('m7', { rsim: 'nosuch' }), 'its remote SIM cannot be used (SIM reader nosuch: not defined)',
	   'own hold: a reader that cannot work holds it too — it must not fall back to its own card');

	p.tick('m7', EXT);
	run_for(20);
	ok(p.radio_hold('m7', EXT) != null, 'own hold: offered, not yet taken — still held');

	client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);
	eq(p.radio_hold('m7', EXT), null, 'own hold: the modem took the remote card — its radio is free');

	client.fire('DISCONNECT_IND', { slot: 1 });
	run_for(20);
	ok(p.radio_hold('m7', EXT) != null, 'own hold: it let go (back on its local card) — held again');
}

// ...a reader spelled wrongly is still a remote SIM assigned: held, and said
{
	let t = { now: 1000 };
	let p = mk(fake_reader(card_model()), (ref, schema, cb) => cb(null, fake_client()), t, { readers: () => ({}) });
	let bad = { rsim_reader: '/dev/ttyUSB0' };

	eq(p.radio_hold('m7', bad), 'its remote SIM cannot be used (/dev/ttyUSB0 is not a reader)',
	   'own hold: an unusable rsim_reader holds the radio — it must not fall back to its own card');
	eq(p.status('m7', bad), { label: 'remote SIM',
	                          text: 'its remote SIM cannot be used (/dev/ttyUSB0 is not a reader) — radio off', level: 'error' },
	   'own hold: ...and the status says why the radio is off');
	eq(p.radio_hold('m7', { rsim_reader: '' }), null, 'own hold: an empty one is none');
}

// ...a modem registered on its own card although held — a remote SIM configured
// while it is online, or one it let go of — is parked by the plugin: the core
// parks only at a NEW registration or an interface bring-up
{
	let t = { now: 1000 };
	let radio = [];
	let mods = { m8: { state: 'READY', lowpower_parked: false } };
	let client = fake_client();
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		open_helper: fake_reader(card_model()).open_helper, helper_path: '/x',
		modem_of: (ref) => ({ modem: mods[ref] ?? modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, client), qmi_release: () => null,
		modem_radio: (ref, on, cb) => { push(radio, [ ref, on ]); mods[ref].lowpower_parked = !on; cb?.(null); },
		readers: () => ({}), now: () => t.now,
	});

	p.tick('m8', {});
	run_for(20);
	eq(radio, [], 'own park: no remote SIM, nothing parked');

	p.tick('m8', EXT);
	run_for(20);
	eq(radio, [ [ 'm8', false ] ], 'own park: registered on its own card with a remote SIM assigned — parked');
	ok(index(p.status('m8', EXT).text, 'radio off until it is in use') >= 0, 'own park: the status row says so');

	p.tick('m8', EXT);
	run_for(20);
	eq(radio, [ [ 'm8', false ] ], 'own park: once, not on every tick');

	client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);
	eq(p.radio_hold('m8', EXT), null, 'own park: the modem took the remote card — the core may wake it');
	eq(index(p.status('m8', EXT).text, 'radio off') < 0, true, 'own park: ...and the status no longer says off');

	// woken and registered on the remote card: left alone
	mods.m8.lowpower_parked = false;
	p.tick('m8', EXT);
	run_for(20);
	eq(radio, [ [ 'm8', false ] ], 'own park: registered on the remote card — not parked');
}

// --- a modem assigned a remote SIM is not "free to lend" while it waits for it ----
{
	let t = { now: 1000 };
	let p = donor_plugin({ t: t, target: fake_client(), donor: sap_donor([]) });
	let res = null;
	let ext = { rsim_reader: 'phoenix:/dev/ttyUSB0' };

	p.ops.lend_check('m1', ext, {}, (e, r) => { res = r; });
	eq([ res?.lendable, res?.why ], [ false, 'this modem is configured for a remote card itself' ],
	   'lend: a modem with a remote SIM assigned, no session (failed, not started) — not lendable');
	p.ops.lend_open('m1', { rsim: 'sm' }, { mode: 'sap', client: 'x', pid: 1 }, (e, r) => { res = e; });
	eq(res?.error, 'busy', 'lend: ...nor opened, a named reader as well');
	p.ops.status('m1', ext, {}, (e, r) => { res = r; });
	eq([ res?.lendable, res?.lend_why ], [ false, 'this modem is configured for a remote card itself' ],
	   'lend: ...and its status says so');
	p.ops.lend_check('m1', {}, {}, (e, r) => { res = r; });
	eq(res?.lendable, true, 'lend: without one, lendable');
}

// --- the radio parked BEFORE the remote card goes, and the fallback -------------
// A modem on the remote card that hears "card removed / connection
// unavailable" while its radio runs drops off the network with the card; the
// network keeps that IMSI's registration. So every withdrawal of a card the
// modem is on parks the radio first — when the configuration still assigns a
// remote SIM (without one the modem is meant to go back to its own card).

// one plugin, one target modem m0 whose radio is on; `order` gets the park
// and the events to the modem in the order they happen
let park_rig = (o) => {
	let r = { t: { now: 1000 }, order: [], reader: fake_reader(card_model()), logs: [],
	          mods: { m0: { state: 'READY', lowpower_parked: false } } };

	r.client = fake_client({ wire: r.order });
	r.client.tag = 'm0';
	r.p = rsim.create({
		log: (l, m) => push(r.logs, [ l, m ]), sim_changed: () => null,
		open_helper: r.reader.open_helper, helper_path: '/x',
		modem_of: (ref) => ({ modem: r.mods[ref] }),
		qmi_client: (ref, schema, cb) => cb(null, r.client), qmi_release: () => null,
		modem_radio: (ref, on, cb) => {
			push(r.order, sprintf('%s radio %s', ref, on ? 'on' : 'off'));
			let fin = () => { r.mods[ref].lowpower_parked = !on; cb?.(null); };
			o?.park_ms ? uloop.timer(o.park_ms, fin) : fin();
		},
		readers: () => ({}), now: () => r.t.now,
	});
	// offered and connected: the modem runs on the remote card, radio on
	r.up = (ext) => {
		r.p.tick('m0', ext);
		run_for(20);
		r.client.fire('CONNECT_IND', { slot: 1 });
		run_for(20);
		r.mods.m0.lowpower_parked = false;
	};

	return r;
};
// what happened after the first `n` entries
let tail_of = (r, n) => slice(r.order, n);

{
	// a failure (the reader helper exits) while the modem is on the card
	let r = park_rig();

	r.up(EXT);
	let n = length(r.order);

	r.reader.on_exit();
	run_for(50);
	eq(tail_of(r, n), [ 'm0 radio off', 'm0:0' ],
	   'park first: the reader fails — radio off, THEN connection unavailable');
	ok(r.p.radio_hold('m0', EXT) != null, 'park first: ...and it stays held (no fallback)');
}

{
	// another reader configured: still a remote SIM assigned
	let r = park_rig();

	r.up(EXT);
	let n = length(r.order);

	r.p.tick('m0', { rsim_reader: 'phoenix:/dev/ttyUSB1' });
	run_for(50);
	eq(tail_of(r, n), [ 'm0 radio off', 'm0:3', 'm0:0' ],
	   'park first: another reader configured — radio off, then card removed, connection unavailable');
}

{
	// the remote SIM switched off: the modem is meant to go back to its own card
	let r = park_rig();

	r.up(EXT);
	let n = length(r.order);

	r.p.tick('m0', {});
	run_for(50);
	eq(tail_of(r, n), [ 'm0:3', 'm0:0' ], 'park first: not when the remote SIM is switched off — its own card is wanted');
}

{
	// `wwandctl rsim restart`
	let r = park_rig();

	r.up(EXT);
	let n = length(r.order);

	r.p.ops.restart('m0', EXT, {}, () => null);
	run_for(50);
	eq(tail_of(r, n), [ 'm0 radio off', 'm0:3', 'm0:0' ], 'park first: a restart');
}

{
	// the daemon exits: parked, so it does not run on its own card unattended
	let r = park_rig();

	r.up(EXT);
	let n = length(r.order);

	ok(r.p.stop(), 'park first: the daemon exits — work pending');
	ok(r.p.busy(), 'park first: ...busy while the park and the withdrawal run');
	run_for(50);
	eq(tail_of(r, n), [ 'm0 radio off', 'm0:3', 'm0:0' ], 'park first: the daemon exits — radio off, then the card goes');
	ok(!r.p.busy(), 'park first: ...and done');
}

{
	// the modem lets go of the card itself
	let r = park_rig();

	r.up(EXT);
	let n = length(r.order);

	r.client.fire('DISCONNECT_IND', { slot: 1 });
	run_for(50);
	eq(tail_of(r, n), [ 'm0 radio off' ], 'park: the modem let go of the remote card — parked at once, not left on its own card');
}

{
	// a radio already off is not parked again; a modem not on the card is not
	let r = park_rig();

	r.up(EXT);
	r.mods.m0.lowpower_parked = true;
	let n = length(r.order);

	r.reader.on_exit();
	run_for(50);
	eq(tail_of(r, n), [ 'm0:0' ], 'park first: already off — just the withdrawal');

	let r2 = park_rig();

	r2.p.tick('m0', EXT);
	run_for(20);
	n = length(r2.order);
	r2.reader.on_exit();
	run_for(50);
	eq(tail_of(r2, n), [ 'm0:0' ], 'park first: offered, never connected — the modem is not on that card, nothing to park');
}

// --- a connected card that cannot be powered: held again --------------------------
{
	let r = park_rig();

	r.p.tick('m0', EXT);
	run_for(20);
	r.reader.card.present = false;
	r.client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);
	ok(index(r.p.radio_hold('m0', EXT) ?? '', 'cannot be powered') >= 0,
	   'power-up failed: connected, but no card — the hold stands again (' + r.p.radio_hold('m0', EXT) + ')');
	eq(r.p.radio_hold('m0', { ...EXT, rsim_fallback: 'local' }), null,
	   'power-up failed: ...not with rsim_fallback local');

	r.reader.card.present = true;
	r.client.fire('CARD_POWER_UP_IND', { slot: 1 });
	run_for(20);
	eq(r.p.radio_hold('m0', EXT), null, 'power-up failed: once a power-up works, free again');

	r.client.fire('CARD_POWER_DOWN_IND', { slot: 1, mode: 1 });
	run_for(20);
	eq(r.p.radio_hold('m0', EXT), null, 'power-down: the modem power-cycling its card is not held (connected is the release point)');
}

// --- rsim_fallback: what a modem runs on while its remote SIM is not connected ----
{
	eq(rsim.fallback_of({}), { mode: 'off', bad: null }, 'fallback: off by default');
	eq(rsim.fallback_of({ rsim_fallback: 'local' }), { mode: 'local', bad: null }, 'fallback: local');
	eq(rsim.fallback_of({ rsim_fallback: 'lokal' }), { mode: 'off', bad: 'lokal' }, 'fallback: anything else is off, and said');
	ok(index(rsim.options, 'rsim_fallback') >= 0, 'fallback: an option wwand hands to the plugin');

	let r = park_rig({ park_ms: 30 });
	let LX = { ...EXT, rsim_fallback: 'local' };

	eq(r.p.radio_hold('m0', LX), null, 'fallback local: not held before any session — the modem runs on its own card');
	eq(r.p.radio_hold('m0', { rsim: 'nosuch', rsim_fallback: 'local' }), null, 'fallback local: nor for a reader that cannot work');
	ok(r.p.radio_hold('m0', EXT) != null, 'fallback off: held');
	ok(r.p.radio_hold('m0', { ...EXT, rsim_fallback: 'lokal' }) != null, 'fallback: an unknown value holds, like off');

	r.p.tick('m0', { ...EXT, rsim_fallback: 'lokal' });
	r.p.tick('m0', { ...EXT, rsim_fallback: 'lokal' });
	eq(length(filter(r.logs, (l) => l[0] == 'warn' && index(l[1], "rsim_fallback 'lokal'") >= 0)), 1,
	   'fallback: an unknown value is warned about once');
	run_for(20);

	// connected -> dropped -> own card
	r.client.fire('CONNECT_IND', { slot: 1 });
	run_for(20);
	r.mods.m0.lowpower_parked = false;
	r.p.tick('m0', LX);
	eq(r.p.radio_hold('m0', LX), null, 'fallback local: on the remote card, free');

	let st = null;

	r.p.ops.status('m0', LX, {}, (e, x) => { st = x; });
	eq([ st.fallback, st.fallback_invalid, st.radio_held ], [ 'local', null, false ], 'fallback: the status names it');

	let n = length(r.order);

	r.reader.on_exit();
	run_for(10);
	ok(index(r.p.radio_hold('m0', LX) ?? '', 'being withdrawn') >= 0,
	   'fallback local: the remote SIM drops — held while the radio is parked and the card withdrawn');
	run_for(100);
	eq(tail_of(r, n), [ 'm0 radio off', 'm0:0' ], 'fallback local: radio off first, then the card goes');
	eq(r.p.radio_hold('m0', LX), null, 'fallback local: ...then free — the core wakes it on its own card');

	// the modem letting go on its own is not parked with a fallback
	let r2 = park_rig();

	r2.up(LX);
	n = length(r2.order);
	r2.client.fire('DISCONNECT_IND', { slot: 1 });
	run_for(50);
	eq(tail_of(r2, n), [], 'fallback local: the modem let go of the card — left on, on its own card');
	eq(r2.p.radio_hold('m0', LX), null, 'fallback local: ...and not held');
}

// --- review round 2 (Codex, 2026-09-28) ---------------------------------------------

// the daemon exits with rsim_fallback local: the card goes, the radio is NOT
// parked — nothing would wake it, and local promises the modem its own card
{
	let r = park_rig();
	let LX = { ...EXT, rsim_fallback: 'local' };

	r.up(LX);
	let n = length(r.order);

	r.p.stop();
	run_for(50);
	eq(tail_of(r, n), [ 'm0:3', 'm0:0' ], 'exit, fallback local: card removed, connection unavailable — the radio left on');
}

// a card that fails a reset while powered: held as well
{
	let r = park_rig();

	r.up(EXT);
	eq(r.p.radio_hold('m0', EXT), null, 'reset failed: in use first, free');
	r.reader.card.present = false;
	r.client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(20);
	ok(index(r.p.radio_hold('m0', EXT) ?? '', 'cannot be powered') >= 0,
	   'reset failed: powered, then a reset without an ATR — held (' + r.p.radio_hold('m0', EXT) + ')');
	eq(r.p.radio_hold('m0', { ...EXT, rsim_fallback: 'local' }), null, 'reset failed: ...not with rsim_fallback local');
	r.reader.card.present = true;
	r.client.fire('CARD_RESET_IND', { slot: 1 });
	run_for(20);
	eq(r.p.radio_hold('m0', EXT), null, 'reset failed: the next reset works — free');
}

// the tick's own-card park: a modem that cannot be parked is not asked every
// tick; a transient failure backs off
{
	let t = { now: 1000 };
	let calls = 0;
	let answer = { error: 'unsupported' };
	let mods = { m9: { state: 'READY', lowpower_parked: false } };
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		open_helper: fake_reader(card_model()).open_helper, helper_path: '/x',
		modem_of: (ref) => ({ modem: mods[ref] }),
		// no UIM Remote client: the session never starts, the hold stands
		qmi_client: (ref, schema, cb) => cb({ error: 'service_unavailable' }), qmi_release: () => null,
		modem_radio: (ref, on, cb) => { calls++; cb?.(answer); },
		readers: () => ({}), now: () => t.now,
	});

	for (let i = 0; i < 4; i++) {
		p.tick('m9', EXT);
		run_for(10);
		t.now += 30;
	}
	eq(calls, 1, 'own park: unsupported — asked once, not every tick');

	mods.m9 = { state: 'READY', lowpower_parked: false };
	p.tick('m9', EXT);
	run_for(10);
	eq(calls, 2, 'own park: ...asked again once the modem is a new object (restarted)');

	answer = { error: 'timeout' };
	mods.m9 = { state: 'READY', lowpower_parked: false };
	p.tick('m9', EXT);
	run_for(10);
	p.tick('m9', EXT);
	run_for(10);
	eq(calls, 3, 'own park: a transient failure is not retried at once');
	t.now += 11;
	p.tick('m9', EXT);
	run_for(10);
	eq(calls, 4, 'own park: ...but after its backoff');
}

// --- two modems at one SIM bank: each needs its own client -----------------------
// rsim-card announces client 0:0 unless told; two readers of one bank left at
// that default are two names for ONE client at the server
{
	eq(rsim.rspro_claim({ local_reader: 'rspro:Bank.lan/1:0' }), 'rspro:bank.lan:9998#0:0',
	   'rspro claim: the server with its default port, the default client 0:0');
	eq(rsim.rspro_claim({ local_reader: 'rspro:bank.lan:9998/1:1', rspro_client: '0' }), 'rspro:bank.lan:9998#0:0',
	   'rspro claim: a bare client id is slot 0 — the same client');
	ok(rsim.rspro_claim({ local_reader: 'rspro:bank.lan', rspro_client: '1' }) != rsim.rspro_claim({ local_reader: 'rspro:bank.lan' }),
	   'rspro claim: another client id, another claim');
	eq(rsim.rspro_claim({ local_reader: 'phoenix:/dev/ttyUSB0' }), null, 'rspro claim: none for other readers');

	let t = { now: 1000 };
	let reader = fake_reader(card_model());
	let targets = { m0: fake_client(), m1: fake_client(), m2: fake_client() };
	let secs = {
		ba: { type: 'rspro', device: 'bank.lan', bank: '1:0' },
		bb: { type: 'rspro', device: 'bank.lan:9998', bank: '1:1' },
		bc: { type: 'rspro', device: 'bank.lan', bank: '1:2', client: '1' },
	};
	let p = rsim.create({
		log: (l, m) => null, sim_changed: () => null,
		open_helper: reader.open_helper, readers: () => secs,
		modem_of: (ref) => ({ modem: modem_obj(ref) }),
		qmi_client: (ref, schema, cb) => cb(null, targets[ref]),
		qmi_release: () => null, now: () => t.now,
	});

	p.tick('m0', { rsim: 'ba' });
	run_for(30);
	p.tick('m1', { rsim: 'bb' });
	run_for(30);
	eq([ reader.open, length(targets.m1.sent) ], [ 1, 0 ],
	   'rspro: a second reader of the same bank with the same client is not started');
	ok(index(p.status('m1', { rsim: 'bb' }).text, 'give each modem its own client id') >= 0,
	   'rspro: ...and the status says what to change');

	p.tick('m2', { rsim: 'bc' });
	run_for(30);
	eq(reader.open, 2, 'rspro: a modem with its own client id at the same bank starts');
}

// --- the configuration is parsed once per change, not per question ---------------
// radio_hold, the status row, the status op and the tick all resolve readers
// and modems; a uci load for each was paid on every registration and every
// second of LuCI's poll
{
	let t = { now: 1000 };
	let loads = 0;
	let file = sprintf('/tmp/rsim-test-network-%d', t.now);

	fs.writefile(file, 'a');

	let p = mk(fake_reader(card_model()), (ref, schema, cb) => cb(null, fake_client()), t, {
		config_file: file,
		readers: () => { loads++; return { sm: { type: 'phoenix', device: '/dev/ttyUSB9' } }; },
		modem_sections: () => { loads++; return { m0: { rsim: 'sm' }, m1: {} }; },
	});
	let ext = { rsim: 'sm' };

	for (let i = 0; i < 3; i++) {
		p.radio_hold('m0', ext);
		p.radio_hold('m1', {});
		p.status('m0', ext);
		p.ops.status('m0', ext, {}, () => null);
		t.now++;
	}
	eq(loads, 2, 'config cache: many questions over seconds, the file unchanged — read once');

	// uci commit: a new file renamed over the old one (a new inode), within
	// the same second
	fs.writefile(file + '.new', 'a');
	fs.rename(file + '.new', file);
	p.radio_hold('m0', ext);
	eq(loads, 4, 'config cache: a commit — read again, even with the same size and second');
	p.status('m0', ext);
	eq(loads, 4, 'config cache: ...and then kept');

	fs.unlink(file);
	p.radio_hold('m0', ext);

	let before = loads;

	p.radio_hold('m0', ext);
	ok(before > 4 && loads > before, 'config cache: no file to tell a change by — read every time');
}

done('test_rsim');
