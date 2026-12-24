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
        XCTAssertEqual(request.timeoutInterval, 30)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "api-key"), "test-key")

        let json = try Self.requestJSON(from: request)
        XCTAssertNil(json["temperature"])
        XCTAssertNil(json["reasoning_effort"])

        let body = try Self.requestBody(from: request)
        XCTAssertEqual(body.model, "gpt-test")
        XCTAssertEqual(body.stream, false)
        XCTAssertEqual(body.messages.count, 1)
        XCTAssertEqual(body.messages.first?.role, "user")

        let prompt = try XCTUnwrap(body.messages.first?.content)
        XCTAssertTrue(prompt.contains("English"))
        XCTAssertTrue(prompt.contains("Simplified Chinese"))
        XCTAssertTrue(prompt.contains("Hello"))
    }

    func testReasoningEffortIsSentOnlyForExactDeepSeekHostAndPresetURLsMatch() async throws {
        let cases: [(label: String, baseURL: String, model: String, expectedURL: String, expectsReasoningEffort: Bool)] = [
            (
                "OpenAI preset",
                TranslatorServicePreset.openAI.baseURL,
                TranslatorServicePreset.openAI.model,
                "https://api.openai.com/v1/chat/completions",
                false
            ),
            (
                "DeepSeek preset",
                TranslatorServicePreset.deepSeek.baseURL,
                TranslatorServicePreset.deepSeek.model,
                "https://api.deepseek.com/chat/completions",
                true
            ),
            (
                "DeepSeek uppercase host",
                "https://API.DEEPSEEK.COM/chat/completions",
                "deepseek-flash",
                "https://API.DEEPSEEK.COM/chat/completions",
                true
            ),
            (
                "DeepSeek subdomain excluded",
                "https://proxy.api.deepseek.com/chat/completions",
                "deepseek-flash",
                "https://proxy.api.deepseek.com/chat/completions",
                false
            ),
            (
                "Gemini preset",
                TranslatorServicePreset.gemini.baseURL,
                TranslatorServicePreset.gemini.model,
                "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
                false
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
                model: entry.model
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
            if entry.expectsReasoningEffort {
                XCTAssertEqual(json["reasoning_effort"] as? String, "none", entry.label)
            } else {
                XCTAssertNil(json["reasoning_effort"], entry.label)
            }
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

    func testSuccessResponseDoesNotRequireAssistantRole() async throws {
        let client = OpenAICompatibleClient(
            httpClient: StubTranslatorHTTPClient(
                recorder: RequestRecorder(),
                result: .success((
                    Self.responsePayload(content: "Hola"),
                    Self.httpResponse(statusCode: 200)
                ))
            )
        )

        let result = try await client.translate(
            text: "Hello",
            languageSelection: TranslatorLanguageSelection(source: .english, target: .spanish),
            configuration: OpenAICompatibleConfiguration(),
            apiKey: "test-key"
        )

        XCTAssertEqual(result.text, "Hola")
    }

    func testErrorMappingsDistinguishTimeoutUnauthorizedAndFailures() async {
        let cases: [(String, Result<(Data, HTTPURLResponse), Error>, OpenAICompatibleClientError)] = [
            ("HTTP 500", .success((Data("{}".utf8), Self.httpResponse(statusCode: 500))), .requestFailed),
            ("HTTP 401", .success((Data("{}".utf8), Self.httpResponse(statusCode: 401))), .unauthorized),
            ("HTTP 403", .success((Data("{}".utf8), Self.httpResponse(statusCode: 403))), .unauthorized),
            ("HTTP 408", .success((Data("{}".utf8), Self.httpResponse(statusCode: 408))), .timedOut),
            ("HTTP 504", .success((Data("{}".utf8), Self.httpResponse(statusCode: 504))), .timedOut),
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

    private static func httpResponse(statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://api.openai.com/v1/chat/completions")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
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

private struct StubTranslatorHTTPClient: TranslatorHTTPClient {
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
    let stream: Bool
}
