import SwiftUI

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255)
    }

    static let ink = Color(hex: 0x06090C)
    static let chrome = Color(hex: 0x111519)
    static let raised = Color(hex: 0x1A1F24)
    static let garnet = Color(hex: 0xFF354C)
    static let bone = Color(hex: 0xDDDAD5)
}

extension Font {
    static func gothic(_ size: CGFloat) -> Font { .custom("GrenzeGotisch-Regular", fixedSize: size) }
}

struct Artwork: View {
    let name: String
    private static let cache = NSCache<NSString, NSImage>()

    // Tab rows and new start pages ask for the same few pictures again and again.
    private var image: NSImage? {
        if let ready = Self.cache.object(forKey: name as NSString) { return ready }
        guard let image = Bundle.main.image(forResource: name) else { return nil }
        Self.cache.setObject(image, forKey: name as NSString)
        return image
    }

    var body: some View {
        if let image {
            Image(nsImage: image).resizable()
        }
    }
}

struct Tool: View {
    let icon: String
    let name: String
    var hint: String?
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled

    init(_ icon: String, _ name: String, hint: String? = nil, action: @escaping () -> Void) {
        self.icon = icon
        self.name = name
        self.hint = hint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
                .background(.white.opacity(hovered && enabled ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name).help(hint.map { "\(name) (\($0))" } ?? name)
        .onHover { hovered = $0 }
    }
}

/// A tool that runs a registered command and follows its title, shortcut and availability.
struct CommandTool: View {
    let id: String
    let icon: String
    let browser: Browser

    var body: some View {
        let command = Commands[id]
        Tool(icon, command.title(browser), hint: Commands.shortcut(for: command, in: browser.settings)?.label) { Commands.run(id, in: browser) }
            .disabled(!command.enabled(browser))
    }
}

/// The dark sheet used by the palette and every other panel.
struct PanelSurface<Content: View>: View {
    var width: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .frame(maxWidth: width)
            .background(Color.ink, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.16)))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.7), radius: 34, y: 16)
    }
}

struct PanelTitle: View {
    let text: String
    let close: () -> Void

    var body: some View {
        HStack {
            Text(text).font(.gothic(26)).foregroundStyle(Color.bone).accessibilityAddTraits(.isHeader)
            Spacer()
            Tool("xmark", "Close", hint: "⎋", action: close)
        }
        .padding(.leading, 18).padding(.trailing, 10).frame(height: 50)
    }
}

struct EmptyNote: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(detail).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 380).padding(.vertical, 34).padding(.horizontal, 20).frame(maxWidth: .infinity)
    }
}
