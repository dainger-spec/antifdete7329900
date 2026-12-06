# WebRTC through a profile's proxy: the relay and the network guard

WebKit sends a data store's HTTP(S), WebSocket and media loads through the store's proxy, but
opens its WebRTC sockets (STUN, TURN, media) itself, from this Mac's own address. Without help a
proxied profile has to run with WebRTC off (ISOLATION_AND_LIMITATIONS §5). Two pieces are that
help, and they are kept apart on purpose:

- **the relay** carries a profile's WebRTC: a TURN server on 127.0.0.1 inside the app
  (`WebRTCRelays`), one per running profile, whose every allocation leaves through that profile's
  SOCKS5 proxy (UDP ASSOCIATE). Sites and peers see the proxy's address;
- **the network guard** carries nothing: a content-filter system extension
  (`NetworkGuardExtension`) that holds the processes of such a profile to its proxy. Their
  connections — and what WebKit's processes and the system open on their behalf — may reach the
  proxy and this Mac (127.0.0.1) only; everything else is dropped.

A profile gets WebRTC through its proxy only when every condition holds (`WebRTCGate`); with the
first that does not, WebRTC cannot connect. Where the guard is ready, it then holds the profile's
process to its proxy all the same and WebRTC stays in the pages, as Safari has it, connecting
nowhere (relay-only with no ICE server: `WebRTCGate.silence`, ISOLATION_AND_LIMITATIONS §5); where
it is not, WebRTC is off in the engine (no `RTCPeerConnection` at all). The person is told why, in
words, with what they can do (with Automatic, an HTTP proxy is not said: nothing to do about it).

| Traffic of a proxied profile | Path | How it is known |
|---|---|---|
| HTTP(S), WebSocket, fetch, media loads (TCP) | the data store's proxy (`proxyConfigurations`, fail-closed) | self-test, leak check |
| QUIC / HTTP/3 | not used: with a store proxy WebKit sends these requests as HTTP/2 through the proxy | leak check (cloudflare-quic.com) |
| DNS of pages | resolved by the proxy (SOCKS5 remote DNS, CONNECT host names) | self-test |
| WebRTC: STUN, TURN, media, data channels (UDP) | **the relay** on 127.0.0.1 → the profile's SOCKS5 UDP association; the page's own ICE servers are never contacted | self-test (a video call inside a capture of every packet of the runner), leak check, unit tests |
| A peer's candidate named by a host name (FQDN, mDNS `.local`) | dropped before the engine sees it: nothing is resolved | shim tests, self-test (no packet carries the name) |
| Anything else a held profile's process or WebKit's processes for it open | dropped by the network guard | unit tests of its rules; on a Mac: the check below |
| WebRTC with an HTTP CONNECT proxy, a proxy without UDP, a proxy whose UDP leaves from another address than its TCP — the guard ready | present, connecting nowhere: no ICE server, nothing gathered; the guard holds the process | shim tests, unit tests, self-test (one address: no candidate) |
| The same, the guard not ready | off, said why | self-test (the controls: off, not direct) |

A page cannot send other UDP: WebRTC is the only UDP a web page can start.

## Status (3 November 2026): measured, and the layout changed — the app's own executable keeps library validation on

0.1.1 with the network guard (`NE=1`), signed with Developer ID and notarized by Apple, did not
start on the owner's Mac (macOS 27.0.1, build 26A434, J713): release.sh's release check ended with
`Killed: 9` (137), and the kernel's log said:

```
AMFI: When validating …/Lumen.app/Contents/MacOS/Lumen:
  Hardened Runtime relaxation entitlements disallowed on System Extensions
mac_vnode_check_signature: … code signature validation failed fatally
AMFI: hook..execve() killing env (pid 8697): Attempt to execute completely unsigned code
ASP: Security policy would not allow process
```

The app's executable was signed with `com.apple.application-identifier`,
`com.apple.developer.networking.networkextension` = `content-filter-provider-systemextension`,
`com.apple.developer.system-extension.install`, `com.apple.security.application-groups` and
`com.apple.security.cs.disable-library-validation`. CI could not have shown it: CI signs ad hoc,
without the team's provisioning profiles, so its `NE=check` build carries none of these rights and the
extension is never loaded there ("What CI verifies"); and the kernel of CI's runners enforces no code
signature at all — it ran a copy of the app whose executable had its signature taken off (CI run
667).

The same day `scripts/amfi_matrix.py` measured on the owner's Mac which signature the kernel lets
start (the table below). The rule it found: **an executable holding
`com.apple.developer.networking.networkextension` and any relaxation of the hardened runtime of one
class — library validation off, unsigned executable memory, DYLD environment variables — is killed at
its start.** Neither the right to install a system extension nor the extension in the bundle has a
part in it; `allow-jit` is not of that class.

What changed (the decision below, "Where the relaxation lives"):

- the app's own executable, `Contents/MacOS/Lumen`, keeps library validation on, in every build; it
  keeps the network guard's rights. `Contents/MacOS/LumenProfile` has library validation off and none
  of those rights. Safari's frameworks were only ever loaded there: in a profile's process
  (`SafariChromeHost.prepareForChildProcess`) and in the checks that run Safari's code;
- build-app.sh refuses, and removes, a build in which one executable holds a relaxation beside the
  right, read from every executable's signature (`scripts/relaxation_check.sh`, with the measured
  list; `allow-jit` is not on it). release.sh reads it again before notarizing, and requires the app's
  own executable to keep library validation on;
- release.sh's step 1b stays: before anything is sent to Apple's notary, the kernel must let the app's
  executable and LumenProfile, as signed, start (`scripts/start_check.sh`). It fails a build the
  kernel kills at its start whatever the reason — a process killed at `execve` never answers its
  probe. The matrix asked each copy that same question (`--keychain-probe`, one line or none), and
  every copy holding a relaxation beside the right gave none; running the start check itself on those
  copies is in the hardware checklist (step 0).

Shown since, on the owner's Mac (3 November): 0.1.1 rebuilt with this layout passed release.sh —
the start check, notarization, the release check — and was released; the extension installed
(`systemextensionsctl list`: activated enabled), its filter started, and the app's own executable,
library validation on, configured it through `NEFilterManager`: the app said "installed, not yet
checked on this Mac", a state it reaches only after that process loaded the filter's configuration
(and saved it at the install) and the guard answered with its filter running
(`NetworkGuard.configureFilter`, `connect`). So step 1's question is answered: the provider right on
the app's executable is enough, and the fallback `app-dlv-no-provider` (the relaxation kept, the right
taken off the app's executable; it started too) is not needed. Not shown: the attribution check
passing there. It failed — the guard held the probe and saw nothing of it — and its log could not
say why; "When the check fails" below is how that Mac now answers it.

## What the kernel kills (measured 3 November 2026)

On the owner's Mac — macOS 27.0.1 (26A434) — `scripts/amfi_matrix.py` took the NE=1 0.1.1 release
release.sh had signed, and made copies of it, each with the app's executable (`Contents/MacOS/Lumen`)
signed again with the team's Developer ID and one thing changed; LumenProfile, the updater's helper
and the extension stayed as signed. For each copy: does the kernel let the app's executable start (it
answers `--keychain-probe` on one line and ends, or it is killed at its start), does LumenProfile
start and load Safari's frameworks (`--check-safari-chrome`), and where both do, the release check.
Every copy kept the application identifier, the app group and the team, which were not in question.
"Killed" and "started" are the owner's report of that run.

| Copy | The app's executable signed with (besides camera and microphone) | Extension in the bundle | The app's executable | What it proves |
|---|---|---|---|---|
| `shipped` — 0.1.1 as released | library validation off; the provider right; `system-extension.install`; application identifier, app group, team | yes | **killed** — the kernel's log above | the failure itself |
| `app-dlv-no-install` | library validation off; the provider right; **no** `system-extension.install` | yes | **killed** | the right to install a system extension has no part in it |
| `bundle-no-extension` | as shipped | **no** — `Contents/Library/SystemExtensions` taken out | **killed** | the extension in the bundle has no part in it |
| `app-unsigned-memory` | **`allow-unsigned-executable-memory` instead of** library validation off; the provider right; install | yes | **killed** | the rule is a class of relaxations, not library validation alone |
| `app-dyld-env` | **`allow-dyld-environment-variables` instead**; the provider right; install | yes | **killed** | the same |
| `app-jit` | **`allow-jit` instead**; the provider right; install | yes | started | `allow-jit` is not of that class |
| `app-dlv-no-provider` | library validation off; install; **no** provider right | yes | started | without the provider right a relaxation is let through — the fallback |
| `app-no-dlv` | the provider right; install; **no relaxation** | yes | started; LumenProfile started and loaded Safari's frameworks; **the release check passed** — the keychain between profiles: profiles A and B `refused (1100)` by both securityd services, the control outside a profile's sandbox wrote its item and read it back | **the layout chosen** |

The control `resigned` (signed again with the same entitlements: it must end as `shipped`, or the
table says nothing) and the copies `app-dlv-neither` and `bundle-no-extension-neither` are not in the
summary the owner sent; the report itself (`build/amfi-matrix/report.md`, with the kernel's lines
for each copy) stays on the owner's Mac. The copies other than `shipped` are notarized only when the
matrix is run with `--notary-profile`.

What it does not say: anything about macOS other than 27.0.1, nor about relaxations it did not try —
`disable-executable-page-protection` and `debugger` are refused beside the right all the same
(`scripts/relaxation_check.sh`: refusing costs nothing, letting one through would be a guess).

What CI shows of it (it cannot sign with Developer ID): the relaxation check lets the builds made
there through, refuses a copy of the release's app for each relaxation beside the right — and the
right given to LumenProfile — and lets through the right alone and `allow-jit` beside it; build-app.sh
refuses a build signed as 0.1.1's app was and leaves no bundle. Of the start check, CI shows its
verdict, not the kernel's refusal: it passes the release's app and fails an executable killed at its
start (as 0.1.1 was: `Killed: 9`, 137) and one that ends without a word. CI's kernel refuses nothing
by signature — it started an ad hoc copy carrying an application identifier (CI run 666) and a copy
whose executable had its signature taken off (run 667), the start check's two earlier controls, which
therefore could not fail and were replaced; each run of the gate says again what that kernel does
with an unsigned copy. The start check on signatures the kernel refuses is run on the owner's Mac (the
hardware checklist's step 0). Before it was committed, the relaxation step was run against four
broken versions of the check — one
that lets everything through, one that refuses everything, one that reads the right under a wrong
name, one with `allow-jit` on its list — with stand-ins for codesign and PlistBuddy: each turned it
red.

## The decisions (2 November 2026)

**Which of the three kinds of network extension: a content filter.** A packet tunnel and an app
proxy both *carry* traffic: whatever they are handed, they send somewhere. A mistake in either
can send a profile's packets around its proxy — and an extension able to carry traffic around the
proxy is worse than no WebRTC. A content filter (`NEFilterDataProvider`) can only let a flow
through or drop it. Ours is sandboxed and has no `network.client` or `network.server`
entitlement, so it cannot open a connection of its own (scripts/build-app.sh refuses a build that
gives it one). The carrying is the relay's, in the app's own process, where it is ordinary code
with ordinary tests. The tunnel, besides, was a VPN: only one runs at a time on macOS (starting
it stopped WireGuard, Tailscale, …), macOS showed a VPN while it ran, and Apple's DTS calls a
packet tunnel without a VPN server unsupported. A filter runs beside any VPN.

**Inside our bundle, not an app beside it.** The extension is
`Contents/Library/SystemExtensions/<id>.systemextension` inside Lumen.app: macOS lets only the app
that contains a system extension install it, the app must be in /Applications, and when Lumen is
moved to the Trash macOS removes its extension. One signature, one notarization, one update: the
updater replaces Lumen.app and the extension with it.

**Where the relaxation lives: chosen by the measurement of 3 November, not by taste.** 0.1.1 was
killed at its start because its app's executable held library validation off beside the provider
right ("What the kernel kills"). The ways out, each with what was measured:

- **Library validation off for LumenProfile alone; the app's executable keeps it on and keeps its
  rights (`app-no-dlv`) — chosen.** Measured: it starts, LumenProfile starts and loads Safari's
  frameworks, and the release check passes, the keychain between profiles included. Nothing changes
  for a person: one app, one install, one update. It costs nothing in the code: Safari's frameworks
  were only ever loaded in LumenProfile's processes.
- **The relaxation kept, the provider right taken off the app's executable (`app-dlv-no-provider`) —
  the fallback.** Measured: it starts. Not chosen: the app's executable is what configures the filter
  (`NEFilterManager`), and whether it can without the right is not measured; it is measured only if
  `app-no-dlv` turns out unable to do something it needs to.
- **An app of its own beside Lumen.app for the extension — rejected: not needed.** It was the way out
  if every layout inside our bundle was killed; the measurement found one that is not. It would have
  been a second thing to install, update and trust, with its own notarization and its own approval in
  System Settings.
- **`allow-jit` instead of library validation off — not a way out.** Measured: let through beside the
  right, but Safari's frameworks need library validation off, not JIT. Listed for what it showed: the
  rule is a class of relaxations, and `allow-jit` is not in it.
- **No system extension at all** — a proxied profile keeps WebRTC off, as every release without
  `NE=1` does. Not needed either.

**How UDP support of the proxy is known before the profile gets WebRTC.** At the launch, while the
profile's process waits (it builds no web view before the answer, up to 40 s), the manager asks
the proxy the way the relay will use it: a SOCKS5 UDP ASSOCIATE, then a STUN Binding through the
association (`ProxyUDPCheck`). Only an answer through the association counts as support. Without
one the profile starts with WebRTC off and the launch says: "the proxy does not pass UDP (UDP
ASSOCIATE refused, or nothing came back through it); WebRTC needs a SOCKS5 proxy with UDP". If the
check could not finish, it says that instead. An HTTP CONNECT proxy is refused without asking:
it cannot carry UDP.

**One address: the proxy's UDP must leave from where its TCP does.** A site sees the pages come
from the proxy's TCP exit and WebRTC from its UDP egress; two different addresses tell it the
profile goes through a proxy — worse than no WebRTC. So at the same time as the UDP check the
manager asks where the proxy's TCP leaves from (`ProxyExitLookup`): Cloudflare's trace
(`https://1.1.1.1/cdn-cgi/trace`, then the same path on `www.cloudflare.com` and `1.0.0.1`)
through the proxy only, regardless of the profile's bypass list. The hostname gives proxies
that refuse numeric destinations another way to reach the trace. The trace must report an IPv4
exit. The UDP check already uses Cloudflare's STUN server. The relay only when the STUN answer's address and the trace's are the same; every
allocation of the relay is then held to that address (`TunnelRoute.exit`). The launch check and
TURN allocation can each try up to three associations if the proxy initially uses a different exit.
The allocation limits the time spent retrying. If no attempt matches, no relayed address is
returned. An IPv6 relay likewise cannot use an IPv4 exit. Different addresses:
"its proxy sends UDP out from another address than its TCP"; no exit found: "the address its
proxy leaves from could not be found out", and if it repeats, that the proxy does not let the
check through.

**When and how the permission is asked: once, explained first, never by itself.** Nothing is
asked at the app's start. Installing starts only from Settings › WebRTC through proxies (the
editor and the launch message point there), with **Install…**. Lumen first says what macOS is
about to ask and why (`guard.explain.*`): (1) "System Extension Blocked" — turn on "Lumen network
guard" in System Settings › General › Login Items & Extensions › Network Extensions, which only an
administrator can; (2) "Lumen would like to filter network content" — Allow. Then macOS asks, once.
The page then follows the state (`NetworkGuard`): awaiting approval (where to click), off (Turn
On), a restart needed, /Applications needed, an administrator needed, management (MDM) forbids it,
the configuration declined — each said with who can do what.

**Updates.** The extension's `CFBundleVersion` is new with every build. At each start the app
compares the enabled extension's version with its own bundled one; when they differ (the app was
updated) it asks macOS to activate its own, which replaces the old one without a new approval
(same team, same identifier). The app answers only an extension of its own version: until the
replacement is done the guard is "not answering" and WebRTC stays off for new launches. An
update of Lumen quits it first, so no profile is held across it. The extension never updates by
itself: it comes only inside Lumen.app.

## Architecture

```
 profile process (pid P, SOCKS5 proxy X)          manager process (Lumen)
 ───────────────────────────────────────          ──────────────────────────────────────────────
 page: RTCPeerConnection                           WebRTCRelays: TURNUDPHost on 127.0.0.1:port
   iceServers := [turn:127.0.0.1:port] (only)        per-launch username/password, 401 otherwise;
   iceTransportPolicy := relay                       a socket not counted for P → 403
                                                     allocation → SOCKS5 UDP ASSOCIATE @ X
   (user script; the page sees its own config)       │                       (TCP control + UDP)
        │                                            ▼
 WebKit network process (for P)                    the proxy X ─────────► peers, STUN servers
   TURN client ──── UDP to 127.0.0.1:port ───────► (their only route)

 every new flow of the Mac ─► NetworkGuardExtension (content filter, root, sandboxed, no network)
                               flow counted for a held pid (P)? → its rules: loopback, X, DNS for
                               X's own name — else drop.   Anything else → allow, unread.
```

- **Every profile runs in a process of its own** (`ProfileProcess`), and WebKit gives each process
  its own network process. The guard tells profiles apart by the process each flow is counted for
  (the flow's *source application*: for WebKit's network process and for the system's resolver,
  the process they work for), so it holds exactly one profile's flows.
- **The relay is in the manager**, not in the profile's process: a profile process with a proxy has
  the kernel refuse it every UDP datagram (`ProfileNetworkGuard.closeTheProcess`), and stays so.
  On 127.0.0.1 nothing outside this Mac can reach the relay; any process of this Mac can, and needs
  the launch's own credentials (401 otherwise) — and, since the third audit (14 November 2026), a
  socket the kernel counts for the profile's process: the credentials are its pages' to use, a
  script of a page could send them to a page of another profile or browser on this Mac, and with
  them alone that page would get a relayed address at this profile's proxy exit. The relay asks the
  kernel's table of UDP sockets whom the client's socket is counted for (`RelayClients`, the
  attribution the guard holds flows by: WebKit's network process opens a page's WebRTC sockets on
  the profile process's behalf); this process reads it where macOS shows it every socket (26), and
  asks the guard, which reads it as root, where it shows a process that is not root only its own
  (27). A socket of any other process, or one neither can read, gets 403 and no association. The
  pages cannot read the credentials either: a blob worker's script carries no relay, and every
  frame's `getConfiguration` hides it, also for a connection another frame made (`PrivacyScripts`).
  The self-test's stand-in for the guard (CI cannot load one) and the capture harness let in a
  client no table shows them. Measured with WebKit's own TURN client (CI runs 609,
  610, 612, macOS 26.6.2 and 27.0.1): relay candidates only, at the proxy's address; a data channel
  and a video call through the proxy; 0 packets of the app outside loopback but to the proxy.
- **The order at a launch** (`ProfileManager.decideWebRTC`): the guard's state (once asking macOS
  is over) → the proxy's UDP (above) → the gate → the guard holds the process (pid P) → the relay
  starts → the process is told; any step that fails is WebRTC off, said once. When the process
  ends the guard releases it by itself (the kernel tells it the process exited); the app releases
  it too.

### The relay: TURN for libwebrtc

`TunnelCore/TURNServer.swift` (RFC 8656 subset): UDP allocations, long-term credentials
(HMAC-SHA1, MD5 key), stateless nonces, idempotent Allocate per 5-tuple, Refresh,
CreatePermission, ChannelBind, Send/Data indications, ChannelData. What libwebrtc needs:

- the first Allocate goes out without credentials and needs a 401 carrying REALM and NONCE; a 401
  or 438 on the authenticated Allocate is fatal; every authenticated success carries
  MESSAGE-INTEGRITY; an Allocate success needs XOR-RELAYED-ADDRESS, XOR-MAPPED-ADDRESS and
  LIFETIME; REQUESTED-ADDRESS-FAMILY is never sent;
- the TURN server is also asked as a STUN server from the allocation's socket. A Binding is
  answered only on a 5-tuple that holds an allocation, with its relayed address — the proxy's
  egress, **never the client's own address**. A 5-tuple whose Allocate failed gets 500; any other
  gets nothing (an unauthenticated answer would tell any local process a profile's proxy address);
- the proxy's egress is found per allocation with a STUN Binding through its association; the STUN
  servers' names are resolved by the proxy;
- the egress is the relayed address only when it is the proxy's TCP exit the launch found
  (`TunnelRoute.exit`, "One address" above); any other — another address of a pool, an IPv6
  egress next to an IPv4 exit, a route without a known exit — gets 403 and its association closed;
- peers are Internet addresses only: CreatePermission and ChannelBind are refused (403) for
  loopback, link-local, private, shared (CGNAT), multicast, reserved and documentation addresses
  and IPv6 forms of IPv4 ones — those would be reached on the proxy's side.

### The network guard

`Sources/NetworkGuardExtension` (the filter and its Mach service), `Sources/NetworkGuardCore`
(its rules, platform-independent, tested on Linux and macOS: `GuardPolicyTests`).

- **What it sees.** A content filter is asked about every new socket flow of the Mac
  (`NEFilterSettings(rules: [], defaultAction: .filterData)`: a rule can name networks and ports,
  not processes). A flow counted for a process the app did not register — any other app, Lumen's
  own updates, account and sync, a profile without WebRTC — is let through at once, unread. It is
  counted (`FlowTally`): by why it went through (another process's, no audit token of the app, a
  token that does not read, not a socket flow) and by the name of the process macOS counts it for
  and of the one that opened it — never its address, in memory only, until the guard stops. Every
  five seconds in which any came, the guard's log says how many of each kind in clear, and whose as
  private data (they are this Mac's apps; `Lumen --guard-diagnose` names them, on its own screen);
  once a minute, that none did. That the filter sees the start of each new flow (address, app) is what macOS's "filter network
  content" prompt means; the guard keeps no address of any, but for flows to the documentation
  network 203.0.113.0/24 (TEST-NET-3, never routed) — where the check's probe and the diagnosis
  send theirs — which it keeps (the last 64) and logs one by one, with whom each was counted for.
- **The rules for a held process** (`GuardPolicy.verdict`): loopback (the relay, this Mac's own
  services); the proxy, by the name the flow was opened by with its port, or by an address the app
  resolved for it (any port: a proxy's UDP relay port is its own) — or, for a process held only so
  that its WebRTC can stay present and connect nowhere (`relaysUDP` false), TCP to the proxy's port
  alone, never UDP and no other port of the proxy's host (a STUN or TURN server it might also run
  would show a page this Mac's address); DNS over UDP only when every
  question asks for the proxy's own name (each datagram looked into); everything else — another
  host, the local network, multicast, DNS over TCP, a flow whose remote end is not known, another
  transport — is dropped.
- **Who may ask it.** The app reaches it through its Mach service (`NEMachServiceName`, under the
  team's app group) with XPC; the extension lets in only Lumen of its own team
  (`setCodeSigningRequirement`), and holds only processes whose code is Lumen of that team. The app
  talks only to an extension with its identifier and its own team.
- **When it goes away** (crashed, switched off in System Settings, replaced): the app notices at
  once (the XPC connection is interrupted; the configuration's change notification; while it holds
  anything, it asks every 5 s whether the filter still runs). The relays of held profiles stop at
  once and those profiles are stopped (sealed as on any stop), with a message saying why. A
  restarted extension is given every hold again; one it does not take back stops its profile.

### Attribution: the check on each Mac

The guard holds a profile only if macOS counts WebKit's flows for the profile's process. That is
a property of macOS and WebKit, so it is checked, not assumed: once per macOS build, WebKit
version and guard version (`NetworkGuard.prove`). A probe process of this app (`Lumen
--guard-probe`, nothing of the person's in it) is held to a proxy that is not there; then one of
its pages asks a STUN server at a documentation address (203.0.113.1, TEST-NET-3, never routed)
with WebKit's own WebRTC. The guard must report that flow as opened by another process for the
probe, and dropped (`GuardProof.holds`). Until it has, the guard is "not yet checked on this Mac"
and WebRTC stays off in proxied profiles; a failed check is said as such, with Check Again. CI
cannot load the extension, but it runs the same probe inside a capture: every packet of the
probe's request must be sent by another process and counted for the probe's pid
(`scripts/guard_probe_check.py`, with its own control).

### Two answers to "whose flow is it": the filter's and the kernel's

On the owner's Mac (0.1.2 (3), macOS 27.0.1, 4 November, a third-party VPN on) the check failed
with the guard installed and answering: the filter was given the probe's STUN request with
WebKit's network process (1741) as both its source application and its opener, while a packet
capture of the same request (`tcpdump -i pktap,all -k NP`) showed every packet `proc
com.apple.WebKit:1741, eproc LumenProfile:1738` — the kernel counted it for the probe. The capture
reads that from the flow: WebKit marks each WebRTC connection of its network process as the page's
process's (`nw_parameters_set_source_application`). Measured in CI (claude/guard-fixes, macOS
26.6.2): that connection is a flow of the user-space network stack (Skywalk), not a socket of the
kernel's — the kernel lists it in the same table as its sockets, from its flow statistics (xnu
ntstat.c, `nstat_userland_to_xsocket_n`), with its user (WebKit's network process) and its
effective pid (the probe), no flags. A socket of the kernel's own is counted for another process
only while it says so (`SOF_DELEGATED`).

So the guard asks the kernel too (`SocketTable`, `GuardAttribution`): for a flow whose source
application it does not hold — while it holds any process — it reads the kernel's table of that
transport's sockets (the sysctl `net.inet.udp.pcblist_n` / `net.inet.tcp.pcblist_n`, as
`netstat` does), finds the flow's socket by its local port and remote end, and holds the flow if
the process the kernel counts it for is held. A flow of WebKit's network process that neither
answer gives to a held process is looked at again at its first outbound data, before any byte of
it leaves. Holding more is the only way this can err: a flow is never let through because of it.

What the filter is given, measured on the Mac where it runs: for each flow to the check's network
the guard keeps both answers when the flow came, again 5, 20, 100 and 500 ms later, and at its first
data, and every property of the flow object (`NEFilterFlow`, public or not); `Lumen
--guard-diagnose` prints them, and beside them its own reading of the kernel's table while the
probe ran. CI cannot load the guard, but it reads the table with the guard's own code
(`Lumen --socket-owners 203.0.113.1`) while the probe runs inside a capture: every packet's socket
must be in it, used by the packet's `proc` and counted for its `eproc`
(`scripts/guard_probe_check.py`); read as if no socket were delegated, it must disagree. The
self-test checks that the table reads inside the App Sandbox, as the guard's extension runs.

The other way to know a profile's network process — the profile asking WebKit for it
(`WKWebsiteDataStore._networkProcessIdentifier`, private) — names each profile's own network
process, and the new one after it is killed (branch claude/measure-guard-link, CI run of 511f2a7);
it is kept in reserve should the kernel's record not reach the guard.

### When the check fails: `Lumen --guard-diagnose`

On the owner's Mac (0.1.1, macOS 27.0.1, 3 November) the guard was installed and enabled, its
filter started, the probe was held four times and released when it ended — and the check failed
each time with not one line of the guard's about any flow. The guard of 0.1.1 said nothing of a flow
it let through, so its log could not tell "the filter is given no flow" from "flows came, none
counted for the probe". It now counts every flow (above), and the app's own executable answers in
words, run from Terminal on that Mac:

    /Applications/Lumen.app/Contents/MacOS/Lumen --guard-diagnose

It prints, in order: the system extension as `systemextensionsctl list` has it; the filter's
configuration as `NEFilterManager` has it (enabled, socket flows asked for, this guard named — the
app's own executable holds the provider right that reads it); the guard over XPC (its version,
whether its filter runs, every flow it was given: `NetworkGuardControl.diagnostics`); a UDP datagram
and a TCP connection of its own to 203.0.113.2, which the filter must see counted for this process;
then the check's probe, started from LumenProfile and held exactly as the app holds it, with its own
account by the milliseconds since it was told to go (the page loaded, each ICE gathering state, each
candidate's type, each error the STUN address gave); the guard's own log over the same minutes;
and the answers:

1. Does the filter receive flows? (No: then neither its own nor anything else is given to it — the
   configuration line says whether it is enabled and asks for socket flows.)
2. This process's own flows: seen, and counted for this process? (The control of the rest: a plain
   process, which the filter must see as itself.)
3. Did the probe make a request? (Its own account, and how many flows to the STUN address the filter
   saw while it ran.)
4. Whom was the probe's flow counted for — the probe's pid, or another process (WebKit's network
   process)? Opened by whom? Dropped or let through?
5. How long the probe lived: its page's load (at most 5 s), then its own six seconds of gathering
   (`GuardProbe.gather`) — the "six seconds" of the owner's log is the probe's own window, not a
   timeout of the app's.

and whether the check passes (exit 0) or not (exit 1). Nothing of the person's is in it — no profile,
no vault, no address but the documentation ones. A guard of an older build answers no diagnostics;
the diagnosis says so and asks for this Lumen to be opened once (it replaces the guard) first.

The guard's own log, live: `log stream --predicate 'subsystem == "PrivacyBrowser.NetworkGuard"'` —
`startFilter: every new flow is to come here …`, then every five seconds `flows in the last 5 s: N —
… let through as another process's; … of held processes; … without the app's audit token` followed
by whose, as `<private>` (this Mac's apps), and for each flow to 203.0.113.0/24, in clear,
`a flow to the check's network: udp 203.0.113.1:3478, counted for … (pid …), opened by … (pid …): …`.

### What a page sees

- `getConfiguration()` returns the page's own `iceServers` and policy. The engine still
  validates them and throws its own errors, through a closed peer connection made from them that
  never gathers.
- Candidates are of type `relay` only, at the proxy's egress address. libwebrtc prints their
  related address as `0.0.0.0 0` (`:: 0` for IPv6).
- `RTCPeerConnectionIceEvent.url` and the `url` of candidate entries in `getStats()` would name the
  relay (127.0.0.1); the user script replaces it with the page's own server, in libwebrtc's form,
  or `null` / no field when it configured none.
- STUN servers the page configured are not contacted.
- A peer's candidate named by a host name (in `addIceCandidate`, or an `a=candidate` line of a
  remote description) is dropped before the engine sees it, and the page is told success, as for
  a candidate the engine could not reach. Through the relay a peer is reached by its address
  alone; resolving the name would ask this Mac's resolver, outside the proxy.
- This differs from Safari without a proxy (mDNS host and srflx candidates). A page can tell the
  profile uses a relay-only policy, as with any TURN-only setup.

### Enforcement: the page first, the guard behind it

WKWebView has no setting that forces relay-only or limits ICE servers, so the document-start
user script keeps a page on the relay. It uses only built-ins captured before any page script
ran, gives the engine null-prototype objects with own data properties, reads each value of the
page once and gives the engine that copy, and never hands the native constructor or methods to
anything the page can replace (the shim tests attack it: replaced `Reflect`, `call`/`apply`,
`Object.*`, iterators, `WeakMap`/`Promise` methods, accessors on `Object.prototype`, getters and
`toString`s that answer differently each time). It remains page-level code; that is why the guard
exists. If the script were defeated, libwebrtc would try the page's servers and peers directly —
the guard drops each of those flows, because they are counted for the held profile.

## Fail closed: what each state does

| State | WebRTC in a proxied profile | What is said |
|---|---|---|
| A build without the guard (no `NE=1`) | off | "this version has no network guard" (release) / how the developer builds it |
| Not installed, awaiting approval, off, a restart needed | off | the state and the next step |
| Installed, not answering (updating, crashed) | off; held profiles are stopped — with the guard ready every proxied profile in its own process is held (through the relay, or present and connecting nowhere), so all of them are | "not answering", Check Again; a stopped profile says why |
| Installed, not checked on this Mac / check failed | off | "being checked" / "the check failed", Check Again |
| Ready, HTTP proxy | present, connecting nowhere, the process held | "an HTTP proxy cannot carry UDP" (not with Automatic) |
| Ready, SOCKS5 without UDP / UDP unknown | present, connecting nowhere, the process held | "the proxy does not pass UDP" / "could not find out" |
| Ready, the proxy's UDP leaves from another address than its TCP | present, connecting nowhere, the process held | "its proxy sends UDP out from another address than its TCP" |
| Ready, the proxy's TCP exit could not be found out | present, connecting nowhere, the process held | "the address its proxy leaves from could not be found out" |
| Ready, WebRTC Disabled | present, connecting nowhere, the process held | nothing (the person's choice) |
| Ready, a proxy with sites that bypass it | off (holding the process would cut those sites off) | the editor says so |
| Running, a later association of the proxy leaves from another address | that allocation refused (403): no relayed address, nothing sent | nothing new: the call fails as with a dead proxy |
| Ready, the guard does not take the process, the relay does not start | off (present only once a hold is taken) | "the guard did not take the profile's process, or its relay did not start" |
| Ready, all of it holds | through the relay and the proxy | the editor and the inspector say so |
| The sandboxed build (profiles inside the app's process) | off | "only for a profile in its own process" |

## Requirements and real limits

- **The team's Network Extensions capability** with the content-filter entitlement
  (`content-filter-provider-systemextension` for Developer ID, `content-filter-provider` for
  development), and the System Extension capability for the app; provisioning profiles for both.
  Granted since 31 October 2026. A default build (`scripts/build-app.sh`) claims none of these and
  has no guard; proxied profiles keep WebRTC off and say so.
- **An administrator's approval, once**, and Lumen in /Applications.
- **CI cannot load the extension** (macOS needs the approval; runners have no MDM). CI builds and
  lays it out (`NE=check`), tests its rules, runs the relay and the whole call with the self-test
  standing in for the guard, and runs the probe inside a capture. The extension itself — its
  activation, its filter on a real flow, the check above, a crash under a held profile — runs only
  on a real Mac with a signed build (the checklist below).
- **The proxy must relay UDP.** SOCKS5 without TLS, with UDP ASSOCIATE; many SOCKS5 services, and
  `ssh -D`, do not. TURN over TCP and TLS are not carried (UDP only).
- **…from the address its TCP leaves from.** Providers that send UDP out of another pool or
  another address than TCP, or rotate the exit per connection, get no WebRTC: the launch says so,
  and an allocation whose association leaves from elsewhere is refused while the profile runs. A
  proxy that cannot reach any of the trace endpoints gives no TCP exit to compare with, so
  WebRTC stays off. An IPv6 egress is never relayed (the exit is the IPv4 one).
- **What the filter sees.** The start of every new flow of the Mac passes through it (it lets all
  but a held profile's through at once). If the extension were not running at all, macOS would let
  flows through: that is why the app stops held profiles the moment it stops answering, and why
  the page-level enforcement stays in front.
- **A crash of the extension** leaves, until the app reacts (milliseconds), a held profile's flows
  unfiltered; its relay stops and the profile is stopped. The page-level enforcement holds in that
  time.
- **Loopback is allowed** to a held profile (the relay is there). A page that defeated the user
  script could reach this Mac's own services on 127.0.0.1; it could not reach the Internet.
- **The keychain stays the app's.** The application identifier and app group an `NE=1` build
  carries open the data-protection keychain to the process that holds them. A profile's process is
  refused securityd by its own sandbox, whatever it holds — neither that keychain nor the account's
  login keychain — and is started from `Contents/MacOS/LumenProfile`, signed without them; the app
  refuses to start one from an executable that has them (docs/IDENTITY.md, "The keychain"; closed
  2–3 November, shown by the self-test and by the release check on the signed build).

## Building it

1. The App IDs (docs/IDENTITY.md): the app (`io.lumenbrowser.Lumen`: Network Extensions, System
   Extension, App Groups) and the extension (`io.lumenbrowser.Lumen.PacketTunnel` — registered on
   31 October under that name, kept: Network Extensions, App Groups). Both use the app group
   `$TEAM_ID.$BUNDLE_ID`.
2. Developer ID provisioning profiles for both (or Development ones with
   `NE_SIGNING=development`).
3. Build:
   ```sh
   NE=1 TEAM_ID=ABCDE12345 SIGN_IDENTITY="Developer ID Application: Name (ABCDE12345)" \
     APP_PROFILE=app.provisionprofile EXTENSION_PROFILE=guard.provisionprofile \
     scripts/build-app.sh
   ```
   It builds `NetworkGuardExtension`, lays it out as
   `Contents/Library/SystemExtensions/$EXTENSION_ID.systemextension` (Info.plist with
   `NEProviderClasses` → `com.apple.networkextension.filter-data` only, `NEMachServiceName`
   `$APP_GROUP.guard`, `PBGuardAppIdentifier`, a new `CFBundleVersion`), checks that the class is in
   the binary and that its entitlements give it no network, signs it, then the app.
4. Notarize and staple (docs/UPDATES.md §6), copy to /Applications, open Settings › WebRTC through
   proxies, Install….

## What CI verifies

- `NetworkGuardCoreTests` (Linux, macOS): every rule — loopback, the proxy by name and address,
  STUN, TURN/TCP, the local network, mDNS, DNS questions (the proxy's name only), malformed DNS,
  audit tokens, the ledger, the check's verdict.
- `TunnelCoreTests`: the STUN codec against RFC 5769, SOCKS5 framing, the TURN flows as libwebrtc
  drives them, the peer policy, IPv6.
- `WebRTCGateTests`: every combination of setting, proxy, process, guard state and UDP answer
  (the same address, another one, the exit unknown).
- `TURNServerTests`, one address: the exit's address on another port is relayed; another address,
  no exit, an IPv6 egress next to an IPv4 exit get 403, no allocation, the association closed;
  the trace's parser. Which clients: a client not admitted gets 403 and no association, before
  the answer nothing is opened, an admitted one allocates.
- `SocketTableTests`, the relay's client: a socket counted for the profile's process (a flow of the
  user-space stack, a delegated socket) is the profile's; one of another process, or the network
  process's own, is not; only the sockets the datagram can have come from count; on macOS, this
  process's own socket read from the kernel.
- The shim tests: the page's configuration, urls, tampering, named candidates; another frame's
  `getConfiguration` on a connection, and a blob worker's script, without the relay.
- `NE=check`: the extension compiles, its plists lint, the provider is the filter alone, its
  entitlements give it no network.
- The layout the kernel lets start ("What the kernel kills"): in the builds made there the app's own
  executable keeps library validation on and LumenProfile has it off; `scripts/relaxation_check.sh`
  lets them through, refuses copies of the release's app holding each relaxation beside the provider
  right (and LumenProfile given the right), and lets through the right alone and `allow-jit` beside it;
  build-app.sh refuses a build signed as 0.1.1's app was and leaves no bundle behind; the start check
  passes the release's app and fails an executable killed at its start and one that ends without a
  word. CI's kernel enforces no code signature (runs 666, 667: an ad hoc copy with an application
  identifier and an unsigned copy both ran), so the kernel's own refusals are shown on a Mac that
  enforces them (the hardware checklist's step 0).
- The self-test, inside a capture of every packet of the runner: a profile with a SOCKS5 proxy
  with UDP, in its own process, makes a real video call between two peer connections through the
  relay and the proxy (relay candidates at the proxy's address only, frames decoded on the far
  side, the proxy's associations carried it); its peer's named candidates are taken and no packet
  carries their names; the control: the same profile without the guard has no RTCPeerConnection
  at all (not direct WebRTC), and says why. One address: the gate's comparison against the proxy's
  UDP with its trace saying the same exit (relay, held to it), another one, none (no relay); and a
  launch whose proxy's UDP leaves from elsewhere has no RTCPeerConnection and says why. A profile
  without a proxy sends a STUN request on purpose, which the capture must see (the capture's own
  control).
- `scripts/guard_probe_check.py`: the probe's request is counted for the probe (and the check
  fails with a pid that is not the probe's). The probe prints its own account (its page's ICE
  events by the millisecond) there as on a Mac.
- `FlowTallyTests` (Linux, macOS): every flow counted by kind and by name with no address kept, a
  flow to the documentation network kept with whom it is counted for, the last 64 kept, the log's
  five-second line, the diagnostics read back as written.
- `scripts/guard_diagnose_check.sh` (macOS 26, and reported on macOS 27): `Lumen --guard-diagnose`
  where no guard runs — the app as built says it has none; a copy with the extension laid inside
  names it, reads `systemextensionsctl` and the filter's configuration, says it cannot ask a guard
  signed by no team, prints its answers and exits 1. A crash, a hang, a pass or a section left out
  fails it. What it measures on a Mac with the guard is the hardware checklist's step 2.

## Hardware checklist (a signed build on a real Mac)

0. The build: `NE=1 scripts/release.sh` passes — the relaxation check, the start check (step 1b),
   notarization, `--check-safari-chrome` and the release check (step 2b). The start check run by hand
   on the matrix's copies (`build/amfi-matrix/<copy>/Lumen.app/Contents/MacOS/Lumen`) fails every copy
   holding a relaxation beside the right, with the kernel's lines, and passes `app-no-dlv`, `app-jit`
   and `app-dlv-no-provider`.
1. Settings › WebRTC through proxies › Install…: the explanation, then macOS's two questions.
   `systemextensionsctl list` shows the guard activated and enabled; the page shows "Being checked"
   and then "Working". This answers whether the app's executable — the provider right, library
   validation on — configures the filter (`NEFilterManager`): "Working" comes only after it did; a
   failure is logged as `filter configuration: …` (`log stream --predicate 'subsystem ==
   "PrivacyBrowser" AND category == "NetworkGuard"'`).
2. `log stream --predicate 'subsystem == "PrivacyBrowser.NetworkGuard"'` shows the probe held,
   its flow dropped, and the check proven; every five seconds, the flows the filter was given.
   `/Applications/Lumen.app/Contents/MacOS/Lumen --guard-diagnose` answers in words whether the
   filter receives flows, whether the probe's request came, and whom it was counted for, and exits 0
   only when the check passes ("When the check fails" above).
3. A SOCKS5 proxy with UDP on another host (Dante, sing-box, 3proxy). A profile behind it with
   WebRTC not Disabled: browserleaks.com/webrtc shows relay candidates at the proxy's address only.
   `sudo tcpdump -ni en0 'udp and not port 53'`: no UDP of Lumen's or WebKit's but to the proxy.
4. A video call (meet.jit.si) between that profile and another device: it connects; the other
   side sees the proxy's address.
5. A profile behind a SOCKS5 proxy without UDP (`ssh -D`): WebRTC off, the launch says why.
6. Two profiles behind different proxies at once, each with its own proxy's address.
7. Switch the guard off in System Settings with a profile running: the profile stops and says why;
   a new launch has WebRTC off.
8. Update: a new build to /Applications, launched: `systemextensionsctl list` shows the new
   version, no new approval; the check runs again once.
9. Another VPN app on (WireGuard, Tailscale): it keeps running; step 3 again.

## Relays: a link's Xray and an OpenVPN tunnel, one step (0.1.18)

Two kinds of proxy are not reached as they are: a VLESS, VMess, Trojan or Shadowsocks link (below,
"Links") and an OpenVPN connection ([OPENVPN.md](OPENVPN.md)). For each the app runs a **relay** on
this Mac — Xray for a link, OpenVPN with LumenTunnel for a connection — and the profile reaches it as
an ordinary SOCKS5 proxy on 127.0.0.1, with a user name and password made for that launch. Each
relay's own workings are its own (`XrayRelays`, `OpenVPNTunnels`); everything around them is one
step, `LocalRelays`, the same for both:

| | What it is | Where |
|---|---|---|
| Which relay | `ProxySettings.localRelay`: none (an HTTP or SOCKS5 proxy), `.xray` (`kind == .xray`), `.openVPN` (`openVPN != nil`) | BrowserCore |
| Start | in the manager, at a launch, before anything asks the proxy — the "do not start it" probe, the location lookup, the profile's process; a launch that ends without a process of the profile stops it again. Refused with why when it does not start (`launch.error.relayNotInBuild`, `.relayDidNotStart`, `.openVPN`). OpenVPN only for a profile in its own process | `ProfileManager.startRelay`, `LocalRelays.start` |
| The route | the relay's port and login (`ProxyRoutes.Route`), known by its proxy (`ProxyRoutes.key`: a link's text; for an OpenVPN connection a SHA-256 of its configuration and login) and by its owner. The stored proxy is never replaced: whatever connects through it — the data store (`ProxyConfigurationFactory`), the probe (`ProxyProbe`), the location and exit lookups, the check, WebRTC's relay and the network guard's hold — asks `ProxyRoutes.connectable`, which gives the relay, or nothing: a store then gets a proxy that does not exist, never `[]` (direct) and never the link's server or the VPN server. A proxy challenge is answered with the relay's login, never the link's secret or the VPN's own | BrowserCore, PrivacyBrowser |
| Hand over | the route follows the grant on the profile's standard input (`PBR1`, `ProxyRoutes.encodeRecord`), always written, empty too; never in argv or the environment. The profile's process does not start without the route its proxy needs | `ProfileProcess.start`, `ProfileSessionHost` |
| Held to it | the profile's sandbox closes UDP and closes TCP but to the relay's port on loopback ("tcp-relay-only"); a process whose closure did not apply does not run. The report's TCP probes (`ProfileNetworkReport.tcp`) show the relay taken, another loopback port and an outside address refused (EPERM) | `ProfileNetworkGuard` |
| Fail closed | while a relay is down nothing serves its port — a link's Xray is started again on the same port and login (twice a minute at most), an OpenVPN tunnel reconnects behind its port (up to 45 s) — and loads fail meanwhile. One gone for good stops its profile once, with what each says (`launch.relayEnded`, `launch.openVPNLost`) | `ProfileManager.relayLost` |
| Checked | the Proxies section's check goes through the relay of a profile running on the proxy, or one started for the check and stopped after it; never the server itself | `ProxyChecker.check` |
| Stopped | after the profile's process has ended (never before, which would leave its port to anyone for a moment); every relay at quit; those an earlier run left when it crashed, at the start | `LocalRelays.stop`, `.stopAll`, `.endLeftovers` |
| Formats | a profile or list holding such a proxy is written in a format 0.1.17 and earlier refuse (docs/UPDATES.md §4): `config.bin` 2, `proxies.bin` 4, `.pbprofile` 4 — one bump for both, every other file as before | `ProfileConfiguration.format`, `ProxyList.format`, `ProfileTransfer.exportFormat`; `LocalRelayTests` |

Virtual machines take a link through a relay of their own (`VMCenter`, below); they are not given
OpenVPN connections yet. A release builds both relays (`scripts/release.sh`: `OVPN=1 XRAY=1` unless
told `OVPN=0` or `XRAY=0`), from their pinned sources, with nothing on the Mac but Xcode:
`scripts/build-openvpn.sh` needs Xcode's command line tools alone, and `scripts/build-xray.sh` fetches
its own pinned Go and checks it against `scripts/xray.lock`.

## Links: VLESS, VMess, Trojan and Shadowsocks (the relay, November 2026)

A profile's proxy can be a share link — `vless://`, `vmess://`, `trojan://` or `ss://`, as providers
hand them out — besides an HTTP or SOCKS5 proxy (`ProxySettings.Kind.xray`). No page, and no process
of the profile, speaks those protocols: the app runs a **relay** for the profile, Xray-core, and the
profile uses it as an ordinary SOCKS5 proxy on 127.0.0.1. Everything this page says about a SOCKS5
proxy — WebRTC through its UDP, the network guard's hold, the proxy check, the exit's location —
then holds through the relay.

Where a link is entered (0.1.19): the Proxies section's **Add → Link** (Add's sheet takes a proxy line
or a link in one field, and says at once what it recognised: "Recognised: VLESS · REALITY + TCP +
Vision · server nl1.example.com:443"), the Import's list, and a profile's proxy field under New; the
fields' example names the links (`proxyLine.example`). Until 0.1.18 nothing said a link could go
there, and Add was in ⋯ alone.

| Traffic of a profile on a link | Path | How it is known |
|---|---|---|
| Pages (TCP), WebSocket, fetch, media | the data store's proxy: the relay's SOCKS5 on 127.0.0.1, with the launch's login (failover off) → the link's server | `xray_relay_check.py` (every kind against a real server); `Lumen --xray-check` (the leak page through each kind) inside a capture |
| DNS of pages | carried as names to the far end: the relay resolves nothing (no DNS section, no sniffing, routing `AsIs`) | `.invalid` names load only if carried as names; the capture holds no question with the run's token |
| The link server's own name | resolved by this Mac's resolver, by the relay, when it connects to its server — the one name of a link asked here, as a SOCKS5 proxy's own name is | written down, not hidden: an IP address in the link asks nothing; `xray_leak_check.py` runs two links that name their server, the relay resolving it inside its sandbox |
| QUIC / HTTP/3 | not used: through a store's proxy WebKit sends HTTP/2 | `--xray-check` on a site that offers HTTP/3 |
| WebRTC | the app's TURN relay → a SOCKS5 UDP association at the relay (with its login) → the link's UDP (inside the stream for VLESS, VMess and Trojan; Shadowsocks's own UDP to the server's port) | `--xray-check`: relay candidates only, at the far side's address |
| Anything else the profile's process opens | the kernel refuses it: TCP to the relay's port only ("tcp-relay-only"), no UDP | the sandbox's closure, required at the start; the capture |
| The relay itself | its configuration: one outbound, the link's server; its sandbox: the server's port, UDP to loopback, the resolver | the capture: every packet of the relay is to or from its server; `xray_leak_check.py` knocks on the sandbox itself, with a configuration that would go anywhere |

### The relay

- **Which.** Xray-core v26.10.31 (commit a4a3dff), built by `scripts/build-xray.sh` from its source at
  the pinned commit with Go 1.27.4, reproducibly (CGO off, `-trimpath`, no VCS stamp, empty build id,
  every variable of code generation set): the SHA-256 for arm64 and x86_64 is in `scripts/xray.lock`,
  recorded on Linux by cross-compiling, and CI builds it again on macOS and must get the same bytes.
  The Go is never the building Mac's: the script fetches Go's own toolchain module for the host
  (`golang.org/toolchain`, the archive `GOTOOLCHAIN` fetches) from Go's module proxy, refuses it
  unless its SHA-256 is the one the lock records (taken of the archive whose `h1:` Go's checksum
  database logs, quoted there), keeps it in `build/xray-src/toolchain`, and builds with it alone
  (`GOTOOLCHAIN=local`). So a release Mac needs git, curl and unzip — Xcode's — and nothing else.
  `XRAY=1 scripts/build-app.sh` puts it in the app as `Contents/MacOS/LumenXray`, signed under its own
  identifier (`$BUNDLE_ID.Xray`) with the hardened runtime and no entitlement; its licences (MPL-2.0,
  where its source is, and the 42 Go modules the binary names) are
  `Contents/Resources/ThirdParty/Xray/NOTICE.txt` (`Resources/Xray/NOTICE.txt`, made by
  `scripts/xray_notices.py`), beside OpenVPN's. Nothing is downloaded at run time.
- **One per running profile**, started by the manager (`XrayRelays`), never by the profile's process —
  and one per check of a link in the Proxies section, and per virtual machine on one. In: SOCKS5 on
  127.0.0.1 at a port free when it starts, with a user name and password of 32 hex characters made for
  that launch (`XrayConfig.Inbound.random`). Out: the link's server, the only outbound
  (`XrayConfig`). The configuration goes to Xray on its standard input (`-c stdin:`), never on disk,
  in argv or in the environment (which another process of this user can read); Xray gets an
  environment of `PATH` alone, so no `XRAY_*` variable can add a configuration. The relay is ready
  once it takes the launch's login; only then is anything sent to it.
- **Its sandbox.** The relay's process starts as the app's own executable with `--xray-relay`
  (`XrayRelayLauncher`), puts itself in a sandbox the kernel holds it and every process it becomes to,
  and only then becomes Xray (`execve`): no outgoing connection but TCP and UDP to the server's port,
  UDP to loopback (the answers of the profile's UDP associations), and the system's resolver
  (`/var/run/mDNSResponder`); no file written. The kernel's rules can name a host only as "any" or
  "loopback": the server's address is held by the configuration, its port by the kernel. Binding is not
  limited (Xray sends UDP from a socket it binds to any address on a port of the system's choosing);
  what it listens on for others is its configuration's 127.0.0.1. A sandbox that does not apply is no
  relay (exit 70), and the profile does not start. Measured, not assumed: `xray_leak_check.py` starts
  Xray as the app starts a relay but with a configuration that would go anywhere, and it reaches the
  server's port and nothing else — no other port of this Mac's address, of its loopback or of a host
  outside — and writes no file, while the same Xray without the sandbox reaches all of it. (The first
  rule for loopback named "ip", and the same check found it let TCP through to every port of this Mac's
  own network address: it names UDP now.)
- **Not held by the network guard.** The guard holds only processes signed as Lumen itself, and that
  identity is also what lets a process ask the guard anything. A program of a third party that parses
  what servers send gets neither. The relay is held by its configuration and its sandbox, and the
  capture shows it reaching nothing but its server.
- **Its door.** Without the login it serves nothing: SOCKS5 without it or with a wrong one is refused,
  SOCKS4 is refused, plain HTTP gets 407. A UDP association is had only after the login, on a socket
  of its own (Xray's `TempUDPConn`), which answers only the address that association's client sends
  from (the TCP client's address, and the port of the first datagram). `xray_relay_check.py` knocks
  each way, with a control that has no login and must fail it; `--xray-check` knocks on the app's own
  relays.
- **The profile's process.** It is given the relay's route — port and login — on its standard input
  right after its grant (`ProxyRoutes`, a record that is always written, empty too), and nothing of the
  link: it never sees the link's server or secret. `ProxyConfigurationFactory` makes a link's proxy its
  relay, and with no route a proxy that does not exist — never `[]` (direct), never the server. Its
  sandbox closes TCP but to the relay's port; a process whose closure did not apply does not run.
- **Fail closed.** The relay ending while its profile runs — killed, crashed — is started again on its
  port with its login, at most twice a minute; meanwhile the profile's loads fail (nothing listens,
  failover is off). One that does not come back stops its profile, which says why
  (`launch.relayEnded`). `--xray-check` kills a relay three times under a page fetching every 300 ms,
  as the app runs it: after the first two it is started again on its port with its login and the
  fetches go through again; after the third no fetch gets through, the profile stops and says so; and
  the capture shows nothing going another way at any time. A relay is stopped after its profile's process has ended (never before,
  which would leave its port to anyone for a moment); relays an earlier run of the app left when it
  crashed are ended at the start (nobody knows their login), and every relay at quit.

### What is read, and what is refused

`ShareLink` reads, strictly — every value given to the relay is checked:

- `vless://` with RAW (TCP, with its HTTP header too), WebSocket, gRPC (gun and multi), HTTPUpgrade and
  XHTTP; TLS (`sni`, `fp`, `alpn`, `pcs`, `vcn`) and REALITY (`sni`, `fp`, `pbk`, `sid`, `spx`, `pqv`);
  the flow `xtls-rprx-vision` (and `-udp443`), on RAW with TLS or REALITY only; `encryption=none` or
  VLESS Encryption's `mlkem768x25519plus…`;
- `vmess://`, V2RayN's base64 JSON (`add`, `port`, `id`, `aid` 0, `scy`, `net`, `type`, `host`,
  `path`, `tls`, `sni`, `alpn`, `fp`), numbers and strings alike, base64 of either alphabet;
- `trojan://` (TLS unless it says otherwise), with the same transports and REALITY;
- `ss://`, SIP002 (base64 or percent-encoded `method:password`) and the legacy base64 form, with the
  AEAD ciphers and the 2022 ones (whose keys must be base64 of 16 or 32 bytes);
- a provider's subscription pasted as served (base64 of its links), as those links.

Refused, each with what is wrong, in English and Russian: the transports Xray has removed (HTTP/2 —
`type=http`/`h2` — HTTP/3, QUIC; ask the provider for XHTTP), mKCP, Shadowsocks plugins (programs of
their own), the old stream ciphers and `none`, VMess with an alterId (its MD5 authentication is gone
from Xray), REALITY without its key or server name, VMess over REALITY, flows other than vision, and
every malformed value. `allowInsecure=1` is not honoured — Xray has no such switch any more: the
certificate is checked, and the field says so; `pcs` (the certificate's SHA-256) accepts a
self-signed one. Parameters the relay does not use are left out, and none of those that could add a
destination is passed on (XHTTP's `extra`, which can name a second server; `ech`, which can name a
resolver). A link without TLS or REALITY whose traffic is readable on the way (VLESS without
encryption, Trojan, VMess with its cipher off) is said so under the field.

### Where a link is kept, and who sees its secret

- A link holds its server's secret (a user id or a password). It is kept as a proxy's password is: in
  the profile's encrypted settings (`config.bin`) and the encrypted proxy list (`proxies.bin`); synced,
  exported and shared as a profile's proxy credentials are (encrypted). Never logged: the relay's log
  is at "error" with no access log, kept in memory and written to the system log as private data; the
  app logs a link by its protocol alone. The field shows its secret as dots; a line of an import that
  cannot be read is shown as `vless://…@server:port`; the automation API names `vless://server:port`.
  The proxy list's text export writes links in plaintext, as it writes passwords — what that export is
  for.
- Formats (docs/UPDATES.md §4, R2 and R4): `config.bin` is format 2 while its proxy is a link's, a
  profile export (`.pbprofile`) format 4, the proxy list format 4 — the same numbers as an OpenVPN
  connection's, one bump for the two ("Relays", above). Versions before links (0.1.17 and
  older) refuse them as a newer version's: such a profile does not start there, its file is not written
  over, and that version's sync stops with "a newer version" until it is updated — rather than read a
  profile without its proxy, or drop the link when it writes the list back. Every other file stays as
  it was.

### Verified, and how

- `ShareLinkTests`, `XrayLinkProxyTests` (Linux and macOS): many real shapes of each kind and every
  refusal; the relay's configuration (one way in with a login, one way out, nothing resolved, nothing
  logged); a link's proxy only through its relay; the formats; the list, the import, the field's
  secret; the routes' record.
- `scripts/xray_relay_check.py` (Linux here, macOS in CI): the configuration Lumen's own code makes
  (`lumen-xray-config`) against one real Xray server with an inbound per kind — VLESS REALITY vision
  (RAW) and XHTTP, VLESS TLS vision, WebSocket and gRPC, VMess WebSocket, Trojan TLS, Shadowsocks 2022 —
  a page and UDP by an `.invalid` name through each, the door closed, with its control.
- `.github/workflows/xray-tunnels.yml` (macOS 26 and macOS 27): the reproducible build and the notices,
  those tests, the relay check, the app built with `XRAY=1` — run as a release declares it, SDK 14.0
  (on macOS 26 a copy of Xcode 26's build declaring it, as the self-test runs; a build declaring 15 or
  newer has this Mac fetch a certificate's missing intermediate outside any proxy, docs/ISOLATION_AND_
  LIMITATIONS.md §2, and the first run of this check saw exactly that) — and
  `scripts/xray_leak_check.py`: a profile on each kind,
  started as the app starts one, inside a capture of every packet of the runner (pktap: each packet
  with its process), the servers on the runner's own address so that the relays' packets are in it;
  two of the links name their server by a host name, which the runner's resolver is pointed at a name
  server of the check for, so that the relay resolves it inside its sandbox, as a provider's link has
  it. It fails on any packet of a profile's process off loopback, any of a relay to anything but its
  server, any page's name resolved on the runner, any packet to a documentation address, any packet of
  the app's processes (by pid and by name), of WebKit's or of Safari's services off loopback while a
  profile runs, and a link by name whose server's name was not asked; its controls — a DNS question the
  app asks on purpose, seen and named after the app; each relay's packets counted for its pid — must be
  seen. The page's requests to this Mac's own loopback, which the capture leaves out, are seen by the
  self-test proxy's canary there, which must take none. Passed on macOS 26.7.2 and 27.0.1 in run
  44024780666, and again with OpenVPN connections merged in and the launch step shared
  (`LocalRelays`), the relay built with the Go `build-xray.sh` fetches and checks itself, in scratch
  run 44034707092 on both (the first that knocked on the relay's sandbox from outside found its loopback rule too
  wide, run 44020981433; the first runs found the CI-only faults the commits name, and an Xcode 26
  build's SDK fetching the AIA canary, run 44012119541).

### Limits

- **The server's own name is resolved here**, by this Mac's resolver, as a SOCKS5 or HTTP proxy's
  name is: the network this Mac is on sees that a name was asked, and which. A link with the server's
  IP address asks nothing.
- **A relay per running profile**: an Xray process of some 20–40 MB each, and a link's server sees one
  account used from as many connections as profiles run on it.
- **The relay is ad hoc to each launch, its port on loopback.** Any process of this Mac can connect to
  it and is refused without the login. During a restart (a relay that ended) its port is free for a
  moment: a process of this Mac that took it then would be sent the profile's connections and login.
  That needs a program of this user's already running against Lumen; one that does can do worse.
- **UDP associations** are held to their client's address and the port of their first datagram (the
  app's clients announce none): a process of this Mac that guessed an association's port and sent to
  it first would take that association's answers — WebRTC's media is encrypted end to end, its STUN
  and TURN control is not.
- **xtls-rprx-vision refuses UDP to port 443** unless the link's flow is `xtls-rprx-vision-udp443`:
  WebRTC to a peer on 443/udp through such a link does not connect (it never goes another way).
- **What the binary could do, and does not.** Xray has features that reach out on their own — port
  mapping (UPnP, NAT-PMP), geodata downloads, an observatory, a browser dialer — each only when its
  configuration asks; the relay's configuration asks none, its environment holds no `XRAY_*`, and its
  sandbox would drop such connections.
- **Updating Xray**: change the tag, commit and Go version in `scripts/xray.lock` (for a new Go, its
  toolchain lines from `scripts/build-xray.sh --toolchain-lines`, which checks each against
  sum.golang.org), run `scripts/build-xray.sh --record`, read upstream's changes for anything that adds a connection or
  changes the SOCKS inbound's door, run this page's checks, and commit the lock with the notices.
- **A sandboxed build has no relay** (a sandboxed app's child would inherit the App Sandbox); a build
  without `XRAY=1` has none either: a link's profile does not start there, and says why. A release
  has it unless made with `XRAY=0`.

## History: the packet tunnel (until 2 November 2026)

The first design carried WebRTC in a packet-tunnel system extension: a TURN relay per profile on a
virtual address (TEST-NET-1 /24, a unique-local /64), routed into the tunnel, relaying through the
profile's proxy. It was never run on a Mac. It was replaced because it carried traffic (a mistake
could send it around the proxy), was a VPN (one at a time; a VPN icon; unsupported by Apple
without a VPN server), relied on libwebrtc gathering on the tunnel's interface (measured only with
a raw utun in CI), and could not tell profiles apart by process — the reason the relay addresses
existed. Each profile now has its own process, so the guard can hold it by process, and the relay
needs no virtual address: 127.0.0.1 is enough.
