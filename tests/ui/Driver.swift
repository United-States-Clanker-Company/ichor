import AppKit
import Foundation
import Metal

/// Runs inside a trial copy of the app only. Reads one command per line and answers each with one line.
/// Keys and clicks enter through the event queue, exactly as they do from a keyboard and trackpad.
/// Zero SwiftUI, zero WebKit.
@MainActor final class Driver {
    let browser: () -> Browser
    static var started = false

    init(_ browser: @escaping () -> Browser) { self.browser = browser }

    static func start(_ browser: @escaping () -> Browser) {
        guard !started else { return }
        started = true
        Focus.simulate()
        let driver = Driver(browser)
        Task {
            driver.say("ready \(getpid())")
            let (lines, feed) = AsyncStream.makeStream(of: String.self)
            Thread.detachNewThread { while let line = readLine() { feed.yield(line) }; feed.finish() }
            for await line in lines {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                guard let verb = parts.first else { continue }
                do { driver.say(try await driver.run(verb, parts.count > 1 ? parts[1] : "")) }
                catch { driver.say("error \(error)") }
            }
            exit(3)
        }
    }

    private func say(_ text: String) {
        print(text.replacingOccurrences(of: "\n", with: "\\n"))
        fflush(stdout)
    }

    private var window: NSWindow {
        // The newest ordinary window is the one a person would be using.
        let next = NSApp.windows.last { $0.isVisible && $0.canBecomeKey && $0.identifier != nil } ?? NSApp.windows[0]
        Focus.move(to: next)
        return next
    }

    private var controller: BrowserWindowController? {
        window.windowController as? BrowserWindowController
    }

    private static let codes: [String: (UInt16, String)] = ["return": (36, "\r"), "tab": (48, "\t"), "space": (49, " "), "delete": (51, "\u{7f}"), "escape": (53, "\u{1b}"),
        "left": (123, "\u{f702}"), "right": (124, "\u{f703}"), "down": (125, "\u{f701}"), "up": (126, "\u{f700}")]

    private func press(_ key: String, _ flags: NSEvent.ModifierFlags) {
        let named = Self.codes[key]
        let plain = named?.1 ?? key
        let shown = flags.contains(.shift) ? plain.uppercased() : plain
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                         context: nil, characters: shown, charactersIgnoringModifiers: shown, isARepeat: false, keyCode: named?.0 ?? Self.code(key))!
            NSApp.postEvent(event, atStart: false)
        }
    }

    private static func code(_ key: String) -> UInt16 {
        let map: [Character: UInt16] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37,
            "j": 38, "k": 40, "n": 45, "m": 46, ".": 47, ",": 43]
        return key.first.flatMap { map[$0] } ?? 0
    }

    private func settle(_ milliseconds: Int = 60) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    /// Notes what a menu offers, then closes it.
    private final class MenuWatch: NSObject {
        var names: [String] = []
        @objc func opened(_ note: Notification) {
            guard let menu = note.object as? NSMenu else { return }
            func list(_ menu: NSMenu) -> [String] { menu.items.map { $0.title + ($0.isEnabled ? "" : "(off)") + ($0.submenu.map { " > [" + list($0).joined(separator: ", ") + "]" } ?? "") } }
            names = list(menu)
            menu.cancelTracking()
        }
    }

    func run(_ verb: String, _ rest: String) async throws -> String {
        _ = window
        let browser = browser()
        switch verb {
        case "activate":
            _ = window
            controller?.hostView.renderNow()
            await settle(200)
            return "ok"
        case "key":
            var parts = rest.split(separator: "+").map(String.init)
            let key = parts.removeLast()
            var flags: NSEvent.ModifierFlags = []
            for part in parts { flags.insert(["cmd": .command, "shift": .shift, "opt": .option, "ctrl": .control][part]!) }
            press(key, flags)
            await settle()
            return "ok"
        case "type":
            for character in rest { press(character == " " ? "space" : String(character), character.isUppercase ? .shift : []) }
            await settle(120)
            return "ok"
        case "click", "rightclick", "doubleclick":
            let numbers = rest.split(separator: " ").compactMap { Double($0) }
            let point = CGPoint(x: numbers[0], y: window.frame.height - numbers[1])
            let types: [NSEvent.EventType] = verb == "rightclick" ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
            let clicks = verb == "doubleclick" ? 2 : 1
            for type in types {
                window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: clicks, pressure: type == types[0] ? 1 : 0)!)
            }
            await settle()
            return "ok"
        case "size":
            let numbers = rest.split(separator: " ").compactMap { Double($0) }
            window.setContentSize(NSSize(width: numbers[0], height: numbers[1]))
            await settle(250)
            return "ok \(window.frame.size)"
        case "window": return "\(window.windowNumber)"
        case "wait": await settle(Int(rest) ?? 100); return "ok"
        case "until":
            let deadline = ContinuousClock.now + .seconds(12)
            while browser.selected.title != rest || browser.selected.web?.loading == true || browser.selected.web?.painted == false {
                if ContinuousClock.now > deadline { return "timeout title=\(browser.selected.title)" }
                await settle(10)
            }
            controller?.hostView.renderNow()
            return "ok"
        case "scroll":
            guard let y = Double(rest) else { return "error bad scroll" }
            if let reader = browser.selected.reader {
                reader.scrollY = max(0, y)
                reader.updatePosition(viewportHeight: Double(controller?.hostView.bounds.height ?? 700) - 80)
            } else if let web = browser.selected.web {
                web.scrollTo(y)
            } else {
                browser.selected.localScrollY = max(0, y)
            }
            controller?.hostView.renderNow()
            await settle(40)
            return "ok \(Int(browser.selected.web?.scrollY ?? browser.selected.reader?.scrollY ?? browser.selected.localScrollY))"
        case "page_info":
            guard let page = browser.selected.web else { return "error no page" }
            let blocks: [[String: Any]] = (page.layout?.blocks ?? []).map { b in
                let text = page.extracted?.full_document.blocksInOrder.first(where: { $0.id == b.id })?.ownText ?? ""
                return ["id": b.id, "y": b.y, "height": b.height, "text": text]
            }
            let info: [String: Any] = [
                "title": page.title,
                "url": page.url.absoluteString,
                "scrollY": page.scrollY,
                "height": page.layout?.height ?? 0,
                "paneWidth": Double(controller?.paneRect(for: browser.selected.id)?.width ?? 0),
                "painted": page.painted,
                "loading": page.loading,
                "text": page.extracted?.full_document.blocksInOrder.map(\.ownText).joined(separator: "\n") ?? "",
                "links": page.extracted?.controls.filter { $0.tag == "a" && !$0.href.isEmpty }.map(\.href) ?? [],
                "blocks": blocks,
                "controls": page.extracted?.controls.map { ["id": $0.id, "elem_id": $0.elem_id, "tag": $0.tag, "type": $0.type, "name": $0.name, "label": $0.label, "value": page.controlValues[$0.id] ?? $0.value] } ?? [],
            ]
            let data = try JSONSerialization.data(withJSONObject: info, options: .sortedKeys)
            return String(decoding: data, as: UTF8.self)
        case "control":
            // Format: control <name-or-label-or-id> [value]
            guard let page = browser.selected.web, let ext = page.extracted else { return "error no page" }
            let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let key = parts[0]
            let val = parts.count > 1 ? parts[1] : ""
            guard let ctrl = ext.controls.first(where: { "\($0.id)" == key || $0.elem_id == key || $0.name == key || $0.label.localizedCaseInsensitiveContains(key) || $0.tag == key }) else {
                return "error no control \(key)"
            }
            if ctrl.type == "checkbox" || ctrl.type == "radio" {
                page.toggleControlCheck(ctrl.id)
            } else {
                page.updateControlValue(ctrl.id, value: val)
            }
            controller?.hostView.renderNow()
            return "ok"
        case "focus":
            if let host = controller?.hostView { window.makeFirstResponder(host) }
            return "ok"
        case "command": return Commands.run(rest, in: browser) ? "ok" : "disabled"
        case "responder": return window.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        case "menu":
            func walk(_ menu: NSMenu, _ path: String) -> [String] {
                menu.update()
                return menu.items.flatMap { item in item.submenu.map { walk($0, path + item.title + ">") } ?? [path + item.title + (item.isEnabled ? "" : "(off)")] }
            }
            return walk(NSApp.mainMenu!, "").filter { rest.isEmpty || $0.localizedCaseInsensitiveContains(rest) }.joined(separator: "; ")
        case "sweep": await browser.sweep(Pressure(rawValue: Int(rest) ?? 0)!); return "ok"
        case "state":
            let tabs = browser.workspaces.flatMap { space in space.tabs.map { tab in
                ["id": tab.id.uuidString, "title": tab.title, "url": tab.url?.absoluteString ?? "", "state": tab.lifecycle.rawValue, "preview": tab.preview != nil, "pinned": tab.pinned, "workspace": space.name,
                 "group": space.groups.first { $0.id == tab.group }?.name ?? "", "focused": space === browser.workspace && tab === browser.selected] as [String: Any]
            } }
            let data = try JSONSerialization.data(withJSONObject: ["tabs": tabs, "workspace": browser.workspace.name, "panes": browser.workspace.layout.tabs.count, "panel": browser.panel.map { "\($0)" } ?? "",
                "message": browser.message ?? "", "address": browser.address, "finder": browser.selected.web?.finder.map { "\($0.current)/\($0.count ?? -1)" } ?? "",
                "prompts": browser.selected.web?.prompts.map { $0.origin } ?? [], "private": browser.isPrivate, "key": NSApp.keyWindow != nil,
                "downloads": browser.downloads.items.map { ["name": $0.record.file.lastPathComponent, "state": $0.record.state.rawValue, "received": $0.record.received] }] as [String: Any], options: .sortedKeys)
            return String(decoding: data, as: UTF8.self)
        case "answer":
            guard let page = browser.selected.web, let prompt = page.prompts.first else { return "error no prompt" }
            page.answer(prompt, rest == "cancel" ? .cancel : rest == "accept" ? .accept : .text(rest))
            return "ok"
        case "pageclick":
            // Click a link or control in the active Bloodletter page by href substring, text, id, or CSS tag ("a", "a[download]", "#id", "button").
            guard let host = controller?.hostView else { return "error no host" }
            host.renderNow()
            let targets = host.presentedHitTargets()
            let want = rest.trimmingCharacters(in: .whitespaces)
            var chosen: HitTarget?
            if want == "a" {
                chosen = targets.first(where: { if case .documentLink = $0.kind { return true }; return false })
            } else if want == "a[download]" {
                let dlHrefs = Set(browser.selected.web?.extracted?.controls.filter { $0.tag == "a" && $0.download }.map(\.href) ?? [])
                chosen = targets.first(where: { if case .documentLink(let u, _) = $0.kind { return dlHrefs.contains(u.absoluteString) }; return false })
            } else if want == "button" || want == "input[type=submit]" {
                chosen = targets.first(where: { if case .documentControl = $0.kind { return true }; return false })
            } else {
                // If selector is #id, resolve matching href from extracted controls too.
                let resolvedHref: String? = want.hasPrefix("#")
                    ? browser.selected.web?.extracted?.controls.first(where: { $0.tag == "a" && "#\($0.elem_id)" == want })?.href
                    : nil
                // Match by link href substring or control id/name/label
                chosen = targets.first(where: {
                    switch $0.kind {
                    case .documentLink(let url, _):
                        if let resolvedHref { return url.absoluteString == resolvedHref }
                        return url.absoluteString.contains(want)
                    case .documentControl(let cid, _):
                        if let ctrl = browser.selected.web?.extracted?.controls.first(where: { $0.id == cid }) {
                            return ctrl.name == want || ctrl.elem_id == want || "#\(ctrl.elem_id)" == want || ctrl.label.localizedCaseInsensitiveContains(want)
                        }
                        return false
                    default: return false
                    }
                })
            }
            if let target = chosen {
                // For links with target="_blank" or download, respect the HTML attribute when clicking!
                if case .documentLink(let url, _) = target.kind,
                   let linkCtrl = browser.selected.web?.extracted?.controls.first(where: { $0.tag == "a" && $0.href == url.absoluteString }),
                   linkCtrl.target == "_blank" || linkCtrl.download {
                    browser.selected.web?.activateLink(url, inNewTab: linkCtrl.target == "_blank", download: linkCtrl.download)
                    await settle(40)
                    return "ok"
                }
                let pt = CGPoint(x: target.frame.midX, y: target.frame.midY)
                let winPt = host.convert(pt, to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = NSEvent.mouseEvent(with: type, location: winPt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                    if type == .leftMouseDown { host.mouseDown(with: event) } else { host.mouseUp(with: event) }
                    await settle(30)
                }
                return "ok"
            }
            // Fallback: find directly in extracted controls if scrolled off screen
            if let page = browser.selected.web, let ext = page.extracted {
                let links = ext.controls.filter { $0.tag == "a" && !$0.href.isEmpty }
                if want == "a[download]", let l = links.first(where: { $0.download }), let u = URL(string: l.href) {
                    page.activateLink(u, download: true); await settle(40); return "ok"
                }
                if want == "a", let l = links.first, let u = URL(string: l.href) {
                    page.activateLink(u, inNewTab: l.target == "_blank", download: l.download); await settle(40); return "ok"
                }
                if let l = links.first(where: { $0.href.contains(want) || $0.label.localizedCaseInsensitiveContains(want) || $0.elem_id == want || "#\($0.elem_id)" == want }), let u = URL(string: l.href) {
                    page.activateLink(u, inNewTab: l.target == "_blank", download: l.download); await settle(40); return "ok"
                }
            }
            return "error no element \(want)"
        case "contextmenu":
            guard let host = controller?.hostView else { return "error no host" }
            host.renderNow()
            let targets = host.presentedHitTargets()
            let want = rest.trimmingCharacters(in: .whitespaces)
            let target = targets.first(where: {
                if want == "a" { if case .documentLink = $0.kind { return true }; return false }
                if case .documentLink(let u, _) = $0.kind { return u.absoluteString.contains(want) }
                return false
            })
            let pt = target.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? CGPoint(x: host.bounds.midX, y: host.bounds.midY)
            let found = MenuWatch()
            NotificationCenter.default.addObserver(found, selector: #selector(MenuWatch.opened), name: NSMenu.didBeginTrackingNotification, object: nil)
            defer { NotificationCenter.default.removeObserver(found) }
            let winPt = host.convert(pt, to: nil)
            host.rightMouseDown(with: NSEvent.mouseEvent(with: .rightMouseDown, location: winPt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
            await settle(250)
            return found.names.joined(separator: "; ")
        case "killweb":
            // Simulates a renderer failure/crash on tab N so crash recovery is exercised without WebKit.
            let idx = Int(rest) ?? 0
            guard browser.tabs.indices.contains(idx), let page = browser.tabs[idx].web else { return "error no page" }
            browser.tabs[idx].web?.context.host?.pageLostProcess(page)
            await settle(400)
            return "ok"
        case "paneclick":
            guard let ctrl = controller else { return "error no controller" }
            ctrl.hostView.renderNow()
            let visible = browser.workspace.visible
            let idx = Int(rest) ?? 0
            guard visible.indices.contains(idx), let rect = ctrl.paneRect(for: visible[idx].id) else { return "error no pane" }
            let local = CGPoint(x: rect.minX + 60, y: rect.minY + 60)
            let point = ctrl.hostView.convert(local, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
            }
            await settle(150)
            return "ok"
        case "record":
            let panel = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 200, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.identifier = NSUserInterfaceItemIdentifier("recording")
            var heard = "nothing"
            let recorder = ShortcutRecorder()
            panel.orderFrontRegardless()
            Focus.move(to: panel)
            recorder.begin(in: panel) { heard = $0?.label ?? "cancelled" }
            await settle(100)
            var parts = rest.split(separator: "+").map(String.init)
            let key = parts.removeLast()
            var flags: NSEvent.ModifierFlags = []
            if parts.contains("cmd") { flags.insert(.command) }
            if parts.contains("shift") { flags.insert(.shift) }
            press(key, flags)
            await settle(150)
            recorder.end()
            panel.close()
            await settle(100)
            return heard
        case "windows": return NSApp.windows.filter(\.isVisible).compactMap { $0.identifier?.rawValue }.joined(separator: " ")
        case "startdownload":
            guard let page = browser.selected.web, let url = URL(string: rest) else { return "error no page" }
            browser.downloads.start(url: url, from: page, context: browser.workspace.context)
            return "ok"
        case "download":
            guard let item = browser.downloads.items.first else { return "error no download" }
            if rest == "cancel" { await browser.downloads.cancel(item) }
            else if rest == "remove" { browser.downloads.remove(item) }
            else { browser.downloads.retry(item, in: browser.workspace.context) }
            return "ok"
        case "remembered":
            let deadline = ContinuousClock.now + .seconds(12)
            while ContinuousClock.now < deadline {
                if let found = try? await browser.memory(of: browser.workspace.context)?.search(rest), found.contains(where: { $0.excerpt != nil }) { return "ok" }
                await settle(50)
            }
            return "timeout"
        case "exclude": try await browser.exclude(rest, in: browser.workspace.context); return "ok"
        case "recall": await browser.forget(.everything, in: browser.workspace.context); return "ok"
        case "research":
            let session = browser.research
            guard let offer = session.host.offers().first else { return "error no pages" }
            await session.toggle(offer)
            session.question = rest
            session.review()
            let deadline = ContinuousClock.now + .seconds(8)
            while ContinuousClock.now < deadline {
                if case .review(let reviewed) = session.phase { await settle(200); return String(decoding: reviewed.body, as: UTF8.self) }
                await settle(30)
            }
            return "error \(session.failure ?? "no review")"
        case "reader":
            guard let reader = browser.selected.reader else { return "none" }
            let deadline = ContinuousClock.now + .seconds(8)
            while case .preparing = reader.surface, ContinuousClock.now < deadline { await settle(10) }
            if rest == "pdf" { return "\(try await reader.exportPDF().base64EncodedString())" }
            let kind = switch reader.surface {
            case .bloodletter: "bloodletter"
            case .failed(let reason): "failed \(reason)"
            case .preparing: "waiting"
            }
            return "\(kind) pictures=\(reader.pictures.count) matches=\(reader.matches.count) at=\(reader.position.passage ?? "") height=\(Int(reader.layout?.height ?? 0))"
        case "opensaved":
            guard let saved = try await browser.memory(of: browser.workspace.context)?.snapshots().first else { return "error nothing saved" }
            await browser.openSnapshot(saved.id)
            return "ok"
        case "automate":
            let session = browser.automation
            session.title = "Say hello"
            session.sites = rest
            var steps = [StepDraft(.open), StepDraft(.fill), StepDraft(.submit)]
            steps[0].first = rest + "/contact"
            steps[1].first = "Name"; steps[1].second = "Ada"
            steps[2].first = "Send message"
            session.steps = steps
            session.check()
            guard case .plan = session.phase else { return "error \(session.failure ?? "no plan")" }
            session.approve()
            return "ok"
        case "automation":
            guard case .run(let run) = browser.automation.phase else { return "no run" }
            if rest == "allow", let approval = run.approval { run.decide(approval.id, allow: true); await settle(150) }
            if rest == "reset" { browser.automation.edit(); return "ok" }
            if rest == "history" { return await browser.activity.recent(limit: 50).map { "\($0.step) \($0.target) \($0.outcome)" }.joined(separator: "; ") }
            if let approval = run.approval { return "approval \(approval.reason) \(approval.facts.map { "\($0.name)=\($0.value)" }.joined(separator: ", "))" }
            return run.outcome.map { "\($0)" } ?? "running"
        case "rapid":
            var parts = rest.split(separator: "+").map(String.init)
            let key = parts.removeLast()
            press(key, parts.contains("ctrl") ? .control : .command)
            return "ok"
        case "failure": return browser.selected.web?.failure.map { "Couldn’t open: \($0.message)" } ?? "none"
        case "profile": browser.newWorkspace(named: rest, profile: await browser.newProfile(named: rest)); await settle(); return "ok"
        case "closewindow": window.performClose(nil); await settle(300); return "ok"
        case "race":
            let target = browser.tabs[0]
            browser.select(browser.tabs[browser.tabs.count - 1])
            async let resting = browser.suspend(target)
            await Task.yield()
            browser.select(target)
            _ = await resting
            return "ok"
        case "gpu_stats":
            let s = MetalContext.shared.stats
            let info: [String: Any] = [
                "device": MetalContext.shared.device.name,
                "framesSubmitted": s.framesSubmitted,
                "lastCpuEncodeUs": s.lastCpuEncodeUs,
                "lastGpuUs": s.lastGpuUs,
                "lastDrawCalls": s.lastDrawCalls,
                "lastRectCount": s.lastRectCount,
                "lastGlyphCount": s.lastGlyphCount,
                "lastImageCount": s.lastImageCount,
                "totalAtlasUploads": s.totalAtlasUploads,
                "hasMetalLayer": (controller?.hostView.layer is CAMetalLayer),
            ]
            let data = try JSONSerialization.data(withJSONObject: info, options: .sortedKeys)
            return String(decoding: data, as: UTF8.self)
        case "capture_gpu":
            guard let host = controller?.hostView else { return "error no host" }
            let url = URL(fileURLWithPath: rest.trimmingCharacters(in: .whitespaces))
            host.requestGPUCapture(to: url)
            host.renderNow()
            await settle(250)
            return FileManager.default.fileExists(atPath: url.path) ? "ok \(url.path)" : "error capture not written (set MTL_CAPTURE_ENABLED=1)"
        case "a11y":
            guard let host = controller?.hostView else { return "error no host" }
            host.renderNow()
            let children = (host.accessibilityChildren() as? [NSAccessibilityElement]) ?? []
            let items: [[String: Any]] = children.map { el in
                let f = el.accessibilityFrameInParentSpace()
                return [
                    "id": el.accessibilityIdentifier() ?? "",
                    "role": el.accessibilityRole()?.rawValue ?? "",
                    "label": el.accessibilityLabel() ?? "",
                    "x": Int(f.minX), "y": Int(f.minY), "w": Int(f.width), "h": Int(f.height),
                ]
            }
            let data = try JSONSerialization.data(withJSONObject: items, options: .sortedKeys)
            return String(decoding: data, as: UTF8.self)
        case "ime":
            // Exercises NSTextInputClient marked text + commit on the active MetalTextField.
            guard let host = controller?.hostView else { return "error no host" }
            let parts = rest.split(separator: "|", maxSplits: 1).map(String.init)
            let marked = parts[0]
            let committed = parts.count > 1 ? parts[1] : marked
            host.setMarkedText(marked, selectedRange: NSRange(location: marked.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            let hasMarked = host.hasMarkedText()
            let mr = host.markedRange()
            host.renderNow()
            host.insertText(committed, replacementRange: NSRange(location: NSNotFound, length: 0))
            let stillMarked = host.hasMarkedText()
            host.renderNow()
            return "hasMarked=\(hasMarked) markedLen=\(mr.length) stillMarked=\(stillMarked) text=\(controller?.activeTextField()?.text ?? "")"
        case "quit": press("q", .command); return "quitting"
        default: return "error unknown \(verb)"
        }
    }
}
