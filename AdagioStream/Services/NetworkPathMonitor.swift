import Foundation
import Network

/// beads_mobilemusic-aqz.1: owns the NWPathMonitor, its queue, and the
/// last-observed path state. Decides which path updates are transitions
/// worth a reconnect (network came back, or the primary interface changed
/// while satisfied) and reports them through `onTransition`. The reconnect
/// policy itself (cooldown, interruption gating, guard) stays in
/// AudioPlayerService.
@MainActor
final class NetworkPathMonitor {
    struct Snapshot: Equatable {
        var status: NWPath.Status
        var primary: NWInterface.InterfaceType?
        var isExpensive: Bool
        var isConstrained: Bool
    }

    /// Injectable path source for tests: called once by `start()` with a
    /// main-actor sink to deliver snapshots into. `nil` = real NWPathMonitor.
    typealias Source = (_ sink: @escaping (Snapshot) -> Void) -> Void

    /// Fired on the main actor with a human-readable reason.
    var onTransition: ((String) -> Void)?

    /// How often the network went, came back or changed its interface.
    var changes = 0

    private let source: Source?
    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "com.adagiostream.pathmonitor")
    private var lastStatus: NWPath.Status?
    private var lastPrimary: NWInterface.InterfaceType?
    private let log = DebugLogger.shared

    init(source: Source? = nil) {
        self.source = source
    }

    /// "unknown" until the first update, else e.g. "satisfied via wifi".
    var summary: String {
        guard let status = lastStatus else { return "unknown" }
        return "\(Self.statusName(status)) via \(lastPrimary.map(Self.interfaceName) ?? "none")"
    }

    func start() {
        if let source {
            source { [weak self] in self?.handle($0) }
            return
        }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let snapshot = Snapshot(
                status: path.status,
                primary: Self.primaryInterfaceType(for: path),
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained
            )
            // NWPathMonitor invokes the handler on its own queue; hop to the
            // MainActor since consumers touch @MainActor state.
            Task { @MainActor [weak self] in
                self?.handle(snapshot)
            }
        }
        monitor.start(queue: queue)
    }

    private func handle(_ path: Snapshot) {
        let primary = path.primary
        let primaryName = primary.map(Self.interfaceName) ?? "none"
        let statusName = Self.statusName(path.status)

        // First fire after start() — record state, don't treat as a transition.
        guard let previousStatus = lastStatus else {
            lastStatus = path.status
            lastPrimary = primary
            log.log("Path monitor initial: status=\(statusName), primary=\(primaryName), expensive=\(path.isExpensive), constrained=\(path.isConstrained)", category: .player)
            return
        }

        let statusBecameSatisfied = previousStatus != .satisfied && path.status == .satisfied
        let previousPrimary = lastPrimary
        let interfaceChanged = path.status == .satisfied
            && previousPrimary != nil
            && primary != nil
            && primary != previousPrimary

        if path.status != previousStatus || primary != previousPrimary { changes += 1 }
        lastStatus = path.status
        lastPrimary = primary

        guard statusBecameSatisfied || interfaceChanged else { return }

        let previousPrimaryName = previousPrimary.map(Self.interfaceName) ?? "none"
        let reason = statusBecameSatisfied
            ? "network came back (\(Self.statusName(previousStatus)) -> \(statusName))"
            : "primary interface changed (\(previousPrimaryName) -> \(primaryName))"
        log.log("Path transition: \(reason), expensive=\(path.isExpensive), constrained=\(path.isConstrained)", category: .player)
        onTransition?(reason)
    }

    private nonisolated static func primaryInterfaceType(for path: NWPath) -> NWInterface.InterfaceType? {
        for type in [NWInterface.InterfaceType.wifi, .cellular, .wiredEthernet, .loopback, .other] {
            if path.usesInterfaceType(type) { return type }
        }
        return nil
    }

    private static func interfaceName(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .cellular: return "cellular"
        case .wiredEthernet: return "ethernet"
        case .loopback: return "loopback"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }

    private static func statusName(_ status: NWPath.Status) -> String {
        switch status {
        case .satisfied: return "satisfied"
        case .unsatisfied: return "unsatisfied"
        case .requiresConnection: return "requiresConnection"
        @unknown default: return "unknown"
        }
    }
}
