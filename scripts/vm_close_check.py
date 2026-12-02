#!/usr/bin/env python3
"""Check early close and wake on an Apple Silicon Mac with an installed Lumen VM base.

python3 scripts/vm_close_check.py --app /path/to/Lumen.app --base /path/to/VirtualMachines/base
The helper clones the base into a temporary directory on the same volume.
"""
import argparse
import fcntl
import os
import select
import time
import json
from pathlib import Path
import subprocess
import tempfile


def check_run(helper, request, commands, *, woke, asleep):
    # Closing stdin also exercises the stop request sent when the manager goes away.
    lines = [json.dumps(request), *commands]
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
          f"{'state saved' if asleep else 'shut down'}", flush=True)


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
        for relative in ("tools/lumen-guest.sh", "tools/update.sh", "share/lumen-guest.sh"):
            tool = files / relative
            if tool.read_bytes() != (bundled / tool.name).read_bytes() or not os.access(tool, os.X_OK):
                raise RuntimeError(f"Missing or outdated guest tool: {relative}")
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


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--app", type=Path, required=True)
    args.add_argument("--base", type=Path, required=True)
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
        check_run(helper, request, ["stop", "stop"], woke=False, asleep=True)
        check_run(helper, request, ["stop"], woke=True, asleep=True)
        check_run(helper, request, ["stop", "shutdown", "stop"], woke=True, asleep=False)
        check_run(helper, request, [], woke=False, asleep=True)
        check_concurrent_run(helper, request)
        check_run(helper, request, ["stop"], woke=True, asleep=True)


if __name__ == "__main__":
    main()
