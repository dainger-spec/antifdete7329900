#!/usr/bin/env python3
"""Run the debug SettingsCheck restore dialog on a small, disposable macOS image."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def check(app, output, language):
    # Only remove the mount point after detach succeeds.
    base = Path(tempfile.mkdtemp(prefix="lumen-restore-dialog-")).resolve()
    volume = base / "lumen-settings-volume"
    disk = base / "fixture.dmg"
    subprocess.run(["hdiutil", "create", "-size", "128m", "-fs", "HFS+", "-volname",
                    "LumenRestoreFixture", disk], check=True)
    subprocess.run(["hdiutil", "attach", "-nobrowse", "-noautoopen", "-mountpoint", volume, disk], check=True)
    try:
        if not volume.is_mount():
            raise RuntimeError("No fixture mounted")
        (volume / "fixture-marker").touch(exist_ok=False)
        env = dict(os.environ, PRIVACYBROWSER_VAULT_DIR=str(volume / "vault"),
                   PRIVACYBROWSER_LANG=language, PB_GEO_SERVICES_OFF="1", LUMEN_SETTINGS_PHASE="restore-space")
        for key in ("PB_ACCOUNT_SERVER_URL", "PB_ENTITLEMENT_PUBLIC_KEYS"):
            env.pop(key, None)
        subprocess.run([app / "Contents/MacOS/Lumen", "--check-settings-flow",
                        "-ApplePersistenceIgnoreState", "YES"], env=env, check=True, timeout=90)
        for stage in ("interrupted", "resumed"):
            shutil.copyfile(volume / (stage + ".png"), output / f"{language}-{stage}.png")
    finally:
        subprocess.run(["hdiutil", "detach", volume], check=True)
        shutil.rmtree(base)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="Dedicated debug Lumen.app with the SettingsCheck bundle ID")
    parser.add_argument("output", type=Path, help="New directory for screenshots")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    for lang in ("ru", "en"):
        check(args.app.resolve(), args.output, lang)
