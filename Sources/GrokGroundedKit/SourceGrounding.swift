import Foundation

public enum GroundingIssue: String, Codable, Equatable, Sendable {
    case ungroundedDate
    case ungroundedAmount
    case ungroundedMerchant
    case directionOverriddenBySource
    case currencyOverriddenBySource
}

public struct GroundedResult: Equatable, Sendable {
    public let extraction: ReceiptExtraction
    public let issues: [GroundingIssue]

    public var isFullyGrounded: Bool {
        !issues.contains(.ungroundedDate)
            && !issues.contains(.ungroundedAmount)
            && !issues.contains(.ungroundedMerchant)
    }

    public init(extraction: ReceiptExtraction, issues: [GroundingIssue]) {
        self.extraction = extraction
        self.issues = issues
    }
}

/// Deterministic anti-hallucination checks against OCR / source text.
/// The model proposes; these rules decide what is safe to trust automatically.
public enum SourceGrounding {
    public enum Direction: String, Equatable, Sendable {
        case expense
        case income
    }

    /// Verifies a model's proposed extraction against the raw OCR text.
    /// Any date, amount, or merchant not grounded in the source text is cleared and flagged in `issues`.
    public static func verify(
        _ proposed: ReceiptExtraction,
        against sourceText: String,
        now: Date = Date(),
        calendar: Calendar = .current,
        allowRelativeDates: Bool = true
    ) -> GroundedResult {
        var issues: [GroundingIssue] = []

        // 1. Date grounding: never accept an invented date.
        let verifiedDate: String?
        if let groundedDay = groundedDate(
            in: sourceText,
            modelAnswer: proposed.date ?? "",
            now: now,
            calendar: calendar,
            allowRelative: allowRelativeDates
        ) {
            verifiedDate = formatISO(groundedDay, calendar: calendar)
        } else {
            verifiedDate = nil
            if proposed.date != nil {
                issues.append(.ungroundedDate)
            }
        }

        // 2. Amount grounding: must match a real two-decimal number in the source text.
        let verifiedAmount: String?
        if let amount = proposed.amount, amountAppears(amount, in: sourceText) {
            verifiedAmount = amount
        } else {
            verifiedAmount = nil
            if proposed.amount != nil {
                issues.append(.ungroundedAmount)
            }
        }

        // 3. Merchant grounding: most significant tokens must exist in source text.
        let verifiedMerchant: String?
        if let merchant = proposed.merchant, merchantAppears(merchant, in: sourceText) {
            verifiedMerchant = merchant
        } else {
            verifiedMerchant = nil
            if proposed.merchant != nil {
                issues.append(.ungroundedMerchant)
            }
        }

        // 4. Direction grounding: explicit source sign/label overrides model guess.
        let verifiedDirection: String?
        if let sourceDir = direction(in: sourceText) {
            if let modelDir = proposed.direction, modelDir != sourceDir.rawValue {
                issues.append(.directionOverriddenBySource)
            }
            verifiedDirection = sourceDir.rawValue
        } else {
            verifiedDirection = proposed.direction
        }

        // 5. Currency grounding: unambiguous currency in source text overrides model guess.
        let verifiedCurrency: String?
        if let sourceCurrency = currency(in: sourceText) {
            if let modelCurrency = proposed.currency, modelCurrency != sourceCurrency {
                issues.append(.currencyOverriddenBySource)
            }
            verifiedCurrency = sourceCurrency
        } else {
            verifiedCurrency = proposed.currency
        }

        // 6. Reference ID: prefer deterministic extraction when present.
        let verifiedRef = transactionID(in: sourceText) ?? proposed.referenceID

        let cleaned = ReceiptExtraction(
            date: verifiedDate,
            amount: verifiedAmount,
            currency: verifiedCurrency,
            merchant: verifiedMerchant,
            direction: verifiedDirection,
            referenceID: verifiedRef,
            cardLastFour: proposed.cardLastFour,
            category: proposed.category,
            evidence: proposed.evidence
        )
        return GroundedResult(extraction: cleaned, issues: issues)
    }

    // MARK: - Date grounding

    /// Returns the transaction day grounded in `text`, or `nil`.
    /// - One explicit date in `text` wins unconditionally.
    /// - Multiple explicit dates restrict the model to choosing one of them.
    /// - Relative labels ("Today" / "Yesterday") are only accepted when `allowRelative == true`.
    /// - Future dates are always rejected.
    public static func groundedDate(
        in text: String,
        modelAnswer: String,
        now: Date = Date(),
        calendar: Calendar = .current,
        allowRelative: Bool = true
    ) -> Date? {
        let today = calendar.startOfDay(for: now)
        let found = explicitDates(in: text, today: today, calendar: calendar)
        if found.count == 1 { return found[0] }
        if found.count > 1 {
            if let modelDay = isoDay(modelAnswer, calendar: calendar), found.contains(modelDay) {
                return modelDay
            }
            return nil
        }
        guard allowRelative else { return nil }
        if text.range(of: #"\byesterday\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            || text.contains("昨天") {
            return calendar.date(byAdding: .day, value: -1, to: today)
        }
        if text.range(of: #"\btoday\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            || text.contains("今天") {
            return today
        }
        return nil
    }

    // MARK: - Amount, merchant, direction, currency, reference ID

    public static func amounts(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<!\d)(\d{1,3}(?:,\d{3})+|\d+)\.(\d{2})(?!\d)"#) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]).replacingOccurrences(of: ",", with: "") }
        }
    }

    public static func amountAppears(_ amount: String, in text: String) -> Bool {
        let normalized = amount.filter { $0.isNumber || $0 == "." }
        guard !normalized.isEmpty, let wanted = Decimal(string: normalized) else { return false }
        return amounts(in: text).contains { Decimal(string: $0) == wanted }
    }

    public static func merchantAppears(_ merchant: String, in text: String) -> Bool {
        func tokens(_ source: String) -> [String] {
            source.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
        }
        let wanted = tokens(merchant).filter { word in
            word.unicodeScalars.contains { $0.value > 0x2E80 } ? word.count >= 2 : word.count >= 3
        }
        guard !wanted.isEmpty else { return false }
        let haystack = tokens(text).joined(separator: " ")
        let matched = wanted.filter { haystack.contains($0) }.count
        return Double(matched) / Double(wanted.count) >= 0.6
    }

    public static func direction(in text: String) -> Direction? {
        let money = #"(?:RM|MYR|£|GBP|€|EUR|S?\$|USD|SGD)"#
        let outCues = [
            #"(?<![\w])[-−–]\s?"# + money + #"\s?\d"#,
            #"\byou paid\b"#, #"\bpay to\b"#, #"\bpaid to\b"#, "付款给", "实付"
        ]
        let inCues = [
            #"(?<![\w])\+\s?"# + money + #"\s?\d"#,
            #"\breceived\b"#, #"\bmoney in\b"#, #"\bcredited\b"#, "收款", "转入"
        ]
        func has(_ patterns: [String]) -> Bool {
            patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
        }
        switch (has(outCues), has(inCues)) {
        case (true, false): return .expense
        case (false, true): return .income
        default: return nil
        }
    }

    public static func currency(in text: String) -> String? {
        let table: [(String, String)] = [
            ("MYR", #"(?<![A-Za-z])RM\s?[-]?\d|\bMYR\b"#),
            ("GBP", #"£|\bGBP\b"#),
            ("SGD", #"\bSGD\b|\bS\$"#),
            ("USD", #"\bUSD\b|\bUS\$"#),
            ("CNY", #"\bCNY\b|\bRMB\b"#),
            ("EUR", #"€|\bEUR\b"#)
        ]
        let found = table.filter { text.range(of: $0.1, options: .regularExpression) != nil }.map(\.0)
        return found.count == 1 ? found[0] : nil
    }

    public static func transactionID(in text: String) -> String? {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        for label in ["reference id", "transaction id", "transaction sn", "order sn"] {
            for (index, line) in lines.enumerated() {
                guard let range = line.lowercased().range(of: label) else { continue }
                let after = String(line[range.upperBound...])
                let candidates = [after, index + 1 < lines.count ? lines[index + 1] : ""]
                for candidate in candidates {
                    if let token = candidate.range(of: #"[A-Za-z0-9]{8,}"#, options: .regularExpression) {
                        return String(candidate[token]).uppercased()
                    }
                }
            }
        }
        return nil
    }

    // MARK: - Private date helpers

    private static let monthWords = #"(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)"#

    private static func monthNumber(_ word: String) -> Int? {
        let names = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        return names.firstIndex(of: String(word.lowercased().prefix(3))).map { $0 + 1 }
    }

    private static func isoDay(_ text: String, calendar: Calendar) -> Date? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return makeDay(parts[0], parts[1], parts[2], calendar: calendar)
    }

    private static func makeDay(_ year: Int, _ month: Int, _ day: Int, calendar: Calendar) -> Date? {
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: components) else { return nil }
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        return back.year == year && back.month == month && back.day == day ? date : nil
    }

    private static func formatISO(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func explicitDates(in text: String, today: Date, calendar: Calendar) -> [Date] {
        let thisYear = calendar.component(.year, from: today)
        var found: [Date] = []

        func add(_ year: Int?, _ month: Int, _ day: Int) {
            var date: Date?
            if let year {
                date = makeDay(year, month, day, calendar: calendar)
            } else {
                date = makeDay(thisYear, month, day, calendar: calendar)
                if let candidate = date, candidate > today {
                    date = makeDay(thisYear - 1, month, day, calendar: calendar)
                }
            }
            if let date, date <= today, !found.contains(date) {
                found.append(date)
            }
        }

        func matches(_ pattern: String, _ body: ([String?]) -> Void) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
            let whole = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: whole) {
                body((0..<match.numberOfRanges).map { index in
                    Range(match.range(at: index), in: text).map { String(text[$0]) }
                })
            }
        }

        matches(#"(?<!\d)(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})(?!\d)"#) { g in
            if let y = g[1].flatMap(Int.init), let m = g[2].flatMap(Int.init), let d = g[3].flatMap(Int.init) { add(y, m, d) }
        }
        matches(#"(?<![\d.])(\d{1,2})[-/.](\d{1,2})[-/.](\d{4})(?!\d)"#) { g in
            if let d = g[1].flatMap(Int.init), let m = g[2].flatMap(Int.init), let y = g[3].flatMap(Int.init) { add(y, m, d) }
        }
        matches(#"(?<![\d:])(\d{1,2})(?:st|nd|rd|th)?\s+"# + monthWords + #"\b\.?(?:,?\s+(\d{4})(?!\d))?"#) { g in
            if let d = g[1].flatMap(Int.init), let m = g[2].flatMap(monthNumber) { add(g[3].flatMap(Int.init), m, d) }
        }
        matches(#"\b"# + monthWords + #"\b\.?\s+(\d{1,2})(?:st|nd|rd|th)?(?![\d:])(?:,?\s+(\d{4})(?!\d))?"#) { g in
            if let m = g[1].flatMap(monthNumber), let d = g[2].flatMap(Int.init) { add(g[3].flatMap(Int.init), m, d) }
        }
        matches(#"(\d{4})年(\d{1,2})月(\d{1,2})日"#) { g in
            if let y = g[1].flatMap(Int.init), let m = g[2].flatMap(Int.init), let d = g[3].flatMap(Int.init) { add(y, m, d) }
        }
        matches(#"(?<![年\d])(\d{1,2})月(\d{1,2})日"#) { g in
            if let m = g[1].flatMap(Int.init), let d = g[2].flatMap(Int.init) { add(nil, m, d) }
        }
        return found
    }
}
