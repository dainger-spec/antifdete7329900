# Interrupted profile cleanup and low disk space

A profile has two different archives. Its process normally saves the WebKit directories.
The manager saves the Safari home after the child exits. When the process stops unexpectedly,
the next unlock or launch may find working files. A successful archive write alone does not
mean that those unencrypted files have been removed.

## Which copy is current

- With no marker, the working files can contain newer changes. A failed archive write leaves
  them intact. Publication replaces the previous archive only after the temporary archive
  has been written and synchronized.
- An empty `webdata.forced` record commits a forced or offline seal. It remains readable
  for older profiles. A live stop writes a distinct **pending** record before calling
  WebKit. A second active stop refuses to rearchive a marked tree.
- On offline recovery of a pending removal, authenticate the archive to its end. Every
  remaining path must be present with the same type and each regular file must have the
  same size and bytes. Missing entries are expected when removal stopped part-way.
  Compare in chunks without extracting another copy. Check the directory stamp before
  and after the comparison and rediscover the roots before cleanup. An extra entry,
  symbolic link, difference, unreadable archive or failed comparison prevents cleanup.
  This extra work runs only for interrupted pending removals. Normal launches do not
  compare entire trees. The path index takes memory proportional to the entry count.
- If WebKit explicitly refuses a store still in use, roll back the marker. Later writes to
  the working tree then participate in the next attempt. Only a busy store can reach forced
  cleanup at quit. A failed write or a permissions error must reach the caller.
- The public WebKit error does not distinguish every failure. The observed in-use response
  has domain `WKWebSiteDataStore`, code 1 and description `Data store is in use` or
  `Data store is in use (by network process)`. WebKit returns either before removal starts.
  For an unfamiliar response, compare the current directory stamp with the archive pass.
  An unchanged tree can safely retry. If no files remain, keep the pending marker.
  If the trees differ or cannot be compared, a separate nonempty record in the same marker
  stops automatic replacement in either direction. Preserve the entire vault and both
  working directories. Do not clear the record or delete the profile to dismiss the message.
  A launch that finds a real conflict offers to reopen the same profile from the
  authenticated archive. It can predate recent changes. Before committing the choice,
  verify and keep an encrypted `webdata-recovery-*.pbsa` backup of the remaining files
  with the same profile key. Check the shared library and the profile process's
  separate Safari home, including one already sealed. The original encrypted WebKit
  archive remains in place. Keep the committed recovery marker until the Safari
  home has also been sealed, so interrupted cleanup can resume on the next launch.
- A different nonempty record identifies directories created by a multi-root installation.
  That recovery still checks ownership before removing an interrupted installation.
- The Safari home has its own marker and cleanup path. A failed marker write now surfaces
  to the caller in both paths. Neither path may start deleting files after such a failure.

This ordering covers a process exit. It does not make macOS flush every directory entry on a
power cut. WebKit has no public synchronous close-and-flush operation. Changes that land
after the archive read and before a successful removal can still be lost. If writing the exceptional review record also fails,
the preceding pending record still requires the comparison on recovery. Files that
only disappeared cannot be distinguished from an interrupted removal. The comparison
assumes an offline store and cannot make a concurrent external writer safe. A profile
with an outstanding record should finish recovery before switching back to an older app.

## Full volume

POSIX no-space and quota failures, Foundation out-of-space errors and the archive rename's
recorded errno are recognized by `StorageSpace`. Temporary archive creation preserves the
original errno. Lumen tells the person to free space, lock and unlock. Lock closes running
profiles. On unlock the manager retries the remaining working directories. Treat a repeated
failure as unresolved. The earlier archive may predate the last changes.

## Local checks on a logged-in Mac

Use a separate debug bundle. The script creates only synthetic profiles. It exits one of its
own processes deliberately. The full-volume cases mount a temporary 112 MiB HFS+ image.
They bound the filler by the size of the volume. A failed check leaves its temporary path in
the output for diagnosis. Verify that the image is detached before cleaning that fixture.

```sh
out=$(mktemp -d)
CONFIG=debug SANDBOX=0 BUNDLE_ID=io.lumenbrowser.Lumen.SealCheck APP_DIR="$out" scripts/build-app.sh
python3 scripts/check_profile_seal.py "$out/Lumen.app" --lang ru
python3 scripts/check_profile_seal.py "$out/Lumen.app" --lang en
LUMEN_TEST_DISK_IMAGE=1 swift test --filter 'StorageSpaceTests|RestoreVolumeTests'
```

Use `--case` to run a single scenario.

- `interrupt` exits only while the actual WebKit request is outstanding and some of
  2,048 files have disappeared. An extra test root remains outside WebKit's own sweep.
  A new process tries an active stop and a truncated archive, then checks offline recovery,
  byte-identical archive contents and every restored file.
- `busy` holds a real view, observes refusal, changes a file, exercises forced quit, reads
  back the newer bytes and checks normal removal once the view is released.
- `uncertain` supplies an unfamiliar error directly to the handler, first with an unchanged
  tree and then with different bytes. Both copies must survive retries and launch attempts.
  This error is simulated.
- `marker-failure` adds a real permission failure when replacing the pending record
  after the simulated WebKit error. A changed file of the same length must survive
  active retry, offline recovery and a launch attempt along with the original archive.
- `full` checks both archives, verifies the two recovery messages and compares the original
  archives and working files byte for byte. After freeing space it checks the restored bytes.
- `stop-full` launches a profile process from the manager, adds a 12 MiB test file to the
  Safari home, leaves 4 MiB available and asks the app model to stop the profile. It reads the
  actual alert attached to the main window. It frees space, locks, unlocks and opens the profile
  again. The full file must be present and the next stop must succeed.
