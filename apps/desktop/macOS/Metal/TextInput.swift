import AppKit
import CoreGraphics
import Foundation

/// Unified Metal-rendered text field model supporting selection, word navigation, clipboard,
/// password masking, placeholder text, and full macOS IME marked-text composition.
@MainActor final class MetalTextField {
    let id: String
    var text: String
    var placeholder: String
    var isSecure: Bool
    var fontRole: GlyphAtlas.ChromeFontRole
    var fontSize: CGFloat
    var textColor: RGBA
    var placeholderColor: RGBA
    var selectionRange: NSRange // UTF-16 range
    var markedRange: NSRange = NSRange(location: NSNotFound, length: 0)
    var scrollX: CGFloat = 0
    var lastFrame: CGRect = .zero
    var onChange: ((String) -> Void)?
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onArrow: ((Int) -> Bool)? // +1 down, -1 up; return true if handled
    var onTab: ((Bool) -> Bool)? // true = shift-tab

    init(id: String, text: String = "", placeholder: String = "", isSecure: Bool = false,
         role: GlyphAtlas.ChromeFontRole = .regular, size: CGFloat = 14,
         color: RGBA = .white, placeholderColor: RGBA = .secondary) {
        self.id = id
        self.text = text
        self.placeholder = placeholder
        self.isSecure = isSecure
        self.fontRole = role
        self.fontSize = size
        self.textColor = color
        self.placeholderColor = placeholderColor
        self.selectionRange = NSRange(location: (text as NSString).length, length: 0)
    }

    var displayText: String {
        isSecure ? String(repeating: "•", count: text.count) : text
    }

    var utf16Length: Int { (text as NSString).length }

    func setText(_ next: String, selectAll: Bool = false) {
        text = next
        markedRange = NSRange(location: NSNotFound, length: 0)
        let len = utf16Length
        selectionRange = selectAll ? NSRange(location: 0, length: len) : NSRange(location: len, length: 0)
    }

    func selectAll() {
        selectionRange = NSRange(location: 0, length: utf16Length)
    }

    func replace(_ range: NSRange, with replacement: String) {
        let ns = text as NSString
        let loc = min(max(0, range.location), ns.length)
        let len = min(max(0, range.length), ns.length - loc)
        let updated = ns.replacingCharacters(in: NSRange(location: loc, length: len), with: replacement)
        text = updated
        let newLoc = loc + (replacement as NSString).length
        selectionRange = NSRange(location: newLoc, length: 0)
        markedRange = NSRange(location: NSNotFound, length: 0)
        onChange?(text)
    }

    func insertText(_ string: String, replacementRange: NSRange = NSRange(location: NSNotFound, length: 0)) {
        let target: NSRange
        if replacementRange.location != NSNotFound {
            target = replacementRange
        } else if markedRange.location != NSNotFound {
            target = markedRange
        } else {
            target = selectionRange
        }
        replace(target, with: string)
    }

    func setMarkedText(_ string: String, selectedRange: NSRange, replacementRange: NSRange) {
        let target: NSRange
        if replacementRange.location != NSNotFound {
            target = replacementRange
        } else if markedRange.location != NSNotFound {
            target = markedRange
        } else {
            target = selectionRange
        }
        let ns = text as NSString
        let loc = min(max(0, target.location), ns.length)
        let len = min(max(0, target.length), ns.length - loc)
        text = ns.replacingCharacters(in: NSRange(location: loc, length: len), with: string)
        let repLen = (string as NSString).length
        if repLen > 0 {
            markedRange = NSRange(location: loc, length: repLen)
            selectionRange = NSRange(location: loc + min(selectedRange.location, repLen),
                                     length: min(selectedRange.length, repLen - min(selectedRange.location, repLen)))
        } else {
            markedRange = NSRange(location: NSNotFound, length: 0)
            selectionRange = NSRange(location: loc, length: 0)
        }
        onChange?(text)
    }

    func unmarkText() {
        markedRange = NSRange(location: NSNotFound, length: 0)
    }

    func deleteBackward() {
        if selectionRange.length > 0 {
            replace(selectionRange, with: "")
        } else if selectionRange.location > 0 {
            let ns = text as NSString
            let composed = ns.rangeOfComposedCharacterSequence(at: selectionRange.location - 1)
            replace(composed, with: "")
        }
    }

    func deleteForward() {
        if selectionRange.length > 0 {
            replace(selectionRange, with: "")
        } else if selectionRange.location < utf16Length {
            let ns = text as NSString
            let composed = ns.rangeOfComposedCharacterSequence(at: selectionRange.location)
            replace(composed, with: "")
        }
    }

    func moveLeft(extending: Bool = false) {
        if !extending && selectionRange.length > 0 {
            selectionRange = NSRange(location: selectionRange.location, length: 0)
            return
        }
        let pos = max(0, selectionRange.location - 1)
        if extending {
            let end = NSMaxRange(selectionRange)
            selectionRange = NSRange(location: pos, length: end - pos)
        } else {
            selectionRange = NSRange(location: pos, length: 0)
        }
    }

    func moveRight(extending: Bool = false) {
        if !extending && selectionRange.length > 0 {
            selectionRange = NSRange(location: NSMaxRange(selectionRange), length: 0)
            return
        }
        let end = min(utf16Length, NSMaxRange(selectionRange) + 1)
        if extending {
            selectionRange = NSRange(location: selectionRange.location, length: end - selectionRange.location)
        } else {
            selectionRange = NSRange(location: end, length: 0)
        }
    }

    func moveToBeginning(extending: Bool = false) {
        if extending {
            selectionRange = NSRange(location: 0, length: NSMaxRange(selectionRange))
        } else {
            selectionRange = NSRange(location: 0, length: 0)
        }
    }

    func moveToEnd(extending: Bool = false) {
        let len = utf16Length
        if extending {
            selectionRange = NSRange(location: selectionRange.location, length: len - selectionRange.location)
        } else {
            selectionRange = NSRange(location: len, length: 0)
        }
    }

    func copyToPasteboard() {
        guard !isSecure, selectionRange.length > 0 else { return }
        let s = (text as NSString).substring(with: selectionRange)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func cutToPasteboard() {
        guard !isSecure, selectionRange.length > 0 else { return }
        copyToPasteboard()
        replace(selectionRange, with: "")
    }

    func pasteFromPasteboard() {
        guard let str = NSPasteboard.general.string(forType: .string) else { return }
        let clean = str.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
        insertText(clean)
    }

    func click(at point: CGPoint, clickCount: Int) {
        if clickCount >= 2 {
            selectAll()
            return
        }
        let localX = point.x - lastFrame.minX + scrollX
        let idx = RetainedLayer.charIndex(in: displayText, atX: localX, role: fontRole, size: fontSize)
        selectionRange = NSRange(location: idx, length: 0)
        markedRange = NSRange(location: NSNotFound, length: 0)
    }

    func caretScreenRect(in view: NSView) -> CGRect {
        let x = RetainedLayer.caretX(in: displayText, utf16Offset: NSMaxRange(selectionRange), role: fontRole, size: fontSize)
        let pt = CGPoint(x: lastFrame.minX + x - scrollX, y: lastFrame.minY)
        let inView = NSRect(x: pt.x, y: view.isFlipped ? pt.y : view.bounds.height - pt.y - lastFrame.height,
                            width: 2, height: lastFrame.height)
        let inWindow = view.convert(inView, to: nil)
        return view.window?.convertToScreen(inWindow) ?? inWindow
    }

    /// Draws text, selection highlight, IME marked underline, and caret directly into a Metal `RetainedLayer`.
    func draw(into layer: RetainedLayer, frame: CGRect, focused: Bool, caretVisible: Bool = true) {
        lastFrame = frame
        let shown = displayText
        let metrics = RetainedLayer.measureText(shown.isEmpty ? "Mg" : shown, role: fontRole, size: fontSize)
        let textY = frame.minY + (frame.height - metrics.height) * 0.5

        // Keep caret visible inside horizontal scroll window
        let caretOffset = RetainedLayer.caretX(in: shown, utf16Offset: NSMaxRange(selectionRange), role: fontRole, size: fontSize)
        if !focused {
            scrollX = 0
        } else if caretOffset - scrollX > frame.width - 4 {
            scrollX = caretOffset - frame.width + 8
        } else if caretOffset - scrollX < 0 {
            scrollX = max(0, caretOffset - 8)
        }

        if focused && selectionRange.length > 0 {
            let x0 = RetainedLayer.caretX(in: shown, utf16Offset: selectionRange.location, role: fontRole, size: fontSize) - scrollX
            let x1 = RetainedLayer.caretX(in: shown, utf16Offset: NSMaxRange(selectionRange), role: fontRole, size: fontSize) - scrollX
            let selRect = CGRect(x: max(frame.minX, frame.minX + x0), y: textY - 1,
                                 width: min(frame.maxX, frame.minX + x1) - max(frame.minX, frame.minX + x0),
                                 height: metrics.height + 2)
            if selRect.width > 0 {
                layer.fillRect(selRect, color: RGBA.garnet.opacity(0.35), radius: 3)
            }
        }

        if focused && markedRange.location != NSNotFound && markedRange.length > 0 {
            let x0 = RetainedLayer.caretX(in: shown, utf16Offset: markedRange.location, role: fontRole, size: fontSize) - scrollX
            let x1 = RetainedLayer.caretX(in: shown, utf16Offset: NSMaxRange(markedRange), role: fontRole, size: fontSize) - scrollX
            let uRect = CGRect(x: frame.minX + x0, y: textY + metrics.height + 1, width: max(2, x1 - x0), height: 1.5)
            layer.fillRect(uRect, color: RGBA.garnet)
        }

        if shown.isEmpty {
            layer.drawText(placeholder, at: CGPoint(x: frame.minX, y: textY), role: fontRole, size: fontSize,
                           color: placeholderColor, maxWidth: frame.width)
        } else {
            layer.drawText(shown, at: CGPoint(x: frame.minX - scrollX, y: textY), role: fontRole, size: fontSize,
                           color: textColor, maxWidth: focused ? nil : frame.width)
        }

        if focused && caretVisible && selectionRange.length == 0 {
            let cx = frame.minX + caretOffset - scrollX
            if cx >= frame.minX - 1 && cx <= frame.maxX + 1 {
                layer.fillRect(CGRect(x: cx, y: textY - 1, width: 1.5, height: metrics.height + 2), color: RGBA.garnet)
            }
        }
    }
}
