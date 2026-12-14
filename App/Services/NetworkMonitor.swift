import Foundation
import Network

/// Tracks whether the phone has a network connection and triggers a callback when it comes back online.
@MainActor
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()

    @Published private(set) var isOnline: Bool = true
    @Published private(set) var isConstrained: Bool = false
    /// Mobile data or a personal hotspot.
    @Published private(set) var isExpensive: Bool = false

    var onReconnect: (() -> Void)?

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "shelf.network", qos: .utility)
    private var hadUnsatisfied = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            let constrained = path.isConstrained
            let expensive = path.isExpensive
            Task { @MainActor [weak self] in
                self?.isExpensive = expensive
                self?.update(status: status, isConstrained: constrained)
            }
        }
        monitor.start(queue: queue)
    }

    private func update(status: NWPath.Status, isConstrained: Bool) {
        self.isOnline = (status == .satisfied)
        self.isConstrained = isConstrained

        if status != .satisfied {
            hadUnsatisfied = true
        } else if status == .satisfied, hadUnsatisfied {
            hadUnsatisfied = false
            onReconnect?()
        }
    }
}
