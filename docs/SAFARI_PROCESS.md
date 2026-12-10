# Real Safari as a separate process per profile

Can the genuine Safari.app run as one isolated process per profile on macOS 14+, each with its own
website data and settings, the way this project runs one `WKWebsiteDataStore` per profile? This
document answers that from two sources: a research pass over Apple's documentation, WebKit's
source and first-hand reports, and experiments on GitHub's macOS 14, 15 and 26 runners
(`scripts/safari_process/`, `.github/workflows/safari-process.yml`), which launched Safari every way
we could find and measured what each process stores and what it sends on the wire.

## 1. Answer

**The `Safari` executable: no.** It always keeps its data in its own App Sandbox container
(`~/Library/Containers/com.apple.Safari`), chosen by macOS from its bundle identifier, code signature
and user account. A second Safari process is easy to start (`open -n`, direct exec, LaunchServices),
but it opens the same cookie file and the same localStorage and IndexedDB databases; `HOME`,
`CFFIXED_USER_HOME` and `TMPDIR` are ignored. A copy with another identity loses Apple's signature and
with it Safari's entitlements, and injection is closed by SIP (Safari is a SIP-protected platform
binary with library validation). Measured on all three runners: every second Safari process saw the
first one's cookies, localStorage and IndexedDB (§3).

**Safari's own code, Apple-signed, one process per profile with its own data: yes, two ways.** Apple
ships two siblings of the Safari executable that do keep data apart:

| | SafariForWebKitDevelopment (inside Safari.app) | Safari web app (File > Add to Dock) |
|---|---|---|
| What runs | Safari's full UI (tabs, address bar, `window.safari`), Apple-signed, from the Safari cryptex | Apple's `Web App.app` host from the Safari cryptex: Safari's version, and Safari's entitlements plus nine web-app ones (on macOS 15 and 26 minus one App Intents key) |
| One process per profile | yes, one per profile folder | yes, one per web app |
| Own data | in the folder given as `CFFIXED_USER_HOME` (`Library/WebKit/SafariForWebKitDevelopment/…`, plus caches and `Library/Safari`); no cookie, localStorage or IndexedDB marker crossed to Safari or to the other profile (measured). **Cookies are not saved to disk** in such a folder: they last until the process quits. Settings are probably not per profile: no `Library/Preferences` appeared in a profile folder, so Safari's preferences most likely stay in the account's own, shared by every dev profile (not verified) | in a per-app container inside `~/Library/Containers/com.apple.Safari.WebApp`; no cookie, localStorage or IndexedDB marker crossed to Safari or to the other web app (measured; Safari's cookies are copied once, at creation). Shared by design: iCloud Keychain AutoFill and Safari's AutoFill settings, Safari's installed extensions and content blockers (Safari 18+, turned on per app), the system proxy, and one OS sandbox container for all web apps |
| Sites | any | one site (out-of-scope links open in the default browser) |
| Own proxy | yes, but only a host:port HTTP proxy (CONNECT for https://; no SOCKS5, no credentials) for this process's WebKit loads, through WebKit's `-WebKit2HTTPSProxy` / `-WebKit2HTTPProxy` launch arguments (measured with `-WebKit2HTTPSProxy`: only the profile given one went through it; `-WebKit2HTTPProxy`, for http:// loads, is read by the same WebKit code but was not tested; WebRTC was not tested) | no: launched with `--args -WebKit2HTTPSProxy …` (the only argument tried) a web app never loaded its page. With that proxy written to the shared `com.apple.Safari.WebApp` defaults domain instead, one web app loaded and bypassed it and the other never reported (macOS 14); on macOS 26 the value did not take (one run). Per-app defaults domains were not tried, and a web app has no proxy setting of its own |
| Created by | `safari_profile.py dev-launch --profile <folder>` | Safari's UI only; `safari_profile.py webapp-create` scripts the menu |
| Catch | session-only cookies; settings probably shared between dev profiles; no App Sandbox and none of Safari's entitlements: pages see `ApplePaySession` and `PushManager`, but the process lacks the entitlements both need; no iCloud, no Safari passwords; a developer binary Apple can change or drop in any update | not a browser: one site, no address bar, no AppleScript or WebDriver; creation needs Accessibility |
| TLS / HTTP/2 | identical to Safari on the same macOS (measured) | identical to Safari on the same macOS (measured) |

`scripts/safari_process/safari_profile.py` is the prototype for both (§6).

**TLS is not a reason to run Safari.** Safari does not build its ClientHello; the operating system's
TLS stack does, for Safari and for the other apps that load through it. Every process measured here
— Safari, a second Safari, both siblings — sent the same ClientHello and HTTP/2 preface as plain
Safari on the same Mac, and the harness agrees with tls.peet.ws. What changes the fingerprint is the
macOS version (§5). This project's WKWebView profiles already match Safari on TLS
(ISOLATION_AND_LIMITATIONS.md §2).

**Where the wall is:** Safari's data follows Safari's identity, and Safari's identity is what grants
Apple Pay, Web Push, iCloud and the Keychain. You can have Safari's code with your own data folder
(SafariForWebKitDevelopment) or Safari's identity with Apple's per-site data separation (web apps),
but not Safari's identity with data folders you choose — not on stock macOS, not with any public or
private interface reachable from outside the process. The full table of what was tried is in §3,
the reasons in §4.

## 2. How Safari itself keeps data apart

Safari separates data in exactly three ways, and none of them is "one Safari process per profile".

**Per macOS user.** Safari's UI process is App Sandboxed (`com.apple.security.app-sandbox` is in its
entitlements on all three runners). Its preferences, cookies, WebKit website data and tab database
live in the user's container, `~/Library/Containers/com.apple.Safari/Data/Library/` (measured:
`WebKit/WebsiteData/Default/<origin>/<origin>/LocalStorage/localstorage.sqlite3`, `…/IndexedDB/…`,
`Safari/SafariTabs.db`, `Preferences/`); a few files stay in `~/Library/Safari` (History.db,
TopSites, favicon caches). macOS picks the container from the bundle identifier, the code signature
(bound to the container since macOS 14) and the user account when the sandbox is set up inside the
process, and points `HOME` and `CFFIXED_USER_HOME` at it. Another user = another home = another
container ([App Sandbox containers](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox),
[Safari data layout](https://github.com/moonD4rk/HackBrowserData/blob/main/rfcs/011-safari-data-storage.md)).

**Per Safari profile (Safari 17+, macOS 14+).** A named profile's website data sits in
`Container/WebKit/WebsiteDataStore/<lowercase-uuid>/` and its history in
`Container/Safari/Profiles/<UUID>/History.db` — the path WebKit builds for a data store created with
an identifier ([WebsiteDataStoreCocoa.mm](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/WebsiteData/Cocoa/WebsiteDataStoreCocoa.mm)),
the mechanism this project uses through `WKWebsiteDataStore(forIdentifier:)` (whether Safari calls
the public initializer or the private `_WKWebsiteDataStoreConfiguration` is not documented; the
isolation is the same). Per profile: history, cookies and website data, Tab Groups, favourites,
which extensions are on, Web Push subscriptions. Shared: bookmarks, passwords/Keychain, general
settings, installed extensions, the proxy, the UI process, and one WebKit Networking process — on
Cocoa every data store of a UI process uses the same network process (`ensureDefaultNetworkProcess`
in [WebsiteDataStore.cpp](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/WebsiteData/WebsiteDataStore.cpp)).
There is no API to create a profile or open a window in one: Safari's AppleScript dictionary has no
profiles ([safari-profile, tested on Safari 26.6](https://github.com/goreckim/safari-profile)), so
it is UI scripting (File > New Window > New *Profile* Window) or a Focus filter
([Apple: profiles](https://support.apple.com/en-us/105100)).

**Per web app (Safari 17+, macOS 14+).** File > Add to Dock writes a bundle with no executable to
`~/Applications`: Info.plist and an icon, with `LSTemplateApplication = true` and its own
`CFBundleIdentifier`. On macOS 26 the bundle soon carries an ad-hoc signature as well, added by the
system after it is written (LaunchServices, per Oakley); on macOS 14 and 15 it was still unsigned
when checked (§3). LaunchServices runs it with Apple's `Web App.app` from the Safari cryptex
(`/System/Volumes/Preboot/Cryptexes/App/System/Library/CoreServices/Web App.app`, present on all
three runners, same version as Safari). Its entitlements are Safari's plus nine web-app ones (TCC,
location, notification scheduling); on macOS 15 and 26 one App Intents key of Safari's is missing
(measured). Each web app is its own process with its own WebKit helpers. Its website data lives in a
nested container,
`~/Library/Containers/com.apple.Safari.WebApp/Data/Library/Containers/com.apple.Safari.WebApp.<UUID>/Library/WebKit/WebsiteData/`
(measured), so all web apps share one OS sandbox container, and the separation between two of them
is presumably Web App's own bookkeeping (an inference, not tested). Apple says a web app shares no
cookies, website data, history or settings with Safari; Safari copies the site's cookies once, at
creation, and no other website data
([WWDC23: What's new in web apps](https://developer.apple.com/videos/play/wwdc2023/10120/),
[Apple: web apps](https://support.apple.com/en-us/104996),
[tomayac](https://blog.tomayac.com/2023/06/07/web-apps-on-macos-sonoma-14-beta/),
[Oakley](https://eclecticlight.co/2023/10/05/how-do-sonomas-web-apps-work/)). The runners showed
exactly that: a new web app saw the HttpOnly and script cookies Safari had for the origin, and
none of Safari's localStorage or IndexedDB. Some things are deliberately not separated: iCloud
Keychain and credential-provider AutoFill work in web apps, Safari's AutoFill settings apply to them
(Safari 17.2+), and from Safari 18 the Safari Web Extensions and content blockers installed in
Safari can be turned on in a web app
([Safari 17.2](https://developer.apple.com/documentation/safari-release-notes/safari-17_2-release-notes),
[Safari 18](https://developer.apple.com/documentation/safari-release-notes/safari-18-release-notes)
release notes); the system proxy applies to them as to Safari.

## 3. What was tried, and what happened

Each experiment starts processes at a page of a local server that reports what storage the process
already sees, writes markers of its own (an HttpOnly cookie, a script cookie, localStorage,
IndexedDB), waits until every other process of the experiment has written its markers, and reports
again; each process is then quit and launched again alone, to see whether its markers persisted. A
local TLS server records every connection's ClientHello and, with a throwaway CA the runner trusts,
the HTTP/2 preface. No WebDriver drives these pages. Runners: macOS 14.8.9 (Safari 26.6), 15.7.9
(Safari 26.6.1), 26.6.2 (Safari 26.6.2), all Apple silicon. The results were the same on all three,
and in every round, unless a row says otherwise. The job logs of the "Safari process experiments"
workflow on this branch hold the raw data; the runs this table comes from are
[40744245384](https://github.com/dainger-spec/antifdete7329900/actions/runs/40744245384),
[40747713223](https://github.com/dainger-spec/antifdete7329900/actions/runs/40747713223) and
[40751872846](https://github.com/dainger-spec/antifdete7329900/actions/runs/40751872846).

| What was launched | Separate process | Own storage | Survives a relaunch | ClientHello and HTTP/2 = Safari's | Verdict |
|---|---|---|---|---|---|
| Safari, `open -b com.apple.Safari <url>` | — | Safari's container | yes | (the reference) | reference |
| A second Safari: `open -n -b com.apple.Safari` | yes: a new UI process with its own Networking process | **no**: it saw the first one's HttpOnly and script cookies, localStorage and IndexedDB at once, and reopened its tabs | yes (shared) | yes | not a profile |
| A second Safari with other `HOME`, `CFFIXED_USER_HOME`, `TMPDIR` (`open -n --env …`) | yes | **no**: same container; nothing was written under the other home | yes (shared) | yes | the environment is ignored |
| Safari's executable started directly with another home; URL by a PID-addressed Apple Event | yes | **no**: same container | yes (shared) | yes | the environment is ignored |
| A second Safari with `--args -WebKit2HTTPSProxy http://127.0.0.1:<port>` | yes | no (shared) | — | yes | **per-process proxy works**: that process's HTTPS went through the proxy; the first Safari's did not, except for its tab when the second process reopened it |
| Bit-identical copy of Safari.app run from another folder | yes (SIP is off on the runners) | **no**: it used Safari's own container and saw everything Safari had stored | yes (shared) | — | same identity, same data |
| Copy with a new bundle identifier, ad-hoc signed without entitlements | macOS 14 and 15: `Launchd job spawn failed` (errno 153); macOS 26: started, then crashed within seconds; kernel: `AppleMobileFileIntegrity _process_matches_constraint: Requirement not satisfied: Constraint not matched` | — | — | — | launch constraints |
| Copy with a new bundle identifier, ad-hoc signed with Safari's entitlements | no: `Launchd job spawn failed` (errno 153 on 14 and 15, 162 on 26); started directly it was killed (SIGKILL); kernel: `code signature validation failed fatally … Code has restricted entitlements, but the validation of its code signature failed` | — | — | — | AMFI |
| Safari as another macOS user, `launchctl asuser <uid> sudo -u <user> open -b com.apple.Safari` | no: `OSLaunchdErrorDomain Code=125 "Domain does not support specified action"` | — | — | — | needs that user's own GUI session |
| **SafariForWebKitDevelopment, two profile folders** (`safari_profile.py dev-launch`) | yes, one per profile | **yes**: neither saw the other's or Safari's markers | localStorage and IndexedDB yes; **cookies no**: they live in the process's memory only | yes | **works**, but cookies last one session |
| … SafariForWebKitDevelopment with the user's own home (control; last run only) | yes | its own store, apart from Safari's container | **yes, cookies included**: written to the real `~/Library/Cookies/com.apple.Safari.binarycookies` | yes | one such profile per user |
| … the second profile with `--https-proxy` (`-WebKit2HTTPSProxy`) | yes | yes | — | yes | **per-profile proxy works** |
| **Two Safari web apps** of one origin (File > Add to Dock, UI-scripted) and Safari | yes, one `Web App` process each | **yes**: neither saw the other's or Safari's markers, except Safari's cookies, copied once at creation | yes, all four markers | yes | **works**, one site per app |
| A web app launched with `--args -WebKit2HTTPSProxy …` | a process | — | — | — | never loads its start page |
| The same proxy written to the web apps' shared defaults domain (`com.apple.Safari.WebApp`; one run, macOS 14 and 26; since dropped from `experiments.py`) | a process each | — | — | — | macOS 14: one web app loaded and bypassed the proxy, the other never reported; macOS 26: the value did not take, neither reported. No proxy per web app found |

Notes on the rows:

- **Second processes share everything.** In every `open -n`, `--env` and direct-exec run the new
  process's first report already listed the other instance's HttpOnly cookie, script cookie,
  localStorage key and IndexedDB key; Safari's container files (`WebKit/WebsiteData/Default/…`,
  `Safari/SafariTabs.db`) were the ones written, and the alternative home stayed empty. The second
  process also reopened the first one's tab, so that tab's page ran in both.
- **Per-process proxy.** WebKit reads `WebKit2HTTPProxy`/`WebKit2HTTPSProxy` from the user defaults
  of a process whose bundle identifier starts with `com.apple.Safari`
  ([WebsiteDataStoreCocoa.mm](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/WebsiteData/Cocoa/WebsiteDataStoreCocoa.mm));
  as launch arguments they land in that process's argument domain only. Measured: on
  SafariForWebKitDevelopment the CONNECT proxy saw only the profile started with the argument (g5,
  never f5). On Safari itself it saw the second instance and, in 7 of 9 runs, also the first
  instance's page: in every such run the second process had restored the first one's tab and loaded
  it again. The proxy belongs to the process, but a proxied second Safari also carries the first
  instance's restored tabs through it. These are HTTP CONNECT proxies given as URLs: no SOCKS5, no
  credentials.
- **SafariForWebKitDevelopment** is Apple-signed (`Software Signing` on 14 and 15, `macOS Software
  Signing` on 26), has no hardened runtime, and its only entitlements are
  `com.apple.security.cs.allow-dyld-environment-variables` and `…disable-library-validation`: no App
  Sandbox. Its main bundle is Safari.app, so it runs as `com.apple.Safari` with Safari's UI
  (`window.safari`, Safari's User-Agent, `ApplePaySession` and `PushManager` present). With
  `CFFIXED_USER_HOME=<profile>` it wrote `Library/WebKit/SafariForWebKitDevelopment/WebsiteData/…`
  (LocalStorage, IndexedDB, ResourceLoadStatistics), `Library/Caches/SafariForWebKitDevelopment/WebKit/…`
  (NetworkCache, HSTS, CacheStorage), `Library/Safari/SafariTabs.db` and `Library/HTTPStorages/…`
  inside the profile folder, and nothing in Safari's container. Cookies are the exception: with a
  profile home they were never written to disk — not in the profile, not in the real home — even
  after a clean quit by Apple Event, so they did not survive a relaunch (macOS 14, 15 and 26), while
  localStorage and IndexedDB did. Started with the user's own home (the control, in the last run),
  the same binary did persist cookies, to `~/Library/Cookies/com.apple.Safari.binarycookies` of the
  real home (macOS 14, 15 and 26). So with a profile home the process keeps cookies in memory only:
  it writes no cookie file, in the profile or in the real home, and it does not read the real-home
  file either — the profiles relaunched after the control had written it did not see the control's
  cookies. Why was not established. At most one SafariForWebKitDevelopment profile per user — the
  one on the real home — keeps cookies across restarts. Pages see two (macOS 26) or one
  (macOS 14, 15) fewer window properties than in Safari: `MediaSessionCoordinator`, and on 26
  `DigitalCredential`.
- **Web apps.** The bundle Add to Dock writes has no executable, only `Info.plist` and an icon. Its
  signature, checked right after creation, depended on the runner: on macOS 14 and 15 none
  (`codesign`: "code object is not signed at all"); on macOS 26 an ad-hoc bundle signature
  (`_CodeSignature/`, `Format=bundle`, `Executable=…/Contents/Info.plist`, `Signature=adhoc`) in 5 of
  6 checks, the sixth still unsigned, so the system adds it some time after creation. The Info.plist:
  `CFBundleIdentifier = com.apple.Safari.WebApp.<UUID>`, `LSTemplateApplication = 1`,
  `LSTemplateApplicationParameters = {CFBundleIdentifier = com.apple.Safari.WebApp, TemplateAppUUID,
  teamIdentifier = 0000000000, defaultarguments = 1}`, `Manifest = {name, start_url}`. The
  registration is kept in `~/Library/Application Support/com.apple.LaunchServicesTemplateApp.dv/HashesV1`.
  Each web app got its own nested container,
  `~/Library/Containers/com.apple.Safari.WebApp/Data/Library/Containers/com.apple.Safari.WebApp.<UUID>/`.
  A web app reports `navigator.standalone = true`, has no `window.safari` (its only window-property
  difference from Safari), and keeps `ApplePaySession` and `PushManager`. Launched with `--args
  -WebKit2HTTPSProxy …` it never requested its start page — plausibly because `defaultarguments` asks
  LaunchServices to pass the template's own arguments, which `--args` replaces (an inference).
- **UI scripting works on the runners.** GitHub's images grant Accessibility and Apple Events (to
  Safari and System Events) to `osascript` and `bash`, so File > Add to Dock was driven by
  `add_to_dock.applescript` on all three runners. On a user's Mac the terminal needs the same two
  permissions.
- **Copies.** `ditto` was refused copying Safari.app out of the cryptex (`Operation not permitted` on
  `Contents`); `cp -R` worked. The bit-identical copy kept Apple's signature and Safari's identifier,
  and with SIP off it ran — as Safari, in Safari's container. Both re-signed copies failed even with
  SIP off: the one that kept Safari's entitlements was killed by AMFI at exec ("Code has restricted
  entitlements, but the validation of its code signature failed"; through LaunchServices:
  `RBSRequestErrorDomain Code=5 "Launch failed"`, "Launchd job spawn failed", errno 153 on macOS 14,
  162 on 26); the one without entitlements was refused at spawn on macOS 14 and, on 26, started and
  crashed within seconds after AMFI logged "Constraint not matched" launch-constraint failures.

## 4. The walls

**Safari's data follows Safari's identity, and nothing outside the process can move it.** The
container comes from bundle ID + code signature + user, chosen inside the process when the sandbox is
set up; the system itself points `HOME`/`CFFIXED_USER_HOME` at it (measured: `open --env` and direct
exec with other values changed nothing). Every WebKit data path is derived from the process's
Library and Caches directories; no defaults key or environment variable overrides them
([WebsiteDataStoreCocoa.mm](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/WebsiteData/Cocoa/WebsiteDataStoreCocoa.mm)).
The old WebKit1 keys (`WebDatabaseDirectory`, `WebKitLocalStorageDatabasePathPreferenceKey`) are read
only by WebKitLegacy. WebKit does have directory SPI (`_WKWebsiteDataStoreConfiguration`
`initWithDirectory:`, `_setCookieStorageFile`, …), but only code inside the process can call it. For
Safari that means Safari's own code: a launcher cannot inject into it (below).
SafariForWebKitDevelopment is the exception: its two entitlements (§3) exist so that `run-safari` can
load a locally built WebKit through `DYLD_FRAMEWORK_PATH`, so a launcher can also load its own code
into it (`DYLD_INSERT_LIBRARIES`), and that code could, for example, give each profile its own
cookie file through this SPI. This was not tried here, nor verified with SIP on; it also means that
anything able to set this process's environment can run code in it.
`NSWorkspace.OpenConfiguration.environment` and `.arguments` are ignored when the caller is sandboxed
([docs](https://developer.apple.com/documentation/appkit/nsworkspace/openconfiguration/environment)),
and `open --env HOME=…` was a LaunchServices sandbox-escape vector Apple closed
([CVE-2023-27966](https://nvd.nist.gov/vuln/detail/CVE-2023-27966)).

**A second process is not a second profile.** LaunchServices starts another instance on request
(`open -n`, `createsNewApplicationInstance`); it is the same bundle, signature and user, so the same
container. Each Safari process starts its own Networking process
([`_MultipleInstances`](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/NetworkProcess/EntryPoint/Cocoa/XPCService/NetworkService/Info-OSX.plist))
over the same cookie file and databases, and the second process also restores the first one's tabs
(measured: the first instance's page loaded again in the second).

**A copy is not Safari.** Since macOS 13 Safari ships in the sealed App cryptex;
`/Applications/Safari.app` is a symlink to `/System/Cryptexes/App/System/Applications/Safari.app`
(measured). Safari is a platform binary with library validation (`flags=0x2000(library-validation)`,
no hardened-runtime flag), signed "Software Signing" on macOS 14 and 15 and "macOS Software
Signing" on 26, and holds 147–162 entitlements, 74–82 of them Apple-only `com.apple.private.*`
(macOS 14–26), among them `com.apple.private.webkit.webpush`, `com.apple.private.in-app-payments` and
`com.apple.private.launchservices.templateapp.creation` (measured on all three runners). A
bit-identical copy run from elsewhere meets launch constraints kept in the trust cache by cdhash
([Apple: launch constraints](https://developer.apple.com/documentation/security/defining-launch-environment-and-library-constraints),
[Oakley](https://eclecticlight.co/2023/10/24/where-safari-hides-and-bundled-apps-crash/)). A copy with
another bundle ID needs a new signature; an ad-hoc signature cannot carry restricted entitlements
— AMFI refuses them ([Apple DTS](https://developer.apple.com/forums/thread/791996)). Measured even with
SIP off: the copy that kept Safari's entitlements was killed at exec ("Code has restricted
entitlements, but the validation of its code signature failed"), and the one without them failed
launch constraints and crashed. A bit-identical copy ran (SIP off) but was simply Safari again, in
Safari's container. Safari's UI without Safari's identity is what SafariForWebKitDevelopment already
is, signed by Apple. The WebKit XPC services
(WebContent, Networking, GPU) are shared system components every WebKit app uses, so they are not
the wall.

**No injection with SIP on.** Safari is a SIP-protected platform binary with library validation; it
does not carry the hardened-runtime flag (`flags=0x2000(library-validation)` on all three runners).
With SIP on, dyld purges `DYLD_*` for it, library validation refuses foreign dylibs, and the kernel
denies `task_for_pid`/debugger attach
([SIP runtime protections](https://developer.apple.com/library/archive/documentation/Security/Conceptual/System_Integrity_Protection_Guide/RuntimeProtections/RuntimeProtections.html)).
All of it needs SIP off (and usually `amfi_get_out_of_my_way`), which is not stock macOS.

**Another user needs its own GUI session.** Separate macOS users do give separate, genuine Safaris,
but GUI code must start inside the target user's own GUI login session
([TN2083](https://developer.apple.com/library/archive/technotes/tn2083/_index.html),
[Apple DTS](https://developer.apple.com/forums/thread/692749)). Measured: `launchctl asuser <uid>
sudo -u <user> open -b com.apple.Safari` for a user without a GUI login fails with
`OSLaunchdErrorDomain Code=125 "Domain does not support specified action"`. Apple provides no command
to create a second GUI session headlessly (Fast User Switching or a Screen Sharing "log in as
yourself" session).

**VMs are capped.** A macOS guest per profile is fully isolated (Safari, network, proxy, OS version),
but Apple silicon runs at most two macOS guests
([VZError.virtualMachineLimitExceeded](https://developer.apple.com/documentation/virtualization/vzerror/code/virtualmachinelimitexceeded)),
and GitHub's arm64 runners, being VMs, cannot run them at all.

**safaridriver is ephemeral.** Automation windows are isolated from the user's data and "like a
private browsing session … start from a clean slate"; one session per Safari; `navigator.webdriver`
is true ([About WebDriver for Safari](https://developer.apple.com/documentation/webkit/about-webdriver-for-safari)).
Safari plus Safari Technology Preview (a different WebKit build with its own container; current
builds need macOS 26.4+) is the most it gives: two
([Testing with WebDriver](https://developer.apple.com/documentation/webkit/testing-with-webdriver-in-safari)).

**The features that differ are gated by identity, not by the process.** Web Push works only for a
host app that `webpushd` accepts — current WebKit checks the host's audit token for
`com.apple.private.webkit.webpush` ([PushClientConnection.mm](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/webpushd/PushClientConnection.mm));
Apple Pay needs Safari's payment entitlements. Their *presence* in JavaScript (`PushManager`,
`ApplePaySession`) is a WebKit embedder preference (`EnabledBySetting=PushAPIEnabled` /
`ApplePayEnabled` in
[PushManager.idl](https://github.com/WebKit/WebKit/blob/main/Source/WebCore/Modules/push-api/PushManager.idl),
[ApplePaySession.idl](https://github.com/WebKit/WebKit/blob/main/Source/WebCore/Modules/applepay/ApplePaySession.idl)).
Both are off by default in WebKit on macOS
([UnifiedWebPreferences.yaml](https://github.com/WebKit/WebKit/blob/main/Source/WTF/Scripts/Preferences/UnifiedWebPreferences.yaml)),
and Safari's own (closed) code turns them on. That is why SafariForWebKitDevelopment, which runs
Safari's UI code without Safari's entitlements, exposes both objects (measured) while neither can
work there.

## 5. TLS and HTTP/2

Safari does not build its ClientHello. WebKit's Networking process opens an `NSURLSession`, and
CFNetwork / Network.framework run the handshake on the operating system's private BoringSSL; the only
TLS setting WebKit makes is the minimum version (TLS 1.2, in WebKit builds for macOS 26+)
([NetworkSessionCocoa.mm](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/NetworkProcess/cocoa/NetworkSessionCocoa.mm),
[PlatformEnable.h](https://github.com/WebKit/WebKit/blob/main/Source/WTF/wtf/PlatformEnable.h),
[Apple DTS](https://developer.apple.com/forums/thread/765432)). So the fingerprint belongs to the
macOS version, not to the process or the Safari version. Measured, with Safari 26.6.x on all three:

| macOS (runner) | Safari | JA4 | JA3 | HTTP/2 (Akamai) |
|---|---|---|---|---|
| 14.8.9 | 26.6 (19624.4.5.18.1) | `t13d2014h2_a09f3c656075_14788d8d241b` | `773906b0efdefa24a7f2b8eb6985bf37` | `2:0;4:4194304;3:100\|10485760\|0\|m,s,p,a` |
| 15.7.9 | 26.6.1 (20624.5.1.18.3) | `t13d2014h2_a09f3c656075_e42f34c56612` | `773906b0efdefa24a7f2b8eb6985bf37` | `2:0;3:100;4:2097152;9:1\|10420225\|0\|m,s,a,p` |
| 26.6.2 | 26.6.2 (21624.5.1.11.3) | `t13d2013h2_a09f3c656075_7f0f34a4126d` | `ecdf4f49dd59effc439639da29186671` | `2:0;3:100;4:2097152;9:1\|10420225\|0\|m,s,a,p` |

- Every process in §3 that loaded its page — Safari, `open -n`, `open --env`, direct exec, both
  SafariForWebKitDevelopment profiles, the web apps — sent a ClientHello identical to plain Safari's
  on the same runner in every non-random field (cipher, extension, group, signature-algorithm,
  ALPN, key-share and version lists, GREASE removed), and the same HTTP/2 SETTINGS, WINDOW_UPDATE and
  pseudo-header order. Navigations and `fetch` differ only in their request headers, as they do in
  Safari.
- The harness's own reading (`harness.py`: JA3, JA4 per the FoxIO specification, Akamai) matches
  tls.peet.ws's reading of the same Safari under safaridriver on macOS 14, 15 and 26: identical JA3
  hash, JA4 and Akamai string (on macOS 15 the first run's safaridriver session failed with HTTP 500;
  later runs matched). It also reproduces published captures:
  `t13d2014h2_a09f3c656075_e42f34c56612` for Safari 18.4 on macOS 15.4 and
  `t13d2013h2_a09f3c656075_7f0f34a4126d` for Safari 26.4 on macOS 26.4
  ([testssl.sh](https://github.com/testssl/testssl.sh/blob/3.3dev/etc/client-simulation.txt)).
- macOS 26 adds the X25519MLKEM768 key share
  ([WWDC25 314](https://developer.apple.com/videos/play/wwdc2025/314/)), and WebKit's build for
  macOS 26 sets the TLS 1.2 minimum, so `supported_versions` drops 1.0/1.1
  ([PlatformEnable.h](https://github.com/WebKit/WebKit/blob/main/Source/WTF/wtf/PlatformEnable.h));
  WebKit builds are per macOS version, so this too goes with the macOS version. macOS 14 still offers
  signature algorithm `0x0203`, which macOS 15 dropped; JA3 cannot tell macOS 14 from 15
  (`773906b0…` on both). macOS 14 sends Safari 17's HTTP/2 SETTINGS and `m,s,p,a`; 15 and 26 send
  Safari 18's.

What can differ at the network level is above TLS: iCloud Private Relay carries all of Safari's
traffic but only plain-HTTP traffic of other apps ([Apple DTS](https://developer.apple.com/forums/thread/683957)),
Advanced Tracking and Fingerprinting Protection hooks into Network.framework for Safari, and WebKit
picks its newer HTTP loader for Safari and for apps linked against the macOS 15 SDK or later. Private
Relay needs iCloud+, which the runners lack, and ATFP was not exercised here. The loader choice did
run, but every process measured here counts as Safari to WebKit (bundle identifier
`com.apple.Safari*`), so all of them used Safari's loader; a WKWebView app linked against an older
SDK gets the older loader, whose HTTP/2 SETTINGS and header order may differ from Safari's. That was
not measured here; this project's own match with Safari was measured separately
(ISOLATION_AND_LIMITATIONS.md §2).

## 6. The prototype

`scripts/safari_process/`:

- **`safari_profile.py`** — Safari's code as one process per profile.
  ```bash
  # Safari's UI with its own data folder (SafariForWebKitDevelopment), optionally its own proxy
  python3 scripts/safari_process/safari_profile.py dev-launch --profile ~/SafariProfiles/a https://example.com
  python3 scripts/safari_process/safari_profile.py dev-launch --profile ~/SafariProfiles/b \
      --https-proxy http://127.0.0.1:3128 https://example.com
  python3 scripts/safari_process/safari_profile.py dev-open --profile ~/SafariProfiles/a https://example.org
  python3 scripts/safari_process/safari_profile.py dev-quit --profile ~/SafariProfiles/a
  python3 scripts/safari_process/safari_profile.py list --profiles ~/SafariProfiles

  # A Safari web app per site (Safari's entitlements, its own data)
  python3 scripts/safari_process/safari_profile.py webapp-create "Shop A" https://shop.example
  python3 scripts/safari_process/safari_profile.py webapp-launch "Shop A"
  ```
  A `dev` profile is a folder; the process gets it as `HOME` and `CFFIXED_USER_HOME` and keeps its
  website data, caches and Safari files there — but not cookies, which last until the process quits
  (§3). URLs and quit requests go to the process by PID (a GURL / quit Apple Event: macOS asks once
  for Automation permission), so several profiles run side by side. A clean quit (`dev-quit`) keeps a
  profile's localStorage and IndexedDB, but its cookies are lost all the same. `webapp-create` drives
  File > Add to Dock through System Events (the terminal needs Accessibility).
- **`experiments.py`** — everything in §3, using `safari_profile.py` for the two working paths:
  `python3 scripts/safari_process/experiments.py --out build/safari-process --setup-hosts --trust facts reference baseline webapps webapp-proxy open-n env-home exec-home sfwd copy other-user`
  (`--setup-hosts`, `--trust` and `other-user` use sudo: hosts entries, a throwaway CA, a throwaway
  user — meant for disposable machines).
- **`harness.py`** — the report page and server, the TLS/HTTP2 capture (JA3, JA4, Akamai), a logging
  CONNECT proxy; `test_harness.py` checks it (JA4 against the FoxIO examples, capture with curl).
- CI: `.github/workflows/safari-process.yml` runs the tests on Linux and the experiments on
  macos-14, macos-15 and macos-26; results are in the job log and the `safari-process-*` artifacts.

## 7. What this means for Lumen

- **Keep WKWebView.** On the network, real Safari per profile gains nothing: the ClientHello and
  HTTP/2 preface are the operating system's, given an app linked against the macOS 15+ SDK (§5), and
  this project's profiles already match Safari on them. It would also lose the per-profile proxy:
  Safari has one proxy for all its profiles, and the only per-process knob is an HTTP CONNECT proxy
  through launch arguments, with no SOCKS5 and no authentication, against
  `WKWebsiteDataStore.proxyConfigurations` per data store here.
- **What Safari's identity gives is Apple Pay and Web Push that work, and only Apple-signed Safari
  processes have it.** SafariForWebKitDevelopment does not (it only shows the objects). A web app
  holds Safari's Apple Pay and Web Push entitlements (measured), and Apple documents Web Push for web
  apps ([WWDC23](https://developer.apple.com/videos/play/wwdc2023/10120/)); whether Apple Pay works in
  one was not tested (§8). So the likely options for "Apple Pay / Web Push must work" are a web app
  per site (Apple Pay still to be verified there with a Wallet card), or Safari itself with Safari's
  own profiles (one process, no per-profile proxy).
- **SafariForWebKitDevelopment is not something to ship.** Cookies do not persist in a profile
  folder, which alone rules it out for profiles people sign in with, short of the untested injection
  route in §4. It is also a developer executable without the App Sandbox, run with Safari's bundle
  identifier; Apple can change or remove it with any Safari update, and nothing in it is documented. It is useful as a measurement target: Safari's UI on a
  data folder we choose.
- **Two findings for the app itself.** (1) Within one app, every data store shares one WebKit
  Networking process (WebKit routes all sessions of a UI process to one network process on Cocoa);
  profiles are separate network sessions there, not separate processes. Process-level separation per
  profile would need one app process per profile. (2) WebKit decides "this is Safari" from the main
  bundle identifier (`com.apple.Safari`, Safari Technology Preview, or any `com.apple.Safari.*`;
  [RuntimeApplicationChecksCocoa.mm](https://github.com/WebKit/WebKit/blob/main/Source/WTF/wtf/cocoa/RuntimeApplicationChecksCocoa.mm))
  and gives such a process a few Safari-only defaults, such as the `WebKit2HTTP(S)Proxy` user
  defaults and the newer HTTP loader. `PushManager`/`ApplePaySession` are not among them: Safari's
  own code turns those preferences on (§4).

## 8. Caveats

- **SIP is disabled on GitHub's macOS runners** (`csrutil status`: disabled, on all three). Storage
  isolation does not depend on SIP (the App Sandbox works either way), but anything SIP guards —
  launch constraints for copies, `DYLD_*` stripping, debugger attach — behaves more permissively on
  a runner than on a stock Mac. The copy experiment's results are therefore an upper bound; the SIP-on
  behaviour in §4 comes from Apple's documentation and first-hand reports, not from these runs.
  SafariForWebKitDevelopment was run with SIP off; WebKit's own `run-safari` uses it on ordinary
  developer Macs, but it was not verified here with SIP on.
- Apple Pay and Web Push were checked for presence only (`typeof ApplePaySession`, `typeof
  PushManager`), not for function, in every process including the web apps: that needs a Wallet card
  and an APNs-backed push service.
- The web apps were created from a plain-HTTP local origin; their scope is that origin. Cookie copy at
  creation took cookies only, as Apple documents.
- Research hosts some subagents could not reach (eclecticlight.co, support.apple.com, webkit.org)
  were read through search excerpts; claims that rest on them are marked by their links.

## 9. What a shipping competitor does: BlackBird 2.5.19 (measured)

BlackBird (`cc.blckbrd.BlackBirdMac`, Team ID `DC2528FGSC`) is an anti-detect browser for macOS that
looks, to a user, as if it opened Safari's own window per profile. It does not run Safari, and it does
not run one of Safari's Apple-signed siblings (§1). It hosts **Safari's private UI frameworks inside
its own process**, one such process per profile. Measured on macOS (Apple silicon) with the app
running and one profile open: `pgrep`, `sudo launchctl procinfo`, `sudo lsof`, `ps -Eww`,
`codesign -d --entitlements`, `nm -mu` and `strings` over the bundle.

**One process per profile.** The manager process (`.../MacOS/BlackBird`, no arguments) spawns the same
executable again per profile:

```
BlackBird --session-id=<profile UUID> --native-storage-proof=<base64 JSON> \
          -AppleLanguages ("de-DE") -AppleLocale de-DE
```

Every WebKit helper of that profile reports `responsible pid` = the child and
`responsible path = /Applications/BlackBird.app/Contents/MacOS/BlackBird`, so the `WebContent`,
`Networking` and `GPU` processes seen while it runs are plain WKWebView helpers of the child, not
Safari's. The base64 argument is a licence binding (`"purpose":
"blackbird.native-profile-storage-binding"`, an account ID, a profile ID and a digest) and names the
scheme `"construction": "safari-profile-v2"`; passing it in `argv` makes it readable by any process of
the user.

**Why the separate process.** It buys what a single process cannot: `AppleLanguages`, `AppleLocale`
and `TZ` are read once per process, by WebKit for `Accept-Language`, `navigator.language(s)` and
`Intl`/`Date` — the limitation this project documents in `HostIdentity.swift` (`WebContentLanguage`),
where the first profile launched decides for the whole run. A process per profile makes each profile's
language and time zone native rather than a script override.

**Safari's own UI, by `dlopen`.** The profile process has
`/System/Library/PrivateFrameworks/Safari.framework` and `SafariShared.framework` open, down to
Safari's nibs (`StartPageCollectionSectionTitleView.nib`, `StartPageEmptyFolderItem.nib`,
`StartPagePasswordBreachWarningCollectionViewItem.nib`) and Safari's localized strings for the
profile's language (`de.lproj/Localizable.strings`), plus `PasswordManagerUI.framework`. The binaries
carry `" SafariShared not loaded?"` as a diagnostic, so this is the normal path, not a fallback.

**Private WebKit API.** `strings` over the main binary and `BBNativeNoiseSafari.framework` shows
`_WKWebsiteDataStoreConfiguration`, `_WKProcessPoolConfiguration`, `setInjectedBundleURL:`,
`setInjectedBundlePath:`, `injectedBundleInitializationUserData`, `_WKInspector`,
`_WKIconLoadingDelegate`, `_WKResourceLoadInfo`, and a path to Safari's injected bundle
(`Safari.framework/.../PlugIns/Safari.wkbundle`). None of these appear in `nm -mu`: they are loaded by
name at runtime. **The injected bundle was not in use when measured** — `lsof` over the profile's
`WebContent` processes shows no `.wkbundle` and nothing of BlackBird's mapped into them, so the web
processes run stock WebKit.

**Profile state in Safari's own file formats.** Under
`~/Library/Application Support/BlackBird/SafariFullGraph/<profile UUID>/`: `Bookmarks.plist`,
`History/History.db`, and a `PrivateSafariState/` directory holding `PerSitePreferences.db`,
`TabSnapshots/Metadata.db`, `BlockedBannerHighlights.db`, `Embeddings.db`,
`IgnoredSiriSuggestedSites.db`, `UserDefinedContentBlockers.db` — the databases Safari keeps in its
container, written per profile by Safari's frameworks pointed at that directory. Favicon and link
metadata caches (`Cache/favicons.db`, `Cache/LPLinkMetadata.db`) sit alongside.

**Everything is configured by environment variable** on the child process (`ps -Eww`), which is also
how the feature set reads:

```
BB_WK_DATASTORE_MODE=safari-profile-v2     BB_WK_DATASTORE_MODE_SOURCE=default
BB_SAFARI_CHROME=1                         BB_FULL_SAFARI_APPGRAPH=1
BB_FULLGRAPH_APPLE_HISTORY_VIEW=0           BB_FULLGRAPH_BLACKBIRD_HISTORY_WINDOW=1
BB_FULLGRAPH_KEEP_APPLE_HISTORY_MENU=1      BB_FULLGRAPH_ALLOW_NATIVE_BOOKMARKS_VISUALS=1
BB_FULLGRAPH_ALLOW_NATIVE_SIDEBAR_UPDATE=1  BB_FULLGRAPH_FAST_STARTUP=1
BB_OVERRIDE_LANGUAGES=de-DE                 BB_OVERRIDE_TIMEZONE=Europe/Berlin
BB_APP_LANGUAGE=1                           BB_UPDATE_USER_AGENT_AUTOMATICALLY=1
BB_NATIVE_AUTOFILL_ENABLED=1                BB_SEARCH_ENGINE=google
BB_ALLOW_QUIC=1                             BB_QUIC_FULL_TRANSPORT=0
BB_STORE_BROWSER_CACHE=1                    BB_SHOW_IP_CHANGE_WARNING=0
BB_RANDOMIZE_NEW_PROFILE_WINDOW_SIZE=1
DYLD_INSERT_LIBRARIES=/Applications/BlackBird.app/Contents/Frameworks/SafariZoomFix.dylib
```

So: Safari's chrome with their own history window over it, per-profile language and time zone at the
process level, a per-profile randomized window size, and a dylib of their own inserted into each
profile process to patch Safari's zoom behaviour.

**No special entitlements.** The signature carries only Developer ID keys, and notably **no
`com.apple.security.app-sandbox`**:

```
com.apple.security.cs.disable-library-validation       com.apple.security.cs.allow-jit
com.apple.security.cs.allow-dyld-environment-variables com.apple.security.cs.allow-unsigned-executable-memory
com.apple.developer.authentication-services.autofill-credential-provider
com.apple.developer.system-extension.install           com.apple.security.automation.apple-events
com.apple.security.network.client / .server            com.apple.security.device.camera / .audio-input / .microphone
com.apple.security.personal-information.location       keychain-access-groups: <team>.cc.blckbrd.BlackBirdMac,
                                                                               <team>.cc.blckbrd.vault.autofill
```

Its provisioning profile ("BlackBird Host") adds the NetworkExtension provider types, including
`packet-tunnel-provider-systemextension` — the mechanism this project used until 2 November 2026
(its network guard is now a content filter, `content-filter-provider-systemextension`). Nothing in the list is Apple-granted private entitlement: the whole of the
above follows from **not being sandboxed** plus `disable-library-validation` and
`allow-dyld-environment-variables`, which is what lets an unsandboxed process `dlopen` the private
Safari frameworks and insert its own dylib. This project signs its default build **with** App Sandbox
(`Resources/PrivacyBrowser.entitlements`) and treats `PrivacyBrowser-NoSandbox.entitlements` as a
debugging build, so this route is closed in the shipping configuration as it stands.

**What is worth taking, in order.** (1) One process per profile, for native per-profile
`AppleLanguages`/`AppleLocale`/`TZ` — the only item here that removes a limitation this project has
documented rather than adding surface. Keys must not travel in `argv`, where BlackBird puts its
licence blob. (2) `_WKWebsiteDataStoreConfiguration` for explicit per-profile WebKit directories,
alongside the public `WKWebsiteDataStore(forIdentifier:)` already used, in the style of
`WebKitPreferences.setBool`. (3) Per-profile window-size randomization. Hosting Safari's private UI
frameworks is a separate decision with a different risk profile: it requires giving up the App
Sandbox, and Apple can change or remove those frameworks in any update.

### 9.1 Hosting Safari's own window: measured, and what each blocker was

Safari's window class does run in a foreign process. On macOS 27.0.1 (Safari 26, framework build
22625), from an ad-hoc signed probe (`scripts/safari_chrome_probe.swift`), `BrowserWindowController`
was created, its window nib read, and the window shown on screen. Getting there meant four
blockers, each named by its own crash:

1. **A missing singleton.** `-windowDidLoad` sends new-window telemetry, which reads
   `WBSFeatureAvailability` and asserts: *"sharedSearchEngineObserver" in
   `+[WBSSearchEnginePreferenceObserver sharedObserver]`*. The frame under it in the trace names the
   cure, `+setUpSharedObserverWithSearchProviderContext:`, and it accepts `nil` — no context object
   is needed. In Safari this call comes from its app delegate.
2. **Safari's preferences are unreadable.** Its frameworks read the `com.apple.Safari` domain,
   which in a foreign process resolves to Safari's own container and is refused: *"accessing these
   preferences requires user-preference-read or file-read-data sandbox access"*. Everything they
   would have read comes back `nil`, and the first `-addAttribute:value:range:` with a `nil`
   `NSColor` (the address bar's "Not Secure" badge) is turned into a crash by
   `+[NSApplication _crashOnException:]`. `CFFIXED_USER_HOME` moves the domain into a directory of
   ours (§9, and `--paths` confirms `NSHomeDirectory()`, Application Support and Caches all follow),
   which is both the fix and the per-profile layout; a seeded `com.apple.Safari.plist` there is what
   supplies the values rather than skipping them. (Measured later, CI run 457: with
   `CFFIXED_USER_HOME` the domain is no longer refused, but it is kept in the account's real
   `~/Library/Preferences`, not in the profile's directory — no preferences file appeared in a
   profile's home. What it fixed was the refusal; ISOLATION_AND_LIMITATIONS.md, "Preferences".)
3. **The main bundle is not Safari's.** Its chrome asks the main bundle for icons by name — CoreUI
   says so: *"unable to find a bundle 'NSBundle </tmp>' with identifier '(null)'"* — so icons are
   `nil` and an array built from one throws, in
   `-[UnifiedField _assistantButtonIconForContentOption:withSparkle:]`. Falling back to the private
   frameworks' own bundles in `+[NSImage imageNamed:]` was not enough for that button, which fetches
   its icon another way; stubbing that one method cleared the address bar entirely.
4. **Swift preconditions in features that need Safari's services.** Past layout,
   `-windowDidLoad` calls `autoTabClusteringEnabledDidChange` →
   `_setUpClusterManagerIfNeeded`, whose Swift code traps (SIGTRAP, `__swift__destructor` in the
   frames). Stubbing that method alone left a second failure on Macs where Safari enables
   automatic grouping. See §9.2 below.

5. **A delayed trap, after the window is already up.** About five seconds after the page loads, a
   timer in `-[BrowserNavigationDelegate _cachePageTextSoon]` donates the page's text to Siri
   intelligence, which asks `+[WBSHistoryController existingSharedHistoryController]` and traps
   (`EXC_BREAKPOINT`, `SIGKILL`, `termination namespace FOUNDATION`), because this process never
   built Safari's history controller. Nothing visible uses it, and stubbing the donation keeps the
   window alive. Worth noting as a kind: a hosted chrome can be killed by something that runs on a
   timer, so "the window opened" is not the end of the measurement.

6. **A new tab.** The start page's onboarding section
   (`-[StartPageOnboardingSectionProvider reloadData]`) traps the same way the tab clusters do, and
   takes every new tab with it. Stubbed.

**`CFFIXED_USER_HOME` is the one that matters.** Blockers 2 and the rest of the nil values are the
same fact seen from different places: without a home of its own the process is refused Safari's
preferences and databases, so colours, text metrics and the autofill store all come back empty — the
address bar draws its text on top of itself and the search field does nothing. Give the process a
directory of its own at launch (it is read once, at process start, so this means `execv`-ing into a
process that has it, which is what `SafariChrome.relaunchWithProfileHomeIfNeeded` does) and those go
away on their own; the nil-tolerance patch that stood in for them was then removed, and nothing
needed it. Hosting Safari's chrome therefore *requires* the per-profile process, rather than merely
benefiting from it (§9 item 1).

**The second wave: the menu bar.** Nothing on the keyboard worked at first — no ⌘T, no ⌘N, no ⌘L —
and not because those commands failed: on macOS the shortcuts live in the menu bar, and this process
had none. Safari's is in `MainMenu.nib` inside Safari.app; loaded with `NSApplication.shared` as the
nib's owner (which works precisely because `NSApp` is Safari's own `BrowserApplication`), it comes up
with eight menus, and its items reach Safari's window controller through the responder chain by
themselves. Installing it also starts the rest of Safari's application, which brought four more
blockers, each closed in one line:

7. **WebKit's own "Safari only" check.** Safari's web-extension configuration calls
   `-[WKWebViewConfiguration _setShouldRelaxThirdPartyCookieBlocking:]`, and WebKit refuses anyone
   else: *"may only be used by Safari"* (`NSObjectNotAvailableException`). Not the sandbox and not
   the signature — a check inside WebKit on who the caller is. Made to do nothing, which is also
   what we want: that switch relaxes third-party cookie blocking.
8. **Safari's web extensions.** Their SQLite store migrator walks a directory derived from Safari's
   container. Stubbed, and not only to stop the throw: extensions installed in Safari have no place
   in a profile here, and one set of them would be shared by every profile.
9. **Directories Safari has no path for.** Several of its background services list directories that
   do not exist in this process, and `-[NSFileManager enumeratorAtURL:…]` and
   `-contentsOfDirectoryAtURL:…` throw on a nil URL. Both answer "nothing" now. The lesson that
   saved the round: patch the method that *throws*, not the one that is at fault — the latter may
   live in a framework that is not loaded yet, and a class that is not registered cannot be patched.
10. **A keyless dictionary write.** Something scheduled on the main queue stores under a nil key.
    The block tail-calls `-setObject:forKeyedSubscript:`, so it never appears in a backtrace and no
    debugger can name it; the write is dropped and logged.

11. **The app-link banner's tracker.** A page that an app or a web app of the Mac opens (the
    owner's: youtube.com) has Safari offer "Open in …" in a banner, which first asks
    `+[WBSAppLinkBannerTracker sharedTracker]` whether it was dismissed. The tracker reads its file
    lazily, on a queue of its own, from `-_filePath` — nil in a profile's process — and
    `-[NSURL initFileURLWithPath:isDirectory:]` threw "nil string parameter" there; nothing caught it,
    and the process ended (31 October, 1 November). Its `-load` and `-_saveOnInteralQueue` do nothing
    in a profile's process now: dismissals are remembered while the profile runs. A page with a Smart
    App Banner (`apple-itunes-app`) never brings this tracker up — measured, branch
    claude/measure-banner — and a CI runner has no app for any address, so the self-test asks the
    tracker as the banner does, in a profile's own process; without the change the process ends
    there, with the owner's exception (CI 571, macOS 26 and 27).

Two things about method: every stack logged through `os_log` was cut off after about seven frames,
which hid the callers that mattered for three rounds — log one frame per line. And an exception has
no `callStackSymbols` before it is raised, so the preprocessor reads the live stack with
`backtrace()` instead.

A third, learnt the hard way (2026-10-30, ⌘, in a profile's window on the owner's Mac): the
exception preprocessor is a chain. CoreFoundation installs one, and that one is what writes an
`NSException`'s call stack into it. The hook here used to replace it rather than call it, so every
exception went on without its call stack; AppKit, catching one in its run loop, then aborted in
`-[NSException hashString]` (`_HIE_CaptureExceptionTelltaleOnce`) — a crash with an empty
"Application Specific Information" where AppKit would otherwise have logged the exception and gone
on. The hook now lives in `ExceptionLog` (every process, from `main`): it calls the preprocessor it
replaced first, writes each exception's name, its reason with addresses, paths and quoted text cut
out (in clear; the full reason privately) and its frames, and also hooks `reportException:` and the
uncaught-exception handler. `Lumen --exception-check` throws one in the run loop with these
hooks and, with `--replacing`, the earlier way; the self-test runs both. The name of a nib AppKit
could not load, and the bundle it looked in, stay in clear: they are the system's and the app's
files (a bundle outside `/System` and `/Applications` keeps only its own name).

Nibs Safari's controllers make themselves: the Bookmarks sidebar
(`-[AnnotatedBookmarksSidebarViewController _addTableView]`) makes its cells with
`-[NSNib initWithNibNamed:bundle:]` and the main bundle — this app, not Safari.app — and AppKit
threw where Safari finds them (on the owner's Mac, macOS 27: the process went down, and once
exceptions were lived through, the sidebar did nothing). Both that initializer and AppKit's
`-_initWithNibNamed:bundle:options:` behind it make a nib the given bundle lacks from Safari's own
file. `LumenProfile --nib-check` makes the sidebar's nibs the same way in a process like a
profile's, and the self-test fails unless each comes from Safari's file with nothing thrown.

What the hosted chrome does once all of that is in place, measured by hand: the window with Safari's
toolbar, tab bar and address bar; our `WKWebView` rendering in its tab; the sidebar, built from
`LibraryViewController.nib` out of Safari.app; the start page; new tabs and new windows; tab groups;
the keyboard; and the address bar searching and completing with Google as the engine — the providers
come up loaded (six of them, with both a search and a suggestions template), once
`+[WBSSearchProvidersController shared]` is made to hand out the instance that was loaded rather than
the bare one the base class creates.

The working invocation of the probe, as a record of what each piece answers:
```
CFFIXED_USER_HOME=<profile dir> ./sprobe \
  --prepare \                      # +[WBSSearchEnginePreferenceObserver setUpSharedObserver…:nil]
  --tolerate-nil-attributes \      # skip nil values in -addAttribute:value:range:
  --bridge-images \                # +[NSImage imageNamed:] falls back to the Safari bundles
  --stub image/UnifiedField/_assistantButtonIconForContentOption:withSparkle: \
  --stub nil/BrowserWindowController/_setUpClusterManagerIfNeeded \
  --try-init BrowserWindowController --show-window
```

Two things this does not tell us. The window was reached with telemetry and two features stubbed and
`nil` attribute values dropped, so what it draws is Safari's chrome minus whatever those supplied;
and the list is specific to this Safari build — each of the four is a private method or an
undocumented singleton, and any macOS update can add to it. That is the cost the competitor pays
with its own patch dylib and its `BB_FULLGRAPH_*` switches, and it is the reason items 1-3 of §9's
"what is worth taking" do not depend on any of this.

### 9.2 A profile in Safari's chrome: how the two halves join

#### Keeping the first tab on Macs with automatic grouping

Safari 27 decides whether to group tabs using the availability of its topic generator and a
policy. In the 27.2 build examined here, the page clustering getter checks a system feature
flag. The topic generator in SafariShared consults `GenerativeModelsAvailability` for a
specific use case and compares the returned availability. Machine model and OS version
alone cannot predict this answer. We did not inspect customers’ intelligence preferences.
The fix requires no change to them. With grouping available and the normal enabled policy, the old host skipped creating
Safari's cluster manager but still let Safari sort tabs. During window creation,
`-[BrowserWindowController _sortTabViewItemsIfNeeded]` asked that missing manager for an
arrangement. We observed `setTabViewItems:nil` on a controller that already held one item.
Deallocating the item closed its WebKit page. The window and address field survived. New Tab
then tried to insert at `NSNotFound` in an empty controller and sorting discarded that tab too.
This happens before an HTTP response. A proxy retry or a second window repeats the same setup.

`SafariChrome.disableHostedTabClustering` runs before creating Safari's application object.
The hosted process reports automatic grouping unavailable and skips the incompatible manager
and its dependent sorter. When that manager is disabled, the host also sets the effective
decision in `-[AppController isAutoTabClusteringEnabled]` to false if the method signature
matches. On Safari 27.2 both the settings change handler and the sorter consult this decision.
Keeping it off protects the first tab even if the availability and sorter overrides are
unavailable. This leaves manual tab groups, the system Safari preferences and
saved profile data alone. Startup and Return can still recover in a tab of the same window.
Neither recovery creates another window. An accepted request is followed across view changes.

There is also a check at the point where the page was lost. In a disposable build with
the three optional overrides removed, the native sorter passed nil 91 ms after entry to
the window factory, while the controller still held the only tab. The factory returned
76 ms later. On reopen we observed the same call with one tab, then with two when
clicking New Tab. A check after window creation would already be too late.

When the host disables the manager, it also checks the signature of the inherited
`setTabViewItems:` setter on `BrowserWindowTabViewController`. Only that subclass
gets the override. If the argument is nil and tabs exist, keep those items attached.
AppKit declares a nonnull array. Forward all arrays including an explicit empty list,
so closing or replacing tabs still works. This relies on the argument and controller
state alone. The stack and timings above were collected in the experiment only.

Exercise this independently in a disposable debug profile on Safari 27.2.

```sh
python3 scripts/check_first_safari_launch.py build/grouping/Lumen.app --missing-hooks --toolbar
```

The test lets Safari make its real sorting decision and keeps the original missing
manager condition. It requires evidence of the rejected nil before window readiness,
actual rendered content on first launch and reopen, and both tabs after New Tab.
The normal run must render without this intervention. The separate empty strip fixture
passes an explicit empty array and checks recovery after actual removal.

For a negative control on 26B131 we built a disposable copy with the single
source change `let preservesTabs = false` and repeated the same device decision
with all three optional overrides absent. On both launches the first attachment
reported zero tabs, no selection and no profile page. Recovery hit an invalid
insertion and expired. With the setter protection both launches reached first
non-empty layout. The support timeline recorded one retained tab inside the
factory on both launches and two retained tabs on New Tab. With the normal
overrides enabled both device decisions rendered twice without invoking this
fallback. These observations isolate the loss on this host. The historical ZIPs
lack the evidence needed to attribute every white window to this mechanism.

Restoring a saved strip has a separate race. The first selected item used to leave the restore
queue before a window task submitted its address. Switching tabs immediately cancelled that
task and left the old selection blank. Submit the request to the saved item before revealing
the strip. The window still tracks the first paint and transport errors for the selected page.
The switch check counts requests by address even when responses arrive out of order.

To exercise the device-dependent branch on Safari 27, run the following in a GUI session.

```sh
CONFIG=debug SANDBOX=0 APP_DIR=build/grouping scripts/build-app.sh
LUMEN_TEST_TAB_CLUSTERING=1 COLD_TAB_ONLY=1 scripts/address_bar_check.sh build/grouping/Lumen.app build/grouping/check google
LUMEN_TEST_TAB_CLUSTERING=1 python3 scripts/check_tab_restore.py build/grouping/Lumen.app --case switch --count 12 --selected 4
```

The debug fixture changes only Safari's availability answer before normal host setup. The
window, tab controller and navigation are real. The check requires a selected, attached tab,
one window, rendered content and the profile store. It exercises direct and proxy connections.
Run again without the environment variable for the machine's normal capabilities. The older
customer archives show the navigation and insertion failures but do not record feature availability.

In a local comparison on Safari 27.2, the 0.1.48 startup code with the capability enabled
lost the tab, returned no WebKit navigation on search and opened two extra windows.
Reopening the same disposable profile with the host fix rendered Google in one window
without clearing the profile. A useful control is to keep the capability enabled across
both launches. Changing machines or network routes at the same time obscures the cause.

#### Reproducing a failure immediately after installation

On Safari 27.2, a fresh profile needs no restored tabs or typing to hit the failure.
In a disposable debug process we varied only the answer to
`+[WBSTopicGenerator isTopicGeneratorAvailable]` between two fresh homes with the old
grouping configuration. Safari made its own page clustering decision. The rest of the
host, including same-window recovery, was identical.

| Device answer | Grouping configuration | First open |
| --- | --- | --- |
| Off | Old | Google rendered |
| On | Old | Safari lost the only tab and WebKit closed the page |
| Off or on | Current | Google rendered in one native window |

In the failing case Safari reported one tab becoming zero about 1.1 seconds after child
start. The first attachment sample had no selection. The later attempt to insert a tab
also failed. Only after the startup observation finished did the test type a search.
That produced `addressRefused`, `unavailableRequested` with origin `addressNavigation`,
and `noticeShown`. A second replay matched both text fields in the actual sheet to
the title and message in the customer screenshot. We reproduced the blank page before input. An alert shown without
any input could still have another origin. Reopening this same sealed profile with the
device answer still on and the current grouping configuration rendered Google.

Run the ongoing check with the debug app above and internet access in a GUI session.

```sh
python3 scripts/check_first_safari_launch.py build/grouping/Lumen.app
```

This creates two isolated homes, verifies the original Safari decision in each and
opens the default page twice per profile. It checks the real foreground page, store,
selection, DOM, a small in-memory WebKit image for nonuniform pixels, and the support
ZIP while the window is open. No pixels are saved. Only explicit startup and early input tests sample pixels. The check never disables the normal protections. The experiment
with the old configuration used a separate local build. On macOS 27.0 the same
experiment recorded the tab disappearing, an address refusal and the notice, then a
confirmed frame with the fix in the same profile. The sheet text was independently
read only on macOS 27.2.1.

For a control against the actual 0.1.48 sources, use a checkout containing commit
`63b704f6658c6c322fbbb2cf1a12223ee8f88d74` and a Mac that supports both decisions.

```sh
python3 scripts/check_safari_048_control.py build/grouping/Lumen.app
```

The script builds an isolated copy of that commit with a test input and a window
counter. It leaves the old window creation, grouping policy and recovery code intact.
The control must load Google twice with grouping unavailable. With grouping available,
both old launches must show a native window without a selected tab and fail to render.
A network failure alone cannot satisfy that assertion. The current app must then render
on all four launches. The check looks again after the old attachment timeout to catch
late loss or extra windows. It never runs the old code against real profiles.

#### Different outcomes on the same Mac

On build 26B131 with Safari 27.2, the effective decision also reads the integer
`TabClusteringPolicy` from the browser defaults when clustering is available.
Lumen routes those defaults to the profile. A clean profile in this experiment
had no saved key and read 1. A user need not have changed any preference.

We followed one disposable profile through three launches per row and build.
Both test builds logged the saved key's presence, the value read, Safari's
effective decision, selection and visible window count. Only the test process
received a simulated topic answer. The policy experiment wrote the preference
in the disposable home between launches and sealed it again. System Safari
preferences stayed untouched.

| Input across launches on the same physical Mac | 0.1.48 rendered Google | Fixed build rendered Google |
| --- | --- | --- |
| Unmodified device answer, direct | yes, yes, yes | yes, yes, yes |
| Topic off, on, off, default policy, direct | yes, no, yes | yes, yes, yes |
| Same sequence through a local SOCKS5 tunnel to Google | yes, no, yes | yes, yes, yes |
| Topic on throughout, saved policy 0, 1, 0, direct | yes, no, yes | yes, yes, yes |

In every failed middle launch the old browser reported automatic grouping on
and already had a window with no selected tab at the early observation.
The fixed browser kept the selection with either input. To check both directions
of change across launches, run `check_first_safari_launch.py` as above with
`--transition --toolbar`. Add `--proxy-port PORT` for a running
`selftest_proxy.py --live-google` with HTTP on PORT and SOCKS5 on PORT + 1.

In one 0.1.48 support report, 10.15 seconds elapsed from the first window
to an invalid insertion, followed by a failed New Tab and a second window.
The old control exhibited that sequence after 10.21 and 10.17 seconds. The
ten-second attachment deadline accounts for the similar timing. It identifies
the recovery path but cannot establish the original cause on that customer's
machine. The old reports contain no record of the effective grouping decision.

#### Recovery when the first tab disappears for another reason

On Safari 26.0, which lacks the grouping methods, an isolated test removed the
only tab before the first request. Removing it before the startup loop learned
its identity allowed the old recovery to run. Removing it just after selection
left the window empty on both launches. The loop was still waiting for the
old identity. If an interaction superseded startup, Return in the empty window
could reach a detached controller, fail to start navigation and show the same
warning. This experiment injects the loss. It cannot identify what emptied
a customer's window.

During initial attachment, require the same native controller to report zero
items for a second, no selection or visible page, no competing window or sheet,
and no observed interaction. Before a request is accepted, ask Safari once
for a tab in that window. Resume the normal profile store, navigation and
frame checks. An unknown tab count, a slow connection or a transient
missing selection does not satisfy this condition.

A separate regression test removes the only tab immediately after WebKit
accepts the built-in Google home request. The earlier loop stopped repairing
as soon as the request was accepted. Both launches stayed empty in this test.
The discarded item no longer had a usable attached page.

For that exact built-in home only, remember weak references to the original
controller, sole item and page. Permit one replacement if the same controller
stays empty, the original item and page are detached, no commit was observed
and no transport retry is pending or spent. Forget the detached navigation
before stopping it. Check ownership again after cancellation. This also covers
a single saved tab at exactly the default home. A configured start address,
search, other saved URL or explicit navigation has no such permission.
The support event `defaultHomeLost` records this branch. Look for a subsequent
submission and frame in the same window. The injected loss tests the recovery
boundary. Older customer reports cannot establish whether loss followed a request.

After interaction the automatic path stands down. An explicit address submitted
from a window with no original tab or page can use the existing same-window
replacement path if the strip is still verifiably empty. A later edit or
navigation supersedes this request.

Run `python3 scripts/check_safari_empty_strip.py` from a committed checkout in
a logged-in GUI session with access to Google. It applies the destructive fixture
only to a temporary source copy, uses disposable homes and checks the support
archive while the window is visible. It exercises loss before selection, after
selection and after submission. It also checks an explicitly configured Google
home and an explicit address distinct from the startup URL. The latter models the interaction marker
before typing through the address field. Each case must render twice in one
native window with one profile tab and no warning.

#### The same warning without entering an address

Two customer stacks (0.1.38 and 0.1.44) pass through AppKit button tracking,
Safari's `openNewTabAsynchronouslyInCurrentContext:completionHandler:` and
an out-of-range insertion in NSTabViewController. A later exception was recorded
as already announced. This is a second route to the same warning.

On 27.2.1 we built the 0.1.38 sources with the device input above and a toolbar
probe in a disposable profile. Before input, there was no selected tab, no page
and no notice. Posting only a mouse down and up to Safari's New Tab button
produced a sheet matching both strings from the screenshot. No search or key
event was involved. With availability off, the old build opened a second tab.
With the current grouping policy and availability on, the first Google page
remained rendered after opening the second tab and switching back. On 27.0
the old failing run entered the same exception handler and a modal NSAlert.
We did not read its text there. A warning before *any* interaction remains
unconfirmed.

Pass `--toolbar` to `check_first_safari_launch.py` to cover this gesture. The
first launch is observed without input. The second launch clicks the actual
toolbar control after checking the page, returns to the original tab, checks
its content and pixels, then verifies the support archive still lists two
tabs in one window. The report records the time of the first locally observed
window interaction. It does not collect keys, click coordinates or control names.

#### Running the same checks on different Macs

Once `.github/workflows/safari-startup.yml` is on the default branch, select
**Native Safari startup and saved tabs** in Actions and run it on the candidate
branch. The two jobs record the actual OS and Safari versions, including cases
where the browser is newer than the OS. Review both jobs and the individual
results. The workflow is manual, needs no release credentials and publishes
no app. The artifacts contain test logs from disposable runners for seven days.
The local 0.1.48 control above is separate and needs the historical commit.

Run in a logged-in GUI session. Use unsandboxed debug and optimized apps built from
the same source. Copy the same two bundles to each test Mac to avoid changing both
the compiler and the runtime. Use a new output directory for each run.

```sh
python3 scripts/check_safari_startup_matrix.py build/debug/Lumen.app build/optimized/Lumen.app build/startup-results
python3 scripts/check_first_safari_launch.py build/debug/Lumen.app --native --toolbar
python3 scripts/check_first_safari_launch.py build/debug/Lumen.app --native --search
```

The matrix verifies local bundle signatures, records the executable hashes, Mac model,
OS build and Safari version, and checks native startup directly and through a local
SOCKS5 relay to Google. The debug runs also inspect the live support archive and the
previous child's seal and exit. Where grouping exists, the check varies the simulated topic
answer in both directions across reopening the same profile. This exercises a change
in eligibility without claiming to migrate a Mac account. Safari 27.2 on macOS 26
can lack all four grouping methods. Only an explicit absence of all four exempts the
simulation. Native startup and restoration still run. The other checks use local
fixtures for typing, navigation refusal, an unresponsive server, switching tabs,
multiple windows and slow restoration. Review each failure in the private output
folder. The separate optional `--search` sends the fixed query “swift language” to
Google and checks for a rendered search document. A redirect to a consent or challenge
page may fail this stricter check even when the window remains usable.

For release data compatibility, `bash scripts/check_profile_upgrade.sh --modern 63b704f6`
writes a fixture with the 0.1.48 storage code, restores and undoes a restore with the
current code, then reopens with the old reader. Use the original no-argument invocation
as well for older formats without checksummed restore points.

#### Checking the effective grouping decision independently

On Safari 27.2 (26B131), run the same debug check with
`LUMEN_TEST_TAB_CLUSTERING=1 LUMEN_TEST_NATIVE_TAB_SORT=1`. This leaves availability
enabled and lets Safari run its original sorter. The host still skips the incompatible
manager. This deliberately removes two protections for the experiment. Production builds
ignore the fixture flags.

In a paired local test with these conditions, omitting the policy override lost the first
page on both launches. Safari reported a change from one tab to zero and a missing selection.
WebKit then closed the page. The replacement tab met the same fate. With only the policy
override protecting the manager, the initial Google page rendered on both launches.
The wider regression test used to force WebKit's loading getter to return true on
a completed document. The system log showed LinkPresentation abandoning that view
and fetching the old address independently for metadata. This accounted for the extra
request observed in that fixture. The server now holds an image request open. The
test requires a refused navigation while the previous view is genuinely loading and
still checks exact document and image counts.

#### Typing before the first response

There was a second failure even with the first tab intact. On 27.0 and 27.2.1 a
delayed BrowserWindowController update could reflect the opening URL into the
active editor and select all after typing began. The next key removed the prefix.
The trace reached the editor through Safari's coalesced updates and
`_updateUnifiedFieldTextNowForTab:url:isSelectingNewTab:`. Changing just the
text replacement left the selection change in place.

Safari 26.0 on build 25A354 reproduced the lost prefix with a delayed
opening response through SOCKS5. Its controller instead uses
`_updateUnifiedFieldTextNowIsSelectingNewTab:` with a single Boolean argument.
If the newer method is absent, check the older signature and the URL getter.
Read the selected item and the controller's live URL during the edit. Let
the native update through on a mismatch or an unknown address. The cancellation
probe exercises the matching native method on each build.

The host checks the method signatures before intercepting this update. Once
the user edits during opening, defer only the refresh for the opening address,
the same selected tab and its active editor. Let changes of tab or address through.
Submitting relinquishes the guard. While this first request is pending, an
unmodified Escape in that editor cancels the draft through Safari without
also stopping WebKit. Marked text retains native handling. On ordinary end
of editing, ask Safari for a fresh update if one was deferred. No keystrokes
are replayed.

The matrix keeps the first HTTP response outstanding until a second address
arrives, directly and through SOCKS5. It checks the literal input, the replacement
document in the same tab, and the reopened document. A separate search edit
forces the late callback, verifies the text and selection and cancels with Escape.
The original document must then be visible with its correct address. These tests
also require painted content and use disposable profiles.

A separate fixture commits HTML headers and the document head, then delays the
body beyond the cover deadline. A slow document or an obscured window can miss
the two-second observation. The cover still comes off on time. A passive check
can record a later frame for the same history entry, selected tab and view. It
never submits another request. The test requires both the original deadline and
a later confirmation, as well as the rendered document in a single tab.

Of the eight December 6–10 support exports reviewed through 0.1.48, seven
report the same OS build (26B131) and Safari 27.2. Five of those seven contain
the address recovery log immediately preceding the shared alert in the corresponding
code path. This matches the refused search in the controlled run.
An earlier 0.1.31 export and the 0.1.38 logs show a nil object passed to navigation
registration. The 0.1.38, 0.1.39 and 0.1.44 logs include invalid insertion assertions.
The 0.1.48 log on Safari 27.0.1
records eight corrected insertion indices, six missing navigations and one opening deadline
with no accepting profile view. These are counts of log lines. The old reports cannot
establish the grouping decision on any customer's Mac. Use the per-run evidence in
[the support ZIP](SUPPORT_DIAGNOSTICS.md) for that distinction.

The December 6 21:27 export illustrates why the alert alone is ambiguous.
The system log records window creation at 21:21:18. At 21:21:33 the gesture
handler reaches New Tab and AppKit rejects insertion. At 21:21:50 the web
search stack reaches `addNavigationNeedingNewProcess:` with a missing
navigation. At 21:21:52 address recovery reports refusal. All six insertion
exceptions caught by the run loop across the three affected reports include
the New Tab action. The older logs combine processes and do not prove that
one window produced every line. None of these stacks establishes the time
or cause of a separate sheet shown without interaction.

#### Comparing with BlackBird 3.0.8 and 3.0.9

Two Safari sessions launched on this Mac each ran in a separate BlackBird process with
Safari, SafariShared and WebKit mapped. The supplied bootstrap log records network admission
and cookie preparation before navigation. Inspection of this version's executable found
a path that can report the topic generator available and a path for an in-memory tab
collection. These observations do not establish which optional paths ran in either
session or their failure rate on other Macs.

In the local arm64 3.0.9 executable the regular session path at `0x10043ee70` reaches
`0x100c060a0`. The loader at `0x100c023f8` uses `dlopen` on the system Safari framework.
The session path prepares the application and document controller, including a path
that changes the existing application object's class to `BrowserApplication`. Lumen
requests that class's shared application directly. Both reach the native
`+[BrowserWindowController openEmptyBrowserWindowController]` factory (indirect call at
`0x100c08dc0` in this BlackBird image). These addresses are before relocation.

The optional setup reached via `0x100c068b4` includes a method replacement at
`0x100c53898` whose implementation returns true for topic generator availability.
Another path returns an in-memory tab collection configuration. Copying the availability
answer alone reproduced the failing branch in the old Lumen host with its manager disabled.
The useful comparison is whether the first page survives setup through layout. No change
to customer storage, system preferences or the window type was necessary.

The executable also contains a restore path that delays work for an inactive
window, native tab-state restoration paths, and a path using the original
`BrowserTabViewItem.loadURL:`. The bootstrap logs confirm cookie preparation
before first navigation. We could not establish which tab path ran for any
particular user or how BlackBird handles a deferred Return. Lumen uses the
native tab loader for an explicit address on a fresh Favorites page when no
completion is selected. Its restore queue tracks window and tab identity so a
background window can continue without taking keyboard focus. The `focus-pair`
fixture switches windows while the queue is still running and checks the editor.

In a live 3.0.9 session the bootstrap log recorded proxy preflight,
storage preparation, a windowless phase, cookie preparation and network
admission. In the system log one WebKit page survived from construction through
main-frame commit and first non-empty layout. An additional provisional failure
with code -999 followed successful layout. A failure count alone would misclassify
this launch. The interval between window creation and navigation cannot establish
an intentional delay. Lumen support exports now correlate these stages per page.

In the 0.1.48 control with grouping available, the first browser page closed
357 ms after construction. Safari logged a missing selection before that close.
There was no WebKit load request for that page. Three more pages subsequently
closed. With availability off, the original page reached a non-empty layout.
This is a controlled device decision on one Mac. It does not identify every
customer's failure or establish comparative failure rates.

In a disposable Lumen home, making SafariTabs.db inaccessible after store preparation
produced Safari's tab collection setup error. Google still rendered on both launches.
Forcing the topic generator to report availability with the normal host protections also
rendered twice. Keep the profile's existing tab storage. Switching all profiles to an
in-memory collection would put saved groups at risk without addressing the observed
loss during sorting.

#### Connecting Safari's pages to a profile

Hosting Safari's window is one thing; making the pages in it belong to a profile is another, and the
way that looked obvious is the wrong one. Putting a `WKWebView` of ours into Safari's tab works
visually and achieves nothing: Safari's address bar, bookmarks, links and menu all navigate through
`-[BrowserViewController _loadURLRequest:tabLabel:lifetime:…]`, which drives Safari's *own* web
view, with Safari's data store and no proxy of ours, while our view sits underneath (measured: the
window looked blank, and the page that did load came from Safari's engine). Taking that method over
is worse: it also writes the pending navigation, the tab's label and the back-forward bookkeeping,
so skipping it crashes the chrome on the next thing that reads any of them — on typing an address
and on every new tab.

The seam is one factory. Every web view Safari's chrome creates for page content comes from
`+[WebKitPreferencesManager contentWebViewConfigurationForBrowsingMode:profileIdentifier:…]` (with a
`jitEnabled:` variant and a `readerWebViewConfigurationForBrowsingMode:…` sibling). Patched, it
returns Safari's own configuration — its preferences, its process pool, its content controller —
with the profile's `WKWebsiteDataStore` in it, which carries the profile's proxy because that is
where this project sets proxies, plus the profile's scripts. Measured: three factories patched, and
one line in the log per web view Safari builds, each naming the profile whose data it got; the
chrome navigates, opens tabs, keeps its history and draws its start page as Safari does, and the
pages load as the profile.

One trap worth naming: those three factories do not share a signature — one takes a `BOOL` where the
others take an object. Typing that argument as `AnyObject?` in the replacement had ARC retain the
value `1`, and no profile would start at all. Lumen checks the return type and each argument before
installing a replacement. The JIT variant forwards an `ObjCBool`, the other two forward an object
pointer, and all three preserve the unmanaged return. A changed signature skips that factory and
fails the release check. Safari versions that omit an optional variant use the existing initializer path.

**The factories are not enough (measured).** On the CI runner's macOS 26 the hosted chrome's web
view reached `-[WKWebView initWithFrame:configuration:]` with a configuration *not* built by the
patched factories: only the patch on the initializer gave it the profile's store. A patch on the
factories alone is therefore a chrome that loads as this Mac — the most likely cause of the leak
the owner saw. The whole set of measures that hold a profile's process to its proxy since then —
every web view at its initializers, every other store closed, the process's own connections
through the proxy, preferences pinned against Safari re-applying its own, Safari's and the system's
services that would fetch from another process refused, Handoff off — is `ProfileNetworkGuard`,
described in ISOLATION_AND_LIMITATIONS.md §4a together with the capture that checks it on every
push. The process's network report counts the web views only the initializer caught
(`webViewsCaughtByNet`), so the same measurement can be read on any Mac without taking the net away.

AutoFill is installed into Safari's content controller with its handlers when the profile is
applied to it (`BrowserSession.applyProfile`), and Safari's own state in the profile's home is
sealed between runs like everything else (`SafariHomeVault`).

**Safari's windows are the profile's windows** (2026-10-30, after the owner's Mac showed otherwise).
The profile's process used to know only windows of its own: closing Safari's last window left the
profile running with none, and a quit or a stop left Safari's windows up while the data was sealed —
whose store their pages kept in use, so all five attempts failed (1 + 2 + 3 + 5 + 8 s of waiting)
before the seal was forced, and ⌘Q looked like it did nothing for twenty seconds. Now
`SafariChromeHost` watches Safari's browser windows: the last one closing quits the process (which
seals); a quit closes them first, before anything is sealed, then closes the pages Safari keeps for
reopening closed windows (`ProfileNetworkGuard.closeEveryPage`), and the retries are short. The
manager shows the profile as being encrypted from the moment the process starts sealing, and the
process tells it how the seal went (`ProfileSealReport`: forced or not, attempts, seconds); the
self-test wants a stop of a profile in Safari's chrome done within 15 s and says whether the seal
was forced.

**Which private pieces this needs.** `SafariChrome.expectedPieces` lists every class and method
reached for by name. `LumenProfile --check-safari-chrome` prints which this macOS has (CI runs it;
it loads Safari's frameworks in a temporary home of its own, held to a closed proxy, as a profile's
process does, and removes the home afterwards);
a missing structural piece means the profile opens our own window, a missing network piece is a lock
of the guard that is not there, and both are shown to the user; a stubbed method a Safari build
does not have is only listed (on macOS 26, `+[WBSSearchProvidersController shared]` and
`-[BrowserWindowController _setUpClusterManagerIfNeeded]` are not there — they are in the Safari of
macOS 27.0.1, where they crashed a hosted chrome).

The six structural methods also have their calling conventions checked before AppKit creates the
application object. The normal launch reports a native window once a visible or minimized window
has Safari's controller. A windowless warm-up reports readiness separately in the startup log.
The full CI workflow checks the same candidate ZIP on macOS 26 and 27.

## Sources

Primary: Apple developer documentation and DTS answers linked above; WebKit source
([WebKit/WebKit](https://github.com/WebKit/WebKit), `main` as of October 2026); the runners' own
`codesign`, `sw_vers`, `csrutil` and file listings (the `facts` step of the workflow). Secondary:
[Howard Oakley](https://eclecticlight.co/), [tomayac](https://blog.tomayac.com/2023/06/07/web-apps-on-macos-sonoma-14-beta/),
[a macOS 14.3.1 LaunchServices dump](https://github.com/JJTech0130/launchservices/blob/cfd49f75854df2311a4db53be1266854fe36beb5/samples/all.txt),
[testssl.sh client simulations](https://github.com/testssl/testssl.sh/blob/3.3dev/etc/client-simulation.txt),
[curl-impersonate signatures](https://github.com/lexiforest/curl-impersonate/tree/main/tests/signatures),
[FoxIO JA4](https://github.com/FoxIO-LLC/ja4/blob/main/technical_details/JA4.md),
[TrackMe (tls.peet.ws)](https://github.com/pagpeter/TrackMe),
[actions/runner-images](https://github.com/actions/runner-images/blob/main/images/macos/scripts/build/configure-tccdb-macos.sh).
