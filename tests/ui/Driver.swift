import SwiftUI
import WebKit

/// Runs inside a trial copy of the app only. Reads one command per line and answers each with one line.
/// Keys and clicks enter through the event queue, exactly as they do from a keyboard and trackpad.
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
            // An inactive app drops posted clicks as click-through, so these go to the window itself.
            for type in types {
                window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == types[0] ? 1 : 0)!)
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
            return "ok"
        case "js":
            guard let page = browser.selected.web else { return "error no page" }
            return "\(try await page.view.evaluateJavaScript(rest) ?? "null")"
        case "focus":
            guard let page = browser.selected.web else { return "error no page" }
            page.view.window?.makeFirstResponder(page.view)
            return "ok"
        case "command": return Commands.run(rest, in: browser) ? "ok" : "disabled"
        case "responder": return window.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        case "menu":
            // Every enabled item and its shortcut, as the menu bar presents them.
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
            // A real mouse click at the element's place, so WebKit treats it as the user's.
            guard let view = browser.selected.web?.view,
                  let box = try await view.evaluateJavaScript("(() => { const r = document.querySelector('\(rest)').getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2] })()") as? [Double]
            else { return "error no element" }
            let point = view.convert(CGPoint(x: box[0], y: view.isFlipped ? box[1] : view.bounds.height - box[1]), to: nil)
            if let hit = view.window?.contentView?.superview?.hitTest(point), !hit.isDescendant(of: view) { return "error covered by \(type(of: hit))" }
            // AppKit swallows the first click on an inactive app, so the view gets it directly.
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
                await settle(30)
            }
            return "ok"
        case "contextmenu":
            // Opens the page's own menu on an element, lists it and closes it again.
            guard let view = browser.selected.web?.view,
                  let box = try await view.evaluateJavaScript("(() => { const r = document.querySelector('\(rest)').getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2] })()") as? [Double]
            else { return "error no element" }
            let found = MenuWatch()
            NotificationCenter.default.addObserver(found, selector: #selector(MenuWatch.opened), name: NSMenu.didBeginTrackingNotification, object: nil)
            defer { NotificationCenter.default.removeObserver(found) }
            let point = view.convert(CGPoint(x: box[0], y: view.isFlipped ? box[1] : view.bounds.height - box[1]), to: nil)
            view.rightMouseDown(with: NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
            await settle(700)
            return found.names.joined(separator: "; ")
        case "killweb":
            // Ends one tab's own web process, as macOS does when memory runs out.
            guard let view = browser.tabs[Int(rest) ?? 0].web?.view, let pid = view.value(forKey: "_webProcessIdentifier") as? Int32, pid > 0 else { return "error no process" }
            kill(pid, SIGKILL)
            await settle(400)
            return "ok"
        case "paneclick":
            // The click passes through the event queue, where Ichor watches for it.
            guard let view = browser.workspace.visible[Int(rest) ?? 0].web?.view else { return "error no page" }
            let point = view.convert(CGPoint(x: 60, y: 60), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: false)
            }
            await settle(150)
            return "ok"
        case "record":
            // The recorder Settings uses, in a window of its own, listening for one key.
            let panel = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 200, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.identifier = NSUserInterfaceItemIdentifier("recording")
            var heard = "nothing"
            panel.contentView = NSHostingView(rootView: ShortcutRecorder(active: true) { heard = $0?.label ?? "cancelled" })
            panel.orderFrontRegardless()
            await settle(150)
            var parts = rest.split(separator: "+").map(String.init)
            let key = parts.removeLast()
            press(key, parts.contains("cmd") ? .command : [])
            await settle(150)
            panel.close()
            await settle(100)
            return heard
        case "windows": return NSApp.windows.filter(\.isVisible).compactMap { $0.identifier?.rawValue }.joined(separator: " ")
        case "startdownload":
            guard let page = browser.selected.web, let url = URL(string: rest) else { return "error no page" }
            browser.downloads.adopt(await page.view.startDownload(using: URLRequest(url: url)), from: page)
            return "ok"
        case "download":
            guard let item = browser.downloads.items.first else { return "error no download" }
            if rest == "cancel" { await browser.downloads.cancel(item) } else if rest == "remove" { browser.downloads.remove(item) } else { browser.downloads.retry(item, in: browser.workspace.context) }
            return "ok"
        case "remembered":
            // Indexing happens after a page settles.
            let deadline = ContinuousClock.now + .seconds(12)
            while ContinuousClock.now < deadline {
                if let found = try? await browser.memory(of: browser.workspace.context)?.search(rest), found.contains(where: { $0.excerpt != nil }) { return "ok" }
                await settle(50)
            }
            return "timeout"
        case "exclude": try await browser.exclude(rest, in: browser.workspace.context); return "ok"
        case "readerclick":
            guard case .webKit(let view, _) = browser.selected.reader?.surface else { return "error not in WebKit" }
            let box = try await view.callAsyncJavaScript("const r = document.querySelector('a').getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]", arguments: [:], in: nil, contentWorld: .defaultClient) as! [Double]
            let point = view.convert(CGPoint(x: box[0], y: view.isFlipped ? box[1] : view.bounds.height - box[1]), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
                await settle(40)
            }
            return "ok"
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
            case .webKit(_, let reason): "webkit \(reason)"
            default: "waiting"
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
            // Faster than any person, without waiting for the app to settle.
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
        case "quit": press("q", .command); return "quitting"
        default: return "error unknown \(verb)"
        }
    }
}
