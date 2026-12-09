import Foundation
import Network
import AppCore
import CallCore

/// Watches the network path. Reports every change of network type, and flags changes that matter to a call
/// (the network came or went, or the main interface changed) using CallCore's `isMeaningfulChange`.
@MainActor
final class PathMonitor {
    private let monitor = NWPathMonitor()
    private var last: PathSnapshot?
    private var started = false
    private var settler = NetworkSettler()
    private var settleTask: Task<Void, Never>?

    /// `meaningful` is true when a running call should restart ICE.
    /// The satisfied path uses wired Ethernet (and not Wi-Fi or cellular). Updated before `onChange` runs.
    private(set) var isWired = false

    var onChange: ((_ network: NetworkType, _ meaningful: Bool) -> Void)?

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let snapshot = Self.snapshot(path)
            // No usable path is "no connection". Expensive paths (cellular, personal hotspot) count as mobile data.
            let network: NetworkType = path.status != .satisfied ? .offline : (path.isExpensive ? .mobile : .wifi)
            let wired = path.status == .satisfied && path.usesInterfaceType(.wiredEthernet)
                && !path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.cellular)
            Task { @MainActor in self?.isWired = wired; self?.apply(snapshot, network) }
        }
        monitor.start(queue: DispatchQueue(label: "app.calls.path"))
    }

    func stop() {
        guard started else { return }
        monitor.cancel()
        settleTask?.cancel()
    }

    private func apply(_ snapshot: PathSnapshot, _ network: NetworkType) {
        let meaningful = last.map { isMeaningfulChange(from: $0, to: snapshot) } ?? false
        last = snapshot
        // `isExpensive` can flip on a Wi-Fi path for a moment, which moved the call's data ceiling back and forth.
        // A wifi/mobile change is reported only once it has lasted; offline and the first report go out at once.
        // Frequent path updates restart the timer below, so a settled change is also applied here.
        if let settled = settler.poll(at: Date()) { onChange?(settled.network, settled.meaningful) }
        if let report = settler.observe(network, meaningful: meaningful, at: Date()) {
            onChange?(report.network, report.meaningful)
        }
        scheduleSettle()
    }

    private func scheduleSettle() {
        settleTask?.cancel()
        guard settler.isPending else { return }
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(NetworkSettler.settleSeconds + 0.1))
            guard !Task.isCancelled, let self else { return }
            if let report = self.settler.poll(at: Date()) { self.onChange?(report.network, report.meaningful) }
        }
    }

    private nonisolated static func snapshot(_ path: NWPath) -> PathSnapshot {
        let interface: String
        if path.usesInterfaceType(.wifi) { interface = "wifi" }
        else if path.usesInterfaceType(.cellular) { interface = "cellular" }
        else if path.usesInterfaceType(.wiredEthernet) { interface = "wired" }
        else { interface = "other" }
        return PathSnapshot(interface: interface, isSatisfied: path.status == .satisfied)
    }
}
