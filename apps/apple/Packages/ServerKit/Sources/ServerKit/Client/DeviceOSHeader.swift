import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The `X-Device-OS` header sent on every request to our own server: `<os name> <version>; <model>`,
/// for example `iOS 27.1; iPhone15,2` or `macOS 27.0; Mac15,6`.
public enum DeviceOSHeader {
    public static let name = "X-Device-OS"

    /// `iOS 27.1; iPhone15,2`. The patch number is left out when it is zero. Nil when a part is empty or
    /// holds anything but printable ASCII, or is longer than 64 characters.
    public static func value(osName: String, major: Int, minor: Int, patch: Int, model: String) -> String? {
        let version = patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)"
        let os = "\(osName) \(version)"
        guard isPart(os), isPart(model), !model.contains(";") else { return nil }
        return "\(os); \(model)"
    }

    /// The header for this device, computed once.
    public static let current: String? = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
        let osName = "macOS"
        #else
        let osName = "iOS"
        #endif
        return value(osName: osName, major: v.majorVersion, minor: v.minorVersion, patch: v.patchVersion, model: hardwareModel())
    }()

    private static func isPart(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 64 && s.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7e }
    }

    /// `hw.machine` on iPhone and iPad, `hw.model` on Mac.
    private static func hardwareModel() -> String {
        #if canImport(Darwin)
        #if os(macOS)
        let key = "hw.model"
        #else
        let key = "hw.machine"
        #endif
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(cString: buffer)
        #else
        return "unknown"
        #endif
    }
}
