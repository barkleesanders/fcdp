# fcdp watchdog

An external liveness watchdog for the bridge↔extension link, for macOS.

## The failure it covers

Chrome's browser process can wedge without crashing: 0% CPU, AppleScript
and the accessibility layer unresponsive, no crash report. Every profile's
extension service worker stops talking to a healthy bridge; the sockets
never close cleanly, so the bridge logs no disconnects; bridge restarts
change nothing; and the extensions' own reconnect logic never fires
because Chrome stops scheduling the workers. A full Chrome restart heals
it in seconds — but only once someone notices. In the incident that
motivated this (2026-11-22), the link sat blind for 62 minutes.

The bridge and extension now carry their own liveness plumbing (close-code
logging, ping/pong, a 90s stale-connection sweep, a 75s heartbeat-timeout
reconnect — see the 0.3.0 changelog). The watchdog is the outside layer
for the case where Chrome itself is the thing that stopped.

## The ladder

Checked every 30s. Healthy = at least one extension connection
(`fcdp profiles`). Ages are measured from the first zero-connection
observation of an episode:

| age | action |
|---|---|
| ≥ 90s | kickstart the bridge (once per episode) |
| ≥ 240s | wedge probe: AppleScript + accessibility, hard timeouts. Both dead = wedge signature |
| ≥ 300s | extension reload, if `FCDP_EXT_RELOAD_CMD` is configured (skipped on the wedge fast-path) |
| ≥ 300s wedged, or ≥ 600s | guarded Chrome restart (graceful quit → SIGTERM → SIGKILL → relaunch) |

Caps: one Chrome restart per episode, two per day. An episode that
exhausts the ladder writes a `failed` marker and stops until the link
heals. Every action lands in `actions.log`; a healed episode writes
`last-heal.json` with its duration and the rungs used. The script never
messages anyone — tail the log with whatever monitoring you already run.

## Launch-integrity detectors

Separate from the ladder, and run on every tick whether the link is healthy
or blind, two detectors name the most common reason an unpacked extension
"disappears": Chrome resetting its own tracked preferences after a launch
that could not read the Keychain (a binary exec from SSH or cron — see the
main README, "Starting Chrome").

| log line | meaning |
|---|---|
| `PREF-RESET <profile>: ...` | that profile's `prefs.preference_reset_time` moved since the last tick — Chrome wiped its extension registrations and developer mode |
| `KEYLESS-CHROME ...` | the running browser was launched without Keychain access (audited once per browser pid via `chrome-launch --check`) |
| `PREF-RESET-CHECK unmeasured ...` / `KEYLESS-CHECK unmeasured ...` | the detector could not measure. This is not a clean result |

Three outcomes, never two: a detector that cannot read its input says so
and never reports clean. Under launchd, macOS privacy protection can deny a
background job read access to Chrome's profile files; in that case you will
see the `unmeasured` lines until the job is given access (for example by
running the read through a context that already has it). Do not silence
them — they are telling you the detector is blind.

The watchdog's own Chrome-restart rung relaunches with `open -a`, which
goes through LaunchServices and is safe from any context. Never change it
to exec the Chrome binary.

The fixture test `tools/repro/launch-guard/run.sh` plants each violation
and checks that the matching line fires (and that compliant input stays
silent).

## Install

```sh
mkdir -p ~/tools/fcdp-watchdog ~/.local/state/fcdp-watchdog
cp fcdp-watchdog.sh ../chrome-launch/chrome-launch ~/tools/fcdp-watchdog/
chmod +x ~/tools/fcdp-watchdog/fcdp-watchdog.sh ~/tools/fcdp-watchdog/chrome-launch
sed "s|__HOME__|$HOME|g" com.barklee.fcdp-watchdog.plist > ~/Library/LaunchAgents/com.barklee.fcdp-watchdog.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.barklee.fcdp-watchdog.plist
```

## Configuration

Environment variables (set them in the plist's `EnvironmentVariables`
if you need non-defaults):

- `FCDP_BIN` — fcdp CLI to probe with (default `fcdp`)
- `FCDP_BRIDGE_LABEL` — launchd label of the bridge (default `com.barklee.fcdp-bridge`)
- `FCDP_WATCHDOG_STATE` — state directory (default `~/.local/state/fcdp-watchdog`)
- `FCDP_PROFILES` — comma-separated profiles for the reload rung and the
  `PREF-RESET` detector (default `Profile 1`)
- `FCDP_CHROME_LAUNCH` — path to `chrome-launch` for the `KEYLESS-CHROME`
  detector (default: beside the script, then `../chrome-launch/`, then `PATH`)
- `FCDP_CHROME_USER_DATA` — Chrome user-data-dir for the `PREF-RESET`
  detector (default `~/Library/Application Support/Google/Chrome`)
- `FCDP_EXT_RELOAD_CMD` — command for rung 3, run after each profile's
  chrome://extensions page is opened, with the Chrome PID as `$1`.
  Pressing an extension card's Reload button is an accessibility action
  with no portable CLI, so this rung is a plug-in point; unset, it is
  skipped and the ladder proceeds to the Chrome restart.

## Caveats

- macOS only (launchd, AppleScript, `open -a`).
- The GUI rungs are not coordinated with any other desktop automation
  you run. If something else drives your screen, gate the watchdog
  behind your own lock before enabling it.
- A Chrome restart relaunches the browser; signed-in sessions and tabs
  restore, but anything mid-flight in a page is interrupted. That is
  the point of the caps — and why the restart is the last rung, not
  the first.
