"""Pwnbox Control Center: loopback HTTP behind Tailscale Serve, stdlib only.

The dashboard never talks to the PCs itself. Every status check and power
operation goes through the controller CLI (bin/pwnbox), one process per call.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import copy
import getpass
import gzip
import hashlib
import hmac
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import re
import secrets
import signal
import sqlite3
import subprocess
import threading
import time
from urllib.parse import urlsplit

from metrics import LinuxMetrics

ROOT = Path(__file__).resolve().parent.parent
STATIC = ROOT / "web" / "static"
PWNBOX = str(ROOT / "bin" / "pwnbox")
# Each PC, the OSes it can run, and what every dashboard verb should end in
# (None: the OS that was running when the verb was sent).
MACHINES = {
    "main": {"oses": ("WINDOWS", "UBUNTU"),
             "verbs": {"windows": "WINDOWS", "ubuntu": "UBUNTU", "restart": None, "off": "OFF"}},
    "kali": {"oses": ("KALI",), "verbs": {"on": "KALI", "restart": None, "off": "OFF"}},
}
ACTIONS = {f"{machine}-{verb}": (machine, verb) for machine, spec in MACHINES.items() for verb in spec["verbs"]}
IDLE_STATES = ("OFF", "UNKNOWN", "TRANSITIONING")
SESSION_TTL = 7 * 86400
GIB = 1024 ** 3


def password_record(password):
    salt = secrets.token_hex(16)
    return {"salt": salt, "hash": hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), 600000).hex()}


def password_matches(password, record):
    actual = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(record["salt"]), 600000).hex()
    return hmac.compare_digest(actual, record["hash"])


class Store:
    """Operation history and login sessions (SQLite)."""

    def __init__(self, path):
        self.lock = threading.RLock()
        self.db = sqlite3.connect(path, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        with self.transaction() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS jobs (
                  id TEXT PRIMARY KEY, request_id TEXT UNIQUE, action TEXT, status TEXT,
                  started REAL, finished REAL, events TEXT, code INTEGER);
                CREATE TABLE IF NOT EXISTS sessions (token TEXT PRIMARY KEY, csrf TEXT, expires REAL);
                CREATE INDEX IF NOT EXISTS jobs_time ON jobs(started);
            """)
            # A restarted server must never replay a power command.
            db.execute("UPDATE jobs SET status='interrupted', finished=?, code=3 WHERE status='running'", (time.time(),))

    @contextmanager
    def transaction(self):
        with self.lock:
            try:
                yield self.db
                self.db.commit()
            except Exception:
                self.db.rollback()
                raise

    def jobs(self, limit=30):
        with self.lock:
            # History written by an older release uses action names this one cannot label.
            known = ",".join("?" * len(ACTIONS))
            rows = self.db.execute(f"SELECT * FROM jobs WHERE action IN ({known}) ORDER BY started DESC LIMIT ?",
                                   (*ACTIONS, limit)).fetchall()
            return [dict(row, events=json.loads(row["events"])) for row in rows]

    def submit(self, action, request_id):
        """Return (job_id, is_new). One running operation per PC; a repeated request ID is idempotent."""
        machine = ACTIONS[action][0]
        with self.transaction() as db:
            previous = db.execute("SELECT id,action FROM jobs WHERE request_id=?", (request_id,)).fetchone()
            if previous:
                if previous["action"] != action:
                    raise ValueError("This request ID was already used for another action.")
                return previous["id"], False
            running = db.execute("SELECT action FROM jobs WHERE status='running'").fetchall()
            if any(row["action"].split("-")[0] == machine for row in running):
                raise ValueError("That PC is still busy with another operation.")
            job_id = secrets.token_hex(12)
            db.execute("INSERT INTO jobs VALUES (?,?,?,'running',?,NULL,'[]',NULL)",
                       (job_id, request_id, action, time.time()))
            db.execute("DELETE FROM jobs WHERE id NOT IN (SELECT id FROM jobs ORDER BY started DESC LIMIT 200)")
            return job_id, True

    def event(self, job_id, message):
        message = re.sub(r"[\x00-\x1f\x7f]", "", message).removeprefix("[pwnbox] ")[:500]
        if not message:
            return
        with self.transaction() as db:
            row = db.execute("SELECT events FROM jobs WHERE id=?", (job_id,)).fetchone()
            events = json.loads(row[0])[-119:] + [{"time": time.time(), "message": message}]
            db.execute("UPDATE jobs SET events=? WHERE id=?", (json.dumps(events), job_id))

    def finish(self, job_id, code):
        with self.transaction() as db:
            db.execute("UPDATE jobs SET status=?,code=?,finished=? WHERE id=?",
                       ("success" if code == 0 else "failed", code, time.time(), job_id))

    @staticmethod
    def digest(token):
        return hashlib.sha256(token.encode()).hexdigest()

    def session(self, token):
        with self.transaction() as db:
            db.execute("DELETE FROM sessions WHERE expires<?", (time.time(),))
            return db.execute("SELECT csrf FROM sessions WHERE token=?", (self.digest(token),)).fetchone()

    def login(self):
        token, csrf = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
        with self.transaction() as db:
            db.execute("INSERT INTO sessions VALUES (?,?,?)", (self.digest(token), csrf, time.time() + SESSION_TTL))
        return token, csrf

    def logout(self, token):
        with self.transaction() as db:
            db.execute("DELETE FROM sessions WHERE token=?", (self.digest(token),))


class Backend:
    """The real PCs, reached only through the controller CLI."""
    demo = False

    def status(self, machine):
        result = subprocess.run([PWNBOX, machine, "status"], capture_output=True, text=True, timeout=60)
        state = result.stdout.strip()
        if state not in MACHINES[machine]["oses"] + IDLE_STATES:
            state = "UNKNOWN"
        detail = result.stderr.strip()[-500:] if state == "UNKNOWN" else ""
        return {"state": state, "checked_at": time.time(), "detail": detail.replace("[pwnbox] ", "")}

    def metrics(self, os_name, disk):
        result = subprocess.run([PWNBOX, "metrics", os_name, "disk" if disk else "fast"],
                                capture_output=True, text=True, timeout=14)
        if result.returncode:
            raise RuntimeError("metrics command failed")
        data = json.loads(result.stdout)
        if not isinstance(data, dict) or data.get("os") != os_name:
            raise RuntimeError("metrics came from an unexpected OS")
        # Never trust the remote clock for freshness.
        data["sampled_at"] = time.time()
        for key in ("cpu_percent", "ram_used", "ram_total", "disk_used", "disk_total", "gpu_percent", "vram_used", "vram_total"):
            value = data.get(key)
            if value is not None and (not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0):
                data[key] = None
        return data

    def thinkpad(self, sample):
        return sample

    def diagnostics(self):
        result = subprocess.run([PWNBOX, "doctor"], capture_output=True, text=True, timeout=120)
        return (result.stdout + result.stderr).strip()[-4000:] or "The check produced no output."

    def operate(self, machine, verb, emit):
        proc = subprocess.Popen([PWNBOX, machine, verb], stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, start_new_session=True)
        stop_reading = threading.Event()

        def read():
            with proc.stdout:
                for line in iter(lambda: proc.stdout.readline(2048), ""):
                    if stop_reading.is_set():
                        break
                    emit(line.strip())
        reader = threading.Thread(target=read, daemon=True)
        reader.start()
        try:
            code = proc.wait(timeout=1200)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            emit("The operation timed out; check the PC before trying again.")
            code = 4
        reader.join(timeout=2)
        # A child may still hold the write end; closing the stream here could block.
        stop_reading.set()
        return code


class DemoBackend(Backend):
    """Simulated PCs for a local preview: python web/app.py --demo."""
    demo = True

    def __init__(self):
        self.states = {"main": "WINDOWS", "kali": "OFF"}

    def status(self, machine):
        return {"state": self.states[machine], "checked_at": time.time(), "detail": ""}

    def metrics(self, os_name, disk):
        t = time.time()
        kali = os_name == "KALI"
        return {"os": os_name, "sampled_at": t, "cpu_percent": round(14 + 9 * math.sin(t / 9), 1),
                "ram_used": (5.1 if kali else 9.4) * GIB, "ram_total": (16 if kali else 32) * GIB,
                "disk_used": (96 if kali else 372) * GIB, "disk_total": (476 if kali else 931) * GIB,
                "disk_mount": "C:" if os_name == "WINDOWS" else "/",
                "gpu_percent": None if kali else round(11 + 7 * math.sin(t / 7), 1),
                "vram_used": None if kali else 2.3 * GIB, "vram_total": None if kali else 16 * GIB}

    def thinkpad(self, sample):
        sample.update(cpu_percent=round(4 + 2 * math.sin(time.time() / 9), 1), ram_used=1.2 * GIB, ram_total=8 * GIB,
                      disk_used=58 * GIB, disk_total=237 * GIB, temperature=43, battery_percent=68,
                      battery_status="Not charging", ac_online=True, uptime=342000)
        return sample

    def diagnostics(self):
        return "Demo: no real machine was contacted.\n" + "\n".join(
            f"{name.capitalize()} PC: {state}" for name, state in self.states.items())

    def operate(self, machine, verb, emit):
        current = self.states[machine]
        target = MACHINES[machine]["verbs"][verb] or current
        emit(f"{machine.capitalize()} PC is {current}.")
        if verb == "restart":
            if current not in MACHINES[machine]["oses"]:
                emit(f"The {machine} PC is {current}, not a verified running OS; restart not sent.")
                return 3
            emit(f"Asking {current} to restart...")
        elif current == target:
            emit("Already there.")
            return 0
        elif target == "OFF":
            emit(f"Asking {current} to shut down...")
        elif current == "OFF":
            emit("Wake-on-LAN sent.")
            emit("Waiting for the PC to boot...")
        else:
            emit(f"Restarting {current} into {target}...")
        self.states[machine] = "TRANSITIONING"
        time.sleep(6)
        self.states[machine] = target
        emit("Powered off." if target == "OFF" else f"{target} is ready.")
        return 0


class MachineView:
    """What the dashboard currently believes about one PC."""

    def __init__(self):
        self.state, self.checked_at, self.detail = "UNKNOWN", None, "Waiting for the first check."
        self.metrics = {}
        self.job = None           # id of the running operation, if any
        self.epoch = 0            # bumped by every operation; older probe results are dropped
        self.status_due = self.metrics_due = self.disk_due = 0

    def set(self, state, detail=""):
        self.state, self.checked_at, self.detail = state, time.time(), detail

    def public(self):
        return {"state": self.state, "checked_at": self.checked_at, "detail": self.detail,
                "metrics": self.metrics, "job": self.job}


class ControlCenter:
    """Polls the PCs while somebody is watching and runs one operation per PC."""

    def __init__(self, state_dir, backend):
        state_dir.mkdir(parents=True, exist_ok=True)
        self.store = Store(state_dir / "web.sqlite3")
        self.backend = backend
        self.lock = threading.RLock()
        self.local = LinuxMetrics()
        self.pool = ThreadPoolExecutor(max_workers=6)
        self.stop = threading.Event()
        self.machines = {name: MachineView() for name in MACHINES}
        self.thinkpad = {}
        self.thinkpad_due = self.view_until = self.diagnostic_due = 0
        self.diagnostic = {"time": None, "output": ""}
        self.futures = {}         # (kind, machine) -> (future, epoch at submission)
        self.thread = threading.Thread(target=self.loop, daemon=True)
        self.thread.start()

    def snapshot(self):
        with self.lock:
            self.view_until = time.monotonic() + 12
            return copy.deepcopy({
                "demo": self.backend.demo, "thinkpad": self.thinkpad, "jobs": self.store.jobs(),
                "machines": {name: view.public() for name, view in self.machines.items()},
                "diagnostic": self.diagnostic, "diagnostic_running": ("diagnostic", None) in self.futures})

    def collect(self):
        """Apply finished background probes."""
        for key, (future, epoch) in list(self.futures.items()):
            if not future.done():
                continue
            del self.futures[key]
            kind, name = key
            try:
                data = future.result()
            except Exception:
                data = None
            if kind == "diagnostic":
                self.diagnostic = {"time": time.time(), "output": data or "The check failed or timed out."}
                continue
            view = self.machines[name]
            if epoch != view.epoch:
                continue  # An operation started meanwhile; this answer is stale.
            if kind == "status":
                if data is None:
                    data = {"state": "UNKNOWN", "detail": "The status check failed; run Diagnostics."}
                if data["state"] != view.state:
                    view.metrics = {}
                    view.metrics_due = view.disk_due = 0
                view.set(data["state"], data["detail"])
            elif data is None:
                view.metrics["error"] = True
            elif data["os"] == view.state:
                view.metrics.update(data, error=False)

    def tick(self):
        now = time.monotonic()
        with self.lock:
            self.collect()
            if now > self.view_until:
                return  # Nobody is watching: no SSH traffic at all.
            if now >= self.thinkpad_due:
                self.thinkpad = self.backend.thinkpad(self.local.sample())
                self.thinkpad_due = now + 5
            for name, view in self.machines.items():
                if view.job:
                    continue  # The running operation verifies the PC itself.
                if now >= view.status_due and ("status", name) not in self.futures:
                    self.futures["status", name] = self.pool.submit(self.backend.status, name), view.epoch
                    view.status_due = now + 30
                if view.state in MACHINES[name]["oses"] and now >= view.metrics_due and ("metrics", name) not in self.futures:
                    disk = now >= view.disk_due
                    self.futures["metrics", name] = self.pool.submit(self.backend.metrics, view.state, disk), view.epoch
                    view.metrics_due = now + 5
                    if disk:
                        view.disk_due = now + 60

    def loop(self):
        while not self.stop.wait(0.5):
            self.tick()

    def submit(self, action, request_id):
        machine, verb = ACTIONS[action]
        with self.lock:
            job_id, new = self.store.submit(action, request_id)
            if new:
                view = self.machines[machine]
                target = MACHINES[machine]["verbs"][verb] or view.state
                view.job, view.metrics = job_id, {}
                view.epoch += 1
                view.set("TRANSITIONING")
                threading.Thread(target=self.run_job, args=(job_id, machine, verb, target), daemon=True).start()
            return job_id

    def run_job(self, job_id, machine, verb, target):
        code = 5
        try:
            code = self.backend.operate(machine, verb, lambda message: self.store.event(job_id, message))
        except Exception:
            self.store.event(job_id, "The controller command could not run; see the service log on the ThinkPad.")
        with self.lock:
            view = self.machines[machine]
            # The CLI only succeeds after verifying the result itself.
            if code != 0:
                view.set("UNKNOWN", "The last operation did not finish; checking the PC.")
            elif target in MACHINES[machine]["oses"] + ("OFF",):
                view.set(target)
            else:
                view.set("UNKNOWN")  # A restart sent before this page had seen which OS was running.
            view.epoch += 1
            view.job = None
            view.status_due = time.monotonic() + (0 if view.state == "UNKNOWN" else 30)
            view.metrics_due = view.disk_due = 0
            self.store.finish(job_id, code)

    def diagnose(self):
        with self.lock:
            if any(view.job for view in self.machines.values()):
                raise ValueError("Wait for the running operation to finish.")
            now = time.monotonic()
            if ("diagnostic", None) in self.futures or now < self.diagnostic_due:
                raise ValueError("A check ran a moment ago; try again in a few seconds.")
            self.futures["diagnostic", None] = self.pool.submit(self.backend.diagnostics), 0
            self.diagnostic_due = now + 15


class StaticFiles:
    """A fixed allowlist of front-end files, served gzip-compressed with ETags."""
    TYPES = {".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
             ".css": "text/css; charset=utf-8", ".svg": "image/svg+xml", ".png": "image/png",
             ".webmanifest": "application/manifest+json"}

    def __init__(self, reload=False):
        self.reload = reload      # Demo mode re-reads files so front-end edits show at once.
        self.files = self.load()

    def load(self):
        files = {}
        for path in [*STATIC.glob("*.*"), *STATIC.glob("vendor/*.js")]:
            if path.suffix in self.TYPES and path.is_file():
                body = path.read_bytes()
                url = "/" + path.relative_to(STATIC).as_posix()
                files["/" if url == "/index.html" else url] = (
                    gzip.compress(body, 6, mtime=0), self.TYPES[path.suffix], '"' + hashlib.sha256(body).hexdigest()[:20] + '"')
        return files

    def get(self, path):
        if self.reload:
            self.files = self.load()
        return self.files.get(path)


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, center, config, handler=None):
        self.center, self.config = center, config
        demo = bool(center and center.backend.demo)
        # The demo answers to both loopback names; production only to its Tailscale HTTPS origin.
        self.origins = [config["public_url"]] + ([config["public_url"].replace("127.0.0.1", "localhost")] if demo else [])
        self.static = StaticFiles(reload=demo)
        self.slots = threading.BoundedSemaphore(16)
        self.auth_lock = threading.Lock()
        self.login_failures = []
        super().__init__(address, handler or Handler)

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        super().process_request(request, client_address)

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()


class Handler(BaseHTTPRequestHandler):
    server_version = "Pwnbox"
    SECURITY = {
        "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer",
        "Content-Security-Policy": "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; "
                                   "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"}

    def setup(self):
        super().setup()
        self.connection.settimeout(5)

    def log_message(self, *_):
        pass  # Never write tokens, cookies or the constant polling to the journal.

    def send(self, code, payload=b"", headers=None):
        self.send_response(code)
        for name, value in {**self.SECURITY, "Content-Length": str(len(payload)), **(headers or {})}.items():
            self.send_header(name, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)

    def reply(self, code, data, cookie=None):
        headers = {"Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"}
        if cookie:
            headers["Set-Cookie"] = cookie
        self.send(code, json.dumps(data, allow_nan=False).encode(), headers)

    def token(self):
        try:
            jar = cookies.SimpleCookie(self.headers.get("Cookie", ""))
            return jar["pwnbox_session"].value if "pwnbox_session" in jar else ""
        except cookies.CookieError:
            return ""

    def authenticated(self):
        return self.server.center.store.session(self.token())

    def origin(self):
        """The dashboard origin this request was addressed to, or None for a foreign Host header."""
        host = self.headers.get("Host", "").lower()
        return next((origin for origin in self.server.origins if urlsplit(origin).netloc == host), None)

    def do_GET(self):
        if not self.origin():
            return self.reply(403, {"error": "Invalid host."})
        path = urlsplit(self.path).path
        static = self.server.static.get(path)
        if static:
            body, content_type, etag = static
            headers = {"Content-Type": content_type, "Cache-Control": "no-cache", "ETag": etag, "Vary": "Accept-Encoding"}
            if self.headers.get("If-None-Match") == etag:
                return self.send(304, headers=headers)
            if "gzip" in self.headers.get("Accept-Encoding", ""):
                headers["Content-Encoding"] = "gzip"
            else:
                body = gzip.decompress(body)
            return self.send(200, body, headers)
        session = self.authenticated()
        if not session:
            return self.reply(401, {"error": "Please sign in."})
        if path == "/api/session":
            return self.reply(200, {"csrf": session["csrf"]})
        if path == "/api/snapshot":
            return self.reply(200, self.server.center.snapshot())
        return self.reply(404, {"error": "Not found."})

    def do_POST(self):
        if not self.origin() or self.headers.get("Origin") != self.origin():
            return self.reply(403, {"error": "Invalid request origin."})
        if self.headers.get_content_type() != "application/json" or self.headers.get("Transfer-Encoding"):
            return self.reply(415, {"error": "A JSON request is required."})
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 4096:
                return self.reply(413, {"error": "The request is empty or too large."})
            data = json.loads(self.rfile.read(size))
            if not isinstance(data, dict):
                raise ValueError()
        except (ValueError, UnicodeError):
            return self.reply(400, {"error": "Invalid request data."})
        path = urlsplit(self.path).path
        center = self.server.center
        cookie = "pwnbox_session={}; Path=/; HttpOnly; SameSite=Strict; Max-Age={}" + (
            "; Secure" if self.server.config["public_url"].startswith("https:") else "")
        if path == "/api/login":
            password = data.get("password")
            if not isinstance(password, str) or len(password) > 256:
                return self.reply(400, {"error": "Invalid password."})
            with self.server.auth_lock:
                now = time.monotonic()
                self.server.login_failures = [x for x in self.server.login_failures if now - x < 60]
                if len(self.server.login_failures) >= 5:
                    return self.reply(429, {"error": "Too many attempts. Try again in a minute."})
                if not password_matches(password, self.server.config["password"]):
                    self.server.login_failures.append(now)
                    return self.reply(401, {"error": "Wrong password."})
                token, csrf = center.store.login()
            return self.reply(200, {"csrf": csrf}, cookie.format(token, SESSION_TTL))
        session = self.authenticated()
        if not session or not hmac.compare_digest(self.headers.get("X-CSRF-Token", ""), session["csrf"]):
            return self.reply(403, {"error": "Invalid session or CSRF token."})
        try:
            if path == "/api/logout":
                center.store.logout(self.token())
                return self.reply(200, {}, cookie.format("", 0))
            if path == "/api/actions":
                action, request_id = data.get("action"), data.get("request_id")
                if not isinstance(action, str) or action not in ACTIONS or data.get("confirmed") is not True:
                    return self.reply(400, {"error": "The action is invalid or was not confirmed."})
                if not isinstance(request_id, str) or not re.fullmatch(r"[a-zA-Z0-9-]{16,64}", request_id):
                    return self.reply(400, {"error": "Invalid request ID."})
                return self.reply(202, {"job_id": center.submit(action, request_id)})
            if path == "/api/diagnose":
                center.diagnose()
                return self.reply(202, {})
            return self.reply(404, {"error": "Not found."})
        except ValueError as exc:
            return self.reply(409, {"error": str(exc)})


class ShortcutHandler(BaseHTTPRequestHandler):
    """Optional plain-HTTP entry point (http://thinkpad): redirects to the HTTPS dashboard, nothing else."""

    def log_message(self, *_):
        pass

    def do_GET(self):
        self.send_response(302)
        self.send_header("Location", self.server.config["public_url"] + "/")
        self.send_header("Content-Length", "0")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.end_headers()

    do_HEAD = do_GET

    def do_POST(self):
        self.send_response(405)
        self.send_header("Allow", "GET, HEAD")
        self.send_header("Content-Length", "0")
        self.end_headers()


def set_password(parser, args):
    url = (args.public_url or "").rstrip("/")
    parts = urlsplit(url)
    if parts.scheme != "https" or not parts.hostname or parts.path or parts.query or parts.fragment or parts.username:
        parser.error("--public-url must be an HTTPS origin, e.g. https://thinkpad.tailxxxx.ts.net")
    password = getpass.getpass("Dashboard password (at least 12 characters): ")
    if not 12 <= len(password) <= 256 or password != getpass.getpass("Repeat it: "):
        parser.error("Passwords must match and contain 12-256 characters.")
    args.config.parent.mkdir(parents=True, exist_ok=True)
    tmp = args.config.with_suffix(".tmp")
    tmp.write_text(json.dumps({"public_url": url, "password": password_record(password)}))
    os.chmod(tmp, 0o600)
    tmp.replace(args.config)
    # A new password signs every device out.
    if (args.state_dir / "web.sqlite3").exists():
        with sqlite3.connect(args.state_dir / "web.sqlite3") as db:
            db.execute("DELETE FROM sessions")
    print("Password saved. Restart pwnbox-web for it to take effect.")


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--demo", action="store_true", help="simulated PCs on http://127.0.0.1, password pwnbox-demo")
    parser.add_argument("--port", type=int, default=8787)
    parser.add_argument("--shortcut-port", type=int, help="loopback port that redirects plain HTTP to the dashboard")
    parser.add_argument("--config", type=Path, default=Path.home() / ".config/pwnbox/web.json")
    parser.add_argument("--state-dir", type=Path, default=Path.home() / ".local/state/pwnbox/web")
    parser.add_argument("--set-password", action="store_true")
    parser.add_argument("--public-url")
    args = parser.parse_args()
    if args.shortcut_port is not None and (args.demo or not 1 <= args.shortcut_port <= 65535 or args.shortcut_port == args.port):
        parser.error("--shortcut-port needs its own port and is not available with --demo")
    if args.set_password:
        return set_password(parser, args)
    if args.demo:
        config = {"public_url": f"http://127.0.0.1:{args.port}", "password": password_record("pwnbox-demo")}
        if args.state_dir == parser.get_default("state_dir"):
            args.state_dir = ROOT / ".local/web-demo"
    else:
        config = json.loads(args.config.read_text())
        if not config["public_url"].startswith("https://"):
            parser.error("Production requires an HTTPS public_url behind Tailscale Serve.")
    center = ControlCenter(args.state_dir, DemoBackend() if args.demo else Backend())
    server = Server(("127.0.0.1", args.port), center, config)
    shortcut = None
    if args.shortcut_port is not None:
        shortcut = Server(("127.0.0.1", args.shortcut_port), center, config, ShortcutHandler)
        threading.Thread(target=shortcut.serve_forever, daemon=True).start()
    print(f"Pwnbox listening on http://127.0.0.1:{args.port}" + (" (demo, password: pwnbox-demo)" if args.demo else ""), flush=True)
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        center.stop.set()
        if shortcut:
            shortcut.shutdown()
            shortcut.server_close()
        server.server_close()
        center.pool.shutdown(wait=False, cancel_futures=True)


if __name__ == "__main__":
    main()
