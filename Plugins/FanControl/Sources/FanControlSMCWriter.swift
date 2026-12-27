import Foundation
import Security
import MacToolsPluginKit

// MARK: - FanControlSMCWriter

/// Writes SMC fan control values through MacTools' bundled SMC helper.
/// The helper is copied to `/Library/PrivilegedHelperTools` with root ownership
/// and setuid permissions on first use. The helper itself rejects unprivileged
/// writes and verifies that the SMC value changed before reporting success.
@MainActor
final class FanControlSMCWriter: FanControlSMCWriting {
    private enum Helper {
        static let bundledName = "mactools-fan-smc-helper"
        static let bundledSubdirectory = "SMCHelper"
        static let installPath = "/Library/PrivilegedHelperTools/cc.ggbond.mactools.fan-control.smc-helper"
        static let installDirectory = "/Library/PrivilegedHelperTools"
    }

    private nonisolated static let helperQueue = DispatchQueue(
        label: "cc.ggbond.mactools.fan-smc-helper",
        qos: .utility
    )

    private let fileManager: FileManager
    private let resourceBundle: Bundle
    private let localization: PluginLocalization
    let helperInstallPath: String

    private var resolvedHelperPath: String?
    private var verifiedHelper: (bundleURL: URL, modificationDate: Date, fileSize: Int64)?

    init(
        resourceBundle: Bundle = .main,
        fileManager: FileManager = .default,
        localization: PluginLocalization? = nil,
        releaseChannel: String? = Bundle.main.object(forInfoDictionaryKey: "MTReleaseChannel") as? String
    ) {
        self.resourceBundle = resourceBundle
        self.fileManager = fileManager
        self.localization = localization ?? PluginLocalization(bundle: resourceBundle)
        self.helperInstallPath = Helper.installPath + (releaseChannel == "nightly" ? ".nightly" : "")
    }

    // MARK: - Public API

    typealias WriteError = FanWriteError

    var isHelperAvailable: Bool {
        bundledHelperURL != nil
    }

    var isInstalledHelperAvailable: Bool {
        guard let bundledHelperURL else {
            return false
        }

        return installedHelperPath(matching: bundledHelperURL) != nil
    }

    /// Apply `strategy` to all fans described by `snapshot`.
    /// - Returns: `nil` on success, or an error description on failure.
    @discardableResult
    func apply(strategy: FanControlStrategy, snapshot: FanSnapshot) -> FanWriteError? {
        let resolvedPath: String
        switch helperPath() {
        case .success(let path):
            resolvedPath = path
        case .failure(let error):
            FanControlLog.writer.error("smc-helper not found")
            return error
        }

        let (commands, partialFailure) = Self.commands(for: strategy, snapshot: snapshot)
        var allOK = true
        for args in commands {
            if !runHelper(path: resolvedPath, args: args) { allOK = false }
        }
        return allOK ? nil : .writeFailed(partialFailure)
    }

    @discardableResult
    func applyAsync(strategy: FanControlStrategy, snapshot: FanSnapshot) async -> FanWriteError? {
        let resolvedPath: String
        switch helperPath() {
        case .success(let path):
            resolvedPath = path
        case .failure(let error):
            FanControlLog.writer.error("smc-helper not found")
            return error
        }

        let (commands, partialFailure) = Self.commands(for: strategy, snapshot: snapshot)
        var failures: [(status: Int32, errorMessage: String?)] = []
        for args in commands {
            guard !Task.isCancelled else { return nil }
            let result = await withCheckedContinuation { continuation in
                Self.helperQueue.async {
                    continuation.resume(returning: Self.runHelperProcess(path: resolvedPath, args: args))
                }
            }
            if result.status != 0 {
                failures.append(result)
            }
        }
        guard !Task.isCancelled else { return nil }

        for failure in failures {
            FanControlLog.writer.error(
                "smc-helper failed with status \(failure.status): \(failure.errorMessage ?? "unknown", privacy: .public)"
            )
        }
        return failures.isEmpty ? nil : .writeFailed(partialFailure)
    }

    private static func commands(
        for strategy: FanControlStrategy,
        snapshot: FanSnapshot
    ) -> (commands: [[String]], partialFailure: FanWriteFailure) {
        let fanCount = max(1, snapshot.fanCount)

        switch strategy {
        case .auto:
            return ((0..<fanCount).map { ["auto", "\($0)"] }, .restoreAutoPartial)

        case .fullSpeed:
            let commands = (0..<fanCount).map { i in
                let maxRPM = i < snapshot.fanMaxSpeeds.count
                    ? snapshot.fanMaxSpeeds[i]
                    : FanRPMLimits.fallbackMax
                let safe = max(FanRPMLimits.absoluteMin, min(FanRPMLimits.absoluteMax, maxRPM))
                return ["set", "\(i)", "\(safe)"]
            }
            return (commands, .fullSpeedPartial)

        case .fixed(let rpm):
            let safe = max(FanRPMLimits.absoluteMin, min(FanRPMLimits.absoluteMax, rpm))
            let commands = (0..<fanCount).map { i in
                let perFanMax = i < snapshot.fanMaxSpeeds.count
                    ? snapshot.fanMaxSpeeds[i]
                    : FanRPMLimits.fallbackMax
                let perFanMin = i < snapshot.fanMinSpeeds.count
                    ? snapshot.fanMinSpeeds[i]
                    : FanRPMLimits.fallbackMin
                let clamped = max(perFanMin, min(perFanMax, safe))
                return ["set", "\(i)", "\(clamped)"]
            }
            return (commands, .fixedRPMPartial)
        }
    }

    // MARK: - Private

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

    private var bundledHelperURL: URL? {
        resourceBundle.url(
            forResource: Helper.bundledName,
            withExtension: nil,
            subdirectory: Helper.bundledSubdirectory
        )
    }

    private func helperPath() -> Result<String, FanWriteError> {
        guard let bundledHelperURL else {
            return .failure(.helperNotFound)
        }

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

        if let error = installBundledHelper(from: bundledHelperURL) {
            return .failure(error)
        }

        guard let installed = installedHelperPath(matching: bundledHelperURL, bundleURL: bundleURL, allowUnverifiedMatch: true) else {
            return .failure(.helperInstallFailed(.missingAfterInstall))
        }

        verifiedHelper = (bundleURL, installed.modificationDate, installed.fileSize)
        return .success(installed.path)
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
        guard let installedAttributes = try? fileManager.attributesOfItem(atPath: installedPath),
              Self.helperHasExpectedPrivileges(attributes: installedAttributes),
              let installedSize = installedAttributes[.size] as? NSNumber,
              let installedModifiedAt = installedAttributes[.modificationDate] as? Date,
              let bundledAttributes = try? fileManager.attributesOfItem(atPath: bundledURL.path),
              let bundledSize = bundledAttributes[.size] as? NSNumber,
              let bundledModifiedAt = bundledAttributes[.modificationDate] as? Date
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

    static func helperHasExpectedPrivileges(attributes: [FileAttributeKey: Any]) -> Bool {
        guard let ownerID = attributes[.ownerAccountID] as? NSNumber,
              let groupID = attributes[.groupOwnerAccountID] as? NSNumber,
              let permissions = attributes[.posixPermissions] as? NSNumber
        else {
            return false
        }

        return ownerID.intValue == 0
            && groupID.intValue == 0
            && permissions.intValue & 0o7777 == 0o4755
    }

    private static func enclosingBundleURL(for helperURL: URL) -> URL? {
        var currentURL = helperURL.deletingLastPathComponent()

        while currentURL.path != "/" {
            if currentURL.pathExtension == "bundle" {
                return currentURL
            }
            currentURL.deleteLastPathComponent()
        }

        return nil
    }

    static func verifyCodeSignature(at url: URL) -> Bool {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            FanControlLog.writer.error("SecStaticCodeCreateWithPath failed: \(createStatus)")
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
            FanControlLog.writer.error("codesign verification failed: \(message, privacy: .public)")
            return false
        }
        return true
    }

    private func installBundledHelper(from sourceURL: URL) -> FanWriteError? {
        guard isExecutable(at: sourceURL.path) else {
            return .helperNotFound
        }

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
            FanControlLog.writer.error("SMC helper install failed: \(message, privacy: .public)")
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
        if result.status == 0 {
            return true
        }
        FanControlLog.writer.error(
            "smc-helper failed with status \(result.status): \(result.errorMessage ?? "unknown", privacy: .public)"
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
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            if task.terminationStatus == 0 {
                return (0, nil)
            }

            let errorMessage = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (task.terminationStatus, errorMessage)
        } catch {
            return (-1, error.localizedDescription)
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
