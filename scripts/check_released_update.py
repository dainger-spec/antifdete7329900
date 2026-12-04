#!/usr/bin/env python3
"""Offline installer checks on the two shipped ZIPs. No production app is launched."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OLD = ROOT / "build/release-0.1.34/Lumen-0.1.34.zip"
NEW = ROOT / "build/release-0.1.35/Lumen-0.1.35.zip"
CAST = NEW.with_name("appcast.json")
MIB = 1024 * 1024


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def compile_fixture(work):
    src = work / "Sources"
    for target in ("BrowserCore", "UpdateInstaller"):
        shutil.copytree(ROOT / "Sources" / target, src / target)
    (src / "Fixture").mkdir()
    shutil.copy2(ROOT / "scripts/fixtures/ReleasedUpdate.swift", src / "Fixture/main.swift")
    (work / "Package.swift").write_text("""// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "Local", platforms: [.macOS(.v14)], targets: [
    .target(name: "BrowserCore"),
    .target(name: "UpdateInstaller", dependencies: ["BrowserCore"]),
    .executableTarget(name: "Fixture", dependencies: ["BrowserCore", "UpdateInstaller"])
])
""")
    subprocess.run(["swift", "build", "--product", "Fixture"], cwd=work, check=True)
    return work / ".build/debug/Fixture"


def signed(app, build):
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info["CFBundleVersion"] == build and info.get("PBUpdateTeamID"), "Unexpected app")


def prepare(parent, stage):
    parent.mkdir()
    stage.mkdir()
    subprocess.run(["ditto", "-x", "-k", OLD, parent], check=True)
    app = parent / "Lumen.app"
    signed(app, "35")
    shutil.copy2(NEW, stage / "release.zip")
    return app


def invoke(tool, app, stage, mode, code=0):
    run = subprocess.run([tool, app, stage, CAST, mode], capture_output=True, text=True, errors="replace", timeout=120)
    require(run.returncode == code, (run.stdout + run.stderr)[-1500:])
    print(mode, run.stdout.strip(), flush=True)
    return run.stdout


def transitions(tool, root):
    for mode in ("install", "rollback", "interrupt-installing", "interrupt-relaunching"):
        stage = root / (mode + "-stage")
        app = prepare(root / mode, stage)
        if mode.startswith("interrupt-"):
            invoke(tool, app, stage, mode, 85)
            signed(app, "35" if mode == "interrupt-installing" else "36")
            require("next launch allowed" in invoke(tool, app, stage, "next-start"), mode)
            copies = list(app.parent.glob(".Lumen.app.update-*/Lumen.app"))
            require(len(copies) == 1, "Missing other copy at interruption")
            signed(copies[0], "36" if mode == "interrupt-installing" else "35")
            if mode == "interrupt-relaunching":
                continue
            mode = "install"
        text = invoke(tool, app, stage, mode)
        if mode == "rollback":
            require("launch callback 36\nlaunch callback 35\nresult rolledBack" in text, text)
            signed(app, "35")
        else:
            require("launch callback 36\nresult installed" in text, text)
            signed(app, "36")


def disk_full(tool, root):
    volume, image = root / "volume", root / "fixture.dmg"
    def disk(*args):
        subprocess.run(["/usr/bin/hdiutil", *args], check=True, timeout=120)
    disk("create", "-size", "640m", "-fs", "APFS", "-volname", "LumenUpdateFixture", image)
    disk("attach", "-nobrowse", "-noautoopen", "-mountpoint", volume, image)
    try:
        require(os.path.ismount(volume) and volume.stat().st_dev != root.stat().st_dev, "Missing test mount")
        stage = volume / "disk-stage"
        app = prepare(volume / "test", stage)
        usage = shutil.disk_usage(volume)
        require(32 * MIB < usage.free <= usage.total <= 640 * MIB, "Unexpected volume size")
        filler = volume / "fixture.bin"
        with filler.open("xb") as handle:
            for _ in range(usage.free // MIB - 24):
                handle.write(bytes(MIB))
            handle.flush()
            os.fsync(handle.fileno())
        require(shutil.disk_usage(volume).free < 40 * MIB, "Could not limit free space")
        text = invoke(tool, app, stage, "full")
        signed(app, "35")
        require("result refused insufficientSpace" in text and "launch callback" not in text, text)
        outcome = json.loads((stage / "outcome.json").read_text())
        require(outcome["reason"] == "insufficientSpace", "Missing next-launch explanation")
        require((stage / "release.zip").exists(), "Verified ZIP lost")
        require(not list(app.parent.glob(".Lumen.app.update-*")), "Partial extraction left behind")
        filler.unlink()
        require("result installed" in invoke(tool, app, stage, "retry"), "Retry failed")
        signed(app, "36")

        # A second installation runs out of space after the swap. A large synthetic
        # launch failure makes the outcome too large until deferred cleanup runs.
        stage = volume / "outcome-stage"
        app = prepare(volume / "outcome-test", stage)
        text = invoke(tool, app, stage, "outcome-full")
        require("outcome did not fit before cleanup" in text and "result rolledBack" in text, text)
        outcome = json.loads((stage / "outcome.json").read_text())
        require(outcome["result"] == "rolledBack" and len(outcome["detail"]) >= 16 * MIB, "Lost outcome after cleanup")
        signed(app, "35")
    finally:
        disk("detach", volume)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--disk", action="store_true", help="Also mount a private 640 MiB APFS test image")
    args = parser.parse_args()
    require(all(path.is_file() for path in (OLD, NEW, CAST)), "Expected both release ZIPs and the 0.1.35 feed")
    root = Path(tempfile.mkdtemp(prefix="lumen-released-update-", dir="/private/tmp"))
    print("Test directory (kept on failure)", root, flush=True)
    tool = compile_fixture(root)
    transitions(tool, root)
    if args.disk:
        disk_full(tool, root)
    shutil.rmtree(root)
    print("PASS offline signed installer checks (launch callback simulated)")


if __name__ == "__main__":
    main()
