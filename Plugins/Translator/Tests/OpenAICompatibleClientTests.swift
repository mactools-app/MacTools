import Foundation
import XCTest
@testable import TranslatorPlugin

final class OpenAICompatibleClientTests: XCTestCase {
    func testBuildsPrivateHTTPRequestWithoutTemperatureAndParsesSuccessResult() async throws {
        let recorder = RequestRecorder()
        let httpClient = StubTranslatorHTTPClient(
            recorder: recorder,
            result: .success((
                Self.responsePayload(content: "  你好  "),
                Self.httpResponse(statusCode: 200)
            ))
        )
        let client = OpenAICompatibleClient(httpClient: httpClient)
        let languageSelection = TranslatorLanguageSelection(source: .english, target: .simplifiedChinese)
        let configuration = OpenAICompatibleConfiguration(
            baseURL: "http://10.0.0.10:8000/gateway/v1/chat/completions",
            model: "gpt-test",
            promptTemplate: "Translate from {{source_language}} to {{target_language}}:\n{{text}}"
        )

        let result = try await client.translate(
            text: "Hello",
            languageSelection: languageSelection,
            configuration: configuration,
            apiKey: "test-key"
        )

        XCTAssertEqual(
            result,
            TranslationResult(
                providerTitle: "OpenAI 翻译",
                text: "你好",
                sourceText: "Hello",
                languageSelection: languageSelection
            )
        )

        let recordedRequests = await recorder.requests
        let request = try XCTUnwrap(recordedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "http://10.0.0.10:8000/gateway/v1/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(request.timeoutInterval, 60)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertNil(request.value(forHTTPHeaderField: "api-key"))

        let json = try Self.requestJSON(from: request)
        XCTAssertNil(json["temperature"])
        XCTAssertNil(json["reasoning_effort"])

        let body = try Self.requestBody(from: request)
        XCTAssertEqual(body.model, "gpt-test")
        XCTAssertEqual(body.stream, true)
        XCTAssertEqual(body.messages.count, 1)
        XCTAssertEqual(body.messages.first?.role, "user")

        let prompt = try XCTUnwrap(body.messages.first?.content)
        XCTAssertTrue(prompt.contains("English"))
        XCTAssertTrue(prompt.contains("Simplified Chinese"))
        XCTAssertTrue(prompt.contains("Hello"))
    }

    func testAzureHostUsesAPIKeyHeaderOnlyAndPreservesQueryParameters() async throws {
        let recorder = RequestRecorder()
        let client = OpenAICompatibleClient(
            httpClient: StubTranslatorHTTPClient(
                recorder: recorder,
                result: .success((
                    Self.responsePayload(content: "你好"),
                    Self.httpResponse(statusCode: 200)
                ))
            )
        )
        let configuration = OpenAICompatibleConfiguration(
            baseURL: "https://my-resource.openai.azure.com/openai/deployments/gpt-4o?api-version=2024-10-21",
            model: "gpt-4o"
        )

        let result = try await client.translate(
            text: "Hello",
            languageSelection: TranslatorLanguageSelection(source: .english, target: .simplifiedChinese),
            configuration: configuration,
            apiKey: "azure-key"
        )

        XCTAssertEqual(result.text, "你好")
        let recordedRequests = await recorder.requests
        let request = try XCTUnwrap(recordedRequests.first)
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://my-resource.openai.azure.com/openai/deployments/gpt-4o/chat/completions?api-version=2024-10-21"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "api-key"), "azure-key")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testReasoningEffortFollowsConfigurationAcrossHostsAndPresets() async throws {
        let cases: [(label: String, baseURL: String, model: String, effort: TranslatorReasoningEffort, expectedURL: String, expectedRequestValue: String?)] = [
            (
                "OpenAI preset default",
                TranslatorServicePreset.openAI.baseURL,
                TranslatorServicePreset.openAI.model,
                TranslatorServicePreset.openAI.reasoningEffort,
                "https://api.openai.com/v1/chat/completions",
                "none"
            ),
            (
                "DeepSeek preset default",
                TranslatorServicePreset.deepSeek.baseURL,
                TranslatorServicePreset.deepSeek.model,
                TranslatorServicePreset.deepSeek.reasoningEffort,
                "https://api.deepseek.com/chat/completions",
                "none"
            ),
            (
                "DeepSeek automatic omits field without host hardcoding",
                TranslatorServicePreset.deepSeek.baseURL,
                TranslatorServicePreset.deepSeek.model,
                .automatic,
                "https://api.deepseek.com/chat/completions",
                nil
            ),
            (
                "Gemini preset default",
                TranslatorServicePreset.gemini.baseURL,
                TranslatorServicePreset.gemini.model,
                TranslatorServicePreset.gemini.reasoningEffort,
                "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
                nil
            ),
            (
                "Explicit high on third-party gateway",
                "https://ark.cn-beijing.volces.com/api/v3",
                "doubao-seed",
                .high,
                "https://ark.cn-beijing.volces.com/api/v3/chat/completions",
                "high"
            ),
        ]

        for entry in cases {
            let recorder = RequestRecorder()
            let client = OpenAICompatibleClient(
                httpClient: StubTranslatorHTTPClient(
                    recorder: recorder,
                    result: .success((
                        Self.responsePayload(content: "你好"),
                        Self.httpResponse(statusCode: 200)
                    ))
                )
            )
            let configuration = OpenAICompatibleConfiguration(
                baseURL: entry.baseURL,
                model: entry.model,
                reasoningEffort: entry.effort
            )

            _ = try await client.translate(
                text: "Hello",
                languageSelection: TranslatorLanguageSelection(source: .english, target: .simplifiedChinese),
                configuration: configuration,
                apiKey: "test-key"
            )

            let recordedRequests = await recorder.requests
            let request = try XCTUnwrap(recordedRequests.first, entry.label)
            XCTAssertEqual(request.url?.absoluteString, entry.expectedURL, entry.label)
            let json = try Self.requestJSON(from: request)
            XCTAssertNil(json["temperature"], entry.label)
            XCTAssertEqual(json["reasoning_effort"] as? String, entry.expectedRequestValue, entry.label)
        }
    }

    func testReasoningEffortUnsupportedErrorRetriesOnceWithoutFieldAndIgnoresUnrelated400s() async throws {
        do {
            let recorder = RequestRecorder()
            let errorBody = Data(
                #"{"error":{"message":"Unsupported parameter: 'reasoning_effort'","type":"invalid_request_error","param":"reasoning_effort","code":"unsupported_parameter"}}"#.utf8
            )
            let client = OpenAICompatibleClient(
                httpClient: StubTranslatorHTTPClient(
                    recorder: recorder,
                    results: [
                        .success((errorBody, Self.httpResponse(statusCode: 400))),
                        .success((Self.responsePayload(content: "你好"), Self.httpResponse(statusCode: 200))),
                    ]
                )
            )
            let result = try await client.translate(
                text: "Hello",
                languageSelection: TranslatorLanguageSelection(source: .english, target: .simplifiedChinese),
                configuration: OpenAICompatibleConfiguration(reasoningEffort: .none),
                apiKey: "test-key"
            )
            XCTAssertEqual(result.text, "你好")
            let requests = await recorder.requests
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(try Self.requestJSON(from: requests[0])["reasoning_effort"] as? String, "none")
            XCTAssertNil(try Self.requestJSON(from: requests[1])["reasoning_effort"])
        }

        do {
            let recorder = RequestRecorder()
            let errorBody = Data(
                #"{"error":{"message":"Invalid value for reasoning_effort","code":"unsupported_value"}}"#.utf8
            )
            let client = OpenAICompatibleClient(
                httpClient: StubTranslatorHTTPClient(
                    recorder: recorder,
                    results: [
                        .success((errorBody, Self.httpResponse(statusCode: 422))),
                        .success((Self.responsePayload(content: "Bonjour"), Self.httpResponse(statusCode: 200))),
                    ]
                )
            )
            let result = try await client.translate(
                text: "Hello",
                languageSelection: TranslatorLanguageSelection(source: .english, target: .french),
                configuration: OpenAICompatibleConfiguration(reasoningEffort: .low),
                apiKey: "test-key"
            )
            XCTAssertEqual(result.text, "Bonjour")
            let requests = await recorder.requests
            XCTAssertEqual(requests.count, 2)
            XCTAssertNil(try Self.requestJSON(from: requests[1])["reasoning_effort"])
        }

        do {
            let recorder = RequestRecorder()
            let errorBody = Data(
                #"{"error":{"message":"Unsupported parameter: 'reasoning_effort'","param":"reasoning_effort","code":"unsupported_parameter"}}"#.utf8
            )
            let client = OpenAICompatibleClient(
                httpClient: StubTranslatorHTTPClient(
                    recorder: recorder,
                    results: [
                        .success((errorBody, Self.httpResponse(statusCode: 400))),
                        .success((errorBody, Self.httpResponse(statusCode: 400))),
                    ]
                )
            )
            do {
                _ = try await client.translate(
                    text: "Hello",
                    languageSelection: TranslatorLanguageSelection(source: .english, target: .simplifiedChinese),
                    configuration: OpenAICompatibleConfiguration(reasoningEffort: .none),
                    apiKey: "test-key"
                )
                XCTFail("Expected second failure to throw")
            } catch {
                XCTAssertEqual(error as? OpenAICompatibleClientError, .unsupportedParameter)
            }
            let requests = await recorder.requests
            XCTAssertEqual(requests.count, 2)
        }

        do {
            let recorder = RequestRecorder()
            let errorBody = Data(
                #"{"error":{"message":"Unsupported parameter: 'top_k'","param":"top_k","code":"unsupported_parameter"}}"#.utf8
            )
            let client = OpenAICompatibleClient(
                httpClient: StubTranslatorHTTPClient(
                    recorder: recorder,
                    results: [
                        .success((errorBody, Self.httpResponse(statusCode: 400))),
                    ]
                )
            )
            do {
                _ = try await client.translate(
                    text: "Hello",
                    languageSelection: TranslatorLanguageSelection(source: .english, target: .simplifiedChinese),
                    configuration: OpenAICompatibleConfiguration(reasoningEffort: .none),
                    apiKey: "test-key"
                )
                XCTFail("Expected unrelated 400 to throw without retry")
            } catch {
                XCTAssertEqual(error as? OpenAICompatibleClientError, .unsupportedParameter)
            }
            let requests = await recorder.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testModelIsTrimmedInRequest() async throws {
        let recorder = RequestRecorder()
        let httpClient = StubTranslatorHTTPClient(
            recorder: recorder,
            result: .success((
                Self.responsePayload(content: "Bonjour"),
                Self.httpResponse(statusCode: 200)
            ))
        )
        let client = OpenAICompatibleClient(httpClient: httpClient)
        let configuration = OpenAICompatibleConfiguration(model: "  gpt-trimmed  ")

        _ = try await client.translate(
            text: "Hello",
            languageSelection: TranslatorLanguageSelection(source: .english, target: .french),
            configuration: configuration,
            apiKey: "test-key"
        )

        let recordedRequests = await recorder.requests
        let request = try XCTUnwrap(recordedRequests.first)
        let body = try Self.requestBody(from: request)
        XCTAssertEqual(body.model, "gpt-trimmed")
    }

    func testPolymorphicResponsesHandleContentPartsRefusalAndTruncation() async throws {
        do {
            let payload = Data(
                """
                {
                  "choices": [
                    {
                      "message": {
                        "content": [
                          {"type": "text", "text": "你"},
                          {"type": "other"},
                          {"type": "text", "text": "好"}
                        ]
                      },
                      "finish_reason": "stop"
                    }
                  ]
                }
                """.utf8
            )
            let client = OpenAICompatibleClient(
                httpClient: StubTranslatorHTTPClient(
                    recorder: RequestRecorder(),
                    result: .success((payload, Self.httpResponse(statusCode: 200)))
                )
            )
            let result = try await client.translate(
                text: "Hello",
                languageSelection: TranslatorLanguageSelection(source: .english, target: .simplifiedChinese),
                configuration: OpenAICompatibleConfiguration(),
                apiKey: "test-key"
            )
            XCTAssertEqual(result.text, "你好")
        }

        await assertTranslateError(
            result: .success((
                Data(#"{"choices":[{"message":{"content":null,"refusal":"Cannot translate."},"finish_reason":"stop"}]}"#.utf8),
                Self.httpResponse(statusCode: 200)
            )),
            expectedError: .refused,
            label: "Refusal response"
        )

        await assertTranslateError(
            result: .success((
                Data(#"{"choices":[{"message":{"content":null},"finish_reason":"length"}]}"#.utf8),
                Self.httpResponse(statusCode: 200)
            )),
            expectedError: .truncated,
            label: "Truncated null content"
        )

        await assertTranslateError(
            result: .success((
                Data(#"{"choices":[{"message":{"content":"   "},"finish_reason":"length"}]}"#.utf8),
                Self.httpResponse(statusCode: 200)
            )),
            expectedError: .truncated,
            label: "Truncated blank content"
        )

        await assertTranslateError(
            result: .success((
                Data(#"{"choices":[{"message":{"content":null},"finish_reason":"stop"}]}"#.utf8),
                Self.httpResponse(statusCode: 200)
            )),
            expectedError: .emptyResponse,
            label: "Empty null content"
        )
    }

    func testErrorMappingsDistinguishStatusCodesAndStructuredPayloads() async {
        let cases: [(String, Result<(Data, HTTPURLResponse), Error>, OpenAICompatibleClientError)] = [
            ("HTTP 500", .success((Data("{}".utf8), Self.httpResponse(statusCode: 500))), .requestFailed),
            ("HTTP 401", .success((Data("{}".utf8), Self.httpResponse(statusCode: 401))), .unauthorized),
            ("HTTP 403", .success((Data("{}".utf8), Self.httpResponse(statusCode: 403))), .unauthorized),
            ("HTTP 408", .success((Data("{}".utf8), Self.httpResponse(statusCode: 408))), .timedOut),
            ("HTTP 504", .success((Data("{}".utf8), Self.httpResponse(statusCode: 504))), .timedOut),
            ("HTTP 429", .success((Data("{}".utf8), Self.httpResponse(statusCode: 429))), .rateLimited),
            (
                "HTTP 404 model_not_found",
                .success((
                    Data(#"{"error":{"message":"The model `gpt-missing` does not exist","code":"model_not_found"}}"#.utf8),
                    Self.httpResponse(statusCode: 404)
                )),
                .modelNotFound
            ),
            (
                "HTTP 400 model param",
                .success((
                    Data(#"{"error":{"message":"Invalid model","param":"model"}}"#.utf8),
                    Self.httpResponse(statusCode: 400)
                )),
                .modelNotFound
            ),
            (
                "HTTP 404 v1/responses only",
                .success((
                    Data(#"{"error":{"message":"This model is only supported in v1/responses and not in v1/chat/completions."}}"#.utf8),
                    Self.httpResponse(statusCode: 404)
                )),
                .unsupportedEndpoint
            ),
            (
                "HTTP 400 v1/responses only",
                .success((
                    Data(#"{"detail":"Model only supported in v1/responses"}"#.utf8),
                    Self.httpResponse(statusCode: 400)
                )),
                .unsupportedEndpoint
            ),
            (
                "HTTP 404 generic endpoint missing",
                .success((Data("Not Found".utf8), Self.httpResponse(statusCode: 404))),
                .endpointNotFound
            ),
            (
                "HTTP 400 unsupported parameter",
                .success((
                    Data(#"{"error":{"message":"Unrecognized request argument supplied: foo","code":"unsupported_parameter"}}"#.utf8),
                    Self.httpResponse(statusCode: 400)
                )),
                .unsupportedParameter
            ),
            (
                "HTTP 400 opaque body",
                .success((Data("SECRET_OPAQUE_BODY".utf8), Self.httpResponse(statusCode: 400))),
                .requestFailed
            ),
            ("Empty content", .success((Self.responsePayload(content: " \n\t "), Self.httpResponse(statusCode: 200))), .emptyResponse),
            ("Malformed payload", .success((Data(#"{"choices":[]}"#.utf8), Self.httpResponse(statusCode: 200))), .parseFailed),
            ("Transport timeout", .failure(URLError(.timedOut)), .timedOut),
            ("Generic transport failure", .failure(URLError(.cannotConnectToHost)), .requestFailed),
        ]

        for (label, result, expectedError) in cases {
            await assertTranslateError(result: result, expectedError: expectedError, label: label)
        }

        XCTAssertNotEqual(
            OpenAICompatibleClientError.timedOut.errorDescription(),
            OpenAICompatibleClientError.requestFailed.errorDescription()
        )
    }

    func testSSEIgnoresMetadataChunksWithoutChoicesAndMapsMidStreamErrors() async throws {
        let sse = [
            "data: {\"prompt_filter_results\":[{\"prompt_index\":0}]}",
            "data: {\"choices\":null}",
            "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}",
            "data: {\"choices\":[],\"usage\":{\"total_tokens\":5}}",
            "data: [DONE]",
        ].joined(separator: "\n")
        let client = OpenAICompatibleClient(
            httpClient: StubTranslatorHTTPClient(
                recorder: RequestRecorder(),
                result: .success((
                    Data(sse.utf8),
                    Self.httpResponse(statusCode: 200, contentType: "text/event-stream")
                ))
            )
        )
        let result = try await client.translate(
            text: "Hello",
            languageSelection: TranslatorLanguageSelection(source: .english, target: .simplifiedChinese),
            configuration: OpenAICompatibleConfiguration(),
            apiKey: "test-key"
        )
        XCTAssertEqual(result.text, "你好")

        let errorSSE = "data: {\"error\":{\"message\":\"Invalid model\",\"param\":\"model\"}}\n\n"
        await assertTranslateError(
            result: .success((
                Data(errorSSE.utf8),
                Self.httpResponse(statusCode: 200, contentType: "text/event-stream")
            )),
            expectedError: .modelNotFound,
            label: "SSE mid-stream error"
        )
    }

    private static func responsePayload(content: String) -> Data {
        Data(
            """
            {
              "choices": [
                {
                  "message": {
                    "content": \(String(reflecting: content))
                  }
                }
              ]
            }
            """.utf8
        )
    }

    private static func httpResponse(statusCode: Int, contentType: String = "application/json") -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://api.openai.com/v1/chat/completions")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": contentType]
        )!
    }

    private static func requestBody(from request: URLRequest) throws -> RequestBody {
        let data = try XCTUnwrap(request.httpBody)
        return try JSONDecoder().decode(RequestBody.self, from: data)
    }

    private static func requestJSON(from request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func assertTranslateError(
        result: Result<(Data, HTTPURLResponse), Error>,
        expectedError: OpenAICompatibleClientError,
        label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let client = OpenAICompatibleClient(
            httpClient: StubTranslatorHTTPClient(
                recorder: RequestRecorder(),
                result: result
            )
        )

        do {
            _ = try await client.translate(
                text: "Hello",
                languageSelection: TranslatorLanguageSelection(source: .english, target: .simplifiedChinese),
                configuration: OpenAICompatibleConfiguration(),
                apiKey: "test-key"
            )
            XCTFail("Expected translate to throw for \(label)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? OpenAICompatibleClientError, expectedError, label, file: file, line: line)
        }
    }
}

private actor RequestRecorder {
    private var storedRequests: [URLRequest] = []

    var requests: [URLRequest] {
        storedRequests
    }

    func record(_ request: URLRequest) {
        storedRequests.append(request)
    }
}

final class TranslatorStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var responses: [String: (Data, HTTPURLResponse)] = [:]
    private static let stubHeader = "X-MacTools-Translator-Stub-ID"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TranslatorStubURLProtocol.self]
        return URLSession(configuration: config)
    }()

    static func stream(
        data: Data,
        response: HTTPURLResponse,
        for request: URLRequest
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let id = UUID().uuidString
        lock.withLock { responses[id] = (data, response) }
        var stubbed = request
        stubbed.httpBody = nil
        stubbed.setValue(id, forHTTPHeaderField: stubHeader)
        let (bytes, _) = try await session.bytes(for: stubbed)
        return (bytes, response)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let id = request.value(forHTTPHeaderField: Self.stubHeader) ?? ""
        let entry = Self.lock.withLock { Self.responses.removeValue(forKey: id) }
        guard let (data, response) = entry else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor StubTranslatorHTTPClient: TranslatorHTTPClient {
    let recorder: RequestRecorder
    private var queuedResults: [Result<(Data, HTTPURLResponse), Error>]

    init(
        recorder: RequestRecorder,
        result: Result<(Data, HTTPURLResponse), Error>
    ) {
        self.recorder = recorder
        self.queuedResults = [result]
    }

    init(
        recorder: RequestRecorder,
        results: [Result<(Data, HTTPURLResponse), Error>]
    ) {
        self.recorder = recorder
        self.queuedResults = results
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        await recorder.record(request)
        guard !queuedResults.isEmpty else {
            throw OpenAICompatibleClientError.invalidResponse
        }
        return try queuedResults.removeFirst().get()
    }

    func bytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let (data, response) = try await data(for: request)
        return try await TranslatorStubURLProtocol.stream(data: data, response: response, for: request)
    }
}

private struct RequestBody: Decodable {
    struct Message: Decodable {
        let role: String
        let content: String
    }

    let model: String
    let messages: [Message]
    let stream: Bool
}
