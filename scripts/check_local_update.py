#!/usr/bin/env python3
"""Local macOS upgrade, including the helper's LaunchServices relaunch, on disposable copies."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import socket
import ssl
import subprocess
import tempfile
import time
import uuid

import update_check as feed

ROOT = Path(__file__).resolve().parents[1]
OLD = {"0.1.34": ("6fabb879", "35"), "0.1.35": ("bf96f68b", "36")}
NEW = ("0.1.36", "37")  # Fixture labels, independent of release metadata.
ENV = {k: os.environ[k] for k in ("HOME", "PATH", "USER", "LOGNAME", "TMPDIR", "LANG", "DEVELOPER_DIR")
       if k in os.environ}
BINARY = "Contents/MacOS/Lumen"


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def snapshot(dest, revision=None):
    dest.mkdir()
    paths = ["Package.swift", "Sources", "Tests", "Resources", "scripts"]
    if revision:
        archive = dest.parent / (revision + ".tar")
        subprocess.run(["git", "archive", "-o", archive, revision, "--", *paths], cwd=ROOT, check=True)
        subprocess.run(["tar", "-xf", archive, "-C", dest], check=True)
        archive.unlink()
    else:
        names = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard", "-z", "--", *paths], cwd=ROOT)
        for raw in names.split(b"\0"):
            name = Path(os.fsdecode(raw))
            if raw and (ROOT / name).is_file():
                (dest / name).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ROOT / name, dest / name)


def inject(path, anchor, addition, replace=False):
    source = path.read_text()
    require(source.count(anchor) == 1, f"Unexpected fixture anchor in {path}: {anchor}")
    path.write_text(source.replace(anchor, addition if replace else anchor + addition))


def instrument(tree):
    require(tree.resolve() != ROOT and not (tree / ".git").exists(), "Only instrument a disposable copy")
    app = tree / "Sources/PrivacyBrowser/App"
    shutil.copy2(ROOT / "scripts/fixtures/LocalUpdate.swift", app)
    inject(app / "main.swift", "MainActor.assumeIsolated {\n", "    LocalUpdate.isolate()\n")
    inject(app / "main.swift", "        PrivacyBrowserApp.main()", "        LocalUpdate.onRelaunch()", replace=True)
    test = app / "UpdateSelfTest.swift"
    inject(test, "            guard gate.passed else { return }\n",
           "            try LocalUpdate.write(repository, id: warmUp.id)\n")
    inject(test, "            for summary in repository.list() {\n",
           '                if summary.name == "Warm-up" { try LocalUpdate.verify(repository, id: summary.id) }\n')


def logged(command, log, **options):
    with log.open("w") as out:
        result = subprocess.run(command, stdout=out, stderr=subprocess.STDOUT, **options)
    require(result.returncode == 0, f"Exit {result.returncode}, see {log}")


def build(tree, folder, version, identity, base, public):
    print("Building", version, flush=True)
    env = dict(ENV, CONFIG="debug", SANDBOX="0", NE="0", CAM="0", VM="0", OVPN="0", XRAY="0",
               BUNDLE_ID=identity, SIGN_IDENTITY="-", APP_DIR=str(folder), APP_VERSION=version[0],
               APP_BUILD=version[1], UPDATE_FEED_URL=base + "appcast.json", UPDATE_PUBLIC_KEYS=public)
    logged(["bash", "scripts/build-app.sh"], folder.with_suffix(".log"), cwd=tree, env=env)
    app = folder / "Lumen.app"
    check_app(app, identity, version)
    return app


def check_app(app, identity, version):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require((info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"])
            == (identity, *version), f"Wrong bundle at {app}")
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)


def make_feed(root, port, tool, key, old, new, previous):
    base = f"https://localhost:{port}/"
    notes = root / "notes.txt"
    notes.write_text("Local update check.\n")

    def item(app, version):
        archive = root / f"Lumen-{version[0]}.zip"
        subprocess.run(["ditto", "-c", "-k", "--keepParent", app, archive], check=True)
        return archive, feed.item(tool, str(key), str(archive), *version, base + archive.name, str(notes))

    archive, release = item(new, NEW)
    old_zip, same = item(old, previous)
    older = feed.item(tool, str(key), str(old_zip), "0.0.9", "0.9", base + "older.zip", str(notes))
    casts = {}
    for mode, items in [("stale", [release]), ("downgrade", [same, older]), ("valid", [release])]:
        if casts:
            time.sleep(1.2)  # The signed dates have second precision.
        casts[mode] = feed.appcast(tool, str(key), str(root / (mode + ".json")), items)
    casts["tampered"] = casts["long-archive"] = casts["valid"]
    casts["forged"] = feed.forged(casts["valid"], port)
    data = archive.read_bytes()
    changed = bytearray(data)
    changed[len(data) // 2] ^= 255
    return feed.Feed(casts, archive.name, data, bytes(changed))


def exercise(root, identity, old, new, previous, vault):
    disks = {}
    for name in ["base", "machines/68A26D42-081B-4DB1-89DA-55505BF90CCE"]:
        disk = vault / "VirtualMachines" / name / "disk.img"
        disk.parent.mkdir(parents=True)
        disk.write_bytes(name.encode())
        disks[disk] = (disk.stat().st_ino, disk.read_bytes())

    staging = Path.home() / "Library/Caches" / (identity + ".update")
    require(not staging.exists(), "Expected a fresh staging directory")
    log = root / "run.log"
    print("Starting", old, flush=True)
    logged([old / BINARY, "--selftest-updates", "run"], log, env=ENV, timeout=420)
    text = log.read_text(errors="replace")
    require("INFO handed-over" in text and "SELFTEST-UPDATES run PASSED" in text, str(log))

    # Never launch the candidate here. Only the real installer's relaunch can produce verify.log.
    outcome = staging / "outcome.json"
    verify = root / "verify.log"
    deadline = time.monotonic() + 360
    while time.monotonic() < deadline:
        if outcome.exists():
            result = json.loads(outcome.read_text())
            require(result["result"] == "installed", str(result))
            if verify.exists() and "SELFTEST-UPDATES verify " in verify.read_text(errors="replace"):
                break
        time.sleep(0.2)
    else:
        raise RuntimeError(f"Timed out waiting for {outcome} and {verify}")
    text = verify.read_text(errors="replace")
    paths = [Path(line[len("RELAUNCHED "):]).resolve() for line in text.splitlines() if line.startswith("RELAUNCHED ")]
    require(paths == [old.resolve()], f"Unexpected relaunch paths {paths}")
    for marker in ["PASS notes, tags", "SELFTEST-UPDATES verify PASSED"]:
        require(marker in text, f"Missing {marker} in {verify}")
    require((result["fromBuild"], result["toBuild"]) == (previous[1], NEW[1]), str(result))
    check_app(old, identity, NEW)
    require((old / BINARY).read_bytes() == (new / BINARY).read_bytes(), "Different installed executable")
    for disk, expected in disks.items():
        require((disk.stat().st_ino, disk.read_bytes()) == expected, f"Changed VM fixture {disk}")
    print("PASS", previous, "→", NEW, "swap, automatic relaunch, profile data and VM placeholders", flush=True)


def pair(root, prior, current, previous, tool):
    root.mkdir(mode=0o700)
    identity = "dev.local.Lumen" + uuid.uuid4().hex + ".PBUpdateCheck"
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    base = f"https://localhost:{port}/"
    key, cert, tls = (root / name for name in ["update.key", "feed.pem", "feed.key"])
    servers = []
    try:
        kid, public = subprocess.check_output([tool, "keygen", key], text=True).split()
        logged(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", tls,
                "-out", cert, "-days", "1", "-subj", f"/CN={feed.CERT_NAME}",
                "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:0:0:0:0:0:0:0:1",
                "-addext", "extendedKeyUsage=serverAuth"], root / "tls.log")
        vault = root / "vault"
        env = dict(FIXTURE_ID=identity, PB_SELFTEST_UPDATES="1", PRIVACYBROWSER_VAULT_DIR=str(vault),
                   PB_SELFTEST_UPDATE_CONTROL=base + "__control", PB_SELFTEST_UPDATE_BUILD=NEW[1],
                   PB_SELFTEST_UPDATE_CERT_SHA256=hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text())).hexdigest(),
                   PB_GEO_SERVICES_OFF="1", PB_PROFILE_PROCESS="1", PB_SAFARI_CHROME="0")
        (root / "environment.json").write_text(json.dumps(env))
        old = build(prior, root / "old", previous, identity, base, kid + "=" + public)
        new = build(current, root / "new", NEW, identity, base, kid + "=" + public)
        local = make_feed(root, port, tool, key, old, new, previous)
        servers = feed.serve(local, port, str(cert), str(tls))
        require(servers, "No local HTTPS listener")
        exercise(root, identity, old, new, previous, vault)
    finally:
        for server in servers:
            server.shutdown()
            server.server_close()
        for private in (key, tls):
            private.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--from-version", choices=OLD, action="append")
    parser.add_argument("--also-current", action="store_true",
                        help="Also exercise the working installer using a synthetic lower build of the working tree")
    args = parser.parse_args()
    root = Path(tempfile.mkdtemp(prefix="lumen-local-upgrade-", dir="/private/tmp"))
    print("Private test directory (retained for inspection):", root, flush=True)
    tool = feed.pbupdate()
    current = root / "current"
    snapshot(current)
    instrument(current)
    for version in dict.fromkeys(args.from_version or OLD):
        revision, build_number = OLD[version]
        prior = root / revision
        snapshot(prior, revision)
        instrument(prior)
        pair(root / version, prior, current, (version, build_number), tool)
        shutil.rmtree(prior)
    if args.also_current:
        print("Working tree on both sides, synthetic starting version", flush=True)
        pair(root / "working", current, current, ("0.1.35", "36"), tool)
    shutil.rmtree(current)
    print("Removed temporary source and compiler copies. Logs and test bundles remain in", root)


if __name__ == "__main__":
    main()
