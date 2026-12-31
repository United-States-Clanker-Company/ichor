import AppKit
import CoreGraphics
import Foundation
import IchorMetal
import IchorUI
import ImageIO
import UniformTypeIdentifiers

/// Saves offscreen Metal snapshots of the Research and Automation panels in the states a person sees.
/// Zero SwiftUI, zero WebKit.
@MainActor struct Pictures {
    let folder: URL
    let services: Services

    func run() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let host = TestHost(), log = Log()
        let tests = ContextTests(check: Checks(), services: services)
        let automation = AutomationSession(host: { host }, log: log, helper: tests.helper)
        automation.title = "Write to the station"
        automation.sites = services.site
        automation.steps = [StepDraft(.open(URL(string: services.site + "/form")!)),
                            StepDraft(.fill(label: "Email", value: "reader@site.test")),
                            StepDraft(.select(label: "City", option: "Leeds")),
                            StepDraft(.submit(label: "Send message")),
                            StepDraft(AutomationStep.read)]
        try saveAutomation(automation, name: "1-plan-editor")
        automation.check()
        try saveAutomation(automation, name: "2-plan")
        automation.approve()
        guard case .run(let run) = automation.phase else { return }
        for step in [1, 3] {
            while run.approval?.step != step { try await Task.sleep(for: .milliseconds(10)) }
            if step == 3 { try saveAutomation(automation, name: "3-approval") }
            run.decide(run.approval!.id, allow: true)
        }
        await run.finish()
        try saveAutomation(automation, name: "4-finished")
        print("Saved Metal pictures in \(folder.path)")
    }

    private func saveAutomation(_ session: AutomationSession, name: String) throws {
        let w = 440, h = 640
        let layer = DesktopLayer(clipRect: CGRect(x: 0, y: 0, width: w, height: h), scale: 2)
        let controls = ReviewControls(layer: layer, active: nil, hovered: nil) { _, _ in }
        AutomationDrawer().draw(in: layer.clipRect, controls: controls, session: session)
        guard let img = MetalRenderer().renderOffscreen(layers: [layer], width: w * 2, height: h * 2, clearColor: .chrome) else { return }
        let url = folder.appending(path: name + ".png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
}
