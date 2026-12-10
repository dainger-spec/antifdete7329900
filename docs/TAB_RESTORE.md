# Restoring many tabs

The persisted format stays the same. Each window has an ordered list of web addresses and a
selected index. A repeated address can occur at several positions. A fresh profile, a profile
that does not keep history, a temporary profile and a start with restoration disabled retain
their existing startup rules.

Up to 20 nonempty windows share a total budget of 2,000 web tabs. A single window
can now use the space that used to be reserved for other windows. If the total
exceeds the budget, smaller windows are allocated first. Each window retains its
selected web address even if the tail has to be shortened. This storage limit does
not guarantee that Safari can construct or load the entire strip on a given Mac.

## Startup

In a hosted Safari window, a single saved page follows the ordinary startup path. For a strip,
Safari needs a live window while it attaches tab views. Lumen briefly makes that window
transparent and ignores mouse input there. It creates the items with Safari's own menu action,
checks whether the final menu selection and all profile web views are ready, selects the
saved item directly, submits the visible
pages and reveals the windows. Waiting for each separate page used to show every intermediate
selection. Repeated next and previous commands could also coalesce and leave the wrong item
selected. If readiness cannot be established, the previous 160 ms settling interval remains.
An incompatible first strip still uses the sequential menu path.

On Safari 27.2, selecting each temporary start page asks Safari to render a preview
of the previous one. These layouts were a major part of the wait with 100 tabs.
`SafariRestorePreviews` skips those previews only while assembling the complete
hidden strip in the profile process. It checks the exact Objective-C signature
and only skips a main-thread request for a tab content controller attached to one
of the transparent windows ignoring mouse input. Other requests go to the original
method. The original implementation is put back before real navigation and display.
A missing or changed method, a partial strip or a different controller keeps Safari's
usual behavior. System Safari and the user's new-tab preferences are unchanged.

In Lumen's own window, the controller creates the tab models in saved order, selects once and
shows the window. The strip can use a saved host until the page supplies a title.
When stopping with multiple windows, Lumen saves its own windows in AppKit front-to-back
order, retaining unlisted windows at the end. It presents secondary windows behind the
first one to avoid handing each one the keyboard. Existing saved window lists remain readable.

Both paths give a newly selected item priority in the queue. Background pages wait until
the first visible page commits a web address or the deadline passes. Hosted Safari uses three times the measured
strip preparation time, bounded to two through eight seconds. On a busy Mac a large
strip can take several seconds to prepare and WebKit may still be starting the
visible page when a fixed two-second budget expires. The window is already usable
during this wait. Lumen's own window keeps its one-second deadline. The wait ends if the first view
is released. The queue stays open across later navigations. A manual selection bypasses
the wait. The deadline lets a background request overtake a very slow front page.
Submission priority cannot guarantee the order a server observes. Ordinary background starts are
paced and held while three tracked views are loading. A foreground choice can exceed this
limit. Safari tracks the views it can observe across the restored windows. Lumen's own window
schedules per window. This limits simultaneous page starts. The native tab items and views
still take memory, and constructing a large strip still costs time. The window can appear
before page titles are ready.

## Saving while pages are pending

The queue is associated with individual tabs. Closing a tab removes it from future snapshots.
A pending address is used for saving only while the tab still exists and has no usable current
address. Downloads are excluded. In Safari the saved address is held against a weak item
reference. Safari can briefly lose a provisional URL when selection changes. The queued
address survives until WebKit confirms a committed page. If a previously readable item
stays in the strip but temporarily has no address, Lumen checks the other address
getters and the associated web view, then falls back to the last readable address
for that exact live tab. Closed items cannot contribute a page by position or title.
For a new hosted tab, Return can precede Safari publishing the web address.
Lumen keeps a submitted website or confirmed search against the live tab item.
It also observes the first provisional web navigation on the corresponding
WebKit view, which covers native actions that bypass Return. During the first
15 seconds a snapshot can use that address while Safari still reports the
original internal page or no page. A live web URL takes precedence. A temporary
submission never populates the long-lived last-readable-address fallback.
Closing the item removes it from consideration. The saving rules for temporary
profiles, disabled history and disabled restore still apply.

Actual page observations and the address bar continue to use the live page.
An incomplete native strip retains the previous snapshot. A process exit while the strip is
still under construction can therefore return to the last complete saved state.

## Saving during browsing

With restoration enabled, an ordinary profile that keeps history updates the same
encrypted local `tabs.bin`. The setting applies regardless of profile age.
Versions 0.1.34 through 0.1.48 could store a date for an enabled switch. A
profile created before that date opened its start page and its next stop could
remove its previous tabs. This also affected local session cookies. The manager
now converts that date to an explicit enabled choice. An explicit current off
choice stays off. If there is only a legacy boolean, its value is respected.
Temporary profiles and profiles without history remain excluded. Migration does
not reconstruct previously removed pages or infer open tabs from history.
A warm-up window alone cannot supply a snapshot. The list stays on this Mac.

- Lumen samples its own windows after a selection, tab change, navigation or focus
  change. Pending restored addresses remain attached to the corresponding tabs.
- Hosted Safari checks selection and count on known native tab views about every
  300 ms while active. It also requests a full read on address or focus changes,
  after opening the strip and roughly every five seconds in the foreground. Losing
  focus requests a final sample and stops the polling timer until activation.
  Background saves require a full native strip in each participating window.
  Older Safari builds that expose only the front page retain the stop-only fallback.
- On a press of the red window close button, Lumen samples the intact strip before
  Safari can detach its pages. If the last window's closing notification yields a
  shorter or incomplete list, the complete sample survives. A later mouse press
  or keystroke invalidates a cancelled close. Closing one of several windows still
  keeps the remaining windows, including minimized ones.
- `OpenTabsAutosave` combines notifications over 350 ms before sampling on the
  main actor. Unchanged windows, including an unchanged initial layout, skip the
  background write. A transient empty read before the first page cannot clear the
  previous file. After observing pages, a deliberately empty layout can clear it.
- Encryption and atomic replacement run off the main actor, one write per profile
  at a time. A failed write schedules a fresh sample after ten seconds. Normal stop
  cancels the timer, waits for any active write and applies the final layout. If no
  window supplied a final layout the previous copy survives. Opting out clears it
  at stop. A crash before a write completes can still lose the latest changes.
- Clearing the list succeeds if the file is already absent. If the folder
  temporarily refuses deletion, the writer keeps retrying from the live windows
  while the profile is running. A file replaced during validation is left alone.
  When the final save or removal fails, Lumen reports that older tabs may reopen
  and continues closing the profile. There is no retry timer after shutdown.
- During unlock the manager looks for interrupted saves. Consecutive checks
  share one scan of WebKit's directories. After an asynchronous recovery the
  manager discards the scan. The same ownership checks apply to each candidate.

## Close-button regression

The Safari checks post a click to the test window's red button and reopen the
same disposable profile. `submitted-close` uses the Return handler and checks
each snapshot immediately before and after submission. An unsubmitted edit
must stay out of the saved list. The submitted URL must be available immediately.
The test also shortens the last close notification to four items and checks all
seven addresses and the selection after relaunch. `same-page-close` types the same address in new tabs.
`loading-close` holds back HTTP responses. `short-close` simulates a late
read of four items after a seven-tab strip was visible. The simulation is
debug-only. `window-close` closes during restoration of an existing strip.
The checks compare saved order, multiplicity and selection as well as the
first visible layout on relaunch. A successful simulation alone cannot
establish which timing or Safari behavior caused a report in the field.

## Local checks on macOS

Build into a temporary directory with an independent bundle identifier. This opens short-lived
test windows in a debug build. Use a logged-in desktop. The page server binds to loopback,
and the check creates a disposable vault. The installed app and existing profiles are left
alone. A failing check prints the fixture path for inspection.

```sh
out=$(mktemp -d)
CONFIG=debug SANDBOX=0 BUNDLE_ID=io.lumenbrowser.Lumen.TabCheck APP_DIR="$out" scripts/build-app.sh
check() { python3 scripts/check_tab_restore.py "$out/Lumen.app" "$@"; }
check --count 1
check --count 10 --selected 4
check --count 30 --selected 8 --case switch
check --count 30 --selected 8 --case focus
check --count 30 --selected 8 --case focus-pair
check --count 20 --selected 5 --case close
check --count 135 --selected 123 --case early
for mode in same-page-close loading-close short-close submitted-close window-close; do
  check --count 7 --selected 6 --case "$mode"
done
check --count 30 --selected 12 --case early
check --count 30 --selected 8 --case interrupt
check --plain --count 30 --selected 8 --case interrupt
check --count 100 --selected 51 --case interrupt
check --plain --count 100 --selected 51 --case interrupt
for mode in early close; do
    check --count 100 --selected 51 --case "$mode"
    check --plain --count 100 --selected 51 --case "$mode"
done
for mode in checkpoint checkpoint-slow checkpoint-idle checkpoint-close checkpoint-pair; do
    check --count 30 --selected 8 --case "$mode"
    check --plain --count 30 --selected 8 --case "$mode"
done
check --count 100 --selected 51 --case checkpoint
check --plain --count 100 --selected 51 --case checkpoint
check --count 10 --selected 9 --case duplicates
check --count 5 --selected 2 --case multiple
check --count 30 --case slow
check --count 10 --selected 4 --case unavailable
check --count 100 --selected 51
check --plain --count 20 --selected 4 --case switch
check --plain --count 30 --selected 8 --case focus
check --plain --count 30 --selected 8 --case focus-pair
check --plain --count 30 --selected 12 --case early
check --plain --count 10 --selected 4 --case unavailable
check --plain --count 20 --selected 5 --case close
check --plain --count 5 --selected 2 --case multiple
check --plain --count 100 --selected 51
check --plain --count 1
check --plain --count 10 --selected 4
check --plain --count 10 --selected 9 --case duplicates
check --plain --count 30 --case slow
for mode in off ephemeral no-history; do
    check --case "$mode"
    check --plain --case "$mode"
done
```

Add `--plain` to exercise the Lumen window. Each check samples the first visible strip and the
selection while pages open, then stops the profile and compares the stored windows, addresses
and selections. The early-stop case opens the profile again and waits for the saved layout.
The interrupt case selects a different tab and deliberately ends only the disposable
profile child while some addresses are still pending. It waits for the parent to finish sealing and report the
unexpected exit, reads the last saved layout from disk and launches the profile again.
This checks recovery of a previously saved strip. Changes since the last save may be
lost on an unexpected exit. A power failure or a crash of the parent is outside this test.

The checkpoint cases wait until the parent independently reads the expected new
layout from disk, then interrupt the child and require that exact layout on reopen.
They cover selection while pages are queued, switching before the first response
headers arrive (the local server delays them by four seconds), selection after loading, closing a tab
and changing the front window. The interrupt case above deliberately skips the
wait and accepts either the last complete saved selection or the newer one. A loopback
marker separates requests before and after relaunch, including when the first process
exits before its request reaches the server.

Run `swift test --filter OpenTabsAutosaveTests` for batching, retries and shutdown
ordering. On macOS, `LUMEN_TEST_DISK_IMAGE=1 swift test --filter RestoreVolumeTests`
also fills a disposable HFS+ volume, verifies the previous strip is readable after
a failed write, frees space and checks automatic recovery without another edit.

The unavailable case disconnects page zero, so select a different page. The switch case picks
the last tab while the queue runs. The close case accepts Safari's choice of the adjacent tab
and verifies that the chosen item persists and the removed one stays gone.
The last three cases seed a previous strip, require that only the distinct start page reaches
the server, and check that no tabs remain stored after stopping.

The focus cases explicitly select the last tab, activate a test window and type three
characters into its address field without submitting. In the pair case the fixture then
edits the other window, stops the profile and verifies the front window again on reopen.
The observer checks the key window, editor, exact text and caret while the addresses
arrive and for another half second. Polls never restore focus. `input_ms` is the time
by which that edit succeeded, including test dispatch. It is an upper bound on when
typing first became possible. Polls can miss transient changes. No global keys are sent.

The debug fixture records the earliest visible state it observes for each restored
window. It listens for occlusion, key and update notifications inside the profile
before opening any window. It also samples immediately after showing each restored
strip, since a rapid stop can precede the first notification. `first_appkit_layouts` lists pairs of tab count
and zero-based selection. The check compares the entire set of windows with the saved
layout, independent of window order. It records only counts and indices. A matching
sample does not establish keyboard focus, exact drawing time or absence of a short flash.

Timings start immediately before the manager launches the profile. In `launch_ms`,
`open` begins window creation. In Safari, `assemble` and `assembled` bracket the menu
actions, `resumed` marks the first scheduled continuation, `settling` indicates the
compatibility wait and `select` starts the final selection. The in-process `visible`
mark is distinct from the later parent poll `visible_ms`. Visibility means the first
sample with a visible, unminimized window and nonzero opacity. Front title means the fixture's expected
address and document title were observed together. The address count can be complete before
all content loads. Samples cannot exclude a transient frame between observations. Inspect
the visible transition and focus on each supported Safari version before release.
The last sample reports peak resident memory and cumulative CPU time for the profile process
up to that point. Separate WebKit processes and the manager are outside these figures.

## Compare startup and memory on one Mac

Run one test window at a time. A second focus test can take keyboard focus away
from the first. Use the same debug bundle and alternate the order across runs.
These switches are for the local check only.

```sh
check --count 100 --selected 51 --native-previews
check --count 100 --selected 51 --expect-skip
check --count 100 --selected 51 --case focus --native-previews
check --count 100 --selected 51 --case focus --expect-skip
check --count 30 --selected 12 --case slow-front
check --count 100 --selected 51 --case memory
check --count 100 --selected 51 --case memory --plain
```

`--native-previews` keeps Safari's ordinary previews for comparison. On a compatible
build `--expect-skip` requires an observed skipped preview. Whenever the check
installs the temporary implementation it verifies that the original was restored
by the first observed visible layout. On other Safari versions also run the ordinary
check without either flag. Inspect previews in Tab Overview after a page has loaded.

`slow-front` holds the response headers of the selected page for five seconds by default.
The startup matrix passes `--front-delay 12` to exceed the maximum eight-second
foreground budget even on a busy runner. A five-second response can legitimately
arrive before that budget expires.
It requires the selected page to reach the local server first, the background
queue to open on its deadline, and another request to arrive before the response.
The ordinary timing check also reports whether a committed page or the deadline
opened the queue. The interval includes the delay until the next queue poll.

`memory` samples physical footprint from the first visible observation through
three more seconds after addresses and the selected title arrive. It adds the
test manager, the profile and the distinct WebContent processes reported by that
window's existing views. The peak is the largest sampled sum. It excludes GPU,
network services and other helpers. Early samples can have views without an assigned
process. The output includes coverage, and the last sample must account for every
view. Three seconds after stop it counts still-readable processes with matching
start times. A process that becomes unreadable cannot be distinguished from an exit
by this counter. Keep these runs separate from timing runs. The profile-only RSS
counter and physical footprint measure different things.

## Visual acceptance before release

Use disposable profiles with harmless test pages. Record only the test window if recording is
available. Inspect the opening transition at normal speed and frame by frame. Repeat on each
supported Safari version and in the Lumen window.

1. Leave 30 tabs open, select a middle tab, stop and reopen the profile. Repeat with 100.
   The first visible strip should have the saved order and selection. Look for a flash of the
   start page, a growing strip, or a selection moving between items. Record time to first input
   separately from time to the first title.
2. While pages are starting, choose another tab and type in its address field. Switch to a
   second window. Later loads must leave the selection, text, and keyboard focus alone.
3. Close one tab and stop the profile before all titles arrive. Reopen and check both windows,
   including duplicate addresses. The closed item must stay gone.
4. Repeat with one slow page, one unavailable page and a network interruption. A delay in a
   page must not keep the entire window hidden. Check the saved addresses again after recovery.
5. On a Safari version that uses the sequential fallback, record the version and actual
   behavior separately. Check that a partial restore preserves the last complete saved list.
6. For memory measurements include the manager, profile and WebKit processes. Compare idle,
   launch peak and the period after stopping. Keep the machine, pages and build type constant.
7. In Safari, open Tab Overview after the pages load. Check that several different pages
   show their own previews, including the first and last. Navigate one of them and check that
   the preview can change. Repeat after closing during startup and reopening.
8. While pages are arriving, minimize the window or switch to another app. Check that a
   background load cannot bring the window forward. Return to the address field and start
   composing text with an input method. Check that the candidate selection and caret survive.

Record the OS and Safari builds, available memory, interface, number of tabs and windows,
and whether fallback was used. For each run note the first visible selection, time until input,
any unexpected focus changes and any missing tabs after reopening. Leave unobserved cases open.

## Manager interruption during packing

Run these cases with the same isolated debug bundle as above. Add `--plain` for
the Lumen window. They open a real fixture profile and serve local pages only.

```sh
python3 scripts/check_tab_restore.py "$APP" --case seal-live --count 30 --selected 12
python3 scripts/check_tab_restore.py "$APP" --case seal-write --count 100 --selected 51
python3 scripts/check_tab_restore.py "$APP" --case seal-cleanup --count 30 --selected 12
```

The first manager exits without unwinding. In the packing cases the profile child has already stopped.
The script requires that exact exit and starts a fresh manager against the same
disposable vault. It checks the saved strip, recovery at unlock, the first visible
selection, request order and restored fixture files.

* `seal-live` changes the selection, waits for the checkpoint and exits the manager
  with the window still open. The next manager reports whether the old child was
  still running and held the home at unlock. It waits for normal recovery, checks
  the archive and reopens on the new selection. Check the overlap flags before
  treating a run as evidence for concurrent shutdown and recovery.
* `seal-write` interrupts an actual temporary Safari archive between 8 and 64 MiB.
  The old archive must still open. The next unlock seals the newer working files.
  The check compares the entire restored 64 MiB payload. An incomplete encrypted
  temporary file may remain after recovery. The fixture removes its own vault at
  the end. There is no general sweep of arbitrary temporary files in user vaults.
* `seal-cleanup` prevents deletion of one test file, releases it and leaves a
  partial home with its marker. On reopening, the check tries a missing archive,
  a truncated one and one with the wrong root. Each must block cleanup, launch
  and restore point creation. It also checks an unknown marker, retry with the
  original archive, and a marker left without a home. It simulates the state
  after partial deletion. It does not cut power during a filesystem operation.

The independent disk-space check uses small, disposable mounted volumes on macOS.
Run `LUMEN_TEST_DISK_IMAGE=1 swift test --filter RestoreVolumeTests` to cover a
failed seal and export, preservation of previous files, retry and import.

## Reproducing an upgrade

Use a local unsandboxed debug app in a logged-in macOS session. The test opens
five different loopback pages, selects the third, stops the profile through its
manager, exits and unlocks the same vault in a second process. It verifies the
encrypted layout before opening, every request, the first visible selection
and order, and the saved layout after the next stop.

```sh
python3 scripts/check_tab_restore.py build/debug/Lumen.app --case upgrade --count 5 --selected 2 --legacy-date
```

For a cross-build check, copy only the current debug-only
`Sources/PrivacyBrowser/App/TabRestoreCheck.swift` into a disposable 0.1.48
source tree, build that debug app and pass its path with `--previous-app`.
Omit `--legacy-date` for an explicit enabled choice. The date case deliberately
supplies a cutoff later than the profile creation time. It reproduces a stored
policy, without assuming an updater changed the preference on a particular Mac.
The old reader showed one tab despite five saved pages. The migrated reader
opened all five on macOS 27.2.1. A support ZIP from 0.1.48 showing only the
global switch cannot establish whether the cutoff applied on that installation.

#### A submitted address can disappear before the first save

In a controlled macOS 27.0 run Safari deferred Return while computing suggestions.
Four milliseconds later its own Favorites page committed and Safari cancelled the
deferred action. The loopback server received four of five addresses. In another
run an immediate switch produced a second request for the selected page and none
for the submitted page. Increasing the lifetime of a saved address would leave
the live tab empty.

For an exact HTTP or HTTPS address on a fresh Favorites tab, the field command
now submits through that Safari tab's loader before selection can change. The
profile checks the original tab, its web view and store, and whether a completion
is selected. Searches, edited selections, marked text, modified Return, existing
web pages, credentials and unfamiliar completion APIs retain Safari's handling.
No timer issues a second background request. The support timeline records
`newTabAddress` without the address. This records dispatch only.

Run both variants with the current debug app in a logged-in session.

```sh
python3 scripts/check_tab_restore.py build/debug/Lumen.app --case upgrade --legacy-date --count 5 --selected 2 --fast-switch
python3 scripts/check_tab_restore.py build/debug/Lumen.app --case upgrade --legacy-date --count 5 --selected 2 --deferred-return
```

Both send Return events and switch immediately in the same turn. The latter
holds WebKit's policy decision for the last Favorites page until after Return
and the switch. The fixture then lets Safari finish normally. It requires the
original tab dispatch, real WebKit commits matching the strip before and after
reopening, the selected position and exactly one HTTP request per address on
each side of the restart. The standard startup matrix includes both variants.
