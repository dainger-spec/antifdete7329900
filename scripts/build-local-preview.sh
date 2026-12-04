#!/bin/bash
# A developer build for manual review, with its own default vault and no feed.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
out="$(mktemp -d "$PWD/build/local-review-XXXXXXXX")"
unset UPDATE_FEED_URL UPDATE_PUBLIC_KEYS UPDATE_TEAM_ID ACCOUNT_SERVER_URL ACCOUNT_SITE_URL ENTITLEMENT_PUBLIC_KEYS
unset PB_ACCOUNT_SERVER_URL PB_ENTITLEMENT_PUBLIC_KEYS PRIVACYBROWSER_VAULT_DIR PB_SAFARI_CHROME
export CONFIG=release SANDBOX=0 SIGN_IDENTITY=- NE=0 CAM=0 VM=1 OVPN=1 XRAY=1
export APP_DIR="$out" BUNDLE_ID=io.lumenbrowser.Lumen.LocalPreview
export APP_VERSION="${APP_VERSION:-0.1.36}" APP_BUILD="${APP_BUILD:-$(date +%s)}"
if [[ -x "build/xray/xray-darwin-arm64" && "$(uname -m)" == arm64 ]]; then
  export XRAY_BINARY="$PWD/build/xray/xray-darwin-arm64"
fi
scripts/build-app.sh
app="$out/Lumen Preview.app"
mv "$out/Lumen.app" "$app"
codesign --verify --strict --deep "$app"
python3 - "$app" <<'PY'
import plistlib, sys
from pathlib import Path
contents = Path(sys.argv[1]) / "Contents"
info = plistlib.loads((contents / "Info.plist").read_bytes())
assert info["CFBundleIdentifier"] == "io.lumenbrowser.Lumen.LocalPreview"
assert "PBUpdateFeedURL" not in info and "PBAccountServerURL" not in info
for name in ("Lumen", "LumenProfile", "LumenVM", "LumenTunnel", "LumenXray", "openvpn"):
    assert (contents / "MacOS" / name).is_file(), name
PY
printf 'Local review copy: %s\n' "$app"
