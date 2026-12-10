#!/usr/bin/env python3
"""Exercise native startup or simulated device decisions in a GUI session with a debug build and live Google."""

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


def inspect(path, launch, simulated, toolbar, missing_hooks):
    with zipfile.ZipFile(path) as archive:
        require(archive.testzip() is None, "damaged support archive")
        runs = json.loads(archive.read("state/launches.json"))["launches"]
        windows = json.loads(archive.read("state/windows.json"))
        require(len(runs) == launch, "expected a fresh profile and then exactly one reopen")
        run = runs[0]
        events = [json.loads(line) for line in archive.read("logs/profile-timeline.jsonl").splitlines()]
        layouts = [json.loads(line) for line in archive.read("logs/startup-layout-30m.jsonl").splitlines()]
        pages = {}
        for entry in layouts:
            require(isinstance(entry.get("page"), int) and entry["page"] > 0, "missing temporary page number")
            require(not ({"eventMessage", "formatString", "webPageID", "pageID", "url"} & entry.keys()),
                    "raw WebKit fields in support report")
            if entry["run"] == run["run"]:
                pages.setdefault(entry["page"], []).append(entry["event"])
        # Unified logging may be unavailable or incomplete on this Mac.
        # Keep the live DOM, pixels and window checks mandatory either way.
        print("WebKit startup events", list(pages.values())[:8], flush=True)
        expected_read = (dict(decision="absent", windows=0, tabs=0) if launch == 1
                         else dict(decision="read", windows=1, tabs=1))
        require(run.get("tabsRead") == expected_read, "unexpected saved session at startup")
        if launch == 2:
            previous = runs[1]
            require(previous.get("tabsStopped") == dict(success=True, retainedPrevious=False, windows=1, tabs=1),
                    "first child did not report saving the visible tab")
            closed = [e["event"] for e in events if e["run"] == previous["run"]]
            require("sealed" in closed and previous.get("exited") == {"signal": False, "status": 0},
                    "first child did not seal and exit normally")
        events = [e for e in events if e["run"] == run["run"]]
        losses = [json.loads(line) for line in archive.read("logs/tab-events-30m.jsonl").splitlines()]
    require(not any(e.get("run") == run["run"] and e["event"] == "selectedTabLost" for e in losses),
            "Safari discarded the selection")
    names = [e["event"] for e in events]
    require(names.count("nativeWindowReady") == 1 and "ownWindowReady" not in names, "expected native Safari")
    samples = [s["details"] for s in windows["recentSamples"] if s["run"] == run["run"]]
    visibility = [p.get("windowUnoccluded") for s in samples for p in s["visible"]]
    require("frameConfirmed" in names and "firstAttachment" in run,
            f"launch {launch} missing attachment or first frame, windowUnoccluded samples {visibility}, events {names}")
    # Safari 26 can lack the optional grouping methods entirely.
    policy = run["clustering"]
    hooks = ("policyDisabled", "sorterDisabled", "availabilityOverride")
    retained = [(i, e["details"]["retained"]) for i, e in enumerate(events) if e["event"] == "missingTabArrangement"]
    if simulated:
        require(policy.get("managerDisabled") and policy.get("preservesTabs"), "missing tab protection")
    if missing_hooks:
        require(all(policy.get(k) is False for k in hooks), "expected native Safari sorting")
        require(any(n == 1 and i < names.index("nativeWindowReady") for i, n in retained),
                "did not preserve the first tab inside the native window factory")
        if toolbar and launch == 2:
            require(any(n == 2 for _, n in retained), "did not preserve both tabs on New Tab")
        require("emptyStripRecovery" not in names, "replaced a tab instead of preserving it")
        print("PASS intercepted missing arrangement, retained", [n for _, n in retained], flush=True)
    else:
        require(not retained, "Safari unexpectedly produced a missing tab arrangement")
        if simulated:
            require(all(policy.get(k) for k in hooks), "incomplete Safari 27 grouping protection")
        if policy.get("managerDisabled"):
            require(any(policy.get(k) for k in hooks), "all grouping paths remain open")
    bad = set(names) & {"invalidInsertion", "missingNavigation", "exception", "noticeShown",
                        "unavailableRequested", "recoveryRefused", "offProfileStore", "defaultHomeLost"}
    require(not bad, f"unexpected events {sorted(bad)}")
    require(len(windows["liveRequests"]) == 1 and windows["liveRequests"][0]["answered"], "no live reply")
    require(all(s["nativeCount"] <= 1 for s in samples), "extra native windows")
    live, = [s for s in samples if s.get("request") == windows["request"]]
    clicked = toolbar and launch == 2
    require(live["nativeCount"] == 1 and live.get("listedTabs") == (2 if clicked else 1),
            "unexpected native window or tab count")
    if clicked:
        require(names.count("firstWindowInteraction") == 1 and run.get("firstWindowInteractionAt"),
                "toolbar interaction missing from support archive")
    page, = live["visible"]
    require(page["visiblePage"] and page.get("profileStore") and page.get("hasDocument") and not page["sheet"],
            "profile document unavailable")
    return run["profile"], run["run"]


def check(binary, pair, proxy_port, search, toolbar, missing_hooks=False):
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
                   PB_SELFTEST_HTTP_PROXY_PORT=str(proxy_port or unused.getsockname()[1]),
                   PB_ADDRESS_BAR_SOCKS="1" if proxy_port else "0", LUMEN_SUPPORT_FIXTURE_DIR=home)
        if search:
            env["LUMEN_TEST_FIRST_SEARCH"] = "1"
        if toolbar:
            env["LUMEN_TEST_TOOLBAR"] = "1"
        if missing_hooks:
            env["LUMEN_TEST_NATIVE_TAB_SORT"] = "missing-hooks"
        if pair:
            env.update(LUMEN_TEST_TOPIC_AVAILABLE=str(pair[0]), LUMEN_TEST_TOPIC_REOPEN=str(pair[1]))
        result = subprocess.run([binary, "--address-bar-check", "--startup-google"], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=200)
        output = result.stdout.decode(errors="replace")
        markers = [line.split("ADDRESS-BAR fixture ", 1)[1] for line in output.splitlines()
                   if "ADDRESS-BAR fixture topic=" in line]
        expected = [f"topic={v} nativeGrouping={v}" for v in pair or ()]
        failures = [line.split("ADDRESS-BAR FAIL ", 1)[1] for line in output.splitlines()
                    if "ADDRESS-BAR FAIL " in line]
        require(markers == expected, f"device decisions {markers}, expected {expected}, failures {failures[:4]}")
        require(result.returncode == 0, "startup failed " + " ".join(
            line for line in output.splitlines() if line.startswith("ADDRESS-BAR FAIL")))
        require(output.count("PASS Google rendered automatically") == 2, "both launches must render")
        if search:
            require("PASS first Google search rendered" in output, "missing first search result")
        if toolbar:
            require("PASS New Tab preserved the rendered first page" in output, "missing toolbar result")
            print("PASS New Tab kept the rendered first page without a notice", flush=True)
        first, second = [inspect(root / f"startup-{i}.zip", i, bool(pair), toolbar, missing_hooks) for i in (1, 2)]
        require(first[0] == second[0] and first[1] != second[1], "expected two launches of the same profile")
        mode = f"topic={pair[0]} to {pair[1]}" if pair else "native capability"
        route = "SOCKS5" if proxy_port else "direct"
        print(f"PASS {mode}, {route}, first launch and reopen rendered in one Safari window"
              + (", first search rendered" if search else ""), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--native", action="store_true", help="Use the real device capability, including on Safari 26")
    mode.add_argument("--missing-hooks", action="store_true", help="Exercise real Safari sorting without the three optional grouping overrides")
    mode.add_argument("--transition", action="store_true", help="Change the simulated Safari 27 capability on reopen")
    parser.add_argument("--proxy-port", type=int, help="HTTP port of a live-google selftest proxy with SOCKS5 on port + 1")
    parser.add_argument("--search", action="store_true", help="Also submit the fixed query swift language to Google on first launch")
    parser.add_argument("--toolbar", action="store_true", help="Click Safari’s New Tab button on reopen and verify both tabs")
    args = parser.parse_args()
    pairs = [None] if args.native else [(0, 1), (1, 0)] if args.transition else [(0, 0), (1, 1)]
    if args.missing_hooks:
        pairs = [(1, 1)]
    for pair in pairs:
        check(args.app.resolve() / "Contents/MacOS/Lumen", pair, args.proxy_port, args.search, args.toolbar, args.missing_hooks)
