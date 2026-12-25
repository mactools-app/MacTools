import Foundation
import XCTest
@testable import AIAssistantPlugin

final class AIAssistantOpenAICompatibleClientTests: XCTestCase {
    func testBuildsRequestAndParsesResult() async throws {
        let recorder = RequestRecorder()
        let httpClient = StubHTTPClient(
            recorder: recorder,
            result: .success((
                Self.responsePayload(content: "  你好  "),
                Self.httpResponse(statusCode: 200)
            ))
        )
        let client = OpenAICompatibleClient(httpClient: httpClient)
        let configuration = OpenAICompatibleConfiguration(
            baseURL: "https://api.openai.com",
            model: "gpt-test",
            temperature: 0.3
        )

        let result = try await client.complete(
            prompt: "请处理：Hello",
            systemPrompt: "你是助手",
            configuration: configuration,
            apiKey: "test-key"
        )

        XCTAssertEqual(result.text, "你好")
        XCTAssertNil(result.reasoningText)

        let recordedRequests = await recorder.requests
        let request = try XCTUnwrap(recordedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")

        let body = try Self.requestBody(from: request)
        XCTAssertEqual(body.model, "gpt-test")
        XCTAssertEqual(body.stream, false)
        XCTAssertEqual(body.temperature, 0.3, accuracy: 0.0001)
        XCTAssertNil(body.reasoning)
        XCTAssertEqual(body.messages.count, 2)
        XCTAssertEqual(body.messages.first?.role, "system")
        XCTAssertEqual(body.messages.first?.content, "你是助手")
        XCTAssertEqual(body.messages.last?.role, "user")
        XCTAssertEqual(body.messages.last?.content, "请处理：Hello")
    }

    func testOmitsEmptySystemPrompt() async throws {
        let recorder = RequestRecorder()
        let httpClient = StubHTTPClient(
            recorder: recorder,
            result: .success((
                Self.responsePayload(content: "你好"),
                Self.httpResponse(statusCode: 200)
            ))
        )
        let client = OpenAICompatibleClient(httpClient: httpClient)

        _ = try await client.complete(
            prompt: "请处理",
            systemPrompt: "   ",
            configuration: OpenAICompatibleConfiguration(),
            apiKey: "test-key"
        )

        let recordedRequests = await recorder.requests
        let request = try XCTUnwrap(recordedRequests.first)
        let body = try Self.requestBody(from: request)
        XCTAssertEqual(body.messages.count, 1)
        XCTAssertEqual(body.messages.first?.role, "user")
    }

    func testEncodesRequestedReasoningField() async throws {
        let recorder = RequestRecorder()
        let httpClient = StubHTTPClient(
            recorder: recorder,
            result: .success((
                Self.responsePayload(content: "最终结果", reasoningContent: "思考过程"),
                Self.httpResponse(statusCode: 200)
            ))
        )
        let client = OpenAICompatibleClient(httpClient: httpClient)
        let configuration = OpenAICompatibleConfiguration(reasoningRequested: true)

        let result = try await client.complete(
            prompt: "请处理",
            systemPrompt: nil,
            configuration: configuration,
            apiKey: "test-key"
        )

        XCTAssertEqual(result.text, "最终结果")
        XCTAssertEqual(result.reasoningText, "思考过程")

        let recordedRequests = await recorder.requests
        let request = try XCTUnwrap(recordedRequests.first)
        let body = try Self.requestBody(from: request)
        XCTAssertEqual(body.reasoning, true)
    }

    func testOmitsReasoningFieldWhenNotRequested() async throws {
        let recorder = RequestRecorder()
        let httpClient = StubHTTPClient(
            recorder: recorder,
            result: .success((
                Self.responsePayload(content: "你好"),
                Self.httpResponse(statusCode: 200)
            ))
        )
        let client = OpenAICompatibleClient(httpClient: httpClient)

        _ = try await client.complete(
            prompt: "请处理",
            systemPrompt: nil,
            configuration: OpenAICompatibleConfiguration(),
            apiKey: "test-key"
        )

        let recordedRequests = await recorder.requests
        let request = try XCTUnwrap(recordedRequests.first)
        let body = try Self.requestBody(from: request)
        XCTAssertNil(body.reasoning)
    }

    func testParsesReasoningContent() async throws {
        let httpClient = StubHTTPClient(
            recorder: RequestRecorder(),
            result: .success((
                Self.responsePayload(content: "最终结果", reasoningContent: "思考过程"),
                Self.httpResponse(statusCode: 200)
            ))
        )
        let client = OpenAICompatibleClient(httpClient: httpClient)

        let result = try await client.complete(
            prompt: "请处理",
            systemPrompt: nil,
            configuration: OpenAICompatibleConfiguration(),
            apiKey: "test-key"
        )

        XCTAssertEqual(result.text, "最终结果")
        XCTAssertEqual(result.reasoningText, "思考过程")
    }

    func testListModelsFetchesAndParsesIDs() async throws {
        let recorder = RequestRecorder()
        let httpClient = StubHTTPClient(
            recorder: recorder,
            result: .success((
                Data(
                    """
                    {
                      "object": "list",
                      "data": [
                        { "id": "gpt-4o-mini" },
                        { "id": "  gpt-4o  " },
                        { "id": "   " }
                      ]
                    }
                    """.utf8
                ),
                Self.httpResponse(statusCode: 200)
            ))
        )
        let client = OpenAICompatibleClient(httpClient: httpClient)

        let models = try await client.listModels(
            configuration: OpenAICompatibleConfiguration(baseURL: "https://api.openai.com"),
            apiKey: "test-key"
        )

        XCTAssertEqual(models, ["gpt-4o-mini", "gpt-4o"])

        let recordedRequests = await recorder.requests
        let request = try XCTUnwrap(recordedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/models")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
    }

    func testListModels401MapsToUnauthorized() async {
        let client = OpenAICompatibleClient(
            httpClient: StubHTTPClient(
                recorder: RequestRecorder(),
                result: .success((Data("{}".utf8), Self.httpResponse(statusCode: 401)))
            )
        )

        do {
            _ = try await client.listModels(
                configuration: OpenAICompatibleConfiguration(),
                apiKey: "test-key"
            )
            XCTFail("Expected listModels to throw")
        } catch {
            XCTAssertEqual(error as? OpenAICompatibleClientError, .unauthorized)
        }
    }

    func testListModelsMalformedPayloadMapsToParseFailure() async {
        let client = OpenAICompatibleClient(
            httpClient: StubHTTPClient(
                recorder: RequestRecorder(),
                result: .success((Data(#"{"object":"list"}"#.utf8), Self.httpResponse(statusCode: 200)))
            )
        )

        do {
            _ = try await client.listModels(
                configuration: OpenAICompatibleConfiguration(),
                apiKey: "test-key"
            )
            XCTFail("Expected listModels to throw")
        } catch {
            XCTAssertEqual(error as? OpenAICompatibleClientError, .parseFailed)
        }
    }

    func testHTTP401MapsToUnauthorized() async {
        await assertError(
            result: .success((Data("{}".utf8), Self.httpResponse(statusCode: 401))),
            expected: .unauthorized
        )
    }

    func testHTTP404ExtractsServerErrorDetail() async {
        let errorPayload = Data(#"{"error":{"message":"The model 'deepseek-v4-flash' does not exist","code":"model_not_found"}}"#.utf8)
        await assertError(
            result: .success((errorPayload, Self.httpResponse(statusCode: 404))),
            expected: .requestFailed(message: "The model 'deepseek-v4-flash' does not exist")
        )
    }

    func testEmptyResponseContentMapsToEmptyResponse() async {
        await assertError(
            result: .success((
                Self.responsePayload(content: " \n\t "),
                Self.httpResponse(statusCode: 200)
            )),
            expected: .emptyResponse
        )
    }

    func testMalformedPayloadMapsToParseFailure() async {
        await assertError(
            result: .success((Data(#"{"choices":[]}"#.utf8), Self.httpResponse(statusCode: 200))),
            expected: .parseFailed
        )
    }

    func testCompleteParsesSSEResponseWithCRLFCommentsAndReasoning() async throws {
        var payload = Data([0xEF, 0xBB, 0xBF])
        let sse = [
            ": OPENROUTER PROCESSING",
            "",
            "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}   ",
            "   ",
            "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Step 1 \"}}]}",
            "",
            "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"done\"}}]}",
            "",
            "data: {\"choices\":[{\"delta\":{\"content\":\"Hello \"}}]}",
            "",
            "data: {\"choices\":[{\"delta\":{\"content\":\"world  \"}}]}  ",
            "",
            "data: {\"choices\":[],\"usage\":{\"total_tokens\":12}}",
            "",
            "data:   [DONE]   ",
            "",
        ].joined(separator: "\r\n")
        payload.append(Data(sse.utf8))

        let client = OpenAICompatibleClient(
            httpClient: StubHTTPClient(
                recorder: RequestRecorder(),
                result: .success((
                    payload,
                    Self.httpResponse(
                        statusCode: 200,
                        headers: ["Content-Type": "text/event-stream; charset=utf-8"]
                    )
                ))
            )
        )

        let result = try await client.complete(
            prompt: "Hello",
            systemPrompt: nil,
            configuration: OpenAICompatibleConfiguration(),
            apiKey: "test-key"
        )

        XCTAssertEqual(result.text, "Hello world")
        XCTAssertEqual(result.reasoningText, "Step 1 done")
    }

    func testCompleteParsesSSEPayloadWithoutEventStreamContentType() async throws {
        let sse = "data:{\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\ndata: [DONE]\n\n"
        let client = OpenAICompatibleClient(
            httpClient: StubHTTPClient(
                recorder: RequestRecorder(),
                result: .success((
                    Data(sse.utf8),
                    Self.httpResponse(statusCode: 200, headers: ["Content-Type": "text/plain"])
                ))
            )
        )

        let result = try await client.complete(
            prompt: "Hello",
            systemPrompt: nil,
            configuration: OpenAICompatibleConfiguration(),
            apiKey: "test-key"
        )

        XCTAssertEqual(result.text, "你好")
        XCTAssertNil(result.reasoningText)
    }

    func testSSEParserHandlesByteByByteChunkedUTF8SplitCRLFAndBOM() throws {
        var stream = Data([0xEF, 0xBB, 0xBF])
        let body =
            "data: {\"choices\":[\r\n" +
            "data:   {\"delta\":{\"content\":\"你好\"}}\r\n" +
            "data: ]}\r\n\r\n" +
            "data: {\"choices\":[{\"delta\":{\"content\":\"🚀世界\"}}]}\r\r" +
            "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"思考中\"}}]}"
        stream.append(Data(body.utf8))

        for chunkSize in [1, 2, 3, 7] {
            var parser = OpenAISSEStreamParser()
            var index = stream.startIndex
            while index < stream.endIndex {
                let nextIndex = stream.index(index, offsetBy: chunkSize, limitedBy: stream.endIndex) ?? stream.endIndex
                try parser.append(Data(stream[index ..< nextIndex]))
                index = nextIndex
            }

            let parsed = try parser.finish()
            XCTAssertEqual(parsed.content, "你好🚀世界", "Failed at chunkSize=\(chunkSize)")
            XCTAssertEqual(parsed.reasoningContent, "思考中", "Failed at chunkSize=\(chunkSize)")
        }
    }

    func testCompleteSurfacesSSEMidStreamErrorPayload() async {
        let inlineErrorSSE =
            "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\r\n\r\n" +
            "data: {\"error\":{\"message\":\"Rate limit exceeded\"}}\r\n\r\n"
        await assertError(
            result: .success((
                Data(inlineErrorSSE.utf8),
                Self.httpResponse(statusCode: 200, headers: ["Content-Type": "text/event-stream"])
            )),
            expected: .requestFailed(message: "Rate limit exceeded")
        )

        let namedEventErrorSSE =
            "event: error  \r\n" +
            "data: {\"error\":{\"message\":\"Upstream overloaded\"}}\r\n\r\n"
        await assertError(
            result: .success((
                Data(namedEventErrorSSE.utf8),
                Self.httpResponse(statusCode: 200, headers: ["Content-Type": "text/event-stream"])
            )),
            expected: .requestFailed(message: "Upstream overloaded")
        )
    }

    func testCompleteMapsMalformedSSEChunkAndEmptySSEStream() async {
        let malformedSSE =
            "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n" +
            "data: {\"choices\":[{\"delta\":{\"content\":\"broken\n\n"
        await assertError(
            result: .success((
                Data(malformedSSE.utf8),
                Self.httpResponse(statusCode: 200, headers: ["Content-Type": "text/event-stream"])
            )),
            expected: .parseFailed
        )

        let doneOnlySSE = "data: [DONE]   \r\n\r\n"
        await assertError(
            result: .success((
                Data(doneOnlySSE.utf8),
                Self.httpResponse(statusCode: 200, headers: ["Content-Type": "text/event-stream"])
            )),
            expected: .emptyResponse
        )
    }

    func testCompletePrefersJSONOverEventStreamContentTypeWhenBodyIsJSON() async throws {
        let client = OpenAICompatibleClient(
            httpClient: StubHTTPClient(
                recorder: RequestRecorder(),
                result: .success((
                    Self.responsePayload(content: "Hello from JSON"),
                    Self.httpResponse(
                        statusCode: 200,
                        headers: ["Content-Type": "text/event-stream; charset=utf-8"]
                    )
                ))
            )
        )

        let result = try await client.complete(
            prompt: "Hello",
            systemPrompt: nil,
            configuration: OpenAICompatibleConfiguration(),
            apiKey: "test-key"
        )
        XCTAssertEqual(result.text, "Hello from JSON")

        await assertError(
            result: .success((
                Data(#"{"error":{"message":"Insufficient balance"}}"#.utf8),
                Self.httpResponse(statusCode: 200, headers: ["Content-Type": "text/event-stream"])
            )),
            expected: .requestFailed(message: "Insufficient balance")
        )
    }

    func testCompleteIgnoresFalsyAndEmptySSEErrorFields() async throws {
        for sse in [
            "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}],\"error\":false}\r\n\r\ndata: [DONE]\r\n\r\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}],\"error\":\"\"}\r\n\r\ndata: [DONE]\r\n\r\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}],\"error\":{}}\r\n\r\ndata: [DONE]\r\n\r\n",
        ] {
            let client = OpenAICompatibleClient(
                httpClient: StubHTTPClient(
                    recorder: RequestRecorder(),
                    result: .success((
                        Data(sse.utf8),
                        Self.httpResponse(statusCode: 200, headers: ["Content-Type": "text/event-stream"])
                    ))
                )
            )
            let result = try await client.complete(
                prompt: "Hello",
                systemPrompt: nil,
                configuration: OpenAICompatibleConfiguration(),
                apiKey: "test-key"
            )
            XCTAssertEqual(result.text, "Hello")
        }
    }

    func testNon2xxErrorExtractionRejectsMalformedJSONAndMarkup() async {
        await assertError(
            result: .success((
                Data(#"{"error":{"message":"echoed secret"#.utf8),
                Self.httpResponse(statusCode: 500)
            )),
            expected: .requestFailed(message: "HTTP 500")
        )

        await assertError(
            result: .success((
                Data(#"[{"prompt":"secret"#.utf8),
                Self.httpResponse(statusCode: 401)
            )),
            expected: .unauthorized
        )

        await assertError(
            result: .success((
                Data(#"{"prompt":"secret user input","status":500}"#.utf8),
                Self.httpResponse(statusCode: 500)
            )),
            expected: .requestFailed(message: "HTTP 500")
        )

        await assertError(
            result: .success((
                Data("<!DOCTYPE html><body>502 Bad Gateway</body>".utf8),
                Self.httpResponse(statusCode: 502)
            )),
            expected: .requestFailed(message: "HTTP 502")
        )

        await assertError(
            result: .success((
                Data(#"{"error":"rate_limit_exceeded"}"#.utf8),
                Self.httpResponse(statusCode: 429)
            )),
            expected: .requestFailed(message: "rate_limit_exceeded")
        )

        await assertError(
            result: .success((
                Data(#"{"detail":"Invalid model"}"#.utf8),
                Self.httpResponse(statusCode: 400)
            )),
            expected: .requestFailed(message: "Invalid model")
        )

        await assertError(
            result: .success((
                Data(#"[{"error":{"message":"API key invalid"}}]"#.utf8),
                Self.httpResponse(statusCode: 403)
            )),
            expected: .unauthorized(message: "API key invalid")
        )

        await assertError(
            result: .success((
                Data("data: {\"error\":{\"message\":\"Quota exceeded\"}}\r\n\r\n".utf8),
                Self.httpResponse(statusCode: 429)
            )),
            expected: .requestFailed(message: "Quota exceeded")
        )

        let multiEventMetadataSSE =
            "event: message_start\r\n" +
            "data: {\"id\":\"req-1\"}\r\n\r\n" +
            "event: error\r\n" +
            "data: {\"error\":{\"message\":\"Overloaded\"}}\r\n\r\n"
        await assertError(
            result: .success((
                Data(multiEventMetadataSSE.utf8),
                Self.httpResponse(statusCode: 429, headers: ["Content-Type": "text/event-stream"])
            )),
            expected: .requestFailed(message: "Overloaded")
        )

        let multiEventPartialSSE =
            "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\r\n\r\n" +
            "data: {\"error\":{\"message\":\"Upstream stream aborted\"}}\r\n\r\n"
        await assertError(
            result: .success((
                Data(multiEventPartialSSE.utf8),
                Self.httpResponse(statusCode: 500, headers: ["Content-Type": "text/event-stream"])
            )),
            expected: .requestFailed(message: "Upstream stream aborted")
        )

        await assertError(
            result: .success((
                Data("  data: plain text error message".utf8),
                Self.httpResponse(statusCode: 500)
            )),
            expected: .requestFailed(message: "data: plain text error message")
        )

        await assertError(
            result: .success((
                Data("Upstream temporarily unavailable".utf8),
                Self.httpResponse(statusCode: 503)
            )),
            expected: .requestFailed(message: "Upstream temporarily unavailable")
        )
    }

    func testHTTP200WithExplicitErrorObjectSurfacesServerMessage() async {
        await assertError(
            result: .success((
                Data(#"{"error":{"message":"Insufficient balance"}}"#.utf8),
                Self.httpResponse(statusCode: 200)
            )),
            expected: .requestFailed(message: "Insufficient balance")
        )

        await assertError(
            result: .success((
                Data(#"{"choices":[],"error":{"message":"Insufficient balance"}}"#.utf8),
                Self.httpResponse(statusCode: 200)
            )),
            expected: .requestFailed(message: "Insufficient balance")
        )

        let modelsClient = OpenAICompatibleClient(
            httpClient: StubHTTPClient(
                recorder: RequestRecorder(),
                result: .success((
                    Data(#"{"data":[],"error":{"message":"API key disabled"}}"#.utf8),
                    Self.httpResponse(statusCode: 200)
                ))
            )
        )
        do {
            _ = try await modelsClient.listModels(
                configuration: OpenAICompatibleConfiguration(),
                apiKey: "test-key"
            )
            XCTFail("Expected listModels to throw")
        } catch {
            XCTAssertEqual(error as? OpenAICompatibleClientError, .requestFailed(message: "API key disabled"))
        }
    }

    func testCompleteAndListModelsPropagateCancellation() async {
        for transportError in [CancellationError() as Error, URLError(.cancelled) as Error] {
            let client = OpenAICompatibleClient(
                httpClient: StubHTTPClient(recorder: RequestRecorder(), result: .failure(transportError))
            )

            do {
                _ = try await client.complete(
                    prompt: "请处理",
                    systemPrompt: nil,
                    configuration: OpenAICompatibleConfiguration(),
                    apiKey: "test-key"
                )
                XCTFail("Expected complete to throw CancellationError")
            } catch is CancellationError {
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }

            do {
                _ = try await client.listModels(
                    configuration: OpenAICompatibleConfiguration(),
                    apiKey: "test-key"
                )
                XCTFail("Expected listModels to throw CancellationError")
            } catch is CancellationError {
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }
        }

        let recorder = RequestRecorder()
        let client = OpenAICompatibleClient(
            httpClient: StubHTTPClient(
                recorder: recorder,
                result: .success((Self.responsePayload(content: "ok"), Self.httpResponse(statusCode: 200)))
            )
        )
        let cancelledTask = Task { () throws -> AIProcessResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.complete(
                prompt: "请处理",
                systemPrompt: nil,
                configuration: OpenAICompatibleConfiguration(),
                apiKey: "test-key"
            )
        }

        do {
            _ = try await cancelledTask.value
            XCTFail("Expected cancelled task to throw CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let recordedRequests = await recorder.requests
        XCTAssertTrue(recordedRequests.isEmpty)

        let cancelledParserTask = Task { () throws -> OpenAISSEStreamParser.ParsedResponse in
            withUnsafeCurrentTask { $0?.cancel() }
            var parser = OpenAISSEStreamParser()
            try parser.append(Data("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n".utf8))
            return try parser.finish()
        }

        do {
            _ = try await cancelledParserTask.value
            XCTFail("Expected cancelled parser task to throw CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    // MARK: - Helpers

    private static func responsePayload(content: String, reasoningContent: String? = nil) -> Data {
        if let reasoningContent {
            return Data(
                """
                {
                  "choices": [
                    {
                      "message": {
                        "content": \(String(reflecting: content)),
                        "reasoning_content": \(String(reflecting: reasoningContent))
                      }
                    }
                  ]
                }
                """.utf8
            )
        }

        return Data(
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

    private static func httpResponse(
        statusCode: Int,
        headers: [String: String]? = nil
    ) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://api.openai.com/v1/chat/completions")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: headers
        )!
    }

    private static func requestBody(from request: URLRequest) throws -> RequestBody {
        let data = try XCTUnwrap(request.httpBody)
        return try JSONDecoder().decode(RequestBody.self, from: data)
    }

    private func assertError(
        result: Result<(Data, HTTPURLResponse), Error>,
        expected: OpenAICompatibleClientError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let client = OpenAICompatibleClient(
            httpClient: StubHTTPClient(recorder: RequestRecorder(), result: result)
        )

        do {
            _ = try await client.complete(
                prompt: "请处理",
                systemPrompt: nil,
                configuration: OpenAICompatibleConfiguration(),
                apiKey: "test-key"
            )
            XCTFail("Expected complete to throw", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? OpenAICompatibleClientError, expected, file: file, line: line)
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

private struct StubHTTPClient: AIAssistantHTTPClient {
    let recorder: RequestRecorder
    let result: Result<(Data, HTTPURLResponse), Error>

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        await recorder.record(request)
        return try result.get()
    }
}

private struct RequestBody: Decodable {
    struct Message: Decodable {
        let role: String
        let content: String
    }

    let model: String
    let messages: [Message]
    let temperature: Double
    let reasoning: Bool?
    let stream: Bool
}
