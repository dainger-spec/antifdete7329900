"""APFS feasibility experiment for vm_close_check's disposable guest only.

This deliberately has no entry point for an existing machine. The lab has
fixed settings and no transfers. A real restore must also reconcile settings,
shares and recovery after interruption before allowing a start.
"""
from contextlib import contextmanager, ExitStack
import ctypes
import fcntl
import hashlib
import os
from pathlib import Path
import stat
import time


FILES = ("disk.img", "aux.img", "hardware-model.bin", "machine-id.bin")
lib = ctypes.CDLL(None, use_errno=True)


def checked(result):
    if result:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


@contextmanager
def exclusive(root, *folders):
    # Same lock order as the helper. A just-exited guest can still hold images.
    with ExitStack() as scope:
        for path in (root, *folders, *(d / f for d in folders for f in FILES)):
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
            scope.callback(os.close, fd)
            deadline = time.monotonic() + 5
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        raise
                    time.sleep(0.1)
        if any((d / f).exists() for d in folders for f in ("state.json", "state.vzvmsave")):
            raise ValueError("saved state present")
        yield


def fingerprint(folder):
    result = {}
    for name in FILES:
        path = folder / name
        if not stat.S_ISREG(path.lstat().st_mode):
            raise ValueError("expected regular fixture files")
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(4 << 20), b""):
                digest.update(block)
        result[name] = (path.stat().st_size, digest.digest())
    return result


def clone(source, target):
    target.mkdir(mode=0o700)
    for name in FILES:
        checked(lib.clonefile(os.fsencode(source / name), os.fsencode(target / name), 0))


def exchange(root, current, candidate, expected):
    with exclusive(root, current, candidate):
        if fingerprint(candidate) != expected:
            raise ValueError("different contents")
        # Darwin sys/stdio.h RENAME_SWAP. Both old directories survive.
        checked(lib.renamex_np(os.fsencode(current), os.fsencode(candidate), 0x2))


def probe(helper, request, check_run):
    root = Path(request["libraryDirectory"])
    live = root / "guest"
    if (not root.name.startswith("vm-close-check-") or str(live) != request["machineDirectory"]
            or live.exists() or request["transfersFiles"] or request["network"] != "closed"):
        raise ValueError("requires a new isolated fixture")
    point, previous, broken = (root / x for x in ("point", "previous", "broken"))
    external = root / "outside"
    external.write_text("original")
    check_run(helper, request, ["stop"], woke=False, asleep=True)
    try:
        with exclusive(root, live):
            raise RuntimeError("sleep was accepted")
    except ValueError as exc:
        if str(exc) != "saved state present":
            raise
    print("PASS sleep refused", flush=True)
    check_run(helper, request, ["shutdown"], woke=True, asleep=False)
    with exclusive(root, live):
        clone(live, point)
        original = fingerprint(live)
    print("PASS captured cold fixture", flush=True)
    check_run(helper, request, ["shutdown"], woke=False, asleep=False)
    external.write_text("newer")
    with exclusive(root, live, point):
        later = fingerprint(live)
        if original == later:
            raise RuntimeError("guest did not change")
        clone(point, broken)
        clone(point, previous)
        (previous / "share").mkdir()
        with (broken / "aux.img").open("r+b") as f:
            byte = f.read(1)
            f.seek(0)
            f.write(bytes([byte[0] ^ 1]))
    inode = live.stat().st_ino
    try:
        exchange(root, live, broken, original)
        raise RuntimeError("damaged copy was accepted")
    except ValueError as exc:
        if str(exc) != "different contents" or live.stat().st_ino != inode:
            raise
    print("PASS same-length damage rejected before exchange", flush=True)
    exchange(root, live, previous, original)
    check_run(helper, request, ["shutdown"], woke=False, asleep=False)
    exchange(root, live, previous, later)
    if live.stat().st_ino != inode or external.read_text() != "newer":
        raise RuntimeError("original directory or external fixture lost")
    check_run(helper, request, ["stop"], woke=False, asleep=True)
    if fingerprint(point) != original:
        raise RuntimeError("starting the clone changed its source")
    print("PASS both versions started, original point unchanged and external marker retained", flush=True)
