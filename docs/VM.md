# Virtual machines

A virtual machine's profile is a whole Mac: its own macOS, with the real Safari in it, on a disk of
its own, in a window. Where an ordinary profile is a set of website data inside one macOS — this
Mac's — a machine has a system of its own: keychain, caches, DNS cache, serial number, network
card. Nothing of it is in the same operating system as another profile, and nothing a page reads is
changed by a script.

This page says what is built, how the pieces fit, what a machine costs, and — plainly — what is
not measured yet and what does not work.

## For the person

Virtual machines are part of the **Team** plan (`Entitlement.allowsVirtualMachines`: the plan
`team` on an active license, or any plan the server gives the `virtual_machines` feature). On
another plan the section says so and offers the plans' page; nothing is downloaded and no machine
starts — the model refuses (`VMCenter.isAllowed`), not only the buttons. Machines made while the
plan had them stay on disk and in the list, where they can be deleted. A development build has no
licensing, and has the machines.

1. Signed in, the Profiles window's sidebar has **Virtual Machines**. **Add Virtual Machines** says
   first what it takes (disk, memory, time), then:
2. asks Apple which macOS this Mac can run as a guest, and **downloads it from Apple's servers**
   into the vault's folder — about 25 GB. None of it is in Lumen's own download: the app stays the
   size it was. It comes over **six connections at once**, in chunks of 32 MB (`VMImageFetch`): a
   network that gives each connection only so much — far from Apple's servers, through a VPN,
   under a provider's shaping — gives six several times that (people's reports, 14 November: one
   connection was slow). The download can be paused, and goes on with the chunks that are not here
   yet — also after a quit, a lost connection or a restart of the Mac. **Or the person's own file:**
   "I have the file…" (on the opening screen, and beside a paused download) takes a restore image
   (`.ipsw`) they already have — downloaded by Lumen on another Mac, by a download manager ("Copy
   Apple's link" while Lumen downloads gives the address), or a colleague's — see "A file the person
   has" below;
3. installs macOS from it (10–20 minutes) into the **base system**; the downloaded image is
   removed when the base is set up (until then, starting over is an installation, not a download);
4. opens the base in a window, for macOS's own first-run setup (the country, an account) and
   **Install Lumen Tools**, which the person opens from the shared folder in the guest's Finder;
   the machine shuts down by itself when the tools are in. During this setup the base has **no
   network card**: macOS's setup then asks nothing of Apple's servers, is shorter by the screens
   that need them, and cannot hang waiting for them (the first run on a Mac, 13 November: with
   this Mac's connection the setup stood on a screen with its buttons off). "Open with Internet"
   is there for a setup that will not go on without one;
5. from then on **New Machine** makes a profile. Its machine is a copy-on-write clone of the base,
   made in seconds at its first start, with an identity of its own. **New Machine with These
   Settings…** in a machine's menu opens the editor with that machine's settings under the next
   free name ("Shop DE 2"): another Mac made from the base — its own id, disk, identifier and
   network card address, an accent colour drawn anew — with nothing of the first machine's disk
   in it (`VMProfile.duplicate`). The editor says so, and that with the same proxy sites see both
   at one address.

A build has the section only when it was made with `VM=1` (below). On a Mac with an Intel processor
the section says that macOS runs as a guest only on Apple silicon. On a Mac that is itself a virtual
machine (UTM, Parallels, a cloud Mac — `VMHostSupport`: the system's `kern.hv_vmm_present`, or a
`VirtualMac` model) it says at once that machines need the Mac itself: macOS runs no virtual machine
inside another. (Before 17 November the setup was offered there, and the helper said "This Mac
cannot run virtual machines." in English once the person had asked for it.)

## What a machine costs

| | |
|---|---|
| Download | about 25 GB, once, from Apple; removed after the installation |
| Base system on disk | about 20–25 GB |
| Each machine on disk | what its macOS changes after the clone: usually 3–6 GB, growing with use |
| Memory | 3, 4, 6 or 8 GB per machine, plus 12 or 16 where the Mac keeps at least 8 GB. The default is 8 on a Mac with 24 GB or more, 6 with 16, and 4 below that. |
| At once | **two** machines — Apple's limit for macOS guests on one Mac, enforced by the framework |
| Start | 20–40 seconds, as a Mac starts |

Select a stopped machine to see its launch estimate. The inspector shows the configured
virtual CPUs, guest memory, total assigned memory and the remaining budget for macOS and apps.
It includes other Lumen machines that are starting, running or stopping, plus base installation
or setup. A running machine keeps its original allocation when you edit its next launch.
The editor counts the proposed value once. With less than 4 GiB left, the row and inspector
warn about slowdowns. These figures describe settings. Actual memory pressure also depends
on other applications and virtualization overhead.

Disk space is measured in the background for the selected machine. Refresh the estimate
with the arrow button. Launch checks the volume again. The minimum is 2 GiB plus the cost
of a whole copy when needed. A missing capacity reading stays unknown. Allow extra room
for guest writes and for saving memory on close. The list of machines does no disk scans
to draw these estimates.

The disks are sparse files, and a machine's disk is an APFS clone of the base's (`clonefile`): the
blocks the two have in common are stored once. On a volume that cannot clone (not APFS) the disk is
copied whole — the full size of the base, per machine.

**What macOS's own Storage settings show.** System Settings → General → Storage → "Large Files"
lists every `disk.img` at its whole allocated size — the base's and each machine's, 25–30 GB each —
which can count shared blocks several times. Lumen counts the full base once and estimates
each machine's own space with `VMLibrary.allocatedSize(ownOnly:)`. The storage panel and
base removal confirmation also show the base's private bytes when the filesystem reports
them for every file. Removing the base can free very little while clones still use its data.

All figures are estimates. A file without a private size contributes its entire allocation
to the machine estimate. After removing or replacing the base, blocks still shared by
multiple machines can be absent from the total. Snapshots, metadata and delayed reclamation
also affect free space. The sheet includes two other sources of disk usage.

- **Machines no profile names any more.** A machine's folder is removed only with its profile
  (`deleteMachineBecauseThePersonAsked`); a folder whose profile is gone from the list another way —
  a vault brought back from its sync location, a list from an earlier vault — was never counted,
  listed or removable, and holds a whole macOS. The sheet counts them (`VMCenter.leftovers`, only
  while the list itself read) on a row of their own, "Disks of deleted machines", removed by its own
  confirmation (`deleteLeftoversBecauseThePersonAsked`, scripts/check_deletion_paths.py).
- **An installation that never ended.** The app quit, or an update replaced it, while macOS was
  being installed: neither the failure nor Cancel ran, and up to twenty gigabytes stayed in the
  base's folder with no `base.json`. Removed at the next start (`VMCenter.init`), as at a failure —
  only where `base.json` is absent, never where it merely does not read.

A base set up again (removed in the sheet, then installed anew) shares nothing with the machines
cloned from the one before it: each of those keeps its whole disk from then on.

## The pieces

```
Sources/BrowserCore/VirtualMachines/   the model, platform-independent, unit-tested on Linux
  VMProfile.swift        a profile and the list (vms.bin, encrypted in the vault)
  VMDisplay.swift        screens of real Macs; what the setup needs (VMRequirements)
  VMLibrary.swift        where machines are on disk; how far the setup got
  VMDownload.swift       the resumable download's decisions (Range, If-Range), the chunk map
  VMImageFetch.swift     the download: several connections, chunk by chunk (tested on Linux)
  VMGuestSettings.swift  what the guest is told, what it says back
  VMStartCover.swift     when a start's cover goes (the steps, the guest's word, the limits)
  VMScreenSleep.swift    when a hidden machine's display is put to sleep, and woken
  VMFailure.swift        the kind of a failure, from the system's error; the room a start needs
  VMWindowPlacement.swift where a machine's window was left, and whether to go back there
  VMHelperProtocol.swift the app's conversation with the helper
Sources/VMNetCore/                     the machine's network through a proxy (docs/VM_NETWORK.md)
Sources/LumenVM/                       the helper: Apple's Virtualization.framework
  StartCover.swift       the cover over a start's screen, and what takes the events under it
Sources/MachineCover/                  the cover's look (SwiftUI): the helper shows it, the app's snapshots draw it
Sources/PrivacyBrowser/App/VirtualMachines/
  VMCenter.swift         the setup, the profiles, the machines running now
  VMHelperProcess.swift  one run of the helper
  VMImageDownloader.swift the download as the app has it: its failures in the person's language
Sources/PrivacyBrowser/UI/VirtualMachinesView.swift   the section, the setup's steps, the editor
Resources/VMGuest/                     what the base system's macOS gets
Resources/LumenVM.entitlements         the helper's one right
```

### The helper, `LumenVM`

Apple's Virtualization.framework is used directly — no third-party hypervisor, nothing downloaded
but Apple's own restore image. Everything that touches it is in one executable,
`Contents/MacOS/LumenVM`, signed with `com.apple.security.virtualization` **alone**: no keychain
group, no network extension's right, no relaxation of the hardened runtime. The app's own
executable and `LumenProfile` are signed exactly as in a build without machines; a machine that
fails takes nothing of the app with it.

The app starts the helper for each thing a machine is needed for and tells it what to do in **one
JSON line on its standard input** — never in arguments: the request carries the proxy's password.
The helper answers in JSON lines on its standard output and ends when the machine has:

| mode | what it does | events |
|---|---|---|
| `catalog` | asks Apple which macOS this Mac can run as a guest | `catalog` (address, version, build) |
| `install` | installs the restore image into the base's folder | `progress`…, `installed` |
| `run` | runs a machine in a window until its macOS has shut down | `started`, `traffic`…, (`notKept`,) `stopped` |

A helper that cannot do what it was asked says `failed`, with the system's own words for why
(`message`) and, where the reason is one the app has words for, its kind (`failure`, "When
something fails" below).

After the request the app may write `stop` (shut the guest down) or `kill` (end the machine now).
The end of the helper's input reads as `stop`: a machine does not outlive the app that started it,
and an installation the app is not there to take ends with it.

What the helper does about the Mac and the app around it:

- **The Mac logging out, restarting or shutting down** while a machine runs: the machine is shut
  down without a question and the helper ends when it has. (It used to ask "Shut down this
  virtual machine?" and answer the system "not now", which cancelled the logout.) A quit from
  the Dock still asks.
- **The app gone** (crashed, or ended): the machine is shut down as it is at a quit. What the
  helper says goes to a pipe nobody reads then; those writes fail quietly (`SIGPIPE` is ignored
  and the writes are the throwing kind) instead of ending the helper in the middle of the
  shutdown it had just begun.
- **The Mac slept** with a machine open: nothing in the machine ran meanwhile, and its clock is
  that of the moment the Mac went to sleep until its macOS next asks for the time — a clock that
  is behind is what sites and certificates see until then. When the Mac wakes
  (`NSWorkspace.didWakeNotification`) the helper leaves the word a wake from a saved state leaves
  (`lumen-woke`), and the boot script asks for the time at once (tools 11); the machine's network
  answers with this Mac's clock, and nothing leaves. A profile's machine only: the base's shared
  folder is the person's to look into, and gets no such file. The machine's UDP associations
  through the proxy are made anew at the same moment (docs/VM_NETWORK.md, "This Mac woke from
  sleep"): one that died with the sleep would otherwise have held a call's port for good.
- **Where the window was left.** A profile's machine opened in the middle of the main screen at
  every start — on the wrong display for whoever keeps it on a second one, and exactly over the
  other machine's window. Its window now opens where the person last put it, at the size they
  gave it: the frame is kept in a note beside the machine's disk (`window.json`,
  `VMWindowPlacement`) — the machine's own, not in the app's preferences, which every machine
  would share — written when the window has been let go of for a moment and at the machine's
  end, never while it is full screen or minimised. It is gone back to only while it is still a
  place: the machine has the same screen (the window has its proportions), the frame fits the
  display most of it is on, and enough of its title bar is on that display to take hold of;
  otherwise — a display that is gone — the window opens as a new one does. The base's window is
  not kept: its guide panel is part of it.
- **Force Stop**: the helper is asked to end the machine; if it has not ended in eight seconds
  the app ends it with `SIGKILL` — the polite signal is one a running helper takes for another
  request to shut down, and a helper whose main thread is stuck took neither. That end is not
  reported as a failure. Force Stop while the proxy is still being checked calls the start off.
- **What a stop part-way leaves.** An installation that failed or was called off (Cancel, Lock,
  Quit) leaves no half-written base: while no `base.json` records a base, the app removes the
  base's disk and firmware files at once — up to twenty gigabytes, often on a disk that was full —
  and Continue installs again from the image, which stays. A machine's first copy of the base's
  disk on a volume that cannot clone, stopped part-way, is removed by the helper before it says why.
- **The base and a machine being made**: a machine not made yet is a copy of the base's disk,
  so it is not started while the base is open (checked again after its proxy was asked), and
  the base is not opened while such a machine is starting.

### When something fails

A start, an installation or a question to Apple that fails used to be said in whatever words the
helper had: an English sentence of its own in a Russian interface, or the framework's ("The
operation couldn't be completed. (VZErrorDomain error 6.)"), which says what and never what to
do. Now the helper says the **kind** of failure beside those words, and the app has its own for
each kind, in the person's language, with what to do; the system's words stay under them as a
technical detail. The kinds (`VMFailureKind`, BrowserCore) are decided from the error's domain
and code and those of the errors under it — Virtualization's, Cocoa's, POSIX's, as numbers, so
that the decision is tested on Linux too:

| kind | when | what the person is told to do |
|---|---|---|
| `noRoom` | the Mac's disk is full — whichever error says so, and whatever error is over it | free some space; Disk Space… shows what the machines take |
| `limit` | Apple's limit of two machines, which counts every app's | shut one down, in Lumen or in the other app |
| `disk` | the framework does not take the machine's disk | quit what else may hold it, or restart the Mac |
| `files` | files the machine is made of are missing or unreadable | the folder, in the Finder |
| `notSupportedHere` | this macOS does not run as a guest on this Mac as it is (the helper asks the framework exactly that) | update this Mac's macOS |
| `noBase` | the machine has no disk yet and the base is not there | add the base system |
| `catalog`, `nothingOffered` | Apple could not be asked; or offers nothing for this Mac | the connection; or update this Mac |
| `image` | the restore image does not load | download it again, or another file |
| `needsUpdate` | the installer wants this Mac's software updated first | Software Update, then Continue |
| `installation` | the installation did not finish | Continue starts it over; nothing is downloaded again |
| `noVirtualization` | the framework says this Mac runs no virtual machine at all — above all a Mac that is itself one | open Lumen on the Mac itself; otherwise restart the Mac |

A failure of none of these kinds — among them the framework's "invalid configuration" and "not
supported", each of which covers too many things for one piece of advice to be true of — leads with
a sentence of the app's (something went wrong; try again, restart the Mac if it repeats, send the
detail), and the system's words stay under it as the technical detail. (Until 17 November it was
the system's words alone: English in a Russian interface, a domain and a number.) The question to
Apple, the image's load and the installation fall back to `catalog`, `image` and `installation`
where the framework's error is none of the kinds above. A helper that ended without a word is said
as such, its exit status the detail — except after Force Stop, whose last resort (the system's kill
after eight seconds) the person asked for. The numbers are
Apple's as their headers have them; what a given failure on a Mac really carries is seen there —
the detail line always shows the system's own words beside Lumen's.

**A proxy that does not pass the check before a start** is said by what the check found — the
Proxies section's words for each way of failing (a login the proxy rejects, a name that does not
resolve, a port that refuses, one that takes the connection and says nothing) and its advice —
not "does not answer" for all of them (`VMCenter.proxyProblem`). That check is the Proxies
section's with one tunnel instead of three (`VMCenter.checkProxy`; the list shows no latency) — and,
for a SOCKS5 proxy, its UDP, found as the Proxies section finds it: a UDP
association and a STUN request through it, then where its UDP leaves from against where its pages
do. The machine's UDP (HTTP/3, WebRTC) goes through the proxy in that run only where the two are
the same (`VMUDPRoute`); the UDP check runs beside the lookup of where the proxy comes out, so a
proxy that answers costs a second or two more, one that takes the association and carries nothing
up to nine. (Before 16 November the start asked nothing of UDP, which then never left a machine.)

**A disk that is nearly full** is said before the machine is started (`VMStartRoom`): with less
than 2 GB free a machine is not started — its macOS writes from its first second, to a disk that
is a file on this Mac's, and writes that fail are a failing disk to it — and a machine not made
yet, on a volume that cannot clone a file (not APFS), is not started where there is no room for a
whole copy of the base's disk: said with the numbers, not after minutes of copying. The room is
the larger of the system's two figures (the one "for important usage" is zero on volumes that
have no such thing); where the system gives none, nothing is refused.

### A machine's identity

Each profile's machine has, of its own:

- a **machine identifier** (`VZMacMachineIdentifier`), made new when the machine is cloned — to the
  macOS inside, and to Apple's services, another Mac than the base and than every other profile's:
  another serial number, another hardware UUID;
- a **network card's address**, locally administered and random, kept with the profile;
- a **screen** from a list of real Macs (MacBook Air 13″ and 15″, MacBook Pro 14″ and 16″, iMac 24″,
  an external 1080p display): the guest's screen has that size in pixels and that density whatever
  the size of the window on this Mac — the window scales the picture, it never changes the screen
  (`automaticallyReconfiguresDisplay` is off);
- **8 processors** where this Mac has them (Safari tells a page at most 8), and the memory the
  profile says;
- speakers, and a microphone that hears nothing: no source is given to it, so nothing of this Mac
  is recorded.

The time zone, the language and the region are the guest system's own settings — set by the boot
script from the profile, not patched into a page. Safari in the guest is Apple's Safari, started as
the person's own.

### The network

| profile | where the machine's connections go |
|---|---|
| no proxy | made by the helper as this Mac's own apps make theirs (`VMNetDirectConnector`): ordinary sockets, which go through its VPN and by its routes — or, where the Mac's network settings name a proxy (a VPN tool in "system proxy" mode), through that proxy, as Safari on the Mac does. Sites see this Mac's address, or its VPN's. A VPN that answers names with private addresses of its own is followed into its tunnel (`docs/VM_NETWORK.md`). When connections fail one after another, the machine's row and its window say so, with the kind of failure and the helper's own words for it |
| a proxy | every connection of the guest — the whole macOS, not only Safari — goes through the profile's proxy, and there is no other way out |

In both, the machine's network card is a socket whose other end is `VMNetCore` in the helper: it
answers the guest's DHCP and DNS itself and ends the guest's TCP connections. **Apple's NAT for
virtual machines is not used.** It carries a guest's packets through a network of the system's
own, beside the apps' — and where the Mac runs a VPN or a proxy tool that takes the apps' traffic,
the guest's packets are not taken with it: on the first Mac this ran on (13 November) a machine
"through my network" had no internet at all, and macOS's first-run setup hung waiting for Apple's
servers. Connections made by the helper itself go wherever any app's do.

With a proxy the machine is **fail-closed by construction**: its card is not attached to any
network of this Mac, names are resolved by the proxy and never by this Mac, and each connection is
carried through the proxy (SOCKS5 or HTTP CONNECT). Without one, names are resolved by this Mac,
and a name that resolves to this Mac (any address of its, public ones included) or to a network
it is on is refused, as is an address written as a name. That holds for connections the helper
makes itself. Where the Mac's network settings name a proxy, the connection is asked of that
proxy by name, and where the proxy then connects is its decision: a proxy tool that sends a
public name to an address of the local network takes a machine there as it takes Safari — a page
in a guest is kept from the Mac's local network by this Mac's rules only so far as the tool keeps
to them (docs/VM_NETWORK.md). A proxy set by a configuration file (PAC, WPAD) is not followed, and
the machine then has no network, with its row saying why. A machine with a proxy of its own has
no way to this Mac's network at all. **UDP (HTTP/3, WebRTC) goes through the proxy's own relay**
(SOCKS5 UDP ASSOCIATE) where the check before the start found the proxy carries it from the
address its pages leave from, and WebRTC then shows the proxy's address; with an HTTP proxy, a
proxy that does not carry UDP, or one whose UDP leaves from elsewhere, it does not leave at all —
QUIC falls back to TCP, WebRTC has no path — and the machine's row says so. Never around the
proxy. Without a proxy a machine's UDP goes out as this Mac's own, as its TCP does — not while
the Mac's network settings name a proxy. DNS and the time are answered by Lumen and never leave.
Manual macOS updates use the same network route as other requests from the machine. Guest tools turn off automatic downloads during base setup. Each existing machine updates its own disk. Updating the base supplies the new system to future clones.

Before each start the proxy is checked, as a profile's is: where it comes out, its time zone, and
whether it carries UDP. A machine whose proxy does not answer is not started. With "time zone and language follow the
proxy" the profile takes them from that check.

A proxy that goes down **while the machine runs**, or stops taking its user name and password,
leaves the machine with no internet — nothing goes past it — and since 17 November its row and
window say why (`VMNetworkTrouble.ownProxyUnreachable`, `ownProxyLogin`, `ownProxyNotUnderstood`):
the network counts the connections the proxy failed by its own fault, one after another, and the
helper names the trouble after four; a site the proxy says it cannot reach does not count. The first
connection the proxy carries again clears it. A password (or port) corrected in the Proxies section
is the machine's too — the machines whose proxy was that entry's take the edit, as the Safari
profiles do (`VMProfiles.follow`; until 17 November a machine kept its old copy until its editor was
saved again) — and takes at the machine's next start.

A proxy reached over TLS (`https://`) is not supported for machines yet; the editor does not offer
one, and `VMProfile.validate` refuses it. A proxy's "domains that go direct" are not applied in a
machine: nothing of a proxied machine goes direct.

### The guest's tools

While the base is set up, its window has a panel beside macOS's screen: what to press on each of
the setup's screens, the choices that matter in orange (no Apple ID, no FileVault, a password made
up for the machine, then Install Lumen Tools) — the app sends it as `texts["guide"]`, lines of
`# ` a title, `! ` a step that matters, `> ` a note. People chose what made a poor base with one
line above the screen to go by (14 November); how the base connects to the internet during its
setup does not matter to the machines, and the guide says so.

`Resources/VMGuest/` is put into the folder the base shares with the app — each file's bytes in a
new file, not a copy of the file: a copy keeps extended attributes, and a Lumen downloaded from the
internet may carry the download's quarantine on them, on which macOS in the machine would refuse
to run the installer or ask about it — and the person runs `Install Lumen Tools.command` there once
(it refuses to run on anything but a virtual Mac). Opened from Terminal it is the same:
`sh "/Volumes/My Shared Files/install.sh"`. It:

- first, before it changes anything or asks for the password, stops on the two choices of macOS's
  setup that make a poor base, and says in English and Russian what to do (tools 9): an Apple ID
  signed in (it would be in every machine made from this one — `MobileMeAccounts`), FileVault on
  (no machine could sign in by itself — `fdesetup isactive`);
- turns on automatic sign-in for the account the person made;
- turns off sleep, the screen saver's lock and automatic macOS updates;
- installs `lumen-guest.sh` as the root LaunchDaemon `io.lumenbrowser.guest`;
- writes `lumen-status.env` into the shared folder and shuts the machine down.

Every profile's machine is a clone of that system, so it has the daemon. At each start the daemon
reads `lumen-settings.env` from the shared folder — `KEY=value` lines, read as text, each value
checked against the characters it may have, **never run** — and applies the time zone, the
language and region (for the signed-in account), the computer's name; opens Safari (on the
profile's start page, if it has one); writes back which macOS and Safari this is; then waits for a
file named `lumen-shutdown`, which it answers by quitting Safari and shutting macOS down.

As it goes it says which step it is at (tools 13), in the status file: `LUMEN_STAGE` is `signin`
from its first word (it waits for the person's session), then `locale` (the language and region,
the keyboard), `look` (the appearance and accent, the clock and week, the scroll bars, the Dock),
`wallpaper` (Lumen's picture, when the profile has it), `safari` and `ready`. Once this start's
settings are in — the language and region written for the signed-in person, the first picture set
and the four seconds the desktop is given — it names them (`LUMEN_READY_REVISION`, this start's
`LUMEN_REVISION`), **before** it opens Safari, which then starts in them; not after the picture's
later looks. `LUMEN_APPLIED_REVISION` is written after Safari was opened, as before. The machine's
window keeps its screen behind a cover until then ("The start's cover" below). An older guest reports the steps its running helper supports.
The inspector shows the last reported version while the machine is off.
During startup it waits for the guest before suggesting an update.
During a run Lumen checks the status and installation receipt every two seconds.
After 90 seconds without a valid version, the inspector offers a confirmed restart
and keeps checking. Hover over the waiting message to see the last known version.
A fresh report restores the normal controls automatically.
Only a resumed machine can reuse a report from before this launch.

Afterwards it waits for Lumen's word (every two seconds): the request to shut down, and — for a
machine with "Screen off while hidden" (tools 14) — `lumen-screen-sleep`, which the helper leaves
while the machine's window has been out of sight for a while: the display is put to sleep while
it is there and woken once it is gone, and `LUMEN_SCREEN_SLEEP` says what came of it ("How smooth
a machine is" below). On a normal cold start an older helper picks up the new version automatically.
If the base system reports older Lumen Tools, a reminder in the Profiles window links to the instructions and opens the base. For tools 7 and later, Finder can open the read-only folder at `/var/run/lumen-tools/Lumen Tools` and run **Update Lumen Tools**. If the guest asks whether Terminal can access the network volume, allow it and enter the guest administrator password. The updater records the installed version separately from the running daemon. Lumen reads it after the base shuts down and clears the reminder for the current tools.

Each existing machine has its own disk. Tools 22 checks for a newer helper on a full boot,
after waking from saved state, and on request from the inspector. A failed check is retried
after sign-in. On a full boot the new helper takes over before applying settings. In a live
session it installs on disk and the inspector offers a confirmed full restart, preserving
the open session until the user chooses to restart.

Tools 7–21 can miss the update when guest macOS denies background reads on the tools volume.
Choose **Show instructions** in the running machine’s inspector. The instructions stay beside the
guest. In guest Finder press ⇧⌘G, enter `/var/run/lumen-tools`, and double-click **Update Lumen Tools**.
Allow Terminal access to the volume if requested and use the guest administrator password.
The installer records the installed version separately from the running one. Save work and
choose **Restart machine** in the inspector. Tools 2–6 check at a full boot. Tools 1 requires
the original installation procedure.

Before all that — at the start, before the automatic sign-in — it marks macOS's panes for a new
Mac as seen for the person who signs in by themselves (`com.apple.SetupAssistant`: `DidSee…`,
`LastSeen…` with this macOS's version and build; tools 8). Every profile's machine is a Mac its
macOS has never seen, a hardware identity of its own, and at its first sign-in macOS showed them
again — on recent macOS its "Welcome" screen, whose "Get Started" did not answer a click in a client's
machine (14 November). The person saw them all in the base's setup. Not measured on a Mac yet:
which of the keys that screen reads.

Shut Down in the app (or closing the machine's window) asks that way first — no question on the
guest's screen — then presses the virtual power button after 20 seconds, and ends the machine after
a minute.

The shared folder is where macOS mounts it (`/Volumes/My Shared Files`), and the script takes a
folder for it only if a volume is mounted there or Lumen's settings are in it — not a folder of
that name a start cut short left behind, which it would otherwise write its status into and so
keep there, with the real share mounted beside it under another name from then on. Where macOS
has not mounted the share after 25 seconds the script mounts it itself; a copy of the script that
a newer one takes the place of hands the folder it found on (tools 6).

The shared folder is writable from inside the machine — by any process of the person's there,
not only by root — and the daemon runs as root, so it treats what is in the folder as the
person's (tools 7):

- The host authorizes updates through its read-only tools volume
  (`VMLibrary.MachineFiles.tools`, virtio-fs tag `io.lumenbrowser.tools`).
  Tools 22 first tries to read the script there. When macOS denies background reads, the
  daemon checks a bounded copy against a SHA-256 marker on that mounted volume. The host
  replaces obsolete markers before launch. The guest hashes the exact bytes it stages in a
  private file, rejects links and special files, and checks the script syntax and version
  before atomic replacement. A marker in the writable share has no authority. Tools 2–6
  historically accepted the shared copy directly until they upgraded.
- What the daemon keeps for itself — the desktop pictures, what the system said — is in
  `/Library/Application Support/Lumen`, a folder of root's (755), not in `/Users/Shared`, which
  anyone can write. Files are made with `mktemp` and moved into place.
- The picture in the shared folder is read as the signed-in person (a link there to a file only
  root may read does not become a picture anyone may read), at most 64 MB, and taken only if its
  checksum is the one it had when it was looked at. A link in the picture's or the settings'
  place is not read.
- The status file is written to a new file in the shared folder and moved into place: a link left
  in its place is replaced, not written through or followed into a folder.

On the Mac's side the app reads what the guest writes there (its status, the picture's marker)
with `VMShareFile`: no link followed, no pipe waited on, a regular file of a few kilobytes at
most, off the main thread; anything else is ignored and logged by its kind.

## A machine's settings

| | |
|---|---|
| Name, note, colour in the list | the app's own |
| Proxy | every connection of the machine through it; or none: this Mac's connection |
| Blocked sites | names the machine's network answers "no such name" for — the whole macOS, not Safari alone |
| Network card address | the machine's own (MAC), random when it is made; may be written or drawn anew |
| Time zone, language | New machines use the country of the connection by default. At startup Lumen looks up the exit of the selected proxy or, for a direct connection, this Mac’s internet exit (including its VPN). If the lookup is unavailable, the machine starts with its previous settings. The editor also offers manual settings and, for a direct connection, this Mac’s time zone with the guest’s current language. |
| Region | with a language set by hand: the country whose formats the system uses ("en" in "DE": English as in Germany) |
| Clock, first day of the week | 12 or 24 hours; Monday, Sunday or Saturday; or as the region has them |
| Screen | a real Mac's, at its default size or at "More Space"; external displays |
| Memory | 3, 4, 6 or 8 GB, and 12 or 16 where the Mac keeps 8 for itself. A new machine gets what the Mac can spare (`VMRequirements.recommendedMemoryGB`: 8 on a Mac with 24 GB or more, 6 with 16, 4 below); with 4, macOS in it stutters once a few pages are open, and the editor says so |
| Processor | as a Mac (8 cores — what a page of any Mac of today sees), or 4 or 6: lighter on this Mac, and fewer than a Mac has |
| Sound | heard on this Mac, or not (the machine keeps its speakers either way) |
| Appearance | light, dark or auto: what a page reads as `prefers-color-scheme` |
| Accent colour | macOS's nine; a new machine gets one at random, as Macs differ in theirs |
| Computer's name | as Sharing shows it |
| Scroll bars | while scrolling, always, or by the pointing device. Left to the system a machine's always show — its pointer is a mouse to macOS — and take a strip of every page's width, which a page can measure and no MacBook has; a new machine with a MacBook's screen gets "while scrolling" |
| Keyboard layout | the base's, as chosen in its setup and the same in every machine; by the machine's language (`VMKeyboardLayout`: U.S., British, German, French, Spanish and Russian where the country's own is known for certain, the plain Latin "ABC" for other Latin-letter languages and countries, the base's left for the rest); or one of them by name. A new machine gets "by the language" |
| Dock | bottom, left or right; always shown or hiding; small, medium or large. What it leaves of the screen is what a page is told is free (`screen.availWidth`, `availHeight`) |
| Wallpaper | Lumen's eclipse, drawn by the app for the machine's screen pixel for pixel (`VMWallpaper`; no picture is carried in the app); or the picture left as it is in the machine |
| At start | Safari opened or not; its start page, and up to five more, each in a tab; the window full screen |
| Instant wake | off unless chosen. Closing the machine keeps it as it is, and opening it brings it back in seconds ("Instant wake" below). Such a machine has no sound |
| Browser mode | off unless chosen. The machine is shown as a browser: Safari over its whole screen, the menu bar and the Dock out of sight ("Browser mode" below) |
| Screen off while hidden | off unless chosen. Once the machine's window has been out of sight for half a minute its display sleeps, and wakes when the window is seen again; pages in it are hidden meanwhile ("How smooth a machine is" below) |

Those of the guest's own system are applied in it by the boot script and need **tools 2** (the
wallpaper: tools 3; the region's clock and week, the scroll bars, the Dock and the pages after
the first: tools 5; the keyboard: tools 10; the display's sleep while the window is hidden:
tools 14, `VMGuestTools.version`); a base set up with tools 1 says so in the list and in the
editor. Updating the base affects future copies. Existing machines follow the update
procedure above.

The wallpaper is a PNG the app leaves in the shared folder (`lumen-wallpaper.png`) at a machine's
start, once for a screen size. The boot script copies it into the guest under a name made of its
checksum (macOS shows a changed file of the same name as the old one) and sets it in the person's
session by the system's own call (`NSWorkspace`, from `osascript` — no other app is told to do
it, so nothing asks for a permission). It is set at sign-in and looked at again about 10, 20, 40
and 80 seconds later (tools 4): a machine at its first start is a Mac the system has not seen,
and what it settles on for the desktop can come after the picture was set. After that it is left
alone for good — a person who then chooses another in the machine keeps theirs. What came of it
is said back in the status file (`LUMEN_WALLPAPER_STATE`, and `LUMEN_WALLPAPER_NOTE` with the
system's words for a failure), which the app reads while the machine runs: a picture that was
not set is said in the machine's row, and so is a machine made with the first tools, whose boot
script takes no newer one.

### What the base's region leaves behind, and what the system has (tools 10)

A machine whose language follows its proxy is given the language and the locale. Three things of
the base's region stayed behind that, found by reading the script against what macOS keeps (not
on a machine: none could be run here):

- **The keyboard's layouts** (`com.apple.HIToolbox`) are the person's, chosen in macOS's setup: a
  base set up in Russian gave every machine a Russian layout, whatever its language. The setting
  above writes them (`AppleEnabledInputSources`, `AppleSelectedInputSources`,
  `AppleInputSourceHistory`, `AppleCurrentKeyboardLayoutInputSourceID`) — once per choice, noted in
  the person's `io.lumenbrowser.guest`. The guest helper enables the requested sources in the signed-in
  session and verifies the active keyboard layout. If macOS cannot activate it yet, the saved choice
  takes effect at the next login and the row reports `LUMEN_KEYBOARD_STATE=next`.
- **What macOS wrote down for the old region**: its units and temperature scale
  (`AppleMeasurementUnits`, `AppleMetricUnits`, `AppleTemperatureUnit`), its own formats of dates
  and numbers (`AppleICU…`), its clock and week. With only `AppleLocale` changed they stood: a
  machine in the United States with centimetres and Celsius. They are removed once for each locale
  a machine is given (noted the same way), as System Settings does when the region is changed;
  the profile's own clock and week are written after, and what the person changes in the machine
  afterwards is kept.
- **Whether macOS took it at all** was assumed. The script now reads the time zone
  (`/etc/localtime`), the person's first language and their locale back from the system into the
  status file (`LUMEN_TIMEZONE_NOW`, `LUMEN_LANGUAGE_NOW`, `LUMEN_LOCALE_NOW`), and the app
  compares them with what it asked for (`VMGuestStatus.differences(from:)` — only once the script
  says it applied these very settings): a difference is said in the machine's row.

What was looked at and needs nothing: the network (no DNS query or IPv6 leaves, UDP only through
the proxy's relay, by
`docs/VM_NETWORK.md`), where the time zone and language come from (the proxy's exit, looked up
anew at every start, not the last check in the list), the clock (the host's; automatic time zone
is switched off). The layouts' numbers and names are macOS's own, as known; that a machine takes
them, and the units, is to be seen on a Mac.

## Instant wake

A machine's start is its macOS's: half a minute to the desktop, and everything in it closed when
it was shut down. With **instant wake** on (a profile's setting, off unless chosen) closing the
machine *saves* it instead — its memory, as Apple's framework writes it
(`VZVirtualMachine.saveMachineStateTo`, macOS 14) — and its next start brings that back
(`restoreMachineStateFrom`, then `resume`): the same pages, the same place, in seconds.

What holds it together, in `MachineRunner` and `VMSavedState`:

- **A state is one disk's, at one moment.** A machine's memory, woken on a disk that has gone on
  without it, would write what it remembers over what is there. So the state is used by the next
  start or removed by it, and removed *before* the machine runs again, taken or not; and beside
  it lies a note (`state.json`) of the disk as it was left when the machine had stopped after the
  save — its length and the time of its last write. A disk that is not exactly that is not this
  state's (`VMWakeRefusal.stale`), and the machine starts anew, as after a Mac lost power.
- **A state is one machine's.** The note carries the request's `stateStamp`: the hardware the
  framework is told of (processors, memory, screen, network card) and the revision of the settings
  the machine's macOS starts with. Anything of them changed — more memory, another language, a
  proxy that came out in another time zone — and the machine starts anew (`.changed`), so that
  the change takes; the row says why. What is this Mac's side only (the name, what is blocked,
  the proxy's address) is not in the stamp.
- **What can be saved.** The framework saves a Mac's own trackpad and keyboard, a disk, a network
  card and shared folders — and refuses a machine with sound, with the framework's source of
  random numbers, or with the USB pointer (`validateSaveRestoreSupport`). A machine with instant
  wake is made without them (`MachineConfiguration`): it is **silent**, which the setting says. A
  machine the framework still refuses is shut down when closed, as before, and the row says so
  (`.unsupported`).
- **If a save fails**, the helper attempts an orderly shutdown and tells the app
  (`notKept`). Unsaved work inside the guest can be lost. Check disk space when the row
  reports a shortage. A state without its matching note cannot be used.
- **Start Anew** asks for confirmation against the current pair of files. Declining,
  failing the app's launch checks or failing helper preparation leaves the pair in place.
  The helper checks file identity, size and modification time under the machine lock.
  A different pair needs fresh confirmation. Immediately before a cold start or resume,
  the helper invalidates the old note and removes the saved state. Failure to invalidate
  stops launch. Once invalidated, the old state cannot be recovered if macOS fails to start.
- **Closing during startup or wake.** Repeated requests share one 45-second deadline.
  Explicit shutdown takes priority. After a successful wake the helper performs the pending
  close. If [restore](https://developer.apple.com/documentation/virtualization/vzvirtualmachine/restoremachinestatefrom(url:completionhandler:))
  fails before resume while Close and Keep is pending, a matching state and note remain
  available for a retry. The row explains the failure. A later ordinary Open can still
  fall back to a cold start if macOS rejects the state again. The presence of both files
  alone cannot guarantee that macOS will accept them.
- **What macOS takes only at a start.** A keyboard layout whose live activation is pending or a change to browser mode's menu bar takes effect
  on the next login (the status says `LUMEN_KEYBOARD_STATE=next`,
  `LUMEN_MENU_BAR_STATE=next`), and a machine put to sleep is woken, never started. So while one of
  them waits, the row's Close is "Shut Down" and says why, and the window's close asks — shut down
  this once, or keep it as it is; Lock, Quit, this Mac's shutdown and the window's "Close and Keep"
  put it to sleep as always, and it waits on. A machine started anew has what the macOS before it
  wrote: a status file from before that start is not taken for one about the macOS running now
  (`VMGuestStatus.asOf`, by the file's time).
- **The network.** The guest's connections are this process's and end with it: woken, the guest
  finds them reset and opens new ones. What it still holds are the stand-in addresses its DNS was
  given for names; the network takes those back by the same addresses (`VMNetConfiguration.knownNames`,
  kept in the note — a machine's browsing, beside its memory, which holds the same and more).
- **The clock.** A woken machine has the clock of the moment it was put to sleep. The helper
  leaves a word in the shared folder (`lumen-woke`), and the boot script — which went on where it
  was — asks for the time then (`sntp -sS`, tools 11); the machine's network answers every such
  question with this Mac's clock, and nothing leaves (docs/VM_NETWORK.md).

A sleeping machine takes about as much disk as it has memory. Lock, Quit and this Mac's own
shutdown put such a machine to sleep too — faster than shutting it down.

Not run on a Mac: that the framework takes this set of devices (it is the set other tools use
for it), how long a save and a wake take, that `sntp` sets the clock as written, and how far a
machine's clock falls behind while the Mac sleeps (reasoned from the machine standing still with
it; the word left at the Mac's wake costs nothing where it does not).

## Browser mode

A machine is a Mac in a window: a desktop, a Dock, a menu bar, Safari somewhere in it. In
**browser mode** (a profile's setting, off unless chosen) it is shown as a browser:

- its macOS keeps the menu bar and the Dock out of sight (`_HIHideMenuBar`, the Dock's hiding;
  tools 11 — noted beside the person's settings, so that a machine no longer shown so gets them
  back), and Safari is opened whatever else the profile says. The menu bar takes it at the next
  sign-in, which the status says (`LUMEN_MENU_BAR_STATE=next`, tools 12): with instant wake the
  machine is shut down once for it, as for a keyboard layout;
- when the boot script says it has opened Safari (the status file), the helper presses
  Control-Command-F on the machine's own keyboard — events made for the machine's view, as a
  person's are; nothing in the guest is asked for a permission — which puts Safari over the
  machine's whole screen;
- until then the machine's screen is behind the start's cover (below): its settings are in
  place, then Safari is put over the machine's whole screen with its own keys, and then the
  person is let in — the sign-in and the desktop are not what the person opened.

With instant wake a machine in browser mode opens as a browser window in seconds, with no cover:
it is as it was closed. "Safari Full Screen (in the Machine)" in the row's menu and "Full Screen
in the Machine" in the window's press the same key again — for a Safari that was not in front
when it was pressed, or to leave full screen.

Not run on a Mac: that the machine's view takes events made here as it takes a person's, and how
the menu bar's setting reads on the newest macOS. The key is a toggle: a Safari that macOS
itself brought back full screen would leave it; the menu's command puts it back.

## The start's cover

A machine's macOS shows its desktop well before the boot script has made it the profile's, and
what the person opened in that time stayed as it was: Safari clicked at once was in the base's
language for good, and the language, the Dock and the picture changed under the person's hands
(the owner, 15 November). So from the start of a profile's machine its window shows a cover over
the machine's screen, and lets nobody in until the guest says this start's settings are in.

- **The look** (`Sources/MachineCover`, the owner approved it on 15 November): the machine's own
  eclipse — the wallpaper's numbers, line for line, so that the horizon stays where it is as the
  cover fades into a desktop with Lumen's picture —, a bead of light gliding along the horizon and
  the haze over it breathing, "Setting up the machine", the profile's name, the step in words
  ("Starting macOS…", "Signing in…", "Setting the language and region…", "Setting up the look…",
  "Setting the wallpaper…", "Almost ready…") and six thin dashes for the steps. Under Reduce
  Motion — macOS's, or the app's own animations turned off (`VMHelperRequest.reducesMotion`) —
  nothing glides or breathes and the words only cross-fade. VoiceOver reads the name and the step.
  The light is images made once per window size and moved on the GPU: a frame changes only
  opacities and the glint's turn. `design/prototypes/vm-cover.html` is the same, frame for frame,
  and `design/tools/record_vm_cover.mjs` records it.
- **Who says when** (`VMStartCover.state`, unit-tested): the helper reads the guest's status file
  itself, once a second, off its main thread and as a file of the guest's (`VMShareFile`). The
  helper owns the machine's files and knows the moment its macOS started — a status written
  before it belongs to the previous boot. The app reads the report separately every two
  seconds for the inspector. The helper compares with this start's settings
  (`VMHelperRequest.settingsRevision`): tools 13 name them as ready before Safari is opened
  (`LUMEN_READY_REVISION`); an older script, which says no steps, names them as applied once it
  has opened Safari (`LUMEN_APPLIED_REVISION`). A machine shown as a browser waits for Safari.
- **Nothing reaches the guest** while it is up: the machine's view is hidden (a hidden view takes
  no event, and its tracking areas none), the screen's container is the window's first responder
  and takes every key and key equivalent, and the cover takes every click and scroll. The title
  bar's buttons, Shut Down in the window's menu and the app's commands work as ever; shutting down
  or putting the machine to sleep halts the cover where it is. A failed start is said as before.
- **Nobody is kept out**: "Taking longer than usual. Show the screen" after a minute; the cover
  goes by itself after two minutes without a word from the guest at this start, or three while
  its script says it is at work, and says so at the top of the window for eight seconds. The
  helper's log says when and why it went ("cover: …").
- **Not covered**: the base's window (its setup), and a machine woken as it was put to sleep —
  its state is tied to its settings, so changed settings start it anew, covered. A machine closed
  during its first start, before its settings were in, is covered as it wakes until they are.

Not run on a Mac: that a hidden `VZVirtualMachineView` leaves the machine's display as it is
(the framework draws the guest's screen into it; nothing of the guest's configuration depends on
it), and how long the steps take on a machine's first start.

## What machines have in common

Nothing of one machine's data, network or identity is another's. But every machine is a copy of
one base system, and this is what that means:

- **What was in the base when a machine was made is in the machine.** The account, its password,
  the system's settings — and whatever Safari in the base held. A site opened in the base leaves
  its cookies in every machine made after. The base is set up without a network for that reason
  too, and both the base's window and the list say not to browse in it. The account's password
  is kept in the machine for automatic sign-in (macOS's own `/etc/kcpassword`, which is
  obfuscated, not encrypted) and is in every machine: the setup's steps, the base's window and
  the installer ask for a password made up for the machine, not the Mac's or one used anywhere
  else. The installer gives it to `sudo` on standard input; `sysadminctl`, which reads it from no
  input, gets it as an argument for the moment it runs.
- **The same Mac, as far as a page can tell.** The same macOS and Safari, the same fonts, the same
  virtual GPU — as two Macs of one model and one macOS are the same to a page. What differs is
  what the profile sets: the screen, the time zone and language, the appearance and accent, and
  where the connection comes from. Whether the virtual GPU sets machines apart from real Macs as a
  class is not measured (below).
- **Without a proxy, the same address**: this Mac's.
- **Not shared**: disks (a clone's writes are its own), machine identifiers and serial numbers,
  network cards, the networks themselves (each machine's is its own, with nobody on it but the
  gateway — machines cannot reach each other), the folders they share with the app, the helper
  processes.

## On disk

```
<vault folder>/VirtualMachines/
  base.json               which macOS the base is, and how far its setup got
  base/                   disk.img, aux.img, hardware-model.bin, machine-id.bin, share/
  machines/<profile id>/  the same, per profile: the disk a clone of the base's; window.json,
                          where its window was last put
  downloads/              Apple's restore image while it is fetched (removed after the installation)
```

**The disks are not encrypted by the vault.** They are tens of gigabytes that the guest's macOS
writes all the time; sealing them as a profile's data is sealed would mean decrypting and
re-encrypting gigabytes at every start and stop. What protects them is what protects a Mac's disk:
FileVault on this Mac. The interface says so under the machines' list, and the Help topic does.
The profiles' own settings — names, proxies with their passwords — are in the vault (`vms.bin`,
encrypted like the proxy list), and are not readable while it is locked. The folder is left out of
Time Machine.

Lock and Quit shut the machines down first (`VMCenter.stopAll`) and wait for them.

The normal deadline is 75 seconds, followed by up to 12 seconds for forced termination.
Only an ordinary Quit can wait longer for a guest that is still writing. After 40 seconds
each guest gets an independent background sampler. Every four seconds it checks the
nonempty state file's length and modification time. The first observation is a baseline.
After the normal deadline, a change within the last 30 seconds buys more time, with a
four-minute ceiling from the start of the wait (checked every two seconds). The last exit
still wakes the app immediately. Setup and stalled guests get no extension. Lock, an
immediate update, logout and power-off keep the normal deadline. A Lock or logout joining
an ordinary Quit withdraws the extension at the next check. A write is only a reason to
wait. The helper still has to finish and commit the matching state metadata.

With an isolated VM-enabled SettingsCheck build, run `scripts/check_vm_save_timeout.py
--app <app> --model <test-hardware-model>` once normally and once with `--late-save`.
These use a disposable guest, with no installed OS or network. The first case suspends
its helper during a save until timeout. The second delays a real save, repeats the close
and allows completion after the normal deadline, then wakes the saved machine. Neither
case measures physical disk throughput or shuts down the host.

A machine's disk is deleted by one path, `VMCenter.deleteMachineBecauseThePersonAsked`, called only
from the machines' own Delete confirmation (`scripts/check_deletion_paths.py` holds the code to
it), never while the machine runs. Removing the base system (⋯) leaves the machines: each has its
disk.

Machines are this Mac's: not synced, not in a profile's export, and not reachable through the
automation API yet.

## How smooth a machine is

A guest's macOS is drawn by Apple's paravirtual graphics and is not as smooth as the Mac's own;
what was in this app's hands, and was found slowing a machine on a person's Mac (13 November):

- **Memory.** With 4 GB, macOS with Safari is short of memory once a few pages are open, and
  works from its disk. A new machine now gets what the Mac can spare, and the editor says when a
  machine has less.
- **The disk's "write this down now".** The framework's default answers each of the guest's
  flushes by making the Mac's drive empty its own cache (`F_FULLFSYNC`) — tens of milliseconds
  each, many times a second, with the guest standing still. The disk is attached with
  `synchronizationMode: .fsync` instead. What is given up: if the Mac loses power — not if the
  app or the machine ends — the guest's last seconds of writes may not be on the drive.
- **App Nap.** macOS rests a process whose window is covered; the guest's processors are that
  process's. The helper holds an activity (`userInitiatedAllowingIdleSystemSleep`) for as long as
  it runs; the Mac may still sleep when idle.
- **A machine's first start** is slower than its later ones: to its macOS it is a Mac it has not
  seen, and it rebuilds what it keeps per Mac. Spotlight's index is off in machines (the tools).

Not measured: how much each of these is worth on a given Mac.

### What a machine costs this Mac while nobody looks at it

The owner, 16 November: one running machine — "Virtual Machine Service" (where the guest's
processors run) about 57 % of a core, WindowServer 35 %, and two of Apple's paravirtual graphics
processes 13 % and 5 %. A guest draws its screen whether anyone sees the window or not: its pages
animate, its window server composes them, the virtual graphics card does that work on this Mac's,
and a visible window is composed again by this Mac's WindowServer. Most of that is the price of a
Mac shown at a real Mac's resolution, which a page reads and which stays (`VMDisplay`). What was
in this app's hands:

- **Timer precision only while the window is in sight.** The helper asked for the highest timer
  and I/O precision (`latencyCritical`, which keeps macOS from gathering a process's wake-ups
  together) for as long as it ran. It now holds that only while the machine's window is in sight
  (AppKit's occlusion state: not minimised, covered, on another desktop, or behind this Mac's
  sleeping or locked screen) — someone may be at the machine then, and its pointer and pages
  answer at once. Out of sight it keeps the activity that holds App Nap off, so the guest runs on
  as before, and its wake-ups may be gathered with this Mac's others. Nothing in the guest
  changes. Inferred, not measured: how far the framework's own process (Virtual Machine Service)
  follows the helper's precision; the helper's own wake-ups (its network, its two-second count of
  the traffic, which now has half a second of tolerance) may be gathered from then on.
- **Screen off while hidden** (a machine's setting, off unless chosen, `VMScreenSleep`). Once the
  window has been out of sight for 30 seconds, the helper leaves a word in the shared folder
  (`lumen-screen-sleep`); the boot script (tools 14) puts the display to sleep while it is there
  (`pmset displaysleepnow`), as a Mac's display sleeps, and wakes it when the window is seen again
  and the word is gone — by a person's activity said to the system (`caffeinate -u`), so that no
  key or click reaches anything in the machine; it looks every second while the display sleeps.
  A display asleep draws nothing, nor do the pages in it, which are hidden meanwhile — as on a
  Mac whose display slept, and a page can see that (`document.visibilityState`): that is why it
  is the person's choice and not the rule. Not where the person's screen lock is on: waking would
  ask for the account's password, so the script first asks the system
  (`sysadminctl -screenLock status`, as the person) and puts the display to sleep only when it says
  the lock is off — which the installer has set since tools 1. Otherwise the display stays on, the
  status says so (`LUMEN_SCREEN_SLEEP=locks`, with the system's words), the helper's log too, the
  machine is not asked again while it runs, and the editor says it under the setting. Not while
  the start's cover is up, nor while the machine is being woken or closed: looked at again 30
  seconds later. A machine put to sleep (instant wake) with its display asleep has it woken as it
  wakes: the helper takes the word away at every start. A machine woken from a state saved under
  tools 13 runs that script until its next real start, and its display is left as it is.
- **The app's rows** are told of a machine's traffic once per count, and only when something
  changed, not once for each of six fields every two seconds.

Looked at, and left as it is (Apple's documentation, read 16 November; what it does not say is
said so):

- **Memory balloon** (`VZVirtioTraditionalMemoryBalloonDevice`). The machine has one, and nothing
  ever sets its target, so the guest keeps all its memory — as before. Apple documents the device
  as asking the guest to give pages back when the target is lowered, "if the guest complies"; it
  does not say whether macOS as a guest does, and no source found says either way. Lowering the
  target would also shrink what the guest has, which a page can come to notice; not done.
- **The disk's caching** (`cachingMode`): `.automatic` stays. `.uncached` would keep the disk's
  blocks out of this Mac's file cache (memory it frees at once when asked anyway) at the price of
  reads the guest's own cache misses; unmeasured, so unchanged. Its synchronisation is `.fsync`
  since 13 November (above).
- **Sound.** The machine keeps its speakers and microphone either way: a page can read which audio
  devices a Mac has. With "Sound from the machine" off they are connected to nothing on this Mac.
  (Apple's sample for macOS guests, macOS 27, has a sound device and calls
  `validateSaveRestoreSupport` with it; whether instant wake still needs a silent machine on newer
  macOS is to be tried on a Mac.)
- **The source of random numbers** (`VZVirtioEntropyDevice`) and the second pointer cost nothing
  while nothing asks them; no console device is attached.
- **Processors.** An idle virtual processor waits without taking this Mac's time; more of them
  cost little while the guest idles. A page reads the count (`navigator.hardwareConcurrency`):
  "As a Mac (8 cores)" stays the default, and 4 or 6 are the person's choice.
- **The screen** (its size, pixels per inch) is what a page reads, and stays the profile's, whatever
  it costs to draw. The window scales the picture and never changes it
  (`automaticallyReconfiguresDisplay` off).
- **The guest's background work.** The tools turn off the Spotlight index, sleep, the screen lock
  and automatic updates; the base's
  setup guide has Location, analytics, Screen Time and Siri off and no Apple ID, so iCloud, Photos'
  and Game Center's work has nothing to do. Nothing else is turned off: what remains is macOS as
  any Mac runs it, and the work in a machine is mostly its pages.
- **The boot script's own look** at the shared folder every two seconds (a few file lookups) and
  the network's: event-driven, with nothing to do while the guest is quiet.

What to look at on a Mac (Activity Monitor, the CPU tab, with "% CPU", "Idle Wake Ups" and, in
the Energy tab, "Energy Impact" shown; a machine started, a page with animation open in it, and
left a minute to settle):

1. The machine's window in sight: note "Virtual Machine Service", "LumenVM", WindowServer and the
   `com.apple.gpusw…Paravirtualized…` processes. Then minimise the window and wait a minute: with
   this version, LumenVM's (and perhaps Virtual Machine Service's) Idle Wake Ups go down;
   WindowServer goes down as for any hidden window. Bring the window back: the machine answers the
   pointer and the keys at once, as before.
2. Turn "Screen off while hidden" on for the machine (it takes at its next start), start it, open
   the same page, minimise the window and wait a minute: Virtual Machine Service and the
   paravirtual graphics processes should fall well below what they were in 1 with the window
   minimised; the helper's log says "screen: … the machine's display is put to sleep" and then
   "the guest says its display is asleep". Bring the window back: the machine's screen is there in
   a second or two, as it was; the log says it was woken. If the log says the screen lock is on,
   the machine's lock is not off (System Settings → Lock Screen in the machine).
3. With two machines open and one of them behind the other's window for a minute, the same as 2 for
   the one behind.

## The download

`VMImageFetch` (BrowserCore) fetches the restore image in chunks of 32 MB, six at a time, each a
`Range` request on a URLSession of its own: one session would carry them all on one HTTP/2
connection, which is no faster than one request. The partial file has the whole length from the
start; a chunk counts only when every byte of it was written, and the chunks that are here are
kept in `restore.json` (`VMChunkMap`, runs of indexes), written at most once a second and at once
at a pause. The setup shows what the chunks that are here come to, not the partial file's length.

- The first request asks for the first chunk; its answer says the file's length and its validator
  (a strong `ETag`, else `Last-Modified`). Every other chunk is asked for under `If-Range`: a file
  Apple replaced meanwhile comes back whole (200), and the download starts over (twice at most,
  then it says so) rather than glue two files together.
- A download of one stream from before (no chunk map) counts the chunks its partial file holds
  whole.
- A server that answers the first request with 200 has no ranges: the whole file comes in one
  stream, which starts over if it breaks.
- A chunk that does not come whole is asked for again after a moment; a network that brings
  nothing again and again is given up on, with what is here kept. A server's own trouble (5xx,
  408, 429) is tried again; any other refusal is said.
- **A network that drops** (Wi-Fi gone, a VPN reconnecting) fails nothing: the requests wait for the
  connection. After eight seconds without a byte the setup says it is waiting for the network — no
  speed, no time left (`VMImageFetch.Progress.stalled`) — and goes on by itself once bytes come
  again. (It used to show the last speed and time left for as long as the wait lasted.)
- **A download that stopped** is said by what stopped it (`VMDownloadFailure`): a full disk (what
  was fetched is kept: free room, then Continue), the network, Apple's refusal (with the other way to
  the file), anything else — the system's words or the server's status under them as the technical
  detail, never alone.
- The connections go the way any app's do on this Mac — its VPN, its system proxy.

### A file the person has

"I have the file…" opens a file panel for an `.ipsw`. `VMImageImport.problem` first tells, without
Apple, what is no restore image (not a file, smaller than 1 GB, not a ZIP archive — every `.ipsw`
is one). Then the helper loads it as the installer would (`inspect`, a `catalog` event with the
file's macOS and build) and says whether it runs in a virtual machine on this Mac; Apple's
installer verifies it again as it installs. It is then cloned into the download's place where the
volume can (APFS, the same volume: no room taken, at once) and copied otherwise — into a file of
its own (`restore.ipsw.importing`), put in the image's place only when whole, the room checked
first. A paused download of Lumen's own is set aside only then. The person's file is never moved
or changed; the copy is removed with the downloaded image once the base is set up. A copy can be
called off (Cancel) and leaves things as they were.

`Tests/BrowserCoreTests/VMImageImportTests.swift`: what is no restore image said before Apple is
asked, the file copied into the image's place with the person's own left as it was, a clone or a
copy the same, a paused download set aside only once the file is whole (and kept when the copy is
called off), a file that is not there.

## What is not measured, and what does not work

- **How a machine looks to a site that studies the device.** Safari in the guest is real and
  nothing is injected, but the guest's graphics are Apple's paravirtual GPU, not a Mac's own.
  **WebGL, measured** (the owner, 14 November, browserleaks.com/webgl in a machine's Safari 27.2
  and in the same Mac's own Safari 27.2): the unmasked renderer is "Apple GPU" in both — Safari
  names no graphics card to a page —, every limit shown is the same, and so are the report's hash
  (97C494A4D0C794F1C38D869698CD4F4A) and the drawn image's (52497E308A4259F66BF07A8977E40D65).
  By WebGL a machine is that Mac. **Not measured**: WebGPU, the 2D canvas, audio, timing — no
  claim is made of them, and "cannot be told from a Mac" is not said.
- **No camera.** A guest has no camera device; a site that asks for one finds none.
- **UDP through a proxy**: only a SOCKS5 proxy that carries UDP from its pages' address (checked
  before every start); with any other proxy a site that needs WebRTC media or HTTP/3 will not have
  them in the machine. A macOS guest's own QUIC and WebRTC through a real provider's relay are
  checked on a Mac (detectme.pro, browserleaks.com/webrtc, cloudflare-quic.com), not in CI.
- **Manual macOS updates** can be checked and installed in System Settings → General → Software Update
  inside each machine. Apple determines which versions are available to that virtual Mac.
- **Two machines at once**, and Apple silicon only. A sandboxed build has no machines.
- **Apple's license** allows macOS in virtual machines on Apple hardware for development, testing
  and personal non-commercial use (macOS SLA, the section on virtualization). The Help topic says so.

## Building and checking

```
VM=1 SANDBOX=0 scripts/build-app.sh    # the helper beside the app's executable, the tools in Resources
VM=check scripts/build-app.sh          # builds the helper and starts it once (CI); the app is as without it
```

`VM=1` signs `LumenVM` under the identifier `<bundle id>.VirtualMachine` with
`Resources/LumenVM.entitlements`, reads the signature back (the right is there; no keychain
entitlement, no relaxation, no `get-task-allow`), and starts it once (`--check`). The virtualization
right is not a restricted entitlement: a Developer ID signature carries it without a provisioning
profile. `scripts/release.sh` passes `VM` through to the build.

What is checked where:

- `Tests/BrowserCoreTests/VirtualMachineTests.swift` (Linux and macOS): the profile list's format
  and its tolerance of a later version's, validation, the download's decisions for every answer a
  server gives, the settings file's text and what it refuses, the helper protocol's round trip.
- `Tests/BrowserCoreTests/VMFailureTests.swift` (Linux and macOS): the kind of a failure for each
  of the system's errors the app has words for, a full disk found under another error, the
  helper's own failures, the events that carry them, and the room a start needs — on a volume
  that clones and on one that cannot; and where a machine's window opens (`VMWindowPlacement`):
  where it was left, and not at a place that is no longer one. The self-test checks that every kind has its words in the
  interface's language, and the start's proxy check against its loopback proxies (one tunnel, the
  UDP found and the machine's UDP through the proxy, a proxy that refuses UDP ASSOCIATE leaving it
  off; a rejected login said as that). The UI snapshots draw the list's rows saying each of
  these (`vm-list-states`: running, asleep, a rejected login, a full disk, Apple's limit with the
  system's words under Lumen's, a machine shut down instead of kept).
- `Tests/BrowserCoreTests/VMImageFetchTests.swift` (Linux and macOS): **the download itself**,
  against a file server on loopback that speaks ranges as Apple's does and can be told to be
  worse: the file whole over several connections (and no more than it was given), a file smaller
  than a chunk, a paused download going on with only the chunks it did not have, a download of
  one stream from before taken up at its whole chunks, a file replaced between two runs started
  over, a server without ranges given one stream, connections cut short taken up again, a refusal
  said, only https fetched. Each time the file byte for byte.
- `Tests/BrowserCoreTests/VMScreenSleepTests.swift` (Linux and macOS): when a hidden machine's
  display is put to sleep and woken — off unless chosen, never the base, half a minute out of
  sight, a glance away not enough, a busy machine looked at later, a screen lock that is on not
  asked again; and the boot script (`VMGuestScriptTests`) putting the display to sleep once for
  the word, waking it when the word goes, leaving it on behind a screen lock, and leaving it alone
  without the word, without a person signed in, or with a link in the word's place.
- `Tests/BrowserCoreTests/VMStartCoverTests.swift` (Linux and macOS): the start's cover — the
  steps and the ready settings read from the status, this start's settings only, a status from
  before the start, an older script, the limits, browser mode, which starts are covered. The UI
  snapshots draw the cover in both languages (`vm-cover-signin`, `vm-cover-look`,
  `vm-cover-longer`).
- `Tests/BrowserCoreTests/VMGuestScriptTests.swift` (Linux and macOS): **the boot script itself,
  run from its first line to the shutdown** by `/bin/sh`, with every command it calls by its full
  path replaced by one of the test's own that writes down how it was called (a command the script
  learns to call and the test has no word for fails the test), and every place it reads or writes
  a folder of the test's. What the app writes for a profile goes in; what the script would have
  done to a machine's macOS comes out command by command: each setting's command and its order
  before Safari is opened, what an unset setting leaves alone, a Dock that is not started again
  when nothing of it changed, the picture's later looks and its marker, a failure's words in the
  status, values that are not settings reaching no command (and running as none), nobody signed
  in, no settings file, and a newer script taking this one's place. What it cannot show is what
  macOS then does with those commands.
- `Tests/VMNetCoreTests` and `scripts/vmnet_interop.sh` (Linux): the network against the real
  Linux TCP stack.
- On a physical Apple Silicon Mac with an installed base, run
  `python3 scripts/vm_close_check.py --app /path/to/Lumen.app --base /path/to/VirtualMachines/base`.
  It clones a disposable guest, closes it during cold start and wake, and checks what boots next.
  It also tests a shutdown followed by another close and the manager disconnecting during launch.
  With the first helper running, a second launch of the same guest must report that it is in use.
  The check verifies the original guest's clipboard, settings, scripts, wallpaper and next wake.
  Each running helper holds its guest directory exclusively and shares a lock on the library until exit.
  A new guest also shares a lock on the base while cloning. The helper takes these locks before changing guest files.
- CI compiles the helper and starts its executable. Running the guest requires a physical Mac.

### First run on a Mac — what to look at

1. Add Virtual Machines: Apple is asked, the download shows its size, speed and time left; Pause
   and Continue go on from the same byte; quitting Lumen and opening it again goes on too.
2. The installation runs to the end and the base opens in a window; macOS's setup can be completed
   with this Mac's own connection.
3. "My Shared Files" is in the guest's Finder with Install Lumen Tools; it runs, signs in
   automatically after that, and shuts the machine down; the section then shows the machines' list.
4. A new machine with a proxy: its first start clones the base in seconds; the guest reaches the
   web only through the proxy (its address at a "what is my IP" page is the proxy's), the time zone
   and Safari's language are the proxy's country's.
5. The same machine with the proxy turned off at the provider: it is not started, and says why —
   what the check found (a wrong password in the proxy's entry reads as a rejected login, not as
   a proxy that does not answer).
6. Shut Down closes the guest within some seconds; Lock with a machine running waits for it.
7. "What sites see" in the machine's Safari, beside a real Mac's: the first measurement of the
   paravirtual GPU's fingerprint.
8. Instant wake on for a machine: its first start is the usual one; Close puts it to sleep in
   seconds ("asleep · opens at once" in its row, a `state.vzvmsave` beside its disk); Open brings
   it back as it was — the same pages — in seconds, its clock right within a few more, and pages
   load again. Change its memory and open it: it starts anew, and the row says why. A row that
   says the machine cannot be saved names the one thing to look into first: the helper's log
   line "wake: this machine cannot be saved". Open it and close its window at once, while it is
   still black: it is put to sleep again once awake ("asleep" in the row), not shut down, and
   the next Open brings it back as it was. On its first start with a new keyboard layout the row
   says the layout waits, its button is Shut Down, and the window's close asks; after that one
   shutdown the layout is in use.
9. Browser mode on: the machine's start is covered, and the cover goes when Safari is over the
   whole screen; "Safari Full Screen (in the Machine)" in the row's menu toggles it. If the
   cover goes and Safari is in a window, the machine's view did not take the key made for it.
10. "Network…" in a running machine's menu: hosts appear as pages load, with their counts;
    Block ends a host's connections at once and the page that needs it stops loading.
11. A new machine's first start: the cover names the steps as they come and goes when the
    language and region are in; Safari then opens in the machine's language, and a click, a
    scroll or a key on the cover before that does nothing in the machine. The helper's log says
    after how many seconds ("cover: the guest says this start's settings are in, after … s"). A
    machine at its sign-in window (no automatic sign-in) offers "Show the screen" after a minute.
12. A machine left open while the Mac sleeps for ten minutes: seconds after the Mac wakes, the
    clock in the machine's menu bar is this Mac's (the helper's log: "clock: this Mac woke from
    sleep…"). Without it the clock would stay behind until macOS in the machine next asked.
13. Move a machine's window to a second display and resize it; shut the machine down and start
    it again: the window opens there, at that size. Disconnect the display and start it: the
    window opens on the Mac's own screen as a new one does. Two machines moved apart once open
    apart from then on.
14. A machine with "Screen off while hidden", its window minimised for a minute: the helper's log
    says its display was put to sleep and the guest says it is asleep; Activity Monitor shows its
    Virtual Machine Service and the paravirtual graphics processes far lower than before the
    minute ("What a machine costs this Mac while nobody looks at it", steps 1–3). Brought back,
    the machine's screen is there in a second or two, nothing in it was clicked or typed into, and
    no password is asked. The same after this Mac's own screen was locked for a minute.

### Guest activity (guest tools 21)

The inspector requests a sample while the selected machine is running and its inspector window is visible. Each request has a fresh random identifier. The reader accepts only a bounded, matching reply. It waits up to 20 seconds for a matching reply and retries after two seconds on failure or five seconds on success. A reading older than 15 seconds is labelled while refreshing and expires after 35 seconds. One measurement already in progress can finish after the inspector closes. The last exchange in the shared directory cannot satisfy a new request.

The guest samples the second CPU interval from `iostat` over one second. It multiplies active, wired and physically compressed page counts from `vm_stat` by the reported page size. These categories describe the guest and should not be added together to estimate host usage. No process list is exchanged. The shared directory is writable by the guest, so these values are informational only.

The inspector distinguishes the installed version from the running one. For a manual check compare the inspector with Activity Monitor inside the guest, switch between machines, hide the window, sleep and resume. Delayed replies must never appear under another machine.

### Sending files and pausing clipboard exchange

While sending files into a VM, the title bar shows the current item and its percentage. Use the transfer menu to cancel. Completed files remain in the incoming folder. A normal cancellation removes the unfinished temporary copy. If some copies fail, retry sends only the failed positions in the original selection. Duplicate names get a suffix. Receiving files on the Mac continues to use the existing Finder flow.

The cancellable path checks for cancellation between bounded reads and before publishing the final name. A blocked filesystem call can delay cancellation. Abrupt helper termination may leave a hidden temporary file. No partial file is published under the requested name. For a manual check send two same-named files from different folders and a large third file, cancel during the third and inspect the guest folder. Check cancellation during shutdown separately.

A temporary guest pause during an asynchronous clipboard read no longer ends the polling task. Pending Mac offers still expire while paused. Test both directions with disposable text, switch windows and check pause, resume and a full shutdown. Automated tests use temporary files and synthetic revisions.

## Checking storage and failed saves locally

Run `LUMEN_TEST_DISK_IMAGE=1 swift test --filter RestoreVolumeTests.testMachine`
to compare private allocation and the change in free space on an isolated APFS volume,
and check an ordinary file on HFS+. The APFS case removes a modified clone, its base
and the remaining clone in that order.

On Apple silicon, run `python3 scripts/check_vm_save_space.py --app /path/to/Lumen.app --model /path/to/test/hardware-model.bin`.
The test creates a fresh machine identity and an empty sparse disk. It reserves space
only inside a disposable 6 GiB image. It checks the failed save, cleanup, cold start,
successful save and wake. It does not exercise applications inside an installed guest.

An explicit out-of-space error keeps its existing classification. A generic state save
failure (VZErrorDomain 11) can also occur on a full volume. Before discarding partial
state, the helper samples free space on that volume. When below the normal start floor,
it sends the optional `lowSpaceAtSave` observation. The manager offers Disk Space and
keeps the original error distinct. Unknown capacity alone triggers no warning.

To inspect the panel in both languages, build the dedicated debug app described in
`scripts/check_settings_flow.sh` and run the `vm-storage-display` phase on a fresh
APFS fixture for each language. It renders the storage breakdown and a failed-save
notice and checks the action after the helper exits.

For the distinction between startup and readiness, use
`scripts/vm_close_check.py --app <app> --base <test-base> --ready-times`.
Use an idle, signed-out test base with automatic guest login, Tools and enough free space
for two independent guests. The script times one cold boot, then two together. It waits
for each guest's own fresh ready revision, asks its window for placement, saves the pair
concurrently and wakes both. The ready signal indicates that guest settings have been
applied. It does not measure presentation of the first frame or keyboard response.
The guest network is closed and the test does not open Safari inside the guest.

To exercise quit classification, confirmation and repeated Quit without sending any
system Apple event, compile `Sources/PrivacyBrowser/App/QuitCoordinator.swift` together
with `scripts/fixtures/VMQuitCheck.swift` using `swiftc` and run the resulting test binary.
