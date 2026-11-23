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

## Install

```sh
mkdir -p ~/tools/fcdp-watchdog ~/.local/state/fcdp-watchdog
cp fcdp-watchdog.sh ~/tools/fcdp-watchdog/ && chmod +x ~/tools/fcdp-watchdog/fcdp-watchdog.sh
sed "s|__HOME__|$HOME|g" com.barklee.fcdp-watchdog.plist > ~/Library/LaunchAgents/com.barklee.fcdp-watchdog.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.barklee.fcdp-watchdog.plist
```

## Configuration

Environment variables (set them in the plist's `EnvironmentVariables`
if you need non-defaults):

- `FCDP_BIN` — fcdp CLI to probe with (default `fcdp`)
- `FCDP_BRIDGE_LABEL` — launchd label of the bridge (default `com.barklee.fcdp-bridge`)
- `FCDP_WATCHDOG_STATE` — state directory (default `~/.local/state/fcdp-watchdog`)
- `FCDP_PROFILES` — comma-separated profiles for the reload rung (default `Profile 1`)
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
