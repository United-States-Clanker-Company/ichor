import AppKit
import BloodletterWeb
import Foundation
import IchorCore
import IchorMetal
import IchorReader
import IchorUI
import Metal

/// Runs inside a trial copy of the app only. Reads one command per line and answers each with one line.
/// Keys and clicks enter through the event queue, exactly as they do from a keyboard and trackpad.
/// Zero SwiftUI, zero WebKit.
@MainActor final class Driver {
    let browser: () -> Browser
    private var retainedControl: NSAccessibilityElement?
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
        // Settings can come back to the front after a newer private window opens.
        let visible = NSApp.windows.filter { $0.isVisible && $0.canBecomeKey && $0.identifier != nil }
        let next = visible.first { $0.identifier?.rawValue == "Settings" } ?? visible.last ?? NSApp.windows[0]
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
        case "wheel", "sidebar_wheel":
            guard let delta = Int32(rest), let ctrl = controller, let pane = ctrl.paneRect(for: browser.selected.id),
                  let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: -delta, wheel2: 0, wheel3: 0) else { return "error bad wheel event" }
            // The event is delivered to this trial view only. An NSEvent with
            // no window uses the screen's bottom-left coordinate system.
            let host = ctrl.hostView
            let rect = verb == "wheel" ? pane : CGRect(x: 8, y: 120, width: 32, height: 120)
            let point = host.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
            wheel.location = .zero
            wheel.location = CGPoint(x: point.x, y: wheel.unflippedLocation.y - point.y)
            guard let event = NSEvent(cgEvent: wheel), rect.contains(host.convert(event.locationInWindow, from: nil)) else {
                return "error wheel outside pane"
            }
            host.scrollWheel(with: event)
            await settle(80)
            return "ok"
        case "scroll":
            guard let y = Double(rest) else { return "error bad scroll" }
            if browser.selected.reader != nil {
                controller?.scrollReader(in: browser.selected, to: y)
            } else if let web = browser.selected.web {
                web.scrollTo(y)
            } else {
                controller?.scrollLocal(in: browser.selected, to: y)
            }
            controller?.hostView.renderNow()
            await settle(40)
            return "ok \(Int(browser.selected.reader?.scrollY ?? browser.selected.web?.scrollY ?? browser.selected.localScrollY))"
        case "local_position":
            guard browser.selected.frame != nil else { return "waiting" }
            return String(browser.selected.localScrollY)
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
                "contentHeight": page.contentHeight,
                "viewportHeight": page.viewportHeight,
                "paneWidth": Double(controller?.paneRect(for: browser.selected.id)?.width ?? 0),
                "paneWidths": browser.shown.compactMap { controller?.paneRect(for: $0.id)?.width },
                "layoutWidth": page.lastLayoutWidth,
                "hasScene": page.scene != nil,
                "failure": page.failure?.message ?? "",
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
        case "dropfocus": return window.makeFirstResponder(nil) ? "ok" : "error cannot release focus"
        case "command": return Commands.run(rest, in: browser) ? "ok" : "disabled"
        case "responder": return window.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        case "menu":
            func walk(_ menu: NSMenu, _ path: String) -> [String] {
                menu.update()
                return menu.items.flatMap { item in item.submenu.map { walk($0, path + item.title + ">") } ?? [path + item.title + (item.isEnabled ? "" : "(off)")] }
            }
            return walk(NSApp.mainMenu!, "").filter { rest.isEmpty || $0.localizedCaseInsensitiveContains(rest) }.joined(separator: "; ")
        case "sweep": await browser.sweep(Pressure(rawValue: Int(rest) ?? 0)!); return "ok"
        case "suspend":
            guard let id = UUID(uuidString: rest), let tab = browser.tab(id) else { return "error no tab" }
            _ = await browser.suspend(tab)
            return tab.lifecycle.rawValue
        case "state":
            let tabs = browser.workspaces.flatMap { space in space.tabs.map { tab in
                ["id": tab.id.uuidString, "title": tab.title, "url": tab.url?.absoluteString ?? "", "state": tab.lifecycle.rawValue, "preview": tab.preview != nil, "pinned": tab.pinned, "workspace": space.name,
                 "group": space.groups.first { $0.id == tab.group }?.name ?? "", "focused": space === browser.workspace && tab === browser.selected] as [String: Any]
            } }
            let data = try JSONSerialization.data(withJSONObject: ["tabs": tabs, "workspace": browser.workspace.name, "panes": browser.workspace.layout.tabs.count, "panel": browser.panel.map { "\($0)" } ?? "",
                "message": browser.message ?? "", "address": browser.address, "finder": browser.selected.web?.finder.map { "\($0.current)/\($0.count ?? -1)" } ?? "",
                "searching": browser.isFinding, "findText": browser.findText,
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
            if want.hasPrefix("prompt.") {
                chosen = targets.first(where: {
                    guard case .prompt(let id, let control) = $0.kind else { return false }
                    return control == want && id != browser.selected.web?.prompts.first?.id
                })
            } else if want == "a" {
                chosen = targets.first(where: { if case .documentLink = $0.kind { return true }; return false })
            } else if want == "a[download]" {
                let dlHrefs = Set(browser.selected.web?.extracted?.controls.filter { $0.tag == "a" && $0.download }.compactMap { URL(string: $0.href) } ?? [])
                chosen = targets.first(where: { if case .documentLink(let u, _) = $0.kind { return dlHrefs.contains(u) }; return false })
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
                        if let resolvedHref { return url == URL(string: resolvedHref) }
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
        case "recall": return await browser.forget(.everything, in: browser.workspace.context) ? "ok" : "error could not forget"
        case "quicksubmit":
            // Commit text and Return without letting a previous asynchronous search complete in between.
            guard let host = window.contentView as? MetalHostView, host.delegate?.activeTextField() != nil else { return "error no editor" }
            host.selectAll(nil)
            host.insertText(rest, replacementRange: NSRange(location: NSNotFound, length: 0))
            host.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            return "ok"
        case "copy_address":
            // Route the actual command to a disposable AppKit pasteboard.
            // Never inspect, clear or replace the user's clipboard.
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            guard let method = class_getClassMethod(NSPasteboard.self, #selector(getter: NSPasteboard.general)) else {
                return "error no pasteboard accessor"
            }
            let isolated = imp_implementationWithBlock({ _ in board } as @convention(block) (AnyObject) -> NSPasteboard)
            let previous = method_setImplementation(method, isolated)
            defer {
                method_setImplementation(method, previous)
                imp_removeBlock(isolated)
            }
            guard NSPasteboard.general === board else { return "error pasteboard is not isolated" }
            guard Commands.run("page.copy", in: browser) else { return "disabled" }
            guard let url = board.string(forType: .URL) ?? board.string(forType: .fileURL), url == board.string(forType: .string) else {
                return "error mismatched address formats"
            }
            return url
        case "research_pages":
            let session = browser.research
            let options = session.host.offers().map { offer in
                ["id": offer.id, "url": offer.url.absoluteString, "selected": session.source(for: offer) != nil] as [String: Any]
            }
            return String(decoding: try JSONSerialization.data(withJSONObject: options), as: UTF8.self)
        case "research_request":
            let session = browser.research
            if case .review(let reviewed) = session.phase { return String(decoding: reviewed.body, as: UTF8.self) }
            return session.failure ?? "none"
        case "reader":
            guard let reader = browser.selected.reader else { return "none" }
            let deadline = ContinuousClock.now + .seconds(8)
            while case .preparing = reader.surface, ContinuousClock.now < deadline { await settle(10) }
            if rest == "pdf" { return "\(try await reader.exportPDF().base64EncodedString())" }
            if rest == "position" {
                let line = reader.pieces.lazy.filter { $0.frame.maxY > reader.scrollY && $0.picture == nil }
                    .min { $0.frame.minY < $1.frame.minY }
                let info: [String: Any] = [
                    "scrollY": reader.scrollY, "fraction": reader.position.fraction,
                    "passage": reader.position.passage ?? "", "firstBlock": line?.block ?? "",
                    "firstCharacter": line?.range.location ?? -1
                ]
                return String(decoding: try JSONSerialization.data(withJSONObject: info, options: .sortedKeys), as: UTF8.self)
            }
            let kind = switch reader.surface {
            case .bloodletter: "bloodletter"
            case .failed(let reason): "failed \(reason)"
            case .preparing: "waiting"
            }
            return "\(kind) pictures=\(reader.pictures.count) matches=\(reader.matches.count) at=\(reader.position.passage ?? "") height=\(Int(reader.layout?.height ?? 0))"
        case "snapshot_count":
            return String(try await browser.memory(of: browser.workspace.context)?.snapshots().count ?? 0)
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
        case "surface_retry":
            // Detach this trial's real Metal device for one submission.
            // A sidebar change moves the document, its links and its AX nodes.
            guard let host = controller?.hostView, let device = host.metalLayer.device else { return "error no device" }
            let id = browser.selected.id
            guard let pane = host.paneRects[id] else { return "error missing pane" }
            let targets = host.presentedHitTargets().map(\.frame)
            func accessibleFrames() -> [CGRect] {
                (host.accessibilityChildren() as? [NSAccessibilityElement] ?? []).map { $0.accessibilityFrameInParentSpace() }
            }
            let nodes = accessibleFrames()
            let count = MetalContext.shared.stats.framesSubmitted
            host.metalLayer.device = nil
            browser.settings.sidebarCollapsed.toggle()
            host.renderNow()
            host.metalLayer.device = device
            guard count == MetalContext.shared.stats.framesSubmitted else { return "error submitted without a device" }
            guard host.paneRects[id] == pane else { return "error pane advanced before presentation" }
            guard targets == host.presentedHitTargets().map(\.frame) else { return "error hit testing advanced before presentation" }
            guard nodes == accessibleFrames() else { return "error accessibility advanced before presentation" }
            let deadline = ContinuousClock.now + .seconds(3)
            while host.paneRects[id] == pane && ContinuousClock.now < deadline { await settle(30) }
            guard MetalContext.shared.stats.framesSubmitted > count, host.paneRects[id] != pane,
                  targets != host.presentedHitTargets().map(\.frame), nodes != accessibleFrames() else { return "error missing retry" }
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
                "allocatedBytes": MetalContext.shared.device.currentAllocatedSize,
                "animating": Etching.isPlaying,
                "reduceMotion": NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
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
        case "backdrop":
            // A modal must exclude the underlying controls from the AX tree.
            // Check their actual drawing layers before closing the panel.
            guard let host = window.contentView as? MetalHostView else { return "error no host" }
            host.renderNow()
            guard let modal = host.layers.firstIndex(where: \.modal) else { return "error no modal" }
            let labels = host.layers[..<modal].flatMap { layer in
                layer.a11yNodes.filter { $0.id.hasPrefix(rest) && $0.frame.intersects(layer.clipRect) }.map(\.label)
            }
            return String(decoding: try JSONEncoder().encode(labels), as: UTF8.self)
        case "a11y", "axpress", "axretain", "axretained":
            guard let host = window.contentView as? MetalHostView else { return "error no host" }
            host.renderNow()
            let children = (host.accessibilityChildren() as? [NSAccessibilityElement]) ?? []
            if verb == "axretain" {
                retainedControl = children.first { $0.accessibilityIdentifier() == rest }
                return retainedControl != nil ? "ok" : "error no accessible control"
            }
            if verb == "axretained" {
                defer { retainedControl = nil }
                return retainedControl?.accessibilityPerformPress() == true ? "pressed" : "blocked"
            }
            if verb == "axpress" {
                guard let element = children.first(where: { $0.accessibilityIdentifier() == rest }),
                      element.accessibilityPerformPress() else { return "error no accessible action" }
                await settle(100)
                return "ok"
            }
            let items: [[String: Any]] = children.map { el in
                let f = el.accessibilityFrameInParentSpace()
                return [
                    "id": el.accessibilityIdentifier() ?? "",
                    "role": el.accessibilityRole()?.rawValue ?? "",
                    "label": el.accessibilityLabel() ?? "",
                    "selected": el.isAccessibilitySelected(),
                    "promptUser": el.accessibilityIdentifier() == "prompt.user" ? (el.accessibilityValue() as? String ?? "") : "",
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
