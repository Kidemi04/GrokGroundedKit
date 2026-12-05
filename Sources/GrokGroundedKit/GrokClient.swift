import Foundation

public enum GrokError: Error, Equatable, Sendable {
    case missingAPIKey
    case unauthorized
    case rateLimited(retryAfterSeconds: Int?)
    case server(status: Int, message: String?)
    case timeout
    case network
    case invalidResponse
    case truncated
    case refused
    case malformedJSON
    case unsupportedCapability
}

public struct GrokUsage: Codable, Equatable, Sendable {
    public let promptTokens: Int?
    public let completionTokens: Int?
    public let totalTokens: Int?

    public init(promptTokens: Int?, completionTokens: Int?, totalTokens: Int?) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens
    }
}

public struct GrokModelInfo: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let contextWindow: Int?
    public let maxOutputTokens: Int?
    public let supportsImages: Bool?

    public init(
        id: String,
        contextWindow: Int? = nil,
        maxOutputTokens: Int? = nil,
        supportsImages: Bool? = nil
    ) {
        self.id = id
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
        self.supportsImages = supportsImages
    }
}

public struct ImageAttachment: Equatable, Sendable {
    public let data: Data
    public let mimeType: String

    public init(data: Data, mimeType: String = "image/jpeg") {
        self.data = data
        self.mimeType = mimeType
    }

    public var dataURL: String {
        "data:\(mimeType);base64,\(data.base64EncodedString())"
    }
}

public struct ExtractionRequest: Sendable {
    public let systemPrompt: String
    public let ocrText: String
    public let image: ImageAttachment?
    public let maxTokens: Int

    public init(
        systemPrompt: String = ExtractionSchema.defaultSystemPrompt,
        ocrText: String,
        image: ImageAttachment? = nil,
        maxTokens: Int = 4_096
    ) {
        self.systemPrompt = systemPrompt
        self.ocrText = ocrText
        self.image = image
        self.maxTokens = maxTokens
    }
}

public struct ExtractionResponse: Equatable, Sendable {
    public let model: String
    public let items: [ReceiptExtraction]
    public let usage: GrokUsage
    public let rawJSON: String
}

public struct ChatRequest: Sendable {
    public let systemPrompt: String
    public let userPrompt: String
    public let maxTokens: Int
    public let temperature: Double

    public init(
        systemPrompt: String,
        userPrompt: String,
        maxTokens: Int = 2_048,
        temperature: Double = 0.3
    ) {
        self.systemPrompt = systemPrompt
        self.userPrompt = userPrompt
        self.maxTokens = maxTokens
        self.temperature = temperature
    }
}

public struct ChatResponse: Equatable, Sendable {
    public let model: String
    public let text: String
    public let usage: GrokUsage
}

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw GrokError.invalidResponse }
            return (data, http)
        } catch let error as URLError where error.code == .timedOut {
            throw GrokError.timeout
        } catch let error as GrokError {
            throw error
        } catch {
            throw GrokError.network
        }
    }
}

/// Lightweight, zero-dependency Swift client for the xAI / Grok API (`https://api.x.ai/v1`).
public struct GrokClient: Sendable {
    public let model: String
    public let baseURL: URL
    public let supportsImages: Bool
    private let apiKey: String
    private let transport: any HTTPTransport

    public init(
        apiKey: String,
        model: String,
        baseURL: URL = URL(string: "https://api.x.ai/v1")!,
        supportsImages: Bool = true,
        transport: any HTTPTransport = URLSessionTransport()
    ) {
        self.apiKey = apiKey
        self.model = model
        self.baseURL = baseURL
        self.supportsImages = supportsImages
        self.transport = transport
    }

    public func models() async throws -> [GrokModelInfo] {
        guard !apiKey.isEmpty else { throw GrokError.missingAPIKey }
        var request = URLRequest(url: baseURL.appendingPathComponent("models"))
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let data = try await execute(request)
        guard let decoded = try? JSONDecoder().decode(ModelsEnvelope.self, from: data) else {
            throw GrokError.invalidResponse
        }
        return decoded.data.map { item in
            let modalities = item.inputModalities ?? []
            return GrokModelInfo(
                id: item.id,
                contextWindow: item.contextWindow,
                maxOutputTokens: item.maxOutputTokens,
                supportsImages: modalities.isEmpty ? nil : modalities.contains("image")
            )
        }
    }

    public func extract(_ request: ExtractionRequest) async throws -> ExtractionResponse {
        guard !apiKey.isEmpty else { throw GrokError.missingAPIKey }
        if request.image != nil, !supportsImages {
            throw GrokError.unsupportedCapability
        }

        let userContent: Any
        if let image = request.image {
            userContent = [
                ["type": "text", "text": request.ocrText],
                ["type": "image_url", "image_url": ["url": image.dataURL, "detail": "high"]]
            ]
        } else {
            userContent = request.ocrText
        }

        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": request.systemPrompt],
                ["role": "user", "content": userContent]
            ],
            "max_tokens": request.maxTokens,
            "temperature": 0,
            "stream": false,
            "response_format": [
                "type": "json_schema",
                "json_schema": [
                    "name": ExtractionSchema.schemaName,
                    "strict": true,
                    "schema": ExtractionSchema.objectSchema
                ]
            ]
        ]

        var urlRequest = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await execute(urlRequest)
        let (decodedModel, content, usage) = try decodeChatChoice(from: data)
        let items = try ExtractionSchema.parse(content)
        return ExtractionResponse(model: decodedModel, items: items, usage: usage, rawJSON: content)
    }

    public func chat(_ request: ChatRequest) async throws -> ChatResponse {
        guard !apiKey.isEmpty else { throw GrokError.missingAPIKey }
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": request.systemPrompt],
                ["role": "user", "content": request.userPrompt]
            ],
            "max_tokens": request.maxTokens,
            "temperature": request.temperature,
            "stream": false
        ]

        var urlRequest = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await execute(urlRequest)
        let (decodedModel, content, usage) = try decodeChatChoice(from: data)
        return ChatResponse(model: decodedModel, text: content, usage: usage)
    }

    public func streamChat(
        _ request: ChatRequest,
        onDelta: @escaping @Sendable (String) async -> Void
    ) async throws -> ChatResponse {
        guard !apiKey.isEmpty else { throw GrokError.missingAPIKey }
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": request.systemPrompt],
                ["role": "user", "content": request.userPrompt]
            ],
            "max_tokens": request.maxTokens,
            "temperature": request.temperature,
            "stream": true
        ]

        var urlRequest = URLRequest(url: baseURL.appendingPathComponent("chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw GrokError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            var errorBody = Data()
            for try await byte in bytes {
                errorBody.append(byte)
                if errorBody.count > 4_096 { break }
            }
            throw mapHTTPError(status: http.statusCode, headers: http, body: errorBody)
        }

        var accumulated = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data),
                  let choice = chunk.choices?.first else { continue }
            if choice.finishReason == "content_filter" { throw GrokError.refused }
            if let piece = choice.delta?.content, !piece.isEmpty {
                accumulated += piece
                await onDelta(piece)
            }
        }
        guard !accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GrokError.invalidResponse
        }
        return ChatResponse(
            model: model,
            text: accumulated,
            usage: GrokUsage(promptTokens: nil, completionTokens: nil, totalTokens: nil)
        )
    }

    private func execute(_ request: URLRequest) async throws -> Data {
        let (data, http) = try await transport.send(request)
        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPError(status: http.statusCode, headers: http, body: data)
        }
        return data
    }

    private func mapHTTPError(status: Int, headers: HTTPURLResponse, body: Data) -> GrokError {
        switch status {
        case 401, 403:
            return .unauthorized
        case 429:
            let retry = headers.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
            return .rateLimited(retryAfterSeconds: retry)
        default:
            let message = (try? JSONDecoder().decode(APIErrorEnvelope.self, from: body))?.error?.message
            return .server(status: status, message: message)
        }
    }

    private func decodeChatChoice(from data: Data) throws -> (String, String, GrokUsage) {
        guard let decoded = try? JSONDecoder().decode(ChatEnvelope.self, from: data),
              let choice = decoded.choices.first else {
            throw GrokError.invalidResponse
        }
        switch choice.finishReason {
        case "length": throw GrokError.truncated
        case "content_filter": throw GrokError.refused
        default: break
        }
        if choice.message.refusal != nil { throw GrokError.refused }
        guard let content = choice.message.content,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GrokError.invalidResponse
        }
        let usage = GrokUsage(
            promptTokens: decoded.usage?.promptTokens,
            completionTokens: decoded.usage?.completionTokens,
            totalTokens: decoded.usage?.totalTokens
        )
        return (decoded.model ?? model, content, usage)
    }
}

private struct ModelsEnvelope: Decodable {
    let data: [ModelRecord]
}

private struct ModelRecord: Decodable {
    let id: String
    let contextWindow: Int?
    let maxOutputTokens: Int?
    let inputModalities: [String]?

    enum CodingKeys: String, CodingKey {
        case id
        case contextWindow = "context_window"
        case maxOutputTokens = "max_output_tokens"
        case inputModalities = "input_modalities"
    }
}

private struct ChatEnvelope: Decodable {
    let model: String?
    let choices: [Choice]
    let usage: Usage?

    struct Choice: Decodable {
        let message: Message
        let finishReason: String?
        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }

    struct Message: Decodable {
        let content: String?
        let refusal: String?
    }

    struct Usage: Decodable {
        let promptTokens: Int?
        let completionTokens: Int?
        let totalTokens: Int?
        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens"
            case completionTokens = "completion_tokens"
            case totalTokens = "total_tokens"
        }
    }
}

private struct StreamChunk: Decodable {
    let choices: [Choice]?

    struct Choice: Decodable {
        let delta: Delta?
        let finishReason: String?
        enum CodingKeys: String, CodingKey {
            case delta
            case finishReason = "finish_reason"
        }
    }

    struct Delta: Decodable {
        let content: String?
    }
}

private struct APIErrorEnvelope: Decodable {
    let error: Detail?
    struct Detail: Decodable {
        let message: String?
    }
}
