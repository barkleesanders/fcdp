#!/bin/bash
# Durable check for the launch guard: tools/chrome-launch/chrome-launch --check
# and the watchdog's two launch-integrity detectors (PREF-RESET, KEYLESS-CHROME).
#
# Everything runs against fixtures in a temp dir: a fake Chrome user-data-dir,
# an isolated watchdog state dir, a stub `fcdp`, and a stub chrome-launch whose
# exit code the test controls. Nothing here starts, quits, or signals Chrome,
# and nothing reads or writes your real profile.
#
# Each detector is tested both ways, because a guard that has never been seen
# to fire is indistinguishable from one that cannot:
#   PREF-RESET      first sight -> silent | unchanged -> silent | stamp moved -> FIRES
#                   unreadable  -> one "unmeasured" line, then silent | readable again -> silent
#   KEYLESS-CHROME  check rc 0 -> silent | rc 3 -> FIRES once per pid
#                   rc 5 / launcher missing -> "unmeasured", never clean
#   chrome-launch   fixture profile with 0 encrypted hashes -> exit 3
#                   unreadable profile dir -> exit 5 | no such browser -> exit 4
#                   DECOY: a shell whose command text mentions the browser path
#                   is NOT the browser -> still exit 4
#
# The KEYLESS-CHROME arms need a running Chrome (the detector audits a live
# browser pid). With none running they are reported SKIPPED and the script
# exits 77 — unmeasured, NOT a pass.
#
# Exit: 0 pass, 1 fail, 77 partly unmeasured.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WD="$ROOT/tools/watchdog/fcdp-watchdog.sh"
CL="$ROOT/tools/chrome-launch/chrome-launch"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/udd/Profile 1" "$T/state" "$T/bin"
SP="$T/udd/Profile 1/Secure Preferences"
LOG="$T/state/actions.log"
FAILED=0
SKIPPED=0

printf '#!/bin/sh\nexit 1\n' >"$T/bin/sudo"                  # force chrome-launch onto its no-root path
printf '#!/bin/sh\necho "conn 1 fixture"\n' >"$T/bin/fcdp"   # a healthy link, so no ladder rung can run
chmod +x "$T/bin/sudo" "$T/bin/fcdp"

stamp() { printf '{"prefs":{"preference_reset_time":"%s"},"protection":{"macs":{}}}' "$1" >"$SP"; }
stub_check() { printf '#!/bin/sh\necho "stub-check rc=%s"\nexit %s\n' "$1" "$1" >"$T/bin/cl"; chmod +x "$T/bin/cl"; }
tick() {
  FCDP_BIN="$T/bin/fcdp" FCDP_WATCHDOG_STATE="$T/state" FCDP_CHROME_USER_DATA="$T/udd" \
    FCDP_CHROME_LAUNCH="${1:-$T/bin/cl}" /bin/bash "$WD"
}
lines() { if [ -f "$LOG" ]; then grep -c "$1" "$LOG"; else echo 0; fi; }
expect() {  # expect <label> <actual> <wanted>
  if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1 (got $2, wanted $3)"; FAILED=1; fi
}

# ---- chrome-launch --check ------------------------------------------------
CHROME_APP="No Such Browser" "$CL" --check >/dev/null 2>&1
expect "chrome-launch: browser not running -> 4" "$?" 4
# Decoy: a long-lived shell whose COMMAND TEXT carries the browser path. A
# detector that matches on command text audits this shell instead of a browser.
/bin/sh -c 'sleep 20; : "/Applications/Zz Decoy Browser.app/Contents/MacOS/Zz Decoy Browser"' &
DECOY=$!
sleep 1
if pgrep -f "Zz Decoy Browser.app/Contents/MacOS/Zz Decoy Browser" >/dev/null 2>&1; then
  CHROME_APP="Zz Decoy Browser" "$CL" --check >/dev/null 2>&1
  expect "chrome-launch: decoy shell mentioning the path is not the browser -> 4" "$?" 4
else
  echo "SKIP  decoy arm: decoy process not visible to pgrep"; SKIPPED=1
fi
kill "$DECOY" 2>/dev/null; wait "$DECOY" 2>/dev/null
if [ -n "$(ps -axo comm= | grep -F "/Google Chrome.app/Contents/MacOS/Google Chrome" | head -1)" ]; then
  stamp 111
  CHROME_USER_DATA="$T/udd" PATH="$T/bin:$PATH" "$CL" --check >/dev/null 2>&1
  expect "chrome-launch: profile with 0 encrypted hashes -> 3 (KEYLESS)" "$?" 3
  CHROME_USER_DATA="$T/nonexistent" PATH="$T/bin:$PATH" "$CL" --check >/dev/null 2>&1
  expect "chrome-launch: unreadable profile dir -> 5 (unmeasured)" "$?" 5
  HAVE_CHROME=1
else
  echo "SKIP  chrome-launch exit 3/5 arms and KEYLESS-CHROME arms: no running Chrome to audit"
  SKIPPED=1
  HAVE_CHROME=0
fi

# ---- PREF-RESET -----------------------------------------------------------
stub_check 0
stamp 111; tick
expect "PREF-RESET: first sight of a stamp is silent" "$(lines 'PREF-RESET ')" 0
tick
expect "PREF-RESET: unchanged stamp is silent" "$(lines 'PREF-RESET ')" 0
stamp 222; tick
expect "PREF-RESET: moved stamp FIRES" "$(lines 'PREF-RESET Profile 1')" 1
mv "$SP" "$SP.gone"; tick; tick
expect "PREF-RESET: unreadable prefs -> exactly one unmeasured line" "$(lines 'PREF-RESET-CHECK unmeasured')" 1
mv "$SP.gone" "$SP"; tick
expect "PREF-RESET: readable again, same stamp -> no new finding" "$(lines 'PREF-RESET Profile 1')" 1

# ---- KEYLESS-CHROME -------------------------------------------------------
if [ "$HAVE_CHROME" = 1 ]; then
  rm -f "$T/state/audited-pid"; stub_check 0; tick
  expect "KEYLESS-CHROME: check rc 0 is silent" "$(lines 'KEYLESS-')" 0
  rm -f "$T/state/audited-pid"; stub_check 3; tick; tick
  expect "KEYLESS-CHROME: check rc 3 FIRES once per pid" "$(lines 'KEYLESS-CHROME')" 1
  rm -f "$T/state/audited-pid"; stub_check 5; tick
  expect "KEYLESS-CHROME: check rc 5 -> unmeasured, not clean" "$(lines 'KEYLESS-CHECK unmeasured')" 1
  rm -f "$T/state/audited-pid"; tick "$T/bin/does-not-exist"
  expect "KEYLESS-CHROME: launcher missing -> unmeasured, not clean" "$(lines 'KEYLESS-CHECK unmeasured')" 2
fi

if [ "$FAILED" = 1 ]; then echo "RESULT: FAIL"; exit 1; fi
if [ "$SKIPPED" = 1 ]; then echo "RESULT: UNMEASURED (some arms skipped)"; exit 77; fi
echo "RESULT: PASS"
