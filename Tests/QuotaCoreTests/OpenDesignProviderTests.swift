import Foundation
import XCTest
@testable import QuotaCore

final class OpenDesignProviderTests: XCTestCase {
    private static let preflight = """
        {
          "workspaceId": "workspace-active",
          "codingPlan": {
            "workspaceId": "workspace-active",
            "eligible": true,
            "tier": "go",
            "windows": [
              {"durationSeconds": 604800, "usedCredits": 750, "limitCredits": 1000,
               "resetsAt": "2030-01-14T12:00:00Z"},
              {"durationSeconds": 18000, "usedCredits": "12.50", "limitCredits": "50",
               "resetsAt": "2030-01-07T17:00:00.000Z"}
            ]
          }
        }
        """

    func testPreflightMapsBothQuotaWindowsAndResetTimes() throws {
        let snapshot = try OpenDesignProvider.parse(Data(Self.preflight.utf8))

        XCTAssertEqual(snapshot.planName, "Go")
        XCTAssertEqual(snapshot.windows.map(\.id), ["18000", "604800"])
        XCTAssertEqual(snapshot.windows.map(\.shortLabel), ["5h", "7d"])
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [25, 75])
        XCTAssertEqual(snapshot.windows.map(\.resetsAt), [
            Dates.parseISO("2030-01-07T17:00:00Z"),
            Dates.parseISO("2030-01-14T12:00:00Z"),
        ])
    }

    func testNoEligiblePlanDoesNotProduceZeroQuota() {
        let data = Data(#"{"codingPlan":{"eligible":false,"windows":[]}}"#.utf8)
        XCTAssertThrowsError(try OpenDesignProvider.parse(data)) {
            guard case ProviderError.noPlan = $0 else { return XCTFail("Expected no plan") }
        }
    }

    func testMismatchedWorkspaceIsRejected() {
        XCTAssertThrowsError(try OpenDesignProvider.parse(
            Data(Self.preflight.utf8), workspaceID: "workspace-other"))
    }

    func testValidZeroUsageWithNoActiveReset() throws {
        let data = Data("""
            {"codingPlan":{"eligible":true,"windows":[
              {"durationSeconds":18000,"usedCredits":"0","limitCredits":"100",
               "resetsAt":null}
            ]}}
            """.utf8)
        let window = try XCTUnwrap(OpenDesignProvider.parse(data).windows.first)
        XCTAssertEqual(window.usedPercent, 0)
        XCTAssertNil(window.resetsAt)
    }

    func testInvalidLimitDoesNotProduceZeroQuota() {
        let data = Data("""
            {"codingPlan":{"eligible":true,"windows":[
              {"durationSeconds":18000,"usedCredits":"0","limitCredits":"0"}
            ]}}
            """.utf8)
        XCTAssertThrowsError(try OpenDesignProvider.parse(data))
    }

    func testFetchUsesSavedSignInAndActiveWorkspace() async throws {
        let file = try makeSessionFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let config = ConfigStore(fileURL: file.appendingPathExtension("quotabar"),
                                 credentials: MemoryCredentialStorage())
        let provider = OpenDesignProvider(sessionFile: file) { method, url, headers, body, _ in
            XCTAssertEqual(method, "GET")
            XCTAssertEqual(url.host, "amr-api.open-design.ai")
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(headers["Authorization"], "Bearer vela_ctrl_fixture")
            XCTAssertNil(body)
            switch url.path {
            case "/api/v1/workspaces/current":
                XCTAssertNil(headers["X-Vela-Workspace-Id"])
                let data = Data("""
                    {"workspaceId":"workspace-other","activeWorkspaceId":"workspace-active"}
                    """.utf8)
                return HTTPResponse(status: 200, data: data)
            case "/api/v1/workspaces/workspace-active/billing/preflight":
                XCTAssertEqual(headers["X-Vela-Workspace-Id"], "workspace-active")
                return HTTPResponse(status: 200, data: Data(Self.preflight.utf8))
            default:
                XCTFail("Unexpected OpenDesign request")
                throw ProviderError.badResponse
            }
        }

        XCTAssertTrue(provider.isConfigured(config: config))
        let snapshot = try await provider.fetch(config: config)
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [25, 75])
    }

    func testSignInForOtherOriginIsNotSent() throws {
        let file = try makeSessionFile(apiURL: "https://local.example")
        defer { try? FileManager.default.removeItem(at: file) }
        let config = ConfigStore(fileURL: file.appendingPathExtension("quotabar"),
                                 credentials: MemoryCredentialStorage())
        let provider = OpenDesignProvider(sessionFile: file) { _, _, _, _, _ in
            XCTFail("A key for another origin must not be used")
            throw ProviderError.badResponse
        }
        XCTAssertFalse(provider.isConfigured(config: config))
    }

    private func makeSessionFile(apiURL: String = "https://amr-api.open-design.ai") throws -> URL {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("opendesign-fixture-\(UUID().uuidString).json")
        let config = ["profiles": ["prod": ["apiUrl": apiURL, "controlKey": "vela_ctrl_fixture"]]]
        try JSONSerialization.data(withJSONObject: config).write(to: file)
        return file
    }
}
