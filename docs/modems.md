# Modem support

wwand-rsim has two sides, and they differ a lot in what hardware they take:

- **The client** — the modem that runs on a remote card. It needs a way for
  the host to feed it a SIM. wwand-rsim implements exactly one: Qualcomm's
  **QMI UIM Remote** service (UIMRMT, QMI service 0x32). The client code is
  vendor-neutral; switching the service on is not — wwand-rsim writes that
  EFS item through the maker's own AT command, and knows two: Quectel
  `AT+QNVFW` and Foxconn/Fibocom `AT^EFS`. **HW-verified clients are
  Quectel**; a Foxconn T99W373 (Dell DW5932e) takes the switch write but
  never registers the service (two firmwares, see the table); a
  Qualcomm modem from a maker whose EFS command it does not know needs UIM
  Remote already on in its firmware (untested, tbd).
- **The card source** — where the card is: a reader, a phone, another modem.
  That side is wide open (see [howto.md](howto.md)); a Huawei, MeiG or any
  modem with `AT+CSIM` can lend its card.

## Clients: supported

A client modem needs QMI UIM Remote to be *registered* by its firmware. It is
compiled into Qualcomm firmware but switched off by the EFS item
`/nv/item_files/modem/uim/remote/uim_remote_service_enable`, read at modem
boot. `wwandctl rsim MODEM enable --reset` writes it (`01`), reads it back and
resets the modem. It reaches the item through the maker's EFS command, trying
Quectel's `AT+QNVFR`/`AT+QNVFW` first and falling back to Foxconn/Fibocom's
`AT^EFS` (`ctl/rsim.uc`, `efs_read`/`efs_write`/`set_switch`). A modem that
answers neither is written over its DIAG port with
[qfenix](https://github.com/iamromulan/qfenix) (package `qfenix`, `efspull`/
`efspush`, `ctl/rsim.uc` `set_switch_diag`), when it is installed and wwand
knows the port (`status.diag_port`, or `option diag_port` on the
`wwand_modem`). Only with `--reset`: every qfenix EFS command switches the
modem offline first (qfenix 0.1.0-p5, diag.c `diag_offline`); it switches it
back online at the end, but the modem stays without service until it is reset.
The switch is an EFS *item* file, which DIAG reaches only through EFS2 GET and
PUT, and not every firmware serves those: the Quectel RG502Q and RG650E answer
both with `DIAG_BAD_CMD_F` (measured 2026-12-08), so on Quectel the AT command
is the only way. Unpatched qfenix reports such a refused write as done (the
feed's qfenix carries a fix); `enable` reads the item back and fails instead.
The DIAG path has not yet changed a switch on hardware. Take an EFS backup
before the first write on an unknown modem:
`qfenix efsbackup -S <diag port> -o backup.xqcn` — and check that the item is
in it, since the backup reads item files with the same GET. On Foxconn the `AT^EFS` read does not reflect the
write until the reset, so `enable` reports the accepted write rather than
confirming the new value first. The plugin never writes it on its own.

| Modem | Firmware | Control | Status | Evidence |
|---|---|---|---|---|
| Quectel RG650E-EU | not recorded at the test; the box ran RG650EEU00AAR01A04G8G by 2026-10-30 (test-devices list) | QMI | **supported** — registers and carries data on a remote card | HW-tested on a MikroTik Chateau 5G, 2026-09-26/27 (README, *What works*) |
| Quectel RM520N-GL | RM520NGLAAR03A03M4G (the box's modem in the test-devices list; not recorded at the test itself) | MBIM, through wwand's QMI-over-MBIM passthrough | **supported** — registered and connected on the Chateau's Huawei E392 card over SSH (APDU; no data with that SIM's plan); with a Smartmouse USB test card: card only (identity read, 431 commands, no service there) | HW-tested on a GL-X3000, 2026-09-26/27 (README, *What works*) |
| Quectel RG502Q | RG502QEAACR13A04M4G_ZYXEL | QMI | **client works on physical slot 1 only**: it uses UIM Remote slot 1 only while it runs on physical slot 1. On slot 2 (its own card, `sim_slot '2'`) it sends one SELECT MF, gets a correct `61xx`/`9000`, sends nothing more and powers the card down 7 s later, for ever. With `sim_slot '1'` it read an RG650E eUICC lent over SSH completely (110+ APDUs, IMSI 26202). The plugin now switches the modem to the remote card's slot itself for the session and back afterwards (`sim_slot` hook) — that path is host-tested, **not yet HW-verified** | HW on a Zyxel NR7101 (RG502QEAACR13A04M4G_ZYXEL), 2026-11-21 |
| Quectel EG12-EA | not yet reported (asked in wwand-rsim#2) | QMI (`qmi_wwan`, raw IP, no QMAP) | **supported** — `enable --reset` switched UIM Remote on with the Quectel AT route on the first try; registered (roaming LTE) and carried data on an RG502Q's card lent over SSH through a relay host (SIM Access); reconnects by itself after a cold boot (~5 min) and after the reader's SSH path drops (~85 s after it returns) | HW-tested by Amperstrand on a Zyxel LTE5388-M804 (OpenWrt 25.12.6, wwand 1.10.0_pre61, wwand-rsim 0.1.1_p26), reported in wwand-rsim#2, 2026-12-13 |
| Foxconn T99W373 (Dell DW5932e, Snapdragon X62) | FDE.F0.3.0.1.1.DF.006; FDE.F0.3.0.1.1.GC.002 | MBIM, QMI-over-MBIM passthrough | **not a client** on either firmware: the switch write with `AT^EFS` is accepted (off by default), but after the reset the firmware still does not register UIM Remote — service 0x32 is not listed, and on GC.002 the `AT^EFS` read still answers "not exist" | DF.006: HW-observed on an HP EliteBook 850 G7, 2026-10-30; GC.002: HW on a J3455 (PCIe/MHI), a lend from an RM500Q on the same box timed out with "the modem does not offer UIM Remote", 2026-12-13 |
| Quectel EG06-E | EG06ELAR04A04M4G; EG06ELAR03A07M4G (wwand-rsim#4) | MBIM with QMI-over-MBIM passthrough, and QMI | **not working**: it connects, asks for a power-up again and again and never sends an APDU — not on the usual sequence, not after the renewed offer (service `RESET`, connection available, card inserted with its ATR), not on the pre-2026-09-26 sequence (`RESET` first, card inserted with or without the ATR), not with ATR `3B00`. After the renewed offer it goes back to its physical SIM silently; the plugin now takes that as a failed session (own-card check). The 2026-12-23 "supported" result was wrong: the modem had registered on the physical SIM in its slot, and `wwand status` showed the lent card's identity, published before the modem had used the card | HW-tested 2026-12-25 on a Zyxel LTE3301-PLUS (EG06ELAR04A04M4G, MBIM and QMI mode, `uim_remote_service_enable` 01): wwand-rsim p31 (ab4ac25), core client.uc as on wwand main 2d3d1a6, sources a Smartmouse USB with an eUICC (over SSH) and a Huawei E392's card (`wwand:` over SSH); a raw log of the UIM Remote indications showed CONNECT_IND, CARD_POWER_UP_IND, CARD_POWER_DOWN_IND only. Same in wwand-rsim#4 (EG06ELAR03A07M4G and R04A04, PC/SC reader) |
| Quectel EG25-G | EG25GGBR07A08M2G | QMI | **service registered, client untested** (`remote_sim.supported`; switch not read) | HW-read, 2026-10-30 |
| Quectel RM500Q-GL | RM500QGLABR13A03M4G | QMI (PCIe/MHI) | **untested** — switch off, UIM Remote not offered; not switched on, because `enable --reset` needs a modem reset and on the J3455 this modem does not come back from one until a power-off | `wwandctl rsim probe` on a J3455, 2026-12-15 |
| Quectel BG96 | BG96MAR02A07M1G | QMI | **untested** — the switch item is not set (firmware default off); whether this firmware has UIM Remote at all is open | HW-read on a Zyxel LTE3301, 2026-10-24 |
| Foxconn T99W175 (Snapdragon X55) | T99W175.F0.0.0.3.0.GC.003 | MBIM, QMI-over-MBIM passthrough | **untested** — the `AT^EFS` read of the switch returns an empty answer | HW-read on an HP EliteBook 850 G7, December 2026 |
| Fibocom FM350-GL (Dell DW5931e, MediaTek T700) | 81600.0000.00.29.23.06_GC | MBIM, no QMI passthrough | **not a client** — MediaTek, no QMI, so no UIM Remote; can lend its card over `AT+CSIM` (untested) | HP EliteBook 2026-10-30, J3455 2026-12-13 |
| Huawei E392 | 11.433.59.00.192 | QMI (UIM has `SEND_APDU` only) | **not a client** — UIM Remote not listed; lends its card (the RM520N-GL row above) | HW-read on two boxes, 2026-10-24 |
| Huawei ME906s | 11.617.00.00.11 | MBIM, no QMI passthrough | **not a client** (MBIM without the passthrough) | — |
| BroadMobi BM806U-E1 | M1.0.0_E1.0.1_A1.2.2 | QMI | **untested** — UIM Remote not listed, read without a SIM in the modem | HW-read, 2026-10-24 |
| MeiG SLM770A-R | SLM770A-R_B.0.3_EQ101 | NCM/ECM | **not a client** (no QMI) | — |
| other Quectel (Qualcomm-based) | — | QMI, or MBIM with the passthrough | **untested** — expected to work if the firmware carries the EFS item | — |

Not a client, by design of the current implementation: NCM modems (no QMI at
all, e.g. the MeiG SLM770A) and MBIM modems without the QMI passthrough.
Qualcomm modems of other vendors are untested: the client side would run on
them as it is, but only where their firmware has UIM Remote on already —
wwand-rsim has no way to switch it on there (see below).

## Clients: other vendors and approaches — tbd

**None of the rows below is implemented. All are tbd.** Each names the
mechanism, where it is documented, and what wwand-rsim would need. Sources
checked 2026-09-27.

| Vendor / method | Mechanism | Source | What wwand-rsim would need |
|---|---|---|---|
| **Qualcomm modems of other vendors** (Sierra Wireless, Telit, Huawei … with Qualcomm chipsets) | The same QMI UIM Remote service. The plugin's client side is vendor-neutral; the firmware switch is written with the maker's EFS command — Quectel `AT+QNVFW`, Foxconn/Fibocom `AT^EFS` (both known); others still need theirs. | wwand-rsim `docs/plan.md` §1, §5 (the EFS item and its Quectel command, HW-observed); the service is a general Qualcomm feature — Android on Qualcomm phones ships a client of it, `com.qualcomm.uimremoteclient` ([APKMirror](https://www.apkmirror.com/apk/xiaomi-inc/com-qualcomm-uimremoteclient-2/), checked 2026-09-27) | The EFS-write command for each remaining vendor's firmware, and a hardware test per vendor. Foxconn/Fibocom `AT^EFS` is done (DW5932e, 2026-10-30); the Qualcomm-generic write over DIAG (qfenix) is built, not yet HW-tested (candidate: ZTE MF286D, wwand-rsim#2). tbd |
| **Telit** LE910Cx (and LE9x0) | SAP **client** in the module: `AT#RSEN=1,1,0,1,0` enables Remote SIM, binary SAP messages over a serial port, `#RSEN: <conn>` URC. Not supported on LE910C1-SA/SV/ST, LE910C1-EUX/SVX/SAX, LE910Cx-WWX. | [LE910Cx AT Commands Reference Guide r12, 2021-08-11, §AT#RSEN, p. 621](https://sixfab.com/wp-content/uploads/2022/02/Telit_LE910Cx_AT_Commands_Reference_Guide_r12.pdf) (checked 2026-09-27) | A SAP **server** on the router (rsim-card speaks SAP only as a client, towards phones) that serves any card source over the modem's SAP port, plus the `#RSEN` handling. Not HW-available. tbd |
| **u-blox** TOBY-L2, MPCI-L2, SARA-U2, LISA-U2 | SAP **client** in the module: `AT+USAPMODE=1,0,<beacon>`; SAP messages in binary on a dedicated USB (or MUX) channel; not while a call or PDP context is active; "u-blox cellular modules do not act as SAP server". | [u-blox cellular modules AT commands manual UBX-13002752 R67, §37 SAP](https://cdn.lantronix.com/wp-content/uploads/pdf/u-blox-CEL_ATCommands_UBX-13002752.pdf) (checked 2026-09-27) | The same SAP server as for Telit, bound to the module's SAP channel. These are LTE Cat 4 / 3G modules, rarely in current routers. tbd |
| **Sierra Wireless Legato** (on-module apps, e.g. WP series) | `le_rsim` Remote SIM service: SAP V11r00 messages between the modem service and an application that implements the SAP server; one remote card; switching local ↔ remote needs a platform reset; "has to be supported by the modem". | [Legato docs, Remote SIM service](https://docs.legato.io/latest/c_rsim.html) (checked 2026-09-27) | An application on the module itself (not the router) bridging `le_rsim` to rsim-card — a different architecture from a USB modem in a router. tbd |
| **Qualcomm TelAF** (automotive) | Remote SIM (RSIM) service, the same SAP V11r00 model as Legato. | [TelAF API reference, Remote SIM](https://docs.qualcomm.com/doc/80-41102-2/topic/page_c_tafsimRsim.html) (checked 2026-09-27) | As for Legato: an app on the platform. tbd |
| **Osmocom SIMtrace2 `cardem` / sysmoQMOD** + `osmo-remsim-client-st2` | Physical **card emulation**: a board in the modem's SIM slot implements the ISO 7816-3 electrical interface and passes the TPDUs to `osmo-remsim-client-st2` over USB; the card comes from `osmo-remsim-bankd` (PC/SC readers, e.g. sysmoOCTSIM) over RSPRO, coordinated by `osmo-remsim-server`. Works with any phone or modem electrically — no firmware support needed. | [osmo-remsim User Manual, DRAFT 1.2.0-4-g9d90, 2026-08-20, ch. 4](https://ftp.osmocom.org/docs/osmo-remsim/master/osmo-remsim-usermanual.pdf); [osmo-remsim source](https://gitea.osmocom.org/sim-card/osmo-remsim) (commit 9d90203, 2026-08-26) (checked 2026-09-27) | A client that drives the cardem hardware instead of UIM Remote — either run osmo-remsim's own stack, or a new plugin backend that feeds cardem from rsim-card sources. The only route to non-Qualcomm and non-Quectel modems without vendor support. Needs the hardware. tbd |

Other client variants of osmo-remsim, for completeness: `osmo-remsim-client-shell`
exchanges APDUs over stdio (for testing, no modem), and `libifd_remsim_client`
is a pcsc-lite IFD handler that makes a bankd card appear as a PC/SC reader.
osmo-remsim has **no** QMI UIM Remote client (no QMI code in its source at
commit 9d90203); its user manual lists only the three variants above.

Searched, **nothing found** (so not listed as a mechanism): a remote-SIM or
SAP-client command for Sierra Wireless AirPrime EM75xx (not in the
[EM75xx AT Command Reference r2](https://www.bipom.com/documents/sierra/41111748%20AirPrime%20EM75XX%20AT%20Command%20Reference%20r2.pdf),
which has only `+CRSM`/`+CSIM`), and for SIMCom, Fibocom and MeiG (web search
only; no manual with such a command found). That is absence of evidence,
not evidence of absence.

## Card sources: tbd

| Source | Mechanism | Source | What wwand-rsim would need |
|---|---|---|---|
| osmo-remsim SIM bank (`osmo-remsim-bankd`) | `libifd_remsim_client` puts a remote bankd card behind pcscd as a reader; `rsim-card-pcsc` (`pcsc:`) talks to pcscd. RSPRO is plain text with no authentication — "only … over trusted, controlled IP networks, such as inside a VPN". | [osmo-remsim User Manual, ch. 6 and §1.10](https://ftp.osmocom.org/docs/osmo-remsim/master/osmo-remsim-usermanual.pdf) (checked 2026-09-27) | Possibly nothing new: an IFD handler config on the SIM host and `pcsc:`. **Untested**, and `pcsc:` itself is not HW-tested yet. tbd |
