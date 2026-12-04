import Foundation
import Testing
import Lattice
@testable import LatticeMCP

@Model final class V2McpRecord {
    var title: String = ""
    var secret: String = ""

    init(title: String = "", secret: String = "") {
        self.title = title
        self.secret = secret
    }
}

@Suite("LatticeMCP Sync v2 & Header Ring Diagnostics")
final class LatticeMCPV2Tests: BaseTest {

    private func decodeJSON(_ result: ProviderResult) throws -> [String: Any] {
        try #require(!result.isError, "Unexpected MCP error: \(result.json)")
        return try #require(JSONSerialization.jsonObject(with: Data(result.json.utf8)) as? [String: Any])
    }

    @Test func statusReportsBoundedHeaderRingAndSyncV2ScopesUnscoped() async throws {
        let url = testTemporaryDirectory.appending(path: "mcp_v2_ring_\(UUID().uuidString).sqlite")
        defer { try? Lattice.delete(for: .init(fileURL: url)) }

        let lattice = try Lattice(
            V2McpRecord.self,
            configuration: .init(fileURL: url, localHistory: .boundedHeaderRing(maxRows: 32))
        )
        try lattice.scoped("room:alpha").add(V2McpRecord(title: "A1", secret: "top-secret"))
        try lattice.scoped("room:beta").add(V2McpRecord(title: "B1", secret: "other-secret"))
        lattice.touchScope("room:alpha")
        try lattice.setScopePinned("room:alpha", pinned: true)
        lattice.touchScope("room:beta")
        try lattice.unsubscribe(scope: "room:beta")
        lattice.checkpoint()
        lattice.close()

        let provider = try await LatticeDataProvider(fileURL: url)

        // 1. lattice_status reports localHistoryMode + headerRingMaxRows + syncV2 scopes
        let status = try decodeJSON(await provider.handle(tool: "lattice_status", argumentsJSON: "{}"))
        let audit = try #require(status["audit"] as? [String: Any])
        #expect(audit["localHistoryMode"] as? String == "bounded_header_ring")
        #expect(audit["headerRingMaxRows"] as? Int == 32)
        #expect(audit["valuesRetained"] as? Bool == false)

        let syncV2 = try #require(status["syncV2"] as? [String: Any])
        #expect(syncV2["supported"] as? Bool == true)
        #expect(syncV2["countsAvailable"] as? Bool == true)
        #expect((syncV2["scopeCount"] as? Int ?? 0) >= 2)
        #expect(syncV2["outboxPendingCount"] as? Int == 0)
        let scopes = try #require(syncV2["scopes"] as? [[String: Any]])
        let alpha = try #require(scopes.first { $0["scopeKey"] as? String == "room:alpha" })
        #expect(alpha["pinned"] as? Bool == true)
        #expect(alpha["state"] as? String == "subscribing")
        let beta = try #require(scopes.first { $0["scopeKey"] as? String == "room:beta" })
        #expect(beta["state"] as? String == "unsubscribed")

        // 2. lattice_changes reports valuesUnavailable under bounded_header_ring
        let changes = try decodeJSON(await provider.handle(
            tool: "lattice_changes",
            argumentsJSON: #"{"start":"retained","includeValues":true}"#
        ))
        #expect(changes["localHistoryMode"] as? String == "bounded_header_ring")
        #expect(changes["valuesRetained"] as? Bool == false)
        let events = try #require(changes["events"] as? [[String: Any]])
        #expect(!events.isEmpty)
        #expect(events.allSatisfy { $0["valuesUnavailable"] as? Bool == true })
        #expect(events.allSatisfy { $0["valuesUnavailableReason"] as? String == "bounded_header_ring" })

        // 3. Unscoped lattice_query allows filtering by scopeKey
        let q = try decodeJSON(await provider.handle(
            tool: "lattice_query",
            argumentsJSON: #"{"model":"V2McpRecord","where":{"scopeKey":"room:alpha"}}"#
        ))
        #expect(q["count"] as? Int == 1)
        let results = try #require(q["results"] as? [[String: Any]])
        #expect(results.first?["title"] as? String == "A1")
    }

    @Test func statusDetectsLocalHistoryNoneAndFullAuditLog() async throws {
        let noneURL = testTemporaryDirectory.appending(path: "mcp_v2_none_\(UUID().uuidString).sqlite")
        let fullURL = testTemporaryDirectory.appending(path: "mcp_v2_full_\(UUID().uuidString).sqlite")
        defer {
            try? Lattice.delete(for: .init(fileURL: noneURL))
            try? Lattice.delete(for: .init(fileURL: fullURL))
        }

        let noneDB = try Lattice(V2McpRecord.self, configuration: .init(fileURL: noneURL, localHistory: .none))
        try noneDB.add(V2McpRecord(title: "NoneRow", secret: "s"))
        noneDB.checkpoint()
        noneDB.close()

        let fullDB = try Lattice(V2McpRecord.self, configuration: .init(fileURL: fullURL, localHistory: .fullAuditLog))
        try fullDB.add(V2McpRecord(title: "FullRow", secret: "s"))
        fullDB.checkpoint()
        fullDB.close()

        let noneProvider = try await LatticeDataProvider(fileURL: noneURL)
        let noneStatus = try decodeJSON(await noneProvider.handle(tool: "lattice_status", argumentsJSON: "{}"))
        let noneAudit = try #require(noneStatus["audit"] as? [String: Any])
        #expect(noneAudit["localHistoryMode"] as? String == "none")
        #expect(noneAudit["valuesRetained"] as? Bool == false)

        let fullProvider = try await LatticeDataProvider(fileURL: fullURL)
        let fullStatus = try decodeJSON(await fullProvider.handle(tool: "lattice_status", argumentsJSON: "{}"))
        let fullAudit = try #require(fullStatus["audit"] as? [String: Any])
        #expect(fullAudit["localHistoryMode"] as? String == "full_audit_log")
        #expect(fullAudit["valuesRetained"] as? Bool == true)
    }

    @Test func readPolicyHidesSyncV2ScopesAndBlocksScopeKeyOracle() async throws {
        let url = testTemporaryDirectory.appending(path: "mcp_v2_policy_\(UUID().uuidString).sqlite")
        defer { try? Lattice.delete(for: .init(fileURL: url)) }

        let lattice = try Lattice(V2McpRecord.self, configuration: .init(fileURL: url))
        try lattice.scoped("room:secret-tenant").add(V2McpRecord(title: "SecretRow", secret: "classified"))
        try lattice.scoped("room:allowed").add(V2McpRecord(title: "AllowedRow", secret: "hidden"))
        lattice.touchScope("room:secret-tenant")
        lattice.touchScope("room:allowed")
        lattice.checkpoint()
        lattice.close()

        let policy = LatticeReadPolicy(
            permittedFields: ["V2McpRecord": ["title"]],
            requiredRowValues: ["V2McpRecord": ["scopeKey": "room:allowed"]]
        )
        let provider = try await LatticeDataProvider(fileURL: url, readPolicy: policy)

        // Status must NOT leak scope keys or global counts under readPolicy
        let statusResult = await provider.handle(tool: "lattice_status", argumentsJSON: "{}")
        #expect(!statusResult.isError)
        #expect(!statusResult.json.contains("room:secret-tenant"))
        #expect(!statusResult.json.contains("room:allowed"))
        let status = try decodeJSON(statusResult)
        let syncV2 = try #require(status["syncV2"] as? [String: Any])
        #expect(syncV2["supported"] as? Bool == true)
        #expect(syncV2["countsAvailable"] as? Bool == false)
        #expect(syncV2["scopes"] is NSNull)
        #expect(syncV2["scopeCount"] is NSNull)

        // Row-scoped readPolicy on scopeKey returns ONLY room:allowed rows
        let q = try decodeJSON(await provider.handle(tool: "lattice_query", argumentsJSON: #"{"model":"V2McpRecord"}"#))
        let rows = try #require(q["results"] as? [[String: Any]])
        #expect(rows.count == 1)
        #expect(rows.first?["title"] as? String == "AllowedRow")
        #expect(!rows.description.contains("SecretRow"))

        // Querying `scopeKey` directly when not permitted in readPolicy must be refused
        let oracle = await provider.handle(
            tool: "lattice_query",
            argumentsJSON: #"{"model":"V2McpRecord","where":{"scopeKey":"room:secret-tenant"}}"#
        )
        #expect(oracle.isError)
        #expect(oracle.json.contains("unknown_property"))
    }
}
