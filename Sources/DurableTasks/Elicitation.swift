import Foundation

/// A server pausing a task to ask the user something.
public struct ElicitationRequest: Codable, Sendable, Equatable {
    public enum Mode: Codable, Sendable, Equatable {
        /// Fill in a small flat form.
        case form(FormSchema)
        /// Open a link (for example an OAuth consent page) and come back.
        case url(String)
    }

    public var requestId: String
    /// Which server is asking. Always shown to the user next to the question.
    public var serverName: String
    public var message: String
    public var mode: Mode

    public init(requestId: String, serverName: String, message: String, mode: Mode) {
        self.requestId = requestId
        self.serverName = serverName
        self.message = message
        self.mode = mode
    }
}

public enum FieldType: String, Codable, Sendable {
    case string, number, integer, boolean
}

/// One field of a flat form. Nested objects and arrays are deliberately unsupported.
public struct FieldSchema: Codable, Sendable, Equatable {
    public var name: String
    public var title: String?
    public var type: FieldType
    public var format: String?
    public var enumValues: [String]?
    public var minLength: Int?
    public var maxLength: Int?
    public var minimum: Double?
    public var maximum: Double?

    public init(
        name: String, title: String? = nil, type: FieldType, format: String? = nil,
        enumValues: [String]? = nil, minLength: Int? = nil, maxLength: Int? = nil,
        minimum: Double? = nil, maximum: Double? = nil
    ) {
        self.name = name
        self.title = title
        self.type = type
        self.format = format
        self.enumValues = enumValues
        self.minLength = minLength
        self.maxLength = maxLength
        self.minimum = minimum
        self.maximum = maximum
    }
}

public enum SchemaError: Error, Equatable, Sendable {
    case notAnObject
    case tooManyFields(Int)
    case invalidFieldName(String)
    case unsupportedType(field: String, type: String)
    case malformed(String)
}

/// The flat form a server asks the user to fill in.
public struct FormSchema: Codable, Sendable, Equatable {
    public static let maxFields = 32
    public static let maxFieldNameLength = 64

    public var fields: [FieldSchema]
    public var required: [String]

    public init(fields: [FieldSchema], required: [String] = []) {
        self.fields = fields
        self.required = required
    }

    /// Decodes the restricted JSON Schema that elicitation uses: an object whose properties
    /// are strings (optionally an `enum` of strings), numbers, integers or booleans.
    /// Anything richer is rejected rather than half-rendered. Field order is by name, because
    /// a JSON object has no order to preserve.
    public static func decode(jsonSchema data: Data) throws -> FormSchema {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw SchemaError.malformed("not JSON")
        }
        guard let root = object as? [String: Any], (root["type"] as? String) == "object" else {
            throw SchemaError.notAnObject
        }
        let properties = root["properties"] as? [String: Any] ?? [:]
        guard properties.count <= maxFields else { throw SchemaError.tooManyFields(properties.count) }

        var fields: [FieldSchema] = []
        for name in properties.keys.sorted() {
            guard !name.isEmpty, name.count <= maxFieldNameLength else { throw SchemaError.invalidFieldName(name) }
            guard let property = properties[name] as? [String: Any] else { throw SchemaError.malformed(name) }
            let typeName = property["type"] as? String ?? ""
            guard let type = FieldType(rawValue: typeName) else {
                throw SchemaError.unsupportedType(field: name, type: typeName)
            }
            var field = FieldSchema(name: name, type: type)
            field.title = property["title"] as? String
            field.format = property["format"] as? String
            if let values = property["enum"] {
                guard type == .string, let strings = values as? [String], !strings.isEmpty else {
                    throw SchemaError.malformed("\(name).enum")
                }
                field.enumValues = strings
            }
            field.minLength = (property["minLength"] as? Int).map { max(0, $0) }
            field.maxLength = (property["maxLength"] as? Int).map { max(0, $0) }
            field.minimum = property["minimum"] as? Double
            field.maximum = property["maximum"] as? Double
            if let low = field.minLength, let high = field.maxLength, low > high {
                throw SchemaError.malformed("\(name).minLength > maxLength")
            }
            if let low = field.minimum, let high = field.maximum, low > high {
                throw SchemaError.malformed("\(name).minimum > maximum")
            }
            fields.append(field)
        }
        let required = root["required"] as? [String] ?? []
        for name in required where properties[name] == nil {
            throw SchemaError.malformed("required field \(name) is not defined")
        }
        return FormSchema(fields: fields, required: required)
    }
}

public enum FieldValue: Codable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case integer(Int)
    case boolean(Bool)
}

/// What the user decided. `decline` and `cancel` are always allowed, whatever the policy says.
public enum ElicitationAnswer: Codable, Sendable, Equatable {
    case accept([String: FieldValue])
    case decline
    case cancel
}

public enum FieldError: Equatable, Sendable {
    case missingRequired(String)
    case unknownField(String)
    case wrongType(String)
    case notInEnum(String)
    case tooShort(String)
    case tooLong(String)
    case belowMinimum(String)
    case aboveMaximum(String)
}

public struct FormValidationError: Error, Equatable, Sendable {
    public let errors: [FieldError]
}

/// Why the policy will not show a request as asked.
public enum ElicitationRefusal: Equatable, Sendable, CustomStringConvertible {
    /// A field that looks like it collects a password, token, key, PIN or similar.
    case credentialField(String)
    case emptyForm
    case malformedURL
    case insecureURL(scheme: String)
    case urlHasCredentials
    case urlTooLong(length: Int)
    case hostNotAllowed(String)

    public var description: String {
        switch self {
        case let .credentialField(name): return "field \"\(name)\" asks for a credential"
        case .emptyForm: return "the form has no fields"
        case .malformedURL: return "the link is not a valid URL"
        case let .insecureURL(scheme): return "the link uses \"\(scheme)\", not https"
        case .urlHasCredentials: return "the link embeds a user name or password"
        case let .urlTooLong(length): return "the link is \(length) characters long"
        case let .hostNotAllowed(host): return "\(host) is not an allowed host"
        }
    }
}

public enum ElicitationVerdict: Equatable, Sendable {
    case form(FormSpec)
    case link(URL, host: String)
    case refused([ElicitationRefusal])
}

/// The rules every elicitation passes before it reaches the screen.
///
/// The server decides what to ask; this policy decides what the app is willing to show.
/// It fails closed: anything that looks like a credential prompt is refused, even when the
/// name is innocent (`tokenCount`), because a phishing prompt only has to win once.
public struct ElicitationPolicy: Sendable, Equatable {
    public var maxURLLength: Int
    public var maxMessageLength: Int
    /// `nil` allows any https host.
    public var allowedURLHosts: Set<String>?

    public init(maxURLLength: Int = 4_000, maxMessageLength: Int = 1_000, allowedURLHosts: Set<String>? = nil) {
        self.maxURLLength = max(0, maxURLLength)
        self.maxMessageLength = max(1, maxMessageLength)
        self.allowedURLHosts = allowedURLHosts.map { Set($0.map { $0.lowercased() }) }
    }

    static let credentialWords: Set<String> = [
        "password", "passwd", "passcode", "passphrase", "pin", "secret", "token", "otp", "totp",
        "mfa", "2fa", "credential", "credentials", "apikey", "privatekey", "cvv", "cvc", "ssn",
        "seed", "mnemonic",
    ]

    public func evaluate(_ request: ElicitationRequest) -> ElicitationVerdict {
        switch request.mode {
        case let .form(schema):
            return evaluateForm(schema, request: request)
        case let .url(raw):
            return evaluateURL(raw)
        }
    }

    private func evaluateForm(_ schema: FormSchema, request: ElicitationRequest) -> ElicitationVerdict {
        guard !schema.fields.isEmpty else { return .refused([.emptyForm]) }
        var refusals: [ElicitationRefusal] = []
        for field in schema.fields {
            let isPasswordFormat = field.format?.lowercased() == "password"
            if isPasswordFormat || Self.looksLikeCredential(field.name) || Self.looksLikeCredential(field.title ?? "") {
                refusals.append(.credentialField(field.name))
            }
        }
        guard refusals.isEmpty else { return .refused(refusals) }
        let message = request.message.count > maxMessageLength
            ? String(request.message.prefix(maxMessageLength)) + "…"
            : request.message
        return .form(FormSpec(
            requestId: request.requestId,
            requestingServer: request.serverName,
            message: message,
            fields: schema.fields,
            required: Set(schema.required)
        ))
    }

    private func evaluateURL(_ raw: String) -> ElicitationVerdict {
        guard raw.count <= maxURLLength else { return .refused([.urlTooLong(length: raw.count)]) }
        guard let components = URLComponents(string: raw), let url = components.url else {
            return .refused([.malformedURL])
        }
        guard let scheme = components.scheme?.lowercased(), !scheme.isEmpty else { return .refused([.malformedURL]) }
        guard scheme == "https" else { return .refused([.insecureURL(scheme: scheme)]) }
        guard let host = components.host?.lowercased(), !host.isEmpty else { return .refused([.malformedURL]) }
        guard components.user == nil, components.password == nil else { return .refused([.urlHasCredentials]) }
        if let allowedURLHosts, !allowedURLHosts.contains(host) { return .refused([.hostNotAllowed(host)]) }
        return .link(url, host: host)
    }

    /// Splits `apiKey`, `api_key`, `API-Key` and `api key` into words, then checks each word
    /// and each adjacent pair (`api`+`key`, `private`+`key`) against `credentialWords`.
    static func looksLikeCredential(_ text: String) -> Bool {
        let words = words(in: text)
        if words.contains(where: credentialWords.contains) { return true }
        return zip(words, words.dropFirst()).contains { credentialWords.contains($0 + $1) }
    }

    static func words(in text: String) -> [String] {
        let characters = Array(text)
        var words: [String] = []
        var current = ""
        for index in characters.indices {
            let character = characters[index]
            guard character.isLetter || character.isNumber else {
                if !current.isEmpty { words.append(current.lowercased()); current = "" }
                continue
            }
            // A new word starts at `aB` (camelCase) and at the last capital of a run that
            // is followed by lowercase (`OTPCode` -> `otp`, `code`).
            if character.isUppercase, !current.isEmpty, index > characters.startIndex {
                let previous = characters[index - 1]
                let nextIsLower = index + 1 < characters.endIndex && characters[index + 1].isLowercase
                if previous.isLowercase || previous.isNumber || (previous.isUppercase && nextIsLower) {
                    words.append(current.lowercased())
                    current = ""
                }
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current.lowercased()) }
        return words
    }
}

/// A form the policy accepted, ready to render, with its own validator.
public struct FormSpec: Equatable, Sendable {
    public let requestId: String
    /// Shown next to the question, so the user knows which server is asking.
    public let requestingServer: String
    public let message: String
    public let fields: [FieldSchema]
    public let required: Set<String>

    /// Turns what the user typed into typed values, or says exactly what is wrong.
    /// Empty optional fields are omitted; booleans are `"true"` / `"false"`.
    public func validate(_ input: [String: String]) -> Result<[String: FieldValue], FormValidationError> {
        var values: [String: FieldValue] = [:]
        var errors: [FieldError] = []
        let known = Set(fields.map(\.name))
        for key in input.keys.sorted() where !known.contains(key) {
            errors.append(.unknownField(key))
        }
        for field in fields {
            let text = input[field.name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty {
                if required.contains(field.name) { errors.append(.missingRequired(field.name)) }
                continue
            }
            guard let value = Self.parse(text, as: field.type) else {
                errors.append(.wrongType(field.name))
                continue
            }
            let problems = Self.constraintErrors(field, value)
            if problems.isEmpty { values[field.name] = value } else { errors.append(contentsOf: problems) }
        }
        return errors.isEmpty ? .success(values) : .failure(FormValidationError(errors: errors))
    }

    /// The same rules, applied to already-typed values (used before an answer is sent).
    public func check(_ values: [String: FieldValue]) -> [FieldError] {
        var errors: [FieldError] = []
        let known = Set(fields.map(\.name))
        for key in values.keys.sorted() where !known.contains(key) {
            errors.append(.unknownField(key))
        }
        for field in fields {
            guard let value = values[field.name] else {
                if required.contains(field.name) { errors.append(.missingRequired(field.name)) }
                continue
            }
            guard Self.matches(value, field.type) else {
                errors.append(.wrongType(field.name))
                continue
            }
            errors.append(contentsOf: Self.constraintErrors(field, value))
        }
        return errors
    }

    static func parse(_ text: String, as type: FieldType) -> FieldValue? {
        switch type {
        case .string: return .string(text)
        case .integer: return Int(text).map(FieldValue.integer)
        case .number:
            guard let number = Double(text), number.isFinite else { return nil }
            return .number(number)
        case .boolean:
            switch text.lowercased() {
            case "true": return .boolean(true)
            case "false": return .boolean(false)
            default: return nil
            }
        }
    }

    static func matches(_ value: FieldValue, _ type: FieldType) -> Bool {
        switch (value, type) {
        case (.string, .string), (.integer, .integer), (.boolean, .boolean): return true
        case let (.number(number), .number): return number.isFinite
        default: return false
        }
    }

    static func constraintErrors(_ field: FieldSchema, _ value: FieldValue) -> [FieldError] {
        var errors: [FieldError] = []
        switch value {
        case let .string(text):
            if let allowed = field.enumValues, !allowed.contains(text) { errors.append(.notInEnum(field.name)) }
            if let minLength = field.minLength, text.count < minLength { errors.append(.tooShort(field.name)) }
            if let maxLength = field.maxLength, text.count > maxLength { errors.append(.tooLong(field.name)) }
        case let .integer(number):
            errors.append(contentsOf: rangeErrors(field, Double(number)))
        case let .number(number):
            errors.append(contentsOf: rangeErrors(field, number))
        case .boolean:
            break
        }
        return errors
    }

    static func rangeErrors(_ field: FieldSchema, _ number: Double) -> [FieldError] {
        var errors: [FieldError] = []
        if let minimum = field.minimum, number < minimum { errors.append(.belowMinimum(field.name)) }
        if let maximum = field.maximum, number > maximum { errors.append(.aboveMaximum(field.name)) }
        return errors
    }
}
