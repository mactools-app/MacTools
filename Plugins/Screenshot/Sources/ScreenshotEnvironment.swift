import AppKit
import MacToolsPluginKit

/// Owns preferences and auxiliary windows for one enabled plugin instance.
@MainActor
final class ScreenshotEnvironment {
    let storage: any PluginStorage
    private let localization: PluginLocalization
    private var pins: [PinWindow] = []
    private var toast: NSPanel?
    private var toastTask: Task<Void, Never>?
    var savePanel: NSSavePanel?
    private(set) var presentationGeneration: UInt64 = 0

    convenience init(context: PluginRuntimeContext) {
        self.init(storage: context.storage, localization: PluginLocalization(bundle: context.resourceBundle))
    }

    init(storage: any PluginStorage, localization: PluginLocalization) {
        self.storage = storage
        _ = Self.portableStore(storage: storage).recover()
        self.localization = localization
    }

    var saveFolder: URL {
        get {
            if let path = storage.string(forKey: "saveFolder"), path.hasPrefix("/") {
                return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            }
            let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Desktop", isDirectory: true)
            return desktop.appendingPathComponent("screenshot", isDirectory: true)
        }
        set {
            guard newValue.isFileURL else { return }
            storage.set(newValue.standardizedFileURL.path, forKey: "saveFolder")
        }
    }

    /// Recording auto zoom is on by default; the record bar and settings share this preference.
    var recordingAutoZoom: Bool {
        get { storage.object(forKey: "recordingAutoZoom") as? Bool ?? true }
        set {
            guard newValue != recordingAutoZoom,
                  portableStore.commit(["recordingAutoZoom": .boolean(newValue)]) else { return }
            onPersistentPreferencesChange?()
        }
    }

    var onPersistentPreferencesChange: (() -> Void)?
    private static func portableStore(storage: any PluginStorage) -> PortablePreferencesStore {
        PortablePreferencesStore(storage: storage, fields: ["recordingAutoZoom": .boolean(true)])
    }
    private var portableStore: PortablePreferencesStore { Self.portableStore(storage: storage) }
    func portableBackup() -> Data? { portableStore.backup() }
    func restorePortableBackup(_ data: Data) -> Bool {
        let before = recordingAutoZoom
        guard portableStore.restore(data) else { return false }
        if recordingAutoZoom != before { onPersistentPreferencesChange?() }
        return true
    }

    var saveFolderDisplayName: String { FileManager.default.displayName(atPath: saveFolder.path) }

    func string(_ key: String, _ defaultValue: String) -> String {
        localization.string(key, defaultValue: defaultValue)
    }

    func format(_ key: String, _ defaultValue: String, _ arguments: CVarArg...) -> String {
        String(format: string(key, defaultValue), locale: PluginRuntimeLocalization.locale, arguments: arguments)
    }

    func captureErrorDescription(_ error: Error) -> String {
        switch error {
        case CaptureFailure.unavailable:
            return string("capture.unavailable", "无法获取屏幕图像，请检查录屏权限后重试")
        case CaptureFailure.timedOut:
            return string("capture.timedOut", "获取屏幕图像超时，请重试")
        case CaptureFailure.displayChanged:
            return string("capture.displayChanged", "显示器配置已变化，请重新截图")
        case CaptureFailure.invalidRegion:
            return string("capture.invalidRegion", "截图区域无效，请重新选择")
        case is ScreenshotControlError:
            return string("capture.controlsNotReady", "截图控制窗口尚未就绪，请重试")
        default: return error.localizedDescription
        }
    }

    func stamp(for date: Date = Date()) -> String {
        ScreenshotTimestampFormatter.shared.string(from: date)
    }

    func fileURL(prefix: String, ext: String, date: Date = Date()) -> URL {
        saveFolder.appendingPathComponent("\(prefix) \(stamp(for: date)).\(ext)")
    }

    func pin(_ png: Data, at frame: NSRect, bakedShadow: Bool, name: String, isResult: Bool = false) {
        pins.removeAll { !$0.isVisible }
        let window = PinWindow(png: png, at: frame, name: name, isResult: isResult, environment: self)
        window.hasShadow = !bakedShadow
        pins.append(window)
        PluginPresentationSafety.prepareForWindowOrdering(window)
        window.orderFrontRegardless()
        window.makeKey()
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        toast?.orderOut(nil)
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let box = NSStackView()
        box.orientation = .horizontal
        box.spacing = 8
        box.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 18)
        if let image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: nil) {
            let icon = NSImageView(image: image)
            icon.contentTintColor = .labelColor
            icon.symbolConfiguration = .init(pointSize: 15, weight: .medium)
            box.addArrangedSubview(icon)
        }
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        box.addArrangedSubview(label)
        let size = box.fittingSize
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = Glass.wrap(box, radius: size.height / 2, blending: .behindWindow)
        panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - size.width / 2,
                                     y: screen.visibleFrame.minY + 80))
        toast = panel
        PluginPresentationSafety.prepareForWindowOrdering(panel)
        panel.orderFrontRegardless()
        toastTask = Task { [weak self, weak panel] in
            do { try await Task.sleep(for: .seconds(1.8)) }
            catch { return }
            panel?.orderOut(nil)
            if self?.toast === panel { self?.toast = nil }
        }
    }

    func closeAll() {
        presentationGeneration &+= 1
        toastTask?.cancel()
        toastTask = nil
        toast?.orderOut(nil)
        toast = nil
        savePanel?.cancel(nil)
        savePanel = nil
        for pin in pins { pin.close() }
        pins.removeAll()
    }
}

final class ScreenshotTimestampFormatter: @unchecked Sendable {
    static let shared = ScreenshotTimestampFormatter()
    static let filenameDateFormat = "yyyy-MM-dd 'at' HH.mm.ss.SSS"
    static let posixLocale = Locale(identifier: "en_US_POSIX")

    private struct CacheKey: Hashable {
        let format: String
        let localeIdentifier: String
        let timeZone: TimeZone
    }

    private let lock = NSLock()
    private var formatters: [CacheKey: DateFormatter] = [:]

    func string(
        from date: Date,
        format: String = ScreenshotTimestampFormatter.filenameDateFormat,
        locale: Locale = ScreenshotTimestampFormatter.posixLocale,
        timeZone: TimeZone = .current
    ) -> String {
        let key = CacheKey(
            format: format,
            localeIdentifier: locale.identifier,
            timeZone: timeZone
        )
        lock.lock()
        defer { lock.unlock() }
        let formatter: DateFormatter
        if let cached = formatters[key] {
            formatter = cached
        } else {
            let created = DateFormatter()
            created.locale = locale
            created.timeZone = timeZone
            created.dateFormat = format
            formatters[key] = created
            formatter = created
        }
        return formatter.string(from: date)
    }

    var cachedFormatterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return formatters.count
    }
}
