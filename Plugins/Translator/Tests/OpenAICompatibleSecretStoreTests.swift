import Foundation
import XCTest
@testable import TranslatorPlugin

final class OpenAICompatibleSecretStoreTests: XCTestCase {
    private var service: String!
    private var profileID: String!
    private var store: OpenAICompatibleSecretStore!

    override func setUpWithError() throws {
        try super.setUpWithError()

        service = "cc.ggbond.mactools.translator.tests.\(UUID().uuidString)"
        profileID = UUID().uuidString
        store = OpenAICompatibleSecretStore(service: service, releaseChannel: "stable")
        try store.deleteAPIKey(forProfileID: profileID)
    }

    override func tearDownWithError() throws {
        if let profileID {
            try store?.deleteAPIKey(forProfileID: profileID)
        }
        store = nil
        profileID = nil
        service = nil

        try super.tearDownWithError()
    }

    func testSaveLoadContainsDeleteAPIKeyForProfile() throws {
        XCTAssertFalse(try store.containsAPIKey(forProfileID: profileID))

        try store.saveAPIKey("  sk-test-value  ", forProfileID: profileID)

        XCTAssertTrue(try store.containsAPIKey(forProfileID: profileID))
        XCTAssertEqual(try store.loadAPIKey(forProfileID: profileID), "sk-test-value")

        try store.deleteAPIKey(forProfileID: profileID)

        XCTAssertFalse(try store.containsAPIKey(forProfileID: profileID))
        XCTAssertNil(try store.loadAPIKey(forProfileID: profileID))
    }

    func testNightlyServiceNamePreservesExistingStableNamespace() {
        for channel in [nil, "stable", "development", "unknown"] {
            XCTAssertEqual(
                OpenAICompatibleSecretStore(releaseChannel: channel).service,
                "cc.ggbond.mactools.translator"
            )
        }
        XCTAssertEqual(
            OpenAICompatibleSecretStore(releaseChannel: "nightly").service,
            "cc.ggbond.mactools.translator.nightly"
        )
    }

    func testNightlySecretWritesAndDeletesDoNotAffectStable() throws {
        let nightly = OpenAICompatibleSecretStore(service: service, releaseChannel: "nightly")
        defer {
            try? nightly.deleteAPIKey(forProfileID: profileID)
            try? store.deleteAPIKey(forProfileID: profileID)
        }

        try store.saveAPIKey("stable-profile-key", forProfileID: profileID)
        XCTAssertNil(try nightly.loadAPIKey(forProfileID: profileID))

        try nightly.saveAPIKey("nightly-profile-key", forProfileID: profileID)
        try nightly.saveAPIKey("updated-nightly-profile-key", forProfileID: profileID)
        XCTAssertEqual(try nightly.loadAPIKey(forProfileID: profileID), "updated-nightly-profile-key")

        try nightly.deleteAPIKey(forProfileID: profileID)
        XCTAssertEqual(try store.loadAPIKey(forProfileID: profileID), "stable-profile-key")
    }

    func testSavingBlankDeletesExistingAPIKey() throws {
        try store.saveAPIKey("sk-test-value", forProfileID: profileID)

        try store.saveAPIKey("   \n\t  ", forProfileID: profileID)

        XCTAssertNil(try store.loadAPIKey(forProfileID: profileID))
    }

    func testLoadAPIKeyThrowsWhenStoredDataIsNotUTF8() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service!,
            kSecAttrAccount as String: OpenAICompatibleSecretStore.account(profileID: profileID),
            kSecValueData as String: Data([0xFF, 0xFE]),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        XCTAssertEqual(status, errSecSuccess)

        XCTAssertThrowsError(try store.loadAPIKey(forProfileID: profileID)) { error in
            XCTAssertEqual(error as? OpenAICompatibleSecretStoreError, .unexpectedItemData)
        }
    }
}
