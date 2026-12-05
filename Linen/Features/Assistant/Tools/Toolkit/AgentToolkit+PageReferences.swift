// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0

import Foundation
import WebKit

extension AgentToolkit {
    nonisolated static func contextLabel(_ reference: String) -> (title: String, host: String?, isActive: Bool) {
        var text = reference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var isActive = false
        if let arrow = text.range(of: "←") {
            isActive = text[arrow.upperBound...].contains("active")
            text = String(text[..<arrow.lowerBound])
        }
        text = text.trimmingCharacters(in: .whitespaces)
        if let dot = text.firstIndex(of: "."), Int(text[..<dot]) != nil {
            text = String(text[text.index(after: dot)...]).trimmingCharacters(in: .whitespaces)
        }
        var host: String?
        if text.hasSuffix(")"), let open = text.lastIndex(of: "("), open > text.startIndex {
            host = String(text[text.index(after: open)..<text.index(before: text.endIndex)])
            text = String(text[..<open]).trimmingCharacters(in: .whitespaces)
        }
        return (text.isEmpty ? reference.lowercased() : text, host, isActive)
    }

    func readableSurface(named reference: String) -> (webView: WKWebView, note: String)? {
        if let webView = pageSurface(named: reference) {
            return (webView, "")
        }
        let needle = reference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let scheme = URL(string: needle)?.scheme
        guard scheme != "http", scheme != "https", let active = browser.activeTab, onScreenTabs.contains(where: { $0.id == active.id }),
              !browser.tabs.contains(where: {
                  $0.id.uuidString.lowercased() == needle || $0.title.lowercased().contains(needle) || $0.urlString.lowercased().contains(needle)
              })
        else { return nil }
        return (active.webView, "No page matches “\(reference)”, so this is the active page, “\(active.title)”.\n")
    }

    func tabChangeNote(for webView: WKWebView, requested page: String) -> String {
        let current = browser.tabs.first { $0.isMaterialised && $0.webView === webView }
        defer { turn.lastPageTabID = current?.id ?? turn.lastPageTabID }
        guard page.isEmpty, let current, let previousID = turn.lastPageTabID, previousID != current.id,
              let previous = browser.tabs.first(where: { $0.id == previousID })
        else { return "" }
        return "The active tab is now “\(current.title)”; your previous call used “\(previous.title)”. "
            + "To keep working there, call switchTab with \"\(previous.id.uuidString)\".\n"
    }

    enum TabShare {
        case shared
        case declined
        case unanswered
        case none
    }

    func askToShareTab(matching reference: String) async -> TabShare {
        guard let tab = scope.shareableTab(matching: reference) else { return .none }
        guard !scope.declinedTabIDs.contains(tab.id) else { return .declined }
        switch await AgentAccessConsent.ask(title: tab.title, site: URL(string: tab.urlString)?.displayHost) {
        case .allow:
            guard browser.tabs.contains(where: { $0 === tab }) else { return .unanswered }
            scope.noteShared(tab)
            return .shared
        case .decline:
            scope.noteDeclined(tab)
            return .declined
        case .unanswered:
            return .unanswered
        }
    }

    func readableSurfaceAskingToShare(named reference: String) async -> (surface: (webView: WKWebView, note: String)?, denial: String) {
        if let found = readableSurface(named: reference) {
            return (found, "")
        }
        let share = reference.isEmpty ? .none : await askToShareTab(matching: reference)
        if share == .shared, let found = readableSurface(named: reference) {
            return (found, "")
        }
        return (nil, Self.shareRefusal(share) ?? onScreenPageDenial(for: reference))
    }

    nonisolated static func shareRefusal(_ share: TabShare) -> String? {
        switch share {
        case .declined:
            "The user didn’t share that tab. Don’t ask for it again; work with what you have or ask the user."
        case .unanswered:
            "Linen couldn’t ask the user to share that tab. Ask the user to bring Linen to the front, then try once more."
        case .shared, .none:
            nil
        }
    }

    func onScreenPageDenial(for reference: String) -> String {
        guard !browser.tabs.isEmpty else { return "No tab is open yet." }
        var titles = onScreenTabs.map(\.title)
        titles += mentionedTabs.map { "\($0.title) (mentioned)" }
        let listed = titles.joined(separator: " | ")
        guard !reference.isEmpty, !listed.isEmpty else { return "No tab is open yet." }
        let denial = "No page on screen or mentioned matches “\(reference)”. Readable: \(listed)"
        guard let url = URL(string: reference.trimmingCharacters(in: .whitespaces)), ["http", "https"].contains(url.scheme?.lowercased()) else {
            return denial
        }
        return denial + ". To open this URL, call navigate with it, then read the page."
    }
}
