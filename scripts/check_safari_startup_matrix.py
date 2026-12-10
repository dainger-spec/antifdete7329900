#!/usr/bin/env python3
"""Run the same native Safari launch checks in a logged-in macOS GUI session.

Needs network access to Google, a local unsandboxed debug app and an optimized
app from the same source. Uses disposable homes. Never point it at customer data.
"""
import argparse
import hashlib
import os
from pathlib import Path
import platform
import plistlib
import signal
import socket
import subprocess as sp
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent


def ports():
    for _ in range(100):
        with socket.socket() as a, socket.socket() as b:
            a.bind(("127.0.0.1", 0))
            port = a.getsockname()[1]
            if port == 65535:
                continue
            try:
                b.bind(("127.0.0.1", port + 1))
            except OSError:
                continue
            return port
    raise RuntimeError("no adjacent loopback ports")


def terminate(group):
    try:
        os.killpg(group.pid, signal.SIGTERM)
        group.wait(timeout=5)
    except sp.TimeoutExpired:
        os.killpg(group.pid, signal.SIGKILL)
        group.wait()
    except ProcessLookupError:
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("debug", type=Path)
    parser.add_argument("optimized", type=Path)
    parser.add_argument("output", type=Path, help="New private folder for this run")
    args = parser.parse_args()
    debug, optimized = args.debug.resolve(), args.optimized.resolve()
    out = args.output.resolve()
    out.mkdir(mode=0o700, parents=True)
    safari = Path("/Applications/Safari.app/Contents/Info.plist")
    version = plistlib.loads(safari.read_bytes())["CFBundleShortVersionString"]
    model = sp.check_output(["sysctl", "-n", "hw.model"], text=True).strip()
    build = sp.check_output(["sw_vers", "-buildVersion"], text=True).strip()
    failed = []

    def note(line):
        print(line, flush=True)
        with (out / "results.txt").open("a") as f:
            print(line, file=f)

    note(f"{model} {platform.machine()} macOS {platform.mac_ver()[0]} ({build}) Safari {version}")
    for label, app in [("debug", debug), ("optimized", optimized)]:
        sp.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
        binary = app / "Contents/MacOS/Lumen"
        note(f"{label} SHA256 {hashlib.sha256(binary.read_bytes()).hexdigest()}")

    with tempfile.TemporaryDirectory(prefix="pb-matrix-") as home:
        root = Path(home)
        (root / "Library/Application Support").mkdir(parents=True)
        (root / "tmp").mkdir()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("LUMEN_", "PB_", "PRIVACYBROWSER_"))}
        env.update(HOME=home, CFFIXED_USER_HOME=home, TMPDIR=home + "/tmp/",
                   PRIVACYBROWSER_VAULT_DIR=home + "/vault", PB_GEO_SERVICES_OFF="1")

        def run(name, command, expected=(), timeout=600, **extra):
            note(f"RUN {name}")
            path = out / (name + ".log")
            with path.open("wb") as log:
                proc = sp.Popen(command, env=dict(env, **extra), stdout=log, stderr=sp.STDOUT,
                                start_new_session=True)
                try:
                    code = proc.wait(timeout=timeout)
                except sp.TimeoutExpired:
                    terminate(proc)
                    code = 124
                except BaseException:
                    terminate(proc)
                    raise
            text = path.read_text(errors="replace")
            missing = [s for s in expected if s not in text]
            if code or missing:
                failed.append(name)
                note(f"FAIL {name} exit={code} missing={missing}")
            else:
                note(f"PASS {name}")

        run("compatibility", [optimized / "Contents/MacOS/LumenProfile", "--check-safari-chrome",
                              "--support-capabilities"], ["SAFARI-CHROME OK"], timeout=90)
        check = [sys.executable, HERE / "check_first_safari_launch.py", debug]
        port = ports()
        with (out / "live-proxy.log").open("wb") as stream:
            proxy = sp.Popen([sys.executable, HERE / "selftest_proxy.py", "--http", str(port),
                              "--socks", str(port + 1), "--live-google"], env=env, stdout=stream,
                             stderr=sp.STDOUT, start_new_session=True)
            try:
                for _ in range(100):
                    if proxy.poll() is not None:
                        raise RuntimeError("test proxy exited")
                    try:
                        with socket.create_connection(("127.0.0.1", port), timeout=0.25):
                            break
                    except OSError:
                        time.sleep(0.1)
                else:
                    raise RuntimeError("test proxy did not start")
                run("early-entry", [debug / "Contents/MacOS/Lumen", "--address-bar-check", "--early-entry"],
                    ["PASS early entry and reopen, direct", "PASS early entry and reopen, proxied", "PASS early search edit and cancel",
                     "PASS delayed document rendered after the cover deadline"],
                    PB_SELFTEST_HTTP_PROXY_PORT=str(port), PB_ADDRESS_BAR_SOCKS="1")
                for route in ("direct", "socks"):
                    proxied = route == "socks"
                    expected = [f"Google rendered automatically at launch {n} in Safari"
                                + (" via SOCKS5" if proxied else "") for n in (1, 2)]
                    run("optimized-" + route, [optimized / "Contents/MacOS/Lumen", "--address-bar-check",
                        "--startup-google"], expected, PB_SELFTEST_HTTP_PROXY_PORT=str(port),
                        PB_ADDRESS_BAR_SOCKS=str(int(proxied)))
                    run("native-" + route, check + ["--native", "--toolbar"] + (["--proxy-port", str(port)] if proxied else []),
                        ["PASS native capability"])
            finally:
                terminate(proxy)

        # Safari 27.2 on macOS 26 ships without the entire grouping feature.
        # A missing probe or a partially changed API must still fail the test.
        capability = (out / "compatibility.log").read_text(errors="replace").splitlines()
        grouping = ("-[BrowserWindowController _setUpClusterManagerIfNeeded]",
                    "-[AppController isAutoTabClusteringEnabled]",
                    "+[WBSSharedFeatureAvailability isPageClusteringEnabled]",
                    "-[BrowserWindowController _sortTabViewItemsIfNeeded]")
        absent = all(any(line.startswith("absent ") and line.endswith(key) for line in capability)
                     for key in grouping)
        if not absent:
            run("device-decisions", check + ["--toolbar"], ["PASS topic=0 to 0", "PASS topic=1 to 1"])
            run("device-change", check + ["--transition"], ["PASS topic=0 to 1", "PASS topic=1 to 0"])
            run("missing-hooks", check + ["--missing-hooks", "--toolbar"],
                ["PASS intercepted missing arrangement", "PASS New Tab", "PASS topic=1 to 1"])
            # Exercise the missing navigation from the customer stack even if
            # Google serves a challenge. Both routes use controlled responses.
            run("missing-hooks-navigation",
                ["bash", HERE / "address_bar_check.sh", debug, out / "missing-hooks-navigation", "google"],
                ["PASS cold tab, direct", "PASS cold tab, proxied", "PASS delayed startup"], timeout=900,
                PB_ADDRESS_BAR_PORT=str(ports()), PB_ADDRESS_BAR_SOCKS="1", COLD_TAB_ONLY="1",
                LUMEN_TEST_TOPIC_AVAILABLE="1", LUMEN_TEST_NATIVE_TAB_SORT="missing-hooks")
            # Keep Safari's own sorter active. Its policy alone must preserve the
            # page on first launch, through search, and after a dropped connection.
            run("native-sorter", ["bash", HERE / "address_bar_check.sh", debug, out / "sorter", "google"],
                ["PASS cold tab, direct", "PASS cold tab, proxied"], timeout=900,
                PB_ADDRESS_BAR_PORT=str(ports()), PB_ADDRESS_BAR_SOCKS="1", COLD_TAB_ONLY="1",
                LUMEN_TEST_TAB_CLUSTERING="1", LUMEN_TEST_NATIVE_TAB_SORT="1")
        else:
            note("Not applicable: Safari reports all four grouping methods absent. Native startup checks still required.")
        for label, extra in [("native", []), ("immediate", ["--fast-switch"]), ("held", ["--deferred-return"])]:
            run("upgrade-" + label, [sys.executable, HERE / "check_tab_restore.py", debug,
                "--case", "upgrade", "--legacy-date", "--count", "5", "--selected", "2", *extra],
                ["TABS saved upgrade fixture", "TABS PASS"] + (["held=true submittedToOriginalTab=true"] if label == "held" else []),
                timeout=360)
        for case in ("switch", "multiple", "slow-front"):
            # A busy runner can use the full eight-second foreground budget.
            # Keep the response outstanding past that budget so the test can
            # require an actual background request before the response arrives.
            extra = ["--front-delay", "12"] if case == "slow-front" else []
            run("restore-" + case, [sys.executable, HERE / "check_tab_restore.py", debug, "--case", case,
                "--count", "12", "--selected", "4", *extra], timeout=360)
        for name, options in [("address", {}), ("silent-server", {"COLD_TAB_ONLY": "1", "PB_ADDRESS_BAR_STARTUP_TIMEOUT": "1"})]:
            run(name, ["bash", HERE / "address_bar_check.sh", debug, out / name, "google"],
                ["PASS cold tab, direct", "PASS cold tab, proxied"] + (["PASS Google:"] if name == "address" else []),
                timeout=1200, PB_ADDRESS_BAR_PORT=str(ports()), PB_ADDRESS_BAR_SOCKS="1", **options)
    note(f"FAILED {', '.join(failed)}" if failed else "PASS all applicable checks")
    return int(bool(failed))


if __name__ == "__main__":
    sys.exit(main())
