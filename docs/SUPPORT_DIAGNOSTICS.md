# Reading a Lumen support ZIP

In Settings → Diagnostics choose **Collect diagnostics**. When possible collect while the
affected window is still open, ideally within 30 minutes of the incident. If the user
already closed it, collect before trying more launches. Ask for the approximate local time of the incident. There is no upload in this
flow. Treat the ZIP as private and share it only with the intended support team.

## Find the launch

1. Open `summary.txt`. Read the newest launch first. Losses of the selected tab appear
   below the launches when macOS supplies the corresponding event. An older loss can
   remain in the report after a successful reopen. Match the time and the launch identifier.
   Timestamps in the timeline are UTC. Unified log lines carry their own offsets. The profile number is the position
   in the exported `state.json`, not a number parsed from a user's profile name. A profile
   that is locked or no longer listed can have a null number.
2. Check `manifest.json` for missing sources and limits. A missing event can mean the event
   was never reached, the process stopped, the OS withheld evidence, or collection missed it.
3. In `state/launches.json`, compare the affected run with a successful run. Use the same
   run ID in `logs/profile-timeline.jsonl`. Within a run, elapsedMS uses system uptime from
   the manager's start of the attempt. PID identifies the process concerned, including when
   the manager reports the child's exit. Separate windows using the window number.
4. Inspect `state/windows.json`. Match the top-level request UUID to the sample and its run ID.
   Live replies are included even if the journal could not save them.
   Other samples are captured at the first confirmed frame, opening deadlines and notices.
   The live request has a shared two-second deadline across children. An unanswered request
   does not, on its own, prove a hang. Only native windows are counted, including minimized
   windows. Up to 16 are described per sample. No pixels are captured.
   `visiblePage` means a front web view exists. `windowUnoccluded` means AppKit considered
   some part of the window visible at sampling time. An absent field is unknown. When false,
   WebKit may suspend animation callbacks even for a loaded document. Compare the deadline
   and live samples. Neither field proves that the user could see the page content.
5. Match the PID and time to the Lumen logs, framework signals and any matching crash.
   Framework warnings also occur on healthy launches. Compare the same stage on both runs.

## Interpreting a white page

| Observation | Next evidence to inspect |
| --- | --- |
| missingTabArrangement | Safari passed nil to the tab list setter while tabs existed. Lumen kept the reported number of tabs attached. Check the next frame and live selection. The optional clustering.preservesTabs field records installation of this check. Older reports lack it. |
| defaultHomeLost | The sole tab disappeared after WebKit accepted the built-in home. Check whether the same window recovered and rendered. |
| emptyStripRecovery | Lumen attempted to create a tab in the same window after confirming an empty native strip. Check hadSelection, afterReturn, the next submission and the live window. The attempt alone does not prove a rendered page or the cause of the loss. |
| selectedTabLost | Safari reported a nonempty strip becoming empty and its selection missing. Compare the time with opening, invalidInsertion and any pageClosed events for this run. A normal window close can also close a page. |
| No child started | Check proxy preflight, authorization, archive conflicts and home preparation. A cancelled launch can stop here too. |
| Child exited before nativeWindowReady | Check the last stage, process exit signal, store preparation, compatibility inventory and crash offsets. |
| A window exists but has zero listed tabs | Check clustering overrides, attachment changes, invalidInsertion, missingNavigation and the exception stack. A missing tab count is unknown. |
| submitted with accepted false | WebKit did not return a navigation or threw. This alone says nothing about the proxy. Identical refusals can be sampled once per five seconds. |
| provisionalFailure | Check the error domain, code, underlying code, whether it matched the opening request and any later retry or commit. URL error -999 often accompanies a superseded request. |
| committed followed by deadline | Inspect the frame check, selected tab, visibility, loading progress and WebContent PID. A committed history item can also be an error page. Look for a later frameConfirmed. A background window or delayed body can miss the initial deadline even though the page subsequently renders. |
| firstWindowInteraction | Once per profile process, the existing local window monitor marks the first observed left or right mouse press or key press in a browser window. Compare its time with tab loss, navigation and the first notice. No key, location, target or event type is saved. A missing marker is inconclusive, particularly for automation, older reports or a truncated timeline. |
| openingEditPreserved | Safari tried to reflect the opening address after editing began. Lumen deferred that refresh. This records neither the address nor the typed text. |
| frameConfirmed | The existing document readiness check saw the expected document through two animation frames. This cannot verify visible pixels or future navigations. |
| firstAttachment in a launch | First observed selection, tab count when known and page attachment. A missing selection may recover. Check subsequent events before diagnosing loss. If the initial observation has no selection, Lumen also samples the window once. |
| unavailableRequested | The shared “Safari could not complete this action” message was requested. The origin distinguishes refused address navigation, inspector and menu, key, click or other exceptions. No typed text or menu title is recorded. The last request appears in the launch summary. |
| noticeShown | Lumen presented a notice. Match the preceding request or exception by run and time. Other notices can also reach this path. A request alone does not prove presentation because a notice may already be open. |

`safari-chrome.txt` runs in a temporary home with a closed proxy. Its optional clustering
answer is a capability observation at export. The launch's clustering event records which
overrides actually installed. Neither establishes what a particular user's unmodified
Safari would have done earlier. Export never calls the original capability getter in a live
profile, navigates a page, changes a proxy or opens a replacement browser window.

## First navigation in WebKit

Read `logs/startup-layout-30m.jsonl` by run, page and milliseconds from child
start. It covers the first 90 seconds of recent launches when macOS retained
the events. Page numbers are temporary within each run. Multiple documents
can use one page, and a process swap can change the page. Compare the times
with the profile timeline and window samples.

* A page created and closed before navigation near `selectedTabLost` suggests
  tab loss. Normal helper pages also close during startup.
* A main-frame start followed by failure before commit warrants checking the
  numeric code and transport events. A later cancellation can follow success.
* A commit followed by `firstNonEmptyLayout` means WebKit laid out content.
  Check window visibility separately. Missing events are inconclusive.

The export omits subframe navigations, raw WebKit page identifiers, addresses
and message text.

## Network and system evidence

* `state.json` contains the profile settings and any matching **cached** proxy verdict,
  measurement time, latency and UDP result. Compare with the launch's proxyProbe,
  proxyResponse, webRTCProbe and webRTCDecision. A configured relay cannot prove that a
  specific call connected. Transport samples include web view, proxy and TLS check counts.
* `state/network.json` describes global route presence, interface family, DNS server count
  and system proxy flags at export. These do not establish the actual exit IP of a page.
  `state/network-guard.json` requests aggregate counters from Lumen's signed guard only.
* `state/system.json` gives hardware, OS build, uptime, disk space, memory pressure when
  available, screen dimensions and resource use of the manager and its known children.
* `logs/tab-events-30m.jsonl` queries the last 30 minutes separately so that ordinary
  framework errors cannot crowd out a tab mismatch. Only known event types, counts,
  selection status and timing are retained with process and run information. A redacted
  or unfamiliar mismatch remains unclassified. Page closures can be normal and the
  report makes no assumption that adjacent records refer to the same window.
* `logs/framework-signals-30m.jsonl` projects selected Safari, WebKit and network error or
  fault records in up to 48 recent profile processes to known categories and signals.
  No Apple message bodies are copied. The other logs are limited to Lumen's subsystems.
* `state/crashes.json` checks up to 24 recent LumenProfile IPS files smaller than 4 MiB.
  It requires the recorded child PID and launch time within five seconds. Only recognized
  exception families, a numeric termination code and selected frame offsets are retained.
  An empty list does not exclude a WebContent crash or an OS kill.

## Missing recent log lines

Check the manifest status of `logs/this-run.txt`. Export records a random boundary in
the manager's logging subsystem and checks whether the process log has caught up. The
boundary is excluded from the exported text. A second read shares the same eight-second
budget. Seeing the boundary does not prove that macOS retained every earlier message.

* `partial-recent-unconfirmed` means the newest messages may still be missing.
* `partial-system-log` means the report also used the already filtered recent system log.
  Only records matching this PID at or after its kernel launch time qualify. The extra
  section can overlap with a partial process read. No system fallback runs inside App Sandbox.
* `unavailable` means there was no usable source for that section. Check the independent
  profile timeline. Archive size limits can also truncate the section and change its status.

## Only the start page returned

Compare consecutive launches of the same numbered profile on the same Mac.
`state.json` reports the current effective setting as `restoreTabsForProfile`.
It can differ from the setting at the time of the incident.

* In the earlier run, check `tabsStopped` and any `tabsWriteFailed`. A successful
  stop with zero pages requests removal. If `retainedPrevious` is true there was
  no final replacement. A prior checkpoint may exist. A missing stop event can
  also mean an interrupted process or an incomplete journal.
* In the next run, `tabsRead.decision` distinguishes an absent file, a successful
  read, a disabled switch, a temporary profile and disabled history.
  `tabsReadFailed` carries numeric errors. The report never contains saved URLs.
* For multi-tab native restoration, compare the counts with `tabsAssembled`.
  These are the items created before navigation. A partial construction preserves
  the previous layout. A single page follows ordinary startup. Check attachment,
  navigation and frame events separately. An item count cannot confirm rendering.

## Storage and validation

The manager writes typed launch events in its local vault directory under
`Support.noindex`. Profile processes send bounded technical fields over the existing
channel. The journal is separate from encrypted browsing data. It contains random local
profile IDs, timestamps, technical settings, counters, failure codes and process metadata.
The directory is owner-only, excluded from backup where supported, and denied to the hosted
profile sandbox. Two generations of at most 1 MiB each rotate on writes. Inactive files
can remain on disk until another launch. Export reads up to 48 hours and decodes records
again. Previous app versions cannot supply these events retroactively. The in-process
fallback has no separate child journal. The whole ZIP payload is capped at 16 MiB plus
manifest and ZIP framing. Unified logs have separate collection deadlines and size limits.

Run `PB_SELFTEST_ONLY=diagnostics <app>/Contents/MacOS/Lumen --self-test` for the archive,
privacy canaries, rotation, expiry, malformed records, link refusal and crash matching.
The shared self-test preamble also checks the kernel UDP socket table. Run
`COLD_TAB_ONLY=1 scripts/address_bar_check.sh <app> <output> google` for two disposable
native profiles. The fixture collects a real ZIP from each open profile and verifies a
live reply and navigation evidence. In debug builds only, set `LUMEN_SUPPORT_FIXTURE_DIR`
to a private existing directory to keep the two test ZIPs for inspection. The same setting
with `--address-bar-check --startup-google` captures the result of each launch before the
profile closes, including a failed launch that still has a window. These archives include
local Lumen system logs. Do not publish them.

When a new tab stays on the Start Page, look for `newTabAddress` in the profile
timeline. This means the profile sent a literal web address to the selected
Safari tab while handling Return. No address is recorded. Compare subsequent
window samples and stop counts. Dispatch alone cannot prove that a page loaded.
A missing event is normal for searches, suggestions and existing web pages.
