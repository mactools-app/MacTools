import Foundation
import Security

/// Writes battery charge-control SMC values via the bundled privileged helper.
/// Follows the same setuid-helper + AppleScript install pattern used by
/// `FanControlSMCWriter`, with helper-side handling of CHTE / CH0B+CH0C /
/// BCLM key probing and SMC adapter-isolation force-discharge.
@MainActor
final class BatteryChargeLimitWriter: BatteryChargeLimitWriting {
    private enum Helper {
        static let bundledName = "mactools-battery-smc-helper"
        static let bundledSubdirectory = "SMCHelper"
        static let installPath = "/Library/PrivilegedHelperTools/cc.ggbond.mactools.battery-charge-limit.smc-helper"
        static let installDirectory = "/Library/PrivilegedHelperTools"
    }

    private nonisolated static let helperQueue = DispatchQueue(
        label: "cc.ggbond.mactools.battery-smc-helper",
        qos: .utility
    )

    private let fileManager: FileManager
    private let resourceBundle: Bundle
    let helperInstallPath: String

    private var resolvedHelperPath: String?
    private var verifiedHelper: (bundleURL: URL, modificationDate: Date, fileSize: Int64)?
    private var cachedCapabilities: BatterySMCCapabilities?

    init(
        resourceBundle: Bundle = .main,
        fileManager: FileManager = .default,
        releaseChannel: String? = Bundle.main.object(forInfoDictionaryKey: "MTReleaseChannel") as? String
    ) {
        self.resourceBundle = resourceBundle
        self.fileManager = fileManager
        self.helperInstallPath = Helper.installPath + (releaseChannel == "nightly" ? ".nightly" : "")
    }

    // MARK: - Public API

    var isHelperAvailable: Bool { bundledHelperURL != nil }

    var isInstalledHelperAvailable: Bool {
        guard let bundledHelperURL else {
            return false
        }

        return installedHelperPath(matching: bundledHelperURL) != nil
    }

    func probeCapabilities() -> BatterySMCCapabilities {
        if let cached = cachedCapabilities { return cached }

        let resolvedPath: String
        switch helperPath() {
        case .success(let p): resolvedPath = p
        case .failure: return .none
        }

        let output = Self.helperQueue.sync {
            Self.runHelperProcessCapturingOutput(path: resolvedPath, args: ["probe"])
        }
        return parseAndCacheCapabilities(from: output)
    }

    func probeCapabilitiesAsync() async -> BatterySMCCapabilities {
        if let cached = cachedCapabilities { return cached }

        let resolvedPath: String
        switch helperPath() {
        case .success(let p): resolvedPath = p
        case .failure: return .none
        }

        let output = await withCheckedContinuation { continuation in
            Self.helperQueue.async {
                continuation.resume(returning: Self.runHelperProcessCapturingOutput(path: resolvedPath, args: ["probe"]))
            }
        }
        return parseAndCacheCapabilities(from: output)
    }

    private func parseAndCacheCapabilities(from output: String?) -> BatterySMCCapabilities {
        guard let json = output, let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Bool]
        else {
            return .none
        }

        let caps = BatterySMCCapabilities(
            hasCHTE: dict["CHTE"] ?? false,
            hasCH0BC: dict["CH0B_CH0C"] ?? false,
            hasBCLM: dict["BCLM"] ?? false,
            hasCH0I: dict["CH0I"] ?? false,
            hasCHIE: dict["CHIE"] ?? false,
            hasCH0J: dict["CH0J"] ?? false
        )
        cachedCapabilities = caps
        return caps
    }

    @discardableResult
    func inhibitCharging(limitPercent: Int) -> BatteryChargeWriteError? {
        let path: String
        switch helperPath() {
        case .success(let p): path = p
        case .failure(let e): return e
        }
        let clamped = max(BatteryChargeLimits.minimumPercent, min(BatteryChargeLimits.maximumPercent, limitPercent))
        if !runHelper(path: path, args: ["inhibit", "\(clamped)"]) {
            return .writeFailed(.inhibitCharging)
        }
        return nil
    }

    @discardableResult
    func inhibitChargingAsync(limitPercent: Int) async -> BatteryChargeWriteError? {
        let path: String
        switch helperPath() {
        case .success(let p): path = p
        case .failure(let e): return e
        }
        let clamped = max(BatteryChargeLimits.minimumPercent, min(BatteryChargeLimits.maximumPercent, limitPercent))
        if !(await runHelperAsync(path: path, args: ["inhibit", "\(clamped)"])) {
            return .writeFailed(.inhibitCharging)
        }
        return nil
    }

    @discardableResult
    func resumeCharging() -> BatteryChargeWriteError? {
        let path: String
        switch helperPath() {
        case .success(let p): path = p
        case .failure(let e): return e
        }
        if !runHelper(path: path, args: ["resume"]) {
            return .writeFailed(.resumeCharging)
        }
        return nil
    }

    @discardableResult
    func resumeChargingAsync() async -> BatteryChargeWriteError? {
        let path: String
        switch helperPath() {
        case .success(let p): path = p
        case .failure(let e): return e
        }
        if !(await runHelperAsync(path: path, args: ["resume"])) {
            return .writeFailed(.resumeCharging)
        }
        return nil
    }

    @discardableResult
    func setForceDischarge(_ on: Bool) -> BatteryChargeWriteError? {
        let path: String
        switch helperPath() {
        case .success(let p): path = p
        case .failure(let e): return e
        }
        if !runHelper(path: path, args: ["discharge", on ? "on" : "off"]) {
            return .writeFailed(.toggleDischarge)
        }
        return nil
    }

    @discardableResult
    func setForceDischargeAsync(_ on: Bool) async -> BatteryChargeWriteError? {
        let path: String
        switch helperPath() {
        case .success(let p): path = p
        case .failure(let e): return e
        }
        if !(await runHelperAsync(path: path, args: ["discharge", on ? "on" : "off"])) {
            return .writeFailed(.toggleDischarge)
        }
        return nil
    }

    // MARK: - Helper install / verification

    private var bundledHelperURL: URL? {
        resourceBundle.url(
            forResource: Helper.bundledName,
            withExtension: nil,
            subdirectory: Helper.bundledSubdirectory
        )
    }

    private func helperPath() -> Result<String, BatteryChargeWriteError> {
        guard let bundledHelperURL else { return .failure(.helperNotFound) }
        guard let bundleURL = Self.enclosingBundleURL(for: bundledHelperURL) else {
            return .failure(.helperVerificationFailed)
        }
        if let installed = installedHelperPath(matching: bundledHelperURL, bundleURL: bundleURL, allowUnverifiedMatch: false) {
            return .success(installed.path)
        }
        guard Self.verifyCodeSignature(at: bundleURL) else {
            verifiedHelper = nil
            return .failure(.helperVerificationFailed)
        }
        if let installed = installedHelperPath(matching: bundledHelperURL, bundleURL: bundleURL, allowUnverifiedMatch: true) {
            verifiedHelper = (bundleURL, installed.modificationDate, installed.fileSize)
            return .success(installed.path)
        }
        if let err = installBundledHelper(from: bundledHelperURL) {
            return .failure(err)
        }
        guard let installed = installedHelperPath(matching: bundledHelperURL, bundleURL: bundleURL, allowUnverifiedMatch: true) else {
            return .failure(.helperInstallFailed(.missingAfterInstall))
        }
        verifiedHelper = (bundleURL, installed.modificationDate, installed.fileSize)
        return .success(installed.path)
    }

    private func installedHelperPath(
        matching bundledHelperURL: URL,
        bundleURL: URL? = nil,
        allowUnverifiedMatch: Bool = true
    ) -> (path: String, modificationDate: Date, fileSize: Int64)? {
        let resolvedBundleURL = bundleURL ?? Self.enclosingBundleURL(for: bundledHelperURL)
        let candidatePath = (resolvedHelperPath.flatMap { isExecutable(at: $0) ? $0 : nil })
            ?? (isExecutable(at: helperInstallPath) ? helperInstallPath : nil)
        guard let candidatePath else {
            verifiedHelper = nil
            return nil
        }
        guard let match = installedHelperMatchesBundled(
            installedPath: candidatePath,
            bundledURL: bundledHelperURL,
            bundleURL: resolvedBundleURL,
            allowUnverifiedMatch: allowUnverifiedMatch
        ) else {
            if allowUnverifiedMatch {
                verifiedHelper = nil
            }
            return nil
        }
        resolvedHelperPath = candidatePath
        return (candidatePath, match.modificationDate, match.fileSize)
    }

    private func isExecutable(at path: String) -> Bool {
        fileManager.isExecutableFile(atPath: path)
    }

    private func installedHelperMatchesBundled(
        installedPath: String,
        bundledURL: URL,
        bundleURL: URL?,
        allowUnverifiedMatch: Bool
    ) -> (modificationDate: Date, fileSize: Int64)? {
        guard let installedAttrs = try? fileManager.attributesOfItem(atPath: installedPath),
              let installedSize = installedAttrs[.size] as? NSNumber,
              let installedModifiedAt = installedAttrs[.modificationDate] as? Date,
              let bundledAttrs = try? fileManager.attributesOfItem(atPath: bundledURL.path),
              let bundledSize = bundledAttrs[.size] as? NSNumber,
              let bundledModifiedAt = bundledAttrs[.modificationDate] as? Date
        else {
            return nil
        }
        guard installedSize == bundledSize,
              installedModifiedAt.timeIntervalSince(bundledModifiedAt) >= -1
        else {
            return nil
        }
        let sizeValue = installedSize.int64Value
        if let bundleURL,
           let cached = verifiedHelper,
           cached.bundleURL == bundleURL,
           cached.modificationDate == installedModifiedAt,
           cached.fileSize == sizeValue {
            return (installedModifiedAt, sizeValue)
        }
        guard allowUnverifiedMatch,
              let installedData = try? Data(contentsOf: URL(fileURLWithPath: installedPath)),
              let bundledData = try? Data(contentsOf: bundledURL),
              installedData == bundledData
        else {
            return nil
        }
        return (installedModifiedAt, sizeValue)
    }

    private static func enclosingBundleURL(for helperURL: URL) -> URL? {
        var current = helperURL.deletingLastPathComponent()
        while current.path != "/" {
            if current.pathExtension == "bundle" {
                return current
            }
            current.deleteLastPathComponent()
        }
        return nil
    }

    static func verifyCodeSignature(at url: URL) -> Bool {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            BatteryChargeLimitLog.writer.error("SecStaticCodeCreateWithPath failed: \(createStatus)")
            return false
        }
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(
            staticCode,
            SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode),
            nil,
            &error
        )
        if status != errSecSuccess {
            let message = error?.takeRetainedValue().localizedDescription ?? "\(status)"
            BatteryChargeLimitLog.writer.error("codesign verification failed: \(message, privacy: .public)")
            return false
        }
        return true
    }

    private func installBundledHelper(from sourceURL: URL) -> BatteryChargeWriteError? {
        guard isExecutable(at: sourceURL.path) else { return .helperNotFound }

        let command = [
            "/bin/mkdir -p \(shellQuoted(Helper.installDirectory))",
            "/usr/bin/install -o root -g wheel -m 4755 \(shellQuoted(sourceURL.path)) \(shellQuoted(helperInstallPath))",
            "/usr/bin/touch -r \(shellQuoted(sourceURL.path)) \(shellQuoted(helperInstallPath))",
            "/bin/chmod 4755 \(shellQuoted(helperInstallPath))"
        ].joined(separator: " && ")

        let script = "do shell script \"\(appleScriptEscaped(command))\" with administrator privileges"
        var appleScriptError: NSDictionary?
        guard let scriptObject = NSAppleScript(source: script) else {
            return .helperInstallFailed(.authorizationScriptUnavailable)
        }

        _ = scriptObject.executeAndReturnError(&appleScriptError)
        if let appleScriptError {
            let message = appleScriptError["NSAppleScriptErrorMessage"] as? String
                ?? appleScriptError.description
            BatteryChargeLimitLog.writer.error("Battery SMC helper install failed: \(message, privacy: .public)")
            return .helperInstallFailed(.systemMessage(message))
        }

        resolvedHelperPath = nil
        verifiedHelper = nil
        return nil
    }

    @discardableResult
    private func runHelper(path: String, args: [String]) -> Bool {
        let result = Self.helperQueue.sync {
            Self.runHelperProcess(path: path, args: args)
        }
        if result.status == 0 { return true }
        BatteryChargeLimitLog.writer.error(
            "battery-smc-helper failed with status \(result.status): \(result.errorMessage ?? "unknown", privacy: .public)"
        )
        return false
    }

    @discardableResult
    private func runHelperAsync(path: String, args: [String]) async -> Bool {
        let result = await withCheckedContinuation { continuation in
            Self.helperQueue.async {
                continuation.resume(returning: Self.runHelperProcess(path: path, args: args))
            }
        }
        if result.status == 0 { return true }
        BatteryChargeLimitLog.writer.error(
            "battery-smc-helper failed with status \(result.status): \(result.errorMessage ?? "unknown", privacy: .public)"
        )
        return false
    }

    private nonisolated static func runHelperProcess(
        path: String,
        args: [String]
    ) -> (status: Int32, errorMessage: String?) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        task.environment = ["LANG": "C"]
        let errorPipe = Pipe()
        task.standardError = errorPipe

        do {
            try task.run()
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            if task.terminationStatus == 0 { return (0, nil) }

            let message = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (task.terminationStatus, message)
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    private nonisolated static func runHelperProcessCapturingOutput(path: String, args: [String]) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        task.environment = ["LANG": "C"]
        let outputPipe = Pipe()
        task.standardOutput = outputPipe
        task.standardError = Pipe()

        do {
            try task.run()
            let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private func appleScriptEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
