import CoreGraphics
import Foundation
import ImageIO
import Vision

enum AuthQR {
    static func decode(_ data: Data) throws -> [OTPAccount] {
        guard data.count <= AuthTransfer.limit else { throw AuthFailure.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { throw AuthFailure.invalid }
        var payloads = try recognize(cg)
        // Ente exports black modules on a transparent PNG. Vision may treat
        // transparent pixels as black, so retry over white only if no QR was found.
        if payloads.isEmpty, let opaque = whiteBackground(cg) {
            try Task.checkCancellation()
            payloads = try recognize(opaque)
        }
        return try OTPAccount.batch(payloads.map(OTPAccount.uri))
    }

    private static func recognize(_ image: CGImage) throws -> [String] {
        let request = VNDetectBarcodesRequest(); request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap(\.payloadStringValue)
    }

    private static func whiteBackground(_ image: CGImage) -> CGImage? {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: break
        default: return nil
        }
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)
        return context.makeImage()
    }
}
