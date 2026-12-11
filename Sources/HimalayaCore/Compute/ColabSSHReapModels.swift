public import Foundation

public struct RemoteSSHReapResult: Sendable, Equatable, Hashable {
    public enum Outcome: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
        case reaped
        case noZombieFound = "no_zombie_found"
        case fencedOut = "fenced_out"
        case unsupported
    }

    public let outcome: Outcome
    public let reapedPIDs: [Int]
    public let listenerAlive: Bool
    public let remoteOwner: RemoteOwnerLease?

    public init(
        outcome: Outcome,
        reapedPIDs: [Int] = [],
        listenerAlive: Bool = true,
        remoteOwner: RemoteOwnerLease? = nil
    ) {
        self.outcome = outcome
        self.reapedPIDs = reapedPIDs
        self.listenerAlive = listenerAlive
        self.remoteOwner = remoteOwner
    }

    public static func parse(fromJSONData data: Data) -> RemoteSSHReapResult? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawOutcome = obj["outcome"] as? String,
              let outcome = Outcome(rawValue: rawOutcome)
        else { return nil }
        let pids: [Int] = (obj["reaped_pids"] as? [Any] ?? []).compactMap { val in
            if let i = val as? Int { return i }
            if let n = val as? NSNumber { return n.intValue }
            return nil
        }.filter { $0 > 1 }.sorted()
        let listenerAlive = (obj["listener_alive"] as? Bool) ?? false
        let remoteOwner = (obj["owner"] as? [String: Any]).flatMap { RemoteOwnerLease.parse(fromJSONObject: $0) }
        return RemoteSSHReapResult(
            outcome: outcome,
            reapedPIDs: pids,
            listenerAlive: listenerAlive,
            remoteOwner: remoteOwner
        )
    }

    public static func parse(stdout: String) -> RemoteSSHReapResult? {
        for line in stdout.components(separatedBy: .newlines).reversed() {
            guard let range = line.range(of: "HIMALAYA_SSH_REAP:"),
                  let data = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let parsed = parse(fromJSONData: data)
            else { continue }
            return parsed
        }
        return nil
    }
}

public extension ComputeBackendService {
    func reapStaleRemoteSSHSessions(
        accountID: String,
        sessionName: String,
        endpoint: String,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?
    ) async throws -> RemoteSSHReapResult {
        RemoteSSHReapResult(outcome: .unsupported)
    }
}
