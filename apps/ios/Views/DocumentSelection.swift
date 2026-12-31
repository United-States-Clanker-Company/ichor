import IchorCore
import IchorReader
import UIKit

private final class Position: UITextPosition {
    let index: Int
    init(_ index: Int) { self.index = index }
}

private final class TextRange: UITextRange {
    let range: NSRange
    init(_ range: NSRange) { self.range = range }
    override var start: UITextPosition { Position(range.location) }
    override var end: UITextPosition { Position(NSMaxRange(range)) }
    override var isEmpty: Bool { range.length == 0 }
}

private final class SelectionRect: UITextSelectionRect {
    let box: CGRect, first: Bool, last: Bool
    init(_ box: CGRect, first: Bool, last: Bool) {
        self.box = box
        self.first = first
        self.last = last
    }
    override var rect: CGRect { box }
    override var containsStart: Bool { first }
    override var containsEnd: Bool { last }
    override var writingDirection: NSWritingDirection { .leftToRight }
    override var isVertical: Bool { false }
}

/// UIKit exposes a UITextInput as a single text view even when its own
/// accessibilityElements are populated. Expose the document's semantic children
/// from the container instead. Allocate them only when accessibility is queried.
final class DocumentTextArea: UIView {
    let input = DocumentSelection()
    private var document: PageDocument?
    private var elements: [Any]?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        input.accessibilityElementsHidden = true
        input.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        input.frame = bounds
        addSubview(input)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setDocument(_ page: PageDocument?, geometry: DocumentGeometry?, preserveSelection: Bool) {
        document = page
        input.replace(geometry, preserveSelection: preserveSelection)
        elements = nil
    }

    override var accessibilityElements: [Any]? {
        get {
            if elements == nil, let document { elements = input.accessibleText(document, in: self) }
            return elements
        }
        set { elements = newValue }
    }
}

/// A transparent interaction surface in document coordinates. UIKit owns its
/// selection gestures, handles, magnifier and edit menu. The text and all
/// positions come directly from Bloodletter, without a second text layout.
final class DocumentSelection: UIView, UITextInput {
    var openLink: ((URL) -> Void)?
    var share: ((String, CGRect) -> Void)?
    var bottomInset: CGFloat = 0
    private(set) var geometry: DocumentGeometry?
    private var words: NSString = ""
    private var selection: NSRange?
    private var generation = UUID()
    private let interaction = UITextInteraction(for: .nonEditable)
    weak var inputDelegate: (any UITextInputDelegate)?
    lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    var markedTextStyle: [NSAttributedString.Key: Any]?
    var markedTextRange: UITextRange? { nil }
    var hasText: Bool { words.length > 0 }
    var isEditable: Bool { false }
    override var canBecomeFirstResponder: Bool { hasText }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        accessibilityIdentifier = "reader-text"
        tintColor = UIColor(red: 1, green: 0.43, blue: 0.51, alpha: 1)
        interaction.textInput = self
        addInteraction(interaction)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(activateLink(_:))))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func replace(_ next: DocumentGeometry?, preserveSelection: Bool) {
        generation = UUID()
        let keep = preserveSelection && next?.text == (words as String)
        if !keep { _ = resignFirstResponder() }
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        geometry = next
        words = (next?.text ?? "") as NSString
        if !keep { selection = nil }
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        setSelection(nil)
        return true
    }

    @objc private func activateLink(_ linkTap: UITapGestureRecognizer) {
        guard selection == nil || selection?.length == 0 else { setSelection(nil); return }
        let point = linkTap.location(in: self)
        guard let piece = geometry?.nearest(to: point)?.piece,
              piece.frame.insetBy(dx: -6, dy: -8).contains(point), let link = piece.link,
              let url = URL(string: link), url.isWebAddress else { return }
        openLink?(url)
    }

    private var all: NSRange { NSRange(location: 0, length: words.length) }
    private func index(_ position: UITextPosition) -> Int {
        min(words.length, max(0, (position as? Position)?.index ?? 0))
    }
    private func bounds(_ range: UITextRange) -> NSRange {
        let a = index(range.start), b = index(range.end)
        return NSRange(location: min(a, b), length: abs(b - a))
    }
    private func setSelection(_ range: NSRange?) {
        guard range != selection else { return }
        inputDelegate?.selectionWillChange(self)
        selection = range
        inputDelegate?.selectionDidChange(self)
    }

    var selectedTextRange: UITextRange? {
        get { selection.map(TextRange.init) }
        set { selection = newValue.map(bounds) }
    }
    var beginningOfDocument: UITextPosition { Position(0) }
    var endOfDocument: UITextPosition { Position(words.length) }

    // UITextInput includes editing operations even for noneditable documents.
    func insertText(_ text: String) {}
    func deleteBackward() {}
    func replace(_ range: UITextRange, withText text: String) {}
    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {}
    func unmarkText() {}
    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}
    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection { .leftToRight }
    func text(in range: UITextRange) -> String? { words.substring(with: bounds(range)) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        let a = index(fromPosition), b = index(toPosition)
        return TextRange(NSRange(location: min(a, b), length: abs(b - a)))
    }
    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        let i = index(position)
        guard offset >= -i, offset <= words.length - i else { return nil }
        return Position(i + offset)
    }
    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .up, .down:
            let caret = caretRect(for: position)
            let y = caret.midY + caret.height * CGFloat(offset) * (direction == .up ? -1 : 1)
            return closestPosition(to: CGPoint(x: caret.midX, y: y))
        case .left where offset != .min: return self.position(from: position, offset: -offset)
        default: return self.position(from: position, offset: offset)
        }
    }
    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let a = index(position), b = index(other)
        return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }
    func offset(from: UITextPosition, to: UITextPosition) -> Int { index(to) - index(from) }
    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        direction == .left || direction == .up ? range.start : range.end
    }
    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        let i = index(position) - (direction == .left || direction == .up ? 1 : 0)
        guard i >= 0, i < words.length else { return nil }
        return TextRange(words.rangeOfComposedCharacterSequence(at: i))
    }

    var unobscuredContentRect: CGRect {
        guard let scroll = superview?.superview as? UIScrollView else { return bounds }
        return scroll.convert(scroll.bounds.inset(by: UIEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)), to: self)
    }
    func firstRect(for range: UITextRange) -> CGRect {
        let selection = bounds(range)
        for part in geometry?.fragments(in: selection) ?? [] {
            if let box = part.rect(for: selection) { return box }
        }
        return caretRect(for: range.start)
    }
    func caretRect(for position: UITextPosition) -> CGRect {
        geometry?.caret(at: index(position)) ?? .zero
    }
    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        let selection = bounds(range)
        guard let parts = geometry?.fragments(in: selection) else { return [] }
        return parts.indices.compactMap { i in
            guard let rect = parts[i].rect(for: selection) else { return nil }
            return SelectionRect(rect, first: i == parts.startIndex, last: i + 1 == parts.endIndex)
        }
    }
    func closestPosition(to point: CGPoint) -> UITextPosition? {
        geometry?.closestPosition(to: point).map(Position.init)
    }
    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let i = geometry?.closestPosition(to: point) else { return nil }
        return Position(min(index(range.end), max(index(range.start), i)))
    }
    func characterRange(at point: CGPoint) -> UITextRange? {
        guard let i = geometry?.closestPosition(to: point), hasText else { return nil }
        return TextRange(words.rangeOfComposedCharacterSequence(at: min(i, words.length - 1)))
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(copy(_:)) { return (selection?.length ?? 0) > 0 }
        if action == #selector(selectAll(_:)) { return hasText && selection != all }
        return false
    }
    override func copy(_ sender: Any?) {
        guard let selection, selection.length > 0 else { return }
        copyText(selection)
    }
    override func selectAll(_ sender: Any?) { setSelection(all) }
    private func copyText(_ range: NSRange) {
        UIPasteboard.general.setItems([["public.utf8-plain-text": words.substring(with: range)]], options: [.localOnly: true])
    }
    func editMenu(for textRange: UITextRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard share != nil, !textRange.isEmpty else { return nil }
        let action = UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { [weak self, generation] _ in
            guard let self, self.generation == generation, let selection, selection.length > 0 else { return }
            let region = unobscuredContentRect
            let source = geometry?.fragments(in: selection).first(where: { $0.piece.frame.intersects(region) })?.piece.frame
            share?(words.substring(with: selection), source ?? region)
        }
        return UIMenu(children: suggestedActions + [action])
    }

    func accessibleText(_ document: PageDocument, in container: UIView) -> [UIAccessibilityElement] {
        guard let geometry else { return [] }
        let headings = Set(document.blocksInOrder.filter { $0.kind == .heading }.map(\.id)).union(["title"])
        var elements = [UIAccessibilityElement]()
        var index = 0
        let parts = geometry.fragments
        while index < parts.count {
            let start = index
            let first = parts[index], piece = first.piece
            var box = piece.frame
            var range = first.range
            index += 1
            // Keep links individually actionable, and split long paragraphs at
            // line boundaries so focus can scroll the spoken text into view.
            while index < parts.count {
                let next = parts[index]
                guard next.piece.block == piece.block, next.piece.link == piece.link,
                      piece.picture == nil, next.piece.picture == nil,
                      box.union(next.piece.frame).height < 240 else { break }
                box = box.union(next.piece.frame)
                range = NSUnionRange(range, next.range)
                index += 1
            }
            let label = words.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            let element = AccessibleText(accessibilityContainer: container)
            element.accessibilityIdentifier = "document.\(piece.block).\(first.range.location)"
            element.accessibilityLabel = label
            element.accessibilityLanguage = document.language
            element.accessibilityFrameInContainerSpace = box
            element.accessibilityTraits = headings.contains(piece.block) ? [.header, .staticText] : .staticText
            if piece.picture != nil { element.accessibilityTraits = .image }
            if let link = piece.link, let url = URL(string: link), url.isWebAddress {
                element.accessibilityTraits = .link
                element.accessibilityHint = url.host
                if index > start + 1 { element.linkRuns = parts[start..<index].map(\.piece.frame) }
                element.activate = { [weak self, generation] in
                    guard let self, self.generation == generation, let openLink else { return false }
                    openLink(url)
                    return true
                }
            }
            element.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "Copy text") { [weak self, generation] _ in
                    guard let self, self.generation == generation else { return false }
                    copyText(range)
                    return true
                },
                UIAccessibilityCustomAction(name: "Select text") { [weak self, generation] _ in
                    guard let self, self.generation == generation, becomeFirstResponder() else { return false }
                    setSelection(range)
                    return true
                }
            ]
            elements.append(element)
        }
        return elements
    }
}

private final class AccessibleText: UIAccessibilityElement {
    var activate: (() -> Bool)?
    var linkRuns: [CGRect] = []
    override func accessibilityActivate() -> Bool { activate?() ?? false }

    // A wrapped link's bounding box can have unrelated text at its center.
    // Use a visible run, converted after any scroll or window movement.
    override var accessibilityActivationPoint: CGPoint {
        get {
            guard !linkRuns.isEmpty, let area = accessibilityContainer as? DocumentTextArea else {
                return super.accessibilityActivationPoint
            }
            let visible = area.input.unobscuredContentRect
            var best = CGRect.null
            for run in linkRuns {
                let part = run.intersection(visible)
                if !part.isEmpty, part.width * part.height > best.width * best.height { best = part }
            }
            guard !best.isNull else { return super.accessibilityActivationPoint }
            let rect = UIAccessibility.convertToScreenCoordinates(best, in: area)
            return CGPoint(x: rect.midX, y: rect.midY)
        }
        set { super.accessibilityActivationPoint = newValue }
    }

    override func accessibilityElementDidBecomeFocused() {
        super.accessibilityElementDidBecomeFocused()
        guard let area = accessibilityContainer as? DocumentTextArea, let scroll = area.superview as? UIScrollView else { return }
        var rect = area.convert(accessibilityFrameInContainerSpace, to: scroll)
        rect.size.height += area.input.bottomInset
        if !scroll.bounds.contains(rect) {
            scroll.scrollRectToVisible(rect, animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }
}
