import Foundation

public struct GroundedExtractionResponse: Equatable, Sendable {
    public let model: String
    public let results: [GroundedResult]
    public let usage: GrokUsage
}

/// End-to-end pipeline: sends OCR text (and optional image) to Grok, parses strict JSON output,
/// and runs deterministic `SourceGrounding` verification on every extracted item.
public struct GroundedExtractor: Sendable {
    public let client: GrokClient

    public init(client: GrokClient) {
        self.client = client
    }

    public func extractAndVerify(
        ocrText: String,
        image: ImageAttachment? = nil,
        now: Date = Date(),
        calendar: Calendar = .current,
        allowRelativeDates: Bool = true
    ) async throws -> GroundedExtractionResponse {
        let raw = try await client.extract(ExtractionRequest(ocrText: ocrText, image: image))
        let verified = raw.items.map { item in
            SourceGrounding.verify(
                item,
                against: ocrText,
                now: now,
                calendar: calendar,
                allowRelativeDates: allowRelativeDates
            )
        }
        return GroundedExtractionResponse(model: raw.model, results: verified, usage: raw.usage)
    }
}
