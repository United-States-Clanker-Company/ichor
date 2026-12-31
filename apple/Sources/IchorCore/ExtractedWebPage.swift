import Foundation

/// Output of Bloodletter's `'H'` HTML parser and extractor.
public struct ExtractedWebPage: Decodable, Sendable {
    public struct FormInfo: Decodable, Sendable, Equatable {
        public let id: Int
        public let action: String
        public let method: String
        public let target: String
        public let novalidate: Bool
        public let enctype: String?

        /// Approval and submission must agree on the effective destination.
        /// An empty extracted action means resolution failed. A missing HTML
        /// action has already resolved to the URL of the document.
        public func submission(by button: Control?) throws -> (url: URL, method: String, novalidate: Bool) {
            guard let url = URL(string: button?.formaction ?? action), url.isWebAddress else {
                throw Message("This form has an invalid destination.")
            }
            let verb = button?.formmethod ?? method
            guard verb == "GET" || verb == "POST" else {
                throw Message("Bloodletter does not support this form method.")
            }
            if verb == "POST", let type = button?.formenctype ?? enctype,
               !type.isEmpty, type != "application/x-www-form-urlencoded" {
                throw Message("Bloodletter does not support this form encoding.")
            }
            return (url, verb, novalidate || button?.formnovalidate == true)
        }
    }

    public struct SelectOption: Decodable, Sendable, Equatable {
        public let text: String
        public let value: String
        public let disabled: Bool
        public let selected: Bool
    }

    public struct Control: Decodable, Sendable, Equatable, Identifiable {
        public let id: Int
        public let tag: String
        public let type: String
        public let name: String
        public let elem_id: String
        public let label: String
        public let hidden_label: Bool
        public let placeholder: String
        public let value: String
        public let checked: Bool
        public let disabled: Bool
        public let readonly: Bool
        public let required: Bool
        public let autofocus: Bool
        public let visible: Bool
        public let form: Int
        public let formaction: String?
        public let formmethod: String?
        public let formenctype: String?
        public let formnovalidate: Bool?
        public let href: String
        public let target: String
        public let download: Bool
        public let role: String
        public let secret: String
        public let options: [SelectOption]

        public var submitsForm: Bool {
            guard form >= 0 else { return false }
            return tag == "button" && (type.isEmpty || type == "submit")
                || tag == "input" && (type == "submit" || type == "image")
        }

        public var isFormControl: Bool {
            tag == "button" || tag == "input" && type != "hidden" || tag == "textarea" || tag == "select"
        }

        public var isField: Bool {
            (tag == "input" && !["submit", "button", "image", "reset", "hidden"].contains(type)) ||
                tag == "textarea" || tag == "select"
        }

        public var isTextField: Bool {
            (tag == "input" && !["submit", "button", "image", "reset", "hidden", "checkbox", "radio", "file", "range", "color"].contains(type)) ||
                tag == "textarea"
        }
    }

    public let readable: Bool
    public let sensitive: Bool
    public let page_title: String
    public let pictures: [PageCapture.Picture]
    public let document: PageDocument
    public let full_document: PageDocument
    public let full_pictures: [PageCapture.Picture]
    public let forms: [FormInfo]
    public let controls: [Control]
    public let scripts: Int
}
