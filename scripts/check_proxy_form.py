#!/usr/bin/env python3
"""Exercise the macOS add/edit sheet with the existing local self-test service."""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import plistlib
import socket
import socketserver
import subprocess
import tempfile
import threading
import time
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

import selftest_proxy

from check_local_preview import Fixture


def run(app, scratch, language, timing=False):
    contents = app.resolve() / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != "io.lumenbrowser.SettingsCheck" or "PBAccountServerURL" in info:
        raise ValueError("Use the dedicated SettingsCheck debug build")
    base = Path(tempfile.mkdtemp(prefix="lumen-settings-", dir=scratch)).resolve()
    print(f"Test fixture and screenshots in {base}", flush=True)
    (base / "tmp").mkdir(mode=0o700)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("PB_", "LUMEN_", "PRIVACYBROWSER_"))}
    env.update(TMPDIR=str(base / "tmp") + "/", PRIVACYBROWSER_VAULT_DIR=str(base / "vault"),
               PRIVACYBROWSER_LANG=language, PB_GEO_SERVICES_OFF="1", PB_SAFARI_CHROME="1")
    env["LUMEN_FORM_DIR"] = str(base)
    answer = selftest_proxy.answer

    def controlled_answer(conn, via, path, request):
        # Hold just the local test response until the editor has changed or closed.
        gate = parse_qs(urlsplit(path).query).get("gate", [""])[0]
        if gate not in ("cancel", "address", "name"):
            return answer(conn, via, path, request)
        (base / (gate + ".waiting")).touch()
        deadline = time.monotonic() + 12
        while not (base / (gate + ".release")).exists():
            if time.monotonic() > deadline:
                raise TimeoutError(gate)
            time.sleep(0.02)
        try:
            answer(conn, via, path, request)
        except (BrokenPipeError, ConnectionResetError):
            pass  # The editor can cancel the request as well as ignore its result.
        (base / (gate + ".finished")).touch()

    with ExitStack() as stack:
        stack.enter_context(patch.object(selftest_proxy, "answer", controlled_answer))
        # Reserve the failing port for the entire run without accepting connections.
        refused = stack.enter_context(socket.socket())
        refused.bind(("127.0.0.1", 0))
        env["LUMEN_FORM_BAD"] = str(refused.getsockname()[1])
        for key in ("LUMEN_FORM_GOOD", "LUMEN_FORM_OTHER"):
            server = stack.enter_context(socketserver.ThreadingTCPServer(("127.0.0.1", 0), Fixture))
            server.daemon_threads = True
            threading.Thread(target=server.serve_forever, daemon=True).start()
            stack.callback(server.shutdown)
            env[key] = str(server.server_address[1])
        phases = ("proxy-timing",) if timing else ("proxy-retry", "proxy-reopen")
        for phase in phases:
            subprocess.run([contents / "MacOS/Lumen", "--check-settings-flow", "-ApplePersistenceIgnoreState", "YES"],
                           env=dict(env, LUMEN_SETTINGS_PHASE=phase), check=True, timeout=180)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--scratch", type=Path)
    parser.add_argument("--language", choices=("en", "ru"), default="en")
    parser.add_argument("--timing", action="store_true", help="Compare saved TCP and tunnel times in the list and Safari panel")
    args = parser.parse_args()
    run(args.app, args.scratch, args.language, args.timing)
