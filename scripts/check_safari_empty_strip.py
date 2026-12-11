#!/usr/bin/env python3
"""Exercise loss of the only tab independently of grouping. Requires a macOS GUI and live Google.

The destructive test operation exists only in a patched, temporary build.
Each case creates its own disposable profile and verifies two separate launches.
"""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess as sp
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent


def require(ok, detail):
    if not ok:
        raise RuntimeError(detail)


def build(root):
    with (root / "source.tar").open("wb") as archive:
        sp.run(["git", "archive", "HEAD", "Package.swift", "Sources", "Resources", "scripts", "Tests"],
               cwd=HERE.parent, stdout=archive, check=True)
    sp.run(["tar", "-xf", "source.tar"], cwd=root, check=True)
    sp.run(["patch", "-p1", "-i", root / "scripts/fixtures/safari-empty-strip.patch"], cwd=root, check=True)
    env = dict(os.environ, CONFIG="debug", SANDBOX="0", NE="0", SIGN_IDENTITY="-",
               BUNDLE_ID="io.lumenbrowser.IsolatedLoss", APP_DIR="build/fixture")
    sp.run(["bash", "scripts/build-app.sh"], cwd=root, env=env, check=True)
    return root / "build/fixture/Lumen.app"


def inspect(path, mode):
    with zipfile.ZipFile(path) as z:
        windows = json.loads(z.read("state/windows.json"))
        run, = windows["liveRequests"]
        require(run["answered"], "profile did not answer the live window probe")
        events = [json.loads(line) for line in z.read("logs/profile-timeline.jsonl").splitlines()]
    events = [e for e in events if e["run"] == run["run"]]
    samples = [s["details"] for s in windows["recentSamples"] if s["run"] == run["run"]]
    visibility = [p.get("windowUnoccluded") for s in samples for p in s["visible"]]
    names = [e["event"] for e in events]
    require(names.count("nativeWindowReady") == 1 and "ownWindowReady" not in names, "expected native Safari")
    bad = set(names) & {"noticeShown", "unavailableRequested", "recoveryRefused", "offProfileStore", "addressRefused"}
    require(not bad, f"unexpected events {sorted(bad)}")
    repairs = [e["details"] for e in events if e["event"] == "emptyStripRecovery"]
    require(len(repairs) == 1, "expected exactly one recovery attempt")
    repair = repairs[0]
    manual = mode in ("typed", "custom")
    require(names.count("defaultHomeLost") == int(mode == "submitted"), "unexpected default home replay")
    if mode in ("submitted", "custom"):
        require("submitted" in names and names.index("submitted") < names.index("emptyStripRecovery"),
                "fixture did not lose an already submitted request")
    if mode == "submitted":
        require(names.count("submitted") == 2, "expected the initial request and just one replacement")
    require(repair["afterReturn"] == manual, "startup interfered with explicit input")
    if not manual:
        require(repair["hadSelection"] == (mode in ("observed", "submitted")), "wrong loss point")
        require("frameConfirmed" in names, f"no frame after replacement, windowUnoccluded samples {visibility}")
    else:
        require("addressSubmitted" in names and names.index("addressSubmitted") < names.index("emptyStripRecovery"),
                "recovered before Return")
    require(all(s["nativeCount"] <= 1 for s in samples), "extra browser window")
    matches = [s for s in samples if s.get("request") == windows["request"]]
    require(len(matches) == 1, "missing or ambiguous live window sample")
    live = matches[0]
    require(live.get("listedTabs") == 1, "expected one tab")
    page, = live["visible"]
    require(isinstance(page.get("windowUnoccluded"), bool), "live sample has no window visibility")
    require(page["number"] == repair["window"] and page["profileStore"] and page["hasDocument"]
            and page["visiblePage"] and not page["sheet"], "wrong window, profile store or document")
    return run["run"]


def exercise(app, mode):
    with tempfile.TemporaryDirectory(prefix="pb-empty-strip-") as folder, socket.socket() as closed:
        root = Path(folder)
        (root / "Library/Application Support").mkdir(parents=True)
        (root / "tmp").mkdir()
        closed.bind(("127.0.0.1", 0))
        env = {k: v for k, v in os.environ.items() if not k.startswith(("LUMEN_", "PB_", "PRIVACYBROWSER_"))}
        env.update(HOME=folder, CFFIXED_USER_HOME=folder, TMPDIR=str(root / "tmp") + "/",
                   PRIVACYBROWSER_VAULT_DIR=str(root / "vault"), PB_GEO_SERVICES_OFF="1",
                   PB_SELFTEST_HTTP_PROXY_PORT=str(closed.getsockname()[1]), PB_ADDRESS_BAR_SOCKS="0",
                   LUMEN_TEST_LOSS=mode, LUMEN_SUPPORT_FIXTURE_DIR=folder)
        proc = sp.run([app / "Contents/MacOS/Lumen", "--address-bar-check", "--startup-google"],
                      env=env, stdout=sp.PIPE, stderr=sp.STDOUT, text=True, timeout=360)
        for line in proc.stdout.splitlines():
            if "LOSS " in line or "ADDRESS-BAR FAIL" in line:
                print(line, flush=True)
        require(proc.returncode == 0 and proc.stdout.count("PASS Google rendered automatically") == 2,
                f"{mode} failed to render twice")
        require(proc.stdout.count("LOSS removed count=0 selected=0 exception=0") == 2, "loss was not exercised twice")
        if mode == "focus":
            require(proc.stdout.count("LOSS explicit retry in empty window") == 2, "missing retry after focus")
        runs = {inspect(root / f"startup-{n}.zip", mode) for n in (1, 2)}
        require(len(runs) == 2, "missing relaunch")
        print(f"PASS {mode}, two launches with one rendered profile tab in the original Safari window", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--built-fixture", type=Path, help="Reuse the isolated instrumented test build")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="pb-empty-source-") as source:
        app = args.built_fixture.resolve() if args.built_fixture else build(Path(source))
        for case in ("submitted", "custom", "before", "observed", "typed", "focus"):
            exercise(app, case)
