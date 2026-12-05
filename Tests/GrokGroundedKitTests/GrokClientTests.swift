import Foundation
import XCTest
@testable import GrokGroundedKit

final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [(Data, Int, [String: String], GrokError?)] = []
    private var recorded: [URLRequest] = []

    func enqueue(
        json: [String: Any],
        status: Int = 200,
        headers: [String: String] = [:]
    ) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        lock.lock()
        queue.append((data, status, headers, nil))
        lock.unlock()
    }

    func enqueue(error: GrokError) {
        lock.lock()
        queue.append((Data(), 0, [:], error))
        lock.unlock()
    }

    func requests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let next: (Data, Int, [String: String], GrokError?)? = lock.withLock {
            recorded.append(request)
            return queue.isEmpty ? nil : queue.removeFirst()
        }

        guard let next else { throw GrokError.invalidResponse }
        if let error = next.3 { throw error }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.x.ai/v1")!,
            statusCode: next.1,
            httpVersion: "HTTP/1.1",
            headerFields: next.2
        )!
        return (next.0, response)
    }
}

final class GrokClientTests: XCTestCase {
    func testModelsEndpointSendsBearerAuthAndParsesModalities() async throws {
        let transport = MockHTTPTransport()
        transport.enqueue(json: [
            "data": [[
                "id": "grok-4",
                "context_window": 256000,
                "max_output_tokens": 16384,
                "input_modalities": ["text", "image"]
            ]]
        ])

        let client = GrokClient(apiKey: "xai-test-key", model: "grok-4", transport: transport)
        let models = try await client.models()

        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models[0].id, "grok-4")
        XCTAssertEqual(models[0].supportsImages, true)
        let req = try XCTUnwrap(transport.requests().first)
        XCTAssertEqual(req.httpMethod, "GET")
        XCTAssertEqual(req.url?.absoluteString, "https://api.x.ai/v1/models")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer xai-test-key")
    }

    func testMultimodalExtractionUsesStrictJSONSchemaAndImageURL() async throws {
        let transport = MockHTTPTransport()
        let content = """
        {"items":[{
          "date":"2026-11-17",
          "amount":"24.50",
          "currency":"USD",
          "merchant":"Blue Bottle Coffee",
          "direction":"expense",
          "referenceID":"TXN99887766",
          "cardLastFour":"4242",
          "category":"dining",
          "evidence":"You paid USD 24.50"
        }]}
        """
        transport.enqueue(json: [
            "model": "grok-4",
            "choices": [[
                "message": ["content": content],
                "finish_reason": "stop"
            ]],
            "usage": ["prompt_tokens": 120, "completion_tokens": 60, "total_tokens": 180]
        ])

        let client = GrokClient(apiKey: "xai-test-key", model: "grok-4", transport: transport)
        let response = try await client.extract(ExtractionRequest(
            ocrText: "You paid USD 24.50 to Blue Bottle Coffee on 17 Nov 2026",
            image: ImageAttachment(data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
        ))

        XCTAssertEqual(response.model, "grok-4")
        XCTAssertEqual(response.items.count, 1)
        XCTAssertEqual(response.items[0].merchant, "Blue Bottle Coffee")
        XCTAssertEqual(response.items[0].cardLastFour, "4242")
        XCTAssertEqual(response.usage.totalTokens, 180)

        let req = try XCTUnwrap(transport.requests().last)
        XCTAssertEqual(req.url?.absoluteString, "https://api.x.ai/v1/chat/completions")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
        let format = try XCTUnwrap(body["response_format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "json_schema")
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let parts = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(parts[0]["type"] as? String, "text")
        XCTAssertEqual(parts[1]["type"] as? String, "image_url")
    }

    func testErrorMappingForAuthRateLimitAndTruncation() async throws {
        let transport = MockHTTPTransport()
        let client = GrokClient(apiKey: "xai-test-key", model: "grok-4", transport: transport)

        transport.enqueue(json: ["error": ["message": "invalid key"]], status: 401)
        do {
            _ = try await client.models()
            XCTFail("Expected unauthorized error")
        } catch {
            XCTAssertEqual(error as? GrokError, .unauthorized)
        }

        transport.enqueue(json: ["error": ["message": "slow down"]], status: 429, headers: ["Retry-After": "12"])
        do {
            _ = try await client.chat(ChatRequest(systemPrompt: "s", userPrompt: "u"))
            XCTFail("Expected rateLimited error")
        } catch {
            XCTAssertEqual(error as? GrokError, .rateLimited(retryAfterSeconds: 12))
        }

        transport.enqueue(json: [
            "choices": [["message": ["content": ""], "finish_reason": "length"]]
        ])
        do {
            _ = try await client.extract(ExtractionRequest(ocrText: "receipt"))
            XCTFail("Expected truncated error")
        } catch {
            XCTAssertEqual(error as? GrokError, .truncated)
        }
    }

    func testCardLastFourRejectsNonFourASCIIDigits() {
        XCTAssertEqual(ReceiptExtraction(cardLastFour: "1234").cardLastFour, "1234")
        XCTAssertEqual(ReceiptExtraction(cardLastFour: " 5678 ").cardLastFour, "5678")
        XCTAssertNil(ReceiptExtraction(cardLastFour: "12a4").cardLastFour)
        XCTAssertNil(ReceiptExtraction(cardLastFour: "12345").cardLastFour)
        XCTAssertNil(ReceiptExtraction(cardLastFour: "").cardLastFour)
    }
}
