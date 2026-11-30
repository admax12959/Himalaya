public import Foundation

public enum EntitlementsMergerError: Error, Sendable, Equatable {
    case invalidPropertyList
    case serializationFailed
}

/// Pure plist entitlements merger ensuring hardened runtime copies allow DYLD interposition
/// without losing any of the source app's existing entitlements.
public enum EntitlementsMerger {
    public static let requiredEntitlementKeys: [String] = [
        "com.apple.security.cs.allow-dyld-environment-variables",
        "com.apple.security.cs.disable-library-validation"
    ]

    public static func merge(existingPlistData: Data?) throws -> Data {
        var dict: [String: Any] = [:]
        if let existingPlistData, !existingPlistData.isEmpty {
            let decoded = try PropertyListSerialization.propertyList(
                from: existingPlistData,
                options: [],
                format: nil
            )
            guard let existingDict = decoded as? [String: Any] else {
                throw EntitlementsMergerError.invalidPropertyList
            }
            dict = existingDict
        }

        // Remove restrictive keys that conflict with ad-hoc isolated re-signing
        dict.removeValue(forKey: "com.apple.application-identifier")
        dict.removeValue(forKey: "com.apple.developer.team-identifier")
        dict.removeValue(forKey: "keychain-access-groups")

        for key in requiredEntitlementKeys {
            dict[key] = true
        }

        return try PropertyListSerialization.data(
            fromPropertyList: dict,
            format: .xml,
            options: 0
        )
    }

    public static func extractKeys(from plistData: Data) throws -> [String: Bool] {
        let decoded = try PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        )
        guard let dict = decoded as? [String: Any] else {
            throw EntitlementsMergerError.invalidPropertyList
        }
        var out: [String: Bool] = [:]
        for (k, v) in dict {
            if let b = v as? Bool {
                out[k] = b
            }
        }
        return out
    }
}
