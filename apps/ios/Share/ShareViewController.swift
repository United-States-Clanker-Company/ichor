import Foundation
import UniformTypeIdentifiers

/// Request a typed URL. Asking a provider for raw data can fetch the link's contents.
func loadSharedLink(from items: [NSExtensionItem], completion: @escaping @Sendable (URL?) -> Void) -> Progress? {
    let sources = items.flatMap { $0.attachments ?? [] }.filter { provider in
        // NSString providers can synthesize public.url from selected text.
        // Preserve the sender's preferred representation.
        let primary = provider.registeredTypeIdentifiers.lazy.compactMap { UTType($0) }.first {
            $0.conforms(to: .url) || $0.conforms(to: .text)
        }
        return primary?.conforms(to: .url) == true
    }
    guard sources.count == 1, let source = sources.first,
          !source.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
          source.canLoadObject(ofClass: URL.self) else {
        completion(nil)
        return nil
    }
    return source.loadObject(ofClass: URL.self) { url, error in
        guard error == nil, let url, url.baseURL == nil else { return completion(nil) }
        completion(ShareInbox.validated(url.absoluteString))
    }
}

#if os(iOS)
import UIKit

/// This extension displays and queues an address. Only the containing browser
/// can choose a profile, load a website or save the resulting document.
final class ShareViewController: UIViewController {
    private let titleLabel = UILabel()
    private let address = UILabel()
    private let information = UILabel()
    private let scroll = UIScrollView()
    private let add = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    private var progress: Progress?
    private var link: URL?
    private var finished = false

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        preferredContentSize = CGSize(width: 420, height: 360)
        view.backgroundColor = UIColor(red: 0.043, green: 0.055, blue: 0.067, alpha: 1)
        let ink = UIColor(red: 0.87, green: 0.85, blue: 0.83, alpha: 1)

        for (label, style) in [(titleLabel, UIFont.TextStyle.title2), (information, .body), (address, .callout)] {
            label.numberOfLines = 0
            label.font = .preferredFont(forTextStyle: style)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = ink
        }
        titleLabel.accessibilityTraits.insert(.header)
        titleLabel.lineBreakMode = .byCharWrapping
        titleLabel.text = "Checking link…"
        address.lineBreakMode = .byCharWrapping
        address.textAlignment = .left
        address.textColor = .secondaryLabel
        address.isHidden = true

        var primary = UIButton.Configuration.filled()
        primary.title = "Add link"
        primary.baseBackgroundColor = UIColor(red: 1, green: 0.21, blue: 0.30, alpha: 1)
        primary.baseForegroundColor = .black
        primary.buttonSize = .large
        add.configuration = primary
        add.isEnabled = false
        add.addTarget(self, action: #selector(save), for: .touchUpInside)
        cancel.configuration = .plain()
        cancel.setTitle("Cancel", for: .normal)
        cancel.tintColor = ink
        cancel.addTarget(self, action: #selector(dismissRequest), for: .touchUpInside)

        let details = UIStackView(arrangedSubviews: [titleLabel, information, address])
        let actions = UIStackView(arrangedSubviews: [add, cancel])
        for stack in [details, actions] {
            stack.axis = .vertical
            stack.spacing = stack === details ? 14 : 4
            stack.translatesAutoresizingMaskIntoConstraints = false
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(details)
        view.addSubview(scroll)
        view.addSubview(actions)
        let safe = view.safeAreaLayoutGuide
        let content = scroll.contentLayoutGuide
        let addHeight = add.heightAnchor.constraint(greaterThanOrEqualToConstant: 48)
        addHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: safe.topAnchor, constant: 16),
            scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 22),
            scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -22),
            details.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            details.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            details.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            details.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            details.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            actions.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            actions.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            actions.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -4),
            addHeight,
            cancel.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        progress = loadSharedLink(from: items) { [weak self] url in
            Task { @MainActor in self?.show(url) }
        }
    }

    private func show(_ url: URL?) {
        guard !finished else { return }
        progress = nil
        link = url
        if let url {
            titleLabel.text = url.host
            let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Ichor"
            information.text = "Keep this full link on this device? Open \(name) to choose a profile and save an offline copy while connected."
            address.text = url.absoluteString
            address.isHidden = false
            add.isEnabled = true
        } else {
            titleLabel.text = "Can’t add this link"
            information.text = ShareInbox.Failure.unsupported.localizedDescription
            add.isHidden = true
            cancel.setTitle("Close", for: .normal)
        }
        UIAccessibility.post(notification: .screenChanged, argument: titleLabel)
    }

    @objc private func save() {
        guard !finished, add.isEnabled, let link else { return }
        add.isEnabled = false
        cancel.isEnabled = false
        isModalInPresentation = true
        Task {
            do {
                try await ShareInbox.shared.enqueue(link)
                finished = true
                extensionContext?.completeRequest(returningItems: nil)
            } catch {
                isModalInPresentation = false
                cancel.isEnabled = true
                add.isEnabled = true
                information.text = (error as? ShareInbox.Failure)?.localizedDescription
                    ?? "Couldn’t keep the link. Check available space and try again."
                scroll.setContentOffset(.zero, animated: false)
                UIAccessibility.post(notification: .layoutChanged, argument: information)
            }
        }
    }

    @objc private func dismissRequest() {
        guard !finished, cancel.isEnabled else { return }
        finished = true
        progress?.cancel()
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }
}
#endif
