#!/usr/bin/env python3
"""Exercise the packaged LumenVM on a bounded disposable APFS image.

Requires Apple silicon, Xcode and a supported test hardware-model.bin.
Only the public hardware model is used. The guest has a new identity, fresh
auxiliary storage, an empty sparse disk, no installed OS and no network.
"""
import argparse
import errno
import json
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

from vm_close_check import Guest, check_run


MIB = 1 << 20


def reserve(volume, target, step, allow_full=False):
    # Never fill the host volume, even if the mount disappeared.
    if not volume.is_mount() or not (5 << 30) < shutil.disk_usage(volume).total <= (6 << 30):
        raise RuntimeError("Expected the disposable 6 GiB volume")
    with (volume / "reserve").open("ab", buffering=0) as file:
        if os.fstat(file.fileno()).st_dev == volume.parent.stat().st_dev:
            raise RuntimeError("Refusing to reserve space outside the test image")
        block = bytes(step * MIB)
        while shutil.disk_usage(volume).free >= target * MIB and file.tell() < 6 << 30:
            try:
                file.write(block)
            except OSError as error:
                if not allow_full or error.errno != errno.ENOSPC:
                    raise
                # Leave room for the helper's small metadata writes.
                file.truncate(file.tell() - 3 * MIB)
                break
        os.fsync(file.fileno())


def exercise(helper, model, volume):
    base = volume / "base"
    base.mkdir()
    seed = Path(__file__).parent / "fixtures/VMEmptyDisk.swift"
    subprocess.run(["swift", str(seed), str(base), str(model)], check=True)
    with (base / "disk.img").open("xb") as file:
        file.truncate(64 << 30)
    folder = volume / "guest"
    request = dict(mode="run", machineDirectory=str(folder), baseDirectory=str(base),
                   libraryDirectory=str(volume), cores=2, memoryBytes=4 << 30, diskBytes=64 << 30,
                   display=dict(pixelsWide=1280, pixelsHigh=800, pixelsPerInch=110),
                   network="closed", sound=False, blockedHosts=[], windowTitle="Lumen VM disk check",
                   texts={}, sharesClipboard=False, transfersFiles=False, keepsState=True,
                   stateStamp="disk-check")
    reserve(volume, 100, 8)
    guest = Guest(helper, request)
    try:
        guest.send(json.dumps(request))
        guest.wait("started")
        reserve(volume, 2, 1, allow_full=True)
        print("Available before save:", shutil.disk_usage(volume).free, flush=True)
        guest.send("stop")
        event = guest.wait("notKept")
        if event.get("failure") != "noRoom" and event.get("lowSpaceAtSave") is not True:
            raise RuntimeError("The failed save offered no disk space guidance")
        if guest.wait("stopped").get("asleep") or guest.process.wait(timeout=25):
            raise RuntimeError("The helper reported a successful sleep or did not stop cleanly")
    finally:
        guest.close()
    if any((folder / name).exists() for name in ("state.vzvmsave", "state.json")):
        raise RuntimeError("Incomplete sleep left on disk")
    print("PASS failed save, low space reported, incomplete state removed", flush=True)
    (volume / "reserve").unlink()
    check_run(helper, request, ["stop"], woke=False, asleep=True)
    check_run(helper, request, ["stop"], woke=True, asleep=True)


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("--app", type=Path, required=True)
    args.add_argument("--model", type=Path, required=True)
    options = args.parse_args()
    helper = (options.app / "Contents/MacOS/LumenVM").resolve(strict=True)
    model = options.model.resolve(strict=True)
    if shutil.disk_usage(tempfile.gettempdir()).free < 12 << 30:
        raise RuntimeError("Need 12 GiB free for the disposable image and headroom")
    root = Path(tempfile.mkdtemp(prefix="lumen-save-space-"))
    disk, volume = root / "lab.sparsebundle", root / "volume"
    try:
        subprocess.run(["hdiutil", "create", "-type", "SPARSEBUNDLE", "-size", "6g", "-fs", "APFS",
                        "-volname", "LumenSaveSpace", disk], check=True)
        subprocess.run(["hdiutil", "attach", "-nobrowse", "-noautoopen", "-mountpoint", volume, disk], check=True)
        exercise(helper, model, volume)
    finally:
        if volume.is_mount():
            subprocess.run(["hdiutil", "detach", volume], check=True)
        if not volume.is_mount():
            shutil.rmtree(root)


if __name__ == "__main__":
    main()
