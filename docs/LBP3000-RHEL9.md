# Canon LBP3000 on RHEL 9 with captdriver

A Canon LBP3000 is a *host-based* printer: it has no PCL or PostScript interpreter, only Canon's
CAPT command stream. On Linux that means a userspace filter has to do the rendering and drive the
USB protocol, which is what this project does (`rastertocapt`).

This fork is the result of getting one of those printers working on RHEL 9.8 / CUPS 2.3.3op2 after
the vendor stack failed, and then turning the working setup into something reproducible.

**TL;DR** — three commits, no daemon:

| Commit | What it does |
|---|---|
| `Resynchronize CAPT replies instead of aborting the job` | fixes the bug that made printing "randomly" fail |
| `Add a RHEL 9 / CUPS 2.3 installer and troubleshooting notes` | `contrib/install-rhel9.sh` + `contrib/README-RHEL9.md` |
| `install-rhel9: add --share for phones and tablets` | AirPrint advertisement so phones can print through the host |

---

## 1. The problem

The machine had the 2017 Canon CAPT stack installed: `ccpd` daemon, `pstocapt` filters and the
`ccp://` CUPS backend. Jobs failed in a way that looked random:

```
ccp send_data error, exit
```

or the filter stopped mid-job with `CAPT: bad reply` and CUPS retried into the same wall. Sometimes
a job printed fine, sometimes the next one died, sometimes a job parked for minutes with no error at
all. Power-cycling, reinstalling the vendor package and recreating the queue all "fixed" it for a
while, which is the classic shape of a protocol bug rather than a configuration bug.

## 2. The actual bug: back-channel desync

CAPT replies travel on the same USB endpoint the host uses to send commands, and the host has to
read exactly as many bytes as the printer queued. Two weaknesses in the original code:

- `capt_recv_buf()` returned on the first successful `read()` instead of looping until the expected
  byte count arrived. On USB a short read is normal, and the leftover bytes then shift every
  following reply by one.
- `rastertocapt` went straight into `printer_detect()` without draining anything left over from the
  previous job, so a job's first command could consume the *previous* job's stale reply.

Once that happens every reply is interpreted against the wrong command: an ack becomes a status,
`printer_detect()` reports a bogus model, and the filter either aborts with `bad reply` or waits for
a reply that was already consumed.

The fix (`src/capt-command.c`, `src/capt-command.h`, `src/rastertocapt.c`):

- `capt_recv_buf()` loops until the requested number of bytes has been read.
- `capt_drain_input()` discards whatever is pending on the channel; `do_print()` calls it once per
  job before `printer_detect()`.
- `capt_sendrecv()` warns, drains and retries a command up to 3 times instead of `exit(1)`, so a
  single stale reply no longer kills the job.

This is not LBP3000-specific — it applies to every model this driver supports.

## 3. Dropping the daemon

`ccpd` exists to own `/dev/usb/lp*`. CUPS already has a USB backend, so the vendor daemon is
unnecessary: point the queue at `usb://Canon/LBP3000?serial=...` and let CUPS pass the raster to
`rastertocapt`. No `ccp://` backend, no `/etc/ccpd.conf`, no init script.

`contrib/install-rhel9.sh` does the whole setup and is idempotent:

- builds with `./configure && make`, optionally runs `make check`
- installs the filter into `$(cups-config --serverbin)/filter` and runs `restorecon` on it
- generates the PPD from `src/canon-lbp.drv` with `ppdc`
- auto-detects the printer with `lpinfo -v`, creates/updates the queue
  (`printer-error-policy=retry-job`), enables and accepts it, sets it default
- disables — never deletes — queues that still point at the broken `ccp://` backend
- supports `--dry-run`, `--uninstall`, `--test`, `--skip-tests`, `--no-default`, `--keep-stale`,
  `--share`, and explicit `--device/--model/--name/--ppd`

See [contrib/README-RHEL9.md](../contrib/README-RHEL9.md) for the manual steps, verification and
troubleshooting.

## 4. Printing from a phone

The printer is USB-only, so a phone has to print *through* the host. CUPS already listens on 631;
what is missing is discovery with the AirPrint keys. `--share` adds that:

- `lpadmin -o printer-is-shared=true`
- firewalld: `ipp` + `mdns`
- `/etc/avahi/services/captdriver-<queue>.service` with the AirPrint TXT records

Two details that are easy to get wrong:

- **Only one mDNS announcer.** If CUPS announces the queue itself (`BrowseLocalProtocols dnssd`)
  *and* the Avahi service file exists, Avahi logs `Local name collision` and drops the whole service
  group — the one carrying the AirPrint keys. `--share` therefore sets `BrowseLocalProtocols none`,
  and the daemon must be *restarted*, not reloaded, or the old registration stays cached.
- **`URF=none` is deliberate.** Advertising no Apple raster support makes iOS send PDF, which CUPS
  converts with `pdftoraster` and hands to `rastertocapt`. Advertising a raster format the driver
  does not implement would make phones send pages that never print.

## 5. Evidence

- `make check` exits 0; `./configure && make` clean on RHEL 9.8.
- PostScript, PDF and the CUPS test page all print (`jobs 51–62` on the machine this was written on).
- Four PDF jobs submitted back to back: all completed, zero warnings, no retry.
- Two jobs submitted over the LAN the way a phone does (`lp -h <lan-ip>:631`): completed clean.
- `avahi-browse -rt _ipp._tcp` shows the queue with `URF=none` on the Wi-Fi interface.

## 6. Known limits

- The LBP3000 ops are still marked `EXPERIMENTAL`; `job_epilogue`/`page_epilogue` have no timeout, so
  a job that loses sync with a dead printer can park instead of failing with a message.
- Only `LBP2900/3000` and the `LBP3010/3018/3050/3100/3108/3150` group have PPDs in
  `canon-lbp.drv`; `LBP6000/6018` have printer ops but no PPD, so the installer cannot set them up.
- CUPS 3.x drops PPD support, so this approach is tied to CUPS 2.x for now.
- The 2017 vendor package's `%preun` scriptlet can hang forever (`while ps | grep ccpd` matches the
  invoking shell). `rpm -e --noscripts` works around it once `ccpd` is stopped.

## 7. Reproducing it

[`PROMPT.md`](../PROMPT.md) is the write-up as a prompt: paste it into an agent on the target
machine and it walks the same path — inventory, capture a failing job, identify the desync, fix the
driver, package it, verify with real jobs.
