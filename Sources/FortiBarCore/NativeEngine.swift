import Foundation

/// Talks to the privileged helper over its Unix socket. One request per
/// connection, one JSON line each way.
public struct HelperClient: Sendable {
    public init() {}

    public func send(_ request: HelperRequest, timeout: TimeInterval = 10) throws -> HelperResponse {
        let fd: Int32
        do { fd = try UnixSocket.connect(path: HelperProtocol.socketPath) } catch {
            throw VPNError(message: "The FortiBar helper is not installed or not running.")
        }
        defer { close(fd) }
        UnixSocket.setTimeout(fd, timeout)
        let payload = try JSONEncoder().encode(request) + [10]
        guard UnixSocket.writeAll(fd, Array(payload)) else {
            throw VPNError(message: "Failed to send the command to the helper.")
        }
        guard let line = UnixSocket.readLine(fd) else {
            throw VPNError(message: "The helper did not respond.")
        }
        return try JSONDecoder().decode(HelperResponse.self, from: Data(line))
    }

    /// Nil when the helper is not reachable.
    public func ping() -> HelperResponse? {
        try? send(HelperRequest(cmd: .ping), timeout: 3)
    }
}

public enum HelperStatus: Equatable, Sendable {
    case notInstalled
    case outdated
    case missingStrongSwan
    /// The helper refused this app: it serves only the FortiBar build it was
    /// installed from (a new ad-hoc build needs Update helper).
    case rejected
    /// Homebrew has a different strongSwan than the helper's engine copy.
    /// Connecting still works; updating the helper picks up the new version.
    case staleEngine
    case ready

    /// The helper can connect.
    public var isUsable: Bool { self == .ready || self == .staleEngine }

    public var message: String? {
        switch self {
        case .notInstalled: return "The helper is not installed. Open Settings → System → Install helper (one time only)."
        case .outdated: return "The helper needs an update. Open Settings → System → Update helper."
        case .missingStrongSwan: return "The VPN engine is not set up. Run brew install strongswan, then Settings → System → Update helper."
        case .rejected: return "This FortiBar build is not the one the helper was installed for. Settings → System → Update helper."
        case .staleEngine: return "strongSwan was updated by Homebrew. Settings → System → Update helper to use the new version."
        case .ready: return nil
        }
    }
}

/// FortiGate IKEv1 engine. All privileged work (charon, kernel SAs, routes)
/// happens in the helper, so connecting needs no sudo/Touch ID: only the
/// FortiToken code.
public final class NativeEngine: @unchecked Sendable {
    private let client = HelperClient()

    public init() {}

    public func helperStatus() -> HelperStatus {
        guard let pong = client.ping() else { return .notInstalled }
        if !pong.ok { return .rejected }
        if pong.version != HelperProtocol.version { return .outdated }
        if pong.charonFound != true { return .missingStrongSwan }
        if let installed = HelperProtocol.homebrewStrongSwanVersion(), let engine = pong.engineVersion,
           installed != engine {
            return .staleEngine
        }
        return .ready
    }

    public func status() throws -> VPNStatus {
        status(from: try client.send(HelperRequest(cmd: .status)))
    }

    public func up(profile: NativeProfile, secrets: VPNSecrets) throws -> VPNStatus {
        let params = ConnectParams(profile: profile, secrets: secrets)
        let response = try client.send(HelperRequest(cmd: .connect, connect: params), timeout: 90)
        guard response.ok else {
            throw VPNError(message: response.error ?? "Connection failed.")
        }
        return status(from: response)
    }

    public func down() throws -> VPNStatus {
        status(from: try client.send(HelperRequest(cmd: .disconnect), timeout: 40))
    }

    private func status(from response: HelperResponse) -> VPNStatus {
        VPNStatus(state: VPNStatus.State(rawValue: response.state) ?? .unknown, address: response.vip)
    }
}
