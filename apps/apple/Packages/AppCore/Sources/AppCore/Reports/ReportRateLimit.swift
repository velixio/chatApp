/// Error reports per app launch: one per code, five in all. Crash diagnostics are not limited by this.
public struct ReportRateLimit: Sendable {
    public static let maxPerLaunch = 5
    private var seen: Set<String> = []

    public init() {}

    /// `true` when an error with this code may be sent now; counts it.
    public mutating func allow(_ code: ReportCode) -> Bool {
        guard seen.count < Self.maxPerLaunch, seen.insert(code.rawValue).inserted else { return false }
        return true
    }
}
