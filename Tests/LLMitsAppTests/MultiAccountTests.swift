import Foundation
import LLMitsCore
import XCTest
@testable import LLMitsApp

@MainActor
final class MultiAccountTests: XCTestCase {
    func testMenuBarShowsPinnedClaudeAccountAndFallsBackWhenItDisconnects() async throws {
        let store = InMemoryCredentialStore()
        await store.save(OAuthCredential(accessToken: "personal"), for: "claude")
        await store.save(OAuthCredential(accessToken: "work"), for: "claude-work")
        let model = makeModel(
            connections: [
                ProviderConnection(provider: .claude, isConnected: true),
                ProviderConnection(provider: .claude, accountID: "claude-work", isConnected: true),
            ],
            store: store,
            transport: UsageTransport(utilizationByToken: ["personal": 10, "work": 80])
        )

        await model.refresh()
        XCTAssertEqual(model.connectedSnapshots.map(\.accountID), ["claude", "claude-work"])
        XCTAssertEqual(model.statusItems.first?.percentage, 10)
        XCTAssertTrue(model.isShownInMenuBar(account: "claude"))

        model.setMenuBarAccount("claude-work", enabled: true)
        XCTAssertEqual(model.statusItems.first?.percentage, 80)
        XCTAssertTrue(model.isShownInMenuBar(account: "claude-work"))
        XCTAssertFalse(model.isShownInMenuBar(account: "claude"))
        XCTAssertEqual(model.statusItems.count, 1, "Each provider takes one menu bar slot")

        model.disconnect(.claude, accountID: "claude-work")
        try await waitUntil { model.accounts(for: .claude).count == 1 }
        XCTAssertEqual(model.statusItems.first?.percentage, 10)
        XCTAssertNil(model.preferences.menuBarAccounts["claude"])
    }

    func testSwitchingAccountsIsAllowedWhenAllSlotsAreFull() {
        let model = makeModel(connections: [
            ProviderConnection(provider: .claude, isConnected: true),
            ProviderConnection(provider: .claude, accountID: "claude-work", isConnected: true),
            ProviderConnection(provider: .codex, isConnected: true),
            ProviderConnection(provider: .antigravity, source: .cli, isConnected: true),
        ])
        model.preferences.menuBarProviders = [.claude, .codex, .antigravity]

        XCTAssertTrue(model.canToggleMenuBar(account: "claude-work"))
        model.setMenuBarAccount("claude-work", enabled: true)
        XCTAssertEqual(model.menuBarAccount(for: .claude), "claude-work")
        XCTAssertEqual(model.preferences.menuBarProviders, [.claude, .codex, .antigravity])
    }

    func testUnpinningShownAccountHidesProvider() {
        let model = makeModel(connections: [
            ProviderConnection(provider: .claude, isConnected: true),
            ProviderConnection(provider: .claude, accountID: "claude-work", isConnected: true),
            ProviderConnection(provider: .codex, isConnected: true),
        ])
        model.preferences.menuBarProviders = [.claude, .codex]
        model.setMenuBarAccount("claude-work", enabled: true)

        model.setMenuBarAccount("claude", enabled: false)
        XCTAssertTrue(model.isShownInMenuBar(.claude), "Unpinning a hidden account changes nothing")

        model.setMenuBarAccount("claude-work", enabled: false)
        XCTAssertFalse(model.isShownInMenuBar(.claude))
        XCTAssertEqual(model.preferences.menuBarProviders, [.codex])
    }

    func testLoadingDropsDisconnectedPlaceholderWhenProviderHasConnectedAccount() {
        let model = makeModel(connections: [
            ProviderConnection(provider: .claude, isConnected: false),
            ProviderConnection(provider: .claude, accountID: "claude-work", isConnected: true),
        ])
        XCTAssertEqual(model.accounts(for: .claude).map(\.accountID), ["claude-work"])
        XCTAssertEqual(model.accounts(for: .codex).map(\.accountID), ["codex"])
        XCTAssertTrue(model.canAddAccount(.claude))
        XCTAssertFalse(model.canAddAccount(.codex), "A provider needs a connected account first")
    }

    func testCodexSupportsSeveralAccountsButAntigravityStaysSingle() {
        let model = makeModel(connections: [
            ProviderConnection(provider: .codex, isConnected: true),
            ProviderConnection(provider: .codex, accountID: "codex-team", isConnected: true),
            ProviderConnection(provider: .antigravity, source: .cli, isConnected: true),
            ProviderConnection(provider: .antigravity, accountID: "antigravity-2", source: .cli, isConnected: true),
        ])
        XCTAssertEqual(model.accounts(for: .codex).map(\.accountID), ["codex", "codex-team"])
        XCTAssertTrue(model.canAddAccount(.codex))
        XCTAssertEqual(model.accounts(for: .antigravity).map(\.accountID), ["antigravity"])
        XCTAssertFalse(model.canAddAccount(.antigravity))

        model.setMenuBarAccount("codex-team", enabled: true)
        XCTAssertEqual(model.menuBarAccount(for: .codex), "codex-team")
    }

    func testAccountLabelsPreferEmailThenPosition() async {
        let store = InMemoryCredentialStore()
        await store.save(OAuthCredential(accessToken: "personal"), for: "claude")
        await store.save(OAuthCredential(accessToken: "work"), for: "claude-work")
        let model = makeModel(
            connections: [
                ProviderConnection(provider: .claude, isConnected: true),
                ProviderConnection(provider: .claude, accountID: "claude-work", isConnected: true),
            ],
            store: store,
            transport: UsageTransport(utilizationByToken: ["personal": 10, "work": 20], emailByToken: ["personal": "me@example.com"])
        )

        await model.refresh()
        XCTAssertEqual(model.accountLabel("claude"), "me@example.com")
        XCTAssertEqual(model.accountLabel("claude-work"), "Account 2")
    }

    func testAdditionalAccountWithMissingCredentialIsRemovedNotLeftDisconnected() async {
        let store = InMemoryCredentialStore()
        await store.save(OAuthCredential(accessToken: "personal"), for: "claude")
        let model = makeModel(
            connections: [
                ProviderConnection(provider: .claude, isConnected: true),
                ProviderConnection(provider: .claude, accountID: "claude-work", isConnected: true),
            ],
            store: store
        )

        await model.refresh()
        XCTAssertEqual(model.accounts(for: .claude).map(\.accountID), ["claude"])
        XCTAssertEqual(model.connectedSnapshots.map(\.accountID), ["claude"])
    }

    private func makeModel(
        connections: [ProviderConnection],
        store: InMemoryCredentialStore = InMemoryCredentialStore(),
        transport: UsageTransport = UsageTransport(utilizationByToken: [:])
    ) -> AppModel {
        let suite = "LLMitsMultiAccountTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try? JSONEncoder().encode(connections), forKey: "connections")
        return AppModel(defaults: defaults, snapshotStore: InMemorySnapshotStore(), credentialStore: store, transport: transport)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition())
    }
}

/// Answers Claude usage and profile requests per bearer token, so each account reports its own quota.
private struct UsageTransport: HTTPTransporting {
    var utilizationByToken: [String: Int]
    var emailByToken: [String: String] = [:]

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let token = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
        if request.url == ProviderEndpoints.Claude.profile {
            let email = emailByToken[token].map { #","account":{"email":"\#($0)"}"# } ?? ""
            return HTTPResponse(data: Data(#"{"organization":{"organization_type":"claude_max"}\#(email)}"#.utf8), statusCode: 200)
        }
        let utilization = utilizationByToken[token] ?? 0
        return HTTPResponse(data: Data(#"{"five_hour":{"utilization":\#(utilization)}}"#.utf8), statusCode: 200)
    }
}
