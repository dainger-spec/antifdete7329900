#!/usr/bin/env python3
"""Run local WebKit interruption, busy-store and small-volume checks in a dedicated debug app."""

import argparse
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time


def run(app, root, case, lang="en"):
    env = dict(os.environ, LUMEN_SEAL_CASE=case, LUMEN_SEAL_ROOT=str(root), PRIVACYBROWSER_LANG=lang,
               PRIVACYBROWSER_VAULT_DIR=str(root), PB_PROFILE_PROCESS="1", PB_GEO_SERVICES_OFF="1")
    env.pop("PB_ACCOUNT_SERVER_URL", None)
    env.pop("PB_ENTITLEMENT_PUBLIC_KEYS", None)
    result = subprocess.run([app, "--check-profile-seal", "-ApplePersistenceIgnoreState", "YES"], env=env, timeout=120)
    expected = 86 if case == "interrupt" else 0
    if result.returncode != expected:
        raise RuntimeError(f"{case} exited {result.returncode}, expected {expected}")


def image(*args):
    subprocess.run(["/usr/bin/hdiutil", *args], check=True, timeout=90)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--case", choices=["interrupt", "busy", "uncertain", "marker-failure", "full", "stop-full", "all"], default="all")
    parser.add_argument("--lang", choices=["en", "ru"], default="en")
    args = parser.parse_args()
    contents = args.app.resolve() / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != "io.lumenbrowser.Lumen.SealCheck":
        parser.error("Build the dedicated debug bundle described in docs/PROFILE_SEAL.md")
    app = contents / "MacOS" / "Lumen"
    if b"--check-profile-seal" not in app.read_bytes():
        parser.error("This check needs the debug command in the test executable")
    work = Path(tempfile.mkdtemp(prefix="lumen-seal-")).resolve()
    try:
        if args.case in ("interrupt", "all"):
            run(app, work / "interrupted", "interrupt", args.lang)
            time.sleep(1)
            run(app, work / "interrupted", "recover", args.lang)
        for case in ("busy", "uncertain", "marker-failure"):
            if args.case in (case, "all"):
                run(app, work / case, case, args.lang)
        if args.case in ("full", "stop-full", "all"):
            disk = work / "fixture.dmg"
            volume = work / "volume"
            image("create", "-size", "112m", "-fs", "HFS+", "-volname", "LumenSealFixture", disk)
            image("attach", "-nobrowse", "-noautoopen", "-mountpoint", volume, disk)
            try:
                if not os.path.ismount(volume):
                    raise RuntimeError("Missing fixture volume")
                for case in ("full", "stop-full"):
                    if args.case in (case, "all"):
                        run(app, volume / case, case, args.lang)
            finally:
                image("detach", volume)
    except BaseException:
        # In particular never recursively clean a mount after a failed detach.
        print(f"Fixture kept at {work}", flush=True)
        raise
    shutil.rmtree(work)


if __name__ == "__main__":
    main()
