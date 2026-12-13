#!/bin/bash
#
# install-rhel9.sh - build and install captdriver on RHEL 9 / CentOS Stream 9
#                   and later (CUPS 2.3.3op2, PPD-based driver support).
#
# Builds src/rastertocapt, installs it as a CUPS filter, generates a PPD from
# src/canon-lbp.drv and creates (or updates) a print queue that talks to the
# printer through CUPS' own usb backend. No ccpd daemon and no ccp backend are
# involved, so the 2017 Canon CAPT packages are not needed.
#
# With --share it also publishes the queue on the LAN for phones/tablets (AirPrint), using
# Avahi instead of CUPS' own DNS-SD announcements.
#
# Licensed under the GNU General Public License Version 3, like captdriver.
#
# Usage: sudo contrib/install-rhel9.sh [options]
#
set -euo pipefail

readme_hint="see contrib/README-RHEL9.md"

# ---------------------------------------------------------------- defaults --
DEVICE_URI=""
MODEL=""
QUEUE_NAME=""
PPD_FILE=""
SET_DEFAULT=1
RUN_TESTS=1
TEST_PRINT=0
DRY_RUN=0
UNINSTALL=0
KEEP_STALE=0
SHARE=0

# ---------------------------------------------------------------- helpers ---
say()  { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

run() {
	if [ "$DRY_RUN" -eq 1 ]; then
		printf 'would run: %s\n' "$*"
		return 0
	fi
	"$@"
}

usage() {
	cat <<EOF
Usage: sudo contrib/install-rhel9.sh [options]

Options:
  -d, --device URI    USB device URI, e.g. usb://Canon/LBP3000?serial=...
                      (default: auto-detect a connected Canon USB printer)
  -m, --model MODEL   printer model, e.g. LBP3000 (default: from the URI)
  -n, --name NAME     queue name (default: <MODEL>-capt)
  -p, --ppd FILE      use this PPD instead of generating one from canon-lbp.drv
      --no-default    do not make the queue the system default
      --skip-tests    skip "make check"
      --test          print a test page when done
      --share         share the queue on the LAN for phones/tablets (AirPrint)
      --keep-stale    leave existing ccp:// queues enabled
      --dry-run       print commands instead of running them
      --uninstall     remove the queue and the installed filter
  -h, --help          show this help

Everything is idempotent: re-running updates the queue and the filter in place.
EOF
}

# ------------------------------------------------------------------- parse --
while [ $# -gt 0 ]; do
	case "$1" in
	-d|--device)     DEVICE_URI="${2:-}"; shift 2 ;;
	-m|--model)      MODEL="${2:-}";      shift 2 ;;
	-n|--name)       QUEUE_NAME="${2:-}"; shift 2 ;;
	-p|--ppd)        PPD_FILE="${2:-}";  shift 2 ;;
	--no-default)    SET_DEFAULT=0; shift ;;
	--skip-tests)    RUN_TESTS=0;   shift ;;
	--test)          TEST_PRINT=1;  shift ;;
	--share)         SHARE=1;       shift ;;
	--keep-stale)    KEEP_STALE=1;  shift ;;
	--dry-run)       DRY_RUN=1;     shift ;;
	--uninstall)     UNINSTALL=1;   shift ;;
	-h|--help)       usage; exit 0 ;;
	*)               die "unknown option: $1 (try --help)" ;;
	esac
done

# ------------------------------------------------------------------ layout --
SRC_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
[ -f "$SRC_DIR/configure.ac" ] || die "cannot find configure.ac in $SRC_DIR; run this script from the captdriver tree ($readme_hint)"

# ------------------------------------------------------------------ checks --
[ "$DRY_RUN" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "must be run as root (it installs a CUPS filter and creates a queue)"

PPD_SOURCE="$SRC_DIR/src/canon-lbp.drv"

model_ppd() {
	case "$1" in
	LBP2900|LBP3000)                                    echo CanonLBP-2900-3000.ppd ;;
	LBP3010|LBP3018|LBP3050|LBP3100|LBP3108|LBP3150)     echo CanonLBP-3010-3018-3050.ppd ;;
	*) return 1 ;;
	esac
}

supported_models() {
	echo "LBP2900 LBP3000 LBP3010 LBP3018 LBP3050 LBP3100 LBP3108 LBP3150"
}

# --------------------------------------------------------------- uninstall --
if [ "$UNINSTALL" -eq 1 ]; then
	if [ -z "$QUEUE_NAME" ]; then
		[ -n "$MODEL" ] || die "--uninstall needs --name NAME or --model MODEL"
		QUEUE_NAME="${MODEL}-capt"
	fi
	step "Removing queue $QUEUE_NAME"
	run lpadmin -x "$QUEUE_NAME" || warn "could not remove queue $QUEUE_NAME (does it exist?)"
	step "Removing filter rastertocapt"
	command -v cups-config >/dev/null || die "cups-config not found; nothing to remove"
	serverbin=$(cups-config --serverbin)
	run rm -f "$serverbin/filter/rastertocapt"
	avahi_file="/etc/avahi/services/captdriver-${QUEUE_NAME}.service"
	if [ -f "$avahi_file" ]; then
		step "Removing the AirPrint advertisement"
		run rm -f "$avahi_file"
		run systemctl restart avahi-daemon || true
	fi
	say "Done. The old Canon ccp:// queues were not touched; re-enable them with 'cupsenable' if needed."
	say "The firewall keeps ipp/mdns open (other services may rely on them)."
	exit 0
fi

# ------------------------------------------------------------- dependencies --
step "Checking build dependencies"
command -v gcc >/dev/null || die "gcc not found (dnf install gcc)"
command -v make >/dev/null || die "make not found (dnf install make)"

if ! command -v cups-config >/dev/null; then
	warn "cups-config not found - installing cups-devel"
	command -v dnf >/dev/null || die "dnf not available; install the CUPS development package manually"
	run dnf install -y cups-devel
	command -v cups-config >/dev/null || [ "$DRY_RUN" -eq 1 ] || die "cups-config still missing after installing cups-devel"
fi

if ! command -v ppdc >/dev/null; then
	warn "ppdc not found - it ships with the cups package; trying dnf"
	run dnf install -y cups
fi

SERVERBIN=$(cups-config --serverbin)
VERSION=$(sed -n 's/^AC_INIT(\[captdriver\], \[\([^]]*\)\].*/\1/p' "$SRC_DIR/configure.ac")
say "cups-config serverbin: $SERVERBIN"
say "captdriver version:    ${VERSION:-unknown}"

# -------------------------------------------------------------------- build --
step "Configuring and building captdriver"
cd "$SRC_DIR"
if [ "$DRY_RUN" -eq 1 ]; then
	run ./configure
	run make
else
	./configure
	make
fi

if [ "$RUN_TESTS" -eq 1 ]; then
	step "Running make check"
	run make check
else
	say "Skipping make check (--skip-tests)"
fi

# --------------------------------------------------------------------- ppd ---
if [ -n "$PPD_FILE" ]; then
	[ -f "$PPD_FILE" ] || die "PPD not found: $PPD_FILE"
	say "Using PPD: $PPD_FILE"
else
	step "Generating PPDs from src/canon-lbp.drv"
	command -v ppdc >/dev/null || die "ppdc not found (dnf install cups)"
	run make ppd
fi

# ------------------------------------------------------- detect the device --
step "Locating the printer"

detect_device() {
	lpinfo -v 2>/dev/null | awk '$1 == "direct" && $2 ~ /^usb:\/\/Canon\// { print $2 }'
}

if [ -z "$DEVICE_URI" ]; then
	found=$(detect_device || true)
	count=$(printf '%s\n' "$found" | grep -c . || true)

	if [ "$count" -eq 0 ]; then
		die "no Canon USB printer found. Plug it in, power it on, then re-run. ($readme_hint)"
	elif [ "$count" -eq 1 ]; then
		DEVICE_URI=$found
	elif [ -n "$MODEL" ]; then
		DEVICE_URI=$(printf '%s\n' "$found" | grep -i "/$MODEL?" | head -1 || true)
		[ -n "$DEVICE_URI" ] || die "no connected printer matches model $MODEL; found: $(printf '%s ' $found)"
	else
		warn "several Canon printers found:"
		printf '  %s\n' $found
		die "choose one with --device URI (or --model MODEL)"
	fi
fi

if [ -z "$MODEL" ]; then
	MODEL=$(printf '%s' "$DEVICE_URI" | sed -e 's|^usb://||' -e 's|?.*$||' -e 's|.*/||')
	[ -n "$MODEL" ] || die "cannot derive the model from $DEVICE_URI; use --model MODEL"
fi

MODEL_PPD=$(model_ppd "$MODEL" || true)
[ -n "$MODEL_PPD" ] || die "no PPD for model '$MODEL'. Supported: $(supported_models)"
MODEL_PPD_PATH="$SRC_DIR/ppd/$MODEL_PPD"
if [ -n "$PPD_FILE" ]; then
	MODEL_PPD_PATH="$PPD_FILE"
fi
[ "$DRY_RUN" -eq 1 ] || [ -f "$MODEL_PPD_PATH" ] || die "PPD not built: $MODEL_PPD_PATH"

[ -n "$QUEUE_NAME" ] || QUEUE_NAME="${MODEL}-capt"

say "model:  $MODEL"
say "device: $DEVICE_URI"
say "queue:  $QUEUE_NAME"
say "ppd:    $MODEL_PPD_PATH"

# ------------------------------------------------------------ install filter --
step "Installing the rastertocapt filter"
[ -d "$SERVERBIN/filter" ] || die "filter directory not found: $SERVERBIN/filter"
run install -m 755 "$SRC_DIR/src/rastertocapt" "$SERVERBIN/filter/rastertocapt"
if command -v selinuxenabled >/dev/null && selinuxenabled; then
	run restorecon -F "$SERVERBIN/filter/rastertocapt"
fi

# --------------------------------------------------------------- add queue ---
step "Creating/updating the print queue"
if lpstat -v "$QUEUE_NAME" >/dev/null 2>&1; then
	say "queue $QUEUE_NAME exists - updating it"
fi
if [ "$SHARE" -eq 1 ]; then
	SHARED=true
else
	SHARED=false
fi

run lpadmin -p "$QUEUE_NAME" -E \
	-v "$DEVICE_URI" \
	-P "$MODEL_PPD_PATH" \
	-D "Canon $MODEL (captdriver)" \
	-o printer-is-shared="$SHARED" \
	-o printer-error-policy=retry-job
run cupsenable "$QUEUE_NAME"
run cupsaccept "$QUEUE_NAME"

if [ "$SET_DEFAULT" -eq 1 ]; then
	step "Setting $QUEUE_NAME as the system default"
	run lpadmin -d "$QUEUE_NAME"
fi

# ------------------------------------------------------------------ sharing --
CUPSD_CONF=/etc/cups/cupsd.conf
AVAHI_FILE=/etc/avahi/services/captdriver-${QUEUE_NAME}.service

if [ "$SHARE" -eq 1 ]; then
	step "Sharing $QUEUE_NAME on the LAN (AirPrint / IPP Everywhere)"

	if command -v firewall-cmd >/dev/null; then
		if firewall-cmd --state >/dev/null 2>&1; then
			run firewall-cmd --permanent --add-service=ipp --add-service=mdns
			run firewall-cmd --reload
		else
			say "firewalld is not running - nothing to open"
		fi
	else
		warn "firewall-cmd not found; make sure TCP 631 and UDP 5353 are reachable from the phone"
	fi

	# When CUPS announces the queue itself and Avahi also announces it, Avahi
	# loses with "Local name collision" and silently drops our service group -
	# which is exactly the group that carries the AirPrint keys (URF=...).
	# So CUPS announces nothing and Avahi announces everything.
	if ! grep -q '^BrowseLocalProtocols' "$CUPSD_CONF"; then
		run sed -i '/^Browsing /a BrowseLocalProtocols none' "$CUPSD_CONF"
	elif ! grep -q '^BrowseLocalProtocols none' "$CUPSD_CONF"; then
		say "disabling CUPS' own dnssd announcements (Avahi announces instead)"
		run sed -i 's/^BrowseLocalProtocols .*/BrowseLocalProtocols none/' "$CUPSD_CONF"
	else
		say "CUPS dnssd announcements already off"
	fi

	if [ "$DRY_RUN" -eq 1 ]; then
		printf 'would write %s\n' "$AVAHI_FILE"
	else
		uuid=$(sed -n "/<\(Default\)\?Printer $QUEUE_NAME>/,/<\/\(Default\)\?Printer>/p" /etc/cups/printers.conf \
			| sed -n 's/^UUID urn:uuid:\(.*\)$/\1/p')
		[ -n "$uuid" ] || uuid=$(cat /proc/sys/kernel/random/uuid)
		tmp_avahi=$(mktemp)
		cat >"$tmp_avahi" <<EOF
<?xml version="1.0" standalone='no'?><!--*-nxml-*-->
<!DOCTYPE service-group SYSTEM "avahi-service.dtd">
<!-- Written by captdriver install-rhel9.sh when sharing is enabled. -->
<service-group>
  <name replace-wildcards="yes">Canon $MODEL (captdriver) @ %h</name>
  <service>
    <type>_ipp._tcp</type>
    <subtype>_universal._sub._ipp._tcp</subtype>
    <port>631</port>
    <txt-record>txtvers=1</txt-record>
    <txt-record>qtotal=1</txt-record>
    <txt-record>rp=printers/$QUEUE_NAME</txt-record>
    <txt-record>ty=Canon $MODEL (captdriver)</txt-record>
    <txt-record>product=(LBP2900/LBP3000 r2c)</txt-record>
    <txt-record>adminurl=http://$(hostname -s).local:631/printers/$QUEUE_NAME</txt-record>
    <txt-record>pdl=application/pdf,application/postscript</txt-record>
    <txt-record>URF=none</txt-record>
    <txt-record>UUID=$uuid</txt-record>
    <txt-record>Color=F</txt-record>
    <txt-record>Duplex=F</txt-record>
    <txt-record>Copies=T</txt-record>
    <txt-record>Collate=T</txt-record>
    <txt-record>printer-state=3</txt-record>
  </service>
</service-group>
EOF
		install -m 644 -o root -g root "$tmp_avahi" "$AVAHI_FILE"
		rm -f "$tmp_avahi"
		if command -v xmllint >/dev/null && ! xmllint --noout "$AVAHI_FILE"; then
			die "$AVAHI_FILE is not valid XML; Avahi would silently ignore it"
		fi
		say "wrote $AVAHI_FILE"
	fi

	# restart, not reload: a reload keeps the record Avahi already registered
	# under the old name and fails with "Local name collision" again
	run systemctl restart cups
	run systemctl restart avahi-daemon
fi

# ------------------------------------------------ disable stale ccp queues ---
if [ "$KEEP_STALE" -eq 0 ]; then
	step "Disabling queues that still use the broken ccp:// backend"
	stale=$(lpstat -v 2>/dev/null | sed -n 's/^device for \(.*\): ccp:\/\/.*/\1/p' || true)
	if [ -z "$stale" ]; then
		say "none found"
	else
		for q in $stale; do
			[ "$q" = "$QUEUE_NAME" ] && continue
			say "disabling $q"
			run cupsdisable -r "Broken ccp backend on this system - use $QUEUE_NAME (captdriver)" "$q" || true
			run cupsreject  -r "Broken ccp backend on this system - use $QUEUE_NAME (captdriver)" "$q" || true
		done
		say "queues were disabled, not deleted; restore with: cupsenable <queue> && cupsaccept <queue>"
	fi
fi

# ------------------------------------------------------------------- verify --
step "Verifying"
if [ "$DRY_RUN" -eq 1 ]; then
	say "dry run only - nothing installed"
	exit 0
fi
lpstat -v "$QUEUE_NAME"
lpstat -p "$QUEUE_NAME"
say ""
say "Status keys: READY=<idle|printing> PPD_OK=<cupsFilter line> DEVICE_OK=<usb URI>"
printf 'READY=%s\n' "$(lpstat -p "$QUEUE_NAME" 2>/dev/null | sed -n 's/.*is \(idle\|printing\).*/\1/p')"
PPD_OK=$(grep -c 'rastertocapt' "/etc/cups/ppd/$QUEUE_NAME.ppd" 2>/dev/null || true)
[ -n "$PPD_OK" ] || PPD_OK=0
printf 'PPD_OK=%s\n' "$PPD_OK"
printf 'DEVICE_OK=%s\n' "$(lpstat -v "$QUEUE_NAME" 2>/dev/null | grep -c 'usb://' || true)"

if [ "$SHARE" -eq 1 ]; then
	if command -v avahi-browse >/dev/null; then
		# mDNS caches need a moment after avahi-daemon restarts
		airprint=0
		for _ in 1 2 3 4 5; do
			airprint=$(timeout 10 avahi-browse -rtp _ipp._tcp 2>/dev/null | grep -c 'URF=none' || true)
			[ "$airprint" -gt 0 ] && break
			sleep 3
		done
		printf 'AIRPRINT_OK=%s\n' "$airprint"
		[ "$airprint" -gt 0 ] || warn "no AirPrint advertisement seen; check 'systemctl status avahi-daemon'"
	fi
fi

if [ "$TEST_PRINT" -eq 1 ]; then
	step "Sending a test page"
	testpage=/usr/share/cups/data/default-testpage.pdf
	[ -f "$testpage" ] || testpage=/usr/share/cups/data/testprint
	lp -d "$QUEUE_NAME" "$testpage"
	say "Watch it with: lpstat -W not-completed -l"
fi

cat <<EOF

Done. Print with:
  lp -d $QUEUE_NAME FILE        # or just: lp FILE, it is the default
  lpr -P $QUEUE_NAME FILE

Filter:  $SERVERBIN/filter/rastertocapt
Queue:   $QUEUE_NAME ($DEVICE_URI)
PPD:     /etc/cups/ppd/$QUEUE_NAME.ppd
EOF

if [ "$SHARE" -eq 1 ]; then
	cat <<EOF

Shared on the LAN as "Canon $MODEL (captdriver)":
  iOS/iPadOS  Share -> Print -> pick the printer (no app needed)
  Android     Mopria Print Service, or Print in Chrome
  Other       add ipp://$(hostname -I | awk '{print $1}'):631/printers/$QUEUE_NAME
EOF
fi

cat <<EOF

Troubleshooting: contrib/README-RHEL9.md
EOF
