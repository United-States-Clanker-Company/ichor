import Foundation

/// Validated output of Bloodletter's sandboxed `'H'` HTML parser and extractor.
struct ExtractedWebPage: Decodable, Sendable {
    struct PictureRef: Decodable, Sendable, Equatable {
        var src: String
        var width: Int
        var height: Int
    }

    struct FormInfo: Decodable, Sendable, Equatable {
        var id: Int
        var action: String
        var method: String
        var target: String
        var novalidate: Bool
    }

    struct SelectOption: Decodable, Sendable, Equatable {
        var text: String
        var value: String
        var disabled: Bool
        var selected: Bool
    }

    struct Control: Decodable, Sendable, Equatable, Identifiable {
        var id: Int
        var tag: String
        var type: String
        var name: String
        var elem_id: String
        var label: String
        var hidden_label: Bool
        var placeholder: String
        var value: String
        var checked: Bool
        var disabled: Bool
        var readonly: Bool
        var required: Bool
        var autofocus: Bool
        var visible: Bool
        var form: Int
        var href: String
        var target: String
        var download: Bool
        var role: String
        var secret: String
        var options: [SelectOption]

        var isField: Bool {
            (tag == "input" && !["submit", "button", "image", "reset", "hidden"].contains(type)) ||
                tag == "textarea" || tag == "select"
        }

        var isTextField: Bool {
            (tag == "input" && !["submit", "button", "image", "reset", "hidden", "checkbox", "radio", "file", "range", "color"].contains(type)) ||
                tag == "textarea"
        }
    }

    var readable: Bool
    var sensitive: Bool
    var page_title: String
    var pictures: [PictureRef]
    var document: PageDocument
    var full_document: PageDocument
    var forms: [FormInfo]
    var controls: [Control]
    var scripts: Int
}
