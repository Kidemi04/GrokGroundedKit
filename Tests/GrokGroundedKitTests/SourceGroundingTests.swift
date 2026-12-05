import Foundation
import XCTest
@testable import GrokGroundedKit

final class SourceGroundingTests: XCTestCase {
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d))!
    }

    func testHallucinatedDateIsClearedWhenScreenshotOnlyShowsRelativeLabelAndImportsDisallowRelative() {
        let ocr = """
        Payment Successful
        You Paid RM 42.80
        Merchant: Kopitiam Central
        Today, 12:29 AM
        Reference ID: RYT987654321
        """
        let proposed = ReceiptExtraction(
            date: "2024-05-12", // Hallucinated past date
            amount: "42.80",
            currency: "MYR",
            merchant: "Kopitiam Central",
            direction: "expense"
        )

        let result = SourceGrounding.verify(
            proposed,
            against: ocr,
            now: day(2026, 11, 20),
            calendar: calendar,
            allowRelativeDates: false
        )

        XCTAssertNil(result.extraction.date)
        XCTAssertTrue(result.issues.contains(.ungroundedDate))
        XCTAssertFalse(result.isFullyGrounded)
        XCTAssertEqual(result.extraction.amount, "42.80")
        XCTAssertEqual(result.extraction.referenceID, "RYT987654321")
    }

    func testExplicitDateInOCRAlwaysOverridesHallucinatedModelDate() {
        let ocr = """
        Receipt
        17 Nov 2026
        Paid to ACME Books
        -USD 19.99
        """
        let proposed = ReceiptExtraction(
            date: "2025-01-01",
            amount: "19.99",
            currency: "EUR",      // Wrong currency
            merchant: "ACME Books",
            direction: "income"   // Wrong direction
        )

        let result = SourceGrounding.verify(
            proposed,
            against: ocr,
            now: day(2026, 11, 20),
            calendar: calendar
        )

        XCTAssertEqual(result.extraction.date, "2026-11-17")
        XCTAssertEqual(result.extraction.currency, "USD")
        XCTAssertEqual(result.extraction.direction, "expense")
        XCTAssertTrue(result.issues.contains(.currencyOverriddenBySource))
        XCTAssertTrue(result.issues.contains(.directionOverriddenBySource))
        XCTAssertTrue(result.isFullyGrounded)
    }

    func testHallucinatedAmountAndMerchantAreFlaggedAndCleared() {
        let ocr = """
        18 Nov 2026
        You Paid GBP 12.50
        Corner Bakery London
        """
        let proposed = ReceiptExtraction(
            date: "2026-11-18",
            amount: "99.00",
            currency: "GBP",
            merchant: "Completely Invented Store",
            direction: "expense"
        )

        let result = SourceGrounding.verify(
            proposed,
            against: ocr,
            now: day(2026, 11, 20),
            calendar: calendar
        )

        XCTAssertNil(result.extraction.amount)
        XCTAssertNil(result.extraction.merchant)
        XCTAssertEqual(Set(result.issues), [.ungroundedAmount, .ungroundedMerchant])
        XCTAssertFalse(result.isFullyGrounded)
    }

    func testMultipleDatesRestrictModelToChoosingOnePresentInOCR() {
        let ocr = "Order Date: 2026-11-10\nPosted Date: 2026-11-12\nTotal: USD 35.00"

        let validPick = SourceGrounding.groundedDate(
            in: ocr,
            modelAnswer: "2026-11-12",
            now: day(2026, 11, 20),
            calendar: calendar
        )
        XCTAssertEqual(validPick, day(2026, 11, 12))

        let inventedPick = SourceGrounding.groundedDate(
            in: ocr,
            modelAnswer: "2026-11-11",
            now: day(2026, 11, 20),
            calendar: calendar
        )
        XCTAssertNil(inventedPick)
    }

    func testEndToEndGroundedExtractorWithMockGrokClient() async throws {
        let transport = MockHTTPTransport()
        let modelJSON = """
        {"items":[{
          "date":"2026-11-19",
          "amount":"18.40",
          "currency":"SGD",
          "merchant":"Toast Box",
          "direction":"expense",
          "referenceID":null,
          "cardLastFour":"8812",
          "category":"dining",
          "evidence":"Paid S$ 18.40"
        }]}
        """
        transport.enqueue(json: [
            "model": "grok-4",
            "choices": [["message": ["content": modelJSON], "finish_reason": "stop"]],
            "usage": ["prompt_tokens": 90, "completion_tokens": 45, "total_tokens": 135]
        ])

        let client = GrokClient(apiKey: "xai-test-key", model: "grok-4", transport: transport)
        let extractor = GroundedExtractor(client: client)
        let ocr = """
        19 Nov 2026
        You Paid S$ 18.40
        Toast Box Marina
        Transaction ID: TXN20261119A
        """

        let response = try await extractor.extractAndVerify(
            ocrText: ocr,
            now: day(2026, 11, 20),
            calendar: calendar
        )

        XCTAssertEqual(response.results.count, 1)
        let item = response.results[0]
        XCTAssertTrue(item.isFullyGrounded)
        XCTAssertTrue(item.issues.isEmpty)
        XCTAssertEqual(item.extraction.date, "2026-11-19")
        XCTAssertEqual(item.extraction.amount, "18.40")
        XCTAssertEqual(item.extraction.currency, "SGD")
        XCTAssertEqual(item.extraction.referenceID, "TXN20261119A")
        XCTAssertEqual(item.extraction.cardLastFour, "8812")
    }
}
