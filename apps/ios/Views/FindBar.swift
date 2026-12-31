import IchorCore
import IchorMetal
import IchorUI
import UIKit

final class FindBar: MetalCanvas, UITextFieldDelegate {
    let editor = AddressEditor(frame: .zero)
    let count = UILabel()
    lazy var previous = MetalButton("find.previous", "Previous match", in: self)
    lazy var nextMatch = MetalButton("find.next", "Next match", in: self)
    lazy var done = MetalButton("find.done", "Done", in: self)
    var find: ((String, Int) -> Void)?
    var end: (() -> Void)?
    var field: UITextField { editor.field }

    override init(frame: CGRect) {
        super.init(frame: frame)
        editor.standalone = true
        editor.field.dismiss = { [weak self] in self?.end?() }
        field.accessibilityIdentifier = "find.input"
        field.accessibilityLabel = "Find on page"
        field.placeholder = "Find"
        field.returnKeyType = .search
        field.clearButtonMode = .never
        field.keyboardType = .default
        field.delegate = self
        field.addTarget(self, action: #selector(changed), for: .editingChanged)
        addSubview(editor)
        count.font = .preferredFont(forTextStyle: .caption1)
        count.textColor = .lightGray
        count.accessibilityIdentifier = "find.count"
        addSubview(count)
        previous.action = { [weak self] in self?.advance(-1) }
        nextMatch.action = { [weak self] in self?.advance(1) }
        done.action = { [weak self] in self?.end?() }
        clearColor = .nightPaper
    }

    func show(_ result: PageFindResult?) {
        if let result {
            if let matches = result.count {
                count.text = matches == 0 ? "None" : "\(result.current)/\(matches)" + (result.capped ? "+" : "")
            } else { count.text = result.found ? "Found" : "None" }
        } else { count.text = nil }
        count.sizeToFit()
        setNeedsLayout()
    }

    @objc private func changed() { advance(0) }
    func advance(_ step: Int) { find?(field.text ?? "", step) }
    func textFieldShouldReturn(_ textField: UITextField) -> Bool { advance(1); return false }

    override func compose() {
        let x = min(740, bounds.width - 20)
        let left = (bounds.width - x) / 2
        var right = bounds.width - left
        for (item, symbol) in [(done, "xmark"), (nextMatch, "chevron.down"), (previous, "chevron.up")] {
            right -= 44
            item.frame = CGRect(x: right, y: bounds.midY - 22, width: 44, height: 44)
            content.toolButton(symbol, in: item.frame, inset: 13, highlighted: item.active)
        }
        let w = min(68, count.bounds.width)
        count.frame = CGRect(x: right - w - 2, y: bounds.midY - 13, width: w, height: 26)
        editor.frame = CGRect(x: left, y: bounds.midY - 25, width: max(80, count.frame.minX - left - 8), height: 50)
        accessibilityElements = [editor, count, previous, nextMatch, done]
        content.fillRect(CGRect(x: 0, y: 0, width: bounds.width, height: 1 / scale), color: .borderSubtle)
    }
}
