import Foundation

/// Main-run-loop polling for the VM title bar. Keep the last sample's deadline across
/// visibility changes so rapidly switching windows cannot generate extra connections.
final class ProxyLatencyPolling {
    private let interval: TimeInterval
    private let measure: () -> Void
    private var timer: Timer?
    private var nextSample = 0.0

    init(interval: TimeInterval = 15, measure: @escaping () -> Void) {
        self.interval = interval
        self.measure = measure
    }

    func setVisible(_ visible: Bool) {
        guard visible else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let due = now >= nextSample
        if due { nextSample = now + interval }
        let timer = Timer(timeInterval: nextSample - now, repeats: false) { [weak self] _ in
            self?.timer = nil
            self?.setVisible(true)
        }
        timer.tolerance = interval / 5
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        if due { measure() }
    }

    deinit { timer?.invalidate() }
}
