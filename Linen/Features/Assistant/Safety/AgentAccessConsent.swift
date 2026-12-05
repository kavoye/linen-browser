// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation

@MainActor
enum AgentAccessConsent {
    enum Decision {
        case allow
        case decline
        case unanswered
    }

    struct Stub: @unchecked Sendable {
        let decide: (String) -> Decision

        init(_ decide: @escaping (String) -> Decision) {
            self.decide = decide
        }
    }

    @TaskLocal static var decisionForTesting: Stub?

    static func ask(title: String, site: String?) async -> Decision {
        if let stub = decisionForTesting {
            return stub.decide(title)
        }
        let alert = NSAlert()
        alert.messageText = AgentActionConsent.externalClientName.map { String(localized: "Let “\($0)” Read “\(title)”?") }
            ?? String(localized: "Let the Assistant Read “\(title)”?")
        let place = site.map { String(localized: "This tab is on \($0).") + " " } ?? ""
        alert.informativeText = place + String(localized: "Access lasts until the task ends. Assistant Access settings for the website still apply.")
        return await present(alert)
    }

    static func open(_ url: URL) async -> Decision {
        if let stub = decisionForTesting {
            return stub.decide(url.absoluteString)
        }
        let alert = NSAlert()
        let site = url.displayHost ?? url.absoluteString
        alert.messageText = AgentActionConsent.externalClientName.map { String(localized: "Let “\($0)” Open \(site)?") }
            ?? String(localized: "Let the Assistant Open \(site)?")
        alert.informativeText = url.absoluteString + "\n\n" + String(localized: """
            This address didn’t come from a search result or a link on a page. Allow it only if you gave it.
            """)
        return await present(alert)
    }

    private static func present(_ alert: NSAlert) async -> Decision {
        guard !AppDatabase.isRunningTests, !Task.isCancelled,
              let window = AgentActionConsent.presentingWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        else { return .unanswered }
        alert.addButton(withTitle: String(localized: "Allow"))
        alert.addButton(withTitle: String(localized: "Don’t Allow"))
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let response = await withTaskCancellationHandler {
            guard !Task.isCancelled else { return NSApplication.ModalResponse.abort }
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in window.endSheet(alert.window, returnCode: .abort) }
        }
        switch response {
        case .alertFirstButtonReturn:
            return Task.isCancelled ? .unanswered : .allow
        case .alertSecondButtonReturn:
            return .decline
        default:
            return .unanswered
        }
    }
}
