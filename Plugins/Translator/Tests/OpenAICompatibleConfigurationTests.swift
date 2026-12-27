import Foundation
import XCTest
@testable import TranslatorPlugin

@MainActor
final class OpenAICompatibleConfigurationTests: XCTestCase {
    func testEndpointNormalizationPreservesProviderPathsAndPresets() throws {
        let cases = [
            (TranslatorServicePreset.openAI.baseURL, "https://api.openai.com/v1/chat/completions"),
            (TranslatorServicePreset.deepSeek.baseURL, "https://api.deepseek.com/chat/completions"),
            (TranslatorServicePreset.gemini.baseURL, "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"),
            ("https://gateway.example.com/v1/", "https://gateway.example.com/v1/chat/completions"),
            ("https://gateway.example.com/openai/v1/chat/completions", "https://gateway.example.com/openai/v1/chat/completions"),
            ("https://provider.example.com/api/v4/chat/completions", "https://provider.example.com/api/v4/chat/completions"),
            ("https://generativelanguage.googleapis.com/v1beta/openai", "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"),
            ("https://ark.cn-beijing.volces.com/api/v3", "https://ark.cn-beijing.volces.com/api/v3/chat/completions"),
            ("https://open.bigmodel.cn/api/paas/v4/", "https://open.bigmodel.cn/api/paas/v4/chat/completions"),
            (
                "https://my-resource.openai.azure.com/openai/deployments/gpt-4o?api-version=2024-10-21",
                "https://my-resource.openai.azure.com/openai/deployments/gpt-4o/chat/completions?api-version=2024-10-21"
            ),
            ("http://10.0.0.10:8000/gateway/v1/chat/completions", "http://10.0.0.10:8000/gateway/v1/chat/completions"),
            ("http://[fd12:3456::1]:8000/gateway/v1/", "http://[fd12:3456::1]:8000/gateway/v1/chat/completions"),
        ]
        for (baseURL, expected) in cases {
            let configuration = OpenAICompatibleConfiguration(baseURL: baseURL)
            XCTAssertEqual(try configuration.endpointURL().absoluteString, expected, baseURL)
        }
    }

    func testEndpointRejectsInvalidOrInsecureConfiguration() {
        let cases: [(String, OpenAICompatibleConfiguration, OpenAICompatibleConfigurationError)] = [
            ("missing text placeholder", .init(promptTemplate: "Translate {{source_language}}"), .missingTextPlaceholder),
            ("blank URL", .init(baseURL: "  "), .blankBaseURL),
            ("missing host", .init(baseURL: "https:///v1"), .invalidBaseURL),
            ("malformed URL", .init(baseURL: "not-a-url"), .invalidBaseURL),
            ("unsupported scheme", .init(baseURL: "ftp://example.com"), .invalidBaseURL),
            ("insecure remote endpoint", .init(baseURL: "http://gateway.example.com"), .invalidBaseURL),
            ("blank model", .init(model: "  "), .blankModel),
        ]
        for (label, configuration, expected) in cases {
            XCTAssertEqual(configuration.validationError, expected, label)
            XCTAssertThrowsError(try configuration.endpointURL(), label) { error in
                XCTAssertEqual(error as? OpenAICompatibleConfigurationError, expected, label)
            }
        }
    }

    func testLoopbackHTTPBaseURLIsAllowedForLocalGateways() throws {
        for baseURL in ["http://localhost:11434", "http://127.0.0.1:11434", "http://[::1]:11434"] {
            let configuration = OpenAICompatibleConfiguration(baseURL: baseURL)
            XCTAssertNil(configuration.validationError, baseURL)
            XCTAssertTrue(try configuration.endpointURL().absoluteString.contains("/v1/chat/completions"), baseURL)
        }
    }

    func testHTTPAllowsOnlyPrivateLiteralAddressRanges() throws {
        let allowedHosts = [
            "10.0.0.1", "10.255.255.254", "172.16.0.1", "172.31.255.254",
            "192.168.0.1", "192.168.255.254", "[fc00::1]", "[FD12:3456::1]",
        ]
        for host in allowedHosts {
            let configuration = OpenAICompatibleConfiguration(baseURL: "http://\(host):8000")
            XCTAssertNil(configuration.validationError, host)
            XCTAssertNoThrow(try configuration.endpointURL(), host)
        }

        let rejectedHosts = [
            "11.0.0.1", "172.15.255.254", "172.32.0.1", "192.169.0.1",
            "100.64.0.1", "169.254.1.1", "[fe80::1]", "[2001:db8::1]", "[::ffff:10.0.0.1]",
            "10.0.0.1.example.com", "gateway.local", "gateway", "10.1", "010.0.0.1", "0x0a000001",
        ]
        for host in rejectedHosts {
            let configuration = OpenAICompatibleConfiguration(baseURL: "http://\(host):8000")
            XCTAssertEqual(configuration.validationError, .invalidBaseURL, host)
            XCTAssertThrowsError(try configuration.endpointURL(), host)
        }
    }

    func testAuthenticationHeaderModeResolvesAzureAndStandardHosts() {
        let azureHosts = [
            "my-resource.openai.azure.com",
            "MY-RESOURCE.OPENAI.AZURE.COM",
            "openai.azure.com",
            "my-resource.cognitiveservices.azure.com",
            "my-resource.services.ai.azure.com",
        ]
        for host in azureHosts {
            XCTAssertEqual(OpenAIAuthenticationHeaderMode.resolve(forHost: host), .azureAPIKey, host)
        }

        let bearerHosts: [String?] = [
            "api.openai.com",
            "api.deepseek.com",
            "generativelanguage.googleapis.com",
            "evilopenai.azure.com",
            "openai.azure.com.example.com",
            "",
            nil,
        ]
        for host in bearerHosts {
            XCTAssertEqual(OpenAIAuthenticationHeaderMode.resolve(forHost: host), .bearer, host ?? "nil")
        }
    }
}
