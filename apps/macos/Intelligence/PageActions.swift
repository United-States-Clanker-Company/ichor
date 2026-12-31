import BloodletterWeb
import Foundation
import IchorCore

/// Finds and acts on controls extracted by Bloodletter, preserving every secret-field refusal,
/// label match, form summary and pre-action check without WebKit or injected JavaScript.
@MainActor struct PageActions {
    struct Field: Sendable, Equatable, Codable { let label, value: String }

    struct Element: Sendable, Equatable, Codable {
        let token: Int
        let role, label: String
        let hiddenLabel: Bool
        let page: String
        let href: String?
        let method: String?
        let discloses: Bool
        var submits: Bool { method != nil }
        let value: String
        let refusal: String?
        let fields: [Field]
        let concealed: Int
        let unlisted: Int
        /// Exact form values, including fields beyond the visible summary.
        let formValues: [String]
        var destination: URL? { href.flatMap { URL(string: $0) } }
    }

    let host: any AutomationHost

    private static func normalize(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "\\s*[*:]+$", with: "", options: .regularExpression)
    }

    func find(_ step: AutomationStep) throws -> Element {
        guard let extracted = host.automationExtracted else { throw Refusal("No page is open.") }
        let (label, option): (String, String?) = switch step {
        case .click(let label), .submit(let label), .fill(let label, _): (label, nil)
        case .select(let label, let option): (label, option)
        default: throw Refusal("That step does not use a control.")
        }

        let want = Self.normalize(label)
        let candidates = extracted.controls.filter { ctrl in
            guard ctrl.visible else { return false }
            switch step.kind {
            case .fill: return ctrl.isTextField
            case .select: return ctrl.tag == "select"
            default:
                return ctrl.tag == "button" || ctrl.tag == "a" || ctrl.tag == "summary" ||
                    (ctrl.tag == "input" && ["submit", "button", "image", "reset", "checkbox", "radio"].contains(ctrl.type)) ||
                    ["button", "link", "tab", "menuitem", "checkbox", "switch"].contains(ctrl.role)
            }
        }
        let matches = candidates.filter { Self.normalize($0.label) == want }
        guard !matches.isEmpty else { throw Refusal("Nothing you can see is labelled “\(label)”.") }
        let twins = matches.allSatisfy { $0.tag == "a" && !$0.href.isEmpty && $0.href == matches[0].href && $0.target == matches[0].target }
        guard matches.count == 1 || twins else { throw Refusal("\(matches.count) controls are labelled “\(label)”.") }
        let ctrl = matches[0]
        if step.kind == .select, let option {
            let optWant = Self.normalize(option)
            let opts = ctrl.options.filter { !$0.disabled && Self.normalize($0.text) == optWant }
            guard opts.count == 1 else { throw Refusal("“\(label)” has no single option “\(option)”.") }
        }
        return describe(ctrl, kind: step.kind, in: extracted)
    }

    func act(_ step: AutomationStep, on expected: Element) async throws {
        guard let extracted = host.automationExtracted,
              let ctrl = extracted.controls.first(where: { $0.id == expected.token }),
              ctrl.visible else {
            throw Refusal("The control is no longer there.")
        }
        let now = describe(ctrl, kind: step.kind, in: extracted)
        guard now == expected else { throw Refusal("The control changed after it was shown to you.") }
        if let refusal = now.refusal { throw Refusal(refusal) }

        switch step {
        case .fill(_, let value):
            try host.automationFill(ctrl.id, value: value)
        case .select(_, let option):
            let want = Self.normalize(option)
            guard let idx = ctrl.options.firstIndex(where: { !$0.disabled && Self.normalize($0.text) == want }) else {
                throw Refusal("Option “\(option)” is gone.")
            }
            try host.automationSelect(ctrl.id, optionIndex: idx)
        case .submit:
            try await host.automationSubmit(ctrl)
        case .click:
            try await host.automationClick(ctrl)
        default: break
        }
    }

    private func describe(_ ctrl: ExtractedWebPage.Control, kind: AutomationStep.Kind, in extracted: ExtractedWebPage) -> Element {
        let form = (ctrl.form >= 0 && extracted.forms.indices.contains(ctrl.form)) ? extracted.forms[ctrl.form] : nil
        let submits = form != nil && ctrl.submitsForm
        let isLink = ctrl.tag == "a" && URL(string: ctrl.href)?.isWebAddress == true && !ctrl.download

        var href: String? = isLink ? ctrl.href : nil
        var method: String?
        var fields: [Field] = []
        var concealed = 0, unlisted = 0
        var refusal: String?
        var formValues: [String] = []

        if (kind == .fill || kind == .select), !ctrl.secret.isEmpty {
            refusal = "“\(ctrl.label)” asks for \(ctrl.secret). Fill it in yourself."
        }
        if ctrl.disabled || (kind == .fill && ctrl.readonly) {
            refusal = refusal ?? "“\(ctrl.label)” is turned off."
        }
        if kind == .click || kind == .submit {
            if ctrl.tag == "a" && URL(string: ctrl.href)?.isWebAddress != true {
                refusal = refusal ?? "This link has an unsupported destination."
            }
            if let form, submits {
                do {
                    let submission = try form.submission(by: ctrl)
                    href = submission.url.absoluteString
                    method = submission.method
                    formValues = [ctrl.name, ctrl.value, String(submission.novalidate)]
                } catch {
                    refusal = refusal ?? error.localizedDescription
                }
            }
            let scope = form != nil ? extracted.controls.filter { $0.form == ctrl.form } : (isLink ? [] : extracted.controls)
            for f in scope where f.isField || f.type == "hidden" {
                let val = host.automationControlValue(f.id)
                let chk = host.automationControlChecked(f.id)
                let option = host.automationControlSelectedIndex(f.id)
                if submits {
                    let selected = f.options.indices.contains(option) ? f.options[option].value : ""
                    formValues += [f.name, f.type, val, String(chk), String(option), selected, String(f.disabled)]
                }
                if f.type == "hidden" {
                    if form != nil { concealed += 1 }
                    continue
                }
                if !f.secret.isEmpty && f.visible && (submits || !val.isEmpty) {
                    refusal = refusal ?? "This form asks for \(f.secret). Finish it yourself."
                }
                if !submits { continue }
                if !f.visible { concealed += 1; continue }
                let shown: String
                if f.type == "checkbox" || f.type == "radio" {
                    shown = chk ? "On" : "Off"
                } else if f.tag == "select" {
                    shown = f.options.indices.contains(option) ? f.options[option].text : ""
                } else {
                    shown = val
                }
                if fields.count >= 40 { unlisted += 1; continue }
                let fieldLabel = String((f.label.isEmpty ? (f.name.isEmpty ? "Unnamed field" : f.name) : f.label).prefix(80))
                let fieldVal = shown.count > 500 ? "\(shown.prefix(500))… (\(shown.count - 500) more characters)" : shown
                fields.append(Field(label: fieldLabel, value: fieldVal))
            }
        }
        if kind == .submit && !submits {
            refusal = refusal ?? "“\(ctrl.label)” does not submit a form."
        }
        if kind == .click && form != nil && !submits && (ctrl.tag == "button" || ["button", "reset"].contains(ctrl.type)) {
            refusal = refusal ?? "This form control is unsupported."
        }
        let role = (kind == .fill || kind == .select) ? "field" : submits ? "submit button" : isLink ? "link" : "control"
        let currentVal = kind == .fill ? host.automationControlValue(ctrl.id) : ""
        let discloses = ctrl.tag == "summary"
        return Element(
            token: ctrl.id, role: role, label: ctrl.label, hiddenLabel: ctrl.hidden_label,
            page: host.automationURL?.absoluteString ?? "", href: href,
            method: method, discloses: discloses, value: currentVal, refusal: refusal,
            fields: fields, concealed: concealed, unlisted: unlisted,
            formValues: formValues
        )
    }
}
