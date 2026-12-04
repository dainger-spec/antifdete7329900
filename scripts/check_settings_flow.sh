#!/bin/bash
# Run on a logged-in Mac. All clicks and images belong to the test process.
# Build with CONFIG=debug SANDBOX=0 BUNDLE_ID=io.lumenbrowser.SettingsCheck
# APP_DIR="$out" scripts/build-app.sh, then pass "$out/Lumen.app" here.
set -eu
app=${1:?path to dedicated Lumen.app}
bin="$app/Contents/MacOS/Lumen"
[[ -x "$bin" && $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist") == io.lumenbrowser.SettingsCheck ]] &&
    LC_ALL=C grep -a -q -- '--check-settings-flow' "$bin" || { echo "Supply a SettingsCheck debug build" >&2; exit 2; }
unset PB_ACCOUNT_SERVER_URL PB_ENTITLEMENT_PUBLIC_KEYS
for lang in en ru; do
    for folder in "PrivacyBrowser" "Lumen Local Preview" "Архив 25%" vault; do
        base=$(mktemp -d "${TMPDIR:-/tmp}/lumen-settings-XXXXXXXX")
        echo "Inspect $lang set-aside in $base"
        mkdir "$base/tmp"
        TMPDIR="$base/tmp/" PRIVACYBROWSER_VAULT_DIR="$base/$folder" PRIVACYBROWSER_LANG="$lang" \
            PB_GEO_SERVICES_OFF=1 LUMEN_SETTINGS_PHASE=set-aside \
            perl -e 'alarm 90; exec @ARGV' "$bin" --check-settings-flow -ApplePersistenceIgnoreState YES
    done
    base=$(mktemp -d "${TMPDIR:-/tmp}/lumen-settings-XXXXXXXX")
    echo "Inspect $lang screenshots in $base"
    mkdir "$base/tmp"
    for phase in create retry reopen warnings recovery late late-reopen account-late points points-limit notices pins pins-reopen collections collections-reopen sidebar-short project-search project-selection project-selection-reopen project-editing project-editing-reopen support guide guide-recovery vm-templates review-sheets file-retry issues tags rename rename-reopen templates templates-inspect templates-reopen settings-search proxy-filters; do
        if [[ $phase == recovery || $phase == late || $phase == account-late || $phase == points || $phase == points-limit || $phase == notices || $phase == pins || $phase == collections || $phase == sidebar-short || $phase == project-search || $phase == project-selection || $phase == project-editing || $phase == support || $phase == guide || $phase == guide-recovery || $phase == vm-templates || $phase == review-sheets || $phase == file-retry || $phase == issues || $phase == tags || $phase == rename || $phase == templates || $phase == settings-search || $phase == proxy-filters ]]; then
            base=$(mktemp -d "${TMPDIR:-/tmp}/lumen-settings-XXXXXXXX")
            echo "Inspect $lang $phase in $base"
            mkdir "$base/tmp"
        fi
        echo "$lang $phase"
        TMPDIR="$base/tmp/" PRIVACYBROWSER_VAULT_DIR="$base/vault" PRIVACYBROWSER_LANG="$lang" \
            PB_GEO_SERVICES_OFF=1 LUMEN_SETTINGS_PHASE="$phase" \
            perl -e 'alarm 90; exec @ARGV' "$bin" --check-settings-flow -ApplePersistenceIgnoreState YES
    done
done
