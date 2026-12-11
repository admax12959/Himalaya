import Foundation
public import HimalayaCore
import CryptoKit
import IOKit

/// Deterministic, clone-resistant per-Mac + per-AppSupport device identity provider (`dev-<12hex>`).
/// Binds macOS `IOPlatformUUID` together with `appSupportRootPath` so VM clones or twin TempDir sandboxes
/// on the same Mac automatically obtain distinct `device_id` values without touching disk or Keychain.
public enum ColabDeviceIdentityProvider {
    private static let digestPrefix = "himalaya-device:"

    /// Resolves the local Mac's device identity for the given `AppSupportPaths`.
    public static func resolve(
        appSupportPaths: AppSupportPaths,
        platformUUIDOverride: String? = nil,
        deviceNameOverride: String? = nil
    ) -> ColabDeviceIdentity {
        resolve(
            appSupportRootPath: appSupportPaths.rootURL.standardizedFileURL.path,
            platformUUIDOverride: platformUUIDOverride,
            deviceNameOverride: deviceNameOverride
        )
    }

    /// Computes `dev-<12 lowercase hex>` from `SHA256("himalaya-device:" + IOPlatformUUID + ":" + appSupportRootPath)`.
    /// When `IOPlatformUUID` cannot be read (e.g. restricted sandbox), falls back to an empty string while remaining
    /// strongly bound to `appSupportRootPath`.
    public static func resolve(
        appSupportRootPath: String,
        platformUUIDOverride: String? = nil,
        deviceNameOverride: String? = nil
    ) -> ColabDeviceIdentity {
        let normalizedRoot = URL(fileURLWithPath: appSupportRootPath).standardizedFileURL.path
        let rawUUID = platformUUIDOverride ?? readIOPlatformUUID() ?? ""
        let trimmedUUID = rawUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceID = deriveDeviceID(platformUUID: trimmedUUID, appSupportRootPath: normalizedRoot)
        let deviceName = resolveDeviceName(override: deviceNameOverride)
        return ColabDeviceIdentity(deviceID: deviceID, deviceName: deviceName)
    }

    /// Pure deterministic derivation helper: `dev-` + first 12 lowercase hex chars of SHA-256.
    public static func deriveDeviceID(platformUUID: String, appSupportRootPath: String) -> String {
        let payload = "\(digestPrefix)\(platformUUID):\(appSupportRootPath)"
        let hexPrefix = SHA256.hash(data: Data(payload.utf8))
            .prefix(6)
            .map { String(format: "%02x", $0) }
            .joined()
        return "dev-\(hexPrefix)"
    }

    /// Reads macOS `IOPlatformUUID` via IOKit without spawning subprocesses or touching disk/Keychain.
    /// Returns `nil` cleanly if the IOKit registry is unavailable in a restricted sandbox.
    public static func readIOPlatformUUID() -> String? {
        guard let matching = IOServiceMatching("IOPlatformExpertDevice") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            kIOPlatformUUIDKey as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? String else {
            return nil
        }
        let trimmed = prop.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func resolveDeviceName(override: String?) -> String {
        if let override {
            let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let localized = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localized.isEmpty
        {
            return localized
        }
        let hostName = ProcessInfo.processInfo.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        return hostName.isEmpty ? "Mac" : hostName
    }
}
