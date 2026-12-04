# Architecture

## Engine choice

The browser is built on **WKWebView (system WebKit)**, not Chromium or Electron:

- macOS 14 added the two APIs a multi-profile browser needs: persistent, separately
  identified data stores (`WKWebsiteDataStore(forIdentifier:)`) and per-store proxies
  (`WKWebsiteDataStore.proxyConfigurations`).
- Electron is Chromium-based, so "Electron + WKWebView" isn't a real combination.
  Embedding Chromium (CEF) would give finer engine control, such as Chromium's
  `--force-webrtc-ip-handling-policy` flag, at the cost of shipping and patching a second
  engine. Where WebKit's public API falls short, this project documents the gap and uses
  the closest viable workaround instead of using private API.

No private WebKit API is used. Places where private API would help (custom data store
directories, disabling WebRTC at engine level) are noted in comments and in
[ISOLATION_AND_LIMITATIONS.md](ISOLATION_AND_LIMITATIONS.md).

## Components

```
┌──────────────────────────────── PrivacyBrowser (macOS app) ────────────────────────────────┐
│  main.swift ── app, --self-test (headless WebKit checks), --capture-sites, migration modes  │
│  Localization (ru default, en fallback) · Theme (dark chrome; web content follows system)   │
│  BehaviorSets ── device-generation → injected-script bundle (extension point)               │
│  SwiftUI: Setup / Unlock / ProfileList / ProfileEditor / Passwords / SyncSettings / Library │
│        │                                                                                   │
│  AppModel ── lock state, vault, DeviceSettings (sync target), errors                       │
│        ├── ProxyListModel ── proxies.bin, checks (ProxyChecker: ProxyProbe → ProxyGeoLookup)│
│        ├── AutomationServer ── 127.0.0.1 API, off by default → AutomationHandler → manager │
│        │                                                                                   │
│  ProfileManager ── launch / stop / delete / crash recovery                                 │
│        ├── NetworkGuard ── the guard: activation, filter configuration, XPC holds, check  │
│        ├── WebRTCRelays ── a TURN relay on 127.0.0.1 per profile, out through its proxy    │
│        ├── WebDataStoreVault ── seal/unseal WebKit dirs (WebKitDataLayout + archive)       │
│        └── BrowserSession (one per running profile)                                        │
│              ├── WKWebsiteDataStore (identifier's dirs, a browser's quota) + proxies       │
│              ├── WKUserContentController + PrivacyScripts (TZ / geo / WebRTC)              │
│              ├── ProfileLibrary ── HistoryStore + BookmarkStore (observable, debounced)    │
│              ├── LibraryWindowController ── bookmarks & history UI                         │
│              └── BrowserWindowController × n                                               │
│                    ├── TabStripView, BrowserChrome (profile chip, start page)              │
│                    └── BrowserTab × n ── WKWebView + navigation/UI/download delegates      │
└────────────────────────────────────────────────────────────────────────────────────────────┘
┌──────────────────────────────── BrowserCore (platform-independent) ────────────────────────┐
│  MasterVault / UnlockedVault ── Argon2id, key hierarchy; DeviceSettings (settings.bin)     │
│  ProfileRepository ── encrypted index + per-profile config, store factories                │
│  ProxyList / ProxyListImport ── proxy list, pasted-list reader, round-robin assignment     │
│  ProxyProbe / ProbeSocket ── a proxy checked step by step (POSIX sockets, only to it)      │
│  ProfileGrant ── a profile's process opens the vault for its one profile                   │
│  AutomationHTTP / AutomationGate / AutomationRoute ── the local API's wire, gate, routes   │
│  PasswordVault / HistoryStore / BookmarkStore ── per-profile encrypted documents           │
│  EncryptedChunkStream / EncryptedDirectoryArchive / WebKitDataLayout ── WebKit data seal   │
│  SyncCodec / SyncEngine ── encrypted sync client with per-record merges                    │
│  VaultRestore ── a vault brought back from where it syncs: staged, read-only, resumable    │
│  SyncTransport ── backend contract                                                         │
│     ├── LocalDirectorySyncTransport  (local-only)                                          │
│     └── HTTPSyncTransport            (own server, or the Lumen account: AccountSync)       │
└────────────────────────────────────────────────────────────────────────────────────────────┘
┌──────────── NetworkGuardExtension (system extension, NE=1 builds; docs/TUNNEL.md) ─────────┐
│  GuardFilterProvider ── content filter: a held profile's flows to its proxy and loopback   │
│        only, anything else dropped; every other flow let through unread                    │
│  GuardService ── Mach service (XPC) for Lumen of its own team: hold, release, report       │
│  NetworkGuardCore (platform-independent) ── GuardPolicy, DNS questions, GuardLedger, proof │
└────────────────────────────────────────────────────────────────────────────────────────────┘
┌──────────── The relay (in the manager process; docs/TUNNEL.md) ────────────────────────────┐
│  TunnelTransport (macOS) ── TURNUDPHost on 127.0.0.1, SOCKS5UDPRelay, ProxyUDPCheck        │
│  TunnelCore (platform-independent) ── STUN/TURN codec, TURNServer, SOCKS5 framing          │
└────────────────────────────────────────────────────────────────────────────────────────────┘
```

`BrowserCore` has no dependency on AppKit or WebKit. It builds on Linux with
swift-crypto, which lets CI run the crypto and storage tests without a Mac. `TunnelCore`, the
relay's protocol code, and `NetworkGuardCore`, the guard's rules, build there as well.

## Key hierarchy

```
master password
   │ Argon2id (RFC 9106): 64 MiB, 3 passes, 4 lanes, 16-byte random salt
   │ (vaults from before it: PBKDF2-HMAC-SHA256, 600 000 iterations, until their next unlock)
   ▼
KEK (key-encryption key, never stored)
   │ AES-256-GCM unwrap  (vault.json: wrappedMasterKey, AAD "vault-master-key:v1:<vaultID>")
   ▼
VMK (vault master key, random 256-bit)
   ├─ HKDF "profile-index"     → encrypts index.bin           (profile names, wrapped profile keys)
   ├─ HKDF "profile-key-wrap"  → wraps each profile key        (AAD "profile-key:v1:<uuid>")
   ├─ HKDF "sync-envelope"     → encrypts sync envelopes + sync-state.bin
   ├─ HKDF "sync-object-id"    → HMAC key for opaque sync object IDs
   ├─ HKDF "device-settings"   → settings.bin (sync target, token, last status; never synced)
   └─ HKDF "proxy-list"        → proxies.bin  (proxy list: settings, credentials, labels, last checks;
                                               AAD "proxy-list:v1:<vaultID>"; never synced)

profile key (random 256-bit per profile, stored only wrapped)
   ├─ directly                 → config.bin                    (AAD "profile-config:v1:<uuid>")
   ├─ HKDF "passwords"         → passwords.bin                 (AAD "passwords:v1:<uuid>")
   ├─ HKDF "history"           → history.bin                   (AAD "history:v1:<uuid>")
   ├─ HKDF "bookmarks"         → bookmarks.bin                 (AAD "bookmarks:v1:<uuid>")
   ├─ HKDF "cookie-import"     → cookies-import.bin            (AAD "cookie-import:v1:<uuid>")
   ├─ HKDF "cookies"           → cookies.bin                   (AAD "cookies:v1:<uuid>")
   ├─ HKDF "cookie-baseline"   → cookies-baseline.bin          (AAD "cookie-baseline:v1:<uuid>")
   ├─ HKDF "cookie-snapshots"  → cookie-snapshots.bin          (AAD "cookie-snapshots:v1:<uuid>")
   ├─ HKDF "warm-up"           → warmup.bin                    (AAD "warm-up:v1:<uuid>")
   ├─ HKDF "warm-up-schedule"  → warmup-schedule.bin           (AAD "warm-up-schedule:v1:<uuid>")
   ├─ HKDF "warm-up-last"      → warmup-last.bin               (AAD "warm-up-last:v1:<uuid>")
   ├─ HKDF "warm-up-history"   → warmup-history.bin            (AAD "warm-up-history:v1:<uuid>")
   ├─ HKDF "journal"           → journal.bin                   (AAD "journal:v1:<uuid>")
   ├─ HKDF "restore-work"      → restore-points/.lumen-applying/plan.bin (AAD "restore-work:v1:<uuid>")
   ├─ HKDF "restore-point"     → restore-points/<p>/point.bin  (AAD "restore-point:v1:<uuid>:<p>")
   └─ HKDF "webdata-archive", salt = random per archive → webdata.pbsa chunk key
```

All HKDF derivations use the vault ID (or profile ID) as salt. Every ciphertext's AAD
names its purpose and owner, so moving a ciphertext into another file or profile makes
decryption fail.

A profile's own process (`ProfileProcess`) is never given the VMK: the manager hands it a
`ProfileGrant` — that profile's key and its index entry — on its standard input, and the vault it
opens with it derives none of the VMK's keys above (`CoreError.notGranted`). It reads and writes
the profile's own files; the index stays the manager's (a settings change in the child is sent
back as `ProfileEvent.configurationSaved` for the manager to record).

A new device unlocks with the master password because `vault.json` (salt, KDF parameters and
wrapped VMK) is synced in plaintext.

### Unlocking with Touch ID: what is kept, and when the password is still asked

Off unless the person turns it on (**Settings → Security → Unlock with Touch ID**), with the master
password typed once more. It is offered only where it can work: a Mac with Touch ID, and a build
whose signature carries the application identifier, to which this Mac's data-protection keychain
opens (`TouchIDUnlock.isOfferedHere`; a build made with the provisioning profile — `NE=1` or `CAM=1`
in `scripts/build-app.sh`). Everywhere else the setting and the lock screen's button are absent.

```
Touch ID (the system's question: "Lumen is trying to unlock the vault")
   │ releases, to this app only, on this Mac only
   ▼
K (random 256-bit) ── a generic-password item of the data-protection keychain: service
   │                  io.lumenbrowser.Lumen.touch-id-unlock, account = the vault's id;
   │                  access control biometryCurrentSet, WhenUnlockedThisDeviceOnly, not synchronizable
   │ AES-256-GCM unwrap (unlock-touchid.json beside vault.json: wrappedMasterKey; AAD
   │ "touch-id-unlock:v1:<vaultID>:<passwordRevision>:<passwordTypedAt>:<bootTime>:<fingerprints>")
   ▼
VMK ── the same key the master password unwraps; everything below it is as above
```

**What changes in "the keys live only in memory".** Without this setting the VMK exists only in
memory, between an unlock and a Lock, and on disk only wrapped under the master password. With it
on, the VMK is also on this Mac's disk wrapped under K, and K is in this Mac's keychain behind its
Touch ID: whoever can pass Touch ID on this Mac, signed in to this account, with this copy of the
app, opens the vault without the master password — within the limits below. Never kept: the master
password itself, the VMK in the clear, anything on another device or in a backup (the item is
this-device-only and never synced; the record is useless without it). Lock still forgets every key
in memory, K included: it is read from the keychain for one unlock and its bytes are cleared.

**The master password still rules** (`BiometricUnlock.decide`, tested without a Mac):
- asked at the first unlock after this Mac restarts (`kern.boottime` is not the one the record
  names, within 15 s for the clock's corrections), and after 14 days without typing it
  (`passwordEveryDays`) — the record is rewritten, with a new K, at every unlock with the password;
- asked when Touch ID does not recognise the finger or does not answer; cancelled, the question
  goes away and the password's field is where it was;
- asked for everything that asks for it by itself: changing it, showing saved passwords
  (`verifyMasterPassword`), turning this setting on. None of them accepts Touch ID.

**What ends it** (what is kept is removed, and it is turned on again in Settings): turning it off;
changing the master password (the record names the header's `passwordRevision`, and one made before
a change does not open the vault even with its key); a fingerprint added or removed (the keychain
drops a `biometryCurrentSet` item, and the record names the system's hash of the enrolled set);
"Forgot password…" (the vault set aside); a record that is another vault's.

The dates in the record are in the clear, so that the rule is asked before Touch ID is; they are
bound into the seal, so a record edited by hand — a later date, another start — does not open.

**A profile's process cannot read K**: it is started from `LumenProfile`, signed without any
entitlement that opens a keychain, and locks itself out of securityd before Safari's code loads
(docs/IDENTITY.md, "The keychain"). The self-test keeps an item under this service and asks a
profile's process for it, on a build that can keep one; elsewhere that check is skipped, by name.

### Changing the master password: what it does, and what it does not

**What it does.** The VMK is wrapped anew under a key derived from the new password, and written
to `vault.json`; nothing else changes. The data and every key below the VMK stay as they are. The
header counts the change (`passwordRevision`), and goes to the sync location right after the change
(or at the next sync, when the location is out of reach): a new device then sets up with the new
password and not with the old one. The sync location keeps the header with the most changes; a
device whose header has fewer never puts it back (`SyncEngine.publishVaultHeader`), and says so in
its sync status. Unlocking with Touch ID, where it was on, is turned off by the change: what it kept
is removed, and it is turned on again with the new password.

**What it does not.**
- A copy of `vault.json` made before the change — in a backup, in Time Machine, on another disk —
  together with the old password still opens the vault: all of it, the data written after the
  change included. The old password unwraps the same VMK, and the VMK opens everything.
- A Mac that already syncs keeps its own `vault.json`: it still opens with the old password until
  the password is changed on it too.
- Data the sync location holds is under the same keys as before.

So if an old copy of `vault.json` (or of the whole vault) may be in someone else's hands together
with the old password — or the old password may have become known to someone who has such a copy —
changing the password is not enough. Today the only protection is to move the profiles to a new
vault: export each profile, create a new vault, import them (an import encrypts everything under
the new vault's keys and a new key per profile), then delete the old vault and its copies, and its
data on the sync location. Changing every key with the password is a project of its own: resumable
after an interruption, the old data kept until the new is written and checked, proven by a test that
stops the process at any point (until then it is not built).

## On-disk layout

All paths are relative to the app's Library directory: `~/Library` for the unsandboxed
build, `~/Library/Containers/<bundle-id>/Data/Library` for the sandboxed (default) build.

```
Application Support/PrivacyBrowser/      (0700)
  vault.json                      plaintext: format, vaultID, KDF params, wrapped VMK
  index.bin                       AES-GCM(index key, ProfileIndex JSON)
  profiles/<uuid>/key.bin         AES-GCM(index key, ProfileKeyCopy JSON): the profile's wrapped key, name and creation date,
                                  as the index has them; what a lost index is put together from
  settings.bin                    AES-GCM(device-settings key, DeviceSettings JSON)   [after configuring sync]
  settings.bin.unreadable         a settings.bin that could not be read, moved aside at the next change of settings, never written over
  proxies.bin                     AES-GCM(proxy-list key, ProxyList JSON)             [after the first proxy is added; this Mac only]
  sync-state.bin                  AES-GCM(sync key, per-object revision + hash, and the place they are of) [only after sync]
  restore-staging/<vault id>/     a vault being brought back from its sync location (VaultRestore): the same layout as this
                                  folder's, built here and moved into place — vault.json last, by the renames move.json lists —
                                  once all of it has come  [only while "I already have a vault" is under way or was left unfinished]
  profiles/<uuid>/
    config.bin                    AES-GCM(profile key, ProfileConfiguration JSON) — also the person's own tags,
                                  notes and glyph (written only when set; the Profiles list reads them into
                                  ProfileDetails at each refresh)
    passwords.bin                 AES-GCM(password key, PasswordDocument JSON, format 2: the logins — origin, user name, password,
                                  note, dates, each with its version, the versions before it and the Mac that made it — the
                                  versions kept after a conflict, and the deletions; sync merges it login by login. Format 1,
                                  still read, was the logins alone, an array)
    cookies-import.bin            AES-GCM(cookie-import key, [ImportedCookie] JSON)   [only while imported cookies wait for the next launch]
    cookies.bin                   AES-GCM(cookies key, CookieJarDocument JSON)        [persistent cookies, synced; with cookie sync on]
    cookies-baseline.bin          AES-GCM(cookie-baseline key, CookieBaseline JSON)   [this Mac only: the store at the last record or apply]
    cookie-snapshots.bin          AES-GCM(cookie-snapshots key, CookieSnapshots JSON) [this Mac only, not synced or exported: the last 3
                                                                                       snapshots of the persistent cookies (docs/COOKIE_RECOVERY.md)]
    cookies-running               empty; there while a run of the profile has its cookie store open, left by a run that did not stop cleanly
    warmup.bin                    AES-GCM(warm-up key, WarmUpPlan JSON)               [this Mac only: the last warm-up plan]
    warmup-schedule.bin           AES-GCM(warm-up-schedule key, WarmUpSchedule JSON)  [this Mac only, not exported: every N hours, last run]
    warmup-last.bin               AES-GCM(warm-up-last key, WarmUpRecord JSON)        [this Mac only, not exported: how the last run went]
    warmup-history.bin            AES-GCM(warm-up-history key, WarmUpHistory JSON)    [this Mac only, not exported: the last 50 runs with their sites]
    journal.bin                   AES-GCM(journal key, ProfileJournal JSON)           [this Mac only, not exported: what happened to the profile]
    restore-points/<p>/           copies of webdata.pbsa, safarihome.pbsa, history.bin, cookies.bin, cookies-baseline.bin,
                                  tabs.bin, session-cookies.bin, cookie-snapshots.bin, cookies-running as they were (still encrypted), and point.bin AES-GCM(restore-point key,
                                  RestorePoint JSON)                                   [this Mac only, not exported]
    restore-points/.lumen-*/      temporary local restore work (see ISOLATION_AND_LIMITATIONS.md, Restore points)
    tabs.bin                      AES-GCM(open-tabs key, OpenTabs JSON)               [this Mac only, not synced or exported: http(s) tabs
                                                                                       left open, with Settings → Startup → restore tabs]
    <file>.unreadable             a file that could not be read (damaged, cut short, another key's), moved aside instead of being
                                  written over or deleted (then -2, …): by a save or a removal of any encrypted document, by a
                                  sync that took the server's copy in its place, by the key copy written again. Nothing
                                  unreadable is ever deleted (docs/DESTRUCTIVE_PATHS.md). Settings that cannot be read never
                                  start the profile and are never saved over (R1)
    config.bin.conflict(-2, -3 …) each version of the settings a sync did not keep as them — the other side of a conflict, or
                                  this Mac's older settings put back from a backup (R2) — a file of its own, never written over,
                                  removed only by the person, in the editor (R4). config-versions.bin: AES-GCM(versions key,
                                  where each is from and when it was kept). Earlier versions kept one config.bin.conflict
    config.bin.conflict           (legacy, as before:) the other device's version after a sync conflict (encrypted as the file; passwords.bin.conflict
                                  only from before passwords.bin format 2, taken into passwords.bin as kept versions when the
                                  vault opens, then removed: a password conflict now keeps both versions in the file)
    history.bin                   AES-GCM(history key, HistoryDocument JSON)          [not for ephemeral profiles]
    bookmarks.bin                 AES-GCM(bookmarks key, BookmarkDocument JSON)
    webdata.pbsa                  streaming encrypted archive of WebKit's data dirs

WebKit/<bundle-id>/WebsiteDataStore/<uuid>/   unsandboxed  ┐ WebKit-owned plaintext; exists only
WebKit/WebsiteDataStore/<uuid>/               sandboxed    ┘ while the profile runs (observed layout)
```

Every file is written with mode 0600 through a temp file and `rename(2)`, so a crash
never leaves a half-written ciphertext.

What a version does with a file a newer version wrote — refuses to read it, never writes over or
deletes it — and which format each file carries: docs/UPDATES.md §4 (`DocumentFormat`).

### No vault yet: one is made, or one is brought back

With no `vault.json` the app is at its first launch (`AppModel.Phase.setup`): the sign-in and this
Mac's connection first, where the build has an account server, then the master password's screen.
That screen makes a new vault (`MasterVault.create`: a new vault ID, a new key) — or, by **I already
have a vault**, brings back one a Mac synced to the Lumen account, a folder or a server of one's
own, with that vault's own master password (`RestoreFlow`, `RestoreModel`, `VaultRestore`;
docs/SYNC_FORMAT.md, *A Mac without a vault*). The brought vault is built in `restore-staging/`,
moved into place whole, and opened as an unlock opens one (`AppModel.adoptRestoredVault`), with the
place it came from as this Mac's sync target. When a move was interrupted, startup enters
`recovering` and runs `VaultRestore.recoverInterruptedMove` off the main thread.
Setup and unlock wait for recovery. If it fails the person can retry or reveal the folder. After
"Forgot password…" moved a vault aside, the same screen is shown, with the same two ways.

The commit point for startup recovery is the completed replacement of the
move journal in staging. Before that point, an interrupted download or a
prepared journal still requires the person to resume. Afterwards, startup can
finish the move offline. The vault header moves last. Individual renames can
leave a prefix of the files at their destination until recovery completes.

`InterruptedSaveTests` exits a child on each side of the configuration and
journal writes during a folder restore. `VaultRestoreTests` also covers a
truncated folder object and an incomplete sync envelope. Neither can finish
the download in these checks. Once the original bytes are back, an explicit
resume succeeds. For new transfers, `RestoreIntegrity` reads back the staged copy and records
a local SHA-256 digest. The installer compares it before committing, and startup repeats
the comparison across both directories after interruption. Tests change bytes without
changing length, remove or add nested entries, interrupt a second download and cancel
before commit. Old journals retain their original structural checks. See SYNC_FORMAT.md
for the coverage and limits of this comparison.

### `index.bin` missing or unreadable

A profile's key is in `index.bin` (wrapped by the profile-key wrapping key) and, since the key
copies, in the profile's own folder too: `key.bin` holds it wrapped the same way, with the profile's
name and when it was made, sealed under the index key (AAD `"profile-key-copy:v1:<vaultID>:<id>"`).
It is written when the profile is made (before the index, so a create that stops in between leaves a
folder the next unlock takes in), when it is renamed, after a sync brings or changes profiles, and at
each unlock for every listed profile that has none (a vault from before the copies). At unlock, the
profiles whose folder holds a copy this vault opens and whom the index does not list are taken back
into it (`takeInProfilesFromKeyCopies`): an index that was missing is put together again from the
copies and written, an older index put back gets the profiles made since listed again — with their
names; when each was last used is not known (it comes back from the server's index at the next
sync, where there is one). A profile the index records as deleted is never taken in; a folder
without a copy this vault opens stays out of the list, kept, as before.

An index that is missing or cannot be read is not "no profiles". `ProfileRepository.IndexState`
tells the cases apart, and nothing deletes a profile folder on the strength of an index it did not
read:

| `index.bin` at unlock | `indexState` | Profile folders | `index.bin` | The Profiles window |
|---|---|---|---|---|
| read | `.read` | only those the index records as deleted (`deletedProfileIDs`) **and** marked `deleted-here` are swept — this Mac's deletion that stopped between the index and the folder. A deleted profile's folder without the mark (deleted on another device, or put back from a backup) is kept and shown for the person to bring back as a new profile or remove (R3, docs/DESTRUCTIVE_PATHS.md) | written as usual; the profiles it does not list whose key copy opens are taken back into it | profiles taken back from their folders: "put back into the list from their own folders — nothing was lost"; folders still neither listed nor recorded as deleted (no copy this vault opens): kept, and said, with how to get them back |
| none, and no profile folder | `.read` | — | a new vault's | — |
| none, with profile folders that hold key copies | `.read` once put together | all kept | put together from the copies and written; one put back while the vault is unlocked is still not written over | as for an older index put back: the profiles taken back are said |
| none, with profile folders without copies | `.missing` | all kept | not written over if one is put back while the vault is unlocked (a backup restored, as the window says to); a profile made meanwhile writes a new one | "Profile list not found — nothing was deleted", the folders' count, the vault's folder, and how to restore it: a backup's `index.bin`, or Sync Now |
| there, not readable (damaged, another vault's) | `.unreadable` | all kept | never written over; no new profile | "Profile list can't be read — nothing was deleted", and how: a backup's copy, or, with sync, the file renamed and Sync Now |
| a newer version's | — | — | unlock refuses (`newerFormat`), as before | — |

Sync (`SyncEngine.syncIndex`) never pushes an index that was not read: with `.missing` or
`.unreadable` it fetches the server's whatever its revision, merges, and pushes only the merge. (Before
this was fixed, an index that went missing read as empty, the next unlock swept every profile folder,
and a sync with the server unchanged since the last one pushed the empty index over the server's copy.)
An index put together from the key copies is a read one, and syncs as one: its entries carry revision
0, so the server's summaries (names, last use) win the merge. Tests: `ProfileIndexLossTests` (folders
without copies), `ProfileKeyCopyTests`.

### `webdata.pbsa` format

```
header  = "PBSA" | version u8 | chunkSize u32 | salt[32]
chunk*  = len u32 | ciphertext | tag[16]
key     = HKDF-SHA256(profileKey, salt, "webdata-archive")
nonce_i = 0x00000000 || u64(i)            AAD_i = header || u64(i) || final u8
```

The plaintext is a record stream (`kind | path | mode | [size | bytes]`). Files are
streamed in 1 MiB chunks, so memory use stays bounded. Readers reject truncation, data
after the final chunk, reordered chunks, unsafe paths (`..`, absolute, NUL) and symlinks.
Extraction goes to a staging directory, and nothing reaches its destination until the
whole archive has authenticated. The staging directory is hidden, beside its destination
(`.<name>.unseal-<UUID>`); a failed extraction removes it, a finished one moves it into place. One
that a crash or a kill left — part of a profile's plaintext — is removed at the app's launch and at
unlock (every profile's), and at a profile's launch (its own), and the count said in the log
(`AppEnvironment.removeUnsealLeftovers`, docs/DESTRUCTIVE_PATHS.md R8).

A WebKit store can span several directories. Before the first directory is moved into place,
Lumen tags the staged copies and records their labels and transaction ID in `webdata.forced`.
After the last move succeeds, Lumen clears the marker, removes the tags, then removes the
marker. If the process exits between moves, the next launch or recovery authenticates the
entire archive before discarding its tagged copies. The tag survives when the parent
process archives the helper's home and restores it elsewhere.
An unexpected directory at one of those destinations is preserved and stops recovery.

## Profile lifecycle

See [the profile editor](PROFILE_EDITOR.md) for draft handling, Create and Launch,
the handoff to the list and local checks for interrupted saves.

```
            ┌────────────── unlock (master password) ──────────────┐
            │ index decrypted → names visible; configs still sealed │
            └───────────────────────────┬───────────────────────────┘
                                        │ crash recovery: any WebKit dir named <uuid>
                                        │ of a non-running profile is sealed now
              launch                    ▼                     stop / last window closed / lock / quit
  ┌───────────────────────────────────────────┐      ┌──────────────────────────────────────────────┐
  │ unwrap profile key                        │      │ close windows, tear down web views           │
  │ decrypt config.bin, open PasswordVault    │      │ drop WKWebsiteDataStore reference            │
  │ unseal webdata.pbsa → WebKit dirs         │ ───▶ │ wait → archive+encrypt dirs → webdata.pbsa   │
  │ store of uuid, a browser's quota ratios   │      │ WKWebsiteDataStore.remove(forIdentifier:)    │
  │   .proxyConfigurations = [proxy]          │      │   (fails while in use → retry with backoff)  │
  │ user scripts (TZ / geo / WebRTC)          │      │ sweep leftovers, drop profile key            │
  │ window → start URL                        │      └──────────────────────────────────────────────┘
  └───────────────────────────────────────────┘
```

Ephemeral profiles skip the seal/unseal steps because `nonPersistent()` stores write
nothing to disk; their history is memory-only.

At launch the profile key also opens the password vault, the history and the bookmarks
(`ProfileLibrary`), and cookies imported while the profile was stopped (`cookies-import.bin`) go
into its cookie store before the first window opens (`CookieImporter` reads and checks export
files in BrowserCore; `CookieStoreImport` sets them, reads the store back to find refused ones,
and has the store write its cookies to disk). Stopping a profile also has its cookie store write
to disk before the data is sealed.

With cookie sync on (the profile's default), the store and the synced cookies (`cookies.bin`,
`CookieJarDocument`) meet at both ends of a run (`CookieStoreSync`, `ProfileManager`): at launch,
before the queued imports and the first window, the synced document — merged by sync with the
other devices' — is applied to the store, and the imported cookies are then recorded into it;
at stop, before the seal, what the run changed in the store since the launch (the local
`cookies-baseline.bin`) is recorded as changes of that time. Sync itself never touches a live
store: it runs only while no profile does. See SYNC_FORMAT.md § Cookies.

Before both, cookie recovery (COOKIE_RECOVERY.md, `CookieSnapshotKeeper`): while a profile runs,
its persistent cookies are copied into `cookie-snapshots.bin` when they change (every few minutes;
at once after an import, a WebDriver cookie command or a mass removal) and at its clean stop, which
also removes its running mark `cookies-running`; at the next launch, before synced cookies, imports
or the first page, a store that lost them — missing website data, a damaged cookie file, a clean end
with cookies gone, far fewer after a run that did not stop cleanly — gets back from the newest
snapshot every cookie it lacks, and the profile's window says so. History changes are saved encrypted after a 3 s debounce, off the main
thread; `BrowserSession.shutDown()` flushes them synchronously before the data store is
released.

## Password AutoFill

```
page frame (any origin)                     app (main thread)
┌──────────────────────────────┐   focus    ┌─────────────────────────────────────────────┐
│ world "PrivacyBrowser.       │──────────▶ │ PasswordAutoFillHandler (session)            │
│  Passwords" (isolated):      │   submit   │   origin = frameInfo.securityOrigin          │
│  PasswordAutoFillScript      │──────────▶ │   → BrowserTab.passwords (TabPasswordAutoFill)│
│  · typed-field tracking      │  username  │      · candidates: PasswordMatching (site)   │
│  · submit / click / Return   │──────────▶ │      · AutoFillPanel under the field         │
│  · fill(token, field, …)  ◀──┼────────────│      · Save / Update / Never sheet            │
└──────────────────────────────┘ callAsync  │      · PasswordVault, ProfilePasswordSettings │
page world: no window.webkit,    JavaScript └─────────────────────────────────────────────┘
no access to the script
```

- The script and its message handler live in their own `WKContentWorld` (with AutoFill
  scripting where WebKit offers it: `:autofill` marking and the key button), registered only
  there, so the page world is what a plain WKWebView's (and Safari's) is.
- A frame's origin always comes from WebKit (`WKScriptMessage.frameInfo.securityOrigin`);
  logins are offered and filled by `PasswordMatching` (registrable domain via the Public Suffix
  List, same port, never an https login on an http page). The script checks the document token
  and `location.origin` again before it writes a value.
- A save is offered only for a password field that received trusted user input; the question
  is a sheet on the window (`BrowserTab.presentAlert`, answered "Not Now" when the tab closes).
  A form navigation (`WKNavigationType.formSubmitted`) is held for at most 0.3 s while the
  script reads the typed password (for `form.submit()`, which fires no `submit` event).
- "Never for This Website" and the on/off switch are in `ProfileConfiguration`
  (`passwordNeverSaveSites`, `passwordAutoFill`), read afresh for each decision, so edits apply
  to a running profile.

Quitting with profiles running seals them all before the process exits (`QuitCoordinator`):
the first `terminate:` is cancelled, windows close and profiles seal in the normal run loop,
and `terminate:` is sent again once nothing is left. Sealing inside `terminate:`
(`.terminateLater`) failed on ⌘Q: WebKit re-sends an unhandled key equivalent while it retains
the web view, so the profile's data store stayed in use for as long as `terminate:` waited.
Only a logout, restart or shutdown still waits inside `terminate:` (cancelling it would cancel
the logout). If WebKit still holds a store after every attempt, the quit forces the seal and
leaves a `webdata.forced` marker so that whatever WebKit writes before the exit is discarded at
the next launch or unlock instead of being taken for newer data. Between attempts, and before a
forced seal, the data is archived again only when it changed: an archive makes a stamp of what
it reads — each entry's place, size, times and number, looked at before the entry is read
(`DirectoryStamp`) — and data whose stamp is still that one is already in the archive. In a
profile's own process WebKit keeps the store until the process ends, so every stop there used
to archive the same data four times.

Every seal does the same before it deletes what it sealed: once the archive holds the data, the
marker (`webdata.forced` for the WebKit data, `home.sealed` for Safari's home) is written first and
removed only when all of the plaintext is gone. A deletion that stops part-way (a file that cannot
be deleted) leaves part of what the archive holds whole; the marker has it discarded at the next
launch, stop or unlock — never sealed again over the archive (the next attempt of a seal used to,
putting part of the profile in place of all of it) nor taken at a launch for newer data. Without
the marker (it could not be written), nothing is deleted, and the next unlock seals the whole
plaintext again, as after a crash. The self-test checks both with a file made immutable.

## Session warm-up

```
WarmUpView (sheet) ── AppModel.startWarmUp: save plan (warmup.bin), launch the profile
        │              without a window if stopped (launch(openingWindow: false))
        │
WarmUpQueueView ── WarmUpCoordinator (one per unlock; AppModel.warmUps)
  "Warm Up Several…"   queue: WarmUpQueue (BrowserCore) — one entry runs at a time:
                         wait for any other run → AppModel.startWarmUp → follow warmUpStatus
                         until it is over → wait for a profile started for it to stop and seal
                       schedule: WarmUpScheduler (BrowserCore) over warmup-schedule.bin;
                         a 60 s timer puts due runs into the same queue, postpones a running
                         profile (in use) by 10 min; any run that ends records lastRunAt
                         (manager.onWarmUpProgress)
        │
        ▼
ProfileManager.warmUpRobot(for:) ── one WarmUpRobot per profile; stop(id) stops it first;
        │  a profile with no visible window is stopped (sealed) when its run ends
        │  start(plan, in: session): a window of its own, transparent, at the lowest level
        │  (in a profile's own process: ProfileCommand.startWarmUp → the child's robot,
        │   ProfileEvent.warmUp(WarmUpStatus) back; the child quits when a warm-up-only run ends)
        ▼
WarmUpRobot (main actor, one Task per run; tab and session held weakly)
   cookies at the start: WKHTTPCookieStore → Set<WarmUpCookieCount.Cookie> (name, domain, path)
   for each WarmUpPlan page (BrowserCore: pages(), WarmUpTiming, WarmUpLinkPolicy):
     wait until its tab is shown → tab.load(url) → wait for that navigation (committed, ended,
       or a jump within the page asked for) with nothing loading; failedNavigations
     → stay WarmUpTiming.dwell: wheel gestures (native NSEvent from CGEvent, else scrollBy)
     → follow one allowed link (mouse events once a trusted move reached it, else click())
     → count the cookies added so far → pause
   at the end: cookies again → WarmUpStatus.sites (WarmUpCookieCount.sites: per registrable
     domain, cookies and how many were added), then the run is reported over
   reads pages only in WKContentWorld "PrivacyBrowser.WarmUp" (callAsyncJavaScript)
```

The per-site report is computed where the robot runs, from the profile's own cookie store, and
travels in `WarmUpStatus` — the value a profile in its own process already sends over the channel
— so the sheet shows it the same way for both. It is left out while the run goes on (it would
cross the channel with every page) and capped at 100 sites, those the run added to first. "Added"
is by identity (name, domain, path), not by count: a cookie a page sets again is not new.

The queue and the schedule's arithmetic (what is due, in which order, when next; a run put off;
a clock set back; a Mac that slept through several intervals runs once) live in BrowserCore and
are unit-tested; the coordinator only launches and waits. A scheduled run never starts in a
profile that is running — its windows are the user's — and is tried again 10 minutes later; a
scheduled run that started (or could not: launch failed, no page) counts as an attempt, so a
profile whose proxy is down is not relaunched every minute.

The robot never replaces the tab's delegates (they authenticate the proxy, record history and
handle downloads); it watches the tab instead, and sets the tab's `refusesDownloads` for the run
(a response the tab would save fails as a load). Its writes to a visit check that the run is
still the current one, and its scripts end at once on Stop, so a run stopped mid-await never
touches the next run's state. It ends itself when its tab's `host` is gone, the
session's data store is gone, or the tab has a dialog waiting. ISOLATION_AND_LIMITATIONS.md §8c.

## Proxy list and several profiles at once

```
ProxyListView (the Profiles window's Proxies section, its sidebar) ── ProxyListModel (AppModel.proxyList, made at unlock, dropped at lock)
   │  unlock    ProxyList.takeIn(profileProxies:) once: the profiles' own proxies become entries
   │  Import…   ProxyImportView: ProxyListImport.read(text) → report per line → ProxyList.add
   │            (dedupe by host:port:user, limit; a line without a scheme: type unknown until checked;
   │            a line not read as written is read once more as a table's row, ProxyListImport.columns)
   │  shown     ProxyListFilter (all | working | failing | unchecked | unused) and the search, then
   │            ProxyListOrder (a column title's click: name | country | latency | state; kept in defaults)
   │  Check     ProxyChecker.checkAll: ≤ 8 at a time, each
   │              1. ProxyProbe.run (on a thread, sockets only to the proxy): resolve → connect →
   │                 SOCKS5 and HTTP CONNECT handshakes at once → login → tunnel (target named to the
   │                 proxy) → 2 more tunnels for the latency → ProxyDiagnosis (one verdict per way of failing)
   │              2. working: ProxyGeoLookup.lookUp through the proxy, as the type found
   │                 (ProxyConfigurationFactory, allowFailover = false) → exit IP, country, city, network
   │            → ProxyCheckResult → ProxyList.record (a type found is the entry's) → profiles follow;
   │            kept only while the entry still connects as it was checked (record(_:for:checked:)):
   │            one edited during the run keeps what the edit left and is checked again after it
   │  Add/Edit  ProxyEditView: ProxyLineField (one line → ProxyListImport.readField; Check → ProxyChecker.check)
   │            → ProxyListModel.addOne / update (+ the check from the sheet → ProxyList.record)
   │            → ProfileRepository.follow (the profiles that use it as it was)
   │  Export…   ProxyExportView: plaintext warning → ProxyList.exportText → SecureFile.writeOwnerOnly (0600)
   │  Assign…   ProxyAssignView: ProxyList.rotation(of: proxies, over: profiles) → AppModel.assignProxies
   │            → ProfileRepository.assign → ProfileConfiguration.assigning (savingEdit of the proxy alone)
   │  Replace…  a proxy with profiles on it: ProxyList.replacements (working, of the profiles' country,
   │            unused first, faster first) → ProxyAssignView with those profiles and proxies ticked
   │  report    ProxyReport (ProxyReportView): the state, the step that failed, in words, with advice
   └─ every change saved at once (proxies.bin); check results when the run ends or is stopped

ProfileEditorView (Network tab) ── ProfileDraft.proxyMode: direct | saved | new (three buttons)
   │  saved     SavedProxyList (the list's entries of a known type) → ProfileDraft.choose;
   │            Check → ProxyListModel.checkProfileProxy (the result is the entry's)
   │  new       ProxyLineField → ProxyLine (readField; type: scheme | check | known | not known yet);
   │            Check → ProxyChecker.check (nothing added to the list); Save: type not known → check first
   └─ ProfileDraft.makeProxy (+ the profile's own bypass list) → ProfileConfiguration.proxy

ProfileManager.launch ── a proxy: ProxyProbe (one tunnel, to the start page's site) → not working →
   onProxyProblem → AppModel.proxyProblems → ProxyProblemView (the same report; Check Proxy:
   ProxyListModel.checkProfileProxy; Show in Proxies)

ProfilesScreen ── ProfileSelection (click / ⌘-click / ⇧-click) ── ProfileBulkBar (2 or more selected)
   │  the same from a right click on a selected row (SelectionMenuItems) and the selection's inspector
   ├─ ProfileActions.launchSeveral / stopSeveral / warmUpSeveral (hook) / assignProxies / deleteSeveral
   ├─ ProfileActions.tagSeveral → ProfileTagsView → AppModel.changeTags → ProfileRepository.changeTags
   │  (ProfileTags.changing per profile, saved as savingEdit; unreadable settings left alone and said)
   └─ rows: ProfileFilter (collections, tags, .proxyFailing) and the search (name, tags, notes, exit),
      then ProfileListOrder inside each group (created | name | lastUsed; kept in defaults)
```

- The list (`ProxyList`, BrowserCore) is a vault-level document like `settings.bin`, under its own
  HKDF key; entries that a later build wrote and this one cannot read are left out rather than
  costing the whole list, and an unreadable list is shown empty and never written over.
- A check is two parts, both talking to the proxy only. The probe (`ProxyProbe`, BrowserCore, POSIX
  sockets) takes the steps a connection takes and stops at the first that fails, so that each way
  of failing is its own verdict: the name does not exist or the resolver failed, or every address
  it got is a VPN's substitute (fake IP, `SubstituteDNS`: 198.18.0.0/15, 240.0.0.0/4) and nothing
  answered there — behind such a DNS a name that does not exist gets an address too; the port refuses,
  cannot be reached or does not answer the connection; it takes the connection and then says
  nothing (`silent` — an IP whitelist without this Mac, a dead back end), closes at once, or
  answers as something else; it wants a login, refuses the one given, or refuses this Mac (403);
  it cannot reach the site. SOCKS5 and HTTP CONNECT are tried at once on two connections, so the
  type is found, not assumed; the tunnel's target is a name the proxy resolves (SOCKS5 ATYP 3,
  `CONNECT host:port`); a proxy behind TLS is only connected to (inside TLS, the lookup decides).
  When it works, the launch's lookup (`ProxyGeoLookup`) goes through the proxy as the type found,
  through exactly the configuration a profile's data store would get. Results carry the
  diagnosis, the exit IP, country, time zone, city and network. The list sorts by median TCP
  connect time to the proxy. This excludes name lookup and subsequent exchanges. The report
  keeps full tunnel setup or service response separately. A legacy check needs another
  measurement. A local relay has no remote TCP sample. The Safari panel requests only the
  saved duration and date for its proxy from the manager. Nothing in
  a diagnosis is secret: no user name or password, only what the proxy answered.
- The list and the profiles: each profile keeps its own copy of its proxy (what it connects with,
  what syncs); the link to the list is the proxy itself — host, port, user name
  (`ProxyList.identity(of:)`). An edit of an entry, or a check that found its type, reaches the
  profiles whose copy is the entry as it was (`ProxyList.sameConnection`: the same type, TLS and
  password too); a copy changed in a profile's editor since is never overwritten. A type left to
  the check (`kindKnown == false`) is given to no profile. The profiles' proxies from before the
  list are taken in once (`profilesTakenIn`), so a proxy deleted from the list does not come back.
- A launch with a proxy runs the probe once (one tunnel, to the profile's start page's site, or the
  first geolocation service without one) beside the launch; a proxy that does not work is said in
  the Profiles window with the same report and a Check button. The launch itself never waits on it.
- Assigning writes each profile's configuration as the editor would change its proxy alone: the
  newer-wins time for sync moves only when the proxy changes; the location found through the old
  proxy goes (it is about another proxy), and the check's location of the new one is remembered,
  its exit IP only while the profile asks to be warned of changes. Rotation is round-robin in list
  order. Running profiles get their new proxy at their next launch. The editor's Save of another
  proxy does the same with what its own check found (`savingEditorEdit`): "From the list" takes
  the entry's last check, "New" the Check made there; unchecked, nothing is remembered.
- The Profiles list's selection lives in the screen (`ProfileSelection`): a plain click selects one
  row, ⌘-click toggles, ⇧-click extends in display order; rows the filter or search hides are never
  acted on. Warm-up of several profiles goes through `ProfileActions.warmUpSeveral`, which today
  opens the warm-up of the first: the hook a warm-up queue takes.

## Virtual machines

A build made with `VM=1` has profiles that are whole Macs (docs/VM.md). They are a separate kind of
profile, beside the ordinary ones, with their own list (`vms.bin`, encrypted in the vault, like the
proxy list) and their own section of the Profiles window:

- `BrowserCore/VirtualMachines` — the model: `VMProfile`/`VMProfiles`, the library on disk
  (`VMLibrary`), the setup's state, the resumable download's decisions (`VMDownload`), what the
  guest is told (`VMGuestSettings`), and the helper's protocol (`VMHelperRequest`, `VMHelperEvent`).
  Platform-independent, tested on Linux.
- `VMNetCore` — the network of a machine with a proxy: a userspace stack at the other end of the
  machine's network card that carries every connection through the proxy (docs/VM_NETWORK.md).
- `LumenVM` — the helper executable, the only code that loads Virtualization.framework and holds
  `com.apple.security.virtualization`. One process per machine; a request on stdin, events on stdout.
- `VMCenter` (the app) — made at unlock, dropped at lock: the one-time setup (ask Apple, fetch,
  install, first-run setup in the base), the profiles, the machines running now, their shutdown
  before Lock and Quit.

The machines' disks are in `<vault folder>/VirtualMachines`, not sealed by the vault (docs/VM.md
says why, and what protects them).

## Tabs

`BrowserWindowController` owns the tab model (`[BrowserTab]`, selected index, recently closed
URLs) and a custom `TabStripView`. AppKit window tabbing is disabled, because it would let
windows be merged and needs one `NSWindow` per tab.

- `BrowserTab` owns one `WKWebView` and is its navigation, UI and download delegate. It talks
  to its window through the `BrowserTabHost` protocol: state changes, new-tab requests,
  close requests, attention for dialogs.
- The selected tab's web view is the only one in the view hierarchy; others stay alive
  off-screen.
- `window.open` / `target=_blank` become tabs created from the configuration WebKit supplies.
  ⌘-click and middle-click open background tabs with the profile's standard configuration.
- ⌘W closes the tab: `BrowserWindow.performClose` intercepts menu-initiated closes. The
  window's close button still closes the window. Shortcuts: ⌘T, ⇧⌘T, ⌃⇥ / ⌃⇧⇥, ⌘1–⌘9, ⌘L,
  ⌘D, ⌘Y, ⌥⌘B.
- History is recorded at `didCommit` and for same-document navigations, once WebKit has
  made the URL the current back/forward item. Titles arrive later via KVO.

## Version-aware generations

A profile targets an Apple OS generation (`DeviceGeneration` / `DeviceGenerations` in
`BrowserCore`), stored as `ProfileConfiguration.deviceGenerationID` (tolerant decode; old
configs read as the default generation). The catalog holds the Mac's generation alone since the
iPhone and iPad views were taken out (16 November): their ids (`DeviceGenerations.retiredIDs`)
are read as the default generation's wherever a configuration is decoded or made
(`DeviceGenerations.migrated(id:)`), and a stored `phoneDisguise` is ignored.

- `ProfileConfiguration.effectiveUserAgent` = explicit `userAgent` override, else the
  generation's UA, else the WebKit default. `BrowserSession` applies it to every tab and
  routes the injected scripts through `BehaviorSets` keyed by the generation's `behaviorSetID`.
- `BehaviorSets` (app layer) is the extension point for future WebKit versions: today all
  generations map to the current `PrivacyScripts` shims. Adding a new behaviour set and a new
  generation that points at it needs no change to the profile format or call sites.
- This is version *labelling* (self-declared UA + defaults), not core switching. Public APIs
  cannot load a different WebKit build; see ISOLATION_AND_LIMITATIONS §2.

## Testing

| Layer | How | Where it runs |
|---|---|---|
| Core (crypto, vault, profiles, archive, layout, history, bookmarks, passwords, cookie import and export, sync incl. cookies and settings conflicts, warm-up plans and link rules, warm-up queue, schedule and per-site report, HTTP transport, UA presets, proxy location, proxy list: pasted-list reader, storage, rotation and assignment, the profiles' link and migration into it, the stepwise proxy probe against scripted SOCKS5 and HTTP servers (every verdict, no credentials in a diagnosis), exit details of the geolocation services, the export file, profile export and import, a profile's process granted its one profile, the proxied profiles' rule list, the automation API's reader, gate and routes) | XCTest, 215 tests | Linux (swift-crypto) and macOS (CryptoKit), every push |
| Relay protocols (STUN/TURN against RFC 5769 vectors, SOCKS5 framing, TURN flows as libwebrtc drives them, peer policy) and the network guard's rules (loopback, the proxy by name and address, DNS questions, the ledger, the check's verdict) | XCTest | Linux and macOS, every push |
| Network guard extension | builds against the macOS SDK and is laid out as a system extension, plists linted, the filter the only provider, no network entitlement (`NE=check scripts/build-app.sh`); it cannot be loaded on a CI runner. Its check's probe runs inside a capture (`scripts/guard_probe_check.py`) | macOS 26 runner, every push |
| JS shims (logic, CreepJS-style shape checks) | `scripts/test-shims.mjs` under Node (V8 + ICU) and under Bun (JavaScriptCore, Safari's engine: own-property order, error messages) | Linux, every push |
| App against real WebKit, sandboxed and unsandboxed | `Lumen --self-test` with `scripts/selftest_proxy.py` | macOS 26 runner, every push |
| The same self-test (unsandboxed) on the next macOS, inside the egress capture | `Lumen --self-test`, `scripts/egress_check.py` | GitHub's `xcode-27` image (macOS 27.0.1, Safari 27.0.1, Xcode 27's SDK), every push; a preview image, so it fails the build on one thing only — this Mac fetching for a certificate outside a profile's proxy (`scripts/certificate_leak_check.py`) — and its other failures and certificate checks are notices on the run |
| WebKit's features the SDK's behaviors change, as Safari has them in a profile's web views (`SafariEngineFeatures`): every feature's default as built and with every behavior on, and one page in a profile's web view against one with every behavior on (the window's names, Trusted Types, `MutationEvent` and a DOMNodeInserted listener, `new FontFaceSet([])`) | `scripts/engine_features_check.py` (`Lumen --sdk-check --features`, `--as-profile` and `--everything`), for the build as made and a copy declaring 14.0 | macOS 26 runner, every push (fails the build); macOS 27, reported |
| Measured surface of a macOS profile vs. the runner's real Safari | `scripts/safari_reference.py` (safaridriver; a differing key read again in a plain Safari window) with `Resources/fingerprint_probe.js` | macOS 26 runner, every push; macOS 27, every full run |
| The same pages in Safari and in on-screen profile windows of the same size: probe, window geometry (1 and 2 tabs), request header order, permissions/quota/devices, TLS + HTTP/2 (tls.peet.ws) | `scripts/live_compare.py` + `Lumen --capture-sites` (`SiteCapture.swift`; the local pages' scripts in `Resources/SiteProbes/`, the sites' in `scripts/live_sites/`) | macOS 26 runner, every push (report only: third-party sites change) |
| What sites see, as the panel takes it: a new profile's snapshot next to the runner's Safari — the sandboxed build's listener and a profile in this app's window; the build's without the App Sandbox, a profile in Safari's window with an HTTP proxy and without one | `Lumen --what-sites-see-check [--safari-window] [--proxy host:port]` (`SelfTest.whatSitesSeeCheck`) | macOS 26 runner, every push (Safari not answering is a warning; a profile's window that is not Safari's, with `--safari-window`, fails) |
| What Apple Pay's, Payment Request's and Web Push's calls answer, on one HTTPS page of the runner (a throwaway authority trusted for the run), in Safari and in new profiles with a proxy: as they ship, in this app's window and in Safari's; with WebKit's own switches for them on (`ApplePayEnabled`, `PushAPIEnabled`) and the profile's scripts in the page's world, in a world of their own, or none | `scripts/payments_check.py` + `Lumen --payments-check` (`PaymentsCheck.swift`) | macOS 26 runner, every push (a measurement for the parity rule: never fails the build) |
| Nothing goes around a profile's proxy: QUIC/HTTP/3 (cloudflare-quic.com) and WebRTC (public STUN) behind real HTTP CONNECT and SOCKS5 forwarding proxies, a profile without a proxy as the control; WebRTC through the tunnel's TURN server and SOCKS5 relay (run on a UDP socket of the runner) to a proxy with UDP ASSOCIATE: relay candidates at the proxy's address, a data channel delivered through it, no relay address shown to the page | `scripts/leak_check.py` + `--capture-sites` | macOS 26 runner, every push (fails on a request seen going around a proxy, or the relay's address shown to a page) |
| App Sandbox container migration | `--selftest-write-vault` / `--selftest-read-vault` | macOS 26 runner, every push |
| Interactive UI (tab strip drawing, menus, sheets) | manual | — |

## Window lifecycle

- Closing a profile's last browser window → `BrowserSession.onAllWindowsClosed` →
  `ProfileManager` brings the Profiles window forward (`AppModel.activateProfilesWindow`) and
  stops and seals the profile in the background.
- `windowWillClose` never drops the last reference to its own controller synchronously. The
  session callback is posted to the next main run-loop turn, because releasing an
  `NSWindow` while AppKit is still closing it is a use-after-free (the earlier crash on close
  and quit).
- `BrowserSession.shutDown()` is idempotent, and a second ⌘Q while sealing joins the quit
  under way (`QuitCoordinator`). `applicationShouldTerminateAfterLastWindowClosed` returns
  `false`. Browser windows are not restorable, so AppKit never writes their titles (the
  profile names) to Saved Application State.

## Settings

```
SettingsView (Settings scene: ⌘, — and ⋯ → Settings…) ── AppSettings (AppModel.settings, @MainActor)
   │  a key per setting in the app's defaults (PBSettings…, PBProfileProcess): read on its own,
   │  out of range → the default; a download folder in the App Sandbox → a bookmark, opened for the run
   │  Startup        startup (.profilesWindow | .reopenProfiles) → AppModel: quit records
   │                 StartupReopen.toRecord(manager.activity()) in DeviceSettings.reopenAtUnlock
   │                 (encrypted), the next unlock launches StartupReopen.toLaunch(…) once;
   │                 restoreTabs → OpenTabsAutosave → encrypted local tabs.bin during browsing.
   │                 Stop waits for pending disk work and applies BrowserSession.lastOpenTabs
   │                 (last window closed or all open windows). The next launch →
   │                 BrowserSession.openFirstWindows(restoring:); not ephemeral, not without history;
   │                 confirmQuit → QuitCoordinator(confirm:) — asked after terminate: returns
   │  New profiles   newProfileMatchesConnection → ProfileDraft.matchProxyLocation of ＋;
   │                 newProfileSearchEngine → ProfileDraft.searchEngine of ＋ →
   │                 ProfileConfiguration.searchEngine (nil = SearchEngine.standard, Google;
   │                 one a later build knows reads as nil) → BrowserWindowController.addressURL,
   │                 WarmUpRobot (WarmUpPlan.pages(searchEngine:)) and SafariChrome's provider list.
   │                 In Safari's window, AddressBarCommit opens a confirmed current-tab web search
   │                 using the profile engine's results URL through the tab's normal navigation.
   │                 newProfileRandomWindowSize → WindowSize.randomSafe(fitting: visible screen) →
   │                 ProfileConfiguration.windowSize → WindowSizing.apply on each BrowserWindowController
   │                 (and the first window of Safari's chrome): a real frame, never a declared screen;
   │                 newProfileWebRTCAutomatic (on) → ProfileDraft.webRTC = .automatic →
   │                 ProfileConfiguration.webRTCAutomatic → webRTCLaunchPolicy → WebRTCGate (the relay
   │                 through SOCKS5, Safari's own without a proxy, else WebRTCGate.silence: present,
   │                 connecting nowhere where nothing can go around the connection)
   │  Behavior       BrowsingPreferences (AutoFill, tab position, closing several tabs, zoom,
   │  Downloads      download folder, ask each time, Dock letters) → BrowsingPreferences.current here;
   │                 ProfileCommand.preferences to every profile process (ProfileManager.sendPreferences),
   │                 and PB_BROWSING (JSON) as it starts → BrowsingPreferences.current there, DockIcon
   │  Proxies        proxyFailure → ProfileManager.refusesFailingProxy: the launch probe first,
   │                 onProxyLaunchRefused → ProxyProblem(notStarted: true)
   │  Updates        UpdatesPane (AppUpdater)
   └  Diagnostics    Diagnostics.snapshot(model:) → checks (ContentRules compiled, vault, proxies,
                     tunnel, updates, processes, language) → shortReport (clipboard) and bundle:
                     StoredZip (BrowserCore: stored, no compression, CRC-32) of report.txt,
                     state.json (profiles by number, no names, hosts or credentials),
                     logs/this-run.txt (OSLogStore, this process), logs/system-last-N-minutes.txt
                     (`log show`, unsandboxed only), safari-chrome.txt (--check-safari-chrome in a
                     process of its own, unsandboxed only), README.txt → NSSavePanel; nothing sent
```

The separate **Check temporary archives** action in Diagnostics runs
`ArchiveStagingReview.inspect` on demand. It counts names matching the two
profile archive writers, including folders outside the index. It lists known
profile names only in this view. Neither support export includes this result.
Directory descriptors anchor the scan. Links and unexpected entries with
matching names yield an incomplete result. A name alone never triggers a
content read. In an unlocked repository a signed save record can also identify
a completed file. The scan hashes its encrypted bytes without unpacking it.
An active save can match. The inventory is a snapshot.

The user may select a complete temporary copy for another read-only check.
`ArchiveStagingReview.verify` takes nonblocking shared locks on the profile
directory, existing helper lock and existing restore directory. It checks the
signed operation, current destination and selected file again, including
whether their names still refer to the same objects. A fresh scan discards
the previous result. A matching checksum proves neither recency nor usability.
No result authorises installation, export or deletion.

## Command palette and Paste as Typed

```
⌘K (File menu: CommandPaletteButton) ── the Profiles window to the front (openWindow(id:) when closed)
   │  AppModel.showingPalette → ProfileListView's sheet: CommandPaletteView(commands:)
   │  commands: ＋; per profile launch or new window and stop, edit, warm up (ProfileRowItem.paletteDetail:
   │  its exit country and tags, searched with the title); proxies; warm up several; Sync Now; Lock;
   │  each SettingsSection (AppModel.settingsSection → SettingsView's section); Copy Short Report
   │  CommandPaletteView.offered → AppPalette.completed (the app's model from the environment,
   │  \.appModelForCommands): the keys of the commands that have them (AppCommand), Lock through
   │  AppCommands.lock (asks while profiles run), Check for Updates, and every single setting
   │  (SettingsSearch.paletteCommands: listed only once typed, found only by words really in its
   │  name — Command.foundBy; AppModel.settingsReveal → the row marked on its page)
   └  CommandPaletteView.rank → CommandSearch.score (BrowserCore): each word of the query the start
      of a word, inside a word, or its letters in order; best first, ties in the list's order

The Settings search (SettingsView's field) ── SettingsSearch.hits: per page, its name (×100), its
   │  settings' titles (×10), then title and description together (word starts only) — the keys
   │  of the texts the pages themselves show (SettingsSearch.entries; the self-test checks every
   │  key in both languages and that "zoom", «масштаб» and the like find their page)
   │  TextSearch.score (BrowserCore): every word typed the start of a word; in a name also inside
   │  one (4+ letters); a word of 7+ letters also by all but its last two
   └  the sidebar lists the pages that answer, each with the setting found; Return: the best one;
      the page marks that row (FoundSettingMark, \.settingsFound) and scrolls to it

The app's keys ── AppCommand (one table): the menus' keyboardShortcut, the palette's key caps,
      Settings › Keyboard Shortcuts' first group and Help › Keyboard Shortcuts' first list

⌃⌘V (Edit menu; in a profile's process Safari's Edit menu, SafariChrome.addPasteAsTyped)
   └  HumanPaste.pasteIntoKeyWindow ── the WKWebView at or above the key window's first responder
         HumanPaste.type: hasKeyboard (key window, first responder) and hasFocusedField (a content
         world of the app's own) → HumanTyping.plan (BrowserCore: each character's key on a US or a
         Russian layout, Shift, pauses, holds) → per key: Shift down (CGEvent flagsChanged) →
         NSEvent keyDown → hold → keyUp → Shift up, through NSWindow.sendEvent; a character without
         a key → insertText; a local event monitor stops it on the user's key or click (the typed
         keys bypass NSApp), and so does losing the keyboard → HumanPaste.explain (a sheet)
```

## What sites see

```
⋯ → Check the Profile… / the inspector's "Check the profile" / ⌘K
   ── WhatSitesSeeView (sheet; its second tab, All signals) ── WhatSitesSee (one per sheet, @MainActor)
   take():  the profile started if stopped (AppModel.launch)
            SiteSnapshotServer: NWListener × 2 on 127.0.0.1:any — HTTP (AutomationHTTP.parse, header
              lines in order) and TLS (TLSClientHello.parse, then closed); tokens per side, Host checked
            SiteSnapshotPage.html: fingerprint_probe.js + SiteProbes/{geometry,apis,headers}.js, an
              https request to the TLS port, the report POSTed back
            profile side: ProfileManager.openWindow(id, url:) → report → its window closed (this process);
              a profile's own process: ProfileChannel .openURL → Safari's window, left to the user
            Safari side:  NSWorkspace.open(url, Safari) → report (90 s) → NSApp.activate
            SiteSnapshot(report:clientHello:) × 2 → SiteComparison.compare → [SiteSignal]
   ProfileLibrary.recordVisit skips SiteSnapshotPage.isMeasuringPage
```

### The profile's check

The panel opens on a check of the profile in one go (`ProfileCheckPane`, the first tab; the
signals one by one are the second). The pane follows the run's step: before the first check, an
invitation with the one button; while it runs, its three steps; when it could not be made, why;
then the verdict and the findings in groups — things to look at first, what could not be
compared, what is in order. **Restart and Check Again** is offered after a fix, and whenever a
finding says the running profile is not what its settings say. `ProfileCheckRun` gathers,
`ProfileCheck` (BrowserCore) judges:

```
Check the Profile ── ProfileCheckRun.run()
   the page:    WhatSitesSee.take() → ProfileCheck.Page(snapshot:) — time zone, language, User-Agent,
                  screen and window, as the profile's own page says them (a page of this Mac)
   the exit:    ProxyGeoLookup.lookUp(proxy:) — through the profile's proxy (or, with none, over this
                  Mac's connection), the lookup a launch makes anyway: address, country, time zone, and
                  the place when the service gives one (ProxyExitDetails.latitude/longitude)
   the network: ProfileManager.networkReport(of:) → ProfileNetworkReport of the profile's own process
                  (web views off the profile's store, WebRTC on where off, DNS prefetch, UDP closed)
   ProfileCheck.findings(Facts) → one Finding a topic: proxy, timeZone, language, geolocation,
                  webRTC, dns, engine, window; each ok / attention / unknown, a sentence's key
                  (check.<topic>.<code>) with its values, and a Fix where the settings can put it right
   Fix ── AppModel.applyCheckFix → ProfileCheck.applying(fix, to: configuration) → updateProfile
          (the settings as an edit saves them; a running profile takes them at its next start)
   Restart and Check Again ── stop, then run() (which starts it)
```

A fix is kept. Checked again without a restart, a fix already made is still shown as made, with
the restart it waits for. And where a fix leaves one of the two — time zone, language — following
the connection beside a chosen other, which the editor's three choices cannot say, the editor
keeps it as stored while neither is touched (`ProfileDraft.LocaleMix`) and shows, for the one
that follows, where the connection was last seen to come out: a save of something else never
writes this Mac's own time zone into the profile.

What it does not do: a DNS leak is judged from how the profile is built and what its process
reports, not by asking an outside resolver-echo service — that would be a request to a third party
made for the check alone. "unknown" is never counted as a finding: no exit found means nothing to
hold the time zone and the language against. Tests: `ProfileCheckTests` (every rule and fix);
self-test group "profile check" (a time zone set elsewhere than the proxy's exit is found, fixed,
and gone after the restart).

## Concurrency

- UI, `ProfileManager`, `BrowserSession`, window controllers and `WebDataStoreVault` are
  `@MainActor`. That matches WebKit's main-thread requirement.
- Key derivation (Argon2id) and archive I/O run on detached tasks, so the UI stays responsive.
- `ProfileRepository` and `PasswordVault` serialise mutations with a lock. While a profile
  runs (and from the moment its launch opened the vault), the manager hands out that
  session's `PasswordVault` instance, so each file has only one writer. The vault posts
  `didChangeNotification` after a write, so the password manager shows what the browser saved.
