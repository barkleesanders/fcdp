#!/bin/bash
# fcdp-watchdog.sh — external liveness watchdog for the fcdp bridge<->extension link.
#
# Why this exists (2026-11-22): Chrome's browser process can wedge without
# crashing — 0% CPU, AppleScript and the accessibility layer unresponsive —
# and every profile's extension service worker stops talking to a perfectly
# healthy bridge. The bridge logs no disconnects (the sockets never close
# cleanly), bridge restarts change nothing, and the extensions' own reconnect
# logic never fires because Chrome stops scheduling the workers. The only
# cure is a full Chrome restart; in the incident that motivated this, the
# link sat blind for 62 minutes before one. This watchdog climbs the ladder
# on its own so the blind window is minutes, not an hour.
#
# Runs every 30s from a LaunchAgent (template plist alongside this script).
# Healthy = at least one extension connection on the bridge. Blind-episode
# ladder, ages measured from the first zero-connection observation:
#   >= 90s   rung 1: kickstart the bridge (once per episode)
#   >=240s   rung 2: wedge probe (AppleScript + accessibility, hard timeouts).
#                    Both dead = the wedge signature -> fast-path to rung 4.
#   >=300s   rung 3: extension reload (optional; needs FCDP_EXT_RELOAD_CMD —
#                    skipped on the wedge fast-path)
#   >=300s (wedge) or >=600s (slow path)
#            rung 4: guarded Chrome restart
# Guards: at most one Chrome restart per episode and two per day; an episode
# that exhausts the ladder writes a FAILED marker and stops until the link
# heals. Every action is appended to actions.log; a healed episode writes
# last-heal.json. The script never messages anyone — surface the log with
# whatever monitoring you already run.
#
# Configuration (environment):
#   FCDP_BIN              fcdp CLI to probe with        (default: fcdp)
#   FCDP_BRIDGE_LABEL     launchd label of the bridge   (default: com.barklee.fcdp-bridge)
#   FCDP_WATCHDOG_STATE   state directory               (default: ~/.local/state/fcdp-watchdog)
#   FCDP_PROFILES         comma-separated profiles for the reload rung and
#                         the PREF-RESET detector (default: "Profile 1")
#   FCDP_CHROME_LAUNCH    path to tools/chrome-launch/chrome-launch, used by
#                         the KEYLESS-CHROME detector (default: beside this
#                         script, then ../chrome-launch/, then PATH)
#   FCDP_CHROME_USER_DATA Chrome user-data-dir for the PREF-RESET detector
#                         (default: ~/Library/Application Support/Google/Chrome)
#   FCDP_EXT_RELOAD_CMD   command run by rung 3 after opening each profile's
#                         chrome://extensions page; receives the Chrome PID
#                         as $1. Unset = rung 3 is skipped (the ladder moves
#                         on to the Chrome-restart rung).
#
# Note: the GUI rungs are NOT coordinated with any other GUI automation you
# may run. If something else drives your desktop, gate this script behind
# your own lock before enabling rungs 3-4.

export PATH=$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
FCDP_BIN="${FCDP_BIN:-fcdp}"
BRIDGE_LABEL="${FCDP_BRIDGE_LABEL:-com.barklee.fcdp-bridge}"
STATE="${FCDP_WATCHDOG_STATE:-$HOME/.local/state/fcdp-watchdog}"
mkdir -p "$STATE"
LOG="$STATE/actions.log"
LOCKDIR="$STATE/.runlock"
# Single-instance guard (StartInterval can overlap a long rung).
if ! mkdir "$LOCKDIR" 2>/dev/null; then exit 0; fi
trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT

now() { date +%s; }
stamp() { date '+%F %T %Z'; }
log() { echo "$(stamp) $*" >>"$LOG"; }

# --- launch-integrity detectors (every tick, healthy or blind) --------------
# A Chrome browser process started from an SSH/background session cannot read
# the "Chrome Safe Storage" Keychain key; Chrome (through 158) then resets its
# tracked preferences within seconds, wiping every extension registration and
# developer mode (see tools/chrome-launch/chrome-launch for the mechanism).
# Two detectors turn that from a mystery into a named, logged event. Both have
# three outcomes — clean, finding, could-not-measure — and "could not measure"
# is logged as such, never as clean.
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
CHROME_LAUNCH="${FCDP_CHROME_LAUNCH:-}"
if [ -z "$CHROME_LAUNCH" ]; then
  for CAND in "$SELF_DIR/chrome-launch" "$SELF_DIR/../chrome-launch/chrome-launch" "$(command -v chrome-launch 2>/dev/null)"; do
    if [ -n "$CAND" ] && [ -x "$CAND" ]; then CHROME_LAUNCH="$CAND"; break; fi
  done
fi
CHROME_UDD="${FCDP_CHROME_USER_DATA:-$HOME/Library/Application Support/Google/Chrome}"

reset_stamp() {  # prints prefs.preference_reset_time (0 if never reset), or "x" if unreadable
  /usr/bin/python3 - "$1" <<'PY' 2>/dev/null || echo x
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
    print((data.get("prefs") or {}).get("preference_reset_time") or 0)
except Exception:
    print("x")
PY
}

browser_pid() {
  # The real-profile browser process: no helper, no own user-data-dir, not
  # headless. Identified by EXECUTABLE (ps comm), never by command text —
  # `pgrep -f` also matches shells that merely mention the Chrome path, and
  # auditing one of those is a false KEYLESS-CHROME alarm. Prefers the pid
  # Chrome records in its own SingletonLock.
  local P C A LOCK CANDS=""
  for P in $(pgrep -f "Google Chrome.app/Contents/MacOS/Google Chrome"); do
    C=$(ps -o comm= -p "$P" 2>/dev/null) || continue
    case "$C" in */"Google Chrome.app/Contents/MacOS/Google Chrome") ;; *) continue ;; esac
    A=$(ps -o args= -p "$P" 2>/dev/null) || continue
    case "$A" in *--type=*|*--user-data-dir=*|*--headless*) continue ;; esac
    CANDS="$CANDS $P"
  done
  [ -z "$CANDS" ] && return 0
  LOCK=$(readlink "$CHROME_UDD/SingletonLock" 2>/dev/null | sed 's/.*-//')
  for P in $CANDS; do [ "$P" = "$LOCK" ] && { echo "$P"; return 0; }; done
  for P in $CANDS; do echo "$P"; return 0; done
}

# (a) PREF-RESET: a profile's reset stamp moved = Chrome wiped its tracked prefs.
OLD_IFS="$IFS"; IFS=','
for PROF in ${FCDP_PROFILES:-Profile 1}; do
  KEY=$(printf '%s' "$PROF" | tr -c 'A-Za-z0-9' '_')
  NEW=$(reset_stamp "$CHROME_UDD/$PROF/Secure Preferences")
  SEEN="$STATE/reset-stamp-$KEY"
  BLIND="$STATE/reset-unmeasured-$KEY"
  if [ "$NEW" = "x" ]; then
    # Unreadable (file missing, or macOS privacy protection denying this
    # launchd job). Say so once per stretch; never count it as "no reset".
    if [ ! -f "$BLIND" ]; then
      touch "$BLIND"
      log "PREF-RESET-CHECK unmeasured for $PROF: cannot read its Secure Preferences (see the README, 'Launch-integrity detectors')"
    fi
    continue
  fi
  rm -f "$BLIND"
  if [ -f "$SEEN" ]; then
    OLD=$(cat "$SEEN")
    if [ "$NEW" != "$OLD" ] && [ "$NEW" != "0" ]; then
      log "PREF-RESET $PROF: Chrome reset its tracked preferences (stamp $OLD -> $NEW). Extension registrations and developer mode in this profile were wiped. Usual cause: the browser was launched without Keychain access (binary exec from SSH/cron). Relaunch only through LaunchServices (chrome-launch / open -a), then re-load the extension."
    fi
  fi
  echo "$NEW" >"$SEEN"
done
IFS="$OLD_IFS"

# (b) KEYLESS-CHROME: audit each new browser pid once.
BPID=$(browser_pid)
if [ -n "$BPID" ] && [ "$BPID" != "$(cat "$STATE/audited-pid" 2>/dev/null)" ]; then
  if [ -n "$CHROME_LAUNCH" ]; then
    KL_OUT=$(timeout 15 "$CHROME_LAUNCH" --check 2>&1); KL_RC=$?
    case "$KL_RC" in
      0) : ;;
      3) log "KEYLESS-CHROME $KL_OUT - this browser cannot read the Chrome Safe Storage key. A launch in this state after a GUI-session run wipes extension registrations, and no cookies are being saved. Do not exec the Chrome binary again: run 'chrome-launch --restart'." ;;
      *) log "KEYLESS-CHECK unmeasured for chrome pid=$BPID (rc=$KL_RC): $KL_OUT" ;;
    esac
  else
    log "KEYLESS-CHECK unmeasured for chrome pid=$BPID: chrome-launch not found (set FCDP_CHROME_LAUNCH)"
  fi
  echo "$BPID" >"$STATE/audited-pid"
fi

count_conns() {
  local out
  out=$(timeout 10 "$FCDP_BIN" profiles 2>/dev/null)
  echo "$out" | grep -c "^conn "
}

ZERO_SINCE="$STATE/zero-since"
CONNS=$(count_conns)

if [ "${CONNS:-0}" -ge 1 ]; then
  if [ -f "$ZERO_SINCE" ]; then
    START=$(cat "$ZERO_SINCE")
    DUR=$(( $(now) - START ))
    RUNGS=$(cat "$STATE/rungs-used" 2>/dev/null || echo "none")
    printf '{"episode_start": %s, "healed_at": %s, "duration_s": %s, "rungs_used": "%s"}\n' \
      "$START" "$(now)" "$DUR" "$RUNGS" >"$STATE/last-heal.json"
    log "HEALED episode duration=${DUR}s rungs=${RUNGS} conns=${CONNS}"
    rm -f "$ZERO_SINCE" "$STATE/did-bridge" "$STATE/did-probe" "$STATE/did-ext" \
          "$STATE/did-chrome" "$STATE/wedge" "$STATE/rungs-used" "$STATE/failed"
  fi
  exit 0
fi

# --- blind ---
if [ ! -f "$ZERO_SINCE" ]; then
  now >"$ZERO_SINCE"
  echo "none" >"$STATE/rungs-used"
  log "EPISODE-START zero extension connections on the bridge"
  exit 0
fi
# An exhausted episode stays quiet until the link heals on its own.
if [ -f "$STATE/failed" ]; then exit 0; fi

START=$(cat "$ZERO_SINCE")
AGE=$(( $(now) - START ))
mark_rung() { echo "$1" >>"$STATE/rungs-used.tmp"; sort -u "$STATE/rungs-used.tmp" >"$STATE/rungs-used"; rm -f "$STATE/rungs-used.tmp"; }

# Rung 1: bridge kickstart, once.
if [ "$AGE" -ge 90 ] && [ ! -f "$STATE/did-bridge" ]; then
  touch "$STATE/did-bridge"; mark_rung bridge-kickstart
  log "RUNG bridge-kickstart (age=${AGE}s)"
  launchctl kickstart -k "gui/$(id -u)/$BRIDGE_LABEL" >>"$LOG" 2>&1
  exit 0
fi

# Rung 2: wedge probe, once. AppleScript and the accessibility layer each
# get a hard timeout; both dead alongside a healthy bridge is the wedge
# signature — the extensions cannot recover on their own from here.
if [ "$AGE" -ge 240 ] && [ ! -f "$STATE/did-probe" ]; then
  touch "$STATE/did-probe"
  AS_OK=0; AX_OK=0
  timeout 6 osascript -e 'tell application "Google Chrome" to count windows' >/dev/null 2>&1 && AS_OK=1
  timeout 8 osascript -e 'tell application "System Events" to count windows of process "Google Chrome"' >/dev/null 2>&1 && AX_OK=1
  if [ "$AS_OK" = "0" ] && [ "$AX_OK" = "0" ]; then
    touch "$STATE/wedge"
    log "PROBE wedge signature: AppleScript dead AND accessibility dead (age=${AGE}s)"
  else
    log "PROBE no wedge: applescript_ok=$AS_OK ax_ok=$AX_OK (age=${AGE}s)"
  fi
  exit 0
fi

# Rung 3: extension reload (skipped when the wedge fast-path is armed, and
# skipped entirely unless a reload command is configured — pressing the
# card's Reload button on chrome://extensions is an accessibility action
# with no portable CLI, so it is an explicit plug-in point).
if [ "$AGE" -ge 300 ] && [ ! -f "$STATE/did-ext" ] && [ ! -f "$STATE/wedge" ]; then
  touch "$STATE/did-ext"; mark_rung ext-reload
  if [ -n "${FCDP_EXT_RELOAD_CMD:-}" ]; then
    CHROME_PID=$(pgrep -f "Google Chrome.app/Contents/MacOS/Google Chrome" | head -1)
    log "RUNG ext-reload (age=${AGE}s, chrome pid=$CHROME_PID)"
    OLD_IFS="$IFS"; IFS=','
    for PROF in ${FCDP_PROFILES:-Profile 1}; do
      timeout 15 "$FCDP_BIN" open "chrome://extensions/" --profile "$PROF" >>"$LOG" 2>&1
    done
    IFS="$OLD_IFS"
    sleep 2
    timeout 120 bash -c "$FCDP_EXT_RELOAD_CMD" _ "$CHROME_PID" >>"$LOG" 2>&1
  else
    log "RUNG ext-reload SKIPPED: FCDP_EXT_RELOAD_CMD not set (age=${AGE}s)"
  fi
  exit 0
fi

# Rung 4: guarded Chrome restart.
RESTART_DUE=0
if [ -f "$STATE/wedge" ] && [ "$AGE" -ge 300 ]; then RESTART_DUE=1; fi
if [ "$AGE" -ge 600 ]; then RESTART_DUE=1; fi
if [ "$RESTART_DUE" = "1" ] && [ ! -f "$STATE/did-chrome" ]; then
  DAYFILE="$STATE/restarts-$(date '+%F')"
  COUNT=$(cat "$DAYFILE" 2>/dev/null || echo 0)
  if [ "$COUNT" -ge 2 ]; then
    touch "$STATE/failed"
    log "EPISODE-FAILED daily Chrome-restart cap (2) reached; no further escalation"
    exit 0
  fi
  touch "$STATE/did-chrome"; mark_rung chrome-restart
  echo $(( COUNT + 1 )) >"$DAYFILE"
  log "RUNG chrome-restart (age=${AGE}s)"
  timeout 20 osascript -e 'tell application "Google Chrome" to quit' >>"$LOG" 2>&1
  for i in 1 2 3 4 5; do pgrep -f "Google Chrome.app/Contents/MacOS/Google Chrome" >/dev/null || break; sleep 2; done
  if pgrep -f "Google Chrome.app/Contents/MacOS/Google Chrome" >/dev/null; then
    log "chrome-restart: graceful quit did not exit; SIGTERM"
    pkill -TERM -f "Google Chrome.app/Contents/MacOS/Google Chrome"; sleep 8
  fi
  if pgrep -f "Google Chrome.app/Contents/MacOS/Google Chrome" >/dev/null; then
    log "chrome-restart: still alive after TERM; SIGKILL"
    pkill -KILL -f "Google Chrome.app/Contents/MacOS/Google Chrome"; sleep 3
  fi
  # Relaunch through LaunchServices ONLY. `open` starts Chrome inside the GUI
  # login session whatever context this script runs in; exec'ing the Chrome
  # binary here would start a keyless browser that resets its own tracked
  # preferences and wipes every extension registration (see the detectors
  # above). Never replace this with a direct binary exec.
  open -a "Google Chrome" >>"$LOG" 2>&1
  HEALED=0
  for i in $(seq 1 18); do
    sleep 5
    if [ "$(count_conns)" -ge 1 ]; then HEALED=1; break; fi
  done
  log "chrome-restart done; conns back: $HEALED"
  exit 0
fi

# Ladder exhausted.
if [ "$AGE" -ge 1500 ] && [ -f "$STATE/did-chrome" ]; then
  touch "$STATE/failed"
  log "EPISODE-FAILED all rungs used and still zero connections (age=${AGE}s)"
fi
exit 0
