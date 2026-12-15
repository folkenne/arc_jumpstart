#!/usr/bin/env python3
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import selectors
import stat
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from urllib.parse import urlsplit


BUDGET = 1800
VENDOR_URL = "https://aka.ms/azcmagent"
VENDOR_HOSTS = ("aka.ms", "gbl.his.arc.azure.com")
VENDOR_MAX_SIZE = 200000
LOCKS = {
    "/var/lib/dpkg/lock-frontend": "frontend",
    "/var/lib/dpkg/lock": "dpkg",
    "/var/lib/apt/lists/lock": "lists",
    "/var/cache/apt/archives/lock": "archives",
    "/run/unattended-upgrades.lock": "unattended",
}
SCOPED_ERROR = re.compile(
    rb"(?m)^(?:E: Could not get lock |dpkg: error: (?:dpkg (?:frontend|database) lock|database lock))([^\r\n]{0,512})"
)


def utc():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def held_locks():
    keys = {}
    for path, label in LOCKS.items():
        try:
            st = os.stat(path)
        except FileNotFoundError:
            continue
        keys[(os.major(st.st_dev), os.minor(st.st_dev), st.st_ino)] = label
    with open("/proc/locks", encoding="ascii") as source:
        for line in source:
            parts = line.split()
            if len(parts) < 8 or parts[1] not in ("POSIX", "FLOCK", "OFDLCK"):
                continue
            major, minor, inode = parts[5].split(":")
            label = keys.get((int(major, 16), int(minor, 16), int(inode)))
            if label:
                pid = int(parts[4])
                yield label, pid if pid > 0 else None


class LockWait:
    def __init__(self, directory, clock=time.monotonic, sleep=time.sleep, observe=held_locks):
        self.directory = Path(directory)
        self.state_path = self.directory / "wait-state.json"
        self.clock, self.sleep, self.observe = clock, sleep, observe
        try:
            self.state = json.loads(self.state_path.read_text(encoding="ascii"))
        except FileNotFoundError:
            self.state = {}

    def save(self):
        pending = self.state_path.with_suffix(".pending")
        pending.write_text(json.dumps(self.state), encoding="ascii")
        pending.replace(self.state_path)

    def log(self, result, elapsed, locks):
        with (self.directory / "apt-wait.jsonl").open("a", encoding="ascii") as log:
            print(json.dumps({"at": utc(), "stage": "apt-lock-wait", "state": result,
                              "occurrence": self.state["count"], "elapsedSeconds": int(elapsed),
                              "locks": [{"name": label, "pid": pid} for label, pid in locks],
                              **({"phase": self.state["phase"]} if "phase" in self.state else {})}), file=log)

    def wait(self, contended=False, native=None, observe=None, *, phase=None, poll=5):
        # The observer override uses the same budget and receipt for lock races.
        observe = observe or self.observe
        locks = list(observe())
        if not (locks or contended or (phase and self.state and self.clock() >= self.state["deadline"])):
            return True
        begin = self.clock()
        if not self.state:
            self.state = {"deadline": begin + BUDGET, "start": utc(), "waited": 0.0, "count": 0}
        self.state["count"] += 1
        if phase:
            self.state["phase"] = phase
        self.state.update(result="waiting", end=utc(), native=native)
        self.save()
        self.log("waiting", 0, locks)
        if phase:
            vendor_event(self, phase, attempt=0, state="waiting")
        next_progress = begin + 60
        # A conflicting invocation may already have released its lock by the first probe.
        if contended and not locks:
            self.sleep(min(poll if phase else 1, max(0, self.state["deadline"] - begin)))
        while True:
            now = self.clock()
            elapsed = now - begin
            if now >= self.state["deadline"] or not locks:
                result = "timeout" if now >= self.state["deadline"] else "released"
                self.state.update(result=result, end=utc(), waited=self.state["waited"] + elapsed)
                self.save()
                self.log(result, elapsed, locks)
                if phase:
                    vendor_event(self, phase, attempt=0, state=result)
                return result == "released"
            if now >= next_progress:
                self.log("waiting", elapsed, locks)
                next_progress = now + 60
            self.sleep(min(poll, self.state["deadline"] - now))
            locks = list(observe())


def lock_error(output):
    for match in SCOPED_ERROR.finditer(output):
        detail = match[1]
        if any(detail.startswith(p.encode() + terminator) for p in LOCKS for terminator in (b".", b" ", b":")):
            return True
        if detail.startswith(b" was locked by another process with pid "):
            return True
    return False


@contextmanager
def serialized(wait):
    lock_path = wait.directory.parent / "arcbox-apt.lock"
    with lock_path.open("a", encoding="ascii") as handle:
        def held():
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return [("arcbox-apt", None)]
            return []

        acquired = wait.wait(observe=held)
        try:
            yield acquired
        finally:
            if acquired:
                fcntl.flock(handle, fcntl.LOCK_UN)


def run_package_command(wait, args, *, emit_output=True):
    command = ["sudo", *args]
    tool = next(i for i, arg in enumerate(command) if arg in ("apt", "apt-get", "dpkg"))
    if command[tool] != "dpkg":
        command[tool + 1:tool + 1] = ["-o", "DPkg::Lock::Timeout=0"]
    command.insert(tool, "LC_ALL=C")
    if not wait.wait():
        return 124
    while True:
        tail = b""
        with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT) as proc:
            while chunk := proc.stdout.read1(8192):
                tail = (tail + chunk)[-65536:]
                if emit_output:
                    sys.stdout.buffer.write(chunk)
            code = proc.wait()
        if code:
            try:
                with (wait.directory / "first-package-error.log").open("xb") as first:
                    first.write(f"{utc()} {command[tool + 1]} exit={code}\n".encode("ascii") + tail)
            except FileExistsError:
                pass
            except OSError:
                print("ArcBox could not retain the first package error.", file=sys.stderr)
        if code not in (2, 100) or not lock_error(tail):
            return code if 0 <= code <= 255 else 128 - code
        if not wait.wait(contended=True, native=code):
            return 124


def run_lab_package(wait, package):
    if package not in {"squid", "net-tools"}:
        raise ValueError("Package not in the reviewed lab allowlist")
    with serialized(wait) as acquired:
        if not acquired:
            return 124
        return (run_package_command(wait, ["-n", "apt-get", "-o", "Acquire::Retries=2",
                                           "-o", "APT::Update::Error-Mode=any", "update"], emit_output=False)
                or run_package_command(wait, ["-n", "DEBIAN_FRONTEND=noninteractive",
                                               "apt-get", "--yes", "install", package], emit_output=False))


def maintenance_settings(codename):
    if not re.fullmatch(r"[a-z][a-z0-9]{0,20}", codename):
        raise ValueError("Unrecognized Ubuntu release")
    return f'''
#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Allowed-Origins {{ "Ubuntu:{codename}-security"; "Ubuntu:{codename}-updates"; }};
Unattended-Upgrade::Origins-Pattern {{}};
Unattended-Upgrade::Package-Blacklist {{
  "^azcmagent$"; "^azure-connected-machine-agent$"; "^openssh($|-)"; "^squid($|-)";
  "^net-tools$"; "^powershell($|-)";
}};
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
Unattended-Upgrade::Remove-New-Unused-Dependencies "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "false";
'''


def maintain(wait, status_dir=Path("/var/lib/arcbox-maintenance")):
    if os.geteuid() != 0:
        raise ValueError("Maintenance requires the root-owned service")
    status_dir.mkdir(mode=0o755, exist_ok=True)
    stat = status_dir.lstat()
    if status_dir.is_symlink() or stat.st_uid != 0 or stat.st_mode & 0o022:
        raise ValueError("Invalid maintenance state directory")
    status_dir.chmod(0o755)
    status_path = status_dir / "status.json"
    if status_path.is_symlink():
        raise ValueError("Invalid maintenance status file")
    try:
        last = json.loads(status_path.read_text(encoding="ascii")).get("lastSuccessUtc")
    except FileNotFoundError:
        last = None
    code = 125
    try:
        release = dict(line.rstrip().split("=", 1) for line in Path("/etc/os-release").read_text().splitlines()
                       if "=" in line and not line.startswith("#"))
        if release.get("ID", "").strip('"') != "ubuntu" or not Path("/usr/bin/unattended-upgrade").is_file():
            raise ValueError("Ubuntu unattended-upgrades unavailable")
        codename = release.get("VERSION_CODENAME", "").strip('"')
        override = wait.directory / "maintenance-apt.conf"
        # Load after the stock snippets so inherited origins cannot widen the reviewed set.
        body = '#include "/etc/apt/apt.conf.d/";\n'
        if Path("/etc/apt/apt.conf").is_file():
            body += '#include "/etc/apt/apt.conf";\n'
        body += ('Dir::Etc::main "/dev/null";\nDir::Etc::parts "/dev/null";\n'
                 + maintenance_settings(codename))
        override.write_text(body, encoding="ascii")
        with serialized(wait) as acquired:
            if not acquired:
                code = 124
            else:
                code = run_package_command(wait, ["-n", "apt-get", "-o", "Acquire::Retries=2",
                                                  "-o", "APT::Update::Error-Mode=any", "update"])
                if not code:
                    if not wait.wait():
                        code = 124
                    else:
                        # Use the tool's native locks too; never kill an in-progress dpkg transaction.
                        code = subprocess.run(["/usr/bin/unattended-upgrade"], check=False,
                                              stdin=subprocess.DEVNULL,
                                              env={**os.environ, "APT_CONFIG": str(override), "LC_ALL": "C"}).returncode
        return code
    finally:
        now = utc()
        report = {"lastAttemptUtc": now, "lastSuccessUtc": now if code == 0 else last,
                  "result": "completed" if code == 0 else "failed", "exitCode": code,
                  "rebootRequired": Path("/run/reboot-required").exists()}
        with tempfile.NamedTemporaryFile(dir=status_dir, delete=False, mode="w", encoding="ascii") as staged:
            json.dump(report, staged)
            os.fchmod(staged.fileno(), 0o644)
        Path(staged.name).replace(status_path)


def configure_maintenance():
    if os.geteuid() != 0:
        raise ValueError("Maintenance unit installation requires root")
    units = {
        "service": """[Unit]
Description=ArcBox Ubuntu package maintenance
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
TimeoutStartSec=infinity
ExecStart=/usr/bin/python3 -I -B /var/lib/arcbox-provisioning/arcbox_apt.py maintenance /var/lib/arcbox-provisioning
""",
        "timer": """[Unit]
Description=Daily ArcBox Ubuntu package maintenance

[Timer]
OnCalendar=daily
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
""",
    }
    for suffix, body in units.items():
        target = Path(f"/etc/systemd/system/arcbox-maintenance.{suffix}")
        with tempfile.NamedTemporaryFile(dir=target.parent, delete=False, mode="w", encoding="ascii") as staged:
            staged.write(body)
            os.fchmod(staged.fileno(), 0o644)
        Path(staged.name).replace(target)
    result = subprocess.run(["/usr/bin/systemctl", "daemon-reload"], check=False).returncode
    return result or subprocess.run(["/usr/bin/systemctl", "enable", "--now", "arcbox-maintenance.timer"],
                                    check=False).returncode


def vendor_host(url):
    if not url or any(not 33 <= ord(c) <= 126 or c == "\\" for c in url):
        raise ValueError("invalid Microsoft vendor URL")
    parsed = urlsplit(url)
    if parsed.scheme != "https" or parsed.netloc.lower() not in VENDOR_HOSTS or parsed.fragment:
        raise ValueError("vendor URL is not an approved Microsoft HTTPS endpoint")
    return parsed.netloc.lower()


def vendor_stamp(path):
    meta = path.lstat()
    if not stat.S_ISREG(meta.st_mode) or meta.st_nlink != 1 or not 0 < meta.st_size <= VENDOR_MAX_SIZE:
        raise ValueError("invalid vendor file")
    return (meta.st_dev, meta.st_ino, meta.st_size, meta.st_mtime_ns, meta.st_ctime_ns)


def download_vendor(path):
    pending = path.with_suffix(".pending")
    url = VENDOR_URL
    deadline = time.monotonic() + 60
    try:
        for _ in range(6):
            host = vendor_host(url)
            remaining = deadline - time.monotonic()
            if remaining <= 0.001:
                raise ValueError("vendor download deadline elapsed")
            # Do not let curl follow a redirect before the next host is checked.
            result = subprocess.run(
                ["/usr/bin/curl", "-q", "--fail", "--silent", "--show-error", "--proto", "=https",
                 "--connect-timeout", "10", "--max-time", f"{remaining:.3f}",
                 "--max-filesize", str(VENDOR_MAX_SIZE), "--output", str(pending),
                 "--write-out", "%{response_code}\n%{redirect_url}", "--", url],
                stdin=subprocess.DEVNULL, capture_output=True, timeout=remaining + 1, check=False,
            )
            if result.returncode:
                raise ValueError("Microsoft HTTPS transfer failed")
            code, _, redirect = result.stdout.decode("ascii").partition("\n")
            if code in ("301", "302", "303", "307", "308"):
                url = redirect
                continue
            if code != "200" or redirect:
                raise ValueError("unexpected Microsoft HTTPS response")
            stamp = vendor_stamp(pending)
            with pending.open("rb") as source:
                data = source.read(VENDOR_MAX_SIZE + 1)
            if len(data) != stamp[2] or vendor_stamp(pending) != stamp:
                raise ValueError("vendor transfer changed during capture")
            pending.replace(path)
            return host, hashlib.sha256(data).hexdigest(), vendor_stamp(path)
        raise ValueError("too many Microsoft redirects")
    finally:
        pending.unlink(missing_ok=True)


def vendor_event(wait, event, **detail):
    with (wait.directory / "vendor-events.jsonl").open("a", encoding="ascii") as log:
        print(json.dumps({"at": utc(), "event": event, **detail}), file=log)


def emit_vendor_events(wait):
    source = wait.directory / "vendor-events.jsonl"
    if not source.is_file():
        return
    with source.open(encoding="ascii") as log:
        rows = log.read(4097)
    if len(rows) > 4096:
        raise ValueError("vendor receipt exceeds its bound")
    for line in rows.splitlines():
        row = json.loads(line)
        at, event, attempt = row["at"], row["event"], row["attempt"]
        value = "-"
        if event == "downloaded":
            host, digest = row["host"], row["sha256"]
            if host not in VENDOR_HOSTS or not re.fullmatch(r"[a-f0-9]{64}", digest):
                raise ValueError("invalid vendor provenance receipt")
            value = f"{host}-{digest}"
        elif event in ("before-launch", "after-collision", "package-state"):
            value = row["state"]
        elif event == "exit":
            value = f"{row['vendorExit']}-{int(row['terminal'])}"
        elif event not in ("dispatch", "vendor-download-refused", "vendor-file-refused", "native-lock-collision",
                           "retry-not-safe", "unverified-installation"):
            raise ValueError("unknown vendor receipt event")
        if (not re.fullmatch(r"[0-9]{4}(?:-[0-9]{2}){2}T[0-9]{2}(?::[0-9]{2}){2}Z", at)
                or attempt not in (0, 1, 2) or not re.fullmatch(r"[a-z0-9.-]{1,96}", value)):
            raise ValueError("invalid vendor receipt")
        print(f"ArcBoxVendor:v1:{at}:{event}:{attempt}:{value}")


def vendor_collision(output, holders):
    apt_error = re.compile(rb"E: Could not get lock ([^ ]+?)"
                           rb"(?:\. It is held by process ([1-9][0-9]*)(?: \([^()\r\n]+\))?"
                           rb"| - open \(11: Resource temporarily unavailable\))")
    dpkg_error = re.compile(rb"dpkg: error: dpkg (frontend|database) lock was locked by another process with pid ([1-9][0-9]*)")
    matches = set()
    for line in output.splitlines():
        if m := apt_error.fullmatch(line):
            label = LOCKS.get(os.fsdecode(m[1]))
            if not label:
                return False
            matches.add((label, int(m[2]) if m[2] else None))
        elif m := dpkg_error.fullmatch(line):
            matches.add(("frontend" if m[1] == b"frontend" else "dpkg", int(m[2])))
        elif line.startswith((b"E:", b"dpkg: error:", b"W: Failed to fetch")) and not (
            re.fullmatch(rb"E: Unable to acquire the dpkg frontend lock \(/var/lib/dpkg/lock-frontend\), is another process using it\?", line)
            or line in (b"E: Unable to lock the administration directory (/var/lib/dpkg/), is another process using it?",
                        b"E: Unable to lock directory /var/lib/apt/lists/",
                        b"E: Unable to lock directory /var/cache/apt/archives/")
        ):
            return False
    return bool(matches) and all(any(label == name and pid and (owner is None or pid == owner)
                                     for name, pid in holders) for label, owner in matches)


def dpkg_read(*args):
    return subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, timeout=5,
                          env={**os.environ, "LC_ALL": "C"}, check=False)


def agent_package():
    try:
        result = dpkg_read("/usr/bin/dpkg-query", "-W", "-f=${Status}", "--", "azcmagent")
    except (OSError, subprocess.TimeoutExpired):
        return "unverified"
    if result.returncode == 0 and result.stdout == b"install ok installed":
        return "installed"
    if result.returncode == 1 and not result.stdout and result.stderr.strip() == b"dpkg-query: no packages found matching azcmagent":
        return "absent"
    return "unverified"


def retry_snapshot():
    # Do not replay a partly applied or otherwise uncertain installation.
    roots = ("/var/lib/dpkg/status", "/var/lib/dpkg/status-old", "/etc/apt/sources.list",
             "/etc/apt/sources.list.d", "/etc/apt/apt.conf.d", "/etc/apt/trusted.gpg",
             "/etc/apt/trusted.gpg.d", "/etc/apt/keyrings", "/usr/share/keyrings")
    try:
        if agent_package() != "absent" or not Path(roots[0]).is_file() or any(Path("/var/lib/dpkg/updates").iterdir()):
            return None
        if any(Path(p).exists() for p in ("/opt/azcmagent", "/var/opt/azcmagent",
                                          "/var/lib/GuestConfig", "/opt/GC_Ext", "/opt/GC_Service")):
            return None
        audit = dpkg_read("/usr/bin/dpkg", "--audit")
        if audit.returncode or audit.stdout or audit.stderr:
            return None
        stamp = []
        for root in map(Path, roots):
            paths = [root]
            if root.is_dir():
                paths.extend(sorted(root.iterdir()))
            for path in paths:
                try:
                    s = path.stat()
                    stamp.append((path, s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns))
                except FileNotFoundError:
                    stamp.append((path, None))
        return tuple(stamp)
    except (OSError, subprocess.TimeoutExpired):
        return None


def invoke_intact_vendor(path, directory):
    tail = b""
    eof = False
    drain_until = None
    with subprocess.Popen(["/bin/bash", str(path)], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True,
                          env={**os.environ, "LC_ALL": "C"}) as proc:
        with selectors.DefaultSelector() as stream:
            stream.register(proc.stdout, selectors.EVENT_READ)
            while drain_until is None or time.monotonic() < drain_until:
                if stream.select(0.1):
                    chunk = os.read(proc.stdout.fileno(), 8192)
                    if not chunk:
                        eof = True
                        break
                    tail = (tail + chunk)[-65537:]
                if proc.poll() is not None and drain_until is None:
                    drain_until = time.monotonic() + 1
        code = proc.wait()
        try:
            os.killpg(proc.pid, 0)
        except ProcessLookupError:
            terminal = eof
        else:
            terminal = False
    (directory / "installer.log").write_bytes(tail)
    state = "unavailable" if not eof else "truncated-or-limit" if len(tail) == 65537 else "captured" if tail else "empty"
    return 128 - code if code < 0 else code, state, tail, terminal


def install_vendor(wait):
    path = wait.directory / "install_linux_azcmagent.sh"
    try:
        host, digest, stamp = download_vendor(path)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        vendor_event(wait, "vendor-download-refused", attempt=0)
        return 125, "unavailable", "download"
    vendor_event(wait, "downloaded", attempt=0, host=host, sha256=digest)
    for attempt in (1, 2):
        phase = "before-launch" if attempt == 1 else "after-collision"
        if attempt == 1:
            if not wait.wait(phase=phase, poll=10):
                return 124, "unavailable", "controller"
            baseline = retry_snapshot()
        if wait.state and wait.clock() >= wait.state["deadline"]:
            wait.wait(phase=phase, poll=10)
            return 124, "unavailable", "controller"
        try:
            if vendor_stamp(path) != stamp:
                raise ValueError("downloaded file changed locally")
        except (OSError, ValueError):
            vendor_event(wait, "vendor-file-refused", attempt=attempt)
            return 125, "unavailable", "controller"
        vendor_event(wait, "dispatch", attempt=attempt)
        code, capture, output, terminal = invoke_intact_vendor(path, wait.directory)
        vendor_event(wait, "exit", attempt=attempt, vendorExit=code, terminal=terminal, capture=capture)
        package = agent_package() if terminal else "unverified"
        vendor_event(wait, "package-state", attempt=attempt, state=package)
        if code == 0:
            if terminal and package == "installed":
                return 0, capture, "native"
            vendor_event(wait, "unverified-installation", attempt=attempt)
            return 125, capture, "controller"
        if (not terminal or code not in (1, 2, 100) or capture != "captured"
                or not vendor_collision(output, list(wait.observe()))):
            return code, capture, "native"
        vendor_event(wait, "native-lock-collision", attempt=attempt)
        if attempt != 1 or package != "absent" or baseline is None or retry_snapshot() != baseline:
            vendor_event(wait, "retry-not-safe", attempt=attempt)
            return code, capture, "native"
        (wait.directory / "first-package-error.log").write_bytes(output)
        if not wait.wait(contended=True, phase="after-collision", poll=10):
            return 124, capture, "controller"
        if retry_snapshot() != baseline or list(wait.observe()):
            vendor_event(wait, "retry-not-safe", attempt=attempt)
            return code, capture, "native"


def main(argv):
    mode, directory, *args = argv
    wait = LockWait(directory)
    if mode == "install-vendor":
        capture = wait.directory.lstat()
        if (os.geteuid() != 0 or wait.directory.parent != Path("/var/lib/arcbox-provisioning")
                or capture.st_uid != 0 or not stat.S_ISDIR(capture.st_mode)
                or stat.S_IMODE(capture.st_mode) != 0o700
                or not re.fullmatch(r"package\.[a-zA-Z0-9]{10}", wait.directory.name)):
            raise ValueError("expected a private vendor capture directory")
        code, state, source = install_vendor(wait)
        print(f"{utc()} {state} {source}")
        return code
    if mode == "wait":
        return 0 if wait.wait() else 124
    if mode == "command":
        with serialized(wait) as acquired:
            return run_package_command(wait, args) if acquired else 124
    if mode == "lab-package":
        return run_lab_package(wait, args[0])
    if mode == "install-lab-package":
        if os.geteuid() != 0:
            raise ValueError("Lab package dispatch requires root")
        # Match the PowerShell receipt parsers and the Arc installer's package.XXXXXXXXXX.
        capture = wait.directory / f"package.{secrets.token_hex(5)}"
        capture.mkdir(mode=0o700)
        operation = LockWait(capture)
        print(f"ArcBoxAptCapture:{capture.name}", flush=True)
        code = run_lab_package(operation, args[0])
        main(["emit", str(capture)])
        return code
    if mode == "configure-maintenance":
        return configure_maintenance()
    if mode == "maintenance":
        with tempfile.TemporaryDirectory(prefix="maintenance.", dir=wait.directory) as capture:
            operation = LockWait(capture)
            try:
                return maintain(operation)
            finally:
                if operation.state.get("result") == "timeout":
                    print("ArcBox maintenance APT lock timed out after a bounded wait (exit 124). "
                          "See the following lock evidence in the service journal.", file=sys.stderr)
                    with (operation.directory / "apt-wait.jsonl").open(encoding="ascii") as log:
                        for line in log:
                            print(line.rstrip(), file=sys.stderr)
    if mode == "emit" and (Path(directory) / "controller-unavailable").is_file():
        print("ArcBoxAptControllerUnavailable")
    if mode == "emit" and wait.state:
        state = wait.state
        capture = Path(directory).name
        print(f"ArcBoxAptWait:v1:{state['start']}:{state['end']}:{int(state['waited'])}:"
              f"{state['count']}:{state['result']}:{state['native'] or 0}:{capture}")
    if mode == "emit":
        emit_vendor_events(wait)
    return 0


if __name__ == "__main__":
    os.umask(0o077)
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError):
        if len(sys.argv) >= 3 and sys.argv[1] in ("wait", "command", "lab-package"):
            try:
                (Path(sys.argv[2]) / "controller-unavailable").touch()
            except OSError:
                print("ArcBox could not retain the controller error state.", file=sys.stderr)
        print("ArcBox APT lock controller unavailable or vendor not verified.", file=sys.stderr)
        sys.exit(125)
