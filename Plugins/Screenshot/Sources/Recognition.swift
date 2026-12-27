import AppKit
import Vision

enum RecognitionKind: Sendable {
    case text, barcode

    @MainActor
    func title(in environment: ScreenshotEnvironment) -> String {
        self == .text ? environment.string("overlay.recognition.text", "提取文字")
            : environment.string("overlay.recognition.barcode", "识别二维码与条形码")
    }

    @MainActor
    func unit(in environment: ScreenshotEnvironment) -> String {
        self == .text ? environment.string("overlay.recognition.lines", "行")
            : environment.string("overlay.recognition.items", "个条码")
    }
}

struct RecognitionResult: Sendable, Equatable {
    let lines: [String]
    /// Vision uses normalized rectangles with a bottom-left origin.
    var barcodeRects: [CGRect] = []

    static func clampNormalizedRect(_ rect: CGRect) -> CGRect? {
        guard !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return nil
        }
        let x0 = rect.origin.x
        let x1 = x0 + rect.size.width
        let y0 = rect.origin.y
        let y1 = y0 + rect.size.height
        if rect.size.width > 0, rect.size.height > 0,
           x0 >= 0, x0 < 1, x1 <= 1,
           y0 >= 0, y0 < 1, y1 <= 1 {
            return rect
        }
        let minX = max(0, min(x0, x1))
        let maxX = min(1, max(x0, x1))
        let minY = max(0, min(y0, y1))
        let maxY = min(1, max(y0, y1))
        let width = maxX - minX
        let height = maxY - minY
        guard width > 0, height > 0 else {
            return nil
        }
        return CGRect(x: minX, y: minY, width: width, height: height)
    }
}

/// Reject stale results even when Vision finishes after cancellation.
@MainActor
final class RecognitionSession {
    typealias Recognize = @Sendable (CGImage, RecognitionKind) async throws -> RecognitionResult

    private let recognize: Recognize
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(recognize: @escaping Recognize = { image, kind in
        try await VisionRecognition.shared.recognize(image, kind: kind)
    }) {
        self.recognize = recognize
    }

    deinit { task?.cancel() }

    @discardableResult
    func start(_ image: CGImage, kind: RecognitionKind,
               onResult: @escaping @MainActor (Result<RecognitionResult, Error>) -> Void) -> Task<Void, Never> {
        cancel()
        let activeGeneration = generation
        let work = Task { [weak self, recognize] in
            defer {
                if let self, self.generation == activeGeneration {
                    self.task = nil
                }
            }
            guard !Task.isCancelled else { return }

            let result: Result<RecognitionResult, Error>
            do {
                result = .success(try await recognize(image, kind))
            } catch is CancellationError {
                return
            } catch {
                result = .failure(error)
            }
            guard let self, self.generation == activeGeneration, !Task.isCancelled else { return }
            self.task = nil
            onResult(result)
        }
        task = work
        return work
    }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }
}

/// Serialize expensive requests away from the main actor.
actor VisionRecognition {
    struct TextObservation: Sendable {
        let text: String?
        let boundingBox: CGRect
    }

    struct BarcodeObservation: Sendable {
        let payload: String?
        let boundingBox: CGRect
    }

    static let shared = VisionRecognition()
    static let languages = ["zh-Hans", "en-US"]

    static func textResult(from observations: [TextObservation]) -> RecognitionResult {
        let fragments = observations.compactMap { observation -> TextLayout.Fragment? in
            guard let rawText = observation.text else { return nil }
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty,
                  let box = RecognitionResult.clampNormalizedRect(observation.boundingBox) else {
                return nil
            }
            return TextLayout.Fragment(text: text, box: box)
        }
        return RecognitionResult(lines: TextLayout.lines(from: fragments))
    }

    static func barcodeResult(from observations: [BarcodeObservation]) -> RecognitionResult {
        var payloads: [String] = []
        var rects: [CGRect] = []
        for observation in observations {
            if let payload = observation.payload?.trimmingCharacters(in: .whitespacesAndNewlines),
               !payload.isEmpty {
                payloads.append(payload)
            }
            if let rect = RecognitionResult.clampNormalizedRect(observation.boundingBox) {
                rects.append(rect)
            }
        }
        return RecognitionResult(lines: payloads, barcodeRects: rects)
    }

    func recognize(_ image: CGImage, kind: RecognitionKind) async throws -> RecognitionResult {
        try Task.checkCancellation()
        switch kind {
        case .text:
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = Self.languages
            try await perform(request, on: image)
            let observations = (request.results ?? []).map { observation in
                TextObservation(
                    text: observation.topCandidates(1).first?.string,
                    boundingBox: observation.boundingBox
                )
            }
            return Self.textResult(from: observations)
        case .barcode:
            let request = VNDetectBarcodesRequest()
            try await perform(request, on: image)
            let observations = (request.results ?? []).map { observation in
                BarcodeObservation(
                    payload: observation.payloadStringValue,
                    boundingBox: observation.boundingBox
                )
            }
            return Self.barcodeResult(from: observations)
        }
    }

    private func perform(_ request: VNRequest, on image: CGImage) async throws {
        nonisolated(unsafe) let cancellableRequest = request
        try await withTaskCancellationHandler {
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            cancellableRequest.cancel()
        }
        try Task.checkCancellation()
    }

    func warmUp() async {
        guard !Task.isCancelled else { return }
        guard let ctx = CGContext(data: nil, width: 200, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        ctx.setFillColor(CGColor.white)
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 40))
        // Include Chinese so the first Chinese recognition does not load its model on demand.
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "预热 Warm up", attributes: [
            .font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor.black,
        ]))
        ctx.textPosition = CGPoint(x: 6, y: 12)
        CTLineDraw(line, ctx)
        guard let image = ctx.makeImage() else { return }
        _ = try? await recognize(image, kind: .text)
    }
}
