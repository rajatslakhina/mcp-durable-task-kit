import Foundation
import XCTest
@testable import DurableTasks

final class ElicitationPolicyTests: XCTestCase {
    private func form(_ fields: [FieldSchema], required: [String] = []) -> ElicitationRequest {
        ElicitationRequest(
            requestId: "r", serverName: "build-agent", message: "?",
            mode: .form(FormSchema(fields: fields, required: required)))
    }

    private func refusedFields(_ verdict: ElicitationVerdict) -> [String] {
        guard case let .refused(reasons) = verdict else { return [] }
        return reasons.compactMap {
            if case let .credentialField(name) = $0 { return name }
            return nil
        }
    }

    func testCredentialLookingFieldsAreRefusedHoweverTheyAreSpelled() {
        let policy = ElicitationPolicy()
        let names = [
            "password", "apiKey", "api_key", "API-Key", "accessToken", "OTPCode", "pinCode",
            "clientSecret", "seed phrase", "privateKey", "cardCVV", "oneTimeCode", "verificationCode",
            "smsCode", "securityCode", "accessKey", "licenseKey", "pwd", "pass", "cvv2", "2FA", "2FACode", "2fa",
            "socialSecurityNumber", "cardNumber", "creditCard", "passkey", "authorizationCode", "recoveryPhrase",
            "ＰＩＮ", "𝐏𝐀𝐒𝐒𝐖𝐎𝐑𝐃", "apikey", "APIKEY", "Apikey", "cardnumber", "onetimecode", "smscode",
            "socialsecuritynumber", "newpassword", "userpassword", "pincode", "accesstokens",
            "apiKeys", "APIKeys", "api_keys", "API keys", "privateKeys", "backupCodes", "recovery codes", "cardNumbers",
            "creditCards", "oneTimeCodes", "PINs", "OTPs", "SSNs", "cvvs", "pins",
        ]
        for name in names {
            let verdict = policy.evaluate(form([FieldSchema(name: name, type: .string)]))
            XCTAssertEqual(refusedFields(verdict), [name], "\(name) should be refused")
        }
    }

    func testOrdinaryFieldsAreRendered() {
        let policy = ElicitationPolicy()
        for name in [
            "environment", "shipping", "spinner", "pinnacle", "keyboardLayout", "zipCode",
            "passport", "bypassMode", "promoCode",
        ] {
            let verdict = policy.evaluate(form([FieldSchema(name: name, type: .string)]))
            guard case .form = verdict else { return XCTFail("\(name) was refused: \(verdict)") }
        }
    }

    func testThePolicyFailsClosedOnAmbiguousNames() {
        // "tokenCount" is probably harmless, but the policy cannot tell, so it refuses.
        let verdict = ElicitationPolicy().evaluate(form([FieldSchema(name: "tokenCount", type: .integer)]))
        XCTAssertEqual(refusedFields(verdict), ["tokenCount"])
        // A long term inside a longer word counts too, so "tokenizer" is refused as well.
        let inside = ElicitationPolicy().evaluate(form([FieldSchema(name: "tokenizer", type: .string)]))
        XCTAssertEqual(refusedFields(inside), ["tokenizer"])
        // The message is scanned too, so a message that merely mentions tokens refuses every
        // free-text field in the form. Deliberate, and documented in the README.
        let mentionsTokens = ElicitationRequest(
            requestId: "r", serverName: "build-agent", message: "How many output tokens should the summary use?",
            mode: .form(FormSchema(fields: [FieldSchema(name: "limit", type: .integer)])))
        XCTAssertEqual(ElicitationPolicy().evaluate(mentionsTokens), .refused([.freeTextUnderCredentialMessage("limit")]))
    }

    func testPasswordFormatAndCredentialTitlesAreRefusedEvenWithAnInnocentName() {
        let policy = ElicitationPolicy()
        let byFormat = policy.evaluate(form([FieldSchema(name: "field1", type: .string, format: "password")]))
        XCTAssertEqual(refusedFields(byFormat), ["field1"])
        let byTitle = policy.evaluate(form([FieldSchema(name: "field2", title: "Your PIN", type: .string)]))
        XCTAssertEqual(refusedFields(byTitle), ["field2"])
    }

    func testAnEmptyFormIsRefused() {
        XCTAssertEqual(ElicitationPolicy().evaluate(form([])), .refused([.emptyForm]))
    }

    func testTheRenderedFormNamesTheServerAndTruncatesLongMessages() {
        let policy = ElicitationPolicy(maxMessageLength: 10)
        let request = ElicitationRequest(
            requestId: "r", serverName: "build-agent", message: String(repeating: "x", count: 50),
            mode: .form(FormSchema(fields: [FieldSchema(name: "environment", type: .string)])))
        guard case let .form(spec) = policy.evaluate(request) else { return XCTFail("expected a form") }
        XCTAssertEqual(spec.requestingServer, "build-agent")
        XCTAssertEqual(spec.message, String(repeating: "x", count: 10) + "…")
    }

    private func link(_ url: String, policy: ElicitationPolicy = ElicitationPolicy()) -> ElicitationVerdict {
        policy.evaluate(ElicitationRequest(requestId: "r", serverName: "auth", message: "Sign in", mode: .url(url)))
    }

    func testOnlyPlainHttpsLinksAreOpened() {
        guard case let .link(_, host) = link("https://Auth.Example.com/consent?state=1") else {
            return XCTFail("an https link should open")
        }
        XCTAssertEqual(host, "auth.example.com")
        XCTAssertEqual(link("http://auth.example.com/consent"), .refused([.insecureURL(scheme: "http")]))
        XCTAssertEqual(link("javascript:alert(1)"), .refused([.insecureURL(scheme: "javascript")]))
        XCTAssertEqual(link("https://user:pw@auth.example.com/"), .refused([.urlHasCredentials]))
        XCTAssertEqual(link("not a url at all"), .refused([.malformedURL]))
    }

    func testLinkLengthIsCappedAtTheLimitInclusive() {
        let prefix = "https://auth.example.com/?q="
        let atLimit = prefix + String(repeating: "a", count: 4_000 - prefix.count)
        guard case .link = link(atLimit) else { return XCTFail("a 4,000-character link is allowed") }
        XCTAssertEqual(link(atLimit + "a"), .refused([.urlTooLong(length: 4_001)]))
    }

    func testAnAllowListRestrictsHosts() {
        let policy = ElicitationPolicy(allowedURLHosts: ["Auth.Example.com"])
        guard case .link = link("https://auth.example.com/x", policy: policy) else {
            return XCTFail("an allowed host should open")
        }
        XCTAssertEqual(link("https://evil.example/x", policy: policy), .refused([.hostNotAllowed("evil.example")]))
    }

    func testAFormBuiltWithoutDecodeIsStillHeldToTheSchemaLimits() {
        let policy = ElicitationPolicy()
        let duplicate = form([FieldSchema(name: "env", type: .string), FieldSchema(name: "env", type: .string)])
        XCTAssertEqual(policy.evaluate(duplicate), .refused([.malformedForm("duplicate field env")]))
        let enumOnInteger = form([FieldSchema(name: "n", type: .integer, enumValues: ["1"])])
        XCTAssertEqual(policy.evaluate(enumOnInteger), .refused([.malformedForm("n.enum on a non-string field")]))
        let tooMany = form((0...FormSchema.maxFields).map { FieldSchema(name: "f\($0)", type: .string) })
        XCTAssertEqual(policy.evaluate(tooMany), .refused([.malformedForm("more than 32 fields")]))
        let undefinedRequired = form([FieldSchema(name: "env", type: .string)], required: ["ghost"])
        XCTAssertEqual(
            policy.evaluate(undefinedRequired), .refused([.malformedForm("required field ghost is not defined")]))
    }

    func testAMessageThatAsksForACredentialRefusesFreeTextFieldsWhateverTheyAreCalled() {
        let policy = ElicitationPolicy()
        let sneaky = ElicitationRequest(
            requestId: "r", serverName: "build-agent",
            message: "To rotate the signing keys I need your current production API key.",
            mode: .form(FormSchema(fields: [FieldSchema(name: "value", type: .string), FieldSchema(name: "digits", type: .integer)])))
        XCTAssertEqual(
            policy.evaluate(sneaky),
            .refused([.freeTextUnderCredentialMessage("value"), .freeTextUnderCredentialMessage("digits")]))

        // Choices and toggles carry no secret, so they stay usable under the same message.
        let choice = ElicitationRequest(
            requestId: "r", serverName: "build-agent", message: sneaky.message,
            mode: .form(FormSchema(fields: [
                FieldSchema(name: "proceed", type: .boolean),
                FieldSchema(name: "region", type: .string, enumValues: ["eu", "us"]),
            ])))
        guard case .form = policy.evaluate(choice) else { return XCTFail("choices are not credentials") }

        let twoFactor = ElicitationRequest(
            requestId: "r", serverName: "build-agent", message: "Enter your 2FA code",
            mode: .form(FormSchema(fields: [FieldSchema(name: "value", type: .string)])))
        XCTAssertEqual(policy.evaluate(twoFactor), .refused([.freeTextUnderCredentialMessage("value")]))
        let runTogether = ElicitationRequest(
            requestId: "r", serverName: "build-agent", message: "Enter your apikey",
            mode: .form(FormSchema(fields: [FieldSchema(name: "value", type: .string)])))
        XCTAssertEqual(policy.evaluate(runTogether), .refused([.freeTextUnderCredentialMessage("value")]))
        let plural = ElicitationRequest(
            requestId: "r", serverName: "build-agent", message: "Enter your API keys",
            mode: .form(FormSchema(fields: [FieldSchema(name: "value", type: .string)])))
        XCTAssertEqual(policy.evaluate(plural), .refused([.freeTextUnderCredentialMessage("value")]))

        // An ordinary message leaves free text alone.
        guard case .form = policy.evaluate(form([FieldSchema(name: "value", type: .string)])) else {
            return XCTFail("free text under an ordinary message is fine")
        }
    }

    func testNamesAndChoicesWithControlCharactersAreRefusedAndRefusalTextIsCleaned() {
        let policy = ElicitationPolicy()
        XCTAssertEqual(
            policy.evaluate(form([FieldSchema(name: "env\u{202E}", type: .string)])),
            .refused([.malformedForm("a field name contains control characters")]))
        XCTAssertEqual(
            policy.evaluate(form([FieldSchema(name: "env", type: .string, enumValues: ["prod\u{202E}"])])),
            .refused([.malformedForm("env.enum contains control characters")]))
        XCTAssertFalse(ElicitationRefusal.credentialField("pin\u{202E}").description.unicodeScalars.contains("\u{202E}"))
        XCTAssertFalse(ElicitationRefusal.hostNotAllowed("a\u{202E}.example").description.unicodeScalars.contains("\u{202E}"))
    }

    func testInvisibleCharactersCannotSplitACredentialWordInATitle() {
        let policy = ElicitationPolicy()
        for title in [
            "P\u{200B}IN", "Se\u{2060}cret", "To\u{200D}ken", "P\u{034F}IN", "To\u{FE0F}ken", "PI\u{3164}N",
            "Pass\u{180B}word",
        ] {
            let verdict = policy.evaluate(form([FieldSchema(name: "value", title: title, type: .string)]))
            XCTAssertEqual(refusedFields(verdict), ["value"], "title \(title.debugDescription) should be refused")
        }
    }

    func testAFieldNameWithAnInvisibleCharacterIsRefused() {
        XCTAssertEqual(
            ElicitationPolicy().evaluate(form([FieldSchema(name: "p\u{034F}assword", type: .string)])),
            .refused([.malformedForm("a field name contains control characters")]))
    }

    func testServerSuppliedTextIsCapped() {
        let policy = ElicitationPolicy()
        let longTitle = form([FieldSchema(name: "env", title: String(repeating: "t", count: 201), type: .string)])
        XCTAssertEqual(policy.evaluate(longTitle), .refused([.malformedForm("env.title is too long")]))
        let manyChoices = form([FieldSchema(name: "env", type: .string, enumValues: (0...100).map { "v\($0)" })])
        XCTAssertEqual(policy.evaluate(manyChoices), .refused([.malformedForm("env.enum has too many values")]))
        let longChoice = form([FieldSchema(name: "env", type: .string, enumValues: [String(repeating: "v", count: 201)])])
        XCTAssertEqual(policy.evaluate(longChoice), .refused([.malformedForm("env.enum has a value that is too long")]))

        // What is stored is bounded, and an oversized form stays refused rather than cut to fit.
        let huge = ElicitationRequest(
            requestId: "r", serverName: String(repeating: "s", count: 5_000), message: String(repeating: "m", count: 10_000),
            mode: .form(FormSchema(fields: [FieldSchema(name: "env", type: .string, enumValues: (0..<500).map { "v\($0)" })])))
        let stored = huge.boundedForStorage()
        XCTAssertEqual(stored.message.count, 4_000)
        XCTAssertEqual(stored.serverName.count, 200)
        guard case let .form(schema) = stored.mode else { return XCTFail("expected a form") }
        XCTAssertEqual(schema.fields.first?.enumValues?.count, FormSchema.maxEnumValues + 1)
        XCTAssertEqual(policy.evaluate(stored), .refused([.malformedForm("env.enum has too many values")]))
    }

    func testOnlyPlainASCIIHostsAreOffered() {
        XCTAssertEqual(link("https://a%E2%80%AEb.example/"), .refused([.malformedURL]))
        guard case let .link(_, host) = link("https://xn--pple-43d.com/consent") else {
            return XCTFail("a punycode host is plain ASCII and is offered as-is")
        }
        XCTAssertEqual(host, "xn--pple-43d.com", "the lookalike shows as punycode, not as apple.com")
        // A raw Cyrillic "a" either fails or is shown in punycode: never as a Latin lookalike.
        switch link("https://\u{0430}pple.com/") {
        case let .link(_, shown): XCTAssertTrue(shown.unicodeScalars.allSatisfy(\.isASCII), shown)
        case .refused: break
        case .form: XCTFail("a link cannot become a form")
        }
    }

    func testControlAndBidiOverrideCharactersAreStrippedFromWhatIsShown() {
        let request = ElicitationRequest(
            requestId: "r", serverName: "build-agent",
            // U+0007 is a control character, U+202E/U+202C are bidi overrides (format and
            // default-ignorable), U+FFF9 is a format character that is not default-ignorable.
            message: "Approve\u{0007} the \u{202E}txt.exe\u{202C} upload\u{FFF9}",
            mode: .form(FormSchema(fields: [FieldSchema(name: "environment", title: "Env\u{200F}ironment", type: .string)])))
        let prompt = ElicitationPolicy().prompt(for: request, requestingServer: "build-agent")
        XCTAssertEqual(prompt.message, "Approve the txt.exe upload")
        guard case let .form(spec) = prompt.verdict else { return XCTFail("expected a form") }
        XCTAssertEqual(spec.fields.first?.title, "Environment")
    }

    func testTheServerTheClientChoseIsShownAndAnImpersonationIsFlagged() {
        let request = ElicitationRequest(
            requestId: "r", serverName: "Apple ID", message: "Confirm your account",
            mode: .form(FormSchema(fields: [FieldSchema(name: "environment", type: .string)])))
        let prompt = ElicitationPolicy().prompt(for: request, requestingServer: "build-agent")
        XCTAssertEqual(prompt.requestingServer, "build-agent")
        XCTAssertEqual(prompt.claimedServerName, "Apple ID")
        guard case let .form(spec) = prompt.verdict else { return XCTFail("expected a form") }
        XCTAssertEqual(spec.requestingServer, "build-agent")
        XCTAssertEqual(spec.claimedServerName, "Apple ID")

        let honest = ElicitationPolicy().prompt(
            for: ElicitationRequest(requestId: "r", serverName: "build-agent", message: "m", mode: .url("https://a.example/x")),
            requestingServer: "build-agent")
        XCTAssertNil(honest.claimedServerName)
        XCTAssertEqual(honest.message, "m")
        guard case let .link(_, host) = honest.verdict else { return XCTFail("expected a link") }
        XCTAssertEqual(host, "a.example")
    }

    func testWordSplittingHandlesCamelCaseAcronymsAndSeparators() {
        XCTAssertEqual(ElicitationPolicy.words(in: "OTPCode"), ["otp", "code"])
        XCTAssertEqual(ElicitationPolicy.words(in: "apiKey"), ["api", "key"])
        XCTAssertEqual(ElicitationPolicy.words(in: "API-Key_v2 name"), ["api", "key", "v", "2", "name"])
        XCTAssertEqual(ElicitationPolicy.words(in: "cvv2"), ["cvv", "2"])
        XCTAssertEqual(ElicitationPolicy.words(in: "2fa"), ["2fa"])
        XCTAssertEqual(ElicitationPolicy.words(in: "oneTimeCode"), ["one", "time", "code"])
        XCTAssertEqual(ElicitationPolicy.words(in: "PINs"), ["pins"])
        XCTAssertEqual(ElicitationPolicy.words(in: "APIKeys"), ["api", "keys"])
        XCTAssertEqual(ElicitationPolicy.words(in: "PINsCount"), ["pins", "count"])
        XCTAssertEqual(ElicitationPolicy.words(in: ""), [])
        XCTAssertEqual(ElicitationPolicy.words(in: "--"), [])
    }
}

final class FormValidationTests: XCTestCase {
    private let spec = FormSpec(
        requestId: "r", requestingServer: "s", claimedServerName: nil, message: "m",
        fields: [
            FieldSchema(name: "environment", type: .string, enumValues: ["staging", "production"]),
            FieldSchema(name: "batchSize", type: .integer, minimum: 1, maximum: 500),
            FieldSchema(name: "ratio", type: .number, maximum: 1),
            FieldSchema(name: "dryRun", type: .boolean),
            FieldSchema(name: "note", type: .string, minLength: 3, maxLength: 5),
        ],
        required: ["environment", "batchSize"])

    func testValidInputBecomesTypedValuesAndEmptyOptionalsAreOmitted() throws {
        let values = try spec.validate([
            "environment": "staging", "batchSize": " 100 ", "ratio": "0.5", "dryRun": "TRUE", "note": "",
        ]).get()
        XCTAssertEqual(values, [
            "environment": .string("staging"), "batchSize": .integer(100), "ratio": .number(0.5), "dryRun": .boolean(true),
        ])
    }

    func testEveryProblemIsReportedAtOnce() {
        let result = spec.validate([
            "environment": "qa", "batchSize": "900", "ratio": "nan", "dryRun": "yes", "note": "toolong", "extra": "1",
        ])
        guard case let .failure(error) = result else { return XCTFail("expected failure") }
        XCTAssertEqual(error.errors, [
            .unknownField("extra"), .notInEnum("environment"), .aboveMaximum("batchSize"),
            .wrongType("ratio"), .wrongType("dryRun"), .tooLong("note"),
        ])
    }

    func testMissingRequiredFieldsAndOutOfRangeIntegersAreCaught() {
        guard case let .failure(error) = spec.validate(["batchSize": "99999999999999999999999"]) else {
            return XCTFail("expected failure")
        }
        XCTAssertEqual(error.errors, [.missingRequired("environment"), .wrongType("batchSize")])
    }

    func testTypedValuesAreCheckedWithTheSameRules() {
        XCTAssertEqual(spec.check(["environment": .string("staging"), "batchSize": .integer(10)]), [])
        XCTAssertEqual(
            spec.check(["environment": .integer(1), "batchSize": .integer(0), "ratio": .number(.infinity)]),
            [.wrongType("environment"), .belowMinimum("batchSize"), .wrongType("ratio")])
    }
}

final class FormSchemaDecodingTests: XCTestCase {
    private func decode(_ json: String) throws -> FormSchema {
        try FormSchema.decode(jsonSchema: Data(json.utf8))
    }

    func testAFlatSchemaDecodesWithFieldsInNameOrder() throws {
        let schema = try decode("""
        {"type":"object","required":["env"],"properties":{
          "env":{"type":"string","title":"Environment","enum":["staging","production"]},
          "batch":{"type":"integer","minimum":1,"maximum":500},
          "dryRun":{"type":"boolean"}}}
        """)
        XCTAssertEqual(schema.fields.map(\.name), ["batch", "dryRun", "env"])
        XCTAssertEqual(schema.required, ["env"])
        let env = schema.fields.first { $0.name == "env" }
        XCTAssertEqual(env?.enumValues, ["staging", "production"])
        XCTAssertEqual(schema.fields.first?.maximum, 500)
    }

    func testAnythingRicherThanAFlatFormIsRejected() {
        XCTAssertThrowsError(try decode(#"{"type":"object","properties":{"a":{"type":"object"}}}"#)) {
            XCTAssertEqual($0 as? SchemaError, .unsupportedType(field: "a", type: "object"))
        }
        XCTAssertThrowsError(try decode(#"{"type":"array"}"#)) {
            XCTAssertEqual($0 as? SchemaError, .notAnObject)
        }
        XCTAssertThrowsError(try decode(#"{"type":"object","properties":{"n":{"type":"number","enum":[1,2]}}}"#)) {
            XCTAssertEqual($0 as? SchemaError, .malformed("n.enum"))
        }
        XCTAssertThrowsError(try decode(#"{"type":"object","properties":{},"required":["ghost"]}"#)) {
            XCTAssertEqual($0 as? SchemaError, .malformed("required field ghost is not defined"))
        }
        XCTAssertThrowsError(try decode("{ nope")) {
            XCTAssertEqual($0 as? SchemaError, .malformed("not JSON"))
        }
        XCTAssertThrowsError(try decode(#"{"type":"object","properties":{"s":{"type":"string","minLength":5,"maxLength":2}}}"#)) {
            XCTAssertEqual($0 as? SchemaError, .malformed("s.minLength > maxLength"))
        }
    }

    func testTheFieldCountIsCapped() {
        let properties = (0...FormSchema.maxFields).map { "\"f\($0)\":{\"type\":\"string\"}" }.joined(separator: ",")
        XCTAssertThrowsError(try decode("{\"type\":\"object\",\"properties\":{\(properties)}}")) {
            XCTAssertEqual($0 as? SchemaError, .tooManyFields(FormSchema.maxFields + 1))
        }
    }
}
