#!/usr/bin/env python3
"""Exercise VM templates, projects, limits, storage or guest activity on a disposable macOS base.

Supply a SettingsCheck debug app built with VM=1 and a VirtualMachines directory
containing base.json and base/. The test boots a guest. Use a signed-out test
base on APFS. Only independent clones under the printed fixture path are run.
The fixture, including screenshots, stays there for inspection after exit.
--limit runs up to two guests and checks which of their processes is frontmost.
--space mounts a new small image and moves only the disposable vault after exit.
--usage needs a base with current guest tools. With earlier tools it tries one
full shutdown and restart, then reports the version from the current boot.
"""
import argparse
import contextlib
import ctypes
import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import tempfile
import threading


def clone_base(source: Path, dest: Path) -> None:
    clone = ctypes.CDLL(None, use_errno=True).clonefile
    clone.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    clone.restype = ctypes.c_int
    (dest / "base").mkdir(parents=True, mode=0o700)
    with contextlib.ExitStack() as stack:
        for directory in (source, source / "base"):
            fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            stack.callback(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        for name in ("base.json", "base/disk.img", "base/aux.img",
                     "base/hardware-model.bin", "base/machine-id.bin"):
            original, copy = source / name, dest / name
            if not stat.S_ISREG(original.lstat().st_mode):
                raise ValueError(f"Expected a regular file for {name}")
            if clone(os.fsencode(original), os.fsencode(copy), 0):
                err = ctypes.get_errno()
                raise OSError(err, os.strerror(err), name)
            if original.samefile(copy) or original.stat().st_size != copy.stat().st_size:
                raise ValueError(f"Expected an independent clone of {name}")


def check_space(fixture, command, env, filesystem):
    """Use a real small destination, then reopen the test vault on its roomy APFS host."""
    image = fixture / "small.dmg"
    volume = fixture / "small"
    system = fixture / "VirtualMachines"
    subprocess.run(["hdiutil", "create", "-size", "256m", "-fs", filesystem, "-volname",
                    "LumenMachineFixture", image], check=True)
    subprocess.run(["hdiutil", "attach", "-nobrowse", "-noautoopen", "-mountpoint", volume, image], check=True)
    try:
        if not volume.is_mount() or shutil.disk_usage(volume).total > 256 << 20:
            raise RuntimeError("Expected bounded test destination")
        small = volume / "lumen-settings-small"
        staged = small / "VirtualMachines"
        staged.mkdir(parents=True, mode=0o700)
        shutil.copyfile(system / "base.json", staged / "base.json")
        # Only the disposable system is outside the small image. The real
        # destination for any new disk is inside it. No personal library links.
        (staged / "base").symlink_to(system / "base", target_is_directory=True)
        limited = dict(env, PRIVACYBROWSER_VAULT_DIR=str(small / "vault"), LUMEN_VM_SPACE_CHECK="1")
        subprocess.run(command, env=limited, check=True, timeout=150)
        for name in ("space-list.png", "space-project.png"):
            shutil.copyfile(small / name, fixture / name)
        # The process has exited. Copy only the test vault, then put the
        # independent base back in its normal location before booting.
        shutil.copytree(small / "vault", fixture / "vault", symlinks=True,
                        ignore=lambda folder, names: {"VirtualMachines"} if Path(folder) == small / "vault" else set())
    finally:
        subprocess.run(["hdiutil", "detach", volume], check=True)
    system.rename(fixture / "vault/VirtualMachines")
    subprocess.run(command, env=dict(env, LUMEN_SETTINGS_PHASE="vm-space-reopen"), check=True, timeout=180)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--library", type=Path, required=True)
    parser.add_argument("--scratch", type=Path, help="Existing directory on the same APFS volume")
    parser.add_argument("--language", choices=("en", "ru"), default="en")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--space", choices=("APFS", "HFS+"), help="Refuse a small destination, then reopen on APFS")
    mode.add_argument("--usage", action="store_true", help="Measure two guests with current tools, including wake")
    mode.add_argument("--limit", action="store_true", help="Check two guests, the third refusal, focus and retry")
    mode.add_argument("--project", action="store_true", help="Check a mixed project with local pages instead")
    args = parser.parse_args()
    contents = args.app.resolve() / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != "io.lumenbrowser.SettingsCheck" or "PBAccountServerURL" in info:
        parser.error("Use a dedicated SettingsCheck debug build")
    if not (contents / "MacOS/LumenVM").is_file():
        parser.error("Build with VM=1")
    fixture = Path(tempfile.mkdtemp(prefix="lumen-settings-", dir=args.scratch)).resolve()
    print(f"Test fixture and screenshots in {fixture}", flush=True)
    (fixture / "tmp").mkdir(mode=0o700)
    clone_base(args.library, fixture / "VirtualMachines")
    env = os.environ.copy()
    for key in ("PB_ACCOUNT_SERVER_URL", "PB_ENTITLEMENT_PUBLIC_KEYS"):
        env.pop(key, None)
    env.update(TMPDIR=str(fixture / "tmp") + "/", PRIVACYBROWSER_VAULT_DIR=str(fixture / "vault"),
               PRIVACYBROWSER_LANG=args.language, PB_GEO_SERVICES_OFF="1", PB_SAFARI_CHROME="1",
               LUMEN_SETTINGS_PHASE="vm-templates-live")
    env.pop("LUMEN_MIXED_PROJECT_PORT", None)
    env.pop("LUMEN_VM_USAGE_CHECK", None)
    if args.usage:
        env["LUMEN_VM_USAGE_CHECK"] = "1"
    env.pop("LUMEN_VM_SPACE_CHECK", None)
    env.pop("LUMEN_VM_LIMIT_CHECK", None)
    if args.limit:
        env["LUMEN_VM_LIMIT_CHECK"] = "1"
    command = [contents / "MacOS/Lumen", "--check-settings-flow", "-ApplePersistenceIgnoreState", "YES"]
    if args.space:
        check_space(fixture, command, env, args.space)
        return
    if not args.project:
        subprocess.run(command, env=env, check=True, timeout=720 if args.usage else 360)
        return

    expected = {"/First", "/Second", "/Orders", "/Support"}
    opened = set()

    class Page(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path not in expected:
                self.send_error(404)
                return
            opened.add(self.path)
            body = b"<title>Local project test</title>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Page) as server:
        env["LUMEN_MIXED_PROJECT_PORT"] = str(server.server_port)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run(command, env=env, check=True, timeout=480)
        finally:
            server.shutdown()
    if opened != expected:
        raise RuntimeError("Both profile pages and both project links must open")


if __name__ == "__main__":
    main()
