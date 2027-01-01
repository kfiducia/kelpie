import Foundation

/// Which version of the app this is, and how it got onto the phone, in one line.
public enum BuildInfo {
    public enum Channel: Equatable, Sendable {
        /// Installed from a Mac (Xcode or `scripts/device.sh`): no App Store receipt at all.
        case dev
        case testFlight
        case appStore
    }

    /// The channel. iOS reports a receipt location even where no receipt exists, so a build
    /// carrying its own provisioning profile (Xcode, `scripts/device.sh`) is the dev build; else
    /// the receipt's file name says (`sandboxReceipt` is TestFlight's).
    public static func channel(receiptName: String?, hasProvisioningProfile: Bool) -> Channel {
        if hasProvisioningProfile { return .dev }
        switch receiptName {
        case "sandboxReceipt": return .testFlight
        case nil, "": return .dev
        default: return .appStore
        }
    }

    /// "0.1.17 (3) · TestFlight".
    public static func line(version: String?, build: String?, channel: Channel) -> String {
        let name = switch channel {
        case .dev: "Dev build"
        case .testFlight: "TestFlight"
        case .appStore: "App Store"
        }
        var out = version ?? "?"
        if let build, !build.isEmpty { out += " (\(build))" }
        return "\(out) · \(name)"
    }
}
