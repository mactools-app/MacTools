import AppKit
import Foundation
import MacToolsPluginKit
import UniformTypeIdentifiers

@MainActor
protocol WebMaskFileSelecting: AnyObject {
    func selectLocalFile() -> URL?
    func promptForText(_ prompt: String) -> String?
}

@MainActor
final class WebMaskFileSelector: WebMaskFileSelecting {
    /// Only HTML documents are selectable. Leaving `.item` in the list would
    /// let the user grant a page read access to any file's parent directory.
    static let allowedContentTypes: [UTType] = [
        .html,
        UTType(filenameExtension: "htm")
    ].compactMap { $0 }

    private let localization: PluginLocalization

    init(localization: PluginLocalization) {
        self.localization = localization
    }

    func selectLocalFile() -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = Self.allowedContentTypes
        panel.message = localization.string(
            "filePicker.message",
            defaultValue: "选择要显示的 HTML 文件（.html / .htm）"
        )
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    func promptForText(_ prompt: String) -> String? {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.informativeText = localization.string(
            "filePicker.remoteHelp",
            defaultValue: "支持 https:// 地址（明文 http:// 仅支持 localhost 或私网 IP 地址）"
        )
        alert.alertStyle = .informational
        alert.addButton(withTitle: localization.string("common.add", defaultValue: "添加"))
        alert.addButton(withTitle: localization.string("common.cancel", defaultValue: "取消"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "https://example.com"
        alert.accessoryView = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
