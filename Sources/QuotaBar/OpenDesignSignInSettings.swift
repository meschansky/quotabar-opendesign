import AppKit
import SwiftUI
import QuotaCore

struct OpenDesignSignInSettings: View {
    @ObservedObject var store: UsageStore
    @State private var loginTask: Task<Void, Never>?
    @State private var approvalURL: URL?
    @State private var userCode: String?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Design.space2) {
            HStack(spacing: Design.space2) {
                if loginTask == nil {
                    Button(L10n.t("Sign in to OpenDesign", "登录 OpenDesign"), action: signIn)
                        .glassAction(prominent: true)
                    if ConfigStore.shared.credential(for: .opendesign) != nil {
                        Button(L10n.t("Remove saved sign-in", "移除已保存的登录"), role: .destructive) {
                            store.setCredential("", for: .opendesign)
                            message = nil
                        }
                        .glassAction()
                    }
                } else {
                    ProgressView().controlSize(.mini)
                    if let approvalURL {
                        Button(L10n.t("Open approval page", "打开授权页面")) {
                            NSWorkspace.shared.open(approvalURL)
                        }
                        .glassAction()
                    }
                    Button(L10n.t("Cancel", "取消")) { loginTask?.cancel() }
                        .glassAction()
                }
            }
            if let userCode {
                Text(L10n.t("Approve the sign-in in your browser. Code: \(userCode)",
                           "请在浏览器中批准登录。设备码：\(userCode)"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let message {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { loginTask?.cancel() }
    }

    private func signIn() {
        guard loginTask == nil else { return }
        message = nil
        let service = OpenDesignDeviceLogin()
        loginTask = Task { @MainActor in
            defer {
                loginTask = nil
                approvalURL = nil
                userCode = nil
            }
            do {
                let authorization = try await service.start()
                try Task.checkCancellation()
                approvalURL = authorization.approvalURL
                userCode = authorization.userCode
                NSWorkspace.shared.open(authorization.approvalURL)
                let key = try await service.waitForApproval(authorization)
                try Task.checkCancellation()
                store.setCredential(key, for: .opendesign)
                if let error = store.credentialError {
                    message = error
                } else {
                    store.setEnabled(.opendesign, true)
                    message = L10n.t("Signed in to OpenDesign.", "已登录 OpenDesign。")
                }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
