#!/usr/bin/env python3
"""Fails when the app logs something private to the unified log in clear.

The vault keeps profile names, proxy hosts, exit IPs, URLs and the user's settings encrypted at
rest; a log line written with `privacy: .public` keeps whatever it interpolates in plaintext in
/var/db/diagnostics (notice level and above), readable with `log show` and shipped in a
sysdiagnose. So an interpolation marked public must be one of the things below, which say nothing
about the user or their browsing: a profile's random UUID, a count or size, a process id, a status
or enum raw value, a yes/no, or the name of a class, method or hook this build looks for.

Anything else is private (`privacy: .private`, the default for strings). An expression that is
safe but not recognised here is listed in ALLOWED_EXPRESSIONS with the reason it is safe.

Usage: scripts/check_log_privacy.py [source root]   (default: Sources)
"""
import os
import re
import sys

# What a public interpolation may end with, or be.
SAFE_PATTERNS = [
    r"\.uuidString$",                    # a profile's random id
    r"(\.|^)count$", r"\.files$", r"\.bytes$",
    r"processIdentifier$",
    r"\.rawValue$",
    r"(==|!=) nil$",                     # a yes/no
    r"^(true|false)$",
    r"\.logKind\b",                      # an error's type, domain and code, not its text
    r"^Int\(",                            # a number
    r"NSStringFromClass\(", r"type\(of:",  # a class name
]

# Safe expressions the patterns do not recognise, each with why.
ALLOWED_EXPRESSIONS = {
    # Numbers and yes/no values.
    "carried": "how many proxy configurations a store carries",
    "restored": "a count of restored items",
    "confirmed": "whether the account server confirmed this Mac's sign-out (yes or no)",
    "sitesAdded": "a count",
    "self.cookiesCollected": "a count",
    "installed": "a yes/no or a count of hooks",
    "bundled": "a yes/no: whether a bundled file was used",
    "absent": "names of private classes and methods this macOS does not have",
    "onProfile": "a yes/no",
    "accepted": "a yes/no: whether a proxy provider took an IP change",
    "newIPSeen": "a yes/no: whether the proxy answered after an IP change",
    "status": "a process exit status",
    "pid": "a process identifier (a profile's own process, held by the network guard)",
    "decoded.pid": "a process identifier the app asked the network guard to hold",
    "running": "a yes/no: whether the network guard's filter runs",
    "current": "a yes/no: whether the installed network guard is this app's version",
    "report?.dropped ?? -1": "a count of flows the network guard dropped for its probe",
    "report?.seenOnItsBehalf ?? -1": "a count of flows the network guard saw opened for its probe",
    "host.address.port": "the port on 127.0.0.1 the system gave a profile's WebRTC relay",
    "missing": "names of private classes and methods this macOS does not have",
    "missing ? \"requested, no credentials set\" : \"rejected\"": "a fixed text",
    "configuration.lastProxyLocation == nil ? \"the system time zone\" : \"the last known location\"": "a fixed text",
    # Names of this build's own hooks, classes and methods, from the code, not from the user.
    "className": "an Objective-C class name from this build's list",
    "selectorName": "a selector from this build's list",
    "hook": "the name of one of this build's hooks",
    "frame": "a frame of a call stack: symbol names of system frameworks",
    "scheme": "a URL scheme (http, https, file…), not the address",
    "wanted": "a yes/no: whether the profile has a proxy",
    "exceptionName": "an Objective-C exception's name (its reason is logged privately)",
    "origin": "which initializer built a web view, a label in the code",
    "viewsAround": "class names of Safari's views and the names of their nil instance variables (SafariWindowGuard.describe(around:)): no page content",
    "madeSaid": "a fixed text: whether a nib was made",
    "ownerClass": "the class name of a nib's owner (SafariWindowGuard.watchReadingListRows)",
    "topLevel": "class names of a nib's top-level objects (SafariWindowGuard.watchReadingListRows)",
    "folderKind": "a bookmark folder's class, whether it has a title (yes or no, never the title) and its kind's yes/no flags (SafariWindowGuard.describe(folder:))",
    "self.lastTerminationReason": "why a page's process ended, WebKit's reason by a name in the code (BrowserTab.terminationReason)",
    "closures.sorted.joined(separator: \", \")": "which kernel closures applied, labels in the code",
    "enabled ? schedule.everyHours : 0": "a number of hours",
    "(message.body as? [String: Any])?[\"type\"] as? String ?? \"?\"":
        "the kind of message AutoFill's own script sent, from its content world, which pages cannot post to",
}

# Safe in one file only, where the name means something harmless.
ALLOWED_IN_FILE = {
    ("VMHelperProcess.swift", "helperLine"):
        "a line the machines' helper wrote itself (HelperIO.log): what a machine's network did, in kinds and "
        "counts — the network and the connector never put a name or an address in one (VMNetCore's tests hold them to it)",
    ("NetworkGuard.swift", "cause"): "why the network guard was lost: a fixed word from the code or a state's name",
    ("NetworkGuard.swift", "refusal"): "why the network guard did not take a process: a fixed text of its own (GuardService) or of the app",
    ("GuardFilterProvider.swift", "opener.name"): "the name of the process that opened a dropped flow (WebKit's, the system's), not an address",
    ("GuardFilterProvider.swift", "summary.counts"):
        "how many flows the filter was given in five seconds, by kind (FlowTally.WindowSummary): no name, no address",
    ("GuardFilterProvider.swift", "checkFlowProperty"):
        "a property of the flow object of a flow to TEST-NET-3 (the guard's check, the diagnosis's own), "
        "never routed: its tokens' pids, its direction, its identifier — nothing of anyone's",
    ("GuardFilterProvider.swift", "checkFirstData"):
        "what the guard read at the first data of a flow to TEST-NET-3: pids, the kernel's record of its "
        "socket (ports, the documentation address, pids), the verdict — nothing of anyone's",
    ("GuardFilterProvider.swift", "check.description"):
        "a flow to the documentation network 203.0.113.0/24 only (TEST-NET-3, never routed: the check's probe, the diagnosis's "
        "own): that address, the processes it is counted for and opened by, their pids and signing identifiers, the verdict",
    ("SafariChrome.swift", "path"): "a Safari framework's path, under /System or /Applications",
    ("SafariChrome.swift", "reason"): "dlerror() for a Safari framework",
    ("SafariChrome.swift", "name"): "a nib's name in Safari's frameworks",
    ("SafariChrome.swift", "url.path"): "a nib inside Safari's frameworks",
    ("SafariChrome.swift", "bundle?.bundlePath ?? \"the main bundle\""): "a bundle's path",
    ("SafariChrome.swift", "nibName"): "the name of a nib Safari's code asks AppKit for",
    ("SafariChrome.swift", "given.bundlePath"): "the bundle Safari's code asked for a nib: Safari's own, or this app's",
    ("SafariChrome.swift", "String(cString: strerror(errno))"): "a system error's text",
    ("SafariChrome.swift", "String(describing: NSApp.map { type(of: $0) })"): "a class name",
    ("SafariChrome.swift", "closed.joined(separator: \", \")"): "names of Safari's classes and the WebKit selectors closed in them",
    ("SafariChromeHost.swift", "structural.joined(separator: \", \")"): "names of Safari's classes this macOS lacks",
    ("SafariStores.swift", "path"): "a store's path relative to the profile's home, from SafariStoreLayout's list (Library/Safari/…)",
    ("SafariStores.swift", "line"):
        "what could not be done to a store: its path relative to the home, from SafariStoreLayout's list, and an error's domain and code",
    ("AddressBarCommit.swift", "place"):
        "where Safari's code threw after Return: a class and selector of Safari's (SafariTypingGuard's lists), a fixed text of "
        "this file's and an exception's name — never its reason, never what was typed",
    ("AddressBarCommit.swift", "intent.thrownIn.joined(separator: \"; \")"): "the same places, one after the other",
    ("AddressBarCommit.swift", "encodings.joined(separator: \" \")"): "Objective-C type encodings of a method of Safari's",
    ("AddressBarCommit.swift", "answer"): "the Objective-C type encoding of what a method of Safari's answers",
    ("AddressBarCommit.swift", "SafariChrome.searchEngineInUse"): "the name of a search engine in Safari's own provider list",
    ("AddressBarCommit.swift", "wanted.name"): "the name of a search engine of the app's fixed list (SearchEngine.name)",
    ("SafariChromeHost.swift", "patched.joined(separator: \", \")"): "names of Safari's configuration factories",
    ("ProxyGeoLookup.swift", "service.url.host ?? \"?\""): "a geolocation service of the app's own list, not the proxy",
    ("ProxyExitLookup.swift", "endpoint.host ?? \"?\""): "Cloudflare's trace address of the app's own list (1.1.1.1, 1.0.0.1), not the proxy",
    ("ContentRules.swift", "identifier"): "the rule list's identifier, a constant of the code",
    ("ExceptionLog.swift", "when"): "where an exception was seen: a fixed text of that file",
    ("ProfileManager.swift", "attempt"): "the number of the retry in the fixed UDP association loop",
    ("ProfileManager.swift", "report.forced"): "a yes/no: whether a seal was forced",
    ("ProfileProcess.swift", "pid"): "a profile's process id",
    ("ProfileProcess.swift", "signaled ? \"signal\" : \"exit status\""): "a fixed text",
    ("ProfileProcess.swift", "status"): "a process's exit status or signal number",
    ("ProfileManager.swift", "report.attempts"): "a count of seal attempts",
    ("ProfileManager.swift", "report.pagesClosed"): "a count of pages closed",
    ("ProfileManager.swift", "report.noticeShown"): "a yes/no: whether a profile's window said its cookies were put back",
    ("CookieSnapshotKeeper.swift", "note"):
        "what the check of a profile's cookie file found (BinaryCookiesFile): fixed words of the code and counts of records, "
        "never a cookie's name, value or domain (CookieRecoveryTests)",
    ("SafariAccountPreferences.swift", "domain"): "a preferences domain's name from the code: com.apple.Safari, or the self-test's",
    ("SafariAccountPreferences.swift", "removed"): "names of com.apple.Safari keys from that file's own list, or \"none\"",
    ("SafariAccountPreferences.swift", "left"): "names of com.apple.Safari keys from that file's own list, or \"none\"",
    ("LicenseSelfTest.swift", "marker"):
        "a random marker the self-test writes to find it in the log again: nothing of the user's",
    ("LicenseSelfTest.swift", "secondMarker"):
        "the same, written again after the email and the new key, to show the log is read to its end: nothing of the user's",
    ("LicenseSelfTest.swift", "thirdMarker"):
        "the same, written again after the code's sign-in and the robot check, to show the log is read to its end: nothing of the user's",
    ("ExceptionLog.swift", "redactedReason"):
        "an exception's reason with every address, path, e-mail, quote and long number cut out "
        "(LogRedaction, LogRedactionTests); the full reason is logged privately",
}

def interpolations(text):
    """Yields (offset, inner) for every \\( ... ) in text, nested parentheses included."""
    i = 0
    while True:
        i = text.find("\\(", i)
        if i < 0:
            return
        depth, j = 1, i + 2
        while j < len(text) and depth:
            if text[j] == "(":
                depth += 1
            elif text[j] == ")":
                depth -= 1
            j += 1
        yield i, text[i + 2:j - 1]
        i = j

def split_privacy(inner):
    """The interpolated expression and its privacy argument, if any (top-level comma only)."""
    depth = 0
    for k, ch in enumerate(inner):
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif ch == "," and depth == 0:
            rest = inner[k + 1:].strip()
            if rest.startswith("privacy:"):
                return inner[:k].strip(), rest
    return inner.strip(), None

def is_safe(expression, path):
    if expression in ALLOWED_EXPRESSIONS or (os.path.basename(path), expression) in ALLOWED_IN_FILE:
        return True
    return any(re.search(pattern, expression) for pattern in SAFE_PATTERNS)

def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "Sources"
    problems = []
    for folder, _, files in os.walk(root):
        for name in files:
            if not name.endswith(".swift"):
                continue
            path = os.path.join(folder, name)
            text = open(path, encoding="utf-8").read()
            for offset, inner in interpolations(text):
                expression, privacy = split_privacy(inner)
                if privacy is None or not privacy.startswith("privacy: .public"):
                    continue
                if not is_safe(expression, path):
                    line = text.count("\n", 0, offset) + 1
                    problems.append(f"{path}:{line}: `{expression}` is logged with privacy: .public")
    for problem in problems:
        print(problem)
    if problems:
        print(f"\n{len(problems)} interpolation(s) would keep something of the user's in the system log in clear: "
              "make them privacy: .private, or add them to ALLOWED_EXPRESSIONS with why they are safe.")
        return 1
    print("log privacy: every public interpolation is an id, a count, a status or a name from the code")
    return 0

if __name__ == "__main__":
    sys.exit(main())
