# Safari's subsystems in a profile's process

What Safari's frameworks bring up in a profile's own process, whether a profile needs it, what it
does there now, where its data goes, and what checks it. Owner's request, 1 November, after a
profile ended on youtube.com in Safari's app-link banner tracker: "until this list exists we do not
know how many such crashes are still ahead".

**How it was made.** A census of the objects alive in a profile's own process (`heap` on the process,
a debuggable build), with Safari's window open, a page loaded through the profile's proxy and the
app-link tracker asked once (branch `claude/measure-banner`, CI 571, macOS 26.6 and 27.0.1); the
list of what that process wrote in the profile's home; Safari's path getters that answered nil
there; and what this build does to each subsystem (`SafariChrome`, `SafariPaths`,
`ProfileNetworkGuard`, `HandOffs`). About 430 classes of Safari's images had live objects; they
are grouped below by what they do. **A census shows what is up after one page, not what a person
reaches by using every menu**: the menu walk (docs/SAFARI_MENU.md) is that, and what it brings up
beyond this is not yet counted.

**Measured** means a run shows it; **not measured** means only the code or the census says so, and
the row says what would show it.

## Needed, and working in the profile

| Subsystem (Safari's classes) | Data, in the profile's home | Checked by |
|---|---|---|
| Window, tabs, toolbar, address bar (`BrowserWindowController`, `BrowserTabViewItem`, `UnifiedField…`, `UnifiedTabBar`, `ToolbarController`) | window and UI state: the profile's defaults domain (`Library/PrivacyBrowser/SafariDefaults.plist`) | self-test "Safari chrome" (65 checks), menu walk |
| Navigation and page delegates (`BrowserNavigationDelegate`, `BrowserUIDelegate`, `BrowserInputDelegate`) | — | self-test "Safari chrome" |
| Ours, in Safari's window: whose window it is — the profile's chip at the toolbar's trailing end (a titlebar accessory) and its name before the window's title (`SafariProfileMarker`, 15 November) | — | self-test "Safari's window, every day": a page measures the same with it and without (first CI run pending) |
| Menu bar (Safari's `MainMenu.nib`) | — | menu walk (fails on change) |
| Search providers and the address bar's local completion (`SearchProvidersController`, `Safari::UnifiedFieldCompletionController`, `CompletionListCollectionViewController`) | the profile's defaults | self-test (Safari's services set as the profile needs them) |
| Favicons, touch icons, template icons (`FaviconProvider`, `WBSFaviconProviderDatabaseController`, `TemplateIconCache`) | `Library/Safari/Favicon Cache`, `Template Icons` | capture's coverage (a SKIP on runners: Safari fetched no touch icon there) |
| Link metadata of tabs (`WBSLPLinkMetadataProvider`, `WBSLPLinkMetadataSQLiteStore`) | `Library/Safari/Metadata Cache/LPLinkMetadata.db` | packet capture only |
| Top sites (`TopSitesController`) | `Library/Safari/TopSites.plist` | — |
| Per-site settings (`WBSPerSitePreferencesSQLiteStore`, zoom, pop-ups, downloads, content blockers, Lockdown Mode preference managers) | `Library/Safari/PerSitePreferences.db` | — |
| User-defined content blockers (`WBSUserDefinedContentBlockerSQLiteStore`) | `Library/Safari/UserDefinedContentBlockers.db` | — |
| Highlights (`HighlightManager`, `WBSBlockedHighlightsBannerSQLiteStore`) | `Library/Safari/BlockedBannerHighlights.db` | — |
| Tab snapshots, previews (`TabSnapshotCacheWithPersistence`, `TabPreviewController`) | the profile's caches | — |
| Reader, find, media and autoplay state, pinned and closed tabs | — | — |
| The tabs a profile leaves open (Settings → Startup → Restore tabs) | The profile updates its encrypted `tabs.bin` during browsing when a complete native strip is available. Stop waits for the current write. `SafariTabs` builds the native strip, selects the saved item and queues the other pages. The sequential menu path remains available on incompatible versions. | [Local restoration checks](TAB_RESTORE.md) and the Safari window self-test |
| Downloads | where Settings → Downloads says, outside the profile's encrypted storage: taken at WebKit's own download interface (`HostedDownloads`, 15 November), not by Safari's `DownloadsManager`, whose services a profile is refused; View › Show Downloads (⌥⌘L) lists the run's files | self-test "Safari's window, every day" (first CI run pending) |

## Needed, and not working in the profile

| Subsystem | What happens | Where it stands |
|---|---|---|
| Bookmarks (`BookmarksController`, `WebBookmarkGroup`, WebBookmarks) | the database opens "at (null)" (SQLite 11); no `Bookmarks.plist` is in the profile's home after a run | open (O4) |
| History (`History`, `HistoryController`, `WBSHistoryServiceStore`) | Safari's History service is an XPC service of Safari's, refused to the process: Safari's History view showed nothing (the owner's Mac, 0.1.2). Visits go to the profile's own encrypted history — the one source of a profile's history — and Show All History (⌘Y) and Clear History… open it (`HistoryMenuRoute`); the recent pages in the History menu stay empty | partly (H1 for the menu's recent pages) |
| Downloads by Safari's own `DownloadsManager` | did nothing and said nothing (its location view is a refused remote view): O6. Not used any more — a profile's downloads are taken before it (`HostedDownloads`, above); Safari's own downloads button and list stay empty | replaced (15 November) |
| Tab groups' collection (`WBTabGroupManager`, `WBTabCollection`) | "Failed to instantiate tab collection" at first launch | open (O4) |

## Not needed: closed

| Subsystem | Why not needed | What this build does | Checked by |
|---|---|---|---|
| Safari's AutoFill — passwords, cards, forms (`FormAutoFillController`, `AutoFillLocalAuthenticationManager`, `SFAutoFillFeatureManager`, `WBSAutoFillJavaScriptInjectionController`, `AutomaticPasswordChangeWebBrowserSessionManager`) | its store is the Mac's keychain, shared by every profile and the real Safari | form submissions kept from it, offers to save stubbed, insert actions off | self-test (form submitted, nothing reached) |
| App-link banner's tracker (`WBSAppLinkBannerTracker`) | — | `-load` and `-_saveOnInteralQueue` do nothing (17e0500): its path is nil here and its read ended the process | self-test "Safari's app-link banner tracker" (fails without the change: CI 571) |
| Automatic tab clustering | The manager traps without Safari’s services. Sorting without it discards tabs | Disabled in the host before the first window | First tab, navigation and restoration with grouping available (SAFARI_PROCESS §9.2) |
| Page text donated to Siri (`donatePageTextMetadata…`) | traps five seconds after a page | stubbed | — |
| Start page onboarding | traps on a new tab | stubbed | menu walk (⌘T) |
| Web-extension store migration (`WBSWebExtensionSQLiteStoreMigrator`) | extensions of the real Safari have no place in a profile | stubbed; Safari Extensions… disabled | menu walk |
| Tab-group sync (`WBTabGroupSyncAgentProxy` sync and observers) | its agent is refused; observers crashed a profile | stubbed (3 methods) | scale check |
| Completion list's remote view (`SPSafariPlatformSupport`) | a view of a refused service; asked again in a loop | stubbed in every profile's process (bd9628e) | self-test (a profile in our window, in its own process, idle 0 %, control 99 %) |
| Default-browser question, Settings (⌘,), restorable state | not a profile's business | stubbed / our Settings | self-test, menu walk |
| Safari's XPC services (`com.apple.Safari*`: SafariPlatformSupport helper, SearchHelper, CredentialExtractionHelper, extension helpers, configuration subscriber) | they reach the real Safari's data, the keychain and the network outside the proxy | refused by the kernel | XPC service watch (self-test) |
| Add to Dock, browsing-data import/export, Shared with You | outside the profile (owner's decisions) | removed from the menu | menu walk |

## Not needed, up in the process, not measured — to measure first

These are the rows the census raised. Each is a way for a profile's browsing to reach the Mac's
own stores or another app, outside the profile; none has been shown to happen or not to.

| Subsystem (census) | The question | What would show it |
|---|---|---|
| **Biome** (`WBSBiomeDonationManager`, `_WBSBiomeStream`; BiomeStreams, BiomeFoundation, BiomeStorage loaded) | does Safari donate a profile's visits to the Mac's Biome store (Siri suggestions, Screen Time), outside the profile? | count the donation calls in a profile's process; look for the run's pages in the account's Biome streams |
| **Spotlight** (`CSSearchableIndex`, `WBSSpotlightReindexingBackgroundSystemTaskManager`, `WBSSpotlightDonationEntityCorrelator`, `SpotlightBookmarksWriter`) | does a profile's history or bookmarks go into the Mac's Spotlight index? | count `-[CSSearchableIndex indexSearchableItems:…]` calls; `mdfind` for the run's page titles after a run |
| **App links** (`WBSAppLink`, `AppLinkBannerController`, `ExternalURLNavigationHandler`) | on a Mac with an app or web app for a site, does the banner's Open — or a link Safari decides to open in the app — hand the page's address to that app? | an app link a runner can have (a crafted web app); `HandOffs`' refusals and the app's own launch |
| Apple Intelligence and page context (`WBSPageContextManager`, `WBSBrowsingAssistantController`, `IntelligenceCollectionCoordinator`, `IntelligenceSupportAgentXPCConnection`) | is a page's content sent to the system's intelligence service? | count the calls; the XPC service watch |
| Translation (`WBSTranslation…`, `_LTTranslator`) | on-device or Apple's servers, and through which proxy | translate a page in a profile with the capture on |
| Remote configuration and quirks (`WBSConfigurationDownloader`, `WBSRemotelyUpdatableDataController`, user-agent, AutoFill and autoplay quirks, offline search models, Trial) | fetched by the process (through its proxy) or by a daemon (as this Mac)? | the packet capture over a longer run; the XPC service watch for triald |
| Analytics (`WBSAnalyticsLogger`, search and address-bar impression recorders) | sent through the Mac's analytics, with what of the profile's browsing? | count the calls; what reaches analyticsd |
| Apple account (`WBSPrimaryAppleAccountObserver`), iCloud bookmarks migration, settings sync (`SafariSettingsSyncEngine`), shared tab groups' presence (`WBParticipantPresenceCoordinator`) | do they reach iCloud with the Mac's account from a profile? | the XPC service watch; the capture |
| Private Relay (`WBSPrivacyProxyAvailabilityManager`) | does iCloud Private Relay apply to a profile's traffic as well as its own proxy? | a Mac with iCloud+; not a runner |
| Quick Note (`WBSSystemNoteTakingController`), sign-in for other apps (`ASWebAuthenticationSession…`) | handing a page to Notes or another app | `HandOffs`' refusals |

## Paths Safari has none for in a profile's process

The kind of fault that ended the profiles on youtube.com: a getter of Safari's that answers nil in a
profile's process, read later into a file URL. Measured (CI 566, 571): `-[WBSBannerTracker
_filePath]`, `-[NSFileManager safari_containerSettingsDirectory]` (extensions in a profile),
`-[NSFileManager safari_autoFillQuirksDownloadDirectoryURL]`, `-[WBSSQLiteStore databaseURL]` (the
sandbox-extension store), `-[WebBookmarkGroup davHomeURL]`, and the bookmarks database "(null)".
Only the tracker's is known to reach a throw; the others are what the next measurement walks for —
every file URL asked for with no path, over the whole menu walk and pages, with who asked.

## Safari's stores in a profile's home

Another browser hosting Safari's chrome gives each profile a complete Safari data tree in Safari's
own formats (docs/SAFARI_PROCESS.md, "Profile state in Safari's own file formats"). In a profile's
process Safari's container state (`NSHomeDirectory()/Library/Safari`) and its `~/Library/Safari`
(moved by `SafariPaths`) both come to the home's `Library/Safari`, so the tree is kept there:
`SafariStoreLayout.stores` (BrowserCore) lists it — `Bookmarks.plist`, `History.db`, `Embeddings.db`,
`PerSitePreferences.db`, `IgnoredSiriSuggestedSites.db`, `CloudAutoFillCorrections.db`,
`NotifyMeWhen.db`, `UserDefinedContentBlockers.db`, `BlockedBannerHighlights.db`,
`ContentBlockerStatistics.db`, `Metadata Cache/LPLinkMetadata.db`, `Favicon Cache/favicons.db` and
`favicons/`, `TopSites.plist`, `Template Icons/CacheSettings.plist`, `Link Presentation Icons/`,
`LocalStorage/`, `Databases/___IndexedDB/`; `TabSnapshots/Metadata.db` in
`Library/Caches/com.apple.Safari`; and Safari's container settings folder,
`Library/Containers/com.apple.Safari/Data/Library/Safari` (`CloudTabs.db`, `SafariTabs.db`,
`Profiles/`). Safari's getters of that last folder — `safari_containerSettingsDirectory`,
`safari_productionSafariContainerSettingsDirectory`, `safari_profilesDirectoryURL` — answered nil in
a profile's process (they ask for Safari's own container); they now answer the folder in the home
(`SafariPaths.nilAnswers`), and Safari makes its tab collection there (`SafariTabs.db`, which
"failed to instantiate" before). The extensions' folder stays nil. The resource-load statistics
another browser keeps in its tree are its web views' data store's; a profile's are in its own WebKit
data store.

Before Safari's frameworks load, a profile's process (`SafariStores.prepare`, from
`SafariChromeHost.prepareForChildProcess`; every check's too) makes the home's Library folders an
account always has, `Library/Safari` and every store's folder; makes each folder and store writable
by its owner; and sets aside (`<name>.unreadable`, with its `-wal`, `-shm`, `-journal`) a store that
is not one — a database without SQLite's header or whose schema SQLite cannot read, a property list
that does not parse, a file where a folder belongs. No store's content is written: Safari's own code
makes its stores, with its own schemas, in those folders. A profile made before this gets what it
lacks at its next launch. Nothing outside the home is looked at.

The address bar check (scripts/address_bar_check.sh) reports, in each profile's own process, before
the typing and after Return: each store of the list (present, size, writable, what SQLite says on
opening it read-only), what the launch made, every file under the home's Library and what each of
Safari's path getters answered there (`SafariPaths.answers`); with `FS_TRACE=1` an fs_usage trace of
the profiles' processes says where they looked and found nothing (ENOENT) and what they were refused
(EPERM: the real Safari's places, closed by the sandbox) — scripts/safari_stores_trace.py.

Measured (CI, address bar check with `FS_TRACE=1`, macOS 26.7.2 / Safari 26.6.2 and 27.0.1 / Safari
27.0.1, runs 43999547636 and 44003739529): in a new profile Safari's code makes `PerSitePreferences.db`,
`IgnoredSiriSuggestedSites.db`, `UserDefinedContentBlockers.db`, `BlockedBannerHighlights.db` (held with
an exclusive lock), `ContentBlockerStatistics.db`, `LPLinkMetadata.db`, `favicons.db`, `TopSites.plist`,
`CacheSettings.plist`, `CloudAutoFillCorrections.db` (after typing) and `TabSnapshots/Metadata.db`, all
opening; it never makes `Bookmarks.plist` (looked for about a hundred times a run), `History.db` (the
History service's, refused to a profile), `Embeddings.db` (none in the runner's real Safari 27.0.1
either), `NotifyMeWhen.db` (only its existence is asked) or `CloudTabs.db` (iCloud's). What a profile's
process is refused is `~/Library/Containers/com.apple.Safari/Data/Library/Preferences` (EPERM, the
sandbox); it also asks the account's `~/Library/Safari/RemoteNotifications/Permissions.plist` (ENOENT on
a runner, where nothing made it; where it exists the sandbox refuses it) and looks for Trial's
`NamespaceDescriptor.SAFARI_SEARCH_RANKING.plist` in the profile's home. With the runner's real Safari
used first (pages, a search, a bookmark), nothing changed in a profile: no exception, at typing or at
Return.
