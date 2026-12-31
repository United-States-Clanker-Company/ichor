import BloodletterWeb
import IchorCore
import UIKit

/// Bloodletter provides a readable flow without CSS boxes. As on Mac, the
/// interactive form follows that flow. UIKit handles actual text and menus.
final class FormFooter: UIView, UITextFieldDelegate, UITextViewDelegate {
    typealias Control = ExtractedWebPage.Control
    private weak var page: WebPage?
    let visit: UUID
    private let fields: [Control]
    private var rows: [(view: UIView, minimum: CGFloat, spacing: CGFloat)] = []
    private var checks: [Int: UIButton] = [:]
    private var choices: [Int: UIButton] = [:]
    private let failed: (String) -> Void
    private weak var document: DocumentView?
    private let truncated: Bool

    init?(page: WebPage, document: DocumentView, failed: @escaping (String) -> Void) {
        let controls = page.extracted?.controls.filter { $0.visible && $0.isFormControl } ?? []
        guard !controls.isEmpty else { return nil }
        self.page = page
        self.document = document
        self.visit = page.visit
        self.failed = failed
        // Bound the number of simultaneous native controls on an untrusted page.
        self.fields = Array(controls.prefix(128))
        truncated = fields.count != controls.count
        super.init(frame: .zero)
        overrideUserInterfaceStyle = .light
        tintColor = UIColor(red: 0.63, green: 0.08, blue: 0.19, alpha: 1)
        for field in fields {
            let name = [field.label, field.placeholder, field.name, field.elem_id].first { !$0.isEmpty } ?? field.type.capitalized
            let check = field.type == "checkbox" || field.type == "radio"
            if field.isField && !check && !name.isEmpty {
                let title = label(name + (field.required ? " *" : ""))
                title.isAccessibilityElement = false
                addRow(title, minimum: 0, spacing: 6)
            }
            let view: UIView
            if field.tag == "textarea" {
                let area = UITextView()
                area.font = .preferredFont(forTextStyle: .body)
                area.adjustsFontForContentSizeCategory = true
                area.text = page.controlValues[field.id] ?? field.value
                area.isEditable = !field.readonly && !field.disabled
                area.delegate = self
                area.layer.cornerRadius = 9
                area.layer.borderWidth = 1
                area.layer.borderColor = UIColor.systemGray3.cgColor
                area.autocorrectionType = .no
                // Return inserts a line break. Give the software keyboard
                // a way to finish editing without having to drag the page.
                let bar = UIToolbar()
                bar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak area] _ in
                    area?.resignFirstResponder()
                })]
                bar.sizeToFit()
                area.inputAccessoryView = bar
                view = area
            } else if field.isTextField {
                let input = UITextField()
                input.text = page.controlValues[field.id] ?? field.value
                input.placeholder = field.placeholder
                input.font = .preferredFont(forTextStyle: .body)
                input.adjustsFontForContentSizeCategory = true
                input.isSecureTextEntry = field.type == "password" || !field.secret.isEmpty
                input.isEnabled = !field.readonly && !field.disabled
                input.borderStyle = .roundedRect
                input.autocorrectionType = .no
                input.autocapitalizationType = .none
                input.smartQuotesType = .no
                input.smartDashesType = .no
                input.inlinePredictionType = .no
                input.spellCheckingType = .no
                switch field.type {
                case "email": input.keyboardType = .emailAddress
                case "url": input.keyboardType = .URL
                case "number": input.keyboardType = .numbersAndPunctuation
                case "tel": input.keyboardType = .phonePad
                default: break
                }
                input.returnKeyType = field.type == "search" ? .search : .go
                input.addTarget(self, action: #selector(changed(_:)), for: .editingChanged)
                input.delegate = self
                view = input
            } else if check || field.tag == "select" {
                let button = UIButton(type: .system)
                button.contentHorizontalAlignment = .leading
                button.isEnabled = !field.disabled
                if check {
                    var style = UIButton.Configuration.plain()
                    style.title = name
                    style.imagePadding = 9
                    button.configuration = style
                    button.addAction(UIAction { [weak self] _ in
                        guard let self, let page = current else { return }
                        endEditing(true)
                        page.toggleControlCheck(field.id)
                        update()
                    }, for: .touchUpInside)
                    checks[field.id] = button
                } else {
                    button.showsMenuAsPrimaryAction = true
                    button.addAction(UIAction { [weak self] _ in self?.endEditing(true) }, for: .menuActionTriggered)
                    var style = UIButton.Configuration.tinted()
                    style.image = UIImage(systemName: "chevron.up.chevron.down")
                    style.imagePlacement = .trailing
                    style.imagePadding = 10
                    button.configuration = style
                    choices[field.id] = button
                }
                view = button
            } else if !field.isField {
                let reset = field.type == "reset" && field.form >= 0
                var style: UIButton.Configuration = reset ? .gray() : .filled()
                style.title = [field.label, field.value].first { !$0.isEmpty } ?? (reset ? "Reset" : field.submitsForm ? "Submit" : "Button")
                style.cornerStyle = .medium
                let button = UIButton(configuration: style, primaryAction: UIAction { [weak self] _ in
                    guard let self else { return }
                    if reset { resetForm(field.form) } else { submit(field.form, using: field) }
                })
                button.isEnabled = !truncated && !field.disabled && (field.submitsForm || reset)
                view = button
            } else { view = label("This control needs a full web browser.") }
            view.tag = field.id
            view.accessibilityIdentifier = "form.\(field.id)"
            if field.isField { view.accessibilityLabel = name }
            addRow(view, minimum: field.tag == "textarea" ? 104 : 48)
        }
        if truncated {
            addRow(label("This form is too large for Bloodletter."), minimum: 0)
        }
        update()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func label(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.textColor = .label
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        return label
    }

    private var current: WebPage? {
        guard let page, !page.isClosed, page.visit == visit, !page.loading else { return nil }
        return page
    }

    private func addRow(_ view: UIView, minimum: CGFloat, spacing: CGFloat = 12) {
        addSubview(view)
        rows.append((view, minimum, spacing))
    }

    func fit(width: CGFloat) {
        // This column is recreated on tab switches. Measuring an attached
        // stack leaves observations in the window's constraint engine.
        let inner = min(550, max(80, width - 40))
        let available = CGSize(width: inner, height: .greatestFiniteMagnitude)
        var bottom: CGFloat = 0
        var gap: CGFloat = 14
        for row in rows {
            // Text areas scroll internally even when the initial value is long.
            let natural = row.view is UITextView ? 0 : ceil(row.view.sizeThatFits(available).height)
            row.view.frame = CGRect(x: (width - inner) / 2, y: bottom + gap,
                                    width: inner, height: max(row.minimum, natural))
            bottom = row.view.frame.maxY
            gap = row.spacing
        }
        frame = CGRect(x: 0, y: frame.minY, width: width, height: bottom + 20)
        isUserInteractionEnabled = current != nil
    }

    private func update() {
        guard let page else { return }
        for field in fields {
            if let check = checks[field.id] {
                let on = page.controlChecked[field.id] ?? field.checked
                let radio = field.type == "radio"
                let image = radio ? (on ? "largecircle.fill.circle" : "circle") : (on ? "checkmark.square.fill" : "square")
                check.configuration?.image = UIImage(systemName: image)
                check.accessibilityValue = on ? "Checked" : "Unchecked"
                check.accessibilityTraits = on ? [.button, .selected] : .button
            } else if let choice = choices[field.id] {
                let index = page.controlSelectedIndex[field.id] ?? 0
                let value = field.options.indices.contains(index) ? field.options[index].text : "Choose"
                choice.configuration?.title = value
                choice.accessibilityValue = value
                choice.menu = UIMenu(children: field.options.enumerated().map { entry, option in
                    UIAction(title: option.text, attributes: option.disabled ? .disabled : [], state: entry == index ? .on : .off) { [weak self] _ in
                        self?.current?.selectControlOption(field.id, index: entry)
                        self?.update()
                    }
                })
            }
        }
    }

    private func resetForm(_ form: Int) {
        guard let page = current else { return }
        endEditing(true)
        page.resetForm(form)
        for (input, _, _) in rows {
            guard let field = fields.first(where: { $0.id == input.tag && $0.form == form }) else { continue }
            (input as? UITextField)?.text = field.value
            (input as? UITextView)?.text = field.value
        }
        update()
    }

    private func submit(_ form: Int, using field: Control? = nil) {
        guard let page = current else { return }
        endEditing(true)
        guard !truncated else { failed("This form is too large for Bloodletter."); return }
        guard let extracted = page.extracted, extracted.forms.indices.contains(form) else {
            failed("This button needs scripting, which Bloodletter does not support.")
            return
        }
        do { try page.submitForm(form, submitControl: field) }
        catch { failed(error.localizedDescription) }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if let field = fields.first(where: { $0.id == textField.tag }) { submit(field.form) }
        return true
    }
    private func focus(_ control: UIView?) {
        guard document?.footer === self else { return }
        current?.focusedControlID = control?.tag
        document?.focusedControl = control
    }
    func textFieldDidBeginEditing(_ textField: UITextField) { focus(textField) }
    func textFieldDidEndEditing(_ textField: UITextField) { focus(nil) }
    func textViewDidBeginEditing(_ textView: UITextView) { focus(textView) }
    func textViewDidEndEditing(_ textView: UITextView) { focus(nil) }
    func textViewDidChange(_ textView: UITextView) { current?.updateControlValue(textView.tag, value: textView.text) }
    @objc private func changed(_ input: UITextField) { current?.updateControlValue(input.tag, value: input.text ?? "") }
}
