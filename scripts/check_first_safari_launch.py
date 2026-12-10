#!/usr/bin/env python3
"""Exercise both device decisions in a GUI session with a debug build and live Google."""

import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import zipfile


def require(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def inspect(path, launch):
    with zipfile.ZipFile(path) as archive:
        require(archive.testzip() is None, "damaged support archive")
        runs = json.loads(archive.read("state/launches.json"))["launches"]
        windows = json.loads(archive.read("state/windows.json"))
        require(len(runs) == launch, "expected a fresh profile and then exactly one reopen")
        run = runs[0]
        events = [json.loads(line) for line in archive.read("logs/profile-timeline.jsonl").splitlines()]
        events = [e for e in events if e["run"] == run["run"]]
        losses = [json.loads(line) for line in archive.read("logs/tab-events-30m.jsonl").splitlines()]
    require(not any(e.get("run") == run["run"] and e["event"] == "selectedTabLost" for e in losses),
            "Safari discarded the selection")
    names = [e["event"] for e in events]
    require(names.count("nativeWindowReady") == 1 and "ownWindowReady" not in names, "expected native Safari")
    require("frameConfirmed" in names and "firstAttachment" in run, "missing attachment or first frame")
    require(all(run["clustering"].get(k) for k in
                ("managerDisabled", "policyDisabled", "sorterDisabled", "availabilityOverride")),
            "incomplete Safari 27 grouping protection")
    bad = set(names) & {"invalidInsertion", "missingNavigation", "exception", "noticeShown",
                        "unavailableRequested", "recoveryRefused", "offProfileStore"}
    require(not bad, f"unexpected events {sorted(bad)}")
    require(len(windows["liveRequests"]) == 1 and windows["liveRequests"][0]["answered"], "no live reply")
    samples = [s["details"] for s in windows["recentSamples"] if s["run"] == run["run"]]
    require(all(s["nativeCount"] <= 1 for s in samples), "extra native windows")
    live, = [s for s in samples if s.get("request") == windows["request"]]
    require(live["nativeCount"] == live.get("listedTabs") == 1, "expected one window and one tab")
    page, = live["visible"]
    require(page["visiblePage"] and page.get("profileStore") and page.get("hasDocument") and not page["sheet"],
            "profile document unavailable")
    return run["profile"], run["run"]


def check(binary, enabled):
    with tempfile.TemporaryDirectory(prefix="pb-first-") as home, socket.socket() as unused:
        root = Path(home)
        (root / "Library/Application Support").mkdir(parents=True)
        (root / "tmp").mkdir()
        # The common harness queries a local proxy counter. This direct check needs
        # no proxy. Reserve a closed port so it cannot contact another test server.
        unused.bind(("127.0.0.1", 0))
        env = {k: v for k, v in os.environ.items() if not k.startswith(("LUMEN_", "PB_", "PRIVACYBROWSER_"))}
        env.update(HOME=home, CFFIXED_USER_HOME=home, TMPDIR=str(root / "tmp") + "/",
                   PRIVACYBROWSER_VAULT_DIR=str(root / "vault"), PB_GEO_SERVICES_OFF="1",
                   PB_SELFTEST_HTTP_PROXY_PORT=str(unused.getsockname()[1]),
                   LUMEN_TEST_TOPIC_AVAILABLE=str(enabled), LUMEN_SUPPORT_FIXTURE_DIR=home)
        result = subprocess.run([binary, "--address-bar-check", "--startup-google"], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=200)
        output = result.stdout.decode(errors="replace")
        marker = f"ADDRESS-BAR fixture topic={enabled} nativeGrouping={enabled}"
        require(output.count(marker) == 2, "device branch was not exercised twice (requires Safari 27 and debug build)")
        require(result.returncode == 0, "startup failed " + " ".join(
            line for line in output.splitlines() if line.startswith("ADDRESS-BAR FAIL")))
        first, second = [inspect(root / f"startup-{i}.zip", i) for i in (1, 2)]
        require(first[0] == second[0] and first[1] != second[1], "expected two launches of the same profile")
        print(f"PASS topic={enabled}, nativeGrouping={enabled}, first launch and reopen rendered in one Safari window",
              flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    for value in (0, 1):
        check(args.app.resolve() / "Contents/MacOS/Lumen", value)
