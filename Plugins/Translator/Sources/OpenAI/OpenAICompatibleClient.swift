import Foundation
import MacToolsPluginKit

struct OpenAICompatibleClient: Sendable {
    private let httpClient: any TranslatorHTTPClient
    private let timeout: TimeInterval
    private let localization: PluginLocalization

    init(
        httpClient: any TranslatorHTTPClient = URLSession.shared,
        timeout: TimeInterval = 60,
        localization: PluginLocalization = PluginLocalization(bundle: .main)
    ) {
        self.httpClient = httpClient
        self.timeout = timeout
        self.localization = localization
    }

    func translate(
        text: String,
        languageSelection: TranslatorLanguageSelection,
        configuration: OpenAICompatibleConfiguration,
        apiKey: String,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async throws -> TranslationResult {
        let sourceLanguageName = languageSelection.source?.promptName ?? "Auto Detect"
        let targetLanguageName = languageSelection.target.promptName
        let prompt = try TranslationPromptRenderer(template: configuration.promptTemplate).render(
            text: text,
            sourceLanguageName: sourceLanguageName,
            targetLanguageName: targetLanguageName
        )
        let endpointURL = try configuration.endpointURL()
        var activeReasoningEffort = configuration.reasoningEffort.requestValue
        var didRetryWithoutReasoningEffort = false

        while true {
            let request = try makeURLRequest(
                endpointURL: endpointURL,
                model: configuration.normalizedModel,
                prompt: prompt,
                reasoningEffort: activeReasoningEffort,
                apiKey: apiKey
            )
            let outcome = try await performStreamingOrDataRequest(request, onPartial: onPartial)

            switch outcome {
            case let .content(content):
                return TranslationResult(
                    providerTitle: localization.string("openAIClient.providerTitle", defaultValue: "OpenAI 翻译"),
                    text: content,
                    sourceText: text,
                    languageSelection: languageSelection
                )
            case let .httpError(statusCode, data):
                let errorPayload = OpenAICompatibleAPIErrorPayload.parse(from: data)
                if !didRetryWithoutReasoningEffort,
                   activeReasoningEffort != nil,
                   statusCode == 400 || statusCode == 422,
                   errorPayload?.indicatesUnsupportedReasoningEffort == true
                {
                    didRetryWithoutReasoningEffort = true
                    activeReasoningEffort = nil
                    TranslatorLog.provider.info("retrying translation request without reasoning_effort")
                    continue
                }

                TranslatorLog.provider.error("translation request failed with status \(statusCode, privacy: .public)")
                throw Self.mapHTTPError(statusCode: statusCode, payload: errorPayload)
            }
        }
    }

    private enum TranslationRequestOutcome {
        case content(String)
        case httpError(statusCode: Int, data: Data)
    }

    private func performStreamingOrDataRequest(
        _ request: URLRequest,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> TranslationRequestOutcome {
        do {
            let (bytes, response) = try await httpClient.bytes(for: request)
            guard (200 ... 299).contains(response.statusCode) else {
                let data = try await Self.collectData(from: bytes, expectedLength: response.expectedContentLength)
                return .httpError(statusCode: response.statusCode, data: data)
            }
            if response.mimeType?.lowercased() == "application/json" {
                let data = try await Self.collectData(from: bytes, expectedLength: response.expectedContentLength)
                return .content(try decodeContent(from: data))
            }
            return .content(try await decodeSSEStream(bytes: bytes, onPartial: onPartial))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            TranslatorLog.provider.error("translation request timed out")
            throw OpenAICompatibleClientError.timedOut
        } catch let error as OpenAICompatibleClientError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            TranslatorLog.provider.error("translation request transport error")
            throw OpenAICompatibleClientError.requestFailed
        }
    }

    private static let maxReservedResponseBytes: Int64 = 4 * 1024 * 1024

    private static func collectData(from bytes: URLSession.AsyncBytes, expectedLength: Int64) async throws -> Data {
        var data = Data()
        if expectedLength > 0 {
            data.reserveCapacity(Int(min(expectedLength, Self.maxReservedResponseBytes)))
        }
        for try await byte in bytes {
            try Task.checkCancellation()
            data.append(byte)
        }
        return data
    }

    private func decodeSSEStream(
        bytes: URLSession.AsyncBytes,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let decoder = JSONDecoder()
        let clock = ContinuousClock()
        var content = ""
        var sawPayload = false
        var sawRefusal = false
        var finishReason: String?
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
            let payloadData = Data(payload.utf8)
            guard let chunk = try? decoder.decode(OpenAIChatCompletionsStreamChunk.self, from: payloadData) else {
                throw OpenAICompatibleClientError.parseFailed
            }
            if let errorPayload = OpenAICompatibleAPIErrorPayload.parse(from: payloadData) {
                throw Self.mapSSEError(payload: errorPayload)
            }
            guard let choice = chunk.choices?.first else { continue }
            if let refusal = choice.delta?.refusal?.trimmingCharacters(in: .whitespacesAndNewlines),
               !refusal.isEmpty {
                sawRefusal = true
            }
            if let messageRefusal = choice.message?.refusal?.trimmingCharacters(in: .whitespacesAndNewlines),
               !messageRefusal.isEmpty {
                sawRefusal = true
            }
            if let reason = choice.finishReason {
                finishReason = reason
            }
            let deltaText = choice.delta?.content?.combinedText ?? choice.message?.content?.combinedText ?? ""
            if !deltaText.isEmpty {
                content.append(deltaText)
                if let onPartial {
                    let now = clock.now
                    if lastEmit == nil || now - lastEmit! >= .milliseconds(40) {
                        lastEmit = now
                        onPartial(content)
                    }
                }
            }
        }

        if isBufferingJSON {
            return try decodeContent(from: Data(bufferedLines.joined(separator: "\n").utf8))
        }
        if sawRefusal {
            throw OpenAICompatibleClientError.refused
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if finishReason?.lowercased() == "length" {
            throw OpenAICompatibleClientError.truncated
        }
        throw sawPayload ? OpenAICompatibleClientError.emptyResponse : OpenAICompatibleClientError.parseFailed
    }

    private static func mapSSEError(payload: OpenAICompatibleAPIErrorPayload) -> OpenAICompatibleClientError {
        let combined = [payload.code, payload.type, payload.message]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        if combined.contains("rate_limit") || combined.contains("rate limit") {
            return .rateLimited
        }
        if combined.contains("timeout") || combined.contains("timed out") {
            return .timedOut
        }
        if combined.contains("unauthorized") || combined.contains("invalid_api_key") || combined.contains("authentication") {
            return .unauthorized
        }
        return mapHTTPError(statusCode: 400, payload: payload)
    }

    private func makeURLRequest(
        endpointURL: URL,
        model: String,
        prompt: String,
        reasoningEffort: String?,
        apiKey: String
    ) throws -> URLRequest {
        let requestBody = OpenAIChatCompletionsRequest(
            model: model,
            messages: [
                OpenAIChatCompletionsRequest.Message(role: "user", content: prompt),
            ],
            stream: true,
            reasoningEffort: reasoningEffort
        )

        var request = URLRequest(
            url: endpointURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeout
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        switch OpenAIAuthenticationHeaderMode.resolve(forHost: endpointURL.host) {
        case .bearer:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .azureAPIKey:
            request.setValue(apiKey, forHTTPHeaderField: "api-key")
        }

        request.httpBody = try JSONEncoder().encode(requestBody)
        return request
    }

    private static func mapHTTPError(
        statusCode: Int,
        payload: OpenAICompatibleAPIErrorPayload?
    ) -> OpenAICompatibleClientError {
        switch statusCode {
        case 401, 403:
            return .unauthorized
        case 408, 504:
            return .timedOut
        case 429:
            return .rateLimited
        case 400, 404, 422:
            if (statusCode == 400 || statusCode == 404), payload?.indicatesUnsupportedEndpoint == true {
                return .unsupportedEndpoint
            }
            if (statusCode == 400 || statusCode == 404), payload?.indicatesModelNotFound == true {
                return .modelNotFound
            }
            if (statusCode == 400 || statusCode == 422), payload?.indicatesUnsupportedParameter == true {
                return .unsupportedParameter
            }
            if statusCode == 404 {
                return .endpointNotFound
            }
            return .requestFailed
        default:
            return .requestFailed
        }
    }

    private func decodeContent(from data: Data) throws -> String {
        let response: OpenAIChatCompletionsResponse

        do {
            response = try JSONDecoder().decode(OpenAIChatCompletionsResponse.self, from: data)
        } catch {
            throw OpenAICompatibleClientError.parseFailed
        }

        guard let choice = response.choices.first else {
            throw OpenAICompatibleClientError.parseFailed
        }

        if let refusal = choice.message.refusal?.trimmingCharacters(in: .whitespacesAndNewlines),
           !refusal.isEmpty
        {
            throw OpenAICompatibleClientError.refused
        }

        let trimmedContent = (choice.message.content?.combinedText ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedContent.isEmpty {
            return trimmedContent
        }

        if choice.finishReason?.lowercased() == "length" {
            throw OpenAICompatibleClientError.truncated
        }

        throw OpenAICompatibleClientError.emptyResponse
    }
}

enum OpenAICompatibleClientError: Error, Equatable, Sendable {
    case invalidResponse
    case requestFailed
    case timedOut
    case unauthorized
    case rateLimited
    case modelNotFound
    case unsupportedEndpoint
    case endpointNotFound
    case unsupportedParameter
    case refused
    case truncated
    case emptyResponse
    case parseFailed
}

extension OpenAICompatibleClientError: LocalizedError {
    var errorDescription: String? {
        errorDescription()
    }

    func errorDescription(localization: PluginLocalization = PluginLocalization(bundle: .main)) -> String {
        switch self {
        case .invalidResponse, .requestFailed:
            return localization.string("openAIClient.error.requestFailed", defaultValue: "请求失败，请稍后重试")
        case .timedOut:
            return localization.string("openAIClient.error.timedOut", defaultValue: "请求超时，请稍后重试")
        case .unauthorized:
            return localization.string("openAIClient.error.unauthorized", defaultValue: "API Key 无效或无权限")
        case .rateLimited:
            return localization.string("openAIClient.error.rateLimited", defaultValue: "请求过于频繁，请稍后重试")
        case .modelNotFound:
            return localization.string("openAIClient.error.modelNotFound", defaultValue: "模型不存在或无权访问")
        case .unsupportedEndpoint:
            return localization.string(
                "openAIClient.error.unsupportedEndpoint",
                defaultValue: "该模型不支持 Chat Completions 接口"
            )
        case .endpointNotFound:
            return localization.string("openAIClient.error.endpointNotFound", defaultValue: "接口地址不存在，请检查 Base URL")
        case .unsupportedParameter:
            return localization.string("openAIClient.error.unsupportedParameter", defaultValue: "当前模型不支持请求参数")
        case .refused:
            return localization.string("openAIClient.error.refused", defaultValue: "模型拒绝了本次翻译请求")
        case .truncated:
            return localization.string("openAIClient.error.truncated", defaultValue: "模型输出被截断，未返回译文")
        case .emptyResponse:
            return localization.string("openAIClient.error.emptyResponse", defaultValue: "响应为空")
        case .parseFailed:
            return localization.string("openAIClient.error.parseFailed", defaultValue: "无法解析翻译结果")
        }
    }
}

private struct OpenAICompatibleAPIErrorPayload: Sendable {
    let message: String?
    let type: String?
    let param: String?
    let code: String?

    static func parse(from data: Data) -> OpenAICompatibleAPIErrorPayload? {
        guard !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        if let errorObject = root["error"] as? [String: Any] {
            let message = stringValue(errorObject["message"])
            let type = stringValue(errorObject["type"])
            let param = stringValue(errorObject["param"])
            let code = stringValue(errorObject["code"])
            if message != nil || type != nil || param != nil || code != nil {
                return OpenAICompatibleAPIErrorPayload(
                    message: message,
                    type: type,
                    param: param,
                    code: code
                )
            }
        }

        if let errorString = stringValue(root["error"]) {
            return OpenAICompatibleAPIErrorPayload(
                message: errorString,
                type: nil,
                param: nil,
                code: stringValue(root["code"])
            )
        }

        if let detailString = stringValue(root["detail"]) {
            return OpenAICompatibleAPIErrorPayload(
                message: detailString,
                type: nil,
                param: nil,
                code: stringValue(root["code"])
            )
        }

        return nil
    }

    var indicatesUnsupportedReasoningEffort: Bool {
        if param?.lowercased() == "reasoning_effort" {
            return true
        }

        let lowerMessage = message?.lowercased() ?? ""
        guard lowerMessage.contains("reasoning_effort") else {
            return false
        }

        let lowerCode = code?.lowercased()
        if lowerCode == "unsupported_parameter" || lowerCode == "unsupported_value" {
            return true
        }

        let rejectionTokens = [
            "unsupported",
            "unknown",
            "unrecognized",
            "invalid",
            "not supported",
            "not allowed",
            "unexpected",
        ]
        return rejectionTokens.contains(where: { lowerMessage.contains($0) })
    }

    var indicatesUnsupportedEndpoint: Bool {
        let lowerCode = code?.lowercased()
        if lowerCode == "unsupported_endpoint" {
            return true
        }

        let lowerMessage = message?.lowercased() ?? ""
        if lowerMessage.contains("v1/responses") {
            return true
        }

        return lowerMessage.contains("chat/completions") && (
            lowerMessage.contains("not supported")
                || lowerMessage.contains("only supported")
                || lowerMessage.contains("not a chat model")
        )
    }

    var indicatesModelNotFound: Bool {
        let lowerCode = code?.lowercased()
        if lowerCode == "model_not_found" || lowerCode == "deploymentnotfound" {
            return true
        }

        if param?.lowercased() == "model" {
            return true
        }

        let lowerMessage = message?.lowercased() ?? ""
        guard lowerMessage.contains("model") else {
            return false
        }

        let missingTokens = [
            "does not exist",
            "not found",
            "no such model",
            "unknown model",
            "invalid model",
        ]
        return missingTokens.contains(where: { lowerMessage.contains($0) })
    }

    var indicatesUnsupportedParameter: Bool {
        let lowerCode = code?.lowercased()
        if lowerCode == "unsupported_parameter" || lowerCode == "unsupported_value" {
            return true
        }

        let lowerMessage = message?.lowercased() ?? ""
        let unsupportedTokens = [
            "unsupported parameter",
            "unsupported_parameter",
            "unsupported value",
            "unsupported_value",
            "unrecognized request argument",
            "unrecognized parameter",
            "unknown parameter",
        ]
        return unsupportedTokens.contains(where: { lowerMessage.contains($0) })
    }

    private static func stringValue(_ raw: Any?) -> String? {
        switch raw {
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID():
            return number.stringValue
        default:
            return nil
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
    let stream: Bool
    let reasoningEffort: String?

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case stream
        case reasoningEffort = "reasoning_effort"
    }
}

private struct OpenAIChatCompletionsResponse: Decodable {
    struct ContentPart: Decodable {
        let text: String?
    }

    enum MessageContent: Decodable {
        case text(String)
        case parts([ContentPart])

        var combinedText: String {
            switch self {
            case let .text(string):
                return string
            case let .parts(parts):
                return parts.compactMap(\.text).joined()
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                self = .text(string)
                return
            }
            if let parts = try? container.decode([ContentPart].self) {
                self = .parts(parts)
                return
            }
            throw DecodingError.typeMismatch(
                MessageContent.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected String or [ContentPart] for message content"
                )
            )
        }
    }

    struct Message: Decodable {
        let content: MessageContent?
        let refusal: String?
    }

    struct Choice: Decodable {
        let message: Message
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }

    let choices: [Choice]
}

private struct OpenAIChatCompletionsStreamChunk: Decodable {
    struct Payload: Decodable {
        let content: OpenAIChatCompletionsResponse.MessageContent?
        let refusal: String?
    }

    struct Choice: Decodable {
        let delta: Payload?
        let message: Payload?
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case delta
            case message
            case finishReason = "finish_reason"
        }
    }

    let choices: [Choice]?
}
