#!/usr/bin/env python3
"""Exercise a disposable profile in a local, unsandboxed DEBUG Lumen.app.

    python3 scripts/check_tab_restore.py /tmp/Lumen.app --case switch --count 30 --selected 12
    python3 scripts/check_tab_restore.py /tmp/Lumen.app --plain --case early

Opens real test windows. No existing profile or external site is needed.
"""
import argparse
import os
from pathlib import Path
import subprocess
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--previous-app", type=Path, help="Write real tabs with an older debug build carrying the upgrade fixture")
    parser.add_argument("--deferred-return", action="store_true", help="Hold the real Start Page until after Return and an immediate switch")
    parser.add_argument("--fast-switch", action="store_true", help="Submit Return key events and switch immediately after the last address")
    parser.add_argument("--legacy-date", action="store_true", help="Reopen an older profile under the date-scoped setting")
    parser.add_argument("--plain", action="store_true", help="Use Lumen's own window")
    preview = parser.add_mutually_exclusive_group()
    preview.add_argument("--native-previews", action="store_true", help="Keep Safari’s ordinary previews for a timing comparison")
    preview.add_argument("--expect-skip", action="store_true", help="Require the optional hidden start-page optimization")
    parser.add_argument("--count", type=int, default=10)
    parser.add_argument("--selected", type=int, default=0, help="Zero-based saved selection")
    parser.add_argument("--case", default="normal", choices=(
        "upgrade", "normal", "memory", "switch", "early", "same-page-close", "loading-close", "short-close", "submitted-close", "native-close", "window-close", "interrupt", "checkpoint", "checkpoint-slow", "checkpoint-idle",
        "checkpoint-close", "checkpoint-pair", "close", "duplicates", "multiple", "slow", "slow-front", "unavailable",
        "seal-write", "seal-cleanup", "seal-live", "focus", "focus-pair", "off", "ephemeral", "no-history"))
    parser.add_argument("--front-delay", type=int, choices=(5, 12), default=5,
                        help="Seconds to hold the selected response in slow-front (12 exceeds the large-strip deadline)")
    args = parser.parse_args()
    if args.deferred_return:
        args.fast_switch = True
    if args.fast_switch and (args.previous_app or args.selected == args.count - 1):
        parser.error("Immediate switch needs a current writer and a selection before the final tab")
    if args.case != "upgrade" and (args.previous_app or args.legacy_date or args.fast_switch):
        parser.error("Upgrade options require --case upgrade")
    if args.front_delay != 5 and args.case != "slow-front":
        parser.error("--front-delay needs --case slow-front")
    if not 0 <= args.selected < args.count <= 2000 or (args.case in ("close", "checkpoint-close", "checkpoint-idle", "seal-live") and args.count < 2):
        parser.error("Invalid count or selection")
    if args.case in ("short-close", "submitted-close", "native-close") and args.count != 7:
        parser.error("The simulated partial window close needs exactly seven tabs")
    if args.plain and args.case in ("same-page-close", "loading-close", "short-close", "submitted-close", "native-close", "window-close"):
        parser.error("Close-button checks require Safari")
    if args.case in ("interrupt", "checkpoint", "checkpoint-slow") and args.count < 10:
        parser.error("Interrupt during restore needs at least ten tabs")
    if args.case in ("focus", "focus-pair", "checkpoint-pair") and (args.count < 10 or args.selected == args.count - 1):
        parser.error("Focus checks need at least ten tabs and a saved selection before the last tab")
    if (args.native_previews or args.expect_skip) and (args.plain or args.count < 2 or args.case in ("off", "ephemeral", "no-history")):
        parser.error("Preview comparisons need a restored Safari strip")
    if args.case == "slow-front" and args.count < 2:
        parser.error("The slow front-page check also needs a background tab")
    executable = args.app.resolve() / "Contents/MacOS/Lumen"
    if not executable.is_file() or b"--check-tab-restore" not in executable.read_bytes():
        parser.error("Supply a local debug bundle built with the tab restoration check")
    requests = []
    reopened = []
    request_times = []
    delayed_response = []
    lock = threading.Lock()

    class Page(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/both-windows" and args.case == "multiple":
                with lock:
                    ready = len(set(requests)) == 2 * args.count
                self.send_response(204 if ready else 202)
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                return
            if self.path.startswith("/reopen/tab/"):
                with lock:
                    reopened.append((len(requests), self.path[len("/reopen"):]))
                self.send_response(204)
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                return
            if not self.path.startswith("/tab/"):
                self.send_error(404)
                return
            with lock:
                requests.append(self.path)
                request_times.append(time.monotonic())
                before_reopen = not reopened
            if args.case == "loading-close" and before_reopen and self.path != "/tab/0":
                time.sleep(6)
            if args.case == "slow-front" and self.path == f"/tab/{args.selected}":
                time.sleep(args.front_delay)
                with lock:
                    delayed_response.append(time.monotonic())
            if args.case == "checkpoint-slow" and before_reopen and self.path == f"/tab/{args.selected}":
                time.sleep(4)
            if self.path == "/tab/0":
                if args.case == "slow":
                    time.sleep(4)
                if args.case == "unavailable":
                    self.close_connection = True
                    return
            page = f"<title>{self.path}</title><h1>{self.path}</h1>".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(page)))
            self.end_headers()
            try:
                self.wfile.write(page)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Page) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        env = dict(os.environ, LUMEN_WATCH_FIRST_TABS="1", PB_PROFILE_PROCESS="1", PB_GEO_SERVICES_OFF="1",
                   PB_SAFARI_CHROME="0" if args.plain else "1",
                   LUMEN_TEST_NATIVE_PREVIEWS="1" if args.native_previews else "0",
                   LUMEN_TEST_PORT=str(server.server_port), LUMEN_TEST_COUNT=str(args.count),
                   LUMEN_TEST_SELECTED=str(args.selected), LUMEN_TEST_CASE=args.case)
        try:
            if args.case == "upgrade":
                previous = (args.previous_app or args.app).resolve() / "Contents/MacOS/Lumen"
                if b"LUMEN_UPGRADE_FIXTURE" not in previous.read_bytes():
                    parser.error("Build the old sources with the current DEBUG TabRestoreCheck.swift")
                env.update(LUMEN_TEST_DEFERRED_RETURN=str(int(args.deferred_return)),
                           LUMEN_TEST_FAST_SWITCH=str(int(args.fast_switch)), LUMEN_UPGRADE_FIXTURE=str(uuid.uuid4()), LUMEN_UPGRADE_DATE=str(int(args.legacy_date)))
                first = subprocess.run([previous, "--check-tab-restore"], env=dict(env, LUMEN_UPGRADE_WRITE="1"),
                                       timeout=150, stdout=subprocess.PIPE, text=True)
                print(first.stdout, end="", flush=True)
                if first.returncode or "TABS saved upgrade fixture" not in first.stdout:
                    with lock:
                        print(f"Requests before stop {requests[:32]}")
                    raise SystemExit("Writing build did not save the expected tabs")
                with lock:
                    if len(requests) != args.count or set(requests) != {f"/tab/{i}" for i in range(args.count)}:
                        raise SystemExit(f"Expected exactly one initial request per page, got {requests[:32]}")
                    requests.clear()
                    request_times.clear()
            if args.case.startswith("seal-"):
                env.update(LUMEN_SEAL_FIXTURE=str(uuid.uuid4()), LUMEN_SEAL_REOPEN="0")
                first = subprocess.run([executable, "--check-tab-restore"], env=env, timeout=150,
                                       stdout=subprocess.PIPE, text=True)
                print(first.stdout, end="")
                if first.returncode != 86 or "TABS exiting manager" not in first.stdout:
                    raise SystemExit("Did not interrupt the fixture manager at the expected point")
                with lock:
                    if not requests or requests[0] != f"/tab/{args.selected}":
                        raise SystemExit("Initial selection was not requested first")
                    requests.clear()
                    request_times.clear()
                env["LUMEN_SEAL_REOPEN"] = "1"
            result = subprocess.run([executable, "--check-tab-restore"], env=env, timeout=150,
                                    stdout=subprocess.PIPE, text=True)
        finally:
            server.shutdown()
    print(result.stdout, end="")
    print(f"Loopback requests {len(requests)}, first {requests[:4]}")
    if len(request_times) > 1:
        print(f"First two requests separated by {round((request_times[1] - request_times[0]) * 1000)} ms")
    if args.case in ("normal", "early", "slow-front"):
        offset, target = reopened[-1] if reopened else (0, f"/tab/{args.selected}")
        if target in requests[offset:]:
            i = requests.index(target, offset)
            lag = round(1000 * (request_times[i] - request_times[offset]))
            print(f"Selected request position {i - offset + 1}, lag behind first {lag} ms")
    if args.case == "slow-front":
        if not delayed_response or len(request_times) < 2 or request_times[1] >= delayed_response[0]:
            raise SystemExit("A slow selected page held back all background requests")
        if "background_reason=frontDeadline" not in result.stdout:
            raise SystemExit("The bounded wait for a slow front page was not exercised")
    if result.returncode or "TABS PASS" not in result.stdout:
        raise SystemExit("Profile check failed")
    timings = [line for line in result.stdout.splitlines() if line.startswith("TABS launch_ms ")]
    if args.native_previews and (not timings or any("nativePreviews=" not in line or "previewBegin=" in line for line in timings)):
        raise SystemExit("Expected Safari's ordinary preview path")
    if args.expect_skip and (not timings or any("previewSkipped=" not in line or "previewRestored=" not in line for line in timings)):
        raise SystemExit("Expected skipped start-page previews and restored native behavior")
    if args.case in ("off", "ephemeral", "no-history"):
        if set(requests) != {"/tab/start"}:
            raise SystemExit("Expected only the start page when restoration is disabled")
    elif args.case.startswith("checkpoint") or args.case in ("interrupt", "early", "same-page-close", "loading-close", "short-close", "submitted-close", "native-close", "window-close", "focus-pair"):
        if len(reopened) != 1:
            raise SystemExit("Expected one relaunch boundary")
        offset, selected = reopened[0]
        if args.case == "checkpoint-slow" and f"/tab/{args.selected}" not in requests[:offset]:
            raise SystemExit("The slow page never started before interruption")
        later = requests[offset:]
        print(f"Relaunch requests {len(later)}, expected front {selected}, first {later[:4]}")
        wanted = {f"/tab/{i}" for i in range(args.count)}
        if args.case == "same-page-close":
            wanted = {"/tab/0"}
            if len(later) != args.count:
                raise SystemExit("Missing repeated requests after closing the window")
        if args.case == "checkpoint-close":
            wanted.remove(f"/tab/{args.selected}")
        if set(later) != wanted:
            raise SystemExit("Wrong pages requested after relaunch")
        # Two windows may start in either network order. The Swift side also
        # checks the front window and every saved position independently.
        if args.case not in ("focus-pair", "checkpoint-pair") and later[0] != selected:
            raise SystemExit("The recovered selection was not requested first on relaunch")
    elif args.case == "switch":
        # The user can select another tab before the first response. Both tabs
        # still own their saved requests, regardless of network arrival order.
        expected = {f"/tab/{i}" for i in range(args.count)}
        if set(requests) != expected or len(requests) != len(expected):
            raise SystemExit(f"Expected one request per restored tab after switching, got {requests}")
    elif args.case == "multiple":
        expected = {f"/tab/{i}" for i in range(2 * args.count)}
        if set(requests) != expected or len(requests) != len(expected):
            raise SystemExit(f"Expected one request per page across both windows, got {requests}")
        print(f"Both windows requested all {len(expected)} distinct pages exactly once")
    elif args.case not in ("close", "focus"):
        count = min(4, args.count) if args.case == "duplicates" else args.count
        if args.case == "upgrade" and len(requests) != count:
            raise SystemExit(f"Expected one request per reopened tab, got {requests[:32]}")
        if set(requests) != {f"/tab/{i}" for i in range(count)}:
            raise SystemExit("Some page requests did not reach the fixture")
        selected = args.selected + (1 if args.case == "seal-live" else 0)
        if requests[0] != f"/tab/{selected % count}":
            raise SystemExit("The selected tab was not requested first")


if __name__ == "__main__":
    main()
