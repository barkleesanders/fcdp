#!/usr/bin/env node

// fcdp bridge daemon — MULTI-PROFILE (2026-07-08).
//   - WebSocketServer on 127.0.0.1:<PORT> : one fcdp extension per Chrome PROFILE
//     connects here. The bridge now tracks ALL connected profiles at once (not a
//     single socket), so `fcdp` can drive tabs in ANY loaded profile.
//   - Unix-domain server at /tmp/fcdp.sock  : the `fcdp` CLI connects here.
// Framing on the Unix socket: 4-byte little-endian length prefix + JSON body.
//
// Routing model:
//   * Meta.listTabs (no tabId)  -> BROADCAST to every profile, MERGE the tab lists
//     back to the CLI as one result. Tab ids are globally unique across profiles.
//     Each merged tab is tagged with its owning connection's profile label.
//   * command WITH a tabId      -> route to the profile that OWNS that tab (learned
//     from listTabs replies, hello.attached, CDP events, and prior routes). If the
//     owner is unknown, RACE the command to all profiles and return the one success
//     (exactly one profile has the tab; the rest error), caching the winner.
//   * no-tabId meta (Meta.createTab, ...) -> route to the ACTIVE profile (the one
//     whose window currently holds an active tab), else the first connected profile
//     — UNLESS the request carries `profile`, in which case it routes to the
//     connection that claimed that label, or errors if none did.
//
// Profile labels (2026-11-15): each extension instance persists its Chrome
// directory name ("Profile 1", "Profile 2", ...) and reports it in hello. The
// bridge records one label per connection and REJECTS a duplicate claim from a
// second live connection (a mislabeled profile must fail loud, never silently
// receive another profile's commands). Unlabeled connections serve tab-owned
// commands but are never a profile target; the CLI's create/open path always
// names a profile explicitly (default "Profile 1").
//
// CLI -> bridge frames (JSON):
//   {id, tabId, method, params, profile?}  run a CDP command (or Meta.* op)
//   {op:"subscribe", filter:[...], tabId} route matching events to THIS socket
//   {op:"unsubscribe"}                    stop routing events
//   {op:"listProfiles", id}               connection table (labels, tab samples)
//   {op:"setLabel", id, conn, label}      ask one connection's extension to
//                                         persist a profile label (setup only)
// bridge -> CLI frames:
//   {id, result} | {id, error}           command reply
//   {event:"Domain.method", tabId, params} pushed CDP event (to subscribers)

import fs from 'node:fs';
import net from 'node:net';
import { WebSocketServer } from 'ws';


// Profile attestation: enforced by an external guard that runs in a
// TCC-cleared shell context. This launchd bridge process gets EPERM
// scanning ~/Library/Application Support, so the bridge does not census
// profile files itself; the external guard is the hard gate.

const PORT = Number(process.env.FCDP_BRIDGE_PORT || 9871);
const SOCK = process.env.FCDP_BRIDGE_SOCK || '/tmp/fcdp.sock';
let ownedSocketInode = null;

const conns = new Set(); // Set<WebSocket> — one per connected profile
const connTabs = new Map(); // WebSocket -> Set<tabId> owned by that profile
const connLabel = new Map(); // WebSocket -> profile label claimed in hello (or null)
const connTabDetails = new Map(); // WebSocket -> last listTabs detail rows for that profile
const tabOwner = new Map(); // tabId -> WebSocket that owns it
let activeConn = null; // profile whose window last reported an active tab
const pending = new Map(); // extId -> {kind, ...} outstanding ext request
const subscribers = new Set(); // Set<net.Socket> currently receiving events
let nextId = 1;
let connSeq = 0;

function nowTag() {
  return new Date().toISOString().slice(11, 23);
}
function log(...a) {
  console.log(nowTag(), ...a);
}

function ownerSet(ws, tabId) {
  if (tabId == null) return;
  let s = connTabs.get(ws);
  if (!s) {
    s = new Set();
    connTabs.set(ws, s);
  }
  s.add(tabId);
  tabOwner.set(tabId, ws);
}
function ownerOf(tabId) {
  const ws = tabOwner.get(tabId);
  return ws && ws.readyState === 1 ? ws : null;
}
function labelOf(ws) {
  return connLabel.get(ws) || `unlabeled#${ws._id}`;
}
function connByLabel(label) {
  for (const ws of liveConns()) if (connLabel.get(ws) === label) return ws;
  return null;
}
function liveConns() {
  return [...conns].filter((c) => c.readyState === 1);
}
function defaultConn() {
  if (activeConn && activeConn.readyState === 1) return activeConn;
  return liveConns()[0] || null;
}

// ---- extension WebSocket server ------------------------------------------
const wss = new WebSocketServer({ host: '127.0.0.1', port: PORT });
wss.on('error', (error) => {
  console.error(`bridge startup refused on 127.0.0.1:${PORT}: ${error.message}; existing socket untouched`);
  process.exit(1);
});
wss.on('listening', () =>
  log(`bridge WS listening on ws://127.0.0.1:${PORT} (multi-profile; waiting for extensions)`),
);
wss.on('connection', (sock) => {
  sock._id = ++connSeq;
  conns.add(sock);
  sock._lastRx = Date.now();
  log(`ext#${sock._id} connected (${conns.size} profile(s) live)`);
  log('profile attestation: enforced by external guard (bridge has no TCC access to profile files)');
  sock.on('message', (buf) => {
    let msg;
    try {
      msg = JSON.parse(buf.toString());
    } catch {
      return;
    }
    sock._lastRx = Date.now();
    onExtMessage(sock, msg);
  });
  sock.on('close', (code, reason) => {
    conns.delete(sock);
    const s = connTabs.get(sock);
    if (s) {
      for (const t of s) if (tabOwner.get(t) === sock) tabOwner.delete(t);
      connTabs.delete(sock);
    }
    connLabel.delete(sock);
    connTabDetails.delete(sock);
    if (activeConn === sock) activeConn = null;
    log(`ext#${sock._id} disconnected code=${code} reason=${JSON.stringify(String(reason || ''))} (${conns.size} left)`);
  });
  sock.on('error', (e) => { log(`ext#${sock._id} socket error: ${e && e.message}`); });
});

function onExtMessage(ws, msg) {
  if (msg.hello) {
    const claimed = typeof msg.profileLabel === 'string' && msg.profileLabel ? msg.profileLabel : null;
    if (claimed) {
      const holder = connByLabel(claimed);
      if (holder && holder !== ws) {
        // Duplicate label: two live profiles claiming one identity. Refuse the
        // claim — this connection stays unlabeled so profile-targeted commands
        // can never reach the wrong profile through it.
        log(`ext#${ws._id} hello REJECTED label "${claimed}" — already held by ext#${holder._id}; connection stays unlabeled`);
        connLabel.set(ws, null);
      } else {
        connLabel.set(ws, claimed);
        log(`ext#${ws._id} hello; profile label: ${claimed}; attached tabs:`, msg.attached);
      }
    } else {
      if (!connLabel.has(ws)) connLabel.set(ws, null);
      log(`ext#${ws._id} hello; no profile label; attached tabs:`, msg.attached);
    }
    if (Array.isArray(msg.tabSample)) {
      connTabDetails.set(ws, msg.tabSample.map((t) => ({ url: t.url, title: t.title, windowId: t.windowId })));
    }
    if (Array.isArray(msg.attached)) for (const t of msg.attached) ownerSet(ws, t);
    return;
  }
  if (msg.ping) {
    try { ws.send(JSON.stringify({ pong: true })); } catch {}
    return;
  }
  if (msg.event) {
    if (msg.tabId != null) ownerSet(ws, msg.tabId);
    fanoutEvent(msg);
    return;
  }
  if (msg.id == null) return;
  const p = pending.get(msg.id);
  if (!p) return;
  pending.delete(msg.id);

  if (p.kind === 'single') {
    if (p.tabId != null) ownerSet(ws, p.tabId);
    if (p.method === 'Meta.setProfileLabel' && msg.result && msg.result.profileLabel) {
      const holder = connByLabel(msg.result.profileLabel);
      if (!holder || holder === ws) {
        connLabel.set(ws, msg.result.profileLabel);
        log(`ext#${ws._id} labeled "${msg.result.profileLabel}" via Meta.setProfileLabel`);
      }
    }
    if (p.method === 'Meta.createTab' && msg.result && msg.result.tabId != null) {
      ownerSet(ws, msg.result.tabId);
      activeConn = ws;
    }
    frameSend(p.cliSock, { id: p.cliId, result: msg.result, error: msg.error });
    return;
  }
  if (p.kind === 'agg') {
    const agg = p.agg;
    if (msg.result && Array.isArray(msg.result.tabs)) {
      connTabDetails.set(ws, msg.result.tabs.map((t) => ({ tabId: t.tabId, url: t.url, title: t.title, windowId: t.windowId })));
      for (const t of msg.result.tabs) {
        agg.tabs.push({ ...t, profile: labelOf(ws) });
        ownerSet(ws, t.tabId);
        if (t.active) activeConn = ws;
      }
      if (Array.isArray(msg.result.attached)) agg.attached.push(...msg.result.attached);
    }
    agg.remaining--;
    if (agg.remaining <= 0) finalizeAgg(agg);
    return;
  }
  if (p.kind === 'race') {
    const agg = p.agg;
    if (!msg.error && msg.result !== undefined && !agg.winner) {
      agg.winner = msg.result;
      ownerSet(ws, agg.tabId);
      activeConn = ws;
    } else if (msg.error) {
      agg.lastErr = msg.error;
    }
    agg.remaining--;
    if (agg.winner || agg.remaining <= 0) finalizeRace(agg);
    return;
  }
}

function finalizeAgg(agg) {
  if (agg.done) return;
  agg.done = true;
  clearTimeout(agg._timer);
  frameSend(agg.cliSock, { id: agg.cliId, result: { tabs: agg.tabs, attached: agg.attached } });
}
function finalizeRace(agg) {
  if (agg.done) return;
  agg.done = true;
  clearTimeout(agg._timer);
  if (agg.winner !== null && agg.winner !== undefined)
    frameSend(agg.cliSock, { id: agg.cliId, result: agg.winner });
  else
    frameSend(agg.cliSock, {
      id: agg.cliId,
      error: agg.lastErr || { message: `no connected profile owns tab ${agg.tabId}` },
    });
}

function fanoutEvent(msg) {
  for (const s of subscribers) {
    const flt = s._fcdpFilter;
    const tab = s._fcdpTab;
    if (tab != null && msg.tabId !== tab) continue;
    if (flt?.length && !flt.includes(msg.event)) continue;
    frameSend(s, { event: msg.event, tabId: msg.tabId, targetId: msg.targetId, params: msg.params });
  }
}

// ---- Unix-domain server for the CLI --------------------------------------
const unix = net.createServer((sock) => {
  let buf = Buffer.alloc(0);
  sock.on('data', (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    while (buf.length >= 4) {
      const n = buf.readUInt32LE(0);
      if (buf.length < 4 + n) break;
      const body = buf.subarray(4, 4 + n);
      buf = buf.subarray(4 + n);
      let req;
      try {
        req = JSON.parse(body.toString());
      } catch {
        continue;
      }
      onCliMessage(sock, req);
    }
  });
  sock.on('close', () => {
    subscribers.delete(sock);
  });
  sock.on('error', () => {
    subscribers.delete(sock);
  });
});
unix.on('error', (error) => {
  console.error(`bridge Unix socket startup failed: ${error.message}`);
  process.exit(1);
});
// Win the TCP bind before touching the shared Unix pathname. A duplicate
// daemon must never unlink the socket of the bridge extensions still use.
wss.once('listening', async () => {
  try {
    await new Promise((resolve, reject) => {
      const probe = net.connect(SOCK);
      probe.once('connect', () => {
        probe.destroy();
        reject(new Error(`a live bridge already owns ${SOCK}`));
      });
      probe.once('error', (error) => {
        if (error.code === 'ENOENT') return resolve();
        if (error.code !== 'ECONNREFUSED') return reject(error);
        // Only a proven stale socket may be removed; never a regular file.
        if (!fs.lstatSync(SOCK).isSocket()) return reject(new Error(`${SOCK} is not a socket`));
        fs.unlinkSync(SOCK);
        resolve();
      });
    });
    unix.listen(SOCK, () => {
      ownedSocketInode = fs.statSync(SOCK).ino;
      log(`bridge Unix socket at ${SOCK}`);
    });
  } catch (error) {
    console.error(`bridge startup refused: ${error.message}`);
    process.exit(1);
  }
});

function onCliMessage(sock, req) {
  if (req.op === 'subscribe') {
    sock._fcdpFilter = req.filter || [];
    sock._fcdpTab = req.tabId != null ? req.tabId : null;
    subscribers.add(sock);
    return frameSend(sock, { ok: true });
  }
  if (req.op === 'unsubscribe') {
    subscribers.delete(sock);
    return frameSend(sock, { ok: true });
  }
  if (req.op === 'listProfiles') {
    // Answered by the bridge itself from its connection table — no extension
    // round-trip. tabSample comes from hello / the last listTabs per profile.
    const profiles = liveConns().map((ws) => ({
      conn: ws._id,
      label: connLabel.get(ws) || null,
      tabCount: (connTabs.get(ws) || new Set()).size,
      tabSample: (connTabDetails.get(ws) || []).slice(0, 5),
    }));
    return frameSend(sock, { id: req.id, result: { profiles } });
  }
  if (req.op === 'setLabel') {
    const target = liveConns().find((ws) => ws._id === req.conn);
    if (!target)
      return frameSend(sock, { id: req.id, error: { message: `no live connection #${req.conn} (see listProfiles)` } });
    const holder = connByLabel(req.label);
    if (holder && holder !== target)
      return frameSend(sock, { id: req.id, error: { message: `label "${req.label}" already held by connection #${holder._id}` } });
    return relay(target, sock, { id: req.id, method: 'Meta.setProfileLabel', params: { label: req.label } });
  }

  const cliId = req.id;
  if (liveConns().length === 0) {
    return frameSend(sock, {
      id: cliId,
      error: {
        message:
          'no extension connected to bridge — is the fcdp extension loaded in at least one Chrome profile and is Chrome running?',
      },
    });
  }

  // Broadcast tab listing across every profile, merged into one reply —
  // or, with an explicit profile, just that profile's tabs.
  if (req.method === 'Meta.listTabs') {
    if (req.profile) {
      const target = connByLabel(req.profile);
      if (!target)
        return frameSend(sock, {
          id: cliId,
          error: { message: `no connected profile labeled "${req.profile}" (run \`fcdp profiles\`)` },
        });
      return broadcastListTabs(sock, cliId, [target]);
    }
    return broadcastListTabs(sock, cliId);
  }

  // Child/OOPIF target (no tabId) — route like meta to default profile.
  if (req.targetId != null && req.tabId == null) {
    const target = defaultConn();
    if (!target)
      return frameSend(sock, { id: cliId, error: { message: 'no connected profile available' } });
    return relay(target, sock, req);
  }

  // Command targeting a specific tab -> route to the owning profile.
  if (req.tabId != null) {
    const owner = ownerOf(req.tabId);
    if (owner) return relay(owner, sock, req);
    return raceRoute(sock, req); // owner unknown -> try all, return the one success
  }

  // No-tabId meta command (Meta.createTab, ...) -> the explicitly named
  // profile when the request carries one, else active/first profile.
  if (req.profile) {
    const target = connByLabel(req.profile);
    if (!target)
      return frameSend(sock, {
        id: cliId,
        error: { message: `no connected profile labeled "${req.profile}" (run \`fcdp profiles\`)` },
      });
    return relay(target, sock, req);
  }
  const target = defaultConn();
  if (!target)
    return frameSend(sock, { id: cliId, error: { message: 'no connected profile available' } });
  return relay(target, sock, req);
}

function relay(ws, cliSock, req) {
  const extId = nextId++;
  pending.set(extId, {
    kind: 'single',
    cliSock,
    cliId: req.id,
    ws,
    tabId: req.tabId,
    method: req.method,
  });
  const payload = { id: extId, tabId: req.tabId, targetId: req.targetId, method: req.method, params: req.params || {} };
  ws.send(
    JSON.stringify(payload),
  );
  setTimeout(() => {
    if (pending.has(extId)) {
      pending.delete(extId);
      frameSend(cliSock, { id: req.id, error: { message: 'timeout waiting for extension reply' } });
    }
  }, 60000);
}

function broadcastListTabs(cliSock, cliId, only = null) {
  const targets = only || liveConns();
  const agg = { cliSock, cliId, remaining: targets.length, tabs: [], attached: [], done: false };
  agg._timer = setTimeout(() => finalizeAgg(agg), 6000);
  for (const ws of targets) {
    const extId = nextId++;
    pending.set(extId, { kind: 'agg', agg, ws });
    ws.send(JSON.stringify({ id: extId, method: 'Meta.listTabs', params: {} }));
  }
}

function raceRoute(cliSock, req) {
  const targets = liveConns();
  const agg = {
    cliSock,
    cliId: req.id,
    remaining: targets.length,
    winner: null,
    lastErr: null,
    done: false,
    tabId: req.tabId,
  };
  agg._timer = setTimeout(() => finalizeRace(agg), 60000);
  for (const ws of targets) {
    const extId = nextId++;
    pending.set(extId, { kind: 'race', agg, ws, tabId: req.tabId });
    ws.send(
      JSON.stringify({ id: extId, tabId: req.tabId, targetId: req.targetId, method: req.method, params: req.params || {} }),
    );
  }
}

function frameSend(sock, obj) {
  try {
    const body = Buffer.from(JSON.stringify(obj));
    const hdr = Buffer.alloc(4);
    hdr.writeUInt32LE(body.length, 0);
    sock.write(Buffer.concat([hdr, body]));
  } catch {}
}

function shutdown() {
  try {
    if (ownedSocketInode !== null && fs.lstatSync(SOCK).ino === ownedSocketInode) fs.unlinkSync(SOCK);
  } catch {}
  process.exit(0);
}
process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);

// Liveness sweep (2026-11-22, after the silent-wedge outage): the bridge used
// to keep half-open extension sockets forever and log nothing when a client
// vanished, so a wedged Chrome looked identical to a quiet one. Any extension
// message (incl. its ~20s app ping) refreshes _lastRx; a connection silent
// for >90s is terminated and logged, and a health line lands every 5 minutes
// so silence itself is diagnosable from this log.
setInterval(() => {
  const now = Date.now();
  for (const s of [...conns]) {
    const silentMs = now - (s._lastRx || now);
    if (silentMs > 90000) {
      log(`ext#${s._id} stale: no traffic for ${Math.round(silentMs / 1000)}s; terminating`);
      try { s.terminate(); } catch {}
    }
  }
}, 30000);
setInterval(() => {
  const labels = [...conns].map((s) => connLabel.get(s) || `unlabeled#${s._id}`);
  log(`health: conns=${conns.size} profiles=[${labels.join(', ')}]`);
}, 300000);
