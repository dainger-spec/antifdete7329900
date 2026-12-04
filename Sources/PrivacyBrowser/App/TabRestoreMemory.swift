#if DEBUG
import Darwin
import ObjCExceptions
import WebKit

/// Observed physical footprint of a disposable single-window fixture. Only
/// count WebContent processes identified by the fixture's own existing views.
/// Other applications may be starting WebKit processes at the same time.
@MainActor
final class TabRestoreMemory {
    static func pid(of view: WKWebView?) -> pid_t {
        let key = "_webProcessIdentifier"
        guard let view, view.responds(to: NSSelectorFromString(key)) else { return 0 }
        var result: pid_t = 0
        guard PBCatchException({ result = (view.value(forKey: key) as? NSNumber)?.int32Value ?? 0 }) == nil else { return 0 }
        return result
    }

    private struct Sample {
        let manager, profile, web: UInt64
        let views, processes, unreadable: Int
        var total: UInt64 { manager + profile + web }

        var summary: String {
            "total_mib=\(total >> 20) manager_mib=\(manager >> 20) profile_mib=\(profile >> 20) web_mib=\(web >> 20) "
                + "views_with_pid=\(views) web_processes=\(processes) unreadable=\(unreadable)"
        }
    }

    private var peak: Sample?
    private var last: Sample?
    private var samples = 0
    private var incomplete = 0
    private var observed: [pid_t: UInt64] = [:]

    func record(_ ids: [pid_t], expected: Int, child: pid_t) throws {
        guard ids.count == expected, let manager = ScaleCheck.processUsage(of: getpid()),
              let profile = ScaleCheck.processUsage(of: child) else {
            throw TabRestoreCheck.Failure(reason: "Incomplete tab or manager process information")
        }
        let assigned = ids.filter { $0 > 1 && $0 != child && $0 != getpid() }
        let distinct = Set(assigned)
        var bytes: UInt64 = 0
        var missing = 0
        for pid in distinct {
            guard let usage = ScaleCheck.processUsage(of: pid) else { missing += 1; continue }
            observed[pid] = usage.ri_proc_start_abstime
            bytes += usage.ri_phys_footprint
        }
        let sample = Sample(manager: manager.ri_phys_footprint, profile: profile.ri_phys_footprint,
                            web: bytes, views: assigned.count, processes: distinct.count, unreadable: missing)
        samples += 1
        if missing != 0 || assigned.count != expected { incomplete += 1 }
        if sample.total > (peak?.total ?? 0) { peak = sample }
        last = sample
    }

    func report(expected: Int) throws {
        guard let peak, let last else { throw TabRestoreCheck.Failure(reason: "No footprint samples") }
        print("TABS footprint_peak \(peak.summary) samples=\(samples) incomplete=\(incomplete)")
        print("TABS footprint_last \(last.summary)")
        guard !observed.isEmpty, last.unreadable == 0, last.views == expected else {
            throw TabRestoreCheck.Failure(reason: "Incomplete WebContent coverage after loading")
        }
    }

    func reportAfterStop() async {
        // Compare start times as the OS can reuse a PID after the process exits.
        try? await Task.sleep(for: .seconds(3))
        let remaining = observed.compactMap { pid, start -> UInt64? in
            guard let usage = ScaleCheck.processUsage(of: pid), usage.ri_proc_start_abstime == start else { return nil }
            return usage.ri_phys_footprint
        }
        print("TABS after_stop_seconds=3 observed_web=\(observed.count) still_readable=\(remaining.count) web_mib=\(remaining.reduce(0, +) >> 20)")
    }
}
#endif
