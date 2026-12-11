// swift-tools-version:5.9
//
// PrivacyBrowser — multi-profile WebKit browser prototype for macOS.
//
// Targets:
//   BrowserCore     Platform-independent core: crypto, encrypted profile store,
//                   password vault, encrypted directory archives, sync format.
//                   Builds on macOS (CryptoKit + CommonCrypto) and on Linux
//                   (swift-crypto) so the security-critical code can be unit
//                   tested in CI without a Mac.
//   TunnelCore      Platform-independent WebRTC relay logic: STUN/TURN server, SOCKS5 UDP codec,
//                   the relay's route. Tested on Linux and macOS like BrowserCore.
//   NetworkGuardCore Platform-independent rules of the network guard (what a profile's process
//                   may reach while its WebRTC goes through its proxy), tested on Linux and macOS.
//   VMNetCore       Platform-independent network of a virtual machine profile (docs/VM_NETWORK.md): a
//                   userspace stack on the guest's Ethernet frames — ARP, DHCP, DNS, a TCP terminator,
//                   UDP through the proxy's relay — whose only way out is the profile's proxy. Tested on Linux and macOS; on Linux also
//                   against the kernel's own TCP (vmnet-interop, scripts/vmnet_interop.sh).
//   TunnelTransport macOS only: the relay's network side (SOCKS5 over Network.framework), the
//                   TURN server's UDP socket on loopback, the proxy's UDP check.
//   NetworkGuardExtension  macOS only: the content filter's system extension (docs/TUNNEL.md).
//                   Packaged and signed into the app only by `NE=1 scripts/build-app.sh`.
//   ObjCExceptions  macOS only: an Objective-C `@try` around a call, for Safari's code called
//                   from Swift tasks (PBCatchException).
//   PrivacyBrowser  macOS app (SwiftUI + AppKit + WebKit). macOS only.
//   lumen-xray-config  The relay's configuration for a share link (BrowserCore's XrayConfig), for
//                   scripts/xray_relay_check.py. macOS and Linux; not in the app.
//   pbupdate        Makes and checks the signed update feed (scripts/release.sh, docs/UPDATES.md)
//                   with BrowserCore's own checks. macOS and Linux.
//   UpdateInstaller macOS only: replaces the app with a checked release (code signature, process
//                   list, the swap), tested on real bundles by UpdateInstallerTests.
//   PrivacyBrowserUpdater  macOS only: the installer helper, Contents/Helpers/PrivacyBrowser
//                   Updater.app, which the app starts at the end of a quit (docs/UPDATES.md §3).
//   UpdateProgress  macOS only: the update's progress window (SwiftUI), shown by the app and by
//                   the helper alike.
//   LumenVM         macOS only: the virtual machines' helper (docs/VM.md) — the one executable that
//                   loads Apple's Virtualization.framework and is signed with its right. Put into
//                   the app only by `VM=1 scripts/build-app.sh`; CI builds it with VM=check.
//   MachineCover    macOS only: the cover over a virtual machine's screen while its start makes it
//                   the profile's (SwiftUI) — shown by LumenVM, drawn by the app's UI snapshots.
//
import PackageDescription

var packageDependencies: [Package.Dependency] = []
var coreDependencies: [Target.Dependency] = []

#if os(Linux)
// CryptoKit is Apple-only. swift-crypto exposes the same API surface on Linux.
packageDependencies.append(.package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"4.0.0"))
coreDependencies.append(.product(name: "Crypto", package: "swift-crypto"))
#endif

var targets: [Target] = [
    .target(
        name: "BrowserCore",
        dependencies: coreDependencies,
        path: "Sources/BrowserCore"
    ),
    .testTarget(
        name: "BrowserCoreTests",
        dependencies: ["BrowserCore"],
        path: "Tests/BrowserCoreTests",
        // Read by the tests from the checkout (#filePath): the server's test vectors, as it publishes them.
        exclude: ["Fixtures"]
    ),
    .target(
        name: "TunnelCore",
        dependencies: coreDependencies,
        path: "Sources/TunnelCore"
    ),
    .testTarget(
        name: "TunnelCoreTests",
        dependencies: ["TunnelCore"],
        path: "Tests/TunnelCoreTests"
    ),
    .target(
        name: "NetworkGuardCore",
        dependencies: ["TunnelCore"],
        path: "Sources/NetworkGuardCore"
    ),
    .testTarget(
        name: "NetworkGuardCoreTests",
        dependencies: ["NetworkGuardCore"],
        path: "Tests/NetworkGuardCoreTests"
    ),
    // No dependency on the other targets, and none outside the package: Foundation and sockets.
    .target(
        name: "VMNetCore",
        path: "Sources/VMNetCore"
    ),
    .testTarget(
        name: "VMNetCoreTests",
        dependencies: ["VMNetCore"],
        path: "Tests/VMNetCoreTests"
    ),
    // The OpenVPN tunnel's TCP/IP stack (docs/OPENVPN.md): lwIP 2.2.1 (BSD-3-Clause, lwip/COPYING),
    // its core vendored unchanged, behind one C file of Lumen's (include/LumenLwIP.h).
    .target(
        name: "CLwIP",
        path: "Sources/CLwIP",
        exclude: ["lwip/COPYING", "README.md"],
        cSettings: [.headerSearchPath("lwip/src/include"), .headerSearchPath("port")]
    ),
    // What the app and the tunnel's program share (docs/OPENVPN.md): the local port's credential
    // check, the loopback forwarders that are OpenVPN's only way to its servers, addresses and system
    // calls. Platform-independent, no lwIP; tested with OpenVPNStack.
    .target(
        name: "OpenVPNLink",
        dependencies: coreDependencies,
        path: "Sources/OpenVPNLink"
    ),
    .target(name: "PPTPLink"),
    .testTarget(name: "PPTPLinkTests", dependencies: ["PPTPLink"]),
    // The OpenVPN tunnel's own side (docs/OPENVPN.md): the authenticated SOCKS5 server on 127.0.0.1
    // that a profile is given, its connections and its resolver through the tunnel, over CLwIP.
    // Platform-independent, tested on Linux and macOS; run by LumenTunnel.
    .target(
        name: "OpenVPNStack",
        dependencies: ["CLwIP", "OpenVPNLink", "PPTPLink"],
        path: "Sources/OpenVPNStack"
    ),
    .testTarget(
        name: "OpenVPNStackTests",
        dependencies: ["OpenVPNStack", "OpenVPNLink", "BrowserCore"],
        path: "Tests/OpenVPNStackTests"
    ),
    // The program OpenVPN starts as its tun device (`--dev-node unix:`): OpenVPNStack on the socket
    // OpenVPN hands it. macOS and Linux (the Linux test against a real OpenVPN server).
    .executableTarget(
        name: "LumenTunnel",
        dependencies: ["OpenVPNStack"],
        path: "Sources/LumenTunnel"
    ),
    .executableTarget(
        name: "pbupdate",
        dependencies: ["BrowserCore"],
        path: "Sources/pbupdate"
    ),
    // The relay's configuration for a share link, as the app gives it to Xray (docs/TUNNEL.md,
    // "Links"): for scripts/xray_relay_check.py, which runs it against real Xray servers of every
    // protocol. macOS and Linux; never in the app.
    .executableTarget(
        name: "lumen-xray-config",
        dependencies: ["BrowserCore"],
        path: "Sources/lumen-xray-config"
    ),
]

var products: [Product] = [
    .library(name: "BrowserCore", targets: ["BrowserCore"]),
    .library(name: "TunnelCore", targets: ["TunnelCore"]),
    .library(name: "NetworkGuardCore", targets: ["NetworkGuardCore"]),
    .library(name: "VMNetCore", targets: ["VMNetCore"]),
    .library(name: "OpenVPNLink", targets: ["OpenVPNLink"]),
    .executable(name: "pbupdate", targets: ["pbupdate"]),
    .executable(name: "LumenTunnel", targets: ["LumenTunnel"]),
]

#if os(Linux)
// The interop test's own program (scripts/vmnet_interop.sh): VMNetCore on a TAP device, so that
// Linux's TCP/IP stack plays the guest. Linux only; the macOS build never sees it.
targets.append(
    .executableTarget(
        name: "vmnet-interop",
        dependencies: ["VMNetCore"],
        path: "Sources/vmnet-interop"
    )
)
products.append(.executable(name: "vmnet-interop", targets: ["vmnet-interop"]))
#endif

#if os(macOS)
products.append(.executable(name: "LumenPPTPGRE", targets: ["LumenPPTPGRE"]))
targets.append(contentsOf: [
    .target(
        name: "TunnelTransport",
        dependencies: ["TunnelCore"],
        path: "Sources/TunnelTransport"
    ),
    .executableTarget(name: "LumenPPTPGRE", dependencies: ["PPTPLink"]),
    .executableTarget(
        name: "NetworkGuardExtension",
        dependencies: ["NetworkGuardCore"],
        path: "Sources/NetworkGuardExtension"
    ),
    // The system virtual camera's frames (docs/CAMERA.md): drawn in the app's own process from the
    // profile's settings (SystemCameraFeed) and handed to the extension — which runs as macOS's
    // camera user and cannot read the person's app group — through its sink stream.
    .target(
        name: "CameraRendering",
        path: "Sources/CameraRendering"
    ),
    // The system virtual camera (a CMIO Camera Extension; docs/CAMERA.md). It publishes the device
    // and passes on the frames the app sends to its sink stream; no BrowserCore dependency, so the
    // extension stays small. Built and laid out beside the app with CAM=check (CI checks it
    // compiles against the SDK), signed and embedded with CAM=1 (scripts/build-app.sh).
    .executableTarget(
        name: "CameraExtension",
        dependencies: ["CameraRendering"],
        path: "Sources/CameraExtension"
    ),
    .target(
        name: "ObjCExceptions",
        path: "Sources/ObjCExceptions"
    ),
    .testTarget(name: "SafariFactoryTests", dependencies: ["ObjCExceptions"]),
    // The cover over a virtual machine's start (docs/VM.md): the helper shows it, the app's UI
    // snapshots draw it. SwiftUI, and no Virtualization.framework: the app still links none.
    .target(name: "ProjectWindows", dependencies: ["BrowserCore"]),
    .target(
        name: "MachineCover",
        dependencies: ["BrowserCore"],
        path: "Sources/MachineCover"
    ),
    .executableTarget(
        name: "PrivacyBrowser",
        dependencies: ["BrowserCore", "TunnelCore", "TunnelTransport", "NetworkGuardCore", "ObjCExceptions", "CameraRendering",
                       "MachineCover", "ProjectWindows", "OpenVPNLink", "PPTPLink", "UpdateProgress"],
        path: "Sources/PrivacyBrowser"
    ),
    // The update's progress window (docs/UPDATES.md §7): the app shows it while it downloads and
    // checks, the installer helper while it swaps and restarts — one window, drawn by one module.
    .target(
        name: "UpdateProgress",
        dependencies: ["BrowserCore"],
        path: "Sources/UpdateProgress"
    ),
    .target(
        name: "UpdateInstaller",
        dependencies: ["BrowserCore"],
        path: "Sources/UpdateInstaller"
    ),
    .executableTarget(
        name: "PrivacyBrowserUpdater",
        dependencies: ["BrowserCore", "UpdateInstaller", "UpdateProgress"],
        path: "Sources/PrivacyBrowserUpdater"
    ),
    .testTarget(
        name: "UpdateInstallerTests",
        dependencies: ["BrowserCore", "UpdateInstaller"],
        path: "Tests/UpdateInstallerTests"
    ),
    // The virtual machines' helper (docs/VM.md): Virtualization.framework, and the machine's
    // network through its profile's proxy (VMNetCore). The app itself links neither.
    .executableTarget(
        name: "LumenVM",
        dependencies: ["BrowserCore", "VMNetCore", "MachineCover", "ProjectWindows"],
        path: "Sources/LumenVM"
    ),
])
products.append(.executable(name: "PrivacyBrowser", targets: ["PrivacyBrowser"]))
products.append(.executable(name: "PrivacyBrowserUpdater", targets: ["PrivacyBrowserUpdater"]))
products.append(.executable(name: "NetworkGuardExtension", targets: ["NetworkGuardExtension"]))
products.append(.executable(name: "CameraExtension", targets: ["CameraExtension"]))
products.append(.executable(name: "LumenVM", targets: ["LumenVM"]))
#endif

let package = Package(
    name: "PrivacyBrowser",
    // macOS 14 is the minimum: WKWebsiteDataStore(forIdentifier:) and
    // WKWebsiteDataStore.proxyConfigurations were introduced in macOS 14 (Sonoma).
    // Without them neither persistent per-profile isolation nor per-profile
    // proxies are available through public API.
    platforms: [.macOS(.v14)],
    products: products,
    dependencies: packageDependencies,
    targets: targets
)
