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

    /// Longer request ids are not stored or answered (they are sent back verbatim).
    public static let maxRequestIdLength = 256
    static let storedMessageLimit = 4_000
    static let storedNameLimit = 200

    /// A copy safe to persist: server-supplied text is capped. Strings that are sent back to the
    /// server (field names, enum values) are cut just past their policy limit rather than to
    /// it, so an oversized form is still refused by `ElicitationPolicy`, never silently changed.
    /// - Parameters:
    ///   - urlLimit: one past the policy's link limit, so an oversized link stays refused
    ///     instead of being cut down to a different, acceptable URL.
    ///   - messageLimit: at least one past the policy's display limit, so the "…" marker
    ///     still appears when a message was longer than what is shown.
    func boundedForStorage(urlLimit: Int = 4_001, messageLimit: Int = storedMessageLimit) -> ElicitationRequest {
        var copy = self
        copy.serverName = String(serverName.prefix(Self.storedNameLimit))
        copy.message = String(message.prefix(max(0, messageLimit)))
        switch mode {
        case let .form(schema):
            let fields = schema.fields.prefix(FormSchema.maxFields + 1).map { field -> FieldSchema in
                var bounded = field
                bounded.name = String(field.name.prefix(FormSchema.maxFieldNameLength + 1))
                bounded.title = field.title.map { String($0.prefix(FormSchema.maxTitleLength + 1)) }
                bounded.format = field.format.map { String($0.prefix(64)) }
                bounded.enumValues = field.enumValues.map { values in
                    values.prefix(FormSchema.maxEnumValues + 1).map { String($0.prefix(FormSchema.maxEnumValueLength + 1)) }
                }
                return bounded
            }
            let required = schema.required.prefix(FormSchema.maxFields + 1).map {
                String($0.prefix(FormSchema.maxFieldNameLength + 1))
            }
            copy.mode = .form(FormSchema(fields: Array(fields), required: Array(required)))
        case let .url(raw):
            copy.mode = .url(String(raw.prefix(max(0, urlLimit))))
        }
        return copy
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
    public static let maxTitleLength = 200
    public static let maxEnumValues = 100
    public static let maxEnumValueLength = 200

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
    /// The message asks for a credential, so free-text fields (strings without an `enum`,
    /// numbers, integers) are refused whatever they are called. Choices and toggles stay.
    case freeTextUnderCredentialMessage(String)
    case emptyForm
    /// The form breaks a structural rule (`FormSchema` limits) that `FormSchema.decode`
    /// would have rejected. Re-checked here because a request can be built or decoded
    /// without going through `decode`.
    case malformedForm(String)
    case malformedURL
    case insecureURL(scheme: String)
    case urlHasCredentials
    case urlTooLong(length: Int)
    case hostNotAllowed(String)

    public var description: String {
        switch self {
        case let .credentialField(name): return "field \"\(ElicitationPolicy.clean(name))\" asks for a credential"
        case let .freeTextUnderCredentialMessage(name):
            return "the message asks for a credential, so free-text field \"\(ElicitationPolicy.clean(name))\" is not shown"
        case .emptyForm: return "the form has no fields"
        case let .malformedForm(reason): return "the form is malformed: \(ElicitationPolicy.clean(reason))"
        case .malformedURL: return "the link is not a valid URL"
        case let .insecureURL(scheme): return "the link uses \"\(scheme)\", not https"
        case .urlHasCredentials: return "the link embeds a user name or password"
        case let .urlTooLong(length): return "the link is \(length) characters long"
        case let .hostNotAllowed(host): return "\(ElicitationPolicy.clean(host)) is not an allowed host"
        }
    }
}

public enum ElicitationVerdict: Equatable, Sendable {
    case form(FormSpec)
    case link(URL, host: String)
    case refused([ElicitationRefusal])
}

/// Everything the UI needs to show a question: who is asking, the cleaned message, and the
/// policy's verdict. Built by `TaskRegistry.prompt(for:)`.
public struct ElicitationPrompt: Equatable, Sendable {
    /// The server the *client* started the task with. This is the name to show.
    public let requestingServer: String
    /// The name the request claimed for itself, when it differs from `requestingServer`.
    /// A mismatch is worth showing as a warning: the server is describing itself as someone else.
    public let claimedServerName: String?
    /// The request's message with control and bidirectional-override characters removed,
    /// truncated to `ElicitationPolicy.maxMessageLength`.
    public let message: String
    public let verdict: ElicitationVerdict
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

    /// Words that are a credential on their own.
    static let credentialWords: Set<String> = [
        "password", "passwd", "pwd", "pass", "passcode", "passphrase", "pin", "secret", "token",
        "otp", "totp", "hotp", "mfa", "2fa", "credential", "credentials", "cvv", "cvc", "ssn",
        "seed", "mnemonic", "passkey",
    ]

    /// Credentials spelled as two or three words (`apiKey`, `oneTimeCode`, `smsCode`).
    static let credentialPhrases: Set<String> = [
        "apikey", "privatekey", "accesskey", "secretkey", "signingkey", "licensekey", "authkey",
        "securitycode", "verificationcode", "smscode", "authcode", "recoverycode", "backupcode",
        "resetcode", "onetimecode", "onetimepassword", "2fa", "authorizationcode", "cardnumber", "pincode",
        "creditcard", "recoveryphrase", "socialsecuritynumber",
    ]

    /// Terms long and specific enough to refuse even inside a longer word.
    static let containedCredentialTerms: Set<String> = credentialPhrases.union([
        "password", "passwd", "passcode", "passphrase", "secret", "token", "credential", "mnemonic", "passkey",
    ])

    /// Evaluates a request. Pass the server name the client started the task with as
    /// `requestingServer`; the name inside the request is the server's own claim and is only
    /// used when nothing better is known.
    public func evaluate(_ request: ElicitationRequest, requestingServer: String? = nil) -> ElicitationVerdict {
        switch request.mode {
        case let .form(schema):
            return evaluateForm(schema, request: request, requestingServer: requestingServer ?? request.serverName)
        case let .url(raw):
            return evaluateURL(raw)
        }
    }

    /// The prompt to show for a request on a task the client started against `requestingServer`.
    public func prompt(for request: ElicitationRequest, requestingServer: String) -> ElicitationPrompt {
        let claimed = Self.clean(request.serverName)
        return ElicitationPrompt(
            requestingServer: requestingServer,
            claimedServerName: claimed == requestingServer ? nil : claimed,
            message: displayMessage(request.message),
            verdict: evaluate(request, requestingServer: requestingServer))
    }

    func displayMessage(_ raw: String) -> String {
        let cleaned = Self.clean(raw)
        return cleaned.count > maxMessageLength ? String(cleaned.prefix(maxMessageLength)) + "…" : cleaned
    }

    /// Removes control characters (`Cc`), format characters (`Cf`, which includes the
    /// bidirectional overrides used to make text read differently from how it is stored) and
    /// every other default-ignorable code point (combining grapheme joiner, variation
    /// selectors, Hangul fillers…): characters that render as nothing but can split a word.
    static func clean(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.properties.isDefaultIgnorableCodePoint { continue }
            switch scalar.properties.generalCategory {
            case .control, .format: continue
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    private func evaluateForm(_ schema: FormSchema, request: ElicitationRequest, requestingServer: String) -> ElicitationVerdict {
        guard !schema.fields.isEmpty else { return .refused([.emptyForm]) }
        if let problem = Self.structuralProblem(schema) { return .refused([.malformedForm(problem)]) }
        var refusals: [ElicitationRefusal] = []
        for field in schema.fields {
            let isPasswordFormat = field.format?.lowercased() == "password"
            if isPasswordFormat || Self.looksLikeCredential(field.name) || Self.looksLikeCredential(field.title ?? "") {
                refusals.append(.credentialField(field.name))
            }
        }
        // The field names can be innocent while the message asks for the secret
        // ("I need your production API key" over a field called `value`).
        let messageAsksForCredential = Self.looksLikeCredential(request.message)
        if messageAsksForCredential {
            for field in schema.fields where Self.isFreeText(field) && !refusals.contains(.credentialField(field.name)) {
                refusals.append(.freeTextUnderCredentialMessage(field.name))
            }
        }
        guard refusals.isEmpty else { return .refused(refusals) }
        let claimed = Self.clean(request.serverName)
        let fields = schema.fields.map { field -> FieldSchema in
            var copy = field
            copy.title = field.title.map(Self.clean)
            return copy
        }
        return .form(FormSpec(
            requestId: request.requestId,
            requestingServer: requestingServer,
            claimedServerName: claimed == requestingServer ? nil : claimed,
            message: displayMessage(request.message),
            fields: fields,
            required: Set(schema.required)
        ))
    }

    static func isFreeText(_ field: FieldSchema) -> Bool {
        switch field.type {
        case .string: return field.enumValues == nil
        case .number, .integer: return true
        case .boolean: return false
        }
    }

    /// The `FormSchema.decode` rules, applied to a schema however it was built, plus one more:
    /// names and enum values are sent back to the server as typed, so they cannot be cleaned
    /// for display; one that contains control or format characters is refused instead.
    static func structuralProblem(_ schema: FormSchema) -> String? {
        guard schema.fields.count <= FormSchema.maxFields else { return "more than \(FormSchema.maxFields) fields" }
        var seen = Set<String>()
        for field in schema.fields {
            guard !field.name.isEmpty, field.name.count <= FormSchema.maxFieldNameLength else {
                return "invalid field name"
            }
            guard seen.insert(field.name).inserted else { return "duplicate field \(field.name)" }
            guard clean(field.name) == field.name else { return "a field name contains control characters" }
            if let title = field.title, title.count > FormSchema.maxTitleLength { return "\(field.name).title is too long" }
            if let values = field.enumValues {
                guard values.count <= FormSchema.maxEnumValues else { return "\(field.name).enum has too many values" }
                guard values.allSatisfy({ $0.count <= FormSchema.maxEnumValueLength }) else {
                    return "\(field.name).enum has a value that is too long"
                }
            }
            if let values = field.enumValues, values.contains(where: { clean($0) != $0 }) {
                return "\(field.name).enum contains control characters"
            }
            if field.enumValues != nil, field.type != .string { return "\(field.name).enum on a non-string field" }
            if let values = field.enumValues, values.isEmpty { return "\(field.name).enum is empty" }
            if let low = field.minLength, let high = field.maxLength, low > high { return "\(field.name).minLength > maxLength" }
            if let low = field.minimum, let high = field.maximum, !(low <= high) { return "\(field.name).minimum > maximum" }
        }
        for name in schema.required where !seen.contains(name) {
            return "required field \(name) is not defined"
        }
        return nil
    }

    private func evaluateURL(_ raw: String) -> ElicitationVerdict {
        guard raw.count <= maxURLLength else { return .refused([.urlTooLong(length: raw.count)]) }
        guard let components = URLComponents(string: raw), let url = components.url else {
            return .refused([.malformedURL])
        }
        guard let scheme = components.scheme?.lowercased(), !scheme.isEmpty else { return .refused([.malformedURL]) }
        guard scheme == "https" else { return .refused([.insecureURL(scheme: scheme)]) }
        // The host as it goes on the wire: an internationalized name in punycode (`xn--…`), so a
        // lookalike letter shows up as `xn--` instead of passing for Latin. Anything else that
        // is not ASCII letters, digits, '-' or '.' (a percent-encoded host, which could carry a
        // bidi override) is refused.
        guard let host = components.encodedHost?.lowercased(), !host.isEmpty,
              host.unicodeScalars.allSatisfy(Self.isPlainHostScalar)
        else { return .refused([.malformedURL]) }
        guard components.user == nil, components.password == nil else { return .refused([.urlHasCredentials]) }
        if let allowedURLHosts, !allowedURLHosts.contains(host) { return .refused([.hostNotAllowed(host)]) }
        return .link(url, host: host)
    }

    static func isPlainHostScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "0"..."9", "-", ".": return true
        default: return false
        }
    }

    /// Splits `apiKey`, `api_key`, `API-Key`, `api key` and `cvv2` into words, then checks
    /// each word against `credentialWords` and each run of two or three adjacent words
    /// (`api`+`key`, `one`+`time`+`code`) against `credentialPhrases`.
    static func looksLikeCredential(_ text: String) -> Bool {
        // Invisible characters are removed first, then compatibility forms are folded
        // (full-width `ＰＩＮ`, mathematical `𝐏𝐀𝐒𝐒𝐖𝐎𝐑𝐃` -> plain Latin) before words are split.
        let cleaned = clean(text)
        let prepared = cleaned.precomposedStringWithCompatibilityMapping
        let words = words(in: prepared)
        for word in words {
            // Short words (`pin`, `pass`, `otp`) count only on their own (or as a plural:
            // `pins`, `otps`), or `spinner` and `passport` would be refused.
            if credentialWords.contains(word) || credentialWords.contains(singular(word)) { return true }
        }
        // Every listed phrase and long, specific term counts anywhere inside one word or a run
        // of two or three adjacent words, so `apikey`, `apiKeys`, "API keys", `backupCodes` and
        // `newpassword` all count. Plurals are covered because the terms are singular prefixes.
        for length in 1...3 where words.count >= length {
            for start in 0...(words.count - length) {
                let joined = words[start..<(start + length)].joined()
                if containedCredentialTerms.contains(where: { joined.contains($0) }) { return true }
            }
        }
        return false
    }

    /// `pins` -> `pin`, `otps` -> `otp`. Only one trailing `s`, and only on words longer than
    /// three letters, so `pass` and `ssn` are left alone.
    static func singular(_ word: String) -> String {
        guard word.count > 3, word.hasSuffix("s") else { return word }
        return String(word.dropLast())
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
            if !current.isEmpty, index > characters.startIndex {
                let previous = characters[index - 1]
                let nextIsLower = index + 1 < characters.endIndex && characters[index + 1].isLowercase
                // `PINs`, `OTPs`: a single lowercase `s` that ends the word is a plural of the
                // capital run, not the start of a new word.
                let nextIsPluralS = index + 1 < characters.endIndex && characters[index + 1] == "s"
                    && (index + 2 >= characters.endIndex || !characters[index + 2].isLowercase)
                // A new word starts at `aB` (camelCase), at the last capital of a run followed
                // by lowercase (`OTPCode` -> `otp`, `code`), and where digits follow letters
                // (`cvv2` -> `cvv`, `2`; `2fa` stays whole).
                let camel = character.isUppercase
                    && (previous.isLowercase || previous.isNumber || (previous.isUppercase && nextIsLower && !nextIsPluralS))
                let letterToDigit = character.isNumber && previous.isLetter
                if camel || letterToDigit {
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
    /// The server the client started the task with (when evaluated through the registry),
    /// so the user knows which server is asking.
    public let requestingServer: String
    /// What the request claimed to be, when that differs from `requestingServer`.
    public let claimedServerName: String?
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
