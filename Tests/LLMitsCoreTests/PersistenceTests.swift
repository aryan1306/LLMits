import XCTest
@testable import LLMitsCore

final class PersistenceTests: XCTestCase {
    func testFileStoreRoundTripsLatestSnapshots() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileSnapshotStore(fileURL: directory.appendingPathComponent("snapshot.json"))
        let expected = [UsageSnapshot(
            provider: .codex,
            plan: "Plus",
            windows: [QuotaWindow(id: "weekly", label: "Weekly", utilization: 0.5, resetsAt: nil)],
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )]

        try await store.save(expected)
        let actual = try await store.load()
        XCTAssertEqual(actual, expected)
    }

    func testCachedSnapshotsKeepAccountIDButNotAccountIdentity() throws {
        let snapshot = UsageSnapshot(provider: .claude, accountID: "claude-2", accountLabel: "me@example.com", plan: "Max", windows: [], fetchedAt: .distantPast)
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("me@example.com"))
        let decoded = try JSONDecoder().decode(UsageSnapshot.self, from: data)
        XCTAssertEqual(decoded.accountID, "claude-2")
        XCTAssertNil(decoded.accountLabel)
    }

    func testSnapshotsAndConnectionsFromSingleAccountBuildsDecodeAsFirstAccount() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(
            UsageSnapshot.self,
            from: Data(#"{"provider":"claude","plan":"Max","windows":[],"fetchedAt":"2026-01-01T00:00:00Z"}"#.utf8)
        )
        XCTAssertEqual(snapshot.accountID, "claude")
        XCTAssertNil(snapshot.accountLabel)

        let connection = try JSONDecoder().decode(
            ProviderConnection.self,
            from: Data(#"{"provider":"codex","source":"llmits","isConnected":true}"#.utf8)
        )
        XCTAssertEqual(connection.accountID, "codex")
        XCTAssertTrue(connection.isConnected)
    }
}
