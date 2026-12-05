// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
import WebKit

@testable import Linen

/// The agent's hands, against real pages. Every fixture is a condition the
/// open web presents: duplicate labels, shadow roots, iframes, selects, fields
/// that must be refused, elements that vanish between the read and the act.
/// Real `WKWebView`s rather than mocks, because what is under test is
/// precisely the JavaScript that runs inside WebKit.
@MainActor
@Suite(.serialized, .boundedWebViews)
struct PageDriverTests {
    private static let stage: WKWebView = {
        let configuration = interactiveWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return WKWebView(
            frame: NSRect(x: 0, y: 0, width: 500, height: 400),
            configuration: configuration
        )
    }()

    private func loadedWebView(_ body: String) async -> WKWebView {
        let webView = Self.stage
        webView.loadHTMLString("<!doctype html><html><body>\(body)</body></html>", baseURL: nil)
        #expect(await PageSettle.untilIdle(webView, timeout: .seconds(30)))
        return webView
    }

    private func js(_ webView: WKWebView, _ script: String) async -> Any? {
        try? await webView.evaluateJavaScript(script)
    }

    /// The refs the observation assigned, in the order listed.
    private func refs(in observation: String, matching needle: String) -> [Int] {
        observation
            .components(separatedBy: "\n")
            .filter { $0.contains(needle) }
            .compactMap { line in
                guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
                return Int(line[line.index(after: line.startIndex)..<close])
            }
    }

    // MARK: - Observation

    @Test func highlightFitsAllEdgesDespitePageStylesAndBodyTransforms() async throws {
        let view = await loadedWebView("""
        <style>
          body { transform: translate(31px, 17px); }
          div { box-sizing: content-box !important; padding: 19px !important; margin: 20px !important; }
          button { width: 180px; height: 44px; border-radius: 12px; }
        </style>
        <button id="target">Fixture control</button>
        """)
        _ = await PageDriver.readRenderedPage(view)
        await PageDriver.announce(ref: 1, in: view, pause: false)
        let gaps = try #require(await js(view, """
        (() => {
          const a = document.getElementById('target').getBoundingClientRect();
          const b = document.querySelector('.__linen-ring').getBoundingClientRect();
          return [a.left-b.left, a.top-b.top, b.right-a.right, b.bottom-a.bottom];
        })()
        """) as? [Double])
        #expect(gaps.count == 4)
        #expect(gaps.allSatisfy { abs($0 - 4) < 0.5 })
        #expect(await js(view, "getComputedStyle(document.querySelector('.__linen-ring')).pointerEvents") as? String == "none")
    }

    @Test func highlightTracksLayoutChangesAndDisappearsWithItsControl() async throws {
        let view = await loadedWebView("<button id='target' style='width:180px;height:44px'>Fixture control</button>")
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        _ = await PageDriver.readRenderedPage(view)
        await PageDriver.announce(ref: 1, in: view, pause: false)
        _ = await js(view, "document.getElementById('target').style.cssText='margin-left:40px;width:240px;height:64px'")
        #expect(await waitUntil {
            await js(view, """
            (() => {
              const a = document.getElementById('target').getBoundingClientRect();
              const ring = document.querySelector('.__linen-ring');
              if (!ring) return false;
              const b = ring.getBoundingClientRect();
              return Math.abs(a.left-b.left-4)<0.5 && Math.abs(b.width-a.width-8)<0.5 && Math.abs(b.height-a.height-8)<0.5;
            })()
            """) as? Bool == true
        })
        _ = await js(view, "document.getElementById('target').remove()")
        #expect(await waitUntil { await js(view, "document.querySelector('.__linen-ring') === null") as? Bool == true })
    }

    @Test func numbersEveryControlAndSaysWhatItIs() async {
        let webView = await loadedWebView("""
        <p>Welcome to the shop.</p>
        <button>Add to Bag</button>
        <a href="https://example.com/product">Product page</a>
        <input placeholder="Search">
        """)
        let observation = await PageDriver.readRenderedPage(webView)

        #expect(observation.contains("PAGE TEXT:"))
        #expect(observation.contains("Welcome to the shop."))
        #expect(observation.contains("CONTROLS"))
        #expect(observation.contains("button \"Add to Bag\""))
        #expect(observation.contains("link \"Product page\" → https://example.com/product"))
        #expect(observation.contains("field \"Search\""))
        #expect(!refs(in: observation, matching: "Add to Bag").isEmpty)
    }

    /// The activity trail and the navigation allowlist both read the links
    /// out of an observation. Only anchors count: a bare domain printed in
    /// prose - which is how Hacker News labels every story - is text.
    @Test func onlyAnchorsCountAsLinks() async {
        let webView = await loadedWebView("""
        <p>Discussed on news.ycombinator.com and simonwillison.net today.</p>
        <a href="https://example.com/story">The story</a>
        <a href="https://example.com/story">The story again</a>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let links = PageDriver.listedLinks(in: observation)

        #expect(links.map(\.url.absoluteString) == ["https://example.com/story"])
        #expect(links.first?.label == "The story")
    }

    /// The reason refs exist: five "More" buttons are five different rows,
    /// not one row shown once.
    @Test func duplicateLabelsGetDistinctRefs() async {
        let webView = await loadedWebView("""
        <button onclick="window.__hit='first'">More</button>
        <button onclick="window.__hit='second'">More</button>
        <button onclick="window.__hit='third'">More</button>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let more = refs(in: observation, matching: "\"More\"")
        #expect(more.count == 3)
        #expect(Set(more).count == 3)
    }

    @Test func clickByRefHitsExactlyTheElementNamed() async throws {
        let webView = await loadedWebView("""
        <button onclick="window.__hit='first'">More</button>
        <button onclick="window.__hit='second'">More</button>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let more = refs(in: observation, matching: "\"More\"")
        let second = try #require(more.dropFirst().first)

        let result = await PageDriver.click(ref: second, label: "", in: webView)
        #expect(result.hasPrefix("Clicked"))
        #expect(await js(webView, "window.__hit") as? String == "second")
    }

    @Test func ambiguousLabelRequiresAnExplicitRef() async {
        let webView = await loadedWebView("""
        <button onclick="window.__hit='a'">Accept cookies</button>
        <button onclick="window.__hit='b'">Accept cookies</button>
        """)
        let result = await PageDriver.click(ref: 0, label: "accept cookies", in: webView)
        #expect(result.contains("Several controls match"))
        #expect(await js(webView, "window.__hit === undefined") as? Bool == true)
    }

    @Test func aMissingLabelListsWhatIsActuallyThere() async {
        let webView = await loadedWebView("""
        <button>Sign up</button>
        <button>Log in</button>
        """)
        let result = await PageDriver.click(ref: 0, label: "Subscribe", in: webView)
        #expect(result.contains("Nothing matches"))
        #expect(result.contains("sign up"))
        #expect(result.contains("log in"))
    }

    // MARK: - The modern web

    @Test func seesInsideOpenShadowRoots() async {
        let webView = await loadedWebView("""
        <div id="host"></div>
        <script>
          const root = document.getElementById('host').attachShadow({ mode: 'open' });
          root.innerHTML = '<button>Shadow Button</button>';
          root.querySelector('button').addEventListener('click', () => { window.__shadowHit = true; });
        </script>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        #expect(observation.contains("Shadow Button"))

        let result = await PageDriver.click(ref: 0, label: "Shadow Button", in: webView)
        #expect(result.hasPrefix("Clicked"))
        #expect(await js(webView, "window.__shadowHit") as? Bool == true)
    }

    @Test func seesInsideSameOriginIframes() async {
        let webView = await loadedWebView("""
        <iframe srcdoc="<p>Inside the frame.</p><button onclick='parent.__frameHit = true'>Frame Button</button>"></iframe>
        """)
        // The iframe loads after the main document; poll the observation
        // until its content appears rather than sleeping a guessed amount.
        var observation = ""
        _ = await waitUntil {
            observation = await PageDriver.readRenderedPage(webView)
            return observation.contains("Frame Button")
        }
        #expect(observation.contains("Frame Button"))
        #expect(observation.contains("Inside the frame."))

        let result = await PageDriver.click(ref: 0, label: "Frame Button", in: webView)
        #expect(result.hasPrefix("Clicked"))
        #expect(await js(webView, "window.__frameHit") as? Bool == true)
    }

    @Test func doesNotReadOrControlCrossOriginFrames() async throws {
        let framed = try await HTTPFixtureServer.start(routes: [
            "/framed": .html("<p>Cross-origin secret</p><button>Hidden action</button>"),
        ])
        let framedURL = try framed.url("/framed")
        let top = try await HTTPFixtureServer.start(routes: [
            "/": .html("<h1>Top-level text</h1><iframe src=\"\(framedURL.absoluteString)\"></iframe>"),
        ])
        let configuration = interactiveWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 500, height: 400),
            configuration: configuration
        )
        webView.load(URLRequest(url: try top.url()))
        #expect(await PageSettle.untilIdle(webView, timeout: .seconds(30)))

        let observation = await PageDriver.readRenderedPage(webView)
        #expect(observation.contains("Top-level text"))
        #expect(!observation.contains("Cross-origin secret"))
        #expect(!observation.contains("Hidden action"))
    }

    @Test func invisibleElementsAreNotOffered() async {
        let webView = await loadedWebView("""
        <button>Visible</button>
        <button style="display:none">Hidden</button>
        <button style="visibility:hidden">Ghost</button>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        #expect(observation.contains("\"Visible\""))
        #expect(!observation.contains("\"Hidden\""))
        #expect(!observation.contains("\"Ghost\""))
    }

    @Test func aWrapperAndItsInnerControlAreOneRow() async {
        let webView = await loadedWebView("""
        <div role="button" onclick="window.__hit=1">
          <button>Buy tickets</button>
        </div>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        #expect(refs(in: observation, matching: "Buy tickets").count == 1)
    }

    // MARK: - Staleness and disabled controls

    @Test func aStaleRefSaysSoInsteadOfGuessing() async throws {
        let webView = await loadedWebView(#"<button id="gone">Remove me</button>"#)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "Remove me").first)

        _ = await js(webView, "document.getElementById('gone').remove()")
        let result = await PageDriver.click(ref: ref, label: "", in: webView)
        #expect(result.contains("gone"))
        #expect(result.contains("readPage"))
    }

    @Test func aStaleFieldRefDoesNotTypeIntoAReplacement() async throws {
        let webView = await loadedWebView(#"<input id="gone" placeholder="Search">"#)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "Search").first)

        _ = await js(webView, "document.getElementById('gone').remove()")
        _ = await js(webView, "document.body.innerHTML = '<input id=\"replacement\" placeholder=\"Search\">'")
        let result = await PageDriver.type(
            text: "private text",
            intoField: "",
            ref: ref,
            submit: false,
            in: webView
        )

        #expect(result.contains("gone"))
        #expect(result.contains("readPage"))
        #expect(await js(webView, "document.getElementById('replacement').value") as? String == "")
    }

    @Test func aStaleSelectRefDoesNotChooseFromAReplacement() async throws {
        let webView = await loadedWebView("""
        <select id="gone" aria-label="Size"><option>Small</option><option>Large</option></select>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "Size").first)

        _ = await js(webView, "document.getElementById('gone').remove()")
        _ = await js(webView, "document.body.innerHTML = '<select id=\"replacement\" aria-label=\"Size\"><option>Small</option><option>Large</option></select>'")
        let result = await PageDriver.selectOption("Large", ref: ref, field: "", in: webView)

        #expect(result.contains("gone"))
        #expect(result.contains("readPage"))
        #expect(await js(webView, "document.getElementById('replacement').value") as? String == "Small")
    }

    @Test func aDisabledControlIsMarkedAndNotClicked() async throws {
        let webView = await loadedWebView(#"<button disabled onclick="window.__hit=1">Continue</button>"#)
        let observation = await PageDriver.readRenderedPage(webView)
        #expect(observation.contains("(disabled)"))

        let ref = try #require(refs(in: observation, matching: "Continue").first)
        let result = await PageDriver.click(ref: ref, label: "", in: webView)
        #expect(result.contains("disabled"))
        #expect(await js(webView, "window.__hit") == nil)
    }

    // MARK: - Typing

    @Test func typesByRefAndFiresTheEventsFrameworksListenFor() async throws {
        let webView = await loadedWebView("""
        <input id="q" placeholder="Search">
        <script>
          window.__events = [];
          const q = document.getElementById('q');
          q.addEventListener('input', () => window.__events.push('input'));
          q.addEventListener('change', () => window.__events.push('change'));
        </script>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "Search").first)

        let result = await PageDriver.type(text: "running shoes", intoField: "", ref: ref, submit: false, in: webView)
        #expect(result.hasPrefix("Typed into “Search”"))
        #expect(await js(webView, "document.getElementById('q').value") as? String == "running shoes")
        let events = await js(webView, "JSON.stringify(window.__events)") as? String
        #expect(events?.contains("input") == true)
        #expect(events?.contains("change") == true)
    }

    @Test func submitReachesTheForm() async {
        let webView = await loadedWebView("""
        <form onsubmit="window.__submitted = true; return false;">
          <input name="q" placeholder="Search">
        </form>
        """)
        let result = await PageDriver.type(text: "shoes", intoField: "Search", ref: 0, submit: true, in: webView)
        #expect(result.contains("requested submission"))
        #expect(await js(webView, "window.__submitted") as? Bool == true)
    }

    // MARK: - Selects

    @Test func listsASelectWithItsOptionsAndCurrentChoice() async {
        let webView = await loadedWebView("""
        <label for="size">Size</label>
        <select id="size">
          <option>Small</option><option selected>Medium</option><option>Large</option>
        </select>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        #expect(observation.contains("select \"Size\" = \"Medium\""))
        #expect(observation.contains("Small | Medium | Large"))
    }

    @Test func choosesAnOptionByRefAndFiresChange() async throws {
        let webView = await loadedWebView("""
        <label for="size">Size</label>
        <select id="size" onchange="window.__changed = this.value">
          <option>Small</option><option selected>Medium</option><option>Large</option>
        </select>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "select \"Size\"").first)

        let result = await PageDriver.selectOption("Large", ref: ref, field: "", in: webView)
        #expect(result.hasPrefix("Selected “Large” in “Size”"))
        #expect(await js(webView, "document.getElementById('size').value") as? String == "Large")
        #expect(await js(webView, "window.__changed") as? String == "Large")
    }

    @Test func choosesAnOptionByTheSelectsLabel() async {
        let webView = await loadedWebView("""
        <label for="country">Country</label>
        <select id="country"><option>France</option><option>Germany</option></select>
        """)
        let result = await PageDriver.selectOption("germany", ref: 0, field: "Country", in: webView)
        #expect(result.hasPrefix("Selected “Germany”"))
    }

    @Test func aMissingOptionListsWhatTheSelectOffers() async throws {
        let webView = await loadedWebView("""
        <label for="size">Size</label>
        <select id="size"><option>Small</option><option>Large</option></select>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "select").first)

        let result = await PageDriver.selectOption("Enormous", ref: ref, field: "", in: webView)
        #expect(result.contains("No option matches"))
        #expect(result.contains("Small | Large"))
    }

    // MARK: - Checkboxes

    @Test func checkboxesReadTheirLabelsAndReportTheirState() async throws {
        let webView = await loadedWebView("""
        <input type="checkbox" id="news">
        <label for="news">Subscribe to the newsletter</label>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        #expect(observation.contains("checkbox \"Subscribe to the newsletter\" (unchecked)"))

        let ref = try #require(refs(in: observation, matching: "checkbox").first)
        let result = await PageDriver.click(ref: ref, label: "", in: webView)
        #expect(result.hasPrefix("Clicked"))
        #expect(await js(webView, "document.getElementById('news').checked") as? Bool == true)
    }

    @Test func aCheckboxInsideItsLabelTogglesOncePerClick() async throws {
        let webView = await loadedWebView("""
        <label><input type="checkbox" id="news"> Send me the newsletter</label>
        <script>
          window.clicks = 0;
          document.getElementById('news').addEventListener('click', () => window.clicks++);
        </script>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        #expect(observation.contains("checkbox \"Send me the newsletter\" (unchecked)"))

        let ref = try #require(refs(in: observation, matching: "checkbox").first)
        let result = await PageDriver.click(ref: ref, label: "", in: webView)
        #expect(result.contains("checkbox \"Send me the newsletter\" (checked)"))
        #expect(await js(webView, "document.getElementById('news').checked") as? Bool == true)
        #expect(await js(webView, "window.clicks") as? Int == 1)
    }

    @Test func clickingAMenuPointsToSelectOptionInsteadOfClaimingSuccess() async throws {
        let webView = await loadedWebView("""
        <label>Size <select id="size"><option>Small</option><option>Large</option></select></label>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "select").first)

        let result = await PageDriver.click(ref: ref, label: "", in: webView)

        #expect(!result.hasPrefix("Clicked"))
        #expect(result.contains("selectOption"))
        #expect(await js(webView, "document.getElementById('size').value") as? String == "Small")
    }

    // MARK: - Scrolling and reading

    /// "Visible now" has to mean the viewport, not the top of the document -
    /// after a scroll those differ by exactly the amount scrolled.
    @Test func scrollReportsWhatIsActuallyOnScreen() async {
        let webView = await loadedWebView("""
        <p>TOPMARKER at the very top.</p>
        <div style="height: 500px"></div>
        <p>BOTTOMMARKER further down.</p>
        """)
        let result = await PageDriver.scroll(direction: "down", in: webView)
        #expect(result.contains("BOTTOMMARKER"))
        #expect(!result.contains("TOPMARKER"))
    }

    @Test func lookingForReturnsThePartOfThePageAboutIt() async {
        let filler = String(repeating: "Nothing to see in this paragraph of filler prose. ", count: 120)
        let webView = await loadedWebView("""
        <p>\(filler)</p>
        <p>The warranty on this product lasts 24 months from delivery.</p>
        """)
        let plain = await PageDriver.readRenderedPage(webView)
        #expect(!plain.contains("24 months"), "the answer sits past the budget without lookingFor")

        let aimed = await PageDriver.readRenderedPage(webView, lookingFor: "warranty period")
        #expect(aimed.contains("warranty"))
        #expect(aimed.contains("24 months"))
    }

    @Test func anActionWithNeitherRefNorLabelAsksForOne() async {
        let webView = await loadedWebView("<button>Fine</button>")
        let result = await PageDriver.click(ref: 0, label: "", in: webView)
        #expect(result.contains("Say which element"))
    }
}

/// The consent gate, in a suite of its own. Serialized even though the seam is
/// task-local: these share `AgentActionPolicy.shared`'s stored grants, and a
/// grant left by one is a question the next never gets asked.
@MainActor
@Suite(.serialized, .boundedWebViews)
struct AgentConsentGateTests {
    private func loadedWebView(_ body: String) async -> WKWebView {
        let configuration = interactiveWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 500, height: 400),
            configuration: configuration
        )
        webView.loadHTMLString("<!doctype html><html><body>\(body)</body></html>", baseURL: nil)
        #expect(await PageSettle.untilIdle(webView, timeout: .seconds(30)))
        return webView
    }

    private func js(_ webView: WKWebView, _ script: String) async -> Any? {
        try? await webView.evaluateJavaScript(script)
    }

    private func refs(in observation: String, matching needle: String) -> [Int] {
        observation
            .components(separatedBy: "\n")
            .filter { $0.contains(needle) }
            .compactMap { line -> Int? in
                guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
                return Int(line[line.index(after: line.startIndex)..<close])
            }
    }

    private func firstRef(in observation: String, matching needle: String) -> Int? {
        refs(in: observation, matching: needle).first
    }

    /// The consent question runs on the element's own label, so addressing a
    /// payment button by number instead of by name changes nothing - and the
    /// user's decline is final: no click, and the model is told to stop
    /// rather than to try another route.
    @Test func aDeclinedConsequentialClickDoesNotHappen() async throws {
        let webView = await loadedWebView(#"<button onclick="window.__paid=1">Place order</button>"#)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(firstRef(in: observation, matching: "Place order"))

        var asked: (label: String, category: SensitiveAction.Category)?
        let result = await AgentActionConsent.$decisionForTesting.withValue(.init({ label, category, _ in
            asked = (label, category)
            return .decline
        })) {
            await PageDriver.click(ref: ref, label: "", in: webView)
        }
        #expect(asked?.label == "Place order")
        #expect(asked?.category == .purchase)
        #expect(result.contains("declined"))
        #expect(result.contains("do not try another way"))
        #expect(await js(webView, "window.__paid") == nil)
    }

    /// And the user saying yes is equally final: the click proceeds exactly
    /// as an ordinary one would.
    @Test func anAllowedConsequentialClickProceeds() async throws {
        let webView = await loadedWebView(#"<button onclick="window.__paid=1">Place order</button>"#)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(firstRef(in: observation, matching: "Place order"))

        let result = await AgentActionConsent.$decisionForTesting.withValue(.init({ _, _, _ in .allowOnce })) {
            await PageDriver.click(ref: ref, label: "", in: webView)
        }
        #expect(result.hasPrefix("Clicked"))
        #expect(await js(webView, "window.__paid") as? Int == 1)
    }

    @Test func aDeceptiveLabelCannotHideAConsequentialForm() async throws {
        let webView = await loadedWebView("""
        <form aria-label="Checkout" onsubmit="window.__paid=1; return false;">
          <p>Review and complete purchase</p>
          <button>Continue</button>
        </form>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(firstRef(in: observation, matching: "Continue"))

        var asked: (label: String, category: SensitiveAction.Category)?
        let result = await AgentActionConsent.$decisionForTesting.withValue(.init({ label, category, _ in
            asked = (label, category)
            return .decline
        })) {
            await PageDriver.click(ref: ref, label: "", in: webView)
        }

        #expect(asked?.label == "Continue")
        #expect(asked?.category == .purchase)
        #expect(result.contains("declined"))
        #expect(await js(webView, "window.__paid") == nil)
    }

    @Test func anOrdinaryContinueButtonDoesNotTriggerConsequentialConsent() async throws {
        let webView = await loadedWebView("""
        <form onsubmit="window.__continued=1; return false;">
          <p>Continue profile setup</p>
          <button>Continue</button>
        </form>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(firstRef(in: observation, matching: "Continue"))

        var asked = false
        let result = await AgentActionConsent.$decisionForTesting.withValue(.init({ _, _, _ in
            asked = true
            return .decline
        })) {
            await PageDriver.click(ref: ref, label: "", in: webView)
        }

        #expect(!asked)
        #expect(result.hasPrefix("Clicked"))
        #expect(await js(webView, "window.__continued") as? Int == 1)
    }

    @Test func answeringAQuestionOnAFormThatMentionsPaymentDoesNotAsk() async throws {
        let webView = await loadedWebView("""
        <form onsubmit="return false;">
          <p>Was your turnover more than £1,000? You may have to pay tax on it.</p>
          <label><input type="radio" name="turnover" value="yes"> Yes</label>
          <label><input type="radio" name="turnover" value="no"> No</label>
          <button>Save and continue</button>
        </form>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "Yes").first)

        var asked = false
        let result = await AgentActionConsent.$decisionForTesting.withValue(.init({ _, _, _ in
            asked = true
            return .decline
        })) {
            await PageDriver.fillFields([.init(ref: ref, value: "true")], in: webView)
        }

        #expect(!asked)
        #expect(result.hasPrefix("Filled 1 of 1"))
    }

    @Test func submittingAFieldOnAPaymentFormAsks() async throws {
        let webView = await loadedWebView("""
        <form onsubmit="window.__paid=1; return false;">
          <input aria-label="Amount"><button>Pay</button>
        </form>
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "Amount").first)

        var asked: SensitiveAction.Category?
        let result = await AgentActionConsent.$decisionForTesting.withValue(.init({ _, category, _ in
            asked = category
            return .decline
        })) {
            await PageDriver.type(text: "500", intoField: "", ref: ref, submit: true, in: webView)
        }

        #expect(asked == .purchase)
        #expect(result.contains("declined"))
        #expect(await js(webView, "window.__paid") == nil)
    }

    @Test func aBusinessNameIsAnOrdinaryField() async throws {
        let webView = await loadedWebView("""
        <label for="businessName">Business name</label><input id="businessName" name="businessName">
        <label for="town">Town</label><input id="town" data-linen-contact value="Leeds">
        """)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "Business name").first)

        let result = await PageDriver.fillFields([.init(ref: ref, value: "Ada Studio")], in: webView)
        #expect(result.hasPrefix("Filled 1 of 1"))
        #expect(observation.contains("\"Leeds\""))
    }

    @Test func identifierNumbersInPageTextAreHidden() async {
        let webView = await loadedWebView("""
        <p>National Insurance number: AB 12 34 56 C</p>
        <p>Card: 4111 1111 1111 1111. Reference: 1234 5678 9012 3456.</p>
        """)
        let observation = await PageDriver.readRenderedPage(webView)

        #expect(!observation.contains("AB 12 34 56 C"))
        #expect(!observation.contains("4111 1111 1111 1111"))
        #expect(observation.contains("1234 5678 9012 3456"))
    }

    @Test func aSensitiveFieldIsRefusedEvenByRef() async throws {
        let webView = await loadedWebView(#"<input type="password" placeholder="Password">"#)
        let observation = await PageDriver.readRenderedPage(webView)
        let ref = try #require(refs(in: observation, matching: "Password").first)

        let result = await PageDriver.type(text: "hunter2", intoField: "", ref: ref, submit: false, in: webView)
        #expect(result.contains("sensitive") || result.contains("password"))
        #expect(await js(webView, "document.querySelector('input').value") as? String == "")
    }

    /// Refusing to *write* a secret is half the duty. An observation is sent
    /// verbatim to whichever provider the user configured, so a value already
    /// in the field - a password manager fills one on load, without the user
    /// touching the page - must not travel with it.
    @Test func anObservationNeverCarriesASensitiveValue() async {
        let webView = await loadedWebView("""
        <input name="user" value="ada@example.com">
        <input type="password" name="password" value="hunter2-SECRET">
        """)
        let observation = await PageDriver.readRenderedPage(webView)

        #expect(!observation.contains("hunter2-SECRET"))
        // Still visible as a field, and still known to be filled: the model
        // has to be able to tell a completed form from an empty one.
        #expect(observation.contains("field \"password\" (password) = (filled, hidden)"))
        #expect(observation.contains("ada@example.com"))
    }

    /// The same predicate the writing half uses, so the two cannot drift:
    /// a card number is caught by its `autocomplete`, a code by its label.
    @Test func anObservationHidesPaymentAndCodeValuesToo() async {
        let webView = await loadedWebView("""
        <input autocomplete="cc-number" placeholder="Card number" value="4111111111111111">
        <input autocomplete="cc-csc" placeholder="CVC" value="737">
        <input placeholder="One-time code" value="908321">
        <input placeholder="Delivery note" value="leave at the door">
        """)
        let observation = await PageDriver.readRenderedPage(webView)

        #expect(!observation.contains("4111111111111111"))
        #expect(!observation.contains("908321"))
        #expect(observation.contains("field \"Card number\" = (filled, hidden)"))
        // An ordinary field is untouched - the denylist errs toward hiding,
        // but it is still a denylist, not a blanket.
        #expect(observation.contains("leave at the door"))
    }

    /// An empty sensitive field says so, rather than going quiet and leaving
    /// "is the form filled in?" unanswerable.
    @Test func anEmptySensitiveFieldReportsThatItIsEmpty() async {
        let webView = await loadedWebView(#"<input type="password" placeholder="Password">"#)
        let observation = await PageDriver.readRenderedPage(webView)

        #expect(observation.contains("= (empty)"))
    }

    /// A grant is scoped to a site, so a page with no host to scope it to
    /// must never count as granted - otherwise `data:`, `file:` and
    /// `about:` pages would walk through the gate unasked.
    @Test func aPageWithNoHostIsNeverAlreadyAllowed() {
        for category in SensitiveAction.Category.allCases {
            #expect(!AgentActionPolicy.shared.isAlwaysAllowed(category, host: nil))
            #expect(!AgentActionPolicy.shared.isAlwaysAllowed(category, host: ""))
        }
    }
}

extension PageDriverTests {
    @Test func aBatchFillsIndependentFieldsWithoutSubmitting() async throws {
        let webView = await loadedWebView("""
        <form onsubmit="window.submitted=true;return false">
          <input aria-label="First"><input aria-label="Second">
          <select aria-label="Choice"><option>A</option><option>B</option></select>
          <button>Save</button>
        </form>
        """)
        let page = await PageDriver.readRenderedPage(webView)
        let first = try #require(refs(in: page, matching: "field \"First\"").first)
        let second = try #require(refs(in: page, matching: "field \"Second\"").first)
        let select = try #require(refs(in: page, matching: "select \"Choice\"").first)
        let result = await PageDriver.fillFields([
            .init(ref: first, value: "fixture-one"),
            .init(ref: second, value: "fixture-two"),
            .init(ref: select, value: "B"),
        ], in: webView)
        #expect(result.hasPrefix("Filled 3 of 3 fields."))
        #expect(await js(webView, "document.querySelectorAll('input')[0].value") as? String == "fixture-one")
        #expect(await js(webView, "document.querySelectorAll('input')[1].value") as? String == "fixture-two")
        #expect(await js(webView, "document.querySelector('select').value") as? String == "B")
        #expect(await js(webView, "window.submitted === true") as? Bool == false)
        #expect(result.contains("CONTROLS"))
    }

    @Test func aBatchContinuesAfterFillingEditableText() async throws {
        let webView = await loadedWebView("""
        <div contenteditable="true" aria-label="First"><span>Original text</span></div>
        <textarea aria-label="Second">Original notes</textarea>
        <input aria-label="Third">
        """)
        let page = await PageDriver.readRenderedPage(webView)
        let first = try #require(refs(in: page, matching: "field \"First\"").first)
        let second = try #require(refs(in: page, matching: "field \"Second\"").first)
        let third = try #require(refs(in: page, matching: "field \"Third\"").first)
        let result = await PageDriver.fillFields([
            .init(ref: first, value: "Updated text"),
            .init(ref: second, value: "Updated notes"),
            .init(ref: third, value: "Last value"),
        ], in: webView)
        #expect(result.hasPrefix("Filled 3 of 3 fields."))
        #expect(await js(webView, "document.querySelector('[contenteditable]').textContent") as? String == "Updated text")
        #expect(await js(webView, "document.querySelector('textarea').value") as? String == "Updated notes")
        #expect(await js(webView, "document.querySelector('input').value") as? String == "Last value")
    }

    @Test func aBatchStopsWhenEditableTextTriggersValidation() async throws {
        let webView = await loadedWebView("""
        <div contenteditable="true" aria-label="First"
             oninput="document.getElementById('validation').textContent='Check the first value'"></div>
        <input aria-label="Second"><div id="validation"></div>
        """)
        let page = await PageDriver.readRenderedPage(webView)
        let first = try #require(refs(in: page, matching: "field \"First\"").first)
        let second = try #require(refs(in: page, matching: "field \"Second\"").first)
        let result = await PageDriver.fillFields([
            .init(ref: first, value: "Updated text"),
            .init(ref: second, value: "never-entered"),
        ], in: webView)
        #expect(result.hasPrefix("Filled 1 of 2 fields."))
        #expect(result.contains("page changed"))
        #expect(await js(webView, "document.querySelector('input').value") as? String == "")
    }

    @Test func aBatchStopsWhenValidationChangesTheForm() async throws {
        let webView = await loadedWebView("""
        <input aria-label="First" onchange="document.getElementById('validation').textContent='Check the first value'">
        <input aria-label="Second"><div id="validation"></div>
        """)
        let page = await PageDriver.readRenderedPage(webView)
        let first = try #require(refs(in: page, matching: "field \"First\"").first)
        let second = try #require(refs(in: page, matching: "field \"Second\"").first)
        let result = await PageDriver.fillFields([
            .init(ref: first, value: "fixture-one"),
            .init(ref: second, value: "fixture-two"),
        ], in: webView)
        #expect(result.hasPrefix("Filled 1 of 2 fields."))
        #expect(result.contains("page changed"))
        #expect(await js(webView, "document.querySelectorAll('input')[1].value") as? String == "")
    }

    @Test func aBatchCannotBypassSensitiveFieldChecks() async throws {
        let webView = await loadedWebView("<input aria-label='Password' type='password'><input aria-label='Other'>")
        let page = await PageDriver.readRenderedPage(webView)
        let password = try #require(refs(in: page, matching: "field \"Password\"").first)
        let other = try #require(refs(in: page, matching: "field \"Other\"").first)
        let result = await PageDriver.fillFields([
            .init(ref: password, value: "fixture-secret"),
            .init(ref: other, value: "safe-value"),
        ], in: webView)
        #expect(result.hasPrefix("Filled 1 of 2 fields."))
        #expect(result.contains("sensitive field"))
        #expect(await js(webView, "document.querySelector('input[type=password]').value") as? String == "")
        #expect(await js(webView, "document.querySelectorAll('input')[1].value") as? String == "safe-value")
    }

    @Test func aBatchRejectsDuplicateOrStaleRefsBeforeFurtherWrites() async throws {
        let webView = await loadedWebView("<input aria-label='First'>")
        let page = await PageDriver.readRenderedPage(webView)
        let first = try #require(refs(in: page, matching: "field \"First\"").first)
        let result = await PageDriver.fillFields([
            .init(ref: first, value: "one"),
            .init(ref: first, value: "two"),
        ], in: webView)
        #expect(result.contains("distinct"))
        #expect(await js(webView, "document.querySelector('input').value") as? String == "")
    }

    @Test func individualActionsReturnFreshRefsAfterValidation() async throws {
        let webView = await loadedWebView("""
        <input aria-label="First" onchange="document.body.insertAdjacentHTML('afterbegin','<button>Validation help</button>')">
        <input aria-label="Second">
        """)
        let page = await PageDriver.readRenderedPage(webView)
        let first = try #require(refs(in: page, matching: "field \"First\"").first)
        let result = await PageDriver.type(text: "one", intoField: "", ref: first, submit: false, in: webView)
        let newSecond = try #require(refs(in: result, matching: "field \"Second\"").first)
        let secondResult = await PageDriver.type(text: "two", intoField: "", ref: newSecond, submit: false, in: webView)
        #expect(secondResult.hasPrefix("Typed"))
        #expect(await js(webView, "document.querySelectorAll('input')[1].value") as? String == "two")
    }
}

extension PageDriverTests {
    @Test func mixedFormFillsInOneCallWithoutOpeningPickersOrSubmitting() async throws {
        let webView = await loadedWebView("""
        <form onsubmit="window.submitted=true;return false">
          <input aria-label="Name"><textarea aria-label="Notes"></textarea>
          <select aria-label="Choice"><option>A</option><option>B</option></select>
          <input aria-label="City" list="cities"><datalist id="cities"><option value="Paris"></datalist>
          <input aria-label="Color" type="color" value="#563d7c">
          <input aria-label="Date" type="date" onfocus="document.body.insertAdjacentHTML('beforeend','<p>Calendar open</p>')">
          <input aria-label="Range" type="range" min="0" max="10" step="1">
          <input aria-label="Checked" type="checkbox" checked>
          <input aria-label="Unchecked" type="checkbox">
          <input aria-label="First radio" type="radio" name="choice" checked>
          <input aria-label="Second radio" type="radio" name="choice">
          <input aria-label="Password" type="password"><input aria-label="File" type="file">
          <input aria-label="Disabled" disabled><input aria-label="Readonly" readonly>
          <button>Submit</button>
        </form>
        <script>window.events=[]; document.addEventListener('change', e => window.events.push(e.target.getAttribute('aria-label')));</script>
        """)
        let page = await PageDriver.readRenderedPage(webView)
        let values = [("Name", "Jordan"), ("Notes", "Sample"), ("Choice", "B"), ("City", "Paris"),
                      ("Color", "#3366AA"), ("Date", "2026-10-15"), ("Range", "7"),
                      ("Checked", "false"), ("Unchecked", "true"), ("Second radio", "true"),
                      ("Password", "never-write"), ("File", "never-write"), ("Disabled", "never-write"), ("Readonly", "never-write"),
        ]
        let fields = try values.map { label, value in
            PageDriver.FieldValue(ref: try #require(refs(in: page, matching: "\"\(label)\"").first), value: value)
        }
        let result = await PageDriver.fillFields(fields, in: webView)
        #expect(result.hasPrefix("Filled 10 of 14 fields."), "\(result)")
        #expect(await js(webView, "document.querySelector('[type=color]').value") as? String == "#3366aa")
        #expect(await js(webView, "document.querySelector('[type=range]').value") as? String == "7")
        #expect(await js(webView, "document.querySelector('[type=date]').value") as? String == "2026-10-15")
        #expect(await js(webView, "Array.from(document.querySelectorAll('[type=checkbox],[type=radio]')).map(e=>e.checked)") as? [Bool] == [false, true, false, true])
        #expect(await js(webView, "Array.from(document.querySelectorAll('[type=password],[type=file],[disabled],[readonly]')).every(e=>e.value==='')") as? Bool == true)
        #expect(await js(webView, "window.submitted === true || document.body.textContent.includes('Calendar open')") as? Bool == false)
        #expect(await js(webView, "window.events.filter(x=>x==='Color'||x==='Range').length") as? Int == 2)
        #expect(result.contains("Verified refs:"))
    }

    @Test func invalidColorAndRangeAreReportedWhileOtherFieldsFill() async throws {
        let webView = await loadedWebView("""
        <input aria-label="Color" type="color" value="#563d7c">
        <input aria-label="Range" type="range" min="0" max="10" step="2" value="4">
        <input aria-label="Name">
        """)
        _ = await PageDriver.readRenderedPage(webView)
        for value in ["11", "3", "", "NaN"] {
            let result = await PageDriver.fillFields([
                .init(ref: 1, value: "red"), .init(ref: 2, value: value),
                .init(ref: 3, value: "Jordan"),
            ], in: webView)
            #expect(result.hasPrefix("Filled 1 of 3 fields."), "\(result)")
            #expect(result.contains("[1] not filled") && result.contains("[2] not filled"))
            #expect(await js(webView, "document.querySelector('[type=color]').value") as? String == "#563d7c")
            #expect(await js(webView, "document.querySelector('[type=range]').value") as? String == "4")
        }
        let inspection = await PageDriver.inspectControl(ref: 2, in: webView)
        #expect(inspection.contains("\"step\":\"2\""))
    }

    @Test func oversizedBatchCannotPartiallyWrite() async {
        let webView = await loadedWebView("<input aria-label='First'>")
        _ = await PageDriver.readRenderedPage(webView)
        let result = await PageDriver.fillFields((1...33).map { .init(ref: $0, value: "unexpected") }, in: webView)
        #expect(result.contains("one to 32"))
        #expect(await js(webView, "document.querySelector('input').value") as? String == "")
    }

    @Test func batchVerifiesRadioStatesAfterLaterSelections() async {
        let webView = await loadedWebView("""
        <input aria-label="First" type="radio" name="choice"><input aria-label="Second" type="radio" name="choice">
        """)
        _ = await PageDriver.readRenderedPage(webView)
        let result = await PageDriver.fillFields([
            .init(ref: 1, value: "true"), .init(ref: 2, value: "true"),
        ], in: webView)
        #expect(result.hasPrefix("Filled 1 of 2 fields."))
        #expect(result.contains("[1] not verified"))
        #expect(await js(webView, "document.querySelectorAll('input')[1].checked") as? Bool == true)
    }
}
