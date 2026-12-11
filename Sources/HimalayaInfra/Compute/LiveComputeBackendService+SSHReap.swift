public import HimalayaCore

public extension LiveComputeBackendService {
    func reapStaleRemoteSSHSessions(
        accountID: String,
        sessionName: String,
        endpoint: String,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?
    ) async throws -> RemoteSSHReapResult {
        do {
            return try await cliRunner.reapStaleRemoteSSHSessions(
                accountID: accountID,
                sessionName: sessionName,
                endpoint: endpoint,
                device: device,
                expectedEpoch: expectedEpoch
            )
        } catch let err as ComputeBackendError {
            switch err {
            case .toolchainMissing, .socks5MissingPySocks, .keyringUnavailable:
                await invalidateToolchainCache()
            default:
                break
            }
            throw err
        }
    }
}
