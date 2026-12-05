// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import MCP
import Network
import Observation

@MainActor
@Observable
final class BrowserMCPServer {
    private struct Connection {
        let server: MCP.Server
        let transport: MCPStdioTransport
        let session: MCPBrowserSession
        let task: Task<Void, Never>
    }

    private(set) var isEnabled = false
    private(set) var isListening = false
    private(set) var isPaused = false
    private(set) var status: String?
    private(set) var sessions: [MCPBrowserSession] = []
    @ObservationIgnored private let target: () -> BrowserModel?
    @ObservationIgnored private let available: (BrowserModel) -> Bool
    @ObservationIgnored private let canListen: () -> Bool
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let endpoint: String
    @ObservationIgnored private var listener: LocalMCPListener?
    @ObservationIgnored var makeToolkit: ((BrowserModel) -> AgentToolkit?)?
    @ObservationIgnored var unavailableReason: (BrowserModel) -> String? = { _ in nil }
    @ObservationIgnored var approveConnection: (String, MCPClientIdentity?, NSWindow?) async -> Bool = MCPAccessConsent.approve
    @ObservationIgnored private var connections: [UUID: Connection] = [:]
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var activeCall: (id: UUID, sessionID: UUID, task: Task<CallTool.Result, any Error>)?

    static var appDefaults: UserDefaults {
        #if DEBUG
        StageMode.defaults
        #else
        .standard
        #endif
    }

    convenience init(
        browser: BrowserModel, endpoint: String = LocalMCPEndpoint.path,
        defaults: UserDefaults? = nil, canListen: (() -> Bool)? = nil,
        available: @escaping () -> Bool
    ) {
        self.init(following: { browser }, endpoint: endpoint, defaults: defaults, canListen: canListen, available: available)
    }

    init(
        following current: @escaping () -> BrowserModel?, endpoint: String = LocalMCPEndpoint.path,
        defaults: UserDefaults? = nil, canListen: (() -> Bool)? = nil,
        available: @escaping () -> Bool
    ) {
        target = current
        self.endpoint = endpoint
        self.available = { _ in available() }
        self.canListen = canListen ?? available
        self.defaults = defaults
        isEnabled = defaults?.bool(forKey: "mcp.enabled") ?? false
    }

    init(
        endpoint: String = LocalMCPEndpoint.path,
        defaults: UserDefaults? = nil,
        target: @escaping () -> BrowserModel?,
        available: @escaping (BrowserModel) -> Bool
    ) {
        self.endpoint = endpoint
        self.defaults = defaults
        self.target = target
        self.available = available
        canListen = { true }
        isEnabled = defaults?.bool(forKey: "mcp.enabled") ?? false
    }

    func disconnect(browser: BrowserModel) {
        for session in sessions where session.isBound(to: browser) {
            disconnect(session.id)
        }
    }

    var configuration: String {
        let command = MCPClientConfiguration.command
        let value: [String: Any] = ["mcpServers": ["linen": ["command": command, "args": ["--mcp"]]]]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults?.set(enabled, forKey: "mcp.enabled")
        if !enabled {
            stop()
            return
        }
        resume()
    }

    func resume() {
        isPaused = !canListen()
        guard isEnabled else { return }
        guard !isPaused else {
            stop()
            status = String(localized: "MCP is paused during private browsing.")
            return
        }
        guard listener == nil else { return }
        status = nil
        let started = generation
        Task { [weak self] in
            guard let self, started == generation, isEnabled, listener == nil, canListen() else { return }
            do {
                let listener = try LocalMCPListener(path: endpoint) { [weak self] socket, identity in
                    guard let self else {
                        close(socket)
                        return
                    }
                    accept(socket, identity: identity)
                }
                self.listener = listener
                try await listener.start()
                guard started == generation, isEnabled else { return }
                isListening = true
            } catch {
                guard started == generation else { return }
                stop()
                status = String(localized: "Couldn’t start the MCP server. Another copy of Linen may be using the connection.")
            }
        }
    }

    func stop() {
        generation = UUID()
        isListening = false
        isPaused = !canListen()
        status = nil
        listener?.stop()
        listener = nil
        for id in Array(connections.keys) {
            disconnect(id)
        }
    }

    func disconnect(_ id: UUID) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.session.revoke()
        connection.task.cancel()
        sessions.removeAll { $0.id == id }
        if activeCall?.sessionID == id {
            activeCall?.task.cancel()
        }
        Task {
            await connection.server.stop()
            await connection.transport.disconnect()
        }
    }

    func cancelActiveCall() {
        activeCall?.task.cancel()
    }

    /// Bind to the selected window once. Later focus changes cannot retarget this connection.
    func makeSessionForConnection(
        approve: ((String, MCPClientIdentity?, NSWindow?) async -> Bool)? = nil
    ) -> MCPBrowserSession? {
        guard let browser = target(), !browser.opensPrivately, !browser.context.profile.isPrivate,
              available(browser) else { return nil }
        let context = browser.context
        let approve = approve ?? approveConnection
        return MCPBrowserSession(
            browser: browser,
            available: { [weak self, weak browser, weak context] in
                guard let self, let browser, let context, browser.context === context else { return false }
                return available(browser)
            },
            approve: { [weak browser] client, identity in
                guard let browser else { return false }
                return await approve(client, identity, browser.context.extensions.adapter(for: browser)?.nativeWindow)
            },
            toolkit: makeToolkit?(browser),
            unavailableReason: { [weak self, weak browser, weak context] in
                guard let browser else { return String(localized: "The Linen window this connection used was closed. Reconnect the client.") }
                guard browser.context === context else {
                    return String(localized: "The Linen window this connection used switched profiles. Reconnect the client.")
                }
                return self?.unavailableReason(browser)
            },
            window: { [weak browser] in
                browser.flatMap { $0.context.extensions.adapter(for: $0)?.nativeWindow }
            }
        )
    }

    private func accept(_ socket: Int32, identity: MCPClientIdentity?) {
        guard isEnabled, connections.count < 8, let session = makeSessionForConnection() else {
            close(socket)
            return
        }
        session.identity = identity
        let transport = MCPStdioTransport(input: socket, output: socket)
        let server = MCP.Server(
            name: "Linen", version: "1.0.0",
            instructions: MCPToolCatalog.instructions,
            capabilities: .init(tools: .init()), configuration: .strict
        )
        let task = Task { [weak self] in
            await server.withMethodHandler(ListTools.self) { _ in
                ListTools.Result(tools: MCPToolCatalog.tools())
            }
            await server.withMethodHandler(CallTool.self) { [weak self] params in
                guard let self else { throw MCPError.connectionClosed }
                return try await self.call(params, session: session)
            }
            do {
                try await server.start(transport: transport) { info, _ in
                    await MainActor.run {
                        session.clientName = String(info.name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(100))
                    }
                }
                close(socket)
                await server.waitUntilCompleted()
            } catch {
                close(socket)
            }
            self?.disconnect(session.id)
        }
        connections[session.id] = Connection(server: server, transport: transport, session: session, task: task)
        sessions.append(session)
    }

    private func call(_ params: CallTool.Parameters, session: MCPBrowserSession) async throws -> CallTool.Result {
        guard isEnabled, connections[session.id] != nil else { throw MCPError.connectionClosed }
        guard activeCall == nil else {
            return CallTool.Result(content: [.text(text: "Another external operation is running. Wait for its result.", annotations: nil, _meta: nil)], isError: true)
        }
        let id = UUID()
        let task = Task { try await session.call(name: params.name, arguments: params.arguments ?? [:]) }
        activeCall = (id, session.id, task)
        defer {
            if activeCall?.id == id {
                activeCall = nil
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
