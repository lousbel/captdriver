# Prompt: get a host-based Canon LBP printer working on RHEL 9 / CUPS 2.x

Paste this into an agent session on the machine that has the printer attached. It encodes the path
that produced the `rhel9-lbp3000` branch, including the two traps that cost the most time.

---

## Context

- Host: RHEL 9.x, CUPS 2.3.3op2 (PPD-based drivers, `cups-config --serverbin` = `/usr/lib/cups`).
- Printer: Canon LBP3000 on USB (`04a9:266a`), a **host-based / CAPT** printer — no PCL, no PostScript.
- Existing setup: the 2017 Canon CAPT stack (`cndrvcups-capt`: `ccpd`, `pstocapt`, `ccp://` backend).
- Symptom: jobs fail intermittently with `ccp send_data error, exit`, or the filter aborts with
  `CAPT: bad reply`, or a job sits "printing" for minutes with no error. Occasionally a job works,
  which makes it look like a configuration or cable problem. Assume it is not.

## Goal

A working CUPS queue that prints reliably, without `ccpd`, plus a reproducible installer and notes.
Do not delete the user's existing queues — disable and reject them with a reason.

## Method

1. Inventory before changing anything: `lpstat -v`, `lpstat -p`, the PPDs in `/etc/cups/ppd`,
   which package owns the Canon binaries, whether `ccpd` is running and enabled at boot.
2. Reproduce a failure, then read the filter's stderr. CUPS logs to the journal on RHEL 9, not
   `/var/log/cups`; `cupsctl --debug-logging` is needed to see filter messages (turn it off after).
3. Read the driver's back-channel code (`src/capt-command.c`, `src/rastertocapt.c`). For a CAPT
   printer, treat `bad reply` as a **stream desync**, not a hardware fault. Check:
   - does the receive path loop until the full reply arrives, or return on a short read?
   - does each job drain leftovers from the previous job before `printer_detect()`?
   - does one bad command kill the process, or resynchronise and retry?
4. Fix the desync in the driver (loop on short reads, drain once per job, retry a command up to 3
   times with a warning) rather than documenting "space jobs out".
5. Build with `./configure && make && make check`. Install `rastertocapt` into
   `$(cups-config --serverbin)/filter`, `restorecon -F` it (SELinux), generate the PPD with
   `make ppd`, and create a queue on CUPS' own USB backend:
   `usb://Canon/LBP3000?serial=...` with `printer-error-policy=retry-job`.
6. Disable stale `ccp://` queues (`cupsdisable -r`, `cupsreject -r`), do not delete them.
7. Package steps 5–6 as an idempotent script (`contrib/install-rhel9.sh`): auto-detect the printer
   with `lpinfo -v`, support `--dry-run`, `--uninstall`, `--test`, `--no-default`, `--keep-stale`,
   and explicit `--device/--model/--name/--ppd`. Write the README next to it.
8. Verify with real jobs, not just `lpstat`: print PostScript, a PDF, and the CUPS test page; then
   submit 4 PDFs back to back and confirm every one completes with no warnings and no retry.
9. If phones should print: share the queue (`printer-is-shared=true`), open `ipp`/`mdns` in
   firewalld, write an Avahi service file with the AirPrint TXT keys, and set
   `BrowseLocalProtocols none` so CUPS does not collide with it. Advertise `URF=none` so iOS sends
   PDF. Restart `avahi-daemon` (reload keeps the stale registration). Verify with
   `avahi-browse -rt _ipp._tcp | grep URF=none` and with `lp -h <lan-ip>:631` — a job submitted
   over the network is the only proof the phone path works.
10. Commit locally in logical commits, keep the working tree clean, and leave a note of what is
    still missing (e.g. bounded waits in the epilogue loops) rather than silently accepting it.

## Traps

- `pkill -9 -f ccpd` matches the invoking shell's own command line and kills your session. Use
  `pkill -x ccpd`.
- `cupsctl --debug-logging` and `--no-debug-logging` restart `cupsd`; the log line
  `Scheduler shutting down due to program error` is that restart, not a crash.
- `Got USB transaction timeout during read` on an idle queue is normal back-channel noise.
- A paper-out leaves a latched status bit; the driver parks in `wait_user` polling
  `button activated`. Cancelling the job clears it. That is not a hang.
- `systemctl reload cups` fails with a "job type not applicable" error on this unit; use `restart`.
- The vendor package's `%preun` scriptlet loops `while ps | grep -e ccpd -e captmon`; if the command
  that started the removal contains those words it never exits. Stop `ccpd`, then
  `rpm -e --noscripts cndrvcups-capt`.
- XML comments cannot contain `--`; a service file with `--share` inside `<!-- -->` is invalid and
  Avahi ignores it silently. Validate with `xmllint --noout` before restarting.

## Acceptance

- `lpstat -p` shows the queue idle; `lpstat -d` shows it as default.
- A PDF prints; four consecutive jobs print with no retry.
- `sudo contrib/install-rhel9.sh --dry-run` succeeds on a fresh checkout.
- With `--share`: `avahi-browse -rt _ipp._tcp` shows `URF=none`, and a job submitted over
  `ipp://<host>:631/printers/<queue>` completes.
