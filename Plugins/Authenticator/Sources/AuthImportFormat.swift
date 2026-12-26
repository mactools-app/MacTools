import Foundation
import UniformTypeIdentifiers

/// The concrete format controls the confirmation and strict decoder.
enum AuthImportFormat: CaseIterable, Sendable {
    case twoFAS, twoFASEncrypted, macTools, otpText, enteHTML, enteEncrypted, qrImage

    var title: String {
        switch self {
        case .twoFAS: authLocalization.string("import.format.twoFAS", defaultValue: "2FAS 备份")
        case .twoFASEncrypted: authLocalization.string("import.format.twoFASEncrypted", defaultValue: "2FAS 加密备份")
        case .macTools: authLocalization.string("import.format.macTools", defaultValue: "MacTools 加密备份")
        case .otpText: authLocalization.string("import.format.otpText", defaultValue: "Ente Auth / otpauth 明文")
        case .enteHTML: authLocalization.string("import.format.enteHTML", defaultValue: "Ente Auth HTML 备份")
        case .enteEncrypted: authLocalization.string("import.format.enteEncrypted", defaultValue: "Ente Auth 加密备份")
        case .qrImage: authLocalization.string("import.format.qr", defaultValue: "二维码图片")
        }
    }

    var detail: String {
        switch self {
        case .twoFAS: authLocalization.string("import.format.twoFAS.detail", defaultValue: ".2fas / .json / .bin，支持版本 3 和 4")
        case .twoFASEncrypted: authLocalization.string("import.format.twoFASEncrypted.detail", defaultValue: ".2fas / .json / .bin，需要原备份密码")
        case .macTools: authLocalization.string("import.format.macTools.detail", defaultValue: ".mtauth，需要原备份密码")
        case .otpText: authLocalization.string("import.format.otpText.detail", defaultValue: "文本文件，每行一个 otpauth:// 链接")
        case .enteHTML: authLocalization.string("import.format.enteHTML.detail", defaultValue: ".html / .htm，包含账户二维码")
        case .enteEncrypted: authLocalization.string("import.format.enteEncrypted.detail", defaultValue: ".json，需要原备份密码")
        case .qrImage: authLocalization.string("import.format.qr.detail", defaultValue: "PNG、JPEG 等包含 otpauth:// 二维码的图片")
        }
    }

    var icon: String {
        switch self {
        case .twoFAS: "doc"
        case .macTools, .twoFASEncrypted: "lock.doc"
        case .otpText: "doc.plaintext"
        case .enteHTML: "doc.richtext"
        case .enteEncrypted: "lock.doc"
        case .qrImage: "qrcode"
        }
    }

    var allowedContentTypes: [UTType] {
        switch self {
        case .twoFAS, .twoFASEncrypted:
            [.json] + ["2fas", "bin"].compactMap { UTType(filenameExtension: $0, conformingTo: .data) }
        case .macTools: [UTType(filenameExtension: "mtauth", conformingTo: .data)].compactMap { $0 }
        case .otpText:
            [.plainText] + ["otpauth", "otp"].compactMap { UTType(filenameExtension: $0, conformingTo: .plainText) }
        case .enteHTML: [.html]
        case .enteEncrypted: [.json]
        case .qrImage: [.image]
        }
    }

    var maximumFileBytes: Int { self == .enteHTML ? AuthEnteHTML.limit : AuthTransfer.limit }
    var requiresPassword: Bool { self == .macTools || self == .enteEncrypted || self == .twoFASEncrypted }
}

/// One picker entry per source. Related export formats share a native file filter.
enum AuthImportSource: CaseIterable, Sendable {
    case twoFAS, macTools, ente, qrImage

    private var formats: [AuthImportFormat] {
        switch self {
        case .twoFAS: [.twoFAS, .twoFASEncrypted]
        case .macTools: [.macTools]
        case .ente: [.otpText, .enteHTML, .enteEncrypted]
        case .qrImage: [.qrImage]
        }
    }

    var fixedFormat: AuthImportFormat? { formats.count == 1 ? formats.first : nil }

    var title: String { self == .ente ? "Ente Auth / otpauth" : formats[0].title }
    var detail: String {
        self == .ente ? authLocalization.string(
            "import.format.ente.detail", defaultValue: ".txt / .html / .json，加密备份需要原密码"
        ) : formats[0].detail
    }
    var icon: String { self == .ente ? "doc" : formats[0].icon }

    var allowedContentTypes: [UTType] {
        formats.flatMap(\.allowedContentTypes).reduce(into: []) { types, type in
            if !types.contains(type) { types.append(type) }
        }
    }
}
