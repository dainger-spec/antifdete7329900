#!/bin/bash
# Typing into Safari's address bar in a profile's own process (`Lumen --address-bar-check`,
# AddressBarCheck): one profile per search engine, held to the self-test proxy, "google" typed one
# key press at a time; the field must hold it, with no exception and no notice. Then a real Return:
# the search must go to the profile's engine, as the proxy sees it (Google's profile also goes to
# example.com and to the completion list's first row). And Safari's stores in each profile's home,
# before and after. A customer's address bar put up "not available in a profile" at every key
# (0.1.17 or earlier); another's, on macOS 27.2.1, at Return.
#
#   scripts/address_bar_check.sh <Lumen.app> [out folder] [engines, e.g. google,bing]
#
# Exit 0 when it passed, 1 when not; its lines are in <out>/check.txt, the proxy's in <out>/proxy.txt.
# TITLE names the notice on the run's page. QUICK=1 types "google" once, in one launch, per engine.
# The Google check also renders fixture pages in direct and proxied profiles while the selected
# tab's content is hidden and Safari ignores its usual load request (0.1.31 regression).
# PB_ADDRESS_BAR_SOCKS=1 uses the SOCKS5 listener for the proxied profiles.
# COLD_TAB_ONLY=1 runs the recovery checks and request counts without the search engine sweep.
# Combine it with PB_ADDRESS_BAR_STARTUP_TIMEOUT=1 to check a silent connection through the request deadline.
# On Safari 27, LUMEN_TEST_TAB_CLUSTERING=1 in a debug build models a Mac where
# automatic grouping is available. The real Safari window must retain its first
# tab and render the fixture. Require proof that both child processes ran it.
# Add LUMEN_TEST_NATIVE_TAB_SORT=1 to leave the native sorter active and
# exercise the app policy independently of the capability and sorter hooks.
# The process-swap fixture submits a missing navigation to the same Safari
# method as the client stack and verifies that the request is sent once.
# The 0.1.46 regression holds an image open on the previous document while
# WebKit refuses the requested page. A second case refuses both the original
# and replacement tabs after Return clears the editor. Check rendered content,
# profile store identity and request counts. A missing alert alone proves nothing.
# These injected refusals exercise recovery. They cannot identify what made
# WebKit refuse navigation on a particular Mac.
# PB_ADDRESS_BAR_LANGUAGE sets the profile's language (e.g. en-GB). In that case Google first
# searches from a blank tab. PB_ADDRESS_BAR_RESTORED_PROFILE=1 gives the temporary Google
# profile archived search preferences for Bing and a damaged history file before launch.
# FS_TRACE=1 traces the profiles' file-system calls meanwhile (fs_usage, sudo) into <out>/fs.txt and
# says where Safari's code looked for its stores and what it was refused (scripts/safari_stores_trace.py).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
APP="${1:?the app, e.g. build/unsandboxed/Lumen.app}"
OUT="${2:-build/address-bar}"
ENGINES="${3:-}"
PORT="${PB_ADDRESS_BAR_PORT:-18300}"
mkdir -p "$OUT"
python3 "$HERE/selftest_proxy.py" --http "$PORT" --socks "$((PORT + 1))" > "$OUT/proxy.txt" 2>&1 &
PROXY=$!
trap 'kill "$PROXY" 2>/dev/null' EXIT
for attempt in $(seq 1 40); do nc -z 127.0.0.1 "$PORT" && break; sleep 0.5; done
if ! nc -z 127.0.0.1 "$PORT"; then
  echo "ADDRESS-BAR FAIL the self-test proxy did not start (see $OUT/proxy.txt)" | tee "$OUT/check.txt"
  exit 1
fi
# AX_POLLER=1: an accessibility client reads the focused field all along, as the apps that act on
# every key press through the accessibility API do (scripts/ax_poller.swift); its lines go to
# <out>/ax-poller.txt.
POLLER=""
if [[ "${AX_POLLER:-}" == "1" ]]; then
  if swiftc -O "$HERE/ax_poller.swift" -o "$OUT/ax_poller" > "$OUT/ax-poller-build.txt" 2>&1; then
    "$OUT/ax_poller" 900 > "$OUT/ax-poller.txt" 2>&1 &
    POLLER=$!
    trap 'kill "$PROXY" 2>/dev/null; [[ -n "$POLLER" ]] && kill "$POLLER" 2>/dev/null' EXIT
  else
    echo "ADDRESS-BAR INFO the accessibility client did not build (see $OUT/ax-poller-build.txt)"
  fi
fi
TRACE=""
if [[ "${FS_TRACE:-}" == "1" ]]; then
  if sudo -n true 2>/dev/null; then
    sudo -n fs_usage -w -f filesys LumenProfile > "$OUT/fs.txt" 2>&1 &
    TRACE=$!
    sleep 2
    trap 'kill "$PROXY" 2>/dev/null; [[ -n "$POLLER" ]] && kill "$POLLER" 2>/dev/null; sudo -n pkill -INT -f "fs_usage -w" 2>/dev/null' EXIT
  else
    echo "ADDRESS-BAR INFO no sudo: the profiles' file-system calls are not traced"
  fi
fi
args=(--address-bar-check)
[[ "${COLD_TAB_ONLY:-}" == "1" ]] && args+=(--cold-tab)
[[ -n "$ENGINES" ]] && args+=(--engines "$ENGINES")
[[ "${QUICK:-}" == "1" ]] && args+=(--quick)
PRIVACYBROWSER_LANG="${PRIVACYBROWSER_LANG:-en}" PB_SELFTEST_HTTP_PROXY_PORT="$PORT" "$APP/Contents/MacOS/Lumen" "${args[@]}" \
  2> "$OUT/stderr.txt" | tee "$OUT/check.txt"
status=${PIPESTATUS[0]}
if [[ "${LUMEN_TEST_NATIVE_TAB_SORT:-}" == missing-hooks ]]; then
  fixtures=$(grep -cF "ADDRESS-BAR fixture topic=1 nativeGrouping=1" "$OUT/stderr.txt")
  if [[ "${LUMEN_TEST_TOPIC_AVAILABLE:-}" != 1 || "$fixtures" -lt 2 ]]; then
    echo "ADDRESS-BAR FAIL missing-hooks check needs native grouping in both debug profiles"
    status=1
  fi
fi
if [[ "${LUMEN_TEST_NATIVE_TAB_SORT:-}" == 1 ]]; then
  policies=$(grep -cF "ADDRESS-BAR fixture testing policy with native Safari sorter" "$OUT/stderr.txt")
  if [[ "${LUMEN_TEST_TAB_CLUSTERING:-}" != 1 || "$policies" -lt 2 ]]; then
    echo "ADDRESS-BAR FAIL native sorter check needs clustering enabled and both debug profiles"
    status=1
  fi
fi
if [[ "${LUMEN_TEST_TAB_CLUSTERING:-}" == 1 ]]; then
  fixtures=$(grep -cF "ADDRESS-BAR fixture enabled Safari page clustering before host setup" "$OUT/stderr.txt")
  if [[ "$fixtures" -lt 2 ]] || ! grep -Fxq "ADDRESS-BAR PASS cold tab, proxied" "$OUT/check.txt"; then
    echo "ADDRESS-BAR FAIL clustering regression needs a debug build and both cold profiles on Safari 27"
    status=1
  fi
fi
if [[ "${COLD_TAB_ONLY:-}" == 1 && "$status" == 0 ]]; then
  for mode in direct proxied; do
    if ! grep -Fxq "ADDRESS-BAR PASS cold tab, $mode" "$OUT/check.txt"; then
      echo "ADDRESS-BAR FAIL missing recovery result for $mode"
      status=1
    fi
  done
fi
if [[ "$status" == 0 && "${PB_ADDRESS_BAR_STARTUP_TIMEOUT:-}" != 1 ]] && grep -q '^ADDRESS-BAR PASS cold tab, proxied' "$OUT/check.txt"; then
  python3 - "$PORT" <<'PY' | tee -a "$OUT/check.txt"
from collections import Counter
from http.client import HTTPConnection
import json
import sys

connection = HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=5)
connection.request("GET", "/pb-served.json")
counts = Counter(json.load(connection.getresponse()))
connection.close()
# One request in each profile (direct and proxied), including the slow response.
expected = {"lumen-cold-address": 2, "lumen-restore-window": 2, "lumen-restore-tab": 2,
            "lumen-pending-image": 2, "lumen-delayed-start": 2, "lumen-replaced-empty-tab": 2,
            "lumen-replaced-startup-tab": 2, "lumen-replaced-busy-strip": 2,
            "lumen-recovery-window": 2, "lumen-refused-window": 2,
            "lumen-missing-navigation": 2, "lumen-retry-start": 2, "lumen-retry-successor": 2,
            "lumen-edited-start": 0, "lumen-abandoned-address": 0}
for path, count in expected.items():
    if counts["/" + path] != count:
        sys.exit(f"ADDRESS-BAR FAIL {path}: expected {count} requests, received {counts['/' + path]}")
print("ADDRESS-BAR PASS delayed startup, tab recovery and restored pages requested once per profile; cancelled address never requested")
PY
  status=${PIPESTATUS[0]}
fi
if [[ -n "$TRACE" ]]; then
  sudo -n pkill -INT -f "fs_usage -w" 2>/dev/null
  sleep 2
  python3 -I "$HERE/safari_stores_trace.py" "$OUT/fs.txt" --real-home "$HOME" | tee "$OUT/stores-trace.txt"
fi
if [[ -n "$POLLER" ]]; then
  kill "$POLLER" 2>/dev/null
  grep -E "trusted|focused element|done" "$OUT/ax-poller.txt" | head -12 | sed 's/^/ADDRESS-BAR INFO /'
  tail -n 1 "$OUT/ax-poller.txt" | sed 's/^/ADDRESS-BAR INFO /'
fi
NOTICE="${TITLE:-}"
[[ -n "$NOTICE" ]] || NOTICE="Typing into Safari's address bar"
grep -E '^ADDRESS-BAR (PASS|FAIL|THROWN|AX-THREW|COMMIT-THREW|RESCUED|STORES SUMMARY)' "$OUT/check.txt" | cut -c1-900 | sed "s/^/::notice title=$NOTICE::/" || true
exit "$status"
