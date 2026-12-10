#!/usr/bin/env python3
"""Reproduce the 0.1.48 first-tab loss on a Mac where Safari supports topic grouping.

Run in an interactive macOS test session. Builds the pinned historical code in
a temporary directory. Uses disposable profiles and live Google. No release.
"""
import argparse
import os
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile

HERE = Path(__file__).resolve().parent
OLD = "63b704f6658c6c322fbbb2cf1a12223ee8f88d74"


def build(root):
    with (root / "source.tar").open("wb") as archive:
        sp.run(["git", "archive", OLD, "Package.swift", "Sources", "Resources", "scripts", "Tests"],
               cwd=HERE.parent, stdout=archive, check=True)
    sp.run(["tar", "-xf", "source.tar"], cwd=root, check=True)
    sp.run(["patch", "-p1", "-i", HERE / "fixtures/safari-048-control.patch"], cwd=root, check=True)
    env = dict(os.environ, CONFIG="debug", SANDBOX="0", NE="0", SIGN_IDENTITY="-",
               BUNDLE_ID="io.lumenbrowser.StartupControl", APP_DIR="build/fixture")
    sp.run(["bash", "scripts/build-app.sh"], cwd=root, env=env, check=True)
    return root / "build/fixture/Lumen.app"


def control(app, enabled):
    with tempfile.TemporaryDirectory(prefix="pb-control-") as home, socket.socket() as closed:
        root = Path(home)
        (root / "Library/Application Support").mkdir(parents=True)
        (root / "tmp").mkdir()
        closed.bind(("127.0.0.1", 0))
        env = {k: v for k, v in os.environ.items() if not k.startswith(("LUMEN_", "PB_", "PRIVACYBROWSER_"))}
        env.update(HOME=home, CFFIXED_USER_HOME=home, TMPDIR=str(root / "tmp") + "/",
                   PRIVACYBROWSER_VAULT_DIR=str(root / "vault"), PB_GEO_SERVICES_OFF="1",
                   PB_SELFTEST_HTTP_PROXY_PORT=str(closed.getsockname()[1]),
                   PB_ADDRESS_BAR_SOCKS="0", LUMEN_TEST_TOPIC_AVAILABLE=str(enabled))
        proc = sp.run([app / "Contents/MacOS/Lumen", "--address-bar-check", "--startup-google"],
                      env=env, stdout=sp.PIPE, stderr=sp.STDOUT, text=True, timeout=210)
        text = proc.stdout
        for line in text.splitlines():
            if any(marker in line for marker in ("CONTROL windows=", "ADDRESS-BAR fixture", "ADDRESS-BAR PASS", "ADDRESS-BAR FAIL")):
                print(line, flush=True)
        if text.count(f"fixture topic={enabled} nativeGrouping={enabled}") != 2:
            raise RuntimeError("Safari did not exercise the requested device branch twice")
        if enabled:
            if (proc.returncode != 1 or text.count("CONTROL windows=1 selected=0") != 2
                    or text.count("FAIL Google at startup:") != 2):
                raise RuntimeError("The old failure was not reproduced on both launches")
        elif (proc.returncode or text.count("CONTROL windows=1 selected=1") != 2
              or text.count("PASS Google rendered automatically") != 2):
            raise RuntimeError("The healthy baseline failed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("candidate", type=Path, help="Current debug app")
    parser.add_argument("--built-control", type=Path, help="Reuse the instrumented 0.1.48 test build")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="pb-source-") as directory:
        old = args.built_control.resolve() if args.built_control else build(Path(directory))
        for enabled in (0, 1):
            control(old, enabled)
    sp.run([sys.executable, HERE / "check_first_safari_launch.py", args.candidate.resolve()], check=True)
    print("PASS old tab loss reproduced, both device decisions preserved the rendered page with the candidate")


if __name__ == "__main__":
    main()
