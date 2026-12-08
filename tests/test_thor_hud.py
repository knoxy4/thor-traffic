"""Unit tests for wallpaper/thor_hud.py, the HUD feed. Stdlib only; the pid checks need Windows, the rest run anywhere.

python -m unittest discover -s tests -p "test_*.py"
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
HUD_PY = os.path.join(os.path.dirname(HERE), "wallpaper", "thor_hud.py")
sys.path.insert(0, os.path.dirname(HUD_PY))
import thor_hud as hud  # noqa: E402

WIN = sys.platform == "win32"


def iso(minutes):
    return (datetime.now(timezone.utc) + timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")


def write(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(obj if isinstance(obj, str) else json.dumps(obj))


def dead_pid():
    """A pid that is not running: a child that has already exited."""
    p = subprocess.Popen([sys.executable, "-c", "pass"])
    p.wait()
    return p.pid


class TempDir(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="thor-hud-")
        self.addCleanup(shutil.rmtree, self.tmp, True)


class ConfigTests(TempDir):
    def env(self, **kv):
        p = mock.patch.dict(os.environ, kv)
        p.start()
        self.addCleanup(p.stop)
        for k in ("THOR_DIR",):
            if k not in kv:
                os.environ.pop(k, None)

    def test_none_skips_the_config(self):
        self.env(THOR_CONFIG="none")
        self.assertIsNone(hud.config_dir())

    def test_missing_file(self):
        self.env(THOR_CONFIG=os.path.join(self.tmp, "nope.json"))
        self.assertIsNone(hud.config_dir())

    def test_relative_dir_is_resolved_against_the_config_folder(self):
        cp = os.path.join(self.tmp, "cfg", "config.json")
        write(cp, {"dir": "state"})
        self.env(THOR_CONFIG=cp)
        self.assertEqual(hud.config_dir(), os.path.join(os.path.dirname(cp), "state"))

    def test_absolute_dir_is_kept(self):
        cp = os.path.join(self.tmp, "config.json")
        target = os.path.join(self.tmp, "elsewhere")
        write(cp, {"dir": target})
        self.env(THOR_CONFIG=cp)
        self.assertEqual(hud.config_dir(), target)

    def test_bad_json_and_missing_key(self):
        cp = os.path.join(self.tmp, "config.json")
        self.env(THOR_CONFIG=cp)
        write(cp, "{ not json")
        self.assertIsNone(hud.config_dir())
        write(cp, {"mutex": "X"})
        self.assertIsNone(hud.config_dir())
        write(cp, {"dir": 5})
        self.assertIsNone(hud.config_dir())

    def test_a_bom_is_fine(self):
        # PowerShell 5.1 writes UTF-8 with a BOM
        cp = os.path.join(self.tmp, "config.json")
        with open(cp, "w", encoding="utf-8-sig") as f:
            json.dump({"dir": "s"}, f)
        self.env(THOR_CONFIG=cp)
        self.assertEqual(hud.config_dir(), os.path.join(self.tmp, "s"))

    def test_default_dir_order(self):
        cp = os.path.join(self.tmp, "config.json")
        write(cp, {"dir": "fromcfg"})
        self.env(THOR_CONFIG=cp, THOR_DIR=os.path.join(self.tmp, "fromenv"))
        self.assertEqual(hud.default_dir(), os.path.join(self.tmp, "fromenv"))
        os.environ.pop("THOR_DIR")
        self.assertEqual(hud.default_dir(), os.path.join(self.tmp, "fromcfg"))
        os.environ["THOR_CONFIG"] = "none"
        os.environ["ProgramData"] = os.path.join(self.tmp, "pd")
        self.assertEqual(hud.default_dir(), os.path.join(self.tmp, "pd", "ThorTraffic"))


class TokenTests(TempDir):
    def test_made_once_then_reused(self):
        p = os.path.join(self.tmp, "hud_token.txt")
        t = hud.token(p)
        self.assertRegex(t, r"^[0-9a-f]{32}$")
        self.assertEqual(hud.token(p), t)

    def test_an_empty_file_gets_a_token(self):
        p = os.path.join(self.tmp, "hud_token.txt")
        write(p, "  \n")
        self.assertRegex(hud.token(p), r"^[0-9a-f]{32}$")

    def test_an_installer_written_token_is_read_as_is(self):
        p = os.path.join(self.tmp, "hud_token.txt")
        write(p, "abc123\r\n")
        self.assertEqual(hud.token(p), "abc123")


class LivenessTests(unittest.TestCase):
    def test_no_holder(self):
        self.assertFalse(hud.lease_live({}, time.time()))
        self.assertFalse(hud.lease_live({"until": iso(10)}, time.time()))

    def test_by_expiry(self):
        now = time.time()
        self.assertTrue(hud.lease_live({"by": "a", "until": iso(10)}, now))
        self.assertFalse(hud.lease_live({"by": "a", "until": iso(-1)}, now))
        self.assertTrue(hud.lease_live({"by": "a"}, now))  # no expiry: held

    def test_bad_times_are_ignored(self):
        self.assertIsNone(hud.parse_iso("yesterday"))
        self.assertIsNone(hud.parse_iso(None))
        self.assertIsNone(hud.parse_iso(12))
        self.assertTrue(hud.lease_live({"by": "a", "until": "garbage"}, time.time()))

    def test_entry_drop_time(self):
        now = time.time()
        self.assertTrue(hud.entry_live({"by": "w", "until": iso(5)}, now))
        self.assertFalse(hud.entry_live({"by": "w", "until": iso(-5)}, now))

    @unittest.skipUnless(WIN, "pid start stamps are read through kernel32")
    def test_pid_ties(self):
        now = time.time()
        me = hud.proc_stamp(os.getpid())
        self.assertRegex(me, r"^\d+$")
        self.assertTrue(hud.same_proc(os.getpid(), me))
        self.assertFalse(hud.same_proc(os.getpid(), str(int(me) + 1)))  # pid reused by another process
        self.assertTrue(hud.same_proc(os.getpid(), ""))  # no stamp recorded: the pid alone
        gone = dead_pid()
        self.assertIsNone(hud.proc_stamp(gone))
        # a lease tied to a running process outlives its expiry; one whose process is gone dies before it
        self.assertTrue(hud.lease_live({"by": "a", "until": iso(-5), "pid": os.getpid(), "pidStart": me}, now))
        self.assertFalse(
            hud.lease_live({"by": "a", "until": iso(-5), "pid": os.getpid()}, now)
        )  # no stamp: expiry wins
        self.assertFalse(hud.lease_live({"by": "a", "until": iso(30), "pid": gone, "pidStart": "1"}, now))
        self.assertFalse(hud.entry_live({"by": "w", "pid": gone}, now))
        self.assertTrue(hud.entry_live({"by": "w", "pid": os.getpid(), "pidStart": me}, now))

    def test_proc_stamp_rejects_junk(self):
        self.assertIsNone(hud.proc_stamp(None))
        self.assertIsNone(hud.proc_stamp("x"))


class ThorStatsTests(TempDir):
    def stats(self, names=("gpu", "editor", "build")):
        with mock.patch.object(hud, "STATE", {}):
            hud.make_thor_stats(self.tmp, list(names))()
            return hud.STATE["thor"]

    def test_empty_folder(self):
        t = self.stats()
        self.assertEqual(t["order"], ["gpu", "editor", "build"])
        self.assertEqual(t["jobs"], [])
        for n in t["order"]:
            self.assertIsNone(t["leases"][n]["by"])
            self.assertEqual(t["leases"][n]["queue"], [])

    def test_holder_queue_and_expired(self):
        write(
            os.path.join(self.tmp, "leases", "gpu.json"), {"by": "s1", "note": "fps", "until": iso(20), "eta": iso(10)}
        )
        write(os.path.join(self.tmp, "leases", "editor.json"), {"by": "old", "until": iso(-3)})
        write(
            os.path.join(self.tmp, "queue", "gpu.json"),
            {
                "entries": [
                    {"by": "s1", "note": "its own renewal"},  # the holder's own entry is not a waiter
                    {"by": "w1", "note": "next", "until": iso(30), "job": "w1.j1"},
                    {"by": "w2", "note": "lapsed", "until": iso(-1)},
                    "junk",
                ]
            },
        )
        write(os.path.join(self.tmp, "queue", "editor.json"), {"entries": [{"by": "old", "until": iso(30)}]})
        t = self.stats()
        g = t["leases"]["gpu"]
        self.assertEqual((g["by"], g["note"]), ("s1", "fps"))
        self.assertEqual(g["queue"], [{"by": "w1", "note": "next"}])
        e = t["leases"]["editor"]
        self.assertIsNone(e["by"])  # expired: shown free
        self.assertEqual(e["queue"], [{"by": "old", "note": None}])  # a free lease's waiter still waits

    def test_jobs(self):
        jd = os.path.join(self.tmp, "jobs")
        write(
            os.path.join(jd, "a.j1.json"),
            {"id": "a.j1", "lease": "gpu", "note": "n", "state": "running", "started": iso(-2)},
        )
        write(os.path.join(jd, "b.j1.json"), {"id": "b.j1", "state": "done"})
        write(os.path.join(jd, "c.j1.json"), {"id": "c.j1", "state": "queued"})
        write(os.path.join(jd, "d.j1.json"), {"id": "d.j1", "state": "queued"})
        write(os.path.join(jd, "broken.json"), "{")
        write(os.path.join(jd, "notes.txt"), "x")
        old = time.time() - 3 * 86400
        for n in ("c.j1.json", "d.j1.json"):
            os.utime(os.path.join(jd, n), (old, old))
        # d is days old but still queued (held back by -NotBefore): it shows; c is days old and in no queue: it doesn't
        write(
            os.path.join(self.tmp, "queue", "gpu.json"), {"entries": [{"by": "d.j1", "job": "d.j1", "until": iso(60)}]}
        )
        ids = sorted(j["id"] for j in self.stats()["jobs"])
        self.assertEqual(ids, ["a.j1", "d.j1"])

    def test_profile_lease_names(self):
        write(os.path.join(self.tmp, "leases", "train.json"), {"by": "ml", "until": iso(5)})
        t = self.stats(("train",))
        self.assertEqual(t["order"], ["train"])
        self.assertEqual(t["leases"]["train"]["by"], "ml")


class LoopTests(unittest.TestCase):
    def test_error_then_recovery(self):
        calls = {"n": 0}

        def reader():
            calls["n"] += 1
            if calls["n"] == 1:
                raise RuntimeError("counter broke")
            hud.put("x", {"v": 1})

        with mock.patch.object(hud, "STATE", {"x": {"v": 0}}):
            seen = []
            orig_put = hud.put

            def spy(k, v):
                seen.append((k, v))
                orig_put(k, v)

            with mock.patch.object(hud, "put", spy):
                hud.loop(reader, 0.01, ("x",))
                deadline = time.time() + 5
                while calls["n"] < 3 and time.time() < deadline:
                    time.sleep(0.01)
            self.assertIn(("err_reader", "counter broke"), seen)
            self.assertIn(("x", {"err": "counter broke"}), seen)  # stale data is dropped, not shown as current
            self.assertNotIn("err_reader", hud.STATE)  # a good pass clears the error
            self.assertEqual(hud.STATE["x"], {"v": 1})


class DemoTests(unittest.TestCase):
    def test_same_shape_as_the_live_feed(self):
        d = hud.demo_state()
        self.assertEqual(set(d), set(hud.STATE))
        for n in d["thor"]["order"]:
            self.assertIn(n, d["thor"]["leases"])
            self.assertIn("queue", d["thor"]["leases"][n])
        self.assertTrue(all(isinstance(s["up"], bool) for s in d["svc"]))


class ServerTests(unittest.TestCase):
    def setUp(self):
        self.srv = hud.HudServer(("127.0.0.1", 0), hud.make_handler("sekrit"))
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.addCleanup(self.srv.server_close)
        self.addCleanup(self.srv.shutdown)
        self.base = f"http://127.0.0.1:{self.srv.server_address[1]}"

    def get(self, path):
        try:
            with urllib.request.urlopen(self.base + path, timeout=5) as r:
                return r.status, dict(r.headers), r.read()
        except urllib.error.HTTPError as e:
            return e.code, dict(e.headers), b""

    def test_token_gates_the_feed(self):
        for p in ("/stats", "/stats?k=wrong", "/stats?k=", "/other?k=sekrit", "/?k=sekrit"):
            self.assertEqual(self.get(p)[0], 403, p)

    def test_feed(self):
        with mock.patch.object(hud, "STATE", {"sys": {"cpu": 5}}):
            code, h, body = self.get("/stats?k=sekrit&x=1")
        self.assertEqual(code, 200)
        self.assertEqual(h.get("Content-Type"), "application/json")
        self.assertEqual(h.get("Cache-Control"), "no-store")
        self.assertEqual(h.get("Access-Control-Allow-Origin"), "*")
        d = json.loads(body)
        self.assertEqual(d["sys"], {"cpu": 5})
        self.assertIsInstance(d["t"], float)

    def test_one_instance_per_port(self):
        with self.assertRaises(OSError):
            hud.HudServer(("127.0.0.1", self.srv.server_address[1]), hud.make_handler("x"))


class ProcessTests(TempDir):
    """The script itself: --demo serves the feed; a second copy on a taken port exits 0."""

    def free_port(self):
        s = hud.HudServer(("127.0.0.1", 0), hud.make_handler("x"))
        port = s.server_address[1]
        s.server_close()
        return port

    def test_demo_and_second_copy(self):
        port = self.free_port()
        tok = os.path.join(self.tmp, "tok.txt")
        args = [sys.executable, HUD_PY, "--demo", "--port", str(port), "--token-file", tok]
        p = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

        def stop():
            p.kill()
            p.wait(10)
            p.stderr.close()

        self.addCleanup(stop)
        body, deadline = None, time.time() + 15
        while time.time() < deadline and body is None:
            time.sleep(0.2)
            if not os.path.exists(tok):
                continue
            with open(tok, encoding="utf-8") as f:
                k = f.read().strip()
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/stats?k={k}", timeout=2) as r:
                    d = json.loads(r.read())
                    if d.get("thor"):
                        body = d
            except OSError:
                pass
        self.assertIsNotNone(body, p.stderr.read().decode(errors="replace") if p.poll() is not None else "no answer")
        self.assertEqual(body["thor"]["leases"]["gpu"]["by"], "codex-perf")
        second = subprocess.run(args, timeout=20, capture_output=True)
        self.assertEqual(second.returncode, 0, second.stderr)


if __name__ == "__main__":
    unittest.main()
