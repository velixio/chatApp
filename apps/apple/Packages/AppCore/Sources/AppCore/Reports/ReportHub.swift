import Foundation

/// Where code in the packages hands an error code to the app's reporter. Does nothing until the app installs a handler
/// (which it does only while the switch is on and the build has an address).
public final class ReportHub: @unchecked Sendable {
    public static let shared = ReportHub()
    private let lock = NSLock()
    private var handler: (@Sendable (ReportCode) -> Void)?

    public init() {}

    public func install(_ handler: (@Sendable (ReportCode) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        self.handler = handler
    }

    public func report(_ code: ReportCode) {
        lock.lock(); let current = handler; lock.unlock()
        current?(code)
    }
}
