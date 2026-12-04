# Creating a profile and saving edits

Create Profile saves a stopped profile. Return in the name field uses the same
action. Return in a note inserts a paragraph. Create and Launch is available on
new profiles and uses the ordinary validation, save and launch paths.

When a connection check is needed, its continuation keeps the requested action
only for that submission. Editing during the check, a refusal or cancellation
stops that submission. After a successful save the editor accepts no second
submission while the sheet closes. If an import was requested it must finish
first. A failed import leaves the newly saved profile stopped.

The main list receives the new ID and the requested action. After dismissal it
selects the saved row, clears a filter or query only if it hides that row, and
scrolls to it. It uses the normal app launch checks. A launch error leaves the
profile available for another attempt. The launch control is in the row in a
wide list and in the inspector in the compact layout.

Escape first closes an open choice list. In the form it follows Cancel, including
when a text view sends the window's exit command. Direct interactive dismissal
of the sheet is disabled so it cannot bypass the draft comparison. An unchanged
draft closes. With edits the user can keep editing, discard or save. An unsaved
draft is in memory and can be lost if the application itself exits unexpectedly.

## Local checks

From the app repository on a logged-in Mac, run the following in a disposable
test session. The editor check briefly activates its own windows and opens
short-lived browser windows. Avoid typing into those windows during the run.

```sh
out=$(mktemp -d)
CONFIG=debug SANDBOX=0 BUNDLE_ID=io.lumenbrowser.SettingsCheck APP_DIR="$out" scripts/build-app.sh
python3 scripts/check_editor_flow.py "$out/Lumen.app"
python3 scripts/check_editor_flow.py "$out/Lumen.app" --phase launch --safari
swift test --filter InterruptedSaveTests
```

The script prints temporary directories containing synthetic vaults and test
renders. Use `--language ru` or `--language en` and `--phase editor` or
`--phase launch` to repeat individual cases. It exercises the editor sheet,
the confirmation buttons and the list. It checks a real local page in Lumen's
own window by default. The optional Safari run requires the hosted Safari
interface. Each launch run introduces one controlled refusal. It does not exercise
a production account, a proxy, an external page, sandbox permissions or the
signed installer. Testing with new users remains separate.

## Interrupting a write

The macOS debug test starts a child process for each side of the file rename
for settings, the profile index and open tabs. The child exits without unwinding.
The parent reopens through the normal unlock path, compares the note and tab
selection, syncs through a temporary folder with an independent second copy,
and retries the writes. Tabs stay local. The debug observer is scoped to the
writer task and is absent from release builds.

Each file is replaced separately. A stop after the configuration rename can
leave the new note with the older index revision. The sync check covers that
interval. A stop before rename can leave an unused temporary file. These tests
do not simulate a power failure, promise atomicity across several files, or
recover a draft that never reached Save.
