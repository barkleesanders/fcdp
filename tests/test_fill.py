"""Tests for `fcdp fill`. No browser needed.

fcdp is run as a subprocess with FCDP_PIPE_SOCKET pointing at a fake bridge: a Unix
socket server speaking the same 4-byte little-endian length-prefixed JSON frames as
the real one. Most tests answer Runtime.evaluate with canned replies, so they run
anywhere Python 3 does. The DOM tests additionally evaluate the real _FILL code in
Node against a tiny fake DOM whose value setters throw "Illegal invocation" on the
wrong element type, as Chrome's do; they are skipped when `node` is not installed.

Run: python3 -m unittest discover -s tests -p 'test_fill.py' -v
"""
import json
import os
import random
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FCDP = os.path.join(ROOT, "fcdp")
NODE = shutil.which("node")
SECRET = "s3cr3t-Fill-VALUE"

# A fake DOM, just enough for _FILL. Setters check the receiver's type the way
# Chrome's WebIDL bindings do, so the pre-fix code (HTMLInputElement's setter on a
# <select>) throws here exactly as it did in the browser.
NODE_PRELUDE = r"""
const window = globalThis;
function brand(self, C) { if (!(self instanceof C)) throw new TypeError("Illegal invocation"); }
class Element {
  constructor(tag) { this.tagName = tag; this.events = []; this.focused = false; }
  focus() { this.focused = true; }
  dispatchEvent(e) { this.events.push(e.type); return true; }
}
class HTMLInputElement extends Element {
  constructor() { super("INPUT"); this._v = ""; }
  get value() { brand(this, HTMLInputElement); return this._v; }
  set value(v) { brand(this, HTMLInputElement); this._v = String(v); }
}
class HTMLTextAreaElement extends Element {
  constructor() { super("TEXTAREA"); this._v = ""; }
  get value() { brand(this, HTMLTextAreaElement); return this._v; }
  set value(v) { brand(this, HTMLTextAreaElement); this._v = String(v); }
}
class HTMLSelectElement extends Element {
  constructor(values, selected) {
    super("SELECT"); this.options = values.map(v => ({ value: v })); this.selectedIndex = selected;
  }
  get value() { brand(this, HTMLSelectElement); return this.selectedIndex < 0 ? "" : this.options[this.selectedIndex].value; }
  set value(v) { brand(this, HTMLSelectElement); this.selectedIndex = this.options.findIndex(o => o.value === String(v)); }
}
Object.assign(window, { HTMLInputElement, HTMLTextAreaElement, HTMLSelectElement });
const els = {
  name: new HTMLInputElement(),
  notes: new HTMLTextAreaElement(),
  color: new HTMLSelectElement(["red", "green", "blue"], 0),
  box: new Element("DIV"),
};
const map = {
  "#name": els.name, "#notes": els.notes, "#color": els.color, "#box": els.box,
  '[data-fcdp-ref="1"]': els.name, '[data-fcdp-ref="2"]': els.color,
  '[data-fcdp-ref="3"]': els.notes,
};
const document = {
  querySelector(sel) {
    if (sel.startsWith("!")) throw new SyntaxError("'" + sel + "' is not a valid selector.");
    return map[sel] || null;
  },
};
let out;
try {
  out = { value: eval(require("fs").readFileSync(0, "utf8")) };
} catch (e) {
  out = { exception: String(e && e.message || e) };
}
out.state = {
  name: els.name._v, notes: els.notes._v, color: els.color.value,
  colorIndex: els.color.selectedIndex,
  events: { name: els.name.events, notes: els.notes.events, color: els.color.events },
};
process.stdout.write(JSON.stringify(out));
"""


class FakeBridge:
    """Unix-socket server answering fcdp's length-prefixed JSON frames.

    `handler(msg)` returns the reply body (without the id); the id is copied in.
    Every received frame is kept in `self.received`."""

    def __init__(self, path, handler):
        self.path = path
        self.handler = handler
        self.received = []
        self.srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.srv.bind(path)
        self.srv.listen(4)
        self.srv.settimeout(0.2)
        self._stop = threading.Event()
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while not self._stop.is_set():
            try:
                c, _ = self.srv.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            with c:
                self._conn(c)

    def _conn(self, c):
        buf = b""
        c.settimeout(10)
        while True:
            while len(buf) < 4 or len(buf) < 4 + struct.unpack("<I", buf[:4])[0]:
                try:
                    d = c.recv(65536)
                except OSError:
                    return
                if not d:
                    return
                buf += d
            n = struct.unpack("<I", buf[:4])[0]
            msg = json.loads(buf[4:4 + n].decode("utf-8"))
            buf = buf[4 + n:]
            self.received.append(msg)
            reply = dict(self.handler(msg))
            reply["id"] = msg.get("id")
            body = json.dumps(reply).encode("utf-8")
            c.sendall(struct.pack("<I", len(body)) + body)

    def close(self):
        self._stop.set()
        self.srv.close()
        self.thread.join(2)


def value_reply(value):
    return {"result": {"result": {"type": "object", "value": value}}}


def exception_reply(text):
    return {"result": {
        "result": {"type": "object", "subtype": "error"},
        "exceptionDetails": {"text": "Uncaught", "exception": {"description": "TypeError: " + text + "\n    at <anonymous>:3:9"}},
    }}


class FillTestBase(unittest.TestCase):
    def setUp(self):
        # Short dir: macOS caps AF_UNIX paths at 104 bytes.
        self.dir = tempfile.mkdtemp(prefix="fcdp")
        self.sock = os.path.join(self.dir, "s")
        # fcdp reads @N refs from /tmp/fcdp-snap-<tab>.json; use an unlikely tab id
        # so a real snap on a developer's machine is never touched.
        self.tab = str(random.randint(900000000, 999999999))
        self.snap = "/tmp/fcdp-snap-%s.json" % self.tab
        self.bridge = None

    def tearDown(self):
        if self.bridge:
            self.bridge.close()
        if os.path.exists(self.snap):
            os.remove(self.snap)
        shutil.rmtree(self.dir, ignore_errors=True)

    def serve(self, handler):
        self.bridge = FakeBridge(self.sock, handler)

    def write_snap(self, refs):
        with open(self.snap, "w") as f:
            json.dump({"tid": self.tab, "url": "about:blank",
                       "items": [{"ref": r, "role": "textbox", "name": "x", "x": 1, "y": 1} for r in refs]}, f)

    def fill(self, target, value=SECRET):
        env = dict(os.environ)
        for k in ("FCDP_CDP_URL", "FCDP_FULL"):
            env.pop(k, None)
        env["FCDP_PIPE_SOCKET"] = self.sock
        env["FCDP_TAB_CACHE"] = os.path.join(self.dir, "tab-cache")
        p = subprocess.run([sys.executable, FCDP, "fill", self.tab, target, value],
                           env=env, capture_output=True, text=True, timeout=60)
        return p

    def evaluations(self):
        return [m for m in self.bridge.received if m.get("method") == "Runtime.evaluate"]

    def assertFailed(self, p, needle):
        self.assertEqual(p.returncode, 1, "stdout=%r stderr=%r" % (p.stdout, p.stderr))
        self.assertEqual(p.stdout, "")
        self.assertIn(needle, p.stderr)
        self.assertTrue(p.stderr.startswith("fcdp fill: "), p.stderr)
        self.assertNotIn(SECRET, p.stderr)

    def assertSucceeded(self, p):
        self.assertEqual(p.returncode, 0, "stdout=%r stderr=%r" % (p.stdout, p.stderr))
        out = json.loads(p.stdout)
        self.assertIs(out["ok"], True)
        self.assertEqual(out["chars"], len(SECRET))
        self.assertNotIn(SECRET, p.stdout + p.stderr)
        return out


class CannedReplyTests(FillTestBase):
    """Python-side handling of every reply shape; needs no JavaScript engine."""

    def test_missing_element_exits_1(self):
        self.serve(lambda m: value_reply({"ok": False, "err": "not found: #missing"}))
        p = self.fill("#missing")
        self.assertFailed(p, "not found: #missing")

    def test_page_exception_exits_1(self):
        self.serve(lambda m: exception_reply("Illegal invocation"))
        p = self.fill("#color")
        self.assertFailed(p, "page code threw: TypeError: Illegal invocation")
        self.assertNotIn("at <anonymous>", p.stderr)

    def test_null_result_exits_1(self):
        self.serve(lambda m: {"result": {"result": {"type": "undefined"}}})
        self.assertFailed(self.fill("#x"), "no result object")

    def test_not_ok_without_message_exits_1(self):
        self.serve(lambda m: value_reply({"ok": "yes"}))
        self.assertFailed(self.fill("#x"), "fill reported failure")

    def test_transport_error_exits_1(self):
        self.serve(lambda m: {"error": {"message": "No tab with given id"}})
        self.assertFailed(self.fill("#x"), "Runtime.evaluate failed: No tab with given id")

    def test_success_prints_json_without_value(self):
        self.serve(lambda m: value_reply({"ok": True, "tag": "input"}))
        out = self.assertSucceeded(self.fill("#name"))
        self.assertEqual(out, {"ok": True, "chars": len(SECRET)})

    def test_ref_success_prints_json_without_value(self):
        self.write_snap([1, 2])
        self.serve(lambda m: value_reply({"ok": True, "tag": "select"}))
        out = self.assertSucceeded(self.fill("@2"))
        self.assertEqual(out, {"ok": True, "ref": 2, "chars": len(SECRET)})

    def test_ref_failure_exits_1(self):
        self.write_snap([1])
        self.serve(lambda m: value_reply({"ok": False, "err": "missing stamp for @1"}))
        self.assertFailed(self.fill("@1"), "missing stamp for @1")

    def test_ref_exception_exits_1(self):
        self.write_snap([2])
        self.serve(lambda m: exception_reply("Illegal invocation"))
        self.assertFailed(self.fill("@2"), "Illegal invocation")

    def test_unknown_ref_exits_1_without_evaluating(self):
        self.write_snap([1])
        self.serve(lambda m: value_reply({"ok": True}))
        self.assertFailed(self.fill("@9"), "unknown ref @9")
        self.assertEqual(self.evaluations(), [])

    def test_no_snap_exits_1(self):
        self.serve(lambda m: value_reply({"ok": True}))
        self.assertFailed(self.fill("@1"), "no snap for tab")

    def test_both_forms_send_the_same_select_aware_code(self):
        self.write_snap([2])
        self.serve(lambda m: value_reply({"ok": True}))
        self.assertSucceeded(self.fill("#color"))
        self.assertSucceeded(self.fill("@2"))
        css, ref = [m["params"]["expression"] for m in self.evaluations()]
        for expr in (css, ref):
            self.assertIn("HTMLSelectElement.prototype", expr)
            self.assertIn(json.dumps(SECRET), expr)
        self.assertTrue(css.endswith('("css","#color",%s)' % json.dumps(SECRET)), css[-80:])
        self.assertTrue(ref.endswith('("ref","2",%s)' % json.dumps(SECRET)), ref[-80:])
        self.assertEqual(css.rsplit("(", 1)[0], ref.rsplit("(", 1)[0])

    def test_usage_error_still_exits_2(self):
        self.serve(lambda m: value_reply({"ok": True}))
        env = dict(os.environ, FCDP_PIPE_SOCKET=self.sock,
                   FCDP_TAB_CACHE=os.path.join(self.dir, "tab-cache"))
        p = subprocess.run([sys.executable, FCDP, "fill", self.tab, "#only"],
                           env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(p.returncode, 2)
        self.assertIn("usage: fcdp fill", p.stderr)


@unittest.skipUnless(NODE, "node not installed; DOM tests need a JavaScript engine")
class FakeDomTests(FillTestBase):
    """Runs the real _FILL code from fcdp against a fake DOM in Node."""

    def setUp(self):
        super().setUp()
        self.prelude = os.path.join(self.dir, "dom.js")
        with open(self.prelude, "w") as f:
            f.write(NODE_PRELUDE)
        self.states = []
        self.serve(self._evaluate)

    def _evaluate(self, msg):
        if msg.get("method") != "Runtime.evaluate":
            return {"error": {"message": "unexpected method %s" % msg.get("method")}}
        p = subprocess.run([NODE, self.prelude], input=msg["params"]["expression"],
                           capture_output=True, text=True, timeout=30)
        out = json.loads(p.stdout)
        self.states.append(out["state"])
        if "exception" in out:
            return exception_reply(out["exception"])
        return value_reply(out.get("value"))

    def test_select_by_css(self):
        p = self.fill_select("#color", "green")
        self.assertEqual(json.loads(p.stdout), {"ok": True, "chars": 5})

    def fill_select(self, target, value="green"):
        p = self.fill(target, value)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertNotIn(value, p.stdout + p.stderr)
        self.assertEqual(self.states[-1]["color"], value)
        self.assertEqual(self.states[-1]["events"]["color"], ["input", "change"])
        return p

    def test_select_by_ref(self):
        self.write_snap([2])
        p = self.fill_select("@2", "blue")
        self.assertEqual(json.loads(p.stdout), {"ok": True, "ref": 2, "chars": 4})

    def test_select_without_matching_option_fails_and_keeps_selection(self):
        p = self.fill("#color")
        self.assertFailed(p, "no <option> with that value in #color")
        self.assertEqual(self.states[-1]["color"], "red")
        self.assertEqual(self.states[-1]["events"]["color"], [])

    def test_select_ref_without_matching_option_fails(self):
        self.write_snap([2])
        p = self.fill("@2")
        self.assertFailed(p, "no <option> with that value in @2")
        self.assertEqual(self.states[-1]["color"], "red")

    def test_input_by_css(self):
        self.assertSucceeded(self.fill("#name"))
        self.assertEqual(self.states[-1]["name"], SECRET)
        self.assertEqual(self.states[-1]["events"]["name"], ["input", "change"])

    def test_textarea_by_ref(self):
        self.write_snap([3])
        self.assertSucceeded(self.fill("@3"))
        self.assertEqual(self.states[-1]["notes"], SECRET)

    def test_missing_element(self):
        self.assertFailed(self.fill("#missing"), "not found: #missing")

    def test_missing_stamp(self):
        self.write_snap([7])
        self.assertFailed(self.fill("@7"), "missing stamp for @7")

    def test_non_fillable_element(self):
        self.assertFailed(self.fill("#box"), "not a fillable element: <div> #box")

    def test_invalid_selector_is_reported_not_thrown(self):
        self.assertFailed(self.fill("!!bad"), "page error in !!bad")


if __name__ == "__main__":
    unittest.main()
