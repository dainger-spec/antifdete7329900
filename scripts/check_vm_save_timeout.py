#!/usr/bin/env python3
"""Exercise Lock/Quit with a stalled disposable guest on Apple Silicon.

Build the debug SettingsCheck app with VM=1. Supply its path and an idle
installed base, or just a supported hardware model for a fresh empty guest.
Allow about two minutes and 4 GiB RAM. --late-save delays this helper only,
then checks that its real save can complete after the normal deadline.
"""
import argparse
import ctypes
import fcntl
import os
import plistlib
import shutil
import stat
import subprocess
import tempfile
from contextlib import ExitStack
from pathlib import Path


def clone_base(source, destination):
    destination.mkdir(mode=0o700)
    clone = ctypes.CDLL(None, use_errno=True).clonefile
    clone.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
    with ExitStack() as stack:
        for folder in (source.parent, source):
            fd = os.open(folder, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
            stack.callback(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        for name in ("disk.img", "aux.img", "hardware-model.bin", "machine-id.bin"):
            original, copy = source / name, destination / name
            if not stat.S_ISREG(original.lstat().st_mode):
                raise ValueError("Expected regular base files")
            if clone(os.fsencode(original), os.fsencode(copy), 0):
                raise OSError(ctypes.get_errno(), "APFS clone failed")
            if original.samefile(copy) or original.stat().st_size != copy.stat().st_size:
                raise RuntimeError("Expected an independent clone")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--base", type=Path)
    source.add_argument("--model", type=Path)
    parser.add_argument("--late-save", action="store_true")
    args = parser.parse_args()
    contents = args.app.resolve(strict=True) / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != "io.lumenbrowser.SettingsCheck" or "PBAccountServerURL" in info:
        parser.error("Use an isolated SettingsCheck build")
    if not (contents / "MacOS/LumenVM").is_file():
        parser.error("Build with VM=1")
    minimum = 22 if args.base else 12
    if shutil.disk_usage(tempfile.gettempdir()).free < minimum * 2**30:
        parser.error(f"Leave at least {minimum} GiB free for the test")
    root = Path(tempfile.mkdtemp(prefix="lumen-settings-vmtimeout-")).resolve()
    try:
        if args.base:
            clone_base(args.base.resolve(strict=True), root / "base")
        else:
            base = root / "base"
            base.mkdir(mode=0o700)
            seed = Path(__file__).parent / "fixtures/VMEmptyDisk.swift"
            subprocess.run(["swift", seed, base, args.model.resolve(strict=True)], check=True)
            with (base / "disk.img").open("xb") as disk:
                disk.truncate(64 << 30)
        tmp = root / "tmp"
        tmp.mkdir(mode=0o700)
        env = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "LOGNAME") if k in os.environ}
        env.update(TMPDIR=str(tmp) + "/", PRIVACYBROWSER_VAULT_DIR=str(root / "vault"),
                   PB_GEO_SERVICES_OFF="1", LUMEN_SETTINGS_PHASE="vm-save-late" if args.late_save else "vm-save-timeout")
        subprocess.run([contents / "MacOS/Lumen", "--check-settings-flow",
                        "-ApplePersistenceIgnoreState", "YES"], env=env, check=True)
    except BaseException:
        print("Inspect the temporary guest before removing", root, flush=True)
        raise
    shutil.rmtree(root)


if __name__ == "__main__":
    main()
