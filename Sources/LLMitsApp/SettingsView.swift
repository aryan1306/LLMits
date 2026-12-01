import AppKit
import SwiftUI
import LLMitsCore

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updates: UpdateModel
    let onRequestUpdate: (AvailableUpdate) -> Void
    @State private var claudeCallback = ""
    @State private var drag: DragState?

    private static let rowHeight: CGFloat = 52
    private static let dragSpace = "subscriptions"

    private struct DragState {
        let provider: ProviderID
        let startIndex: Int
        var translation: CGFloat
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    section(
                        "Subscriptions",
                        caption: "Drag to set the order in the popover and menu bar. Pin up to three to the menu bar; with several accounts, the pinned one is shown."
                    ) {
                        subscriptionList
                        let addable = model.preferences.providerOrder.filter(model.canAddAccount)
                        if !addable.isEmpty {
                            HStack(spacing: 16) {
                                ForEach(addable, id: \.self) { provider in
                                    Button {
                                        model.addAccount(provider)
                                    } label: {
                                        Label("Add Another \(provider.displayName) Account", systemImage: "plus")
                                    }
                                }
                            }
                            .buttonStyle(.link)
                            .font(.callout)
                            .padding(.horizontal, 4)
                            .disabled(model.authorization != nil)
                        }
                    }

                    if let authorization = model.authorization {
                        authorizationView(authorization)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    section("General") {
                        VStack(spacing: 0) {
                            settingRow("Show quota as") {
                                Picker("Show quota as", selection: $model.preferences.displayMode) {
                                    Text("Used").tag(DisplayMode.used)
                                    Text("Remaining").tag(DisplayMode.remaining)
                                }
                                .pickerStyle(.segmented)
                            }
                            Divider()
                            settingRow("Refresh every") {
                                Picker("Refresh every", selection: $model.preferences.pollingMinutes) {
                                    ForEach([5, 15, 30, 60], id: \.self) { Text("\($0) minutes").tag($0) }
                                }
                            }
                            if model.connectedProviders.contains(.antigravity) {
                                Divider()
                                settingRow("Antigravity menu bar quota") {
                                    Picker("Antigravity menu bar quota", selection: $model.preferences.antigravityPool) {
                                        ForEach(AntigravityPool.allCases, id: \.self) { Text($0.displayName).tag($0) }
                                    }
                                }
                            }
                        }
                        .groupedCard()
                    }

                    section("Updates") {
                        updateRow
                            .groupedCard()
                    }

                    Text("Credentials and usage data stay on this Mac — no analytics, telemetry, or LLMits backend. LLMits checks GitHub for updates and only installs them with your approval. Provider integrations are unofficial and may change without notice.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
                .animation(.snappy(duration: 0.2), value: model.authorization)
                .animation(.snappy(duration: 0.2), value: model.connections)
            }

            Divider()
            HStack(spacing: 8) {
                Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Development")")
                    .foregroundStyle(.secondary)
                Spacer()
                Link("LLMits", destination: URL(string: "https://github.com/aryan1306/LLMits")!)
                Text("·").foregroundStyle(.tertiary)
                Text("Brewed by").foregroundStyle(.secondary)
                Link("aryan1306", destination: URL(string: "https://github.com/aryan1306")!)
            }
            .font(.caption)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    // MARK: - Subscriptions

    private var subscriptionList: some View {
        let order = model.preferences.providerOrder
        let heights = blockHeights(order)
        return VStack(spacing: 0) {
            ForEach(Array(order.enumerated()), id: \.element) { index, provider in
                providerBlock(provider)
                    .frame(height: heights[index])
                    .background {
                        if drag?.provider == provider {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(nsColor: .windowBackgroundColor))
                                .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                                .padding(.horizontal, -4)
                        }
                    }
                    .offset(y: offset(for: provider, at: index, heights: heights))
                    .zIndex(drag?.provider == provider ? 1 : 0)
                    .animation(
                        drag?.provider == provider ? nil : .snappy(duration: 0.2),
                        value: targetIndex(heights: heights)
                    )
                    .gesture(reorderGesture(for: provider, at: index, heights: heights))
                    .accessibilityElement(children: .contain)
                    .accessibilityAction(named: "Move up") { model.moveProvider(provider, to: index - 1) }
                    .accessibilityAction(named: "Move down") { model.moveProvider(provider, to: index + 1) }
            }
        }
        .coordinateSpace(name: Self.dragSpace)
        .background {
            // Separators between providers stay put while blocks slide over them.
            VStack(spacing: 0) {
                ForEach(heights.indices, id: \.self) { index in
                    Color.clear
                        .frame(height: heights[index])
                        .overlay(alignment: .bottom) {
                            if index < heights.count - 1 { Divider().padding(.leading, 56) }
                        }
                }
            }
        }
        .groupedCard(horizontalPadding: 12)
    }

    /// A provider's accounts move together when reordering.
    private func providerBlock(_ provider: ProviderID) -> some View {
        let accounts = model.accounts(for: provider)
        return VStack(spacing: 0) {
            ForEach(Array(accounts.enumerated()), id: \.element.accountID) { index, account in
                subscriptionRow(account, showsHandle: index == 0, showsAccountLabel: accounts.count > 1)
                    .frame(height: Self.rowHeight)
                    .overlay(alignment: .bottom) {
                        if index < accounts.count - 1 { Divider().padding(.leading, 56) }
                    }
            }
        }
    }

    private func subscriptionRow(_ connection: ProviderConnection, showsHandle: Bool, showsAccountLabel: Bool) -> some View {
        let provider = connection.provider
        let accountID = connection.accountID
        let isAuthorizing = model.authorization?.accountID == accountID
        let isShown = model.isShownInMenuBar(account: accountID)
        let label = showsAccountLabel ? model.accountLabel(accountID) : nil
        let name = [provider.displayName, label].compactMap { $0 }.joined(separator: " ")

        return HStack(spacing: 10) {
            DragHandle().opacity(showsHandle ? 1 : 0)

            ProviderIcon(provider: provider)
                .saturation(connection.isConnected ? 1 : 0)
                .opacity(connection.isConnected ? 1 : 0.5)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(provider.displayName)
                        .font(.body.weight(.medium))
                    if let label {
                        Text(label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                HStack(spacing: 5) {
                    Circle()
                        .fill(connection.isConnected ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6, height: 6)
                    Text(statusDescription(connection, isAuthorizing: isAuthorizing))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if connection.isConnected {
                Button {
                    model.setMenuBarAccount(accountID, enabled: !isShown)
                } label: {
                    Image(systemName: isShown ? "pin.fill" : "pin")
                        .foregroundStyle(isShown ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!model.canToggleMenuBar(account: accountID))
                .help(pinHelp(connection, isShown: isShown))
                .accessibilityLabel(isShown ? "Remove \(name) from menu bar" : "Show \(name) in menu bar")
            }

            Group {
                if connection.isConnected {
                    Button("Disconnect") { model.disconnect(provider, accountID: accountID) }
                        .help("Stop tracking \(name) in LLMits")
                } else {
                    Button("Connect") { model.connect(provider, accountID: accountID) }
                        .help("Connect \(provider.displayName)")
                }
            }
            .controlSize(.small)
            .frame(minWidth: 84, alignment: .trailing)
            .disabled(model.authorization != nil && !isAuthorizing)
        }
        .contentShape(Rectangle())
    }

    private func pinHelp(_ connection: ProviderConnection, isShown: Bool) -> String {
        if isShown { return "Remove from menu bar" }
        return model.isShownInMenuBar(connection.provider) ? "Show this account in the menu bar instead" : "Show in menu bar"
    }

    private func statusDescription(_ connection: ProviderConnection, isAuthorizing: Bool) -> String {
        if isAuthorizing { return "Signing in…" }
        guard connection.isConnected else { return "Not connected" }
        return connection.source == .cli ? "Signed in via agy CLI" : "Connected"
    }

    // MARK: - Updates

    private var updateRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Check for updates")
                TimelineView(.everyMinute) { context in
                    Text(updateStatus(now: context.date))
                        .font(.caption)
                        .foregroundStyle(showsUpdateError ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if updates.isChecking {
                ProgressView().controlSize(.small)
            }
            if let update = updates.availableUpdate {
                Button("Update to \(update.version)…") { onRequestUpdate(update) }
                    .disabled(updates.isInstalling)
            } else {
                Button("Check Now") { Task { await updates.checkForUpdatesManually() } }
                    .disabled(!updates.canCheck || updates.isChecking || updates.isInstalling || updates.nextManualCheck != nil)
                    .help(updates.nextManualCheck == nil ? "Check GitHub for a newer release" : "You can check again shortly")
            }
        }
        .controlSize(.small)
        .frame(minHeight: 44)
        .padding(.vertical, 4)
    }

    private var showsUpdateError: Bool {
        updates.checkErrorMessage != nil && updates.availableUpdate == nil && !updates.isChecking
    }

    private func updateStatus(now: Date) -> String {
        guard updates.canCheck else { return "Available in the packaged app." }
        if updates.isInstalling { return "Installing update…" }
        if updates.isChecking { return "Checking GitHub…" }
        if let update = updates.availableUpdate { return "LLMits \(update.version) is available." }
        if let error = updates.checkErrorMessage { return error }
        if let lastChecked = updates.lastChecked {
            return "You’re up to date. Checked \(QuotaFormatting.freshnessDescription(since: lastChecked, now: now))."
        }
        return "LLMits also checks automatically every few hours."
    }

    // MARK: - Drag to reorder

    private func blockHeights(_ order: [ProviderID]) -> [CGFloat] {
        order.map { CGFloat(max(1, model.accounts(for: $0).count)) * Self.rowHeight }
    }

    private func tops(_ heights: [CGFloat]) -> [CGFloat] {
        heights.indices.map { heights[..<$0].reduce(0, +) }
    }

    /// A block moves past a neighbour once the dragged block's leading edge crosses the neighbour's midpoint.
    private func targetIndex(heights: [CGFloat]) -> Int? {
        guard let drag else { return nil }
        let tops = tops(heights)
        let start = drag.startIndex
        let top = tops[start] + drag.translation
        let bottom = top + heights[start]
        var target = start
        for index in heights.indices {
            let midpoint = tops[index] + heights[index] / 2
            if index > start, bottom > midpoint { target = max(target, index) }
            if index < start, top < midpoint { target = min(target, index) }
        }
        return target
    }

    private func offset(for provider: ProviderID, at index: Int, heights: [CGFloat]) -> CGFloat {
        guard let drag, let target = targetIndex(heights: heights) else { return 0 }
        if drag.provider == provider { return drag.translation }
        if drag.startIndex < index, index <= target { return -heights[drag.startIndex] }
        if target <= index, index < drag.startIndex { return heights[drag.startIndex] }
        return 0
    }

    private func reorderGesture(for provider: ProviderID, at index: Int, heights: [CGFloat]) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.dragSpace))
            .onChanged { value in
                let previousTarget = targetIndex(heights: heights)
                let start = drag?.startIndex ?? index
                let top = tops(heights)[start]
                // Keep the lifted block inside the card.
                let translation = min(
                    max(value.translation.height, -top),
                    heights.reduce(0, +) - top - heights[start]
                )
                drag = DragState(provider: provider, startIndex: start, translation: translation)
                if previousTarget != nil, previousTarget != targetIndex(heights: heights) {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
            }
            .onEnded { _ in
                guard let target = targetIndex(heights: heights) else { return }
                withAnimation(.snappy(duration: 0.22)) {
                    model.moveProvider(provider, to: target)
                    drag = nil
                }
            }
    }

    // MARK: - Authorization

    @ViewBuilder
    private func authorizationView(_ authorization: AuthorizationPresentation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProviderIcon(provider: authorization.provider, size: 16)
                Text(isAddingAccount(authorization) ? "Adding \(authorization.provider.displayName) account" : "Connecting \(authorization.provider.displayName)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("Cancel") { model.cancelAuthorization() }
                    .buttonStyle(.link)
                    .font(.caption)
            }

            switch authorization.phase {
            case .starting:
                progress("Starting secure sign-in…")
            case let .claudeCallback(url):
                Text("Finish signing in in your browser, then paste the authorization code or callback URL here.")
                    .font(.caption).foregroundStyle(.secondary)
                if isAddingAccount(authorization) { otherAccountHint(site: "claude.ai", url: url) }
                HStack(spacing: 8) {
                    TextField("Paste code or callback URL", text: $claudeCallback)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .onSubmit(submitClaudeCallback)
                    Button("Finish", action: submitClaudeCallback)
                        .keyboardShortcut(.defaultAction)
                        .disabled(claudeCallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            case let .codexCode(code, url):
                Text("Enter this one-time code in the browser:")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Text(code)
                        .font(.system(.title3, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                    }
                    .controlSize(.small)
                    Spacer()
                    progress("Waiting for approval…")
                }
                if isAddingAccount(authorization) { otherAccountHint(site: "chatgpt.com", url: url) }
            case .antigravityCLI:
                progress("Checking your agy CLI login…")
            case .exchanging:
                progress("Completing sign-in…")
            case let .failed(message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try Again") { model.connect(authorization.provider, accountID: authorization.accountID) }
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 10)
        .groupedCard()
    }

    /// The browser reuses its signed-in session, so adding a second account needs a different session.
    private func otherAccountHint(site: String, url: URL) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("Signed in to an account that's already connected? Switch accounts on \(site), or open the sign-in link in another browser profile.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }
            .controlSize(.small)
        }
    }

    private func isAddingAccount(_ authorization: AuthorizationPresentation) -> Bool {
        !model.connections.contains { $0.accountID == authorization.accountID }
    }

    private func submitClaudeCallback() {
        let value = claudeCallback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        model.submitClaudeCallback(value)
        claudeCallback = ""
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: - Layout helpers

    private func section<Content: View>(
        _ title: String,
        caption: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                if let caption {
                    Text(caption).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
            content()
        }
    }

    private func settingRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(title)
            Spacer()
            control()
                .labelsHidden()
                .fixedSize()
        }
        .frame(minHeight: 38)
    }
}

private struct DragHandle: View {
    @State private var isHovering = false

    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(isHovering ? .secondary : .tertiary)
            .frame(width: 14, height: Self.hitHeight)
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
                if hovering { NSCursor.openHand.push() } else { NSCursor.pop() }
            }
            .help("Drag to reorder")
            .accessibilityHidden(true)
    }

    private static let hitHeight: CGFloat = 32
}

private extension View {
    func groupedCard(horizontalPadding: CGFloat = 14) -> some View {
        padding(.horizontal, horizontalPadding)
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.separator.opacity(0.6), lineWidth: 0.5)
            }
    }
}
