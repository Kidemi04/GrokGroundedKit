import Foundation
import GrokGroundedKit

@main
struct GrokGroundedDemo {
    static func main() async {
        let sampleOCR = """
        Payment Successful
        You Paid RM 42.80
        Merchant: Kopitiam Central
        Today, 12:29 AM
        Reference ID: RYT987654321
        """

        print("=== GrokGroundedKit CLI Demo ===\n")
        print("OCR Source Text:\n\(sampleOCR)\n")

        if let apiKey = ProcessInfo.processInfo.environment["XAI_API_KEY"], !apiKey.isEmpty {
            let model = ProcessInfo.processInfo.environment["GROK_MODEL"] ?? "grok-4"
            print("Mode: LIVE xAI Grok API (model: \(model))\n")
            let client = GrokClient(apiKey: apiKey, model: model)
            let extractor = GroundedExtractor(client: client)
            do {
                let response = try await extractor.extractAndVerify(
                    ocrText: sampleOCR,
                    allowRelativeDates: false
                )
                for (idx, result) in response.results.enumerated() {
                    print("Item #\(idx + 1) — isFullyGrounded: \(result.isFullyGrounded)")
                    print("  Verified extraction: \(result.extraction)")
                    print("  Issues: \(result.issues.map(\.rawValue))")
                }
            } catch {
                print("Grok API error: \(error)")
            }
            return
        }

        print("Mode: OFFLINE SIMULATION (set XAI_API_KEY to call live xAI Grok API)\n")
        let hallucinatedProposal = ReceiptExtraction(
            date: "2024-05-12",
            amount: "42.80",
            currency: "USD",
            merchant: "Kopitiam Central",
            direction: "income"
        )
        print("Simulated LLM Proposal (contains hallucinated date, wrong currency & direction):")
        print("  date=\(hallucinatedProposal.date ?? "nil"), amount=\(hallucinatedProposal.amount ?? "nil"), currency=\(hallucinatedProposal.currency ?? "nil"), direction=\(hallucinatedProposal.direction ?? "nil")\n")

        let result = SourceGrounding.verify(
            hallucinatedProposal,
            against: sampleOCR,
            allowRelativeDates: false
        )
        print("After SourceGrounding.verify(allowRelativeDates: false):")
        print("  isFullyGrounded: \(result.isFullyGrounded)")
        print("  date:            \(result.extraction.date ?? "nil (cleared — hallucinated)")")
        print("  amount:          \(result.extraction.amount ?? "nil")")
        print("  currency:        \(result.extraction.currency ?? "nil") (corrected from OCR)")
        print("  direction:       \(result.extraction.direction ?? "nil") (corrected from OCR)")
        print("  referenceID:     \(result.extraction.referenceID ?? "nil")")
        print("  issues:          \(result.issues.map(\.rawValue))")
    }
}
