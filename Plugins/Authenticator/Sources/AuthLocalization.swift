import Foundation
import MacToolsPluginKit

let authLocalization = PluginLocalization(bundle: Bundle(for: AuthenticatorPluginFactory.self))

func authNumber(_ value: Int) -> String {
    value.formatted(.number.grouping(.never).locale(PluginRuntimeLocalization.locale))
}

func authAccountCount(_ count: Int) -> String {
    authLocalization.format("account.count", defaultValue: "%@ 个账户", authNumber(count))
}

func authAccessibilityList(_ values: [String]) -> String {
    let formatter = ListFormatter()
    formatter.locale = PluginRuntimeLocalization.locale
    return formatter.string(from: values) ?? values.joined(separator: ", ")
}
