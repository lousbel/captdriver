# captdriver on RHEL 9 — install and troubleshooting

This directory contains `install-rhel9.sh`, which builds captdriver, installs its CUPS filter and
creates a working print queue for CAPT-only Canon laser printers (LBP2900, LBP3000, LBP3010 family)
on RHEL 9 / CentOS Stream 9 / Rocky / Alma 9.

Tested on RHEL 9.8 with CUPS 2.3.3op2 and a Canon LBP3000 (`04a9:266a`).

## Why this is needed

RHEL 9 still ships the Canon CAPT driver packages (`cnrdrvcups`), but those binaries date from
2017. On a current system the `ccpd` daemon and the `ccp://` backend do not work: every job dies
with

```
ccp send_data error, exit
```

and CUPS disables the printer. captdriver takes a different route: `rastertocapt` is a *filter* that
converts CUPS raster data into the CAPT stream and lets CUPS' own `usb` backend hand it to the
printer. There is no driver daemon, no `ccpd`, no `ccp` backend.

## Requirements

- RHEL 9 (or a RHEL 9 rebuild) with CUPS 2.3.x — PPD-based drivers are still supported there
- root
- `gcc`, `make`, and the CUPS development files (`cups-devel`; the script installs this if missing)
- `ppdc`, which ships with the `cups` package
- the printer connected by USB and switched on

## Quick install

```sh
sudo dnf install -y git gcc make
git clone https://github.com/mounaiban/captdriver.git   # or: cd ~/gitprojects/captdriver
cd captdriver
sudo contrib/install-rhel9.sh --test
```

`--test` prints the CUPS test page when the queue is ready. Drop it if you would rather print
your own file.

Note that the resync fix described under *Local changes* is not upstream yet: cloning
`mounaiban/captdriver` gives you the installer only if you copy `contrib/` across, and the
back-channel desync will still abort jobs there. Use the tree this document lives in.

## Options

| Option | Meaning |
|---|---|
| `-d, --device URI` | USB URI, e.g. `usb://Canon/LBP3000?serial=0000A175...` (default: auto-detect) |
| `-m, --model MODEL` | printer model, e.g. `LBP3000` (default: taken from the URI) |
| `-n, --name NAME` | queue name (default: `<MODEL>-capt`) |
| `-p, --ppd FILE` | use an existing PPD instead of generating one |
| `--no-default` | do not make the queue the system default |
| `--skip-tests` | skip `make check` |
| `--test` | print a test page afterwards |
| `--share` | share the queue on the LAN for phones/tablets (AirPrint) |
| `--keep-stale` | leave existing `ccp://` queues enabled |
| `--dry-run` | print the commands instead of running them |
| `--uninstall` | remove the queue and the installed filter |
| `-h, --help` | usage |

The script is idempotent: re-running it rebuilds, reinstalls the filter and updates the queue in
place. Use `--dry-run` first if you want to see what it would touch.

## What the script does

1. Checks for `gcc`, `make`, `cups-config`, `ppdc`; installs `cups-devel` through `dnf` if needed.
2. `./configure && make`, then `make check` (skippable with `--skip-tests`).
3. Generates the PPDs with `ppdc src/canon-lbp.drv -d ./ppd`.
4. Finds the printer with `lpinfo -v`, derives the model and picks the matching PPD.
5. Installs `src/rastertocapt` into `$(cups-config --serverbin)/filter/` and runs `restorecon` on it.
6. Creates or updates the queue with `lpadmin` (`printer-error-policy=retry-job`), then enables and
   accepts it, and optionally makes it the default.
7. Disables (does not delete) any queue that still points at `ccp://`, so jobs cannot land on the
   broken driver by accident.
8. With `--share`: opens `ipp`/`mdns` in the firewall, turns off CUPS' own DNS-SD announcements,
   writes `/etc/avahi/services/captdriver-<queue>.service` with the AirPrint keys and restarts
   `cups` and `avahi-daemon`.

## Sharing the printer with phones and tablets

The LBP3000 is USB-only, so a phone cannot talk to it directly: it prints *through* this machine.
CUPS already listens on port 631; what a phone needs on top is discovery plus the AirPrint keys.

```sh
sudo contrib/install-rhel9.sh --share        # add to an existing install
```

That is enough for iOS/iPadOS (Share → Print → pick **Canon LBP3000 (captdriver)**), Android with
Mopria Print Service (or *Print* in Chrome), and any other IPP client pointed at
`ipp://<host>:631/printers/LBP3000-capt`.

Two details that are easy to get wrong by hand:

- **Only one mDNS announcer.** If CUPS announces the queue itself (`BrowseLocalProtocols dnssd`)
  *and* the Avahi service file exists, Avahi loses with `Local name collision` and drops the whole
  service group — including the AirPrint keys. So `--share` sets `BrowseLocalProtocols none` and
  lets Avahi be the only announcer. Restart `avahi-daemon` (not just reload) after changing the
  file, otherwise the old registration is still cached.
- **`URF=none` on purpose.** Advertising no Apple raster support makes iOS send PDF, which CUPS
  turns into raster with `pdftoraster` and hands to `rastertocapt`. Advertising a raster format
  the driver does not implement would make phones send pages that never print.

Anyone on the same network can print to a shared queue, and admin operations still ask for a
`@SYSTEM` password. To stop sharing: `sudo contrib/install-rhel9.sh --uninstall` (removes the
queue, filter and advertisement).

## Manual install

If you prefer to run the steps yourself:

```sh
sudo dnf install -y gcc make cups-devel

./configure
make
make check          # optional
make ppd

sudo install -m 755 src/rastertocapt /usr/lib/cups/filter/rastertocapt
sudo restorecon -F /usr/lib/cups/filter/rastertocapt

# find your printer
lpinfo -v | grep usb://Canon

sudo lpadmin -p LBP3000-capt -E \
     -v 'usb://Canon/LBP3000?serial=0000A175200o' \
     -P ppd/CanonLBP-2900-3000.ppd \
     -D 'Canon LBP3000 (captdriver)' \
     -o printer-error-policy=retry-job
sudo lpadmin -d LBP3000-capt
```

The PPD depends on the model: `LBP2900`/`LBP3000` use `CanonLBP-2900-3000.ppd`, the
`LBP3010/LBP3018/LBP3050/LBP3100/LBP3108/LBP3150` group uses `CanonLBP-3010-3018-3050.ppd`.

## Verify

```sh
lpstat -p -d                  # LBP3000-capt should be idle and the default
lpstat -v LBP3000-capt        # must show usb://Canon/LBP3000?serial=...
grep cupsFilter /etc/cups/ppd/LBP3000-capt.ppd     # ... rastertocapt
lp -d LBP3000-capt /usr/share/cups/data/default-testpage.pdf

# with --share
avahi-browse -rt _ipp._tcp | grep URF=none         # phone-visible advertisement
lp -h <lan-ip>:631 -d LBP3000-capt FILE            # print the way a phone does
```

A healthy job looks like this in the log (`sudo journalctl -u cups -f`): the filter reports
`detected printer 'LBP3000'`, then `pages 1/0/0/0` → `1/1/0/0` → `1/1/1/0` as the page is decoded,
printed and ejected.

## Troubleshooting

**`CAPT: no paper` in the log, and the job sits at "printing".**
The printer really is reporting paper out (`STATUS0` bit 1 / `STATUS1` bit 14). Load paper and
press the panel button. The driver is not hung: it polls once a second and logs `button activated`
until the printer is ready. Cancelling the job clears a latched paper-out flag.

**`bad reply from printer, expected A0 E0 ...` or `Got USB transaction timeout during read`.**
This used to abort the job. It happens when a previous job left the tail of a status reply in the
USB back channel: the next job reads those bytes as the answer to its own first command. The local
tree fixes it — every job now drains stale back-channel data before it starts, and `capt_sendrecv()`
resynchronizes and retries a command instead of calling `exit(1)`. Look for `CAPT: discarding N
stale byte(s)` and `CAPT: resynchronizing and retrying the command` in the log. If you still see the
error after three attempts, the printer is genuinely not answering: check the cable and power.

**Printing is fine but the log says "Printer drivers are deprecated".**
Harmless on CUPS 2.3.x. Note that CUPS 3.x removes PPD support entirely; this approach will not
work there.

**`cupsd` restarts whenever I toggle logging.**
Expected: `cupsctl --debug-logging` and `--no-debug-logging` restart the scheduler. CUPS logs it as
"Scheduler shutting down due to program error", which looks alarming but is normal.

**CUPS logs nothing in `/var/log/cups/error_log`.**
On RHEL 9 CUPS logs to the journal. Use `journalctl -u cups`. To see the filter's own debug output,
turn on `sudo cupsctl --debug-logging`, reproduce, then `sudo cupsctl --no-debug-logging`.

**SELinux.**
The filter belongs in `$(cups-config --serverbin)/filter/`; `restorecon -F` labels it `bin_t`, which
`cupsd_t` is allowed to execute. If you moved the binary elsewhere, check
`sudo ausearch -m avc -ts recent | grep cups`.

**The printer is not detected.**
`lpinfo -v` must list `usb://Canon/LBP...`. If it does not, check the cable, power, `lsusb` (expect
`04a9:266a` for the LBP3000) and `sudo dmesg | tail`.

**An old `ccp://` queue is still the default.**
The script disables but never deletes queues. If you re-enabled one, disable it again or remove it
with `sudo lpadmin -x <queue>`.

**The `usblp` kernel module is loaded.**
That is fine — the CUPS `usb` backend detaches it while a job is running.

## Uninstall / revert

```sh
sudo contrib/install-rhel9.sh --uninstall --model LBP3000
```

This removes the `LBP3000-capt` queue and the installed `rastertocapt` filter. Queues that use the
Canon `ccp://` driver are left alone; re-enable them with `cupsenable`/`cupsaccept` if you want to go
back to the 2017 stack.

## Local changes on top of upstream

Two small changes are carried in this tree; both aim at the LBP3000 being the least tested model:

- `src/capt-command.c` — `capt_drain_input()` discards stale back-channel bytes at the start of a
  job, `capt_recv_buf()` keeps reading until the reply is complete instead of trusting a single
  short read, and `capt_sendrecv()` retries a command after draining instead of `exit(1)` on the
  first malformed reply. `src/rastertocapt.c` calls the drain before detecting the printer.
- `contrib/install-rhel9.sh` / `contrib/README-RHEL9.md` — the installer and this document.

Everything else is upstream `mounaiban/captdriver`.

## Limitations

- The LBP3000 is marked `EXPERIMENTAL` in the driver (LBP2900 is `WORKS`); its job prologue and
  status handling are the least tested parts.
- `LBP6000`/`LBP6018` have printer ops in `src/prn_lbp2900.c`, but `src/canon-lbp.drv` has no PPD for
  them, so this script cannot set them up.
- Upstream is passively maintained — the original author no longer owns an LBP printer.

## License

captdriver is GPLv3; this script follows the same license.
