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
            stream: false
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

        let (data, response) = try await performDataRequest(request, operation: "completion")
        let decoded = try decodeResponse(from: data, response: response)
        return AIProcessResult(
            providerTitle: localization.string("openAIClient.providerTitle", defaultValue: "AI 助手"),
            text: decoded.content,
            reasoningText: decoded.reasoningContent,
            sourceText: "",
            promptName: ""
        )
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

    fileprivate static func extractErrorMessage(from data: Data) -> String? {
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

        if looksLikeSSEPayload(cleanData) {
            return extractSSEErrorMessage(from: cleanData)
        }

        return extractPlainTextErrorMessage(from: cleanData)
    }

    private static func extractSSEErrorMessage(from data: Data) -> String? {
        var framer = SSEFrameDecoder()
        var events = framer.append(data)
        events.append(contentsOf: framer.finish())

        var plainTextFallback: String?
        for event in events {
            guard !event.payload.isEmpty,
                  !event.payload.elementsEqual(SSEFrameDecoder.doneSentinelBytes) else {
                continue
            }

            switch extractJSONError(from: event.payload, allowTopLevelMessage: true) {
            case let .message(message):
                return message
            case .jsonWithoutMessage:
                continue
            case .notJSON:
                if let text = extractPlainTextErrorMessage(from: event.payload) {
                    if event.isError {
                        return text
                    }
                    if plainTextFallback == nil {
                        plainTextFallback = text
                    }
                }
            }
        }

        return plainTextFallback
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

    private static func extractPlainTextErrorMessage(from data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty,
            !looksLikeJSON(text),
            text.count <= 400,
            !looksLikeMarkup(text)
        else {
            return nil
        }
        return text
    }

    private static func looksLikeJSON(_ text: String) -> Bool {
        text.hasPrefix("{") || text.hasPrefix("[")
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
        let bom = SSEFrameDecoder.utf8BOM
        guard data.count >= bom.count,
              data.prefix(bom.count).elementsEqual(bom) else {
            return data
        }
        return data.dropFirst(bom.count)
    }

    private static func isSSEResponse(data: Data, response: HTTPURLResponse) -> Bool {
        if startsWithJSONContainer(data) {
            return false
        }
        if response.mimeType?.lowercased() == "text/event-stream" {
            return true
        }
        return looksLikeSSEPayload(data)
    }

    private static func startsWithJSONContainer(_ data: Data) -> Bool {
        guard let firstIndex = data.firstIndex(where: { !SSEFrameDecoder.isASCIIWhitespace($0) }) else {
            return false
        }
        let firstByte = data[firstIndex]
        return firstByte == UInt8(ascii: "{") || firstByte == UInt8(ascii: "[")
    }

    private static func looksLikeSSEPayload(_ data: Data) -> Bool {
        guard let firstIndex = data.firstIndex(where: { !SSEFrameDecoder.isLineBreak($0) }) else {
            return false
        }
        let trimmed = data[firstIndex...]
        if trimmed.starts(with: SSEFrameDecoder.dataPrefixBytes) {
            return true
        }

        let startsWithSSEHeader = trimmed.starts(with: SSEFrameDecoder.eventPrefixBytes)
            || trimmed.starts(with: SSEFrameDecoder.idPrefixBytes)
            || trimmed.starts(with: SSEFrameDecoder.retryPrefixBytes)
            || trimmed.first == UInt8(ascii: ":")
        guard startsWithSSEHeader else {
            return false
        }

        return containsDataFieldLine(in: trimmed)
    }

    private static func containsDataFieldLine(in slice: Data.SubSequence) -> Bool {
        let pattern = SSEFrameDecoder.dataPrefixBytes
        var index = slice.startIndex
        while index < slice.endIndex {
            if SSEFrameDecoder.isLineBreak(slice[index]) {
                let nextIndex = slice.index(after: index)
                if nextIndex < slice.endIndex, slice[nextIndex...].starts(with: pattern) {
                    return true
                }
            }
            index = slice.index(after: index)
        }
        return false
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

        if Self.isSSEResponse(data: cleanData, response: response) {
            let parsed = try OpenAISSEStreamParser.parse(cleanData)
            return (parsed.content, parsed.reasoningContent)
        }

        let decoded: OpenAIChatCompletionsResponse

        do {
            decoded = try JSONDecoder().decode(OpenAIChatCompletionsResponse.self, from: cleanData)
        } catch {
            if case let .message(serverMessage) = Self.extractJSONError(
                from: cleanData,
                allowTopLevelMessage: false
            ) {
                throw OpenAICompatibleClientError.requestFailed(message: serverMessage)
            }
            throw OpenAICompatibleClientError.parseFailed
        }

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
}

struct OpenAISSEStreamParser {
    struct ParsedResponse: Equatable, Sendable {
        let content: String
        let reasoningContent: String?
    }

    private let decoder: JSONDecoder
    private var framer = SSEFrameDecoder()
    private var content = ""
    private var reasoningContent = ""
    private var sawChoice = false
    private var reachedDone = false

    init(decoder: JSONDecoder = JSONDecoder()) {
        self.decoder = decoder
    }

    static func parse(_ data: Data, decoder: JSONDecoder = JSONDecoder()) throws -> ParsedResponse {
        var parser = OpenAISSEStreamParser(decoder: decoder)
        try parser.append(data)
        return try parser.finish()
    }

    mutating func append(_ chunk: Data) throws {
        try Task.checkCancellation()
        guard !reachedDone, !chunk.isEmpty else { return }

        for event in framer.append(chunk) {
            try handleEvent(event)
            if reachedDone { return }
        }
    }

    mutating func finish() throws -> ParsedResponse {
        try Task.checkCancellation()

        if !reachedDone {
            for event in framer.finish() {
                try handleEvent(event)
                if reachedDone { break }
            }
        }

        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContent.isEmpty else {
            if sawChoice || reachedDone {
                throw OpenAICompatibleClientError.emptyResponse
            }
            throw OpenAICompatibleClientError.parseFailed
        }

        let trimmedReasoning = reasoningContent.trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedResponse(
            content: trimmedContent,
            reasoningContent: trimmedReasoning.isEmpty ? nil : trimmedReasoning
        )
    }

    private mutating func handleEvent(_ event: SSEFrameDecoder.Event) throws {
        try Task.checkCancellation()

        guard !event.payload.isEmpty else {
            if event.isError {
                throw OpenAICompatibleClientError.requestFailed
            }
            return
        }

        if event.payload.elementsEqual(SSEFrameDecoder.doneSentinelBytes) {
            reachedDone = true
            return
        }

        if event.isError {
            let message = OpenAICompatibleClient.extractErrorMessage(from: event.payload)
            throw OpenAICompatibleClientError.requestFailed(message: message)
        }

        let chunk: OpenAIChatCompletionsStreamChunk
        do {
            chunk = try decoder.decode(OpenAIChatCompletionsStreamChunk.self, from: event.payload)
        } catch {
            throw OpenAICompatibleClientError.parseFailed
        }

        if let error = chunk.error, error.isActive {
            throw OpenAICompatibleClientError.requestFailed(message: error.message)
        }

        guard let choices = chunk.choices else {
            if chunk.usage != nil {
                return
            }
            throw OpenAICompatibleClientError.parseFailed
        }

        guard let firstChoice = choices.first else {
            return
        }

        sawChoice = true
        if let deltaContent = firstChoice.delta?.content ?? firstChoice.message?.content {
            content.append(deltaContent)
        }
        if let deltaReasoning = firstChoice.delta?.reasoningContent ?? firstChoice.message?.reasoningContent {
            reasoningContent.append(deltaReasoning)
        }
    }
}

private struct SSEFrameDecoder {
    struct Event {
        let isError: Bool
        let payload: Data
    }

    static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]
    static let dataFieldBytes: [UInt8] = Array("data".utf8)
    static let eventFieldBytes: [UInt8] = Array("event".utf8)
    static let errorEventBytes: [UInt8] = Array("error".utf8)
    static let dataPrefixBytes: [UInt8] = Array("data:".utf8)
    static let eventPrefixBytes: [UInt8] = Array("event:".utf8)
    static let idPrefixBytes: [UInt8] = Array("id:".utf8)
    static let retryPrefixBytes: [UInt8] = Array("retry:".utf8)
    static let doneSentinelBytes: [UInt8] = Array("[DONE]".utf8)

    private var bomBuffer: [UInt8] = []
    private var bomResolved = false
    private var lineBuffer: [UInt8] = []
    private var pendingCR = false
    private var eventDataBytes: [UInt8] = []
    private var hasEventData = false
    private var currentEventIsError = false

    mutating func append(_ chunk: Data) -> [Event] {
        guard !chunk.isEmpty else { return [] }

        var events: [Event] = []
        chunk.withUnsafeBytes { rawBuffer in
            for byte in rawBuffer {
                if !bomResolved {
                    let expected = Self.utf8BOM[bomBuffer.count]
                    if byte == expected {
                        bomBuffer.append(byte)
                        if bomBuffer.count == Self.utf8BOM.count {
                            bomBuffer.removeAll(keepingCapacity: false)
                            bomResolved = true
                        }
                        continue
                    } else {
                        bomResolved = true
                        let pending = bomBuffer
                        bomBuffer.removeAll(keepingCapacity: false)
                        for bufferedByte in pending {
                            consumeByte(bufferedByte, into: &events)
                        }
                    }
                }

                consumeByte(byte, into: &events)
            }
        }
        return events
    }

    mutating func finish() -> [Event] {
        var events: [Event] = []

        if !bomResolved, !bomBuffer.isEmpty {
            bomResolved = true
            let pending = bomBuffer
            bomBuffer.removeAll(keepingCapacity: false)
            for byte in pending {
                consumeByte(byte, into: &events)
            }
        }

        if !lineBuffer.isEmpty {
            processLine(into: &events)
        }
        if hasEventData {
            dispatchEvent(into: &events)
        }
        return events
    }

    private mutating func consumeByte(_ byte: UInt8, into events: inout [Event]) {
        if pendingCR {
            pendingCR = false
            if byte == UInt8(ascii: "\n") {
                return
            }
        }

        if byte == UInt8(ascii: "\r") {
            processLine(into: &events)
            pendingCR = true
        } else if byte == UInt8(ascii: "\n") {
            processLine(into: &events)
        } else {
            lineBuffer.append(byte)
        }
    }

    private mutating func processLine(into events: inout [Event]) {
        defer { lineBuffer.removeAll(keepingCapacity: true) }

        if lineBuffer.allSatisfy(Self.isASCIIWhitespace) {
            dispatchEvent(into: &events)
            return
        }

        if lineBuffer[0] == UInt8(ascii: ":") {
            return
        }

        let (fieldName, fieldValue) = Self.splitField(lineBuffer)
        if fieldName.elementsEqual(Self.dataFieldBytes) {
            if hasEventData {
                eventDataBytes.append(UInt8(ascii: "\n"))
            }
            eventDataBytes.append(contentsOf: fieldValue)
            hasEventData = true
        } else if fieldName.elementsEqual(Self.eventFieldBytes) {
            currentEventIsError = Self.matchesErrorEventType(fieldValue)
        }
    }

    private mutating func dispatchEvent(into events: inout [Event]) {
        let isError = currentEventIsError
        currentEventIsError = false
        guard hasEventData else { return }

        let trimmedSlice = Self.trimmingASCIIWhitespace(eventDataBytes)
        defer {
            eventDataBytes.removeAll(keepingCapacity: true)
            hasEventData = false
        }

        events.append(Event(isError: isError, payload: Data(trimmedSlice)))
    }

    private static func splitField(_ line: [UInt8]) -> (ArraySlice<UInt8>, ArraySlice<UInt8>) {
        if let colonIndex = line.firstIndex(of: UInt8(ascii: ":")) {
            let name = line[..<colonIndex]
            var valueStart = line.index(after: colonIndex)
            // Per WHATWG SSE spec, strip at most one leading ASCII space after ':'.
            if valueStart < line.endIndex, line[valueStart] == UInt8(ascii: " ") {
                valueStart = line.index(after: valueStart)
            }
            return (name, line[valueStart...])
        }
        return (line[...], line[line.endIndex...])
    }

    private static func matchesErrorEventType(_ bytes: ArraySlice<UInt8>) -> Bool {
        let trimmed = trimmingASCIIWhitespace(bytes)
        guard trimmed.count == errorEventBytes.count else { return false }
        return zip(trimmed, errorEventBytes).allSatisfy { lhs, rhs in
            let lowered = (lhs >= UInt8(ascii: "A") && lhs <= UInt8(ascii: "Z")) ? (lhs + 32) : lhs
            return lowered == rhs
        }
    }

    static func isLineBreak(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
    }

    static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || isLineBreak(byte)
    }

    private static func trimmingASCIIWhitespace<C: BidirectionalCollection>(
        _ bytes: C
    ) -> C.SubSequence where C.Element == UInt8 {
        guard let start = bytes.firstIndex(where: { !isASCIIWhitespace($0) }),
              let end = bytes.lastIndex(where: { !isASCIIWhitespace($0) }) else {
            return bytes[bytes.endIndex...]
        }
        return bytes[start ... end]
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

    struct IgnoredValue: Decodable {
        init(from decoder: Decoder) throws {}
    }

    let choices: [Choice]?
    let usage: IgnoredValue?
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
