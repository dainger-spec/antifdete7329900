"""Check an already built local Preview on a Mac with a GUI. No feed or server required."""
import argparse
from collections import Counter
import http.client
import json
import os
from pathlib import Path
import plistlib
import socketserver
import subprocess
import tempfile
import threading

import selftest_proxy


class Fixture(socketserver.BaseRequestHandler):
    def handle(self):
        selftest_proxy.handle_http(self.request)


def check(app):
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != "io.lumenbrowser.Lumen.LocalPreview":
        raise SystemExit("Expected a local Preview from scripts/build-local-preview.sh")
    if "PBUpdateFeedURL" in info or "PBAccountServerURL" in info:
        raise SystemExit("Unexpected feed or account endpoint in Preview")
    print("Preview", info["CFBundleShortVersionString"], info["CFBundleVersion"], flush=True)
    binary = contents / "MacOS"
    env = {k: v for k, v in os.environ.items() if not k.startswith(("PB_", "PRIVACYBROWSER_", "LUMEN_"))}
    with tempfile.TemporaryDirectory() as vault, socketserver.ThreadingTCPServer(("127.0.0.1", 0), Fixture) as server:
        port = server.server_address[1]
        env.update(PRIVACYBROWSER_VAULT_DIR=vault, PB_GEO_SERVICES_OFF="1", PB_SAFARI_CHROME="1",
                   PB_PROFILE_PROCESS="1", PB_SELFTEST_HTTP_PROXY_PORT=str(port))
        subprocess.run([binary / "LumenVM", "--check"], env=env, check=True, timeout=30)
        server.daemon_threads = True
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            result = subprocess.run([binary / "Lumen", "--address-bar-check", "--cold-tab"],
                                    env=env, stdout=subprocess.PIPE, text=True, timeout=275)
            print(result.stdout, end="")
            result.check_returncode()
            for mode in ("direct", "proxied"):
                if f"ADDRESS-BAR PASS cold tab, {mode}" not in result.stdout.splitlines():
                    raise SystemExit(f"Missing Safari result for {mode}")
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            try:
                conn.request("GET", "/pb-served.json")
                counts = Counter(json.load(conn.getresponse()))
            finally:
                conn.close()
            for path, expected in (("cold-address", 2), ("restore-window", 2),
                                   ("restore-tab", 2), ("replaced-busy-strip", 2),
                                   ("replaced-empty-tab", 2), ("replaced-startup-tab", 2),
                                   ("recovery-window", 2), ("refused-window", 2),
                                   ("missing-navigation", 2),
                                   ("edited-start", 0), ("abandoned-address", 0)):
                actual = counts["/lumen-" + path]
                if actual != expected:
                    raise SystemExit(f"{path} expected {expected} requests, received {actual}")
                print(path, actual)
        finally:
            server.shutdown()
            worker.join()
    print("Local Preview package and Safari checks passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    check(parser.parse_args().app.resolve())
