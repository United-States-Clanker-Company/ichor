import IchorMetal
import IchorUI
import UIKit

/// Keep Escape on the first responder. An input method has first refusal
/// while its candidate list is open.
final class EditorField: UITextField {
    var dismiss: (() -> Void)?
    weak var suggestions: MetalList?

    override var keyCommands: [UIKeyCommand]? {
        guard markedTextRange == nil, dismiss != nil else { return super.keyCommands }
        var commands = [
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(closeEditor)),
            UIKeyCommand(input: ".", modifierFlags: .command, action: #selector(closeEditor))
        ]
        if suggestions != nil {
            commands.append(UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(down)))
            commands.append(UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(up)))
        }
        for key in commands { key.wantsPriorityOverSystemBehavior = true }
        return (super.keyCommands ?? []) + commands
    }

    @objc private func down() { suggestions?.step(1) }
    @objc private func up() { suggestions?.step(-1) }

    @objc private func closeEditor() {
        if markedTextRange == nil { dismiss?() }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if markedTextRange == nil, presses.contains(where: { $0.key?.keyCode == .keyboardEscape }), let dismiss {
            dismiss()
            return
        }
        super.pressesBegan(presses, with: event)
    }

    override func accessibilityPerformEscape() -> Bool {
        guard let dismiss, markedTextRange == nil else { return super.accessibilityPerformEscape() }
        dismiss()
        return true
    }
}

/// Native editing supplies IME, dictation, paste and the selection loupe.
final class AddressEditor: MetalCanvas {
    let field = EditorField()
    lazy var cancel = MetalButton("address.cancel", "Cancel", in: self)
    var standalone = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        clearColor = .clear
        field.accessibilityIdentifier = "address.input"
        field.accessibilityLabel = "Search or enter an address"
        field.placeholder = "Search or enter an address"
        field.keyboardType = .webSearch
        field.returnKeyType = .go
        field.enablesReturnKeyAutomatically = true
        field.clearButtonMode = .whileEditing
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.inlinePredictionType = .no
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.textColor = UIColor(white: 0.94, alpha: 1)
        field.tintColor = UIColor(red: 1, green: 0.275, blue: 0.36, alpha: 1)
        field.keyboardAppearance = .dark
        field.adjustsFontForContentSizeCategory = true
        field.addTarget(self, action: #selector(focus), for: [.editingDidBegin, .editingDidEnd])
        addSubview(field)
        _ = cancel
    }

    @objc private func focus() { setNeedsLayout() }

    override func compose() {
        let r = CGRect(x: 0, y: 3, width: bounds.width - (standalone ? 0 : 52), height: max(1, bounds.height - 6))
        cancel.isHidden = standalone
        let size = typeSize(17, maximum: 23)
        content.addressBackground(r, focused: field.isFirstResponder, radius: 17, fill: .chrome, border: .borderSubtle)
        content.drawIcon("magnifyingglass", in: CGRect(x: r.minX + 13, y: r.midY - 10, width: 20, height: 20), color: .garnet)
        field.font = .systemFont(ofSize: size, weight: .medium)
        let placeholder = NSAttributedString(string: field.placeholder ?? "", attributes: [
            .foregroundColor: UIColor(white: traitCollection.accessibilityContrast == .high ? 0.83 : 0.65, alpha: 1)
        ])
        if field.attributedPlaceholder != placeholder { field.attributedPlaceholder = placeholder }
        field.frame = CGRect(x: r.minX + 42, y: r.minY, width: max(0, r.width - 48), height: r.height)
        if !standalone {
            cancel.frame = CGRect(x: bounds.maxX - 46, y: r.midY - 23, width: 46, height: 46)
            content.fillRect(cancel.frame, color: cancel.active ? .raised : .chrome, radius: 23)
            content.drawIcon("xmark", in: cancel.frame.insetBy(dx: 14, dy: 14), color: .bone)
        }
        accessibilityElements = standalone ? [field] : [field, cancel]
    }
}
