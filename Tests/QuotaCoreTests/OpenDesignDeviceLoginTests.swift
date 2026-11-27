import Foundation
import XCTest
@testable import QuotaCore

final class OpenDesignDeviceLoginTests: XCTestCase {
    private actor PollState {
        private var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }

    func testBrowserApprovalConnectsWithoutAnExistingSessionFile() async throws {
        let polls = PollState()
        let service = OpenDesignDeviceLogin { method, url, headers, body, _ in
            XCTAssertEqual(method, "POST")
            XCTAssertEqual(url.host, "amr-api.open-design.ai")
            XCTAssertNil(headers["Authorization"])
            let payload = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(body))
            switch url.path {
            case "/api/v1/cli/device-authorizations":
                XCTAssertEqual(payload["host"], "QuotaBar")
                XCTAssertEqual(payload["profile"], "prod")
                return HTTPResponse(status: 201, data: Self.startResponse())
            case "/api/v1/cli/device-authorizations/fixture-device/token":
                XCTAssertEqual(payload, ["deviceSecret": "fixture-secret"])
                let reply: String
                if await polls.next() == 1 {
                    reply = #"{"status":"pending","controlKey":null}"#
                } else {
                    reply = #"{"status":"approved","controlKey":"vela_ctrl_fixture","runtimeKey":"inference-fixture"}"#
                }
                return HTTPResponse(status: 200, data: Data(reply.utf8))
            default:
                throw ProviderError.badResponse
            }
        }

        let approval = try await service.start()
        XCTAssertEqual(approval.approvalURL.absoluteString,
                       "https://open-design.ai/cloud/cli/activate?deviceId=fixture-device&userCode=ABC123")
        let pending = try await service.poll(approval)
        XCTAssertEqual(pending, .pending)
        let key = try await service.waitForApproval(approval)
        XCTAssertEqual(key, "vela_ctrl_fixture")

        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-opendesign-\(UUID().uuidString)")
        let config = ConfigStore(fileURL: missing, credentials: MemoryCredentialStorage())
        let provider = OpenDesignProvider(sessionFile: missing) { method, url, headers, _, _ in
            XCTAssertEqual(method, "GET")
            XCTAssertEqual(headers["Authorization"], "Bearer vela_ctrl_fixture")
            if url.path.hasSuffix("/current") {
                return HTTPResponse(status: 200, data: Data(#"{"workspaceId":"fixture-workspace"}"#.utf8))
            }
            let data = """
                {"codingPlan":{"eligible":true,"windows":[
                  {"durationSeconds":18000,"usedCredits":"12","limitCredits":"60","resetsAt":"2030-01-01T12:00:00Z"},
                  {"durationSeconds":604800,"usedCredits":"20","limitCredits":"50","resetsAt":"2030-01-05T12:00:00Z"}
                ]}}
                """
            return HTTPResponse(status: 200, data: Data(data.utf8))
        }
        XCTAssertFalse(provider.isConfigured(config: config))
        XCTAssertTrue(config.setCredential(key, for: .opendesign))
        XCTAssertTrue(provider.isConfigured(config: config))
        let reading = try await provider.fetch(config: config)
        XCTAssertEqual(reading.windows.map(\.usedPercent), [20, 40])
    }

    func testRejectsApprovalURLOnOtherOrigin() async {
        let service = OpenDesignDeviceLogin { _, _, _, _, _ in
            HTTPResponse(status: 201, data: Self.startResponse(origin: "https://local.example"))
        }
        do {
            _ = try await service.start()
            XCTFail("Expected the non-OpenDesign approval page to be rejected")
        } catch ProviderError.badResponse {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private static func startResponse(origin: String = "https://open-design.ai") -> Data {
        let expiry = ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))
        return Data("""
            {"activationUrl":"\(origin)/cloud/cli/activate",
             "deviceId":"fixture-device","deviceSecret":"fixture-secret","userCode":"ABC123",
             "expiresAt":"\(expiry)","pollIntervalSeconds":1}
            """.utf8)
    }
}
