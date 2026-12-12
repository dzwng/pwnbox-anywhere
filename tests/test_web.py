"""Dashboard security, per-PC operations and demand-driven polling. No hardware access."""
import gzip
import http.client
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "web"))
import app
from app import ACTIONS, Backend, ControlCenter, DemoBackend, Server, ShortcutHandler, Store, password_record

TEMP_ROOT = Path(__file__).resolve().parents[1] / ".local/web-tests"
TEMP_ROOT.mkdir(parents=True, exist_ok=True)
PASSWORD = "test-password-123"


class FakeBackend(Backend):
    """Two PCs whose operations block until the test releases them."""

    def __init__(self):
        self.states = {"main": "WINDOWS", "kali": "OFF"}
        self.entered = {"main": threading.Event(), "kali": threading.Event()}
        self.release = threading.Event()
        self.calls, self.probes, self.code = [], [], 0

    def status(self, machine):
        self.probes.append(("status", machine))
        return {"state": self.states[machine], "checked_at": time.time(), "detail": ""}

    def metrics(self, os_name, disk):
        self.probes.append(("metrics", os_name))
        return {"os": os_name, "cpu_percent": 5}

    def diagnostics(self):
        return "fake check"

    def operate(self, machine, verb, emit):
        self.calls.append((machine, verb))
        self.entered[machine].set()
        emit("[pwnbox] Waiting for the PC")
        self.release.wait(5)
        return self.code


def wait_for(condition, seconds=4):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(0.02)
    return False


class DashboardCase(unittest.TestCase):
    backend_class = FakeBackend

    @classmethod
    def setUpClass(cls):
        cls.password = password_record(PASSWORD)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=TEMP_ROOT)
        self.backend = self.backend_class()
        self.center = ControlCenter(Path(self.tmp.name), self.backend)
        self.server = Server(("127.0.0.1", 0), self.center, {"public_url": "http://127.0.0.1", "password": self.password})
        self.origin = f"http://127.0.0.1:{self.server.server_port}"
        self.server.config["public_url"] = self.origin
        self.server.origins = [self.origin] + ([self.origin.replace("127.0.0.1", "localhost")] if self.backend.demo else [])
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.cookie = self.csrf = None

    def tearDown(self):
        if hasattr(self.backend, "release"):
            self.backend.release.set()
        wait_for(lambda: not any(view.job for view in self.center.machines.values()), 10)
        self.center.stop.set()
        self.center.thread.join(3)
        self.server.shutdown()
        self.server.server_close()
        self.center.pool.shutdown(wait=True)
        self.center.store.db.close()
        self.tmp.cleanup()

    def request(self, path, data=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        merged = {"Origin": self.origin, "Content-Type": "application/json"}
        if self.cookie:
            merged["Cookie"] = self.cookie
        if self.csrf:
            merged["X-CSRF-Token"] = self.csrf
        merged.update(headers or {})
        connection.request("GET" if data is None else "POST", path, None if data is None else json.dumps(data), merged)
        response = connection.getresponse()
        body = response.read()
        if "application/json" in response.getheader("Content-Type", ""):
            body = json.loads(body)
        connection.close()
        return response.status, dict(response.getheaders()), body

    def login(self):
        status, headers, result = self.request("/api/login", {"password": PASSWORD})
        self.assertEqual(status, 200)
        self.cookie = headers["Set-Cookie"].split(";")[0]
        self.csrf = result["csrf"]
        self.assertIn("HttpOnly", headers["Set-Cookie"])
        self.assertIn("SameSite=Strict", headers["Set-Cookie"])

    def act(self, action, request_id="request-1234567890", **extra):
        return self.request("/api/actions", {"action": action, "confirmed": True, "request_id": request_id, **extra})

    def machine(self, name):
        return self.request("/api/snapshot")[2]["machines"][name]


class SecurityTests(DashboardCase):
    def test_static_allowlist_needs_no_login_and_everything_else_does(self):
        for path in ("/", "/app.js", "/scene.js", "/style.css", "/icon.svg", "/icon-180.png", "/icon-512.png",
                     "/manifest.webmanifest", "/vendor/three.module.min.js"):
            status, headers, _ = self.request(path)
            self.assertEqual(status, 200, path)
            self.assertIn("script-src 'self'", headers["Content-Security-Policy"])
        for path in ("/api/snapshot", "/api/session", "/vendor/three.LICENSE", "/index.html.bak"):
            self.assertEqual(self.request(path)[0], 401, path)
        self.login()
        for path in ("/api/snapshot", "/api/session"):
            self.assertEqual(self.request(path)[0], 200, path)
        self.assertEqual(self.request("/api/sites")[0], 404)
        for path in ("/../../config/pwnbox.conf", "/web/app.py", "/vendor/../../app.py", "/static/app.js"):
            self.assertEqual(self.request(path)[0], 404, path)
        self.assertEqual(self.request("/api/snapshot", headers={"Host": "evil.example"})[0], 403)
        self.assertEqual(self.request("/", headers={"Host": f"localhost:{self.server.server_port}"})[0], 403)

    def test_static_files_are_compressed_and_revalidated(self):
        status, headers, body = self.request("/app.js", headers={"Accept-Encoding": "gzip"})
        self.assertEqual((status, headers["Content-Encoding"], headers["Cache-Control"]), (200, "gzip", "no-cache"))
        source = (Path(app.STATIC) / "app.js").read_bytes()
        self.assertEqual(gzip.decompress(body), source)
        self.assertEqual(self.request("/app.js")[2], source)
        status, _, body = self.request("/app.js", headers={"If-None-Match": headers["ETag"]})
        self.assertEqual((status, body), (304, b""))

    def test_actions_need_origin_csrf_confirmation_and_a_known_name(self):
        self.login()
        self.assertEqual(self.act("main-ubuntu")[0], 202)  # the well-formed request works
        self.backend.release.set()
        data = {"action": "kali-on", "confirmed": True, "request_id": "request-abcdefghij"}
        self.assertEqual(self.request("/api/actions", data, {"Origin": "https://evil.example"})[0], 403)
        self.assertEqual(self.request("/api/actions", data, {"X-CSRF-Token": "bad"})[0], 403)
        self.assertEqual(self.request("/api/actions", data, {"Content-Type": "text/plain"})[0], 415)
        self.assertEqual(self.request("/api/actions", dict(data, confirmed=False))[0], 400)
        self.assertEqual(self.request("/api/actions", dict(data, confirmed="yes"))[0], 400)
        self.assertEqual(self.request("/api/actions", dict(data, request_id="short"))[0], 400)
        for action in ("kali-on; off", "kali-windows", "kali-ubuntu", "main-on", "kali", "reboot-kali",
                       "bootnext-windows", "vm-start", ["kali-on"], None):
            self.assertEqual(self.request("/api/actions", dict(data, action=action))[0], 400, action)
        self.assertEqual(self.backend.calls, [("main", "ubuntu")])

    def test_logout_revokes_the_session(self):
        self.login()
        self.assertEqual(self.request("/api/logout", {})[0], 200)
        self.assertEqual(self.request("/api/snapshot")[0], 401)

    def test_wrong_passwords_are_rate_limited(self):
        for _ in range(5):
            self.assertEqual(self.request("/api/login", {"password": "wrong-password"})[0], 401)
        self.assertEqual(self.request("/api/login", {"password": PASSWORD})[0], 429)

    def test_shortcut_listener_only_redirects(self):
        shortcut = Server(("127.0.0.1", 0), self.center, {"public_url": "https://thinkpad.example.ts.net"}, ShortcutHandler)
        threading.Thread(target=shortcut.serve_forever, daemon=True).start()
        try:
            connection = http.client.HTTPConnection("127.0.0.1", shortcut.server_port, timeout=5)
            connection.request("GET", "/api/snapshot?x=1", headers={"Host": "thinkpad"})
            response = connection.getresponse()
            self.assertEqual((response.status, response.getheader("Location")), (302, "https://thinkpad.example.ts.net/"))
            response.read()
            connection.request("POST", "/api/actions", "{}")
            self.assertEqual(connection.getresponse().status, 405)
            connection.close()
        finally:
            shortcut.shutdown()
            shortcut.server_close()


class OperationTests(DashboardCase):
    def test_one_operation_per_pc_and_both_pcs_at_once(self):
        self.login()
        status, _, first = self.act("main-ubuntu")
        self.assertEqual(status, 202)
        self.assertTrue(self.backend.entered["main"].wait(2))
        self.assertEqual(self.act("main-ubuntu")[2]["job_id"], first["job_id"])           # a retried request
        self.assertEqual(self.act("main-off", "request-1234567890")[0], 409)              # request id reuse
        self.assertEqual(self.act("main-off", "request-1234567891")[0], 409)              # main PC is busy
        self.assertEqual(self.act("kali-on", "request-1234567892")[0], 202)               # the Kali PC is not
        self.assertTrue(self.backend.entered["kali"].wait(2))
        self.assertEqual(self.request("/api/diagnose", {})[0], 409)
        main = self.machine("main")
        self.assertEqual((main["state"], main["job"]), ("TRANSITIONING", first["job_id"]))
        self.assertEqual(self.machine("kali")["state"], "TRANSITIONING")
        self.backend.release.set()
        self.assertTrue(wait_for(lambda: not any(view.job for view in self.center.machines.values())))
        snapshot = self.request("/api/snapshot")[2]
        self.assertEqual({name: view["state"] for name, view in snapshot["machines"].items()}, {"main": "UBUNTU", "kali": "KALI"})
        self.assertEqual({job["action"]: job["status"] for job in snapshot["jobs"]}, {"main-ubuntu": "success", "kali-on": "success"})
        self.assertEqual(snapshot["jobs"][-1]["events"][0]["message"], "Waiting for the PC")  # prefix stripped
        self.assertEqual(self.act("main-ubuntu")[0], 202)                                 # still idempotent afterwards
        self.assertEqual(sorted(self.backend.calls), [("kali", "on"), ("main", "ubuntu")])

    def test_restart_ends_in_the_os_that_was_running(self):
        self.login()
        self.assertTrue(wait_for(lambda: self.machine("main")["state"] == "WINDOWS"))
        self.assertEqual(self.act("main-restart")[0], 202)
        self.assertTrue(self.backend.entered["main"].wait(2))
        self.assertEqual(self.machine("main")["state"], "TRANSITIONING")
        self.backend.release.set()
        self.assertTrue(wait_for(lambda: self.request("/api/snapshot")[2]["jobs"][0]["status"] == "success"))
        self.assertEqual(self.machine("main")["state"], "WINDOWS")
        self.assertEqual(self.backend.calls, [("main", "restart")])

    def test_restart_from_an_unverified_state_is_rechecked_instead_of_trusted(self):
        self.login()                                    # nothing has been polled yet: the page shows UNKNOWN
        self.backend.release.set()
        self.assertEqual(self.act("kali-restart")[0], 202)
        self.assertTrue(wait_for(lambda: self.request("/api/snapshot")[2]["jobs"][0]["status"] == "success"))
        self.assertTrue(wait_for(lambda: self.machine("kali")["state"] == "OFF"))   # what the next check found

    def test_failed_operation_leaves_the_pc_unknown_until_rechecked(self):
        self.login()
        self.backend.code = 4
        self.backend.release.set()
        self.assertEqual(self.act("kali-on")[0], 202)
        self.assertTrue(wait_for(lambda: self.request("/api/snapshot")[2]["jobs"][0]["status"] == "failed"))
        self.assertEqual(self.request("/api/snapshot")[2]["jobs"][0]["code"], 4)
        # The next status check, not the failed job, decides what the PC is doing.
        self.assertTrue(wait_for(lambda: self.machine("kali")["state"] == "OFF"))

    def test_diagnostics_run_in_the_background_and_are_throttled(self):
        self.login()
        self.assertEqual(self.request("/api/diagnose", {})[0], 202)
        self.assertEqual(self.request("/api/diagnose", {})[0], 409)
        self.assertTrue(wait_for(lambda: self.request("/api/snapshot")[2]["diagnostic"]["output"] == "fake check"))


class PollingTests(DashboardCase):
    def test_pcs_are_only_probed_while_somebody_is_watching(self):
        time.sleep(1.3)
        self.assertEqual(self.backend.probes, [])
        self.login()
        self.request("/api/snapshot")
        self.assertTrue(wait_for(lambda: self.machine("main")["metrics"].get("cpu_percent") == 5))
        self.assertEqual(self.machine("kali")["state"], "OFF")
        self.assertEqual({probe for probe in self.backend.probes},
                         {("status", "main"), ("status", "kali"), ("metrics", "WINDOWS")})  # nothing is asked of an off PC


class DemoTests(DashboardCase):
    backend_class = DemoBackend

    def test_demo_restart_needs_a_running_os(self):
        messages = []
        self.assertEqual(self.backend.operate("kali", "restart", messages.append), 3)   # the demo Kali PC starts off
        self.assertIn("restart not sent", messages[-1])
        self.assertEqual(self.backend.states["kali"], "OFF")

    def test_demo_answers_on_both_loopback_names(self):
        local = f"http://localhost:{self.server.server_port}"
        self.assertEqual(self.request("/", headers={"Host": local[7:]})[0], 200)
        status, _, result = self.request("/api/login", {"password": PASSWORD}, {"Host": local[7:], "Origin": local})
        self.assertEqual(status, 200)
        self.assertEqual(self.request("/api/login", {"password": PASSWORD}, {"Host": local[7:]})[0], 403)  # mixed origin
        self.assertIn("csrf", result)


class StoreTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=TEMP_ROOT)
        self.path = Path(self.tmp.name) / "web.sqlite3"

    def tearDown(self):
        self.tmp.cleanup()

    def test_restart_interrupts_running_jobs_instead_of_replaying_them(self):
        store = Store(self.path)
        job_id, new = store.submit("kali-off", "request-1234567890")
        self.assertTrue(new)
        store.db.close()
        store = Store(self.path)
        self.assertEqual([(job["id"], job["status"]) for job in store.jobs()], [(job_id, "interrupted")])
        self.assertEqual(store.submit("kali-on", "request-1234567891")[1], True)  # the PC is free again
        store.db.close()

    def test_history_from_the_single_pc_release_is_hidden(self):
        store = Store(self.path)
        with store.transaction() as db:
            for index, action in enumerate(("kali", "reboot-kali", "bootnext-windows", "vm-start", "windows")):
                db.execute("INSERT INTO jobs VALUES (?,?,?,'success',?,?,'[]',0)",
                           (f"old{index}", f"old-request-{index}", action, 100 + index, 101 + index))
        store.submit("main-windows", "request-1234567890")
        self.assertEqual([job["action"] for job in store.jobs()], ["main-windows"])
        store.db.close()


class BackendTests(unittest.TestCase):
    def run_status(self, machine, stdout, stderr=""):
        result = subprocess.CompletedProcess([], 0, stdout, stderr)
        with patch.object(app.subprocess, "run", return_value=result) as run:
            status = Backend().status(machine)
        self.assertEqual(run.call_args.args[0], [app.PWNBOX, machine, "status"])
        return status

    def test_status_only_accepts_states_that_pc_can_have(self):
        self.assertEqual(self.run_status("main", "UBUNTU\n")["state"], "UBUNTU")
        self.assertEqual(self.run_status("kali", "KALI\n")["state"], "KALI")
        self.assertEqual(self.run_status("kali", "OFF\n")["state"], "OFF")
        self.assertEqual(self.run_status("main", "KALI\n")["state"], "UNKNOWN")
        self.assertEqual(self.run_status("kali", "WINDOWS\n")["state"], "UNKNOWN")
        unknown = self.run_status("main", "UNKNOWN\n", "[pwnbox] WINDOWS UBUNTU answered at the same time\n")
        self.assertEqual(unknown["detail"], "WINDOWS UBUNTU answered at the same time")

    def test_metrics_must_come_from_the_requested_os(self):
        def metrics(payload, code=0):
            result = subprocess.CompletedProcess([], code, json.dumps(payload), "")
            with patch.object(app.subprocess, "run", return_value=result) as run:
                data = Backend().metrics("KALI", True)
            self.assertEqual(run.call_args.args[0], [app.PWNBOX, "metrics", "KALI", "disk"])
            return data
        data = metrics({"os": "KALI", "cpu_percent": 12, "ram_used": -1, "sampled_at": 1})
        self.assertEqual((data["cpu_percent"], data["ram_used"]), (12, None))
        self.assertGreater(data["sampled_at"], 1)
        with self.assertRaises(RuntimeError):
            metrics({"os": "UBUNTU"})
        with self.assertRaises(RuntimeError):
            metrics({"os": "KALI"}, code=3)

    def test_every_dashboard_action_is_a_cli_command(self):
        usage = (Path(app.ROOT) / "bin" / "pwnbox").read_text(encoding="utf-8")
        for action, (machine, verb) in ACTIONS.items():
            self.assertIn(f"{machine}:{verb}:", usage, action)


if __name__ == "__main__":
    unittest.main()
