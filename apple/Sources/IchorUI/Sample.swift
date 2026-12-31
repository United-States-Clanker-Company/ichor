import Foundation

public enum Sample: String, CaseIterable {
    case field, solar, orbit

    public var url: URL? { Bundle.main.url(forResource: rawValue, withExtension: "html", subdirectory: "Examples") }
    public var address: String { "ichor://examples/" + rawValue + ".html" }

    public var title: String {
        switch self {
        case .field: "After the Last Train"
        case .solar: "Solar Silence"
        case .orbit: "Blue Orbit"
        }
    }
}
