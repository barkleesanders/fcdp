# fcdp — the Chrome DevTools Protocol from the CLI (most domains)

A custom MV3 extension + local bridge daemon + Python CLI that exposes **most of the**
Chrome DevTools Protocol on a Chrome profile, via the extension `chrome.debugger`
permission. `chrome.debugger.sendCommand(target, method, params)` accepts **any** CDP
method, so this reaches the domains a curated tool like `ccb` cannot:
**Fetch interception, Emulation/throttling, Tracing, Page.printToPDF.**

## Quick start — paste this into your coding agent

Copy the whole block below into Claude Code, Codex, Cursor, or any agent that can run
shell commands. It installs fcdp the way it is actually run in production, stops at the
one step Chrome will not let a script do, and refuses to claim success without proof.

```
Set up fcdp (github.com/barkleesanders/fcdp) on this machine so I can drive my REAL
logged-in Chrome from the CLI. Work through these steps in order and do not skip the
verification.

1. Clone to ~/tools/fcdp (or tell me where you put it), then `npm install` there.
   Its only dependency is `ws`.

2. Read SECURITY.md and summarise the threat model back to me in two sentences BEFORE
   you start the bridge. Short version you must confirm you understood: the bridge
   currently has NO authentication on either transport, so any process running as my
   user can drive my logged-in browser. Ask me to confirm I want to proceed.

3. Start the bridge: `node <repo>/bridge.mjs`. On macOS prefer the launchd agent so it
   survives reboot — but the shipped plist hardcodes the author's home directory, so you
   MUST rewrite the paths for this machine before loading it:
     P=~/Library/LaunchAgents/com.barklee.fcdp-bridge.plist
     sed "s|/Users/barkleesanders/tools/fcdp|$HOME/tools/fcdp|g" \
       <repo>/com.barklee.fcdp-bridge.plist > "$P"
     # ASSERT the substitution actually happened — this is the check that matters:
     grep -q barkleesanders "$P" && echo "STILL HARDCODED - do not load this" || echo "paths ok"
     launchctl load "$P"
   Substitute the real repo path if you cloned elsewhere, and adjust the sed if your
   clone is not at $HOME/tools/fcdp.

   Do NOT use `plutil -lint` as your check here. It validates XML syntax only — it
   returns OK on a plist whose ProgramArguments point at a file that does not exist
   (verified). Likewise `launchctl load` and `launchctl list` succeed for a plist that
   can never run. The only real proof is this:
     test -S /tmp/fcdp.sock && echo "bridge up" || echo "bridge NOT running"
   If that socket does not exist, the bridge is not running regardless of what
   launchctl reported. If port 9871 is taken, change PORT in BOTH bridge.mjs and
   extension/background.js.

4. STOP. This step is mine, not yours — you cannot automate it and should not try.
   `--load-extension` is inert on Chrome 149+, and the CDP loadUnpacked path needs
   --remote-debugging-port, which Chrome 136+ refuses on the default profile. Walk me
   through it and wait:
     a. Open chrome://extensions
     b. Toggle Developer mode ON (top right)
     c. Click "Load unpacked" and select the `extension/` folder in the repo
   This is one-time. Chrome records it in Secure Preferences and reloads it on every
   launch as long as that folder keeps existing.

5. Verify for real. Run `~/tools/fcdp/fcdp tabs`. A working install prints actual
   integer tab IDs from my live browser. If it prints nothing, errors, or you cannot
   run it, say the setup FAILED and show me bridge.log — do not report success from
   "the bridge started" alone, and do not infer it worked from the absence of an error.

6. Prove it end to end: `~/tools/fcdp/fcdp open https://example.com` then
   `~/tools/fcdp/fcdp text` and show me the page text you got back.

Then tell me: which tab IDs you saw, and one command I should try next. Note that only
one debugger client can attach per tab, so if a tab is already driven by DevTools or
another extension, fcdp will refuse it — use a fresh tab.
```

## Components
- `extension/` — MV3 extension (`"debugger"` perm). Service worker connects OUT to the
  bridge over `ws://127.0.0.1:9871`, runs CDP via `chrome.debugger`, forwards events.
- `bridge.mjs` — Node daemon. WebSocket server (extension) + Unix socket `/tmp/fcdp.sock`
  (CLI), 4-byte-LE-length + JSON framing. Relays CLI ⇄ extension, fans events to subscribers.
- `fcdp` — Python 3 CLI.
- `tools/chrome-launch/chrome-launch` — macOS launcher and auditor: starts or restarts Chrome through
  LaunchServices and tells you whether the running browser was launched in a way that will wipe its
  extensions (see "Starting Chrome" below).
- `tools/watchdog/` — external liveness watchdog for macOS, with launch-integrity detectors.

## Run
```bash
node ~/tools/fcdp/bridge.mjs &          # or the launchd plist (see INTEGRATE.md)
# load the extension once (see INTEGRATE.md — `--load-extension` is BLOCKED on Chrome 149;
# use chrome://extensions → Developer mode → Load unpacked → ~/tools/fcdp/extension)
fcdp tabs                               # list tabs -> tabId
```

## Commands — ONE tool for everything (tabId optional; omit to use the last `fcdp open`ed tab)
```
# tabs / nav
fcdp tabs [--profile <p>]       list tabs (each row tagged with its profile)
fcdp profiles                   list connected profiles (label, conn, tab count)
fcdp label <conn> <Profile N>   one-time setup: persist a profile label on a connection
fcdp open <url> [--bg] [--profile <p>]
                                open a NEW tab (cached active). Uses chrome.tabs after the
                                extension is reloaded; else window.open (userGesture) — no reload needed
fcdp nav  [tab] <url>           Page.navigate
fcdp close [tab]                close the tab
# read
fcdp read [tab]                 interactive-element outline (role/text/@x,y) + title/url
fcdp text [tab]                 page innerText
fcdp find [tab] "<css|text>"    matching elements -> tag,text,center x,y
fcdp shot [tab] [file.png]      screenshot (Page.captureScreenshot)
# interact  (real trusted input events via Input.* + Runtime.evaluate)
fcdp click [tab] <css|text|x,y> click element (by selector / visible text) or coords
fcdp type  [tab] "<text>"       type at focus (Input.insertText)
fcdp fill  [tab] <css> "<val>"  set an input's value (React-safe)
fcdp key   [tab] <Key>          Enter/Tab/Escape/ArrowDown/...
fcdp scroll [tab] <up|down|left|right> [n]
fcdp js   [tab] "<code>"        Runtime.evaluate
fcdp wait [tab] "<jsExpr>" [ms] poll until truthy
# advanced CDP commands (the 4 capabilities ccb cannot do)
fcdp pdf [tab] [out.pdf]        Page.printToPDF -> real PDF
fcdp intercept [tab] [secs]     Fetch.enable + reload; log+continue paused requests
fcdp throttle [tab]             Network.emulateNetworkConditions Slow-3G
fcdp trace [tab] [out.json]     Tracing.start/end -> trace file
fcdp raw [tab] <CDP.Method> ['<json>']     any page-target CDP call
FCDP_CDP_URL=http://127.0.0.1:9222 \
  fcdp raw --browser Browser.getVersion    browser-target call in direct mode
fcdp attach|detach [tab]
```
This is the everyday driver (open/read/find/click/type/fill/...) plus four advanced
capabilities on the real Default profile. Chrome's extension transport still has
the privileged-domain ceiling documented below.
`raw` is the escape hatch for everything else, e.g.:
```bash
fcdp raw <tabId> Emulation.setDeviceMetricsOverride '{"width":390,"height":844,"deviceScaleFactor":3,"mobile":true}'
fcdp raw <tabId> Runtime.evaluate '{"expression":"navigator.userAgent","returnByValue":true}'
```

## Multiple Chrome profiles

The extension can be loaded in more than one Chrome profile at the same time.
Each profile's instance connects to the same bridge, and the bridge can drive
tabs in any of them — so a work profile and a personal profile can both be
scripted without restarting Chrome or moving windows around.

**Set up each profile once:**

1. In the profile's own window, repeat the Load unpacked step from the quick
   start: chrome://extensions → Developer mode ON → **Load unpacked** → select
   the same `extension/` folder. (Load it in every profile you want to drive;
   profiles without the extension are simply not visible to the bridge.)
2. Run `fcdp profiles`. It lists one row per connected profile — a connection
   number, its label (or `(unlabeled)`), a tab count, and a sample of its
   tabs, which is how you tell the connections apart.
3. Label each connection with its Chrome profile **directory name** — the
   folder name under Chrome's user-data directory (`Default`, `Profile 1`,
   `Profile 2`, …):

   ```bash
   fcdp label 1 "Profile 1"
   fcdp label 2 "Profile 2"
   ```

   The label is stored in that profile by the extension itself, so it
   survives restarts and is reported again on every connect — labeling is a
   one-time step. The bridge refuses a second live connection claiming a
   label that is already in use, so a mislabeled profile fails loudly
   instead of silently receiving another profile's commands.

**Target a profile with `--profile`:**

```bash
fcdp tabs --profile "Profile 2"     # only that profile's tabs
fcdp open --profile p2 https://example.com
```

Values can be the directory name (`"Profile 2"`), the shorthand `p2`, or
`personal` for Profile 1. Commands that take a tabId (`nav`, `click`, `js`, …)
need no flag: tab IDs are unique across profiles and the bridge routes each
one to the profile that owns the tab. `fcdp tabs` with no flag lists every
profile's tabs merged, each row tagged with its profile label.

**The default is deterministic:** `fcdp open` with no `--profile` always
creates the tab in **Profile 1** — never in whichever profile's window was
last active. Name another profile explicitly when you want a different one.

`--profile` applies only to the bridge transport. The direct-CDP and pipe
transports each front a single browser, so they reject `--profile` instead
of silently ignoring it.

> **Never alias a profile directory.** Do not symlink one profile
> directory to another name — for example pointing `Default` at
> `Profile 1` so older scripts that hardcode `Default` keep working.
> Chrome scans the user-data directory at startup and registers *every*
> directory it finds there as a separate launchable profile, so an alias
> mounts the same profile data twice, as two logical profiles sharing one
> set of files. The symptoms are confusing rather than loud: a profile
> picker you never enabled, two extension connections claiming the same
> label (the bridge rejects the duplicate), windows and sessions that
> look scrambled. If a tool needs a specific profile, pin its real
> directory name instead (`--profile-directory="Profile 1"`,
> `fcdp open --profile p1`). This bit us in production on 2026-11-15;
> the fix was to delete the alias entirely and pin the real name
> everywhere.

### Privileged and browser-level domains

Stock Chrome intentionally limits the domains available through the extension
`chrome.debugger` API. The real Default-profile transport therefore remains the
safe, logged-in mode with Chrome's published ceiling; an extension cannot remove
that browser security boundary.

For Browser, SystemInfo, Tethering, Extensions, and other privileged domains,
point fcdp at Chrome for Testing or Chrome launched with a separate
`--user-data-dir` and a remote-debugging port, then use `raw --browser` when the
method belongs to the browser target:

```bash
export FCDP_CDP_URL=http://127.0.0.1:9222
fcdp raw --browser Browser.getVersion
fcdp raw --browser SystemInfo.getInfo
fcdp raw <pageTargetId> Schema.getDomains
```

Chrome also grants some unsafe-operation handlers only over
`--remote-debugging-pipe`. fcdp provides a persistent isolated-profile pipe bridge:

```bash
./fcdp-pipe start
export FCDP_PIPE_SOCKET=/tmp/fcdp-pipe.sock
fcdp tabs
fcdp raw --browser PWA.getOsAppState \
  '{"manifestId":"https://example.invalid/manifest.json"}'
./fcdp-pipe stop
```

The pipe is deliberately local-only: its Unix socket is mode `0600` and its
profile is mode `0700`. A process running as your macOS user can fully control
that isolated browser, so do not expose or relay the socket to another account.

This profile starts empty at `~/.cache/fcdp-pipe-profile`; it never copies or
opens the real Default profile. `tools/repro/fcdp-unrestricted-domains/run.sh`
measures port mode and `run-pipe.sh` measures pipe mode against all requested
domains with positive and negative controls.

`run-all.sh` reports the cross-runtime union without treating method-not-found as
success. The verified 2026-08-23 matrix is **30/30**:

- Chrome 151 remote-debugging port and pipe cover 28 domains. Pipe adds PWA; port
  retains Tethering.
- Official Chrome for Testing 154.0.8020.2 headless shell adds
  `HeadlessExperimental`.
- Official Linux ChromiumOS Full snapshot 1684555 adds `SmartCardEmulation`, which
  Chromium omits from macOS builds.

Install and start the ChromeOS-only transport with Apple's `container` runtime:

```bash
./fcdp-chromeos install
./fcdp-chromeos start
export FCDP_CDP_URL="$(./fcdp-chromeos endpoint)"
fcdp tabs
fcdp raw <pageTargetId> SmartCardEmulation.enable
./fcdp-chromeos verify
./fcdp-chromeos stop
```

The launcher pins and SHA-256-verifies the official 1684555 artifact, mounts the
Chrome binary read-only, and uses a tmpfs profile. A managed host relay binds only
to `127.0.0.1` and forwards raw TCP to the container's private IPv4 address; this
avoids Apple container's published-port proxy while keeping CDP off the LAN. It
never opens or copies the real Default profile. The first install downloads about
304 MB and extracts about 907 MB.

The launcher remembers the first free loopback host port in the 9333-9399 range,
so another local app cannot block startup by owning 9333. Set
`FCDP_CHROMEOS_PORT=<port>` when a fixed port is required; startup fails closed if
that explicit port is occupied.

The complete matrix is:

```bash
npm test
# or: tools/repro/fcdp-unrestricted-domains/run-all.sh /tmp/fcdp-domain-matrix.json
```

The real Default Chrome extension remains the logged-in everyday transport. It is
wire-compatible with this CLI release, but Chrome's `chrome.debugger` security
boundary still applies there. The isolated port, pipe, headless-shell, and ChromeOS
transports add handlers that an extension cannot enable on the Default profile.

Direct and extension modes use different active-tab cache files, so switching
transports cannot silently target an id from the other browser. An explicit
`FCDP_TAB_CACHE` still overrides both for isolated jobs.

## Starting Chrome: never exec the binary from SSH (macOS)

If your unpacked extension keeps "disappearing" and Developer mode keeps turning itself off, the
cause is very likely how Chrome gets launched, not the extension.

**Mechanism.** Chrome keeps hashes of its protected ("tracked") preferences encrypted under the
"Chrome Safe Storage" key in the login Keychain. A Chrome browser process started from an SSH
session — `nohup ".../Contents/MacOS/Google Chrome" ... &`, `subprocess.Popen([CHROME, ...])`, a
cron wrapper — cannot read that key (securityd answers `CSSMERR_CSP_NO_USER_INTERACTION`). Chrome
then treats every protected preference as tampered and **resets it within about two seconds of
launch**: `extensions.settings` (every extension registration in every profile that loads, not just
fcdp) and `extensions.ui.developer_mode` are wiped, and the profile stamps
`prefs.preference_reset_time`. A keyless Chrome also cannot save cookies, so site sign-ins die at
the next restart. The wipe lands when a keyless run follows a normal GUI-session run.

Measured on macOS with Chrome 158 (2026-11-30): reproduced 3 of 3 on a scratch profile; `open` from
the same SSH session did **not** trigger it (LaunchServices starts Chrome inside the GUI login
session); a GUI-session launch with `--use-mock-keychain` (wrong key) **did** — so the variable is
Keychain-key availability, not SSH as such. Chromium changed this on main on 2026-11-20
([d893ff2b42](https://github.com/chromium/chromium/commit/d893ff2b42b6c7ebd5df541546a4621eddeeb4eb),
"Treat undecryptable encrypted hashes as missing"); builds that predate it reset instead.

**The rule.** Start, restart, or poke your real Chrome only through LaunchServices:

```bash
tools/chrome-launch/chrome-launch --profile-directory="Profile 1"   # start, or hand args to the running instance
tools/chrome-launch/chrome-launch --check      # 0 GUI session · 3 KEYLESS · 4 not running · 5 could not measure
tools/chrome-launch/chrome-launch --restart    # quit + relaunch through LaunchServices, then --check
open -a "Google Chrome"                         # the same safe path by hand
```

Never exec the Chrome binary for the real profile from SSH, cron, or any background session —
whatever the reason ("I need the pid": read it with `pgrep` afterwards). A binary exec with its own
`--user-data-dir` (scratch profile, headless render, a debug instance) does not touch the real
profile and is outside the rule. Exit 5 from `--check` means *unmeasured*; never read it as a pass.

**Recognising a wipe.** `prefs.preference_reset_time` in the profile's `Secure Preferences` has
moved; wiped extensions leave husk entries in `extensions.settings` with no `location` key; and the
unified log carries one line per keyless launch:

```bash
/usr/bin/log show --last 2h --predicate 'process == "Google Chrome" AND subsystem == "com.apple.securityd" AND category == "integrity" AND eventMessage CONTAINS "denying access"'
```

The watchdog logs both events for you (`PREF-RESET`, `KEYLESS-CHROME`) — see `tools/watchdog/README.md`.
If `--check` reports KEYLESS: do not exec the binary again, run `chrome-launch --restart`, then
re-do **Load unpacked** once. Expect one full sign-out on that restart; cookies persist afterwards.
The fixture test for all of this is `tools/repro/launch-guard/run.sh`.

## Load caveat & integration
`--load-extension` is silently ignored on Chrome 149 — load once via **Load unpacked**.
Full runbook, launchd setup, and the per-tab single-debugger constraint: **`INTEGRATE.md`**.
Verified capability proof: **`proof/PROOF.md`**.

## fcdp vs ccb (short)
| | fcdp (this) | ccb (Claude's ext) |
|---|---|---|
| CDP surface | real-profile extension plus isolated runtimes for the verified 30-domain union | 17 curated tools |
| consent gate | none (ours) | per-action prompt |
| protocol stability | breaks only if Chrome changes `chrome.debugger` (rare) | rides Anthropic's private protocol (app updates can break) |
| coexistence | both use `chrome.debugger`; conflict per-tab; both show the debug infobar | ″ |
