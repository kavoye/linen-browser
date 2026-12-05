// SPDX-FileCopyrightText: 2026 Kavoye
// SPDX-License-Identifier: Apache-2.0

import Foundation

nonisolated enum PageIdentifiers {
    // swiftlint:disable:next force_try
    private static let nationalInsurance = try! NSRegularExpression(
        pattern: #"\b[A-CEGHJ-PR-TW-Z][A-CEGHJ-NPR-TW-Z] ?\d{2} ?\d{2} ?\d{2} ?[A-D]\b"#)
    // swiftlint:disable:next force_try
    private static let socialSecurity = try! NSRegularExpression(pattern: #"\b\d{3}-\d{2}-\d{4}\b"#)
    // swiftlint:disable:next force_try
    private static let cardNumber = try! NSRegularExpression(pattern: #"\b\d(?:[ -]?\d){12,18}\b"#)

    static func hidden(in text: String) -> String {
        var result = text
        for expression in [nationalInsurance, socialSecurity] {
            result = expression.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "[hidden ID number]")
        }
        let matches = cardNumber.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result), passesLuhn(result[range].filter(\.isNumber)) else { continue }
            result.replaceSubrange(range, with: "[hidden card number]")
        }
        return result
    }

    static func passesLuhn(_ digits: String) -> Bool {
        var sum = 0
        for (index, character) in digits.reversed().enumerated() {
            guard var digit = character.wholeNumberValue else { return false }
            if index % 2 == 1 {
                digit *= 2
                if digit > 9 {
                    digit -= 9
                }
            }
            sum += digit
        }
        return sum % 10 == 0
    }
}
