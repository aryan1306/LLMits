import AppKit
import Combine
import Foundation
import LLMitsCore

enum AuthorizationPhase: Equatable {
    case starting
    case claudeCallback(URL)
    case codexCode(String, URL)
    case antigravityCLI
    case exchanging
    case failed(String)
}

struct AuthorizationPresentation: Equatable {
    let provider: ProviderID
    /// The account being signed in; a new ID when adding another account.
    let accountID: String
    var phase: AuthorizationPhase
}

enum AccountError: LocalizedError, Equatable {
    case alreadyConnected(String)

    var errorDescription: String? {
        switch self {
        case let .alreadyConnected(label):
            "\(label) is already connected. Sign in to a different account in your browser, then try again."
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var snapshots: [UsageSnapshot] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var authorization: AuthorizationPresentation?
    @Published var preferences: AppPreferences {
        didSet {
            persistPreferences()
            onStatusChange?()
            if oldValue.pollingMinutes != preferences.pollingMinutes { schedulePolling() }
        }
    }
    @Published var connections: [ProviderConnection] {
        didSet { persistConnections() }
    }

    var onStatusChange: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    private let defaults: UserDefaults
    private let snapshotStore: any SnapshotPersisting
    private let credentialStore: any CredentialStoring
    private let antigravityProvider: any UsageProviding
    private let transport: any HTTPTransporting
    private var lastManualRefresh: Date?
    /// Failures that need the user (agy sign-in, a denied Keychain prompt), keyed by account. Polling skips
    /// these accounts so it doesn't re-run agy or re-prompt; a manual refresh or reconnect retries them.
    private var blockedRefreshErrors: [String: String] = [:]
    private var pollingTask: Task<Void, Never>?
    private var authorizationTask: Task<Void, Never>?
    private var claudeTransaction: PKCETransaction?

    init(
        defaults: UserDefaults = .standard,
        snapshotStore: (any SnapshotPersisting)? = nil,
        credentialStore: (any CredentialStoring)? = nil,
        antigravityProvider: (any UsageProviding)? = nil,
        transport: (any HTTPTransporting)? = nil
    ) {
        self.defaults = defaults
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LLMits", isDirectory: true)
        self.snapshotStore = snapshotStore ?? FileSnapshotStore(fileURL: support.appendingPathComponent("latest-usage.json"))
        let credentials = credentialStore ?? KeychainCredentialStore()
        self.credentialStore = credentials
        self.antigravityProvider = antigravityProvider ?? AntigravityCLIUsageProvider()
        self.transport = transport ?? URLSessionTransport()
        preferences = Self.decode(AppPreferences.self, key: "preferences", defaults: defaults) ?? AppPreferences()
        let savedConnections = Self.decode([ProviderConnection].self, key: "connections", defaults: defaults) ?? []
        connections = Self.normalized(savedConnections)
    }

    /// One row per account: every connected account, or a single disconnected placeholder for a provider
    /// with none, so Settings always offers Connect.
    private static func normalized(_ saved: [ProviderConnection]) -> [ProviderConnection] {
        var seen: Set<String> = []
        let unique = saved.filter { seen.insert($0.accountID).inserted }
        return ProviderID.allCases.flatMap { provider -> [ProviderConnection] in
            let accounts = unique.filter { $0.provider == provider }
            let connected = accounts.filter(\.isConnected)
            var result = connected.isEmpty ? [accounts.first ?? ProviderConnection(provider: provider)] : connected
            // Antigravity is read only through the agy CLI; earlier Google sign-ins carry over to it.
            if provider == .antigravity {
                result = [result[0]]
                result[0].source = .cli
            }
            return result
        }
    }

    var statusTitle: String {
        let items = statusItems.map { "\($0.provider.displayName) \($0.percentage)%" }
        return items.isEmpty ? "LLMits" : items.joined(separator: "  ")
    }

    var statusItems: [(provider: ProviderID, percentage: Int)] {
        preferences.providerOrder.filter(preferences.menuBarProviders.contains).compactMap { provider in
            guard let accountID = menuBarAccount(for: provider),
                  let snapshot = snapshots.first(where: { $0.accountID == accountID }),
                  let window = snapshot.statusWindow(antigravityPool: preferences.antigravityPool) else { return nil }
            return (snapshot.provider, window.percentage(for: preferences.displayMode))
        }
    }

    var statusAccessibilityLabel: String {
        let label = preferences.displayMode == .used ? "used" : "remaining"
        let items = statusItems.map { item in
            "\(item.provider.displayName) \(item.percentage) percent \(label)"
        }
        return items.isEmpty ? "no connected providers" : items.joined(separator: ", ")
    }

    /// Snapshots of connected accounts, grouped by the user's provider order.
    var connectedSnapshots: [UsageSnapshot] {
        connectedAccounts.compactMap { account in snapshots.first { $0.accountID == account.accountID } }
    }

    /// Connected accounts in the user's provider order, then in the order they were added.
    var connectedAccounts: [ProviderConnection] {
        accounts(in: preferences.providerOrder).filter(\.isConnected)
    }

    func accounts(for provider: ProviderID) -> [ProviderConnection] {
        connections.filter { $0.provider == provider }
    }

    private func accounts(in order: [ProviderID]) -> [ProviderConnection] {
        order.flatMap(accounts(for:))
    }

    /// Antigravity is read through the agy CLI, which has a single sign-in, so it stays one account.
    func canAddAccount(_ provider: ProviderID) -> Bool {
        provider != .antigravity && accounts(for: provider).contains(where: \.isConnected)
    }

    /// The account's email when known, otherwise its position, e.g. "Account 2". Accounts sharing an email,
    /// such as one ChatGPT login in Plus and Team workspaces, add their plan.
    func accountLabel(_ accountID: String) -> String? {
        if let snapshot = snapshots.first(where: { $0.accountID == accountID }), let label = snapshot.accountLabel {
            let shared = snapshots.contains {
                $0.accountID != accountID && $0.provider == snapshot.provider && $0.accountLabel == label
            }
            return shared ? "\(label) · \(snapshot.plan)" : label
        }
        guard let account = connections.first(where: { $0.accountID == accountID }) else { return nil }
        let siblings = accounts(for: account.provider)
        guard siblings.count > 1, let index = siblings.firstIndex(of: account) else { return nil }
        return "Account \(index + 1)"
    }

    /// Launch trusts the saved connection list instead of probing the Keychain, so a new user sees no
    /// access prompts until they connect a provider.
    func start() async {
        snapshots = (try? await snapshotStore.load()) ?? []
        ensureMenuBarSelection()
        onStatusChange?()
        if connections.contains(where: \.isConnected) { await refresh() }
        schedulePolling()
    }

    func refreshIfStale() async {
        guard snapshots.isEmpty || snapshots.contains(where: { $0.isStale(at: Date(), interval: 60) }) else { return }
        await refresh()
    }

    func manualRefresh() async {
        guard lastManualRefresh.map({ Date().timeIntervalSince($0) >= 2 }) ?? true else { return }
        lastManualRefresh = Date()
        blockedRefreshErrors.removeAll()
        await refresh()
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        errorMessage = nil
        defer { isRefreshing = false }

        var updated = snapshots
        var failures: [String] = []
        for connection in connections where connection.isConnected {
            let name = failureName(connection)
            if let blocked = blockedRefreshErrors[connection.accountID] {
                failures.append("\(name): \(blocked)")
                continue
            }
            do {
                let snapshot = try await usageProvider(for: connection).fetchUsage()
                updated.removeAll { $0.accountID == snapshot.accountID }
                updated.append(snapshot)
            } catch ProviderError.notConnected {
                // The saved connection outlived its credential, e.g. the Keychain item was removed.
                markDisconnected(connection.accountID)
                updated.removeAll { $0.accountID == connection.accountID }
            } catch {
                if error is AntigravityCLIError || error is CredentialStoreError {
                    blockedRefreshErrors[connection.accountID] = error.localizedDescription
                }
                failures.append("\(name): \(error.localizedDescription)")
            }
        }
        do {
            snapshots = updated.filter { snapshot in connections.contains { $0.accountID == snapshot.accountID } }
                .sorted { $0.accountID < $1.accountID }
            try await snapshotStore.save(snapshots)
            onStatusChange?()
        } catch {
            failures.append(error.localizedDescription)
        }
        errorMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    private func failureName(_ connection: ProviderConnection) -> String {
        let name = connection.provider.displayName
        guard accounts(for: connection.provider).count > 1, let label = accountLabel(connection.accountID) else { return name }
        return "\(name) (\(label))"
    }

    private func usageProvider(for connection: ProviderConnection) -> any UsageProviding {
        connection.provider == .antigravity
            ? antigravityProvider
            : RefreshingUsageProvider(id: connection.provider, accountID: connection.accountID, credentials: credentialStore, transport: transport)
    }

    private func markConnected(_ accountID: String, source: CredentialSource = .llmits) {
        guard let index = connections.firstIndex(where: { $0.accountID == accountID }) else { return }
        connections[index].isConnected = true
        connections[index].source = source
    }

    /// Drops the account's row, keeping a disconnected placeholder only when it was the provider's last account.
    private func markDisconnected(_ accountID: String) {
        guard let account = connections.first(where: { $0.accountID == accountID }) else { return }
        if accounts(for: account.provider).count > 1 {
            connections.removeAll { $0.accountID == accountID }
        } else if let index = connections.firstIndex(of: account) {
            connections[index].isConnected = false
        }
        if preferences.menuBarAccounts[account.provider.rawValue] == accountID {
            preferences.menuBarAccounts[account.provider.rawValue] = nil
        }
    }

    /// Signs in the given account, or the provider's first account when none is given.
    func connect(_ provider: ProviderID, accountID: String? = nil) {
        let accountID = accountID ?? accounts(for: provider).first?.accountID ?? provider.rawValue
        authorizationTask?.cancel()
        authorization = AuthorizationPresentation(provider: provider, accountID: accountID, phase: .starting)
        authorizationTask = Task { [weak self] in
            guard let self else { return }
            do {
                switch provider {
                case .claude: try self.beginClaudeAuthorization(accountID: accountID)
                case .codex: try await self.runCodexAuthorization(accountID: accountID)
                case .antigravity: try await self.connectAntigravityCLI()
                }
            } catch is CancellationError {
                self.authorization = nil
            } catch {
                self.authorization = AuthorizationPresentation(provider: provider, accountID: accountID, phase: .failed(error.localizedDescription))
            }
        }
    }

    /// Starts signing in an additional account for a provider that supports several.
    func addAccount(_ provider: ProviderID) {
        guard canAddAccount(provider) else { return }
        connect(provider, accountID: "\(provider.rawValue)-\(UUID().uuidString.lowercased())")
    }

    func submitClaudeCallback(_ value: String) {
        guard let transaction = claudeTransaction, let accountID = authorization?.accountID else { return }
        authorizationTask?.cancel()
        authorization = AuthorizationPresentation(provider: .claude, accountID: accountID, phase: .exchanging)
        authorizationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let callback = try OAuthCallback.parse(value)
                try callback.validate(expectedState: transaction.state)
                let credential = try await OAuthTokenClient().exchangeCode(
                    endpoint: ProviderEndpoints.Claude.token,
                    clientID: ProviderEndpoints.Claude.clientID,
                    code: callback.code,
                    verifier: transaction.verifier,
                    redirectURI: ProviderEndpoints.Claude.redirectURI,
                    encoding: .json,
                    additionalFields: ["state": callback.state]
                )
                try await self.finishConnection(credential, provider: .claude, accountID: accountID)
            } catch {
                self.authorization = AuthorizationPresentation(provider: .claude, accountID: accountID, phase: .failed(error.localizedDescription))
            }
        }
    }

    func cancelAuthorization() {
        authorizationTask?.cancel()
        authorizationTask = nil
        claudeTransaction = nil
        authorization = nil
    }

    func disconnect(_ provider: ProviderID, accountID: String? = nil) {
        let accountID = accountID ?? accounts(for: provider).first?.accountID ?? provider.rawValue
        Task { [weak self] in
            guard let self else { return }
            do {
                if provider != .antigravity { try await credentialStore.deleteCredential(for: accountID) }
                markDisconnected(accountID)
                blockedRefreshErrors[accountID] = nil
                snapshots.removeAll { $0.accountID == accountID }
                try? await snapshotStore.save(snapshots)
                ensureMenuBarSelection()
                onStatusChange?()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Connected providers in the user's chosen display order.
    var connectedProviders: [ProviderID] {
        preferences.providerOrder.filter { provider in connections.contains { $0.provider == provider && $0.isConnected } }
    }

    /// The account whose quota the menu bar shows for a provider: the pinned one, else the first connected.
    func menuBarAccount(for provider: ProviderID) -> String? {
        let connected = accounts(for: provider).filter(\.isConnected)
        let pinned = preferences.menuBarAccounts[provider.rawValue]
        return connected.first(where: { $0.accountID == pinned })?.accountID ?? connected.first?.accountID
    }

    func isShownInMenuBar(_ provider: ProviderID) -> Bool {
        connectedProviders.contains(provider) && preferences.menuBarProviders.contains(provider)
    }

    func canToggleMenuBar(_ provider: ProviderID) -> Bool {
        let shownCount = connectedProviders.filter(preferences.menuBarProviders.contains).count
        return isShownInMenuBar(provider) ? shownCount > 1 : connectedProviders.contains(provider) && shownCount < 3
    }

    /// Whether this account is the one representing its provider in the menu bar.
    func isShownInMenuBar(account accountID: String) -> Bool {
        guard let account = connections.first(where: { $0.accountID == accountID }) else { return false }
        return isShownInMenuBar(account.provider) && menuBarAccount(for: account.provider) == accountID
    }

    func canToggleMenuBar(account accountID: String) -> Bool {
        guard let account = connections.first(where: { $0.accountID == accountID && $0.isConnected }) else { return false }
        // Switching which account represents an already-shown provider never changes the slot count.
        if isShownInMenuBar(account.provider), !isShownInMenuBar(account: accountID) { return true }
        return canToggleMenuBar(account.provider)
    }

    /// Pinning an account shows its provider in the menu bar with this account; unpinning hides the provider.
    func setMenuBarAccount(_ accountID: String, enabled: Bool) {
        guard let account = connections.first(where: { $0.accountID == accountID && $0.isConnected }) else { return }
        if enabled {
            if !isShownInMenuBar(account.provider) {
                setMenuBarProvider(account.provider, enabled: true)
                guard isShownInMenuBar(account.provider) else { return }
            }
            preferences.menuBarAccounts[account.provider.rawValue] = accountID
        } else if isShownInMenuBar(account: accountID) {
            setMenuBarProvider(account.provider, enabled: false)
        }
    }

    func setMenuBarProvider(_ provider: ProviderID, enabled: Bool) {
        var selection = preferences.menuBarProviders
        if enabled {
            guard connectedProviders.contains(provider), !selection.contains(provider),
                  selection.filter({ connectedProviders.contains($0) }).count < 3 else { return }
            if selection.count == 3 { selection.removeAll { !connectedProviders.contains($0) } }
            selection.append(provider)
        } else {
            guard selection.contains(provider), selection.filter({ connectedProviders.contains($0) }).count > 1 else { return }
            selection.removeAll { $0 == provider }
        }
        preferences.menuBarProviders = selection
    }

    func moveProvider(_ provider: ProviderID, to index: Int) {
        var order = preferences.providerOrder
        guard let source = order.firstIndex(of: provider) else { return }
        let destination = min(max(index, 0), order.count - 1)
        guard source != destination else { return }
        order.remove(at: source)
        order.insert(provider, at: destination)
        preferences.providerOrder = order
    }

    func openSettings() {
        onOpenSettings?()
    }

    func refreshAfterWake() {
        Task { await refresh() }
        schedulePolling()
    }

    func stop() {
        pollingTask?.cancel()
        authorizationTask?.cancel()
        pollingTask = nil
    }

    private func beginClaudeAuthorization(accountID: String) throws {
        let transaction = try PKCETransaction.generate()
        let configuration = OAuthAuthorizationConfiguration(
            authorizationEndpoint: ProviderEndpoints.Claude.authorization,
            clientID: ProviderEndpoints.Claude.clientID,
            redirectURI: ProviderEndpoints.Claude.redirectURI,
            scopes: ["org:create_api_key", "user:profile", "user:inference"],
            additionalParameters: ["code": "true"]
        )
        let url = try configuration.authorizationURL(for: transaction)
        guard NSWorkspace.shared.open(url) else { throw AuthorizationError.invalidAuthorizationURL }
        claudeTransaction = transaction
        authorization = AuthorizationPresentation(provider: .claude, accountID: accountID, phase: .claudeCallback(url))
    }

    private func runCodexAuthorization(accountID: String) async throws {
        let client = CodexDeviceAuthorizationClient()
        let device = try await client.requestCode()
        authorization = AuthorizationPresentation(provider: .codex, accountID: accountID, phase: .codexCode(device.userCode, device.verificationURL))
        _ = NSWorkspace.shared.open(device.verificationURL)

        while Date() < device.expiresAt {
            try await Task.sleep(nanoseconds: UInt64(device.pollingInterval * 1_000_000_000))
            switch try await client.poll(device) {
            case .pending: continue
            case let .authorized(grant):
                authorization = AuthorizationPresentation(provider: .codex, accountID: accountID, phase: .exchanging)
                let credential = try await OAuthTokenClient().exchangeCode(
                    endpoint: ProviderEndpoints.Codex.token,
                    clientID: ProviderEndpoints.Codex.clientID,
                    code: grant.authorizationCode,
                    verifier: grant.codeVerifier,
                    redirectURI: ProviderEndpoints.Codex.redirectURI
                )
                try await finishConnection(credential, provider: .codex, accountID: accountID)
                return
            }
        }
        throw AuthorizationError.expiredDeviceCode
    }

    /// Verifies the agy login by running its quota report; LLMits never reads agy's credentials itself.
    private func connectAntigravityCLI() async throws {
        let accountID = ProviderID.antigravity.rawValue
        authorization = AuthorizationPresentation(provider: .antigravity, accountID: accountID, phase: .antigravityCLI)
        let snapshot = try await antigravityProvider.fetchUsage()
        try Task.checkCancellation()
        blockedRefreshErrors[accountID] = nil
        store(snapshot)
        try? await snapshotStore.save(snapshots)
        markConnected(accountID, source: .cli)
        ensureMenuBarSelection()
        authorization = nil
        onStatusChange?()
    }

    private func finishConnection(_ credential: OAuthCredential, provider: ProviderID, accountID: String) async throws {
        try await credentialStore.save(credential, for: accountID)
        blockedRefreshErrors[accountID] = nil
        if !connections.contains(where: { $0.accountID == accountID }) {
            try await addConnection(provider: provider, accountID: accountID)
        }
        markConnected(accountID)
        ensureMenuBarSelection()
        authorization = nil
        claudeTransaction = nil
        await refresh()
    }

    /// Fetches a new account's quota before listing it, so signing in to an already-connected account
    /// (the browser reused its session) is caught instead of creating a duplicate row.
    private func addConnection(provider: ProviderID, accountID: String) async throws {
        let connection = ProviderConnection(provider: provider, accountID: accountID)
        let snapshot: UsageSnapshot
        do {
            snapshot = try await usageProvider(for: connection).fetchUsage()
        } catch {
            try? await credentialStore.deleteCredential(for: accountID)
            throw error
        }
        if let identity = try await identity(of: snapshot) {
            for existing in accounts(for: provider) where existing.isConnected {
                guard let existingSnapshot = snapshots.first(where: { $0.accountID == existing.accountID }),
                      try await self.identity(of: existingSnapshot) == identity else { continue }
                try? await credentialStore.deleteCredential(for: accountID)
                throw AccountError.alreadyConnected(snapshot.accountLabel ?? "This account")
            }
        }
        // Replace the provider's disconnected placeholder so it keeps a single row.
        connections.removeAll { $0.provider == provider && !$0.isConnected }
        connections.append(connection)
        store(snapshot)
    }

    /// What makes two sign-ins the same subscription. One ChatGPT login can belong to several workspaces
    /// (e.g. Plus and Team), so Codex compares the workspace account ID; Claude compares the email.
    private func identity(of snapshot: UsageSnapshot) async throws -> String? {
        if snapshot.provider == .codex,
           let workspace = try await credentialStore.credential(for: snapshot.accountID)?.accountID {
            return workspace
        }
        return snapshot.accountLabel?.lowercased()
    }

    private func store(_ snapshot: UsageSnapshot) {
        snapshots.removeAll { $0.accountID == snapshot.accountID }
        snapshots.append(snapshot)
        snapshots.sort { $0.accountID < $1.accountID }
    }

    private func schedulePolling() {
        pollingTask?.cancel()
        let interval = UInt64(max(1, preferences.pollingMinutes)) * 60 * 1_000_000_000
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { return }
                await self?.refresh()
            }
        }
    }

    private func ensureMenuBarSelection() {
        guard !connectedProviders.isEmpty else { return }
        if !preferences.menuBarProviders.contains(where: connectedProviders.contains) {
            var selection = preferences.menuBarProviders
            if selection.count == 3 { selection.removeFirst() }
            selection.append(connectedProviders[0])
            preferences.menuBarProviders = selection
        }
    }

    private func persistPreferences() { Self.encode(preferences, key: "preferences", defaults: defaults) }
    private func persistConnections() { Self.encode(connections, key: "connections", defaults: defaults) }

    private static func encode<T: Encodable>(_ value: T, key: String, defaults: UserDefaults) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private static func decode<T: Decodable>(_ type: T.Type, key: String, defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}
