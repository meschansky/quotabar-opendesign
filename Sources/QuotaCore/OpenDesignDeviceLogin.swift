import Foundation

/// OpenDesign's browser-approved device authorization. Only the control key
/// is returned to the caller, which stores it in QuotaBar's keychain.
public struct OpenDesignDeviceLogin: Sendable {
    public struct Authorization: Sendable {
        public let approvalURL: URL
        public let userCode: String
        fileprivate let deviceID: String
        fileprivate let deviceSecret: String
        fileprivate let expiresAt: Date
        fileprivate let interval: TimeInterval
    }

    private static let endpoint = OpenDesignProvider.origin
        .appendingPathComponent("api/v1/cli/device-authorizations")
    private let send: HTTPSend

    public init() {
        self.init(send: OpenDesignProvider.liveTransport)
    }

    init(send: @escaping HTTPSend) {
        self.send = send
    }

    public func start() async throws -> Authorization {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let reply = try await post(Self.endpoint, payload: [
            "profile": "prod",
            "host": "QuotaBar",
            "cliVersion": version ?? "0.0.0",
        ]).requireOK().json(StartReply.self)

        let advertised = URLComponents(url: reply.activationUrl, resolvingAgainstBaseURL: false)
        guard advertised?.scheme == "https", advertised?.host == "open-design.ai",
              advertised?.path == "/cloud/cli/activate",
              OpenDesignProvider.isIdentifier(reply.deviceId), reply.deviceId.count <= 128,
              !reply.deviceSecret.isEmpty, reply.deviceSecret.count <= 256,
              reply.userCode.range(of: #"\A[A-Za-z0-9]{4,16}\z"#, options: .regularExpression) != nil,
              let expiresAt = Dates.parseISO(reply.expiresAt), expiresAt > Date()
        else { throw ProviderError.badResponse }

        var url = URLComponents()
        url.scheme = "https"
        url.host = "open-design.ai"
        url.path = "/cloud/cli/activate"
        url.queryItems = [
            URLQueryItem(name: "deviceId", value: reply.deviceId),
            URLQueryItem(name: "userCode", value: reply.userCode),
        ]
        guard let approvalURL = url.url else { throw ProviderError.badResponse }

        return Authorization(
            approvalURL: approvalURL, userCode: reply.userCode,
            deviceID: reply.deviceId, deviceSecret: reply.deviceSecret,
            expiresAt: min(expiresAt, Date().addingTimeInterval(15 * 60)),
            interval: max(1, reply.pollIntervalSeconds ?? 2))
    }

    public func waitForApproval(_ authorization: Authorization) async throws -> String {
        var interval = authorization.interval
        while true {
            try Task.checkCancellation()
            let remaining = authorization.expiresAt.timeIntervalSinceNow
            guard remaining > 0 else { throw Self.expired }
            try await Task.sleep(for: .seconds(min(interval, remaining)))
            guard authorization.expiresAt > Date() else { throw Self.expired }
            do {
                switch try await poll(authorization) {
                case let .approved(key): return key
                case .pending: break
                case .slowDown: interval = min(max(interval * 2, 5), 60)
                }
            } catch ProviderError.network {
                // A brief network interruption does not invalidate the device code.
                continue
            }
        }
    }

    enum PollResult: Equatable {
        case approved(String)
        case pending
        case slowDown
    }

    func poll(_ authorization: Authorization) async throws -> PollResult {
        let url = Self.endpoint.appendingPathComponent(authorization.deviceID)
            .appendingPathComponent("token")
        let response = try await post(url, payload: ["deviceSecret": authorization.deviceSecret])
        switch response.status {
        case 401, 404, 410: throw Self.expired
        case 429: return .slowDown
        case 500...599: return .pending
        default: break
        }
        let reply = try response.requireOK().json(TokenReply.self)
        if let key = reply.controlKey, OpenDesignProvider.isControlKey(key) {
            return .approved(key)
        }
        switch reply.status.lowercased() {
        case "pending", "authorization_pending": return .pending
        case "slow_down": return .slowDown
        case "expired": throw Self.expired
        case "denied", "rejected", "canceled", "cancelled":
            throw ProviderError.unavailable(L10n.t(
                "OpenDesign sign-in was declined or cancelled.", "OpenDesign 登录已被拒绝或取消。"))
        default: throw ProviderError.badResponse
        }
    }

    private func post(_ url: URL, payload: [String: String]) async throws -> HTTPResponse {
        let headers = [
            "Accept": "application/json",
            "Content-Type": "application/json",
            "User-Agent": "QuotaBar",
        ]
        return try await send("POST", url, headers, JSONEncoder().encode(payload), 15)
    }

    private static var expired: ProviderError {
        .sessionExpired(L10n.t(
            "The OpenDesign approval code expired. Start sign-in again.",
            "OpenDesign 授权码已过期。请重新登录。"))
    }

    private struct StartReply: Decodable {
        let activationUrl: URL
        let deviceId: String
        let deviceSecret: String
        let userCode: String
        let expiresAt: String
        let pollIntervalSeconds: TimeInterval?
    }

    private struct TokenReply: Decodable {
        let status: String
        let controlKey: String?
    }
}
