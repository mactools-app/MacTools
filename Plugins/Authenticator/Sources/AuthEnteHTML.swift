import Foundation
@preconcurrency import libxml2

/// Ente's HTML backup contains an embedded PNG QR code per OTP table.
/// Read only the inert DOM and its local image payloads, never remote resources or scripts.
enum AuthEnteHTML {
    static let limit = 32 * 1024 * 1024
    private static let maximumQRBytes = 256 * 1024

    static func decode(_ data: Data) throws -> [OTPAccount] {
        guard data.count <= limit else { throw AuthFailure.tooLarge }
        guard !data.isEmpty else { throw AuthFailure.empty }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NODEFDTD.rawValue
            | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue | HTML_PARSE_COMPACT.rawValue
        guard let document = data.withUnsafeBytes({ bytes in
            htmlReadMemory(bytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                           Int32(bytes.count), nil, "UTF-8", Int32(options))
        }) else { throw AuthFailure.invalid }
        defer { xmlFreeDoc(document) }
        guard let context = xmlXPathNewContext(document) else { throw AuthFailure.invalid }
        defer { xmlXPathFreeContext(context) }
        let tables = try select("//table[contains(concat(' ', normalize-space(@class), ' '), ' otp-entry ')]", in: context, maximum: 2000)
        guard !tables.isEmpty else { throw AuthFailure.empty }

        var accounts: [OTPAccount] = []
        for table in tables {
            try Task.checkCancellation()
            context.pointee.node = table
            let images = try select(".//td[contains(concat(' ', normalize-space(@class), ' '), ' otp-qr ')]//img",
                                    in: context, maximum: 1)
            guard images.count == 1,
                  let source = xmlGetProp(images[0], Array("src".utf8) + [0]) else { throw AuthFailure.invalid }
            defer { xmlFree(source) }
            let encoded = String(cString: source)
            let prefix = "data:image/png;base64,"
            guard encoded.hasPrefix(prefix), encoded.utf8.count <= prefix.utf8.count + (maximumQRBytes + 2) / 3 * 4,
                  let png = Data(base64Encoded: String(encoded.dropFirst(prefix.count))),
                  png.count <= maximumQRBytes, isBoundedPNG(png)
            else { throw AuthFailure.invalid }
            // The QR contains the complete otpauth URI, including HOTP counters and TOTP periods.
            // Do not attempt to reconstruct missing QR data from the visible, incomplete summary.
            let decoded = try AuthQR.decode(png)
            guard decoded.count == 1, let account = decoded.first else { throw AuthFailure.invalid }
            accounts.append(account)
        }
        return try OTPAccount.batch(accounts)
    }

    private static func select(_ expression: String, in context: xmlXPathContextPtr, maximum: Int) throws -> [xmlNodePtr] {
        guard let result = xmlXPathEvalExpression(Array(expression.utf8) + [0], context) else { throw AuthFailure.invalid }
        defer { xmlXPathFreeObject(result) }
        guard let nodes = result.pointee.nodesetval else { throw AuthFailure.invalid }
        let count = Int(nodes.pointee.nodeNr)
        guard count >= 0, count <= maximum else { throw AuthFailure.tooLarge }
        guard count > 0 else { return [] }
        guard let values = nodes.pointee.nodeTab else { throw AuthFailure.invalid }
        return try (0..<count).map {
            guard let node = values[$0] else { throw AuthFailure.invalid }
            return node
        }
    }

    private static func isBoundedPNG(_ data: Data) -> Bool {
        AuthLocalIcon.singlePNG(data) { (1...2048).contains($0) && (1...2048).contains($1) } != nil
    }
}
