import Foundation

public struct OpenDesignProvider: QuotaProvider {
    public let id = ProviderID.opendesign

    static let origin = URL(string: "https://amr-api.open-design.ai")!
    static let liveTransport: HTTPSend = { method, url, headers, body, timeout in
        try await HTTP.send(
            method, url, headers: headers, body: body, timeout: timeout,
            followRedirects: false, logPath: false)
    }
    private let sessionFile: URL
    private let send: HTTPSend

    public init() {
        self.init(
            sessionFile: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".amr/config.json"),
            send: Self.liveTransport)
    }

    init(sessionFile: URL, send: @escaping HTTPSend) {
        self.sessionFile = sessionFile
        self.send = send
    }

    public func isConfigured(config: ConfigStore) -> Bool {
        controlKey(config: config) != nil
    }

    public func sourceInfo(config: ConfigStore) -> ProviderSourceInfo? {
        if config.credential(for: id).map(Self.isControlKey) == true {
            return ProviderSourceInfo(summary: L10n.t(
                "OpenDesign sign-in saved in Keychain", "保存在钥匙串中的 OpenDesign 登录"))
        }
        if localControlKey() != nil {
            return ProviderSourceInfo(summary: L10n.t(
                "Existing OpenDesign sign-in on this Mac", "此 Mac 上已有的 OpenDesign 登录"))
        }
        return nil
    }

    public func fetch(config: ConfigStore) async throws -> UsageSnapshot {
        guard let key = controlKey(config: config) else {
            throw ProviderError.notConfigured(hint: id.setupHint)
        }
        var headers = [
            "Accept": "application/json",
            "Authorization": "Bearer \(key)",
            "User-Agent": "QuotaBar",
        ]
        let workspaces = Self.origin.appendingPathComponent("api/v1/workspaces")
        let current = try await get(workspaces.appendingPathComponent("current"), headers: headers)
        let workspace = try current.json(Workspace.self)
        guard let workspaceID = workspace.activeWorkspaceId ?? workspace.workspaceId,
              Self.isIdentifier(workspaceID)
        else { throw ProviderError.badResponse }

        headers["X-Vela-Workspace-Id"] = workspaceID
        let endpoint = workspaces.appendingPathComponent(workspaceID)
            .appendingPathComponent("billing/preflight")
        let reply = try await get(endpoint, headers: headers)
        return try Self.parse(reply.data, workspaceID: workspaceID)
    }

    private func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse {
        let reply = try await send("GET", url, headers, nil, 20)
        if reply.status == 401 {
            throw ProviderError.sessionExpired(L10n.t(
                "The OpenDesign sign-in expired. Sign in to OpenDesign Cloud again.",
                "OpenDesign 登录已过期。请重新登录 OpenDesign Cloud。"))
        }
        // A 403 can also mean that workspace access was denied.
        if reply.status == 403 { throw ProviderError.http(403) }
        return try reply.requireOK()
    }

    private func controlKey(config: ConfigStore) -> String? {
        if let key = config.credential(for: id), Self.isControlKey(key) { return key }
        return localControlKey()
    }

    private func localControlKey() -> String? {
        guard let data = try? Data(contentsOf: sessionFile),
              let config = try? JSONDecoder().decode(SessionFile.self, from: data),
              let profile = config.profiles["prod"],
              profile.apiUrl == Self.origin.absoluteString
                || profile.apiUrl == Self.origin.absoluteString + "/",
              let key = profile.controlKey,
              Self.isControlKey(key)
        else { return nil }
        return key
    }

    static func isControlKey(_ value: String) -> Bool {
        let prefix = "vela_ctrl_"
        return value.hasPrefix(prefix) && value.count <= 4096
            && isIdentifier(String(value.dropFirst(prefix.count)))
    }

    static func isIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95
        }
    }

    public static func parse(_ data: Data, workspaceID: String? = nil) throws -> UsageSnapshot {
        guard let preflight = try? JSONDecoder().decode(Preflight.self, from: data)
        else { throw ProviderError.badResponse }

        if let workspaceID {
            for reported in [preflight.workspaceId, preflight.codingPlan?.workspaceId].compactMap({ $0 }) {
                guard reported == workspaceID else { throw ProviderError.badResponse }
            }
        }
        guard let plan = preflight.codingPlan, plan.eligible else {
            throw ProviderError.noPlan(L10n.t(
                "This OpenDesign workspace has no active Coding Plan.",
                "此 OpenDesign 工作区没有有效的 Coding Plan。"))
        }

        let windows = try (plan.windows ?? []).sorted {
            $0.durationSeconds < $1.durationSeconds
        }.map { window -> UsageWindow in
            let duration = window.durationSeconds
            let percent = window.usedCredits.value / window.limitCredits.value * 100
            let reset = Dates.parseISO(window.resetsAt)
            guard duration > 0, window.limitCredits.value.isFinite,
                  window.limitCredits.value > 0, percent.isFinite, percent >= 0,
                  window.resetsAt == nil || reset != nil
            else { throw ProviderError.badResponse }

            var result = UsageWindow(
                title: WindowTitle.forSeconds(duration), usedPercent: percent,
                resetsAt: reset, windowSeconds: duration)
            result.id = String(duration)
            return result
        }
        guard !windows.isEmpty else {
            throw ProviderError.usageUnavailable(L10n.t(
                "OpenDesign returned no quota windows for this workspace.",
                "OpenDesign 未返回此工作区的额度窗口。"))
        }
        return UsageSnapshot(planName: plan.tier.flatMap { $0.isEmpty ? nil : $0.capitalized },
                             windows: windows)
    }

    private struct SessionFile: Decodable {
        struct Profile: Decodable {
            let apiUrl: String?
            let controlKey: String?
        }
        let profiles: [String: Profile]
    }

    private struct Workspace: Decodable {
        let activeWorkspaceId: String?
        let workspaceId: String?
    }

    private struct Preflight: Decodable {
        let workspaceId: String?
        let codingPlan: Plan?
    }

    private struct Plan: Decodable {
        let workspaceId: String?
        let eligible: Bool
        let tier: String?
        let windows: [Window]?
    }

    private struct Window: Decodable {
        let durationSeconds: Int
        let usedCredits: Credits
        let limitCredits: Credits
        let resetsAt: String?
    }

    private struct Credits: Decodable {
        let value: Double

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Double.self) {
                value = number
            } else if let number = Double(try container.decode(String.self)) {
                value = number
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid credits")
            }
        }
    }
}
