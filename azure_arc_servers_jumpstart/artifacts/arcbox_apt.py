#!/usr/bin/env python3
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager


BUDGET = 1800
VENDOR_SHA256 = "a41c8b0626e41aac6c51a9c01a0c35e87cedc77bdd38155a416b1a49bf1e9101"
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
                              "locks": [{"name": label, "pid": pid} for label, pid in locks]}), file=log)

    def wait(self, contended=False, native=None, observe=None):
        # The observer override uses the same budget and receipt for lock races.
        observe = observe or self.observe
        locks = list(observe())
        if not (locks or contended):
            return True
        begin = self.clock()
        if not self.state:
            self.state = {"deadline": begin + BUDGET, "start": utc(), "waited": 0.0, "count": 0}
        self.state["count"] += 1
        self.state.update(result="waiting", end=utc(), native=native)
        self.save()
        self.log("waiting", 0, locks)
        next_progress = begin + 60
        # A conflicting invocation may already have released its lock by the first probe.
        if contended and not locks:
            self.sleep(min(1, max(0, self.state["deadline"] - begin)))
        while True:
            now = self.clock()
            elapsed = now - begin
            if now >= self.state["deadline"] or not locks:
                result = "timeout" if now >= self.state["deadline"] else "released"
                self.state.update(result=result, end=utc(), waited=self.state["waited"] + elapsed)
                self.save()
                self.log(result, elapsed, locks)
                return result == "released"
            if now >= next_progress:
                self.log("waiting", elapsed, locks)
                next_progress = now + 60
            self.sleep(min(5, self.state["deadline"] - now))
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


def prepare(vendor, directory):
    path = Path(vendor)
    if path.stat().st_size > 200000:
        raise ValueError("vendor exceeds reviewed size")
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != VENDOR_SHA256:
        raise ValueError("vendor digest not reviewed")
    source = data.decode("utf-8")
    # Replace the vendor's five-minute gate and route its APT entry points through the same budget.
    source, gates = re.subn(r"(?m)^function verify_apt_not_busy \{[\s\S]*?^\}",
                            'function verify_apt_not_busy { arcbox_wait_gate; }', source)
    source, sites = re.subn(
        r"(?m)^([ \t]*)sudo (?=(?:-E )?(?:(?:https_proxy=\$\{proxy\}|DEBIAN_FRONTEND=noninteractive) )*(?:apt(?:-get)? |dpkg -i ))",
        r"\1arcbox_package_command ", source)
    if gates != 1 or sites != 19:
        raise ValueError("unexpected APT entry points")
    prefix = """#!/bin/bash
arcbox_wait_gate() {
    python3 "$ARCBOX_APT_HELPER" wait "$ARCBOX_APT_WORK" || exit "$?"
}
arcbox_package_command() {
    local code=0
    python3 "$ARCBOX_APT_HELPER" command "$ARCBOX_APT_WORK" "$@" || code=$?
    if [ "$code" -eq 124 ] || [ "$code" -eq 125 ]; then exit "$code"; fi
    return "$code"
}
arcbox_wait_gate
"""
    out = Path(directory) / "vendor-candidate.sh"
    out.write_bytes((prefix + source).encode("utf-8"))


def main(argv):
    mode, directory, *args = argv
    if mode == "prepare":
        prepare(args[0], directory)
        return 0
    wait = LockWait(directory)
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
        print("ArcBox APT lock controller unavailable or vendor contract not verified.", file=sys.stderr)
        sys.exit(125)
