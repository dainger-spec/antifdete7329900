#!/usr/bin/env python3
"""Check early close and wake on an Apple Silicon Mac with an installed Lumen VM base.

python3 scripts/vm_close_check.py --app /path/to/Lumen.app --base /path/to/VirtualMachines/base
The helper clones the base into a temporary directory on the same volume.
"""
import argparse
import fcntl
import hashlib
import os
import select
import time
import uuid
import json
from pathlib import Path
import subprocess
import tempfile


def check_run(helper, request, commands, *, woke, asleep):
    # Closing stdin also exercises the stop request sent when the manager goes away.
    lines = [json.dumps(request), *commands]
    began = time.monotonic()
    run = subprocess.run([str(helper)], input="\n".join(lines) + "\n", text=True,
                         capture_output=True, timeout=110)
    events = [json.loads(line) for line in run.stdout.splitlines() if line.strip()]
    lifecycle = [(event["kind"], bool(event.get("woke") or event.get("asleep")))
                 for event in events if event["kind"] in {"started", "stopped", "notKept", "failed"}]
    folder = Path(request["machineDirectory"])
    saved = [(folder / name).is_file() for name in ("state.vzvmsave", "state.json")]
    if run.returncode or lifecycle != [("started", woke), ("stopped", asleep)] or saved != [asleep, asleep]:
        raise RuntimeError(f"exit {run.returncode}, events {lifecycle}, state files {saved}\n{run.stderr}")
    print(f"PASS {'wake' if woke else 'cold start'}, {' '.join(commands) or 'manager disconnected'}, "
          f"{'state saved' if asleep else 'shut down'} in {time.monotonic() - began:.2f}s", flush=True)


def check_concurrent_run(helper, request):
    # Keep the owner's command pipe open while a second helper tries the same directory.
    owner = subprocess.Popen([str(helper)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL)
    first_settings = "LUMEN_TEST=first\n"
    second_settings = "LUMEN_TEST=second\n"
    files = Path(request["machineDirectory"])
    marker = files / "share/lumen-clipboard"
    settings = files / "share/lumen-settings.env"
    try:
        bundled = helper.parent.parent / "Resources/VMGuest"
        tools = files / "tools"
        tools.mkdir(exist_ok=True)
        (tools / ("approved-" + "0" * 64)).touch()
        first = dict(request, guestSettingsText=first_settings, guestToolsDirectory=str(bundled), placesWallpaper=True)
        owner.stdin.write((json.dumps(first) + "\n").encode())
        owner.stdin.flush()
        deadline = time.monotonic() + 50
        pending = b""
        started = False
        while not started:
            timeout = deadline - time.monotonic()
            if timeout <= 0 or not select.select([owner.stdout], [], [], timeout)[0]:
                raise RuntimeError("First helper did not open the guest")
            chunk = os.read(owner.stdout.fileno(), 65536)
            if not chunk:
                raise RuntimeError("First helper exited before startup")
            pending += chunk
            while b"\n" in pending:
                line, pending = pending.split(b"\n", 1)
                started |= json.loads(line)["kind"] == "started"
        fd = os.open(request["libraryDirectory"], os.O_DIRECTORY | os.O_RDONLY)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise RuntimeError("The live helper allowed exclusive removal of its library")
        finally:
            os.close(fd)
        wallpaper_size = files / "share/.lumen-wallpaper-size"
        deadline = time.monotonic() + 8
        while not wallpaper_size.is_file() and time.monotonic() < deadline:
            time.sleep(0.05)
        if (wallpaper_size.read_text() != "1280x800"
                or not (files / "share/lumen-wallpaper.png").read_bytes().startswith(b"\x89PNG\r\n\x1a\n")):
            raise RuntimeError("Guest wallpaper was not prepared for its display")
        for relative in ("tools/lumen-guest.sh", "tools/update.sh", "tools/Update Lumen Tools.command", "share/lumen-guest.sh"):
            tool = files / relative
            if tool.read_bytes() != (bundled / tool.name).read_bytes() or not os.access(tool, os.X_OK):
                raise RuntimeError(f"Missing or outdated guest tool: {relative}")
        digest = hashlib.sha256((bundled / "lumen-guest.sh").read_bytes()).hexdigest()
        approval = tools / ("approved-" + digest)
        if list(tools.glob("approved-*")) != [approval] or not approval.is_file() or approval.is_symlink():
            raise RuntimeError("The tools volume must authorize only the current bundled script")
        marker.write_bytes(b"owner's clipboard offer")
        contender = subprocess.run([str(helper)], input=json.dumps(dict(request, guestSettingsText=second_settings)) + "\n",
                                   text=True, capture_output=True, timeout=15)
        events = [json.loads(line) for line in contender.stdout.splitlines()]
        if (contender.returncode != 1 or len(events) != 1 or events[0].get("kind") != "failed" or events[0].get("failure") != "inUse"
                or marker.read_bytes() != b"owner's clipboard offer" or settings.read_text() != first_settings):
            raise RuntimeError("Duplicate launch did not preserve the running guest")
        tail, _ = owner.communicate(input=b"stop\n", timeout=90)
        terminal = [json.loads(line) for line in (pending + tail).splitlines()]
        if owner.returncode or not any(event["kind"] == "stopped" and event.get("asleep") for event in terminal):
            raise RuntimeError("The original helper could not save after the duplicate launch")
    finally:
        if owner.poll() is None:
            owner.kill()
            owner.wait()
    print("PASS duplicate refused, original settings and clipboard intact, guest saved", flush=True)
    print("PASS library protected, bundled guest scripts and wallpaper installed", flush=True)


class Guest:
    """Only for the disposable pair below. Keep unread events across commands."""

    def __init__(self, helper, request):
        self.process = subprocess.Popen([str(helper)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.DEVNULL)
        self.pending = b""
        self.request = request

    def send(self, line):
        self.process.stdin.write((line + "\n").encode())
        self.process.stdin.flush()

    def wait(self, kind):
        deadline = time.monotonic() + 90
        while time.monotonic() < deadline:
            if b"\n" not in self.pending:
                if not select.select([self.process.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                    break
                chunk = os.read(self.process.stdout.fileno(), 65536)
                if not chunk:
                    raise RuntimeError(f"Guest exited before {kind}")
                self.pending += chunk
                continue
            line, self.pending = self.pending.split(b"\n", 1)
            event = json.loads(line)
            if event["kind"] == kind:
                return event
            if event["kind"] in ("notKept", "failed", "stopped"):
                raise RuntimeError(f"Unexpected {event['kind']} ({event.get('failure')}) waiting for {kind}")
        raise RuntimeError(f"Guest did not report {kind}")

    def respond(self):
        token = str(uuid.uuid4()).upper()
        self.send("capture " + token)
        reply = self.wait("placement")
        if reply.get("placementRequest") != token or not reply.get("placement"):
            raise RuntimeError("Guest window did not answer its own request")

    def save(self):
        began = time.monotonic()
        self.send("stop")
        if not self.wait("stopped").get("asleep") or self.process.wait(timeout=20):
            raise RuntimeError("Guest did not sleep cleanly")
        print(f"PASS saved in {time.monotonic() - began:.2f}s", flush=True)

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        self.process.stdin.close()
        self.process.stdout.close()


def check_ready_times(helper, request):
    """Time Tools' ready signal separately from the host helper's started event."""
    from concurrent.futures import ThreadPoolExecutor
    import shutil
    import stat

    def ready(folder, revision):
        # Never print the guest's settings. Read only a bounded regular status file.
        try:
            fd = os.open(folder / "share/lumen-status.env", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return None
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise RuntimeError("Expected a regular guest status file")
            fields = dict(line.split(b"=", 1) for line in stream.read(16384).splitlines() if b"=" in line)
        if fields.get(b"LUMEN_READY_REVISION") != revision.encode():
            return None
        return int(fields[b"LUMEN_TOOLS_VERSION"])

    def start(guest):
        began = time.monotonic()
        guest.send(json.dumps(guest.request))
        if guest.wait("started").get("woke"):
            raise RuntimeError("Expected a cold start")
        started = time.monotonic() - began
        folder = Path(guest.request["machineDirectory"])
        while time.monotonic() - began < 180:
            version = ready(folder, guest.request["stateStamp"])
            if version is not None:
                elapsed = time.monotonic() - began
                guest.respond()
                print(f"PASS {folder.name} started={started:.2f}s ready={elapsed:.2f}s Tools={version}", flush=True)
                return
            if guest.process.poll() is not None:
                break
            time.sleep(0.1)
        raise RuntimeError("Missing fresh Tools ready signal. Use a signed-out test base with automatic login.")

    def save(guest):
        folder = Path(guest.request["machineDirectory"])
        began = time.monotonic()
        guest.send("stop")
        if not guest.wait("stopped").get("asleep") or guest.process.wait(timeout=20):
            raise RuntimeError("Guest did not sleep cleanly")
        elapsed = time.monotonic() - began
        state = (folder / "state.vzvmsave").stat()
        print(f"PASS {folder.name} saved={elapsed:.2f}s allocated={state.st_blocks * 512} bytes", flush=True)

    for count in (1, 2):
        root = Path(request["libraryDirectory"])
        if shutil.disk_usage(root).free < 16 << 30:
            raise RuntimeError("Leave at least 16 GiB free for guest copies and saves")
        with tempfile.TemporaryDirectory(dir=root, prefix="ready-") as scratch:
            guests = []
            try:
                for index in range(count):
                    name = f"set{count}-{index + 1}"
                    revision = uuid.uuid4().hex
                    child = dict(request, libraryDirectory=scratch, machineDirectory=str(Path(scratch) / name),
                                 windowTitle="Lumen readiness " + name, stateStamp=revision,
                                 guestToolsDirectory=str(helper.parent.parent / "Resources/VMGuest"),
                                 guestSettingsText=f"LUMEN_REVISION={revision}\nLUMEN_OPEN_SAFARI=0\n")
                    guests.append(Guest(helper, child))
                with ThreadPoolExecutor(max_workers=count) as pool:
                    list(pool.map(start, guests))
                    list(pool.map(save, guests))
                for guest in guests:
                    check_run(helper, guest.request, ["stop"], woke=True, asleep=True)
                print(f"PASS {count} guest(s) woke and saved again", flush=True)
            finally:
                for guest in guests:
                    guest.close()


def check_pair(helper, request):
    guests = []
    try:
        for label in ("A", "B"):
            child = dict(request, machineDirectory=str(Path(request["libraryDirectory"]) / label),
                         windowTitle="Lumen pair " + label, stateStamp="pair-" + label)
            guest = Guest(helper, child)
            guests.append(guest)
            began = time.monotonic()
            guest.send(json.dumps(child))
            if guest.wait("started").get("woke"):
                raise RuntimeError("Unexpected saved state in a new guest")
            print(f"PASS {label} started in {time.monotonic() - began:.2f}s", flush=True)
        first, second = guests
        first.respond()
        second.respond()
        first.save()
        second.respond()
        print("PASS second window answered after the first helper exited", flush=True)
        second.save()
        for guest in guests:
            check_run(helper, guest.request, ["stop"], woke=True, asleep=True)
        print("PASS both guests resumed independently", flush=True)
    finally:
        for guest in guests:
            guest.close()


def check_interruption(helper, request):
    # Only called for a new machine inside main's TemporaryDirectory.
    folder = Path(request["machineDirectory"])
    state, note = folder / "state.vzvmsave", folder / "state.json"
    guest = Guest(helper, request)
    try:
        guest.send(json.dumps(request))
        guest.wait("started")
        guest.send("stop")
        deadline = time.monotonic() + 45
        while not state.exists() or state.stat().st_size == 0:
            if guest.process.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError("Did not observe an in-progress save")
            time.sleep(0.005)
        # Interrupt just this test helper, while it writes the temporary guest.
        guest.process.kill()
        guest.process.wait()
        if not state.is_file() or note.exists():
            raise RuntimeError("Missed the incomplete-save interval")
    finally:
        guest.close()

    guest = Guest(helper, request)
    try:
        guest.send(json.dumps(request))
        event = guest.wait("started")
        if event.get("woke") or event.get("notWoken") != "stale":
            raise RuntimeError("Incomplete state was not reported as stale")
        guest.respond()
        print("PASS interrupted save rejected, cold start reported and window answered", flush=True)
        # Simulate a refused metadata write after the large file succeeds.
        # The unexpected directory must survive, and no usable sleep may be reported.
        note.mkdir()
        marker = note / "keep"
        marker.write_text("fixture")
        guest.send("stop")
        guest.wait("notKept")
        if guest.wait("stopped").get("asleep") or guest.process.wait(timeout=25):
            raise RuntimeError("Failed metadata write reported as a successful sleep")
        if state.exists() or marker.read_text() != "fixture":
            raise RuntimeError("Unsafe cleanup after metadata write failure")
        marker.unlink()
        note.rmdir()
        print("PASS failed metadata write reported, incomplete state removed, unrelated file retained", flush=True)
    finally:
        guest.close()
    check_run(helper, request, ["stop"], woke=False, asleep=True)
    before = (state.stat().st_ino, state.stat().st_size, note.read_bytes())
    with (folder / "aux.img").open("r+b") as image:
        fcntl.flock(image, fcntl.LOCK_EX | fcntl.LOCK_NB)
        blocked = subprocess.run([str(helper)], input=json.dumps(request) + "\nstop\n", text=True,
                                 capture_output=True, timeout=25)
        events = [json.loads(line) for line in blocked.stdout.splitlines()]
        if not blocked.returncode or not any(e.get("failure") == "inUse" for e in events):
            raise RuntimeError("Persistent image lock was not reported as busy")
    if before != (state.stat().st_ino, state.stat().st_size, note.read_bytes()):
        raise RuntimeError("Busy launch changed the saved state")
    print("PASS persistent image lock refused without changing sleep", flush=True)
    check_run(helper, request, ["stop"], woke=True, asleep=True)


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--app", type=Path, required=True)
    args.add_argument("--base", type=Path, required=True)
    cases = args.add_mutually_exclusive_group()
    cases.add_argument("--interrupt-save", action="store_true",
                       help="Interrupt a disposable guest during sleep and verify recovery after a write failure")
    cases.add_argument("--ready-times", action="store_true",
                      help="Time Tools readiness and save for one and two guests on an idle signed-out test base")
    cases.add_argument("--pair", action="store_true",
                      help="Run two independent temporary guests instead (4 GiB each plus host overhead)")
    cases.add_argument("--checkpoint-probe", action="store_true",
                       help="Test APFS directory exchange and full hashes on a new isolated guest (slow)")
    options = args.parse_args()
    helper = (options.app / "Contents/MacOS/LumenVM").resolve(strict=True)
    base = options.base.resolve(strict=True)
    if not (base / "disk.img").is_file():
        args.error("--base must contain an installed guest")
    with tempfile.TemporaryDirectory(dir=base.parent, prefix="vm-close-check-") as scratch:
        request = dict(mode="run", machineDirectory=str(Path(scratch) / "guest"), baseDirectory=str(base), libraryDirectory=scratch,
                       cores=2, memoryBytes=4 << 30, diskBytes=64 << 30,
                       display=dict(pixelsWide=1280, pixelsHigh=800, pixelsPerInch=110),
                       network="closed", sound=False, blockedHosts=[], windowTitle="Lumen VM close check",
                       texts={}, sharesClipboard=False, transfersFiles=False, keepsState=True,
                       stateStamp="early-close-check")
        if options.ready_times:
            check_ready_times(helper, request)
            return
        if options.checkpoint_probe:
            from vm_checkpoint_probe import probe
            probe(helper, request, check_run)
            return
        if options.interrupt_save:
            check_interruption(helper, request)
            return
        if options.pair:
            check_pair(helper, request)
            return
        check_run(helper, request, ["stop", "stop"], woke=False, asleep=True)
        check_run(helper, request, ["stop"], woke=True, asleep=True)
        check_run(helper, request, ["stop", "shutdown", "stop"], woke=True, asleep=False)
        check_run(helper, request, [], woke=False, asleep=True)
        check_concurrent_run(helper, request)
        check_run(helper, request, ["stop"], woke=True, asleep=True)


if __name__ == "__main__":
    main()
