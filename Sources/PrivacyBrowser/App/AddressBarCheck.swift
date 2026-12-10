import AppKit
import BrowserCore
import Foundation

/// `Lumen --address-bar-check` (CI): typing into the address bar of Safari's window in a profile's
/// own process, one profile per search engine a profile can have, as a person types — one key
/// press at a time (`AddressBarTyping`) — and pressing Return.
///
/// A customer's address bar put up "This Safari feature is not available in a profile" at every
/// key, so that nothing could be typed, and the customer uninstalled the app (0.1.17 or earlier,
/// macOS 26, the profile's engine Google). Another, on macOS 27.2.1, typed "google" and pressed
/// Return: the field showed the committed search, the page stayed empty, and the same notice came
/// up. It passes, for an engine, when the field holds what was typed, no key press raised an
/// exception, the run loop caught none while it typed, the window put up no notice — and a real
/// Return (key-down and key-up sent to the window) started the search with the profile's engine,
/// as the self-test proxy sees it, with nothing thrown on the way. Google's profile also goes to a
/// typed address ("example.com") and to the completion list's first row (Down arrow, Return).
/// Every exception thrown meanwhile is printed with its frames, whether it passed or not: what
/// Safari's chrome threw, and where.
///
/// And Safari's stores in each profile's home, before the typing and after (`SafariStores`): which
/// of a complete per-profile Safari data tree (`SafariStoreLayout.stores`) exist and open, what the
/// profile's launch made sure of, and where Safari's path getters pointed.
///
/// `--engines google,bing` picks the engines; `--quick` types "google" once, in one launch.
/// scripts/address_bar_check.sh starts the proxy the profiles are held to and runs it.
@MainActor
enum AddressBarCheck {
    private static let tag = "ADDRESS-BAR"
    static let text = "google"

    #if DEBUG
    /// Test either the device input to Safari's decision or the decision itself.
    /// Both fixtures run before the normal host policy in a disposable child.
    static func simulateAvailableTabClusteringIfRequested() {
        let env = ProcessInfo.processInfo.environment
        let forceDecision = env["LUMEN_TEST_TAB_CLUSTERING"] == "1"
        let device = env["LUMEN_TEST_TOPIC_AVAILABLE"]
        guard forceDecision || device != nil else { return }
        guard device == nil || (!forceDecision && (device == "0" || device == "1")) else {
            NSLog("ADDRESS-BAR FAIL conflicting or invalid Safari fixtures")
            exit(1)
        }
        typealias Capability = (receiver: AnyClass, owner: AnyClass, method: Method, types: UnsafePointer<CChar>)
        func capability(_ name: String, _ key: String) -> Capability {
            guard let cls = NSClassFromString(name), let owner = object_getClass(cls),
                  let method = class_getClassMethod(cls, NSSelectorFromString(key)),
                  let types = method_getTypeEncoding(method),
                  String(cString: types).filter({ !$0.isNumber }) == "B@:" else {
                NSLog("ADDRESS-BAR FAIL missing Safari capability for fixture %@", key)
                exit(1)
            }
            return (cls, owner, method, types)
        }
        let decision = capability("WBSSharedFeatureAvailability", "isPageClusteringEnabled")
        let target = forceDecision ? decision : capability("WBSTopicGenerator", "isTopicGeneratorAvailable")
        let enabled = forceDecision || device == "1"
        let available: @convention(block) (AnyObject) -> Bool = { _ in enabled }
        class_replaceMethod(target.owner, method_getName(target.method), imp_implementationWithBlock(available), target.types)
        if forceDecision {
            NSLog("ADDRESS-BAR fixture enabled Safari page clustering before host setup")
        } else {
            // Leave Safari's decision untouched and verify that this OS exercised the requested branch.
            typealias Read = @convention(c) (AnyObject, Selector) -> Bool
            let read = unsafeBitCast(method_getImplementation(decision.method), to: Read.self)
            let actual = read(decision.receiver, method_getName(decision.method))
            NSLog("ADDRESS-BAR fixture topic=%d nativeGrouping=%d", enabled ? 1 : 0, actual ? 1 : 0)
            guard actual == enabled else {
                NSLog("ADDRESS-BAR FAIL Safari did not select the requested grouping branch")
                exit(1)
            }
        }
    }
    #endif

    private final class Seen {
        var hostsChrome: Bool?
        var exited: Int32?
        var look: WindowLook?
    }

    /// What every profile's stores were after its run, by store, for the summary.
    private static var storesSeen: [String: [SafariStoreLayout.Assessment]] = [:]

    static func start(arguments: [String]) {
        setvbuf(stdout, nil, _IOLBF, 0)
        setenv("PB_PROFILE_PROCESS", "1", 1)
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1500) {
            print("\(tag) FAIL the check did not finish in 25 minutes")
            exit(1)
        }
        var engines = [SearchEngine.google] + SearchEngine.allCases.filter { $0 != .google }
        if let index = arguments.firstIndex(of: "--engines"), index + 1 < arguments.count {
            let names = arguments[index + 1].split(separator: ",").map(String.init)
            engines = engines.filter { names.contains($0.rawValue.lowercased()) || names.contains($0.rawValue) }
        }
        let chosen = engines
        let quick = arguments.contains("--quick")
        Task { @MainActor in
            exit(await run(chosen, quick: quick, coldTab: arguments.contains("--cold-tab"),
                           startupGoogle: arguments.contains("--startup-google")))
        }
        application.run()
    }

    private static func run(_ engines: [SearchEngine], quick: Bool, coldTab: Bool, startupGoogle: Bool) async -> Int32 {
        guard !AppEnvironment.isSandboxed else {
            print("\(tag) FAIL the sandboxed build runs no process per profile")
            return 1
        }
        guard let port = ProcessInfo.processInfo.environment["PB_SELFTEST_HTTP_PROXY_PORT"].flatMap(Int.init) else {
            print("\(tag) FAIL PB_SELFTEST_HTTP_PROXY_PORT is not set: scripts/selftest_proxy.py is the profiles' proxy")
            return 1
        }
        // The vault where a person's is, in the account's ~/Library/Application Support: a profile's
        // home is then under ~/Library as on a user's Mac (`SafariPaths.moved`, the sandbox's rules on
        // the vault). Until 17 November this check's vault was in a temporary folder.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let root = support.appendingPathComponent("pb-address-bar-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository: ProfileRepository
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            repository = try ProfileRepository(vault: MasterVault.create(in: root, password: "address-bar", iterations: 10_000))
        } catch {
            print("\(tag) FAIL could not make a vault: \(error)")
            return 1
        }
        print("\(tag) INFO macOS \(ProcessInfo.processInfo.operatingSystemVersionString), Safari \(HostSafari.version), "
              + "locale \(Locale.current.identifier), the vault in ~/Library/Application Support")
        var failed = 0
        if startupGoogle {
            let socks = ProcessInfo.processInfo.environment["PB_ADDRESS_BAR_SOCKS"] == "1"
            let problems = await check(.google, texts: [], launches: 2, full: false, repository: repository,
                                       port: port, direct: !socks, startupGoogle: true)
            for problem in problems { print("\(tag) FAIL Google at startup: \(problem)") }
            return problems.isEmpty ? 0 : 1
        }
        #if DEBUG
        if CommandLine.arguments.contains("--early-entry") {
            for direct in [true, false] {
                let origin = direct ? "http://127.0.0.1:\(port)" : "http://address.selftest.invalid"
                let problems = await check(.google, texts: [], launches: 2, full: false, repository: repository,
                                           port: port, coldFixture: origin, direct: direct, earlyEntry: .start)
                let route = direct ? "direct" : "proxied"
                if problems.isEmpty { print("\(tag) PASS early entry and reopen, \(route)") }
                for problem in problems { print("\(tag) FAIL early entry \(route) \(problem)") }
                failed += problems.count
            }
            let cancelled = await check(.google, texts: [], launches: 1, full: false, repository: repository,
                                        port: port, coldFixture: "http://127.0.0.1:\(port)", direct: true, earlyEntry: .cancel)
            if cancelled.isEmpty { print("\(tag) PASS early search edit and cancel") }
            for problem in cancelled { print("\(tag) FAIL early cancel \(problem)") }
            let late = await check(.google, texts: [], launches: 1, full: false, repository: repository,
                                   port: port, coldFixture: "http://127.0.0.1:\(port)", direct: true, earlyEntry: .late)
            if late.isEmpty { print("\(tag) PASS delayed document rendered after the cover deadline") }
            for problem in late { print("\(tag) FAIL late document \(problem)") }
            return failed == 0 && cancelled.isEmpty && late.isEmpty ? 0 : 1
        }
        #endif
        if coldTab || engines.contains(.google) {
            for direct in [true, false] {
                let fixture = direct ? "http://127.0.0.1:\(port)" : "http://address.selftest.invalid"
                let problems = await check(.google, texts: [], launches: 1, full: false, repository: repository,
                                           port: port, coldFixture: fixture, direct: direct)
                let label = "cold tab, " + (direct ? "direct" : "proxied")
                print(problems.isEmpty ? "\(tag) PASS \(label)" : "\(tag) FAIL \(label): \(problems.joined(separator: "; "))")
                if !problems.isEmpty { failed += 1 }
            }
            if coldTab { return failed == 0 ? 0 : 1 }
        }
        for engine in engines {
            // Google, the default and the customers' engine, more ways: Cyrillic, an input method's
            // composing, and the same profile launched a second time (its home no longer new).
            let full = engine == .google && !quick
            let texts = full ? [text, "google.selftest", "гугл", AddressBarTyping.composedPrefix + "гугл"] : [text]
            let launches = full ? 2 : 1
            let problems = await check(engine, texts: texts, launches: launches, full: full, repository: repository, port: port)
            if problems.isEmpty {
                print("\(tag) PASS \(engine.name): \(texts.joined(separator: ", ")) typed into Safari's address bar and Return pressed "
                      + "(\(launches) launch(es)): the search went to \(engine.name), with no exception and no notice")
            } else {
                failed += 1
                print("\(tag) FAIL \(engine.name): " + problems.joined(separator: "; "))
            }
        }
        summarizeStores()
        return failed == 0 ? 0 : 1
    }

    private enum EarlyEntry: String { case start, cancel, late }

    private static func check(_ engine: SearchEngine, texts: [String], launches: Int, full: Bool,
                              repository: ProfileRepository, port: Int, coldFixture: String? = nil,
                              direct: Bool = false, startupGoogle: Bool = false, earlyEntry: EarlyEntry? = nil) async -> [String] {
        let language = ProcessInfo.processInfo.environment["PB_ADDRESS_BAR_LANGUAGE"]
        let firstSearch = engine == .google && language != nil
        let restored = engine == .google && ProcessInfo.processInfo.environment["PB_ADDRESS_BAR_RESTORED_PROFILE"] == "1"
        let historyURL = "http://www.google.selftest.invalid/search?q=google"
        let socks = ProcessInfo.processInfo.environment["PB_ADDRESS_BAR_SOCKS"] == "1"
        let proxy = ProxySettings(kind: socks ? .socks5 : .httpConnect, host: "127.0.0.1", port: socks ? port + 1 : port)
        let startURL: URL?
        if let coldFixture {
            let path = earlyEntry.map { "/lumen-early-" + $0.rawValue + "/" + UUID().uuidString.lowercased() } ?? "/lumen-cold-start"
            startURL = URL(string: coldFixture + path)
        } else if firstSearch && !startupGoogle {
            startURL = URL(string: "about:blank")
        } else if engine == .google || engine == .duckDuckGo {
            startURL = nil
        } else {
            startURL = URL(string: historyURL)
        }
        let profile: ProfileSummary
        do {
            profile = try repository.create(name: "Address bar \(engine.name)", configuration: ProfileConfiguration(
                startURL: startURL,
                proxy: direct ? nil : proxy, ephemeral: false,
                matchProxyLocation: false, searchEngine: engine == .google ? nil : engine,
                localRequests: direct ? .allowed : .protected, languageOverride: language))
            if restored {
                // An old engine choice and an interrupted history write, in this check's vault only.
                let vault = SafariHomeVault(repository: repository)
                let key = try repository.profileKey(for: profile.id)
                try await vault.prepareForLaunch(profileID: profile.id, key: key)
                let home = vault.homeDirectory(for: profile.id)
                let prefs = URL(fileURLWithPath: SafariDefaults.domain(inHome: home.path) + ".plist")
                try FileManager.default.createDirectory(at: prefs.deletingLastPathComponent(), withIntermediateDirectories: true)
                let values = ["SearchProviderShortName": "Bing", "SearchProviderIdentifier": "com.bing.www"]
                try PropertyListEncoder().encode(values).write(to: prefs)
                let history = home.appendingPathComponent("Library/Safari/History.db")
                try FileManager.default.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("incomplete history".utf8).write(to: history)
                try await vault.seal(profileID: profile.id, key: key)
            }
        } catch {
            return ["could not make a profile: \(error)"]
        }
        var problems: [String] = []
        for launch in 1...launches {
            #if DEBUG
            // The two launches use separate child processes but the same sealed profile.
            // Change only the test device capability on reopen, before constructing its environment.
            if startupGoogle, launch == 2, let next = ProcessInfo.processInfo.environment["LUMEN_TEST_TOPIC_REOPEN"],
               next == "0" || next == "1" {
                setenv("LUMEN_TEST_TOPIC_AVAILABLE", next, 1)
            }
            #endif
            let previousRequests = await proxyTargets(port: port, since: 0)
            let seen = Seen()
            let manager = ProfileManager(repository: repository)
            manager.onProfileRunning = { _, hosts in seen.hostsChrome = hosts }
            manager.onChildExited = { _, status in seen.exited = status }
            manager.onWindowLook = { _, look in seen.look = look }
            manager.onError = { message in print("\(tag) INFO the manager was told: \(message)") }
            do {
                try await manager.launch(profile.id)
            } catch {
                return problems + ["launch \(launch): the profile did not start: \(error)"]
            }
            await wait(90) { seen.hostsChrome != nil || seen.exited != nil }
            guard seen.hostsChrome == true else {
                return problems + ["launch \(launch): the profile's process does not host Safari's chrome ("
                    + (seen.hostsChrome == nil ? "no answer, exit \(seen.exited.map { "\($0)" } ?? "none")" : "this app's own window") + ")"]
            }
            func ask(_ action: WindowProbeAction, _ seconds: TimeInterval = 60) async -> WindowLook? {
                seen.look = nil
                guard manager.lookAtWindow(profile.id, action) else { return nil }
                await wait(seconds) { seen.look != nil || seen.exited != nil }
                return seen.look
            }
            let label = "\(engine.name), launch \(launch)"
            #if DEBUG
            if earlyEntry != nil, let startURL {
                // Start the probe while the fixture is still holding the response.
                let check = await ask(.earlyEntry(startURL, reopening: launch == 2), 60)
                if check?.found != true { problems.append("launch \(launch) \(check?.detail ?? "no reply")") }
                if earlyEntry == .late, let pid = manager.processIdentifier(of: profile.id) {
                    var confirmed = false
                    for _ in 0..<40 {
                        let history = await SupportRun.history(root: repository.root)
                        var deadline = false
                        for row in history.rows where row.profile == profile.id && row.pid == pid {
                            switch row.event {
                            case .deadline(_, _, true): deadline = true
                            case .frameConfirmed where deadline: confirmed = true
                            default: break
                            }
                        }
                        if confirmed { break }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    if !confirmed { problems.append("no frame confirmation following a committed deadline") }
                } else if earlyEntry == .late {
                    problems.append("missing child for delayed document check")
                }
                do { try await manager.stop(profile.id) }
                catch { return problems + ["failed to stop the early entry profile"] }
                if !problems.isEmpty { return problems }
                continue
            }
            #endif
            // The window settles (its first page, its toolbar) before a person would type; a second tab
            // and another page that match what is typed, as a profile in use has them.
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if startupGoogle {
                let result = await ask(.googleStartupPage, 35)
                if result?.found != true {
                    problems.append("launch \(launch): \(result?.detail ?? "no answer from the profile")")
                } else if direct {
                    print("\(tag) PASS Google rendered automatically at launch \(launch) in Safari")
                } else {
                    let contacted = await proxyTargets(port: port, since: previousRequests.count)
                    if contacted.hosts.contains("www.google.com:443") {
                        print("\(tag) PASS Google rendered automatically at launch \(launch) in Safari via SOCKS5")
                    } else {
                        problems.append("launch \(launch): the proxy saw no tunnel to www.google.com:443")
                    }
                }
                #if DEBUG
                if launch == 1, result?.found == true, ProcessInfo.processInfo.environment["LUMEN_TEST_FIRST_SEARCH"] == "1" {
                    // One fixed, nonpersonal query, only when the live check explicitly requests it.
                    let query = "swift language"
                    let response = await ask(.enterInAddressBar(query, firstCompletion: false), 60)
                    let rendered = await ask(.firstGoogleSearch(query), 35)
                    if let response, response.found,
                       let entered = try? JSONDecoder().decode(AddressBarTyping.Entered.self, from: Data(response.detail.utf8)),
                       entered.returnSeen, entered.typing.notices == 0, entered.notices == 0,
                       entered.caughtByRunLoop == 0, entered.thrown.isEmpty, rendered?.found == true {
                        print("\(tag) PASS first Google search rendered after automatic startup")
                    } else {
                        problems.append("first search failed (\(rendered?.detail ?? "no window reply"))")
                    }
                }
                if let folder = ProcessInfo.processInfo.environment["LUMEN_SUPPORT_FIXTURE_DIR"] {
                    // The old recovery could create more windows after a successful
                    // early observation. Recheck after the attachment deadline.
                    if result?.found == true, launch == 1, ProcessInfo.processInfo.environment["LUMEN_TEST_FIRST_SEARCH"] != "1" {
                        try? await Task.sleep(for: .seconds(11))
                        let stable = await ask(.googleStartupPage, 35)
                        if stable?.found != true {
                            problems.append("first page did not stay available in one native window")
                        }
                    }
                    // Leave the initial launch untouched. Exercise the actual toolbar
                    // on reopen and include its result in the live support archive.
                    if launch == 2, result?.found == true, ProcessInfo.processInfo.environment["LUMEN_TEST_TOOLBAR"] == "1" {
                        let click = await ask(.checkNewTabButton, 20)
                        if click?.found == true {
                            print("\(tag) PASS New Tab preserved the rendered first page")
                        } else {
                            problems.append(click?.detail ?? "no toolbar reply")
                        }
                    }
                    // The child reports its first frame asynchronously to the manager.
                    // Wait for this launch only. The ZIP check still requires a real
                    // frame event as well as the independently observed page pixels.
                    if result?.found == true, let pid = manager.processIdentifier(of: profile.id) {
                        for _ in 0..<20 {
                            let history = await SupportRun.history(root: repository.root)
                            if history.rows.contains(where: { row in
                                guard row.profile == profile.id, row.pid == pid else { return false }
                                if case .frameConfirmed = row.event { return true }
                                return false
                            }) { break }
                            try? await Task.sleep(for: .milliseconds(100))
                        }
                    }
                    do {
                        let zip = try await Diagnostics.bundle(Diagnostics.snapshot(repository: repository), logMinutes: 1, manager: manager)
                        try zip.write(to: URL(fileURLWithPath: folder).appendingPathComponent("startup-\(launch).zip"), options: .atomic)
                    } catch { problems.append("could not save the startup support fixture") }
                }
                #endif
                if manager.isRunning(profile.id) { try? await manager.stop(profile.id) }
                continue
            }
            if let coldFixture {
                let waitForTimeout = ProcessInfo.processInfo.environment["PB_ADDRESS_BAR_STARTUP_TIMEOUT"] == "1"
                let check = await ask(.coldTabNavigation(coldFixture, waitForTimeout: waitForTimeout), 125)
                print("\(tag) COLD TAB \(check?.detail ?? "no answer")")
                if check?.found != true { problems.append(check?.detail ?? "no answer from profile") }
                // Collect from the real, still-running process just as Settings does. An
                // unavailable unified log must not erase the launch and its live window.
                do {
                    let zip = try await Diagnostics.bundle(Diagnostics.snapshot(repository: repository), logMinutes: 1, manager: manager)
                    let files = StoredZip.entries(of: zip) ?? []
                    func text(_ path: String) -> String {
                        String(decoding: files.first { $0.path == path }?.data ?? Data(), as: UTF8.self)
                    }
                    let timeline = text("logs/profile-timeline.jsonl")
                    let windows = text("state/windows.json")
                    let state = try JSONSerialization.jsonObject(with: Data(windows.utf8)) as? SupportReport.Object
                    let replies = state?["liveRequests"] as? [SupportReport.Object] ?? []
                    let samples = state?["recentSamples"] as? [SupportReport.Object] ?? []
                    let latest = samples.last?["details"] as? SupportReport.Object
                    if !timeline.contains("\"event\":\"clustering\"") || !timeline.contains("\"event\":\"nativeWindowReady\"")
                        || !timeline.contains("\"event\":\"frameConfirmed\"") || !timeline.contains("\"event\":\"provisionalFailure\"")
                        || replies.first?["answered"] as? Bool != true || latest?["nativeCount"] as? Int != 1
                        || state?["request"] as? String == nil || latest?["request"] as? String != state?["request"] as? String
                        || replies.first?["run"] as? String != samples.last?["run"] as? String {
                        problems.append("support export did not correlate the native launch and live window")
                    }
                    if timeline.contains(coldFixture) || windows.contains(coldFixture) || timeline.contains(profile.name) {
                        problems.append("private page or profile name reached the support trace")
                    }
                    #if DEBUG
                    if let folder = ProcessInfo.processInfo.environment["LUMEN_SUPPORT_FIXTURE_DIR"] {
                        let name = direct ? "direct.zip" : "proxy.zip"
                        try zip.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name), options: .atomic)
                    }
                    #endif
                } catch { problems.append("support export failed") }
                if manager.isRunning(profile.id) { try? await manager.stop(profile.id) }
                return problems
            }
            let storesBefore = await ask(.safariStores)
            if restored, launch == 1 {
                let report = storesBefore.flatMap { try? JSONDecoder().decode(SafariStores.Report.self, from: Data($0.detail.utf8)) }
                if report?.preparation?.setAside.contains("Library/Safari/History.db") != true {
                    problems.append("the restored profile's damaged history was not recovered")
                }
            }
            problems += storeFindings(storesBefore, label: label + ", before typing", details: false)
                .map { "launch \(launch), Safari's stores before typing: \($0)" }
            if startURL == nil, launch == 1 {
                let first = await ask(.describe)
                let contacted = await proxyTargets(port: port, since: previousRequests.count)
                let tabs = first?.urls ?? []
                print("\(tag) START \(label): first tabs \(tabs)")
                if engine == .google {
                    if tabs != ["https://www.google.com/"] || !contacted.hosts.contains("www.google.com:443") {
                        problems.append("the new profile did not open Google in its first tab through its proxy")
                    }
                    _ = await ask(.go(historyURL))
                } else if tabs != [""] && tabs != ["about:blank"] {
                    problems.append("the profile with another engine did not start with an empty tab: \(tabs)")
                }
            }
            if firstSearch, launch == 1, let language {
                let query = "fdsf"
                let before = await proxyTargets(port: port, since: 0)
                let look = await ask(.enterInAddressBar(query, firstCompletion: false), 90)
                let after = await proxyTargets(port: port, since: before.count)
                problems += returnFindings(look, engine: engine, label: label + ", first search (\(language))",
                                           expected: .query(query), targets: after.hosts, printPath: false)
            }
            if launch == 1, engine == .duckDuckGo || engine == .google {
                let address = "browserleaks.com/webrtc"
                let before = await proxyTargets(port: port, since: 0)
                let look = await ask(.enterInAddressBar(address, firstCompletion: false), 90)
                let after = await proxyTargets(port: port, since: before.count)
                problems += returnFindings(look, engine: engine, label: label + ", typed domain and path",
                                           expected: .address(host: "browserleaks.com", path: "/webrtc"),
                                           targets: after.hosts, printPath: false)
            }
            for action in [WindowProbeAction.openTab("http://google.selftest.invalid/one?tab"),
                           .go("http://www.google.selftest.invalid/two?visited")] {
                _ = await ask(action, 30)
            }
            for typed in (launch == 1 ? texts : [text]) {
                print("\(tag) INFO \(label): typing \(typed)")
                guard let look = await ask(.typeInAddressBar(typed)) else {
                    problems.append("launch \(launch), \(typed): the profile's process did not answer")
                    if seen.exited != nil { break }
                    continue
                }
                problems += findings(look, engine: engine).map { "launch \(launch), \(typed): \($0)" }
                if seen.exited != nil { break }
            }
            // Return: the search with the profile's engine; on Google's first launch also a typed
            // address and the completion list's first row.
            var returns: [(String, Bool, Expected)] = [(text, false, .engine)]
            if full && launch == 1 {
                returns += [("example.com", false, .host("example.com")), (text, true, .anyNavigation)]
            }
            for (typed, firstCompletion, expected) in returns where seen.exited == nil {
                let what = firstCompletion ? "\(typed), Down arrow, Return" : "\(typed), Return"
                print("\(tag) INFO \(label): \(what)")
                let before = await proxyTargets(port: port, since: 0)
                let look = await ask(.enterInAddressBar(typed, firstCompletion: firstCompletion), 90)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let after = await proxyTargets(port: port, since: before.count)
                problems += returnFindings(look, engine: engine, label: label + ", " + what, expected: expected,
                                           targets: after.hosts, printPath: engine == .google && launch == 1)
                    .map { "launch \(launch), \(what): \($0)" }
            }
            if seen.exited == nil {
                if engine == .google, launch == 1 {
                    let recovery = await ask(.addressBarRecovery, 60)
                    print("\(tag) RECOVERY \(recovery?.detail ?? "no answer")")
                    if recovery?.found != true { problems.append("failed Return recovery: \(recovery?.detail ?? "no answer")") }
                }
                let after = await ask(.safariStores)
                problems += storeFindings(after, label: label + ", after", details: engine == .google && launch == launches)
                    .map { "launch \(launch), Safari's stores after: \($0)" }
            }
            if let exited = seen.exited { problems.append("launch \(launch): the profile's process ended (status \(exited))") }
            if manager.isRunning(profile.id) { try? await manager.stop(profile.id) }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return problems
    }

    private static func findings(_ look: WindowLook?, engine: SearchEngine) -> [String] {
        guard let look else { return ["no answer from the profile's window"] }
        guard look.found else { return ["no address bar found in the window (\(look.detail))"] }
        guard let report = try? JSONDecoder().decode(AddressBarTyping.Report.self, from: Data(look.detail.utf8)) else {
            return ["an answer that is not a report: \(look.detail.prefix(300))"]
        }
        print("\(tag) INFO \(engine.name): field \"\(report.field)\", window key \(report.windowWasKey), "
              + "exceptions out of key presses \(report.outOfKeyPresses), caught by the run loop \(report.caughtByRunLoop), "
              + "windows that came up \(report.windowsWhileTyping.joined(separator: " | ")), caught by the typing guard \(report.caughtByTypingGuard), thrown in all \(report.thrown.count), notices \(report.notices)")
        if engine == .google, !report.completionClasses.isEmpty {
            print("\(tag) CLASSES \(report.completionClasses.joined(separator: " "))")
        }
        for line in report.providers.split(separator: "\n") { print("\(tag) INFO \(engine.name) providers: \(line.prefix(400))") }
        print("\(tag) INFO \(engine.name): \(report.accessibilityReads) accessibility reads after the key presses, "
              + "\(report.accessibilityExceptions.count) raised, \(report.accessibilityPastEndExceptions.count) past the text's end raised")
        for line in report.accessibilityExceptions { print("\(tag) AX-THREW \(engine.name): \(line.prefix(300))") }
        for line in report.accessibilityPastEndExceptions { print("\(tag) AX-PAST-END \(engine.name): \(line.prefix(300))") }
        printThrown(report.thrown, label: engine.name)
        var problems: [String] = []
        if report.field != report.typed { problems.append("the field holds \"\(report.field)\", not \"\(report.typed)\"") }
        if report.outOfKeyPresses > 0 { problems.append("\(report.outOfKeyPresses) key press(es) raised an exception") }
        if report.caughtByRunLoop > 0 { problems.append("the run loop caught \(report.caughtByRunLoop) exception(s) while it typed") }
        if !report.accessibilityExceptions.isEmpty {
            problems.append("\(report.accessibilityExceptions.count) accessibility read(s) of the field or the completion list raised "
                            + "(as an app that reads the focused field at every key would: \(report.accessibilityExceptions.prefix(3).joined(separator: "; ")))")
        }
        if report.notices > 0 { problems.append("the window put up \(report.notices) notice(s)") }
        return problems
    }

    /// Each distinct exception once, with its frames.
    private static func printThrown(_ thrown: [AddressBarTyping.Thrown], label: String) {
        var said: Set<String> = []
        for one in thrown where said.insert(one.name + one.reason).inserted {
            let times = thrown.filter { $0.name == one.name && $0.reason == one.reason }.count
            print("\(tag) THROWN \(label) ×\(times): \(one.name): \(one.reason.prefix(600))")
            for frame in one.frames { print("\(tag) FRAME   \(frame.prefix(220))") }
        }
    }

    // MARK: Return

    private enum Expected {
        /// The profile's engine's results, as the proxy or the front page sees them.
        case engine
        case query(String)
        /// This host.
        case host(String)
        case address(host: String, path: String)
        /// Any page started: a completion may be an address, a search or an open tab switched to.
        case anyNavigation
    }

    private static func returnFindings(_ look: WindowLook?, engine: SearchEngine, label: String, expected: Expected,
                                       targets: [String], printPath: Bool) -> [String] {
        guard let look else { return ["no answer from the profile's window"] }
        guard look.found else { return ["no address bar found in the window (\(look.detail.prefix(200)))"] }
        guard let entered = try? JSONDecoder().decode(AddressBarTyping.Entered.self, from: Data(look.detail.utf8)) else {
            return ["an answer that is not a report: \(look.detail.prefix(300))"]
        }
        let seenByProxy = targets.isEmpty ? "nothing" : targets.joined(separator: " ")
        var line = "\(tag) RETURN \(label): field at Return \"\(entered.fieldAtReturn)\", the front page \(entered.pageBefore) → "
        line += "\(entered.pagesSeen.joined(separator: " → ")) (another page in front: \(entered.frontPageChanged)), "
        line += "tabs \(entered.tabsBefore) → \(entered.tabsAfter), the proxy saw \(seenByProxy); "
        line += "taken for the address bar's \(entered.returnSeen), "
        if entered.searchedWithProfilesEngine { line += "opened the results URL with the profile's engine, " }
        line += "caught by the typing guard \(entered.caughtByTypingGuard), by the run loop \(entered.caughtByRunLoop), "
        line += "thrown in all \(entered.thrown.count), notices \(entered.notices)"
        print(line)
        for place in entered.thrownAfterReturn { print("\(tag) COMMIT-THREW \(label): \(place.prefix(300))") }
        for rescue in entered.rescues { print("\(tag) RESCUED \(label): \(rescue.prefix(300))") }
        printThrown(entered.thrown, label: label)
        if printPath {
            print("\(tag) COMMIT-METHODS \(entered.commitMethods.count): \(entered.commitMethods.joined(separator: ", ").prefix(4000))")
            for frame in entered.navigationFrames { print("\(tag) COMMIT-PATH \(label)   \(frame.prefix(220))") }
        }
        let pages = entered.pagesSeen.compactMap { URL(string: $0) }
        let started: Bool
        let wanted: String
        switch expected {
        case .engine:
            wanted = "a search with \(engine.name)"
            started = targets.contains { AddressBarIntent.isResultsHost($0, of: engine) }
                || pages.contains { AddressBarIntent.isResultsHost($0.host ?? "", of: engine) }
        case .query(let query):
            wanted = "a search for \(query) with \(engine.name)"
            started = entered.fieldAtReturn == query && targets.contains { AddressBarIntent.isResultsHost($0, of: engine) }
                && pages.contains { url in
                    AddressBarIntent.isResultsHost(url.host ?? "", of: engine)
                        && URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "q", value: query)) == true
                }
        case .host(let host):
            wanted = host
            started = targets.contains { $0.hasPrefix(host + ":") || $0 == host } || pages.contains { $0.host == host }
        case .address(let host, let path):
            wanted = host + path
            started = pages.contains { $0.host == host && $0.path == path }
                && targets.contains { $0 == host || $0.hasPrefix(host + ":") }
        case .anyNavigation:
            wanted = "a page"
            started = entered.pagesSeen.count > 1 || entered.frontPageChanged || entered.tabsAfter != entered.tabsBefore || !targets.isEmpty
        }
        var problems: [String] = []
        if entered.typing.notices > 0 { problems.append("the window put up a notice while typing before Return") }
        if !started { problems.append("Return started no navigation to \(wanted)") }
        if !entered.returnSeen { problems.append("the Return was not taken for the address bar's (AddressBarCommit)") }
        if !entered.rescues.isEmpty {
            problems.append("Safari's code threw in the commit and the profile's process loaded it itself: \(entered.rescues.joined(separator: "; "))")
        } else if !entered.thrownAfterReturn.isEmpty {
            problems.append("Safari's code threw after Return: \(entered.thrownAfterReturn.joined(separator: "; "))")
        }
        if entered.outOfKeyPresses > 0 { problems.append("\(entered.outOfKeyPresses) key press(es) raised an exception") }
        if entered.caughtByRunLoop > 0 { problems.append("the run loop caught \(entered.caughtByRunLoop) exception(s)") }
        if entered.notices > 0 { problems.append("the window put up \(entered.notices) notice(s)") }
        return problems
    }

    /// Every request and tunnel the self-test proxy saw from `since` on (scripts/selftest_proxy.py,
    /// `/pb-targets.json`), asked of the proxy itself.
    private static func proxyTargets(port: Int, since: Int) async -> (count: Int, hosts: [String]) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: port,
        ]
        configuration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let url = URL(string: "http://proxied.selftest.invalid/pb-targets.json?since=\(since)"),
              let answer = try? await session.data(from: url),
              let object = try? JSONSerialization.jsonObject(with: answer.0) as? [String: Any] else {
            print("\(tag) INFO the proxy's list of requests could not be read")
            return (since, [])
        }
        return (object["count"] as? Int ?? since, (object["targets"] as? [String] ?? []).map { $0.lowercased() })
    }

    // MARK: Safari's stores

    private static func storeFindings(_ look: WindowLook?, label: String, details: Bool) -> [String] {
        guard let look, look.found,
              let report = try? JSONDecoder().decode(SafariStores.Report.self, from: Data(look.detail.utf8)) else {
            return ["no report of Safari's stores from the profile's process (\(look?.detail.prefix(200) ?? "no answer"))"]
        }
        if let made = report.preparation {
            print("\(tag) STORES \(label): the launch made \(made.made.count) folder(s)\(made.made.isEmpty ? "" : " (\(made.made.joined(separator: ", ")))"), "
                  + "made writable \(made.madeWritable), set aside \(made.setAside), could not \(made.failed)")
        } else {
            print("\(tag) STORES \(label): the launch made sure of nothing (not run in this process)")
        }
        for store in report.stores { print("\(tag) STORE \(label): \(store.line)") }
        let present = report.stores.filter(\.exists).count
        print("\(tag) STORES \(label): \(present) of \(report.stores.count) present; \(report.files.count) file(s) under the home's Library")
        if details {
            for file in report.files { print("\(tag) FILE \(file.prefix(220))") }
            for getter in report.getters { print("\(tag) GETTER \(getter.prefix(300))") }
        }
        if label.hasSuffix("after") {
            for store in report.stores { storesSeen[store.path, default: []].append(store) }
        }
        var problems: [String] = []
        for store in report.stores where store.exists {
            if !store.wellFormed { problems.append("\(store.path) is not a \(store.kind.rawValue)") }
            if !store.writable { problems.append("\(store.path) is not writable") }
            if store.opened?.hasPrefix("DOES NOT OPEN") == true { problems.append("\(store.path) \(store.opened ?? "")") }
        }
        for store in report.stores where store.kind == .folder && !store.exists {
            problems.append("the folder \(store.path) is missing")
        }
        if let made = report.preparation, !made.failed.isEmpty { problems.append("the launch could not: \(made.failed.joined(separator: "; "))") }
        return problems
    }

    /// Each store of the complete tree, against what the profiles' runs left.
    private static func summarizeStores() {
        guard !storesSeen.isEmpty else { return }
        var present: [String] = []
        var missing: [String] = []
        for store in SafariStoreLayout.stores {
            let seen = storesSeen[store.path] ?? []
            let there = seen.filter(\.exists).count
            let opening = seen.filter { $0.opened?.hasPrefix("opens") == true }.count
            let line = "\(store.path) (\(there)/\(seen.count)\(store.kind == .database ? ", opens \(opening)" : ""))"
            if there > 0 { present.append(line) } else { missing.append(line) }
        }
        print("\(tag) STORES SUMMARY present after the runs: \(present.joined(separator: ", "))")
        print("\(tag) STORES SUMMARY missing after the runs: \(missing.isEmpty ? "none" : missing.joined(separator: ", "))")
    }

    private static func wait(_ seconds: TimeInterval, until done: () -> Bool) async {
        let start = Date()
        while !done(), Date().timeIntervalSince(start) < seconds {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}
