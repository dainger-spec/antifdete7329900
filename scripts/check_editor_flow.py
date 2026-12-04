#!/usr/bin/env python3
"""Exercise the real profile editor in a dedicated debug build on a logged-in Mac."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import threading

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--language", choices=["en", "ru"])
    parser.add_argument("--phase", choices=["editor", "launch", "queue", "queue-lock", "projects", "project-startup", "many"])
    parser.add_argument("--safari", action="store_true", help="Require the hosted Safari interface for launches")
    parser.add_argument("--catalogue", type=int, choices=[50, 500, 1000],
                        help="Measure the manager with this many saved profiles and six Safari windows")
    parser.add_argument("--idle-minutes", type=int, default=0,
                        help="Keep six windows open and sample their processes every minute (1–180)")
    args = parser.parse_args()
    if not 0 <= args.idle_minutes <= 180 or (args.idle_minutes and args.phase != "many"):
        parser.error("--idle-minutes needs --phase many and a duration from 1 to 180")
    if args.catalogue and args.phase != "many":
        parser.error("--catalogue needs --phase many --safari")
    if args.phase == "many" and not args.safari:
        parser.error("Run the multi-profile measurement with --safari")
    contents = args.app.resolve() / "Contents"
    with (contents / "Info.plist").open("rb") as stream:
        if plistlib.load(stream)["CFBundleIdentifier"] != "io.lumenbrowser.SettingsCheck":
            parser.error("Supply a dedicated SettingsCheck debug build")
    binary = contents / "MacOS" / "Lumen"
    if b"--check-settings-flow" not in binary.read_bytes():
        parser.error("The debug fixture is missing")
    if args.idle_minutes and b"LUMEN_IDLE_MINUTES" not in binary.read_bytes():
        parser.error("Rebuild SettingsCheck with idle sampling enabled")
    requests = []

    class Page(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path not in ("/retry", "/direct", "/work") and not self.path.startswith("/batch/"):
                self.send_error(404)
                return
            requests.append(self.path)
            body = b"<title>Local profile check</title>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Page) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            for lang in [args.language] if args.language else ["en", "ru"]:
                for phase in [args.phase] if args.phase else ["editor", "launch", "queue", "projects", "project-startup"]:
                    base = Path(tempfile.mkdtemp(prefix="lumen-settings-"))
                    print(base, flush=True)
                    (base / "tmp").mkdir()
                    requests.clear()
                    env = dict(os.environ, TMPDIR=str(base / "tmp") + "/", PRIVACYBROWSER_LANG=lang,
                               PRIVACYBROWSER_VAULT_DIR=str(base / "vault"), LUMEN_SETTINGS_PHASE=phase,
                               PB_PROFILE_PROCESS="1", PB_SAFARI_CHROME="1" if args.safari else "0", PB_GEO_SERVICES_OFF="1",
                               LUMEN_TEST_PORT=str(server.server_port), LUMEN_IDLE_MINUTES=str(args.idle_minutes))
                    env.pop("LUMEN_CATALOGUE_SIZE", None)
                    if args.catalogue:
                        env["LUMEN_CATALOGUE_SIZE"] = str(args.catalogue)
                    for key in ("PB_ACCOUNT_SERVER_URL", "PB_ENTITLEMENT_PUBLIC_KEYS"):
                        env.pop(key, None)
                    subprocess.run([binary, "--check-settings-flow", "-ApplePersistenceIgnoreState", "YES"],
                                   env=env, check=True, timeout=(480 if args.catalogue else 150) + 60 * args.idle_minutes)
                    expected = ["/direct", "/retry"] if phase in ("launch", "queue", "projects") else []
                    if phase == "project-startup":
                        expected = ["/direct", "/retry", "/direct", "/retry"]
                    if phase == "projects":
                        expected.append("/work")
                    matched = (requests[:2] == expected[:2] and sorted(requests[2:]) == sorted(expected[2:])
                               if phase == "project-startup" else requests == expected)
                    if phase == "queue-lock":
                        # A child may close before its first page loads. Only the
                        # initial wave can make requests, each at most once.
                        expected = [f"/batch/{index}" for index in range(4)]
                        matched = len(requests) == len(set(requests)) and set(requests) <= set(expected)
                    if phase == "many":
                        expected = [f"/batch/{index}" for index in range(6)]
                        if args.catalogue:
                            expected.insert(0, "/batch/0")
                        matched = sorted(requests) == expected
                    if not matched:
                        raise SystemExit(f"Expected {expected}, received {requests}")
                    print(f"{lang} {phase} PASS {requests}", flush=True)
        finally:
            server.shutdown()

if __name__ == "__main__":
    main()
