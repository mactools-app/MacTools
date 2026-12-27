import Foundation
import MacToolsPluginKit

/// Abstraction over text-processing backends so the coordinator can be tested
/// with a fake client instead of a live HTTP session.
protocol AIProcessing: Sendable {
    func complete(
        prompt: String,
        systemPrompt: String?,
        configuration: OpenAICompatibleConfiguration,
        apiKey: String
    ) async throws -> AIProcessResult

    func complete(
        prompt: String,
        systemPrompt: String?,
        configuration: OpenAICompatibleConfiguration,
        apiKey: String,
        onPartial: (@Sendable (_ text: String, _ reasoningText: String?) -> Void)?
    ) async throws -> AIProcessResult
}

extension AIProcessing {
    func complete(
        prompt: String,
        systemPrompt: String?,
        configuration: OpenAICompatibleConfiguration,
        apiKey: String,
        onPartial: (@Sendable (_ text: String, _ reasoningText: String?) -> Void)?
    ) async throws -> AIProcessResult {
        try await complete(
            prompt: prompt,
            systemPrompt: systemPrompt,
            configuration: configuration,
            apiKey: apiKey
        )
    }
}

struct OpenAICompatibleClient: AIProcessing, Sendable {
    private let httpClient: any AIAssistantHTTPClient
    private let timeout: TimeInterval
    private let localization: PluginLocalization

    init(
        httpClient: any AIAssistantHTTPClient = URLSession.shared,
        timeout: TimeInterval = 30,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.httpClient = httpClient
        self.timeout = timeout
        self.localization = localization
    }

    /// Processes arbitrary text through the given prompt and returns the model output,
    /// including an optional reasoning segment when the model provides one.
    func complete(
        prompt: String,
        systemPrompt: String?,
        configuration: OpenAICompatibleConfiguration,
        apiKey: String
    ) async throws -> AIProcessResult {
        try await complete(
            prompt: prompt,
            systemPrompt: systemPrompt,
            configuration: configuration,
            apiKey: apiKey,
            onPartial: nil
        )
    }

    func complete(
        prompt: String,
        systemPrompt: String?,
        configuration: OpenAICompatibleConfiguration,
        apiKey: String,
        onPartial: (@Sendable (_ text: String, _ reasoningText: String?) -> Void)?
    ) async throws -> AIProcessResult {
        try Task.checkCancellation()

        var messages: [OpenAIChatCompletionsRequest.Message] = []
        if let systemPrompt, !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(
                OpenAIChatCompletionsRequest.Message(role: "system", content: systemPrompt)
            )
        }
        messages.append(OpenAIChatCompletionsRequest.Message(role: "user", content: prompt))

        let requestBody = OpenAIChatCompletionsRequest(
            model: configuration.normalizedModel,
            messages: messages,
            temperature: configuration.temperature,
            reasoning: configuration.reasoningRequested,
            stream: true
        )

        var request = URLRequest(
            url: try configuration.endpointURL(),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(apiKey, forHTTPHeaderField: "api-key")
        request.httpBody = try JSONEncoder().encode(requestBody)

        let decoded = try await performCompletionRequest(request, onPartial: onPartial)
        return AIProcessResult(
            providerTitle: localization.string("openAIClient.providerTitle", defaultValue: "AI 助手"),
            text: decoded.content,
            reasoningText: decoded.reasoningContent,
            sourceText: "",
            promptName: ""
        )
    }

    private func performCompletionRequest(
        _ request: URLRequest,
        onPartial: (@Sendable (_ text: String, _ reasoningText: String?) -> Void)?
    ) async throws -> (content: String, reasoningContent: String?) {
        do {
            let (bytes, response) = try await httpClient.bytes(for: request)
            try Task.checkCancellation()

            guard (200 ... 299).contains(response.statusCode) else {
                let data = try await Self.collectData(from: bytes, expectedLength: response.expectedContentLength)
                let serverMessage = Self.extractErrorMessage(from: data)
                AIAssistantLog.provider.error(
                    "completion request failed with status \(response.statusCode, privacy: .private)"
                )
                if response.statusCode == 401 || response.statusCode == 403 {
                    throw OpenAICompatibleClientError.unauthorized(message: serverMessage)
                }
                throw OpenAICompatibleClientError.requestFailed(message: serverMessage ?? "HTTP \(response.statusCode)")
            }

            if response.mimeType?.lowercased() == "application/json" {
                let data = try await Self.collectData(from: bytes, expectedLength: response.expectedContentLength)
                return try decodeResponse(from: data, response: response)
            }

            return try await decodeSSEStream(bytes: bytes, response: response, onPartial: onPartial)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let error as OpenAICompatibleClientError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            AIAssistantLog.provider.error("completion request transport error")
            throw OpenAICompatibleClientError.requestFailed
        }
    }

    private static func collectData(from bytes: URLSession.AsyncBytes, expectedLength: Int64) async throws -> Data {
        var data = Data()
        if expectedLength > 0 { data.reserveCapacity(Int(expectedLength)) }
        for try await byte in bytes {
            try Task.checkCancellation()
            data.append(byte)
        }
        return data
    }

    private func decodeSSEStream(
        bytes: URLSession.AsyncBytes,
        response: HTTPURLResponse,
        onPartial: (@Sendable (_ text: String, _ reasoningText: String?) -> Void)?
    ) async throws -> (content: String, reasoningContent: String?) {
        let decoder = JSONDecoder()
        let clock = ContinuousClock()
        var content = ""
        var reasoning = ""
        var sawPayload = false
        var sawFirstContentLine = false
        var bufferedLines: [String] = []
        var isBufferingJSON = false
        var lastEmit: ContinuousClock.Instant?

        for try await rawLine in bytes.lines {
            try Task.checkCancellation()
            let stripped = rawLine.hasPrefix("\u{FEFF}") ? String(rawLine.dropFirst()) : rawLine
            let line = stripped.trimmingCharacters(in: .whitespaces)
            if isBufferingJSON {
                bufferedLines.append(stripped)
                continue
            }
            guard !line.isEmpty else { continue }
            if !sawFirstContentLine {
                sawFirstContentLine = true
                if line.hasPrefix("{") || line.hasPrefix("[") {
                    isBufferingJSON = true
                    bufferedLines.append(stripped)
                    continue
                }
            }
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard !payload.isEmpty else { continue }
            if payload == "[DONE]" { sawPayload = true; break }
            sawPayload = true
            let didAppend = try Self.applyStreamChunk(
                payload,
                decoder: decoder,
                content: &content,
                reasoning: &reasoning
            )
            if let onPartial, didAppend {
                let now = clock.now
                if let lastEmit, now - lastEmit < .milliseconds(40) {
                    continue
                }
                lastEmit = now
                onPartial(content, reasoning.isEmpty ? nil : reasoning)
            }
        }

        if isBufferingJSON {
            let data = Data(bufferedLines.joined(separator: "\n").utf8)
            return try decodeResponse(from: data, response: response)
        }

        return try Self.finalizeStreamResult(content: content, reasoning: reasoning, sawPayload: sawPayload)
    }

    private static func applyStreamChunk(
        _ payload: String,
        decoder: JSONDecoder,
        content: inout String,
        reasoning: inout String
    ) throws -> Bool {
        guard let chunk = try? decoder.decode(OpenAIChatCompletionsStreamChunk.self, from: Data(payload.utf8)) else {
            throw OpenAICompatibleClientError.parseFailed
        }
        if let error = chunk.error, error.isActive {
            throw OpenAICompatibleClientError.requestFailed(message: error.message)
        }
        guard let choice = chunk.choices?.first else { return false }
        let deltaContent = choice.delta?.content ?? choice.message?.content ?? ""
        let deltaReasoning = choice.delta?.reasoningContent ?? choice.message?.reasoningContent ?? ""
        if !deltaContent.isEmpty { content.append(deltaContent) }
        if !deltaReasoning.isEmpty { reasoning.append(deltaReasoning) }
        return !deltaContent.isEmpty || !deltaReasoning.isEmpty
    }

    private static func finalizeStreamResult(
        content: String,
        reasoning: String,
        sawPayload: Bool
    ) throws -> (content: String, reasoningContent: String?) {
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContent.isEmpty else {
            throw sawPayload ? OpenAICompatibleClientError.emptyResponse : OpenAICompatibleClientError.parseFailed
        }
        let trimmedReasoning = reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmedContent, trimmedReasoning.isEmpty ? nil : trimmedReasoning)
    }

    /// Fetches the list of available model IDs from the provider's `/models`
    /// endpoint. Returns an empty list if the provider returns no entries.
    func listModels(
        configuration: OpenAICompatibleConfiguration,
        apiKey: String
    ) async throws -> [String] {
        try Task.checkCancellation()

        var request = URLRequest(
            url: try configuration.modelsEndpointURL(),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(apiKey, forHTTPHeaderField: "api-key")

        let (data, _) = try await performDataRequest(request, operation: "models")
        return try decodeModelsResponse(from: data)
    }

    private func performDataRequest(
        _ request: URLRequest,
        operation: String
    ) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: HTTPURLResponse

        do {
            (data, response) = try await httpClient.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let error as OpenAICompatibleClientError {
            throw error
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            AIAssistantLog.provider.error("\(operation, privacy: .public) request transport error")
            throw OpenAICompatibleClientError.requestFailed
        }

        try Task.checkCancellation()

        guard (200 ... 299).contains(response.statusCode) else {
            let serverMessage = Self.extractErrorMessage(from: data)
            // Log the status code only: response bodies can echo prompt content.
            AIAssistantLog.provider.error(
                "\(operation, privacy: .public) request failed with status \(response.statusCode, privacy: .private)"
            )

            if response.statusCode == 401 || response.statusCode == 403 {
                throw OpenAICompatibleClientError.unauthorized(message: serverMessage)
            }

            let detail = serverMessage ?? "HTTP \(response.statusCode)"
            throw OpenAICompatibleClientError.requestFailed(message: detail)
        }

        return (data, response)
    }

    /// Extracts a user-presentable error message from a non-2xx response body.
    /// For valid JSON (object or array) only an explicit message-like field is
    /// used; JSON payloads without such a field return `nil` so raw provider
    /// text (which can echo prompt content) is never surfaced.
    private static func extractErrorMessage(from data: Data) -> String? {
        let cleanData = strippingUTF8BOM(from: data)
        guard !cleanData.isEmpty else { return nil }

        switch extractJSONError(from: cleanData, allowTopLevelMessage: true) {
        case let .message(message):
            return message
        case .jsonWithoutMessage:
            return nil
        case .notJSON:
            break
        }

        guard let text = String(data: cleanData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty,
            !text.hasPrefix("{"),
            !text.hasPrefix("["),
            text.count <= 400,
            !looksLikeMarkup(text)
        else {
            return nil
        }
        return text
    }

    private enum JSONErrorExtraction {
        case notJSON
        case jsonWithoutMessage
        case message(String)
    }

    private static func extractJSONError(
        from data: Data,
        allowTopLevelMessage: Bool
    ) -> JSONErrorExtraction {
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            return .notJSON
        }

        if let dict = json as? [String: Any] {
            if let message = extractErrorMessage(from: dict, allowTopLevelMessage: allowTopLevelMessage) {
                return .message(message)
            }
            return .jsonWithoutMessage
        }

        if let array = json as? [[String: Any]] {
            for dict in array {
                if let message = extractErrorMessage(from: dict, allowTopLevelMessage: allowTopLevelMessage) {
                    return .message(message)
                }
            }
            return .jsonWithoutMessage
        }

        return .jsonWithoutMessage
    }

    private static func extractErrorMessage(
        from json: [String: Any],
        allowTopLevelMessage: Bool
    ) -> String? {
        if let errorObj = json["error"] as? [String: Any] {
            if let message = trimmedNonEmptyString(errorObj["message"]) {
                return message
            }
            if let detail = trimmedNonEmptyString(errorObj["detail"]) {
                return detail
            }
        }
        if let errorString = trimmedNonEmptyString(json["error"]) {
            return errorString
        }
        if allowTopLevelMessage {
            if let message = trimmedNonEmptyString(json["message"]) {
                return message
            }
            if let detail = trimmedNonEmptyString(json["detail"]) {
                return detail
            }
            if let detailObj = json["detail"] as? [String: Any],
               let message = trimmedNonEmptyString(detailObj["message"]) {
                return message
            }
        }
        return nil
    }

    private static func looksLikeMarkup(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("<html")
            || lowered.contains("<!doctype")
            || lowered.contains("<body")
            || lowered.contains("<head")
            || lowered.hasPrefix("<?xml")
    }

    private static func trimmedNonEmptyString(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func strippingUTF8BOM(from data: Data) -> Data {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        guard data.starts(with: bom) else { return data }
        return Data(data.dropFirst(bom.count))
    }

    private func decodeModelsResponse(from data: Data) throws -> [String] {
        let cleanData = Self.strippingUTF8BOM(from: data)
        let response: OpenAIModelsResponse

        do {
            response = try JSONDecoder().decode(OpenAIModelsResponse.self, from: cleanData)
        } catch {
            if case let .message(serverMessage) = Self.extractJSONError(
                from: cleanData,
                allowTopLevelMessage: false
            ) {
                throw OpenAICompatibleClientError.requestFailed(message: serverMessage)
            }
            throw OpenAICompatibleClientError.parseFailed
        }

        if let error = response.error, error.isActive {
            throw OpenAICompatibleClientError.requestFailed(message: error.message)
        }

        guard let entries = response.data else {
            throw OpenAICompatibleClientError.parseFailed
        }

        return entries
            .map(\.id)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func decodeResponse(
        from data: Data,
        response: HTTPURLResponse
    ) throws -> (content: String, reasoningContent: String?) {
        let cleanData = Self.strippingUTF8BOM(from: data)

        if let decoded = try? JSONDecoder().decode(OpenAIChatCompletionsResponse.self, from: cleanData) {
            if let error = decoded.error, error.isActive {
                throw OpenAICompatibleClientError.requestFailed(message: error.message)
            }

            guard let content = decoded.choices?.first?.message.content else {
                throw OpenAICompatibleClientError.parseFailed
            }

            let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedContent.isEmpty else {
                throw OpenAICompatibleClientError.emptyResponse
            }

            let trimmedReasoning = decoded.choices?.first?.message.reasoningContent?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmedContent, trimmedReasoning?.isEmpty == false ? trimmedReasoning : nil)
        }

        if case let .message(serverMessage) = Self.extractJSONError(
            from: cleanData,
            allowTopLevelMessage: false
        ) {
            throw OpenAICompatibleClientError.requestFailed(message: serverMessage)
        }

        return try decodeSSEResponse(from: cleanData, response: response)
    }

    /// Fallback for proxies that return complete SSE bodies despite `stream: false`.
    private func decodeSSEResponse(
        from data: Data,
        response: HTTPURLResponse
    ) throws -> (content: String, reasoningContent: String?) {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard response.mimeType?.lowercased() == "text/event-stream" || lines.contains(where: { $0.hasPrefix("data:") }) else {
            throw OpenAICompatibleClientError.parseFailed
        }

        let decoder = JSONDecoder()
        var content = ""
        var reasoning = ""
        var sawPayload = false

        for line in lines where line.hasPrefix("data:") {
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard !payload.isEmpty else { continue }
            if payload == "[DONE]" { sawPayload = true; break }
            sawPayload = true
            _ = try Self.applyStreamChunk(
                payload,
                decoder: decoder,
                content: &content,
                reasoning: &reasoning
            )
        }

        return try Self.finalizeStreamResult(content: content, reasoning: reasoning, sawPayload: sawPayload)
    }
}

enum OpenAICompatibleClientError: Error, Equatable, Sendable {
    case invalidResponse
    case requestFailed(message: String?)
    case unauthorized(message: String?)
    case emptyResponse
    case parseFailed

    static var requestFailed: Self { .requestFailed(message: nil) }
    static var unauthorized: Self { .unauthorized(message: nil) }
}

extension OpenAICompatibleClientError: LocalizedError {
    var errorDescription: String? {
        errorDescription()
    }

    func errorDescription(localization: PluginLocalization = PluginLocalization(bundle: .main)) -> String {
        switch self {
        case let .requestFailed(message):
            if let message, !message.isEmpty {
                return message
            }
            return localization.string("openAIClient.error.requestFailed", defaultValue: "请求失败，请稍后重试")
        case let .unauthorized(message):
            if let message, !message.isEmpty {
                return message
            }
            return localization.string("openAIClient.error.unauthorized", defaultValue: "API Key 无效或无权限")
        case .invalidResponse:
            return localization.string("openAIClient.error.requestFailed", defaultValue: "请求失败，请稍后重试")
        case .emptyResponse:
            return localization.string("openAIClient.error.emptyResponse", defaultValue: "响应为空")
        case .parseFailed:
            return localization.string("openAIClient.error.parseFailed", defaultValue: "无法解析处理结果")
        }
    }
}

private struct OpenAIChatCompletionsRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }

    let model: String
    let messages: [Message]
    let temperature: Double
    let reasoning: Bool?
    let stream: Bool

    private enum CodingKeys: String, CodingKey {
        case model
        case messages
        case temperature
        case reasoning
        case stream
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encode(messages, forKey: .messages)
        try container.encode(temperature, forKey: .temperature)
        try container.encodeIfPresent(reasoning, forKey: .reasoning)
        try container.encode(stream, forKey: .stream)
    }
}

private struct OpenAIModelsResponse: Decodable {
    struct Model: Decodable {
        let id: String
    }

    let data: [Model]?
    let error: OpenAIJSONError?
}

private struct OpenAIChatCompletionsResponse: Decodable {
    struct Message: Decodable {
        let content: String?
        let reasoningContent: String?

        enum CodingKeys: String, CodingKey {
            case content
            case reasoningContent = "reasoning_content"
        }
    }

    struct Choice: Decodable {
        let message: Message
    }

    let choices: [Choice]?
    let error: OpenAIJSONError?
}

private struct OpenAIChatCompletionsStreamChunk: Decodable {
    struct Payload: Decodable {
        let content: String?
        let reasoningContent: String?

        enum CodingKeys: String, CodingKey {
            case content
            case reasoningContent = "reasoning_content"
        }
    }

    struct Choice: Decodable {
        let delta: Payload?
        let message: Payload?
    }

    let choices: [Choice]?
    let error: OpenAIJSONError?
}

private struct OpenAIJSONError: Decodable {
    let isActive: Bool
    let message: String?

    private enum CodingKeys: String, CodingKey {
        case message
        case detail
    }

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            nil
        }
    }

    init(from decoder: Decoder) throws {
        if let singleValue = try? decoder.singleValueContainer() {
            if singleValue.decodeNil() {
                isActive = false
                message = nil
                return
            }
            if let flag = try? singleValue.decode(Bool.self) {
                isActive = flag
                message = nil
                return
            }
            if let code = try? singleValue.decode(Int.self) {
                isActive = code != 0
                message = nil
                return
            }
            if let text = try? singleValue.decode(String.self) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                isActive = !trimmed.isEmpty
                message = trimmed.isEmpty ? nil : trimmed
                return
            }
        }

        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            if let rawMessage = try? container.decodeIfPresent(String.self, forKey: .message) {
                let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    isActive = true
                    message = trimmed
                    return
                }
            }
            if let rawDetail = try? container.decodeIfPresent(String.self, forKey: .detail) {
                let trimmed = rawDetail.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    isActive = true
                    message = trimmed
                    return
                }
            }
            if let allKeys = try? decoder.container(keyedBy: DynamicKey.self) {
                isActive = !allKeys.allKeys.isEmpty
                message = nil
                return
            }
        }

        isActive = true
        message = nil
    }
}
