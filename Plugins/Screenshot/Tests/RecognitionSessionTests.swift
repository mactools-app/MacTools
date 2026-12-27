import XCTest
import CoreGraphics
@testable import ScreenshotPlugin

final class RecognitionSessionTests: XCTestCase {

    @MainActor
    func testOnlyLatestRequestCanPublishEvenWhenResultsArriveOutOfOrder() async throws {
        let stub = RecognitionStub()
        let session = RecognitionSession(recognize: { try await stub.recognize($0, $1) })
        let image = try makeImage()
        var published: [String] = []
        let first = session.start(image, kind: .text) { result in
            published += (try? result.get().lines) ?? []
        }
        await stub.waitForRequests(1)
        let second = session.start(image, kind: .barcode) { result in
            published += (try? result.get().lines) ?? []
        }
        await stub.waitForRequests(2)
        await stub.complete(1, with: .success(RecognitionResult(lines: ["new"])))
        await second.value
        await stub.complete(0, with: .success(RecognitionResult(lines: ["old"])))
        await first.value
        XCTAssertTrue(published == ["new"])
        let kinds = await stub.kinds
        XCTAssertTrue(kinds == [.text, .barcode])
    }

    @MainActor
    func testCancelDropsLateSuccessAndFailure() async throws {
        let results: [Result<RecognitionResult, Error>] = [
            .success(RecognitionResult(lines: ["old"])), .failure(RecognitionFailure.failed),
        ]
        for result in results {
            let stub = RecognitionStub()
            let session = RecognitionSession(recognize: { try await stub.recognize($0, $1) })
            var callbacks = 0
            let task = session.start(try makeImage(), kind: .text) { _ in callbacks += 1 }
            await stub.waitForRequests(1)
            session.cancel()
            session.cancel()
            await stub.complete(0, with: result)
            await task.value
            XCTAssertTrue(callbacks == 0)
        }
    }

    @MainActor
    func testCurrentFailureIsReportedAndNextRequestCanSucceed() async throws {
        let stub = RecognitionStub()
        let session = RecognitionSession(recognize: { try await stub.recognize($0, $1) })
        var failed = false
        let first = session.start(try makeImage(), kind: .text) { result in
            if case .failure = result { failed = true }
        }
        await stub.waitForRequests(1)
        await stub.complete(0, with: .failure(RecognitionFailure.failed))
        await first.value
        XCTAssertTrue(failed)

        var lines: [String] = []
        let second = session.start(try makeImage(), kind: .text) { result in
            lines = (try? result.get().lines) ?? []
        }
        await stub.waitForRequests(2)
        await stub.complete(1, with: .success(RecognitionResult(lines: ["recovered"])))
        await second.value
        XCTAssertTrue(lines == ["recovered"])
    }

    @MainActor
    func testReleasingSessionDoesNotPublishPendingResult() async throws {
        let stub = RecognitionStub()
        var session: RecognitionSession? = RecognitionSession(recognize: { try await stub.recognize($0, $1) })
        var callbacks = 0
        let image = try makeImage()
        let task = try XCTUnwrap(session).start(image, kind: .text) { _ in callbacks += 1 }
        await stub.waitForRequests(1)
        session = nil
        await stub.complete(0, with: .success(RecognitionResult(lines: ["late"])))
        await task.value
        XCTAssertTrue(callbacks == 0)
    }

    @MainActor
    func testStaleCompletionBeforeLatestDoesNotBreakCancellationOfLatestRequest() async throws {
        let stub = RecognitionStub()
        let session = RecognitionSession(recognize: { try await stub.recognize($0, $1) })
        let image = try makeImage()
        var callbacks = 0

        let first = session.start(image, kind: .text) { _ in callbacks += 1 }
        await stub.waitForRequests(1)
        let second = session.start(image, kind: .barcode) { _ in callbacks += 1 }
        await stub.waitForRequests(2)

        await stub.complete(0, with: .failure(CancellationError()))
        await first.value
        session.cancel()
        await stub.complete(1, with: .success(RecognitionResult(lines: ["cancelled-second"])))
        await second.value

        XCTAssertEqual(callbacks, 0)
    }

    @MainActor
    func testRapidSupersedingSkipsAlreadyCancelledRequestBeforeInvocation() async throws {
        let stub = RecognitionStub()
        let session = RecognitionSession(recognize: { try await stub.recognize($0, $1) })
        let image = try makeImage()
        var published: [String] = []

        let first = session.start(image, kind: .text) { result in
            published += (try? result.get().lines) ?? []
        }
        let second = session.start(image, kind: .barcode) { result in
            published += (try? result.get().lines) ?? []
        }

        await first.value
        await stub.waitForRequests(1)
        await stub.complete(0, with: .success(RecognitionResult(lines: ["latest"])))
        await second.value

        XCTAssertEqual(published, ["latest"])
        let kinds = await stub.kinds
        XCTAssertEqual(kinds, [.barcode])
    }

    @MainActor
    func testExternalTaskCancellationAndCancellationErrorAreNotReportedAsFailures() async throws {
        let stub = RecognitionStub()
        let session = RecognitionSession(recognize: { try await stub.recognize($0, $1) })
        let image = try makeImage()
        var callbacks = 0

        let cancelledExternally = session.start(image, kind: .text) { _ in callbacks += 1 }
        await stub.waitForRequests(1)
        cancelledExternally.cancel()
        await stub.complete(0, with: .success(RecognitionResult(lines: ["dropped"])))
        await cancelledExternally.value

        let threwCancellation = session.start(image, kind: .text) { _ in callbacks += 1 }
        await stub.waitForRequests(2)
        await stub.complete(1, with: .failure(CancellationError()))
        await threwCancellation.value

        XCTAssertEqual(callbacks, 0)

        var recovered: [String] = []
        let next = session.start(image, kind: .text) { result in
            recovered = (try? result.get().lines) ?? []
        }
        await stub.waitForRequests(3)
        await stub.complete(2, with: .success(RecognitionResult(lines: ["ok"])))
        await next.value
        XCTAssertEqual(recovered, ["ok"])
    }

    @MainActor
    func testReentrantStartInsideCallbackIsNotClearedByFinishingTask() async throws {
        let stub = RecognitionStub()
        let session = RecognitionSession(recognize: { try await stub.recognize($0, $1) })
        let image = try makeImage()
        var secondTask: Task<Void, Never>?
        var published: [String] = []

        let first = session.start(image, kind: .text) { result in
            published += (try? result.get().lines) ?? []
            secondTask = session.start(image, kind: .barcode) { secondResult in
                published += (try? secondResult.get().lines) ?? []
            }
        }
        await stub.waitForRequests(1)
        await stub.complete(0, with: .success(RecognitionResult(lines: ["first"])))
        await first.value

        await stub.waitForRequests(2)
        let unwrappedSecond = try XCTUnwrap(secondTask)
        session.cancel()
        await stub.complete(1, with: .success(RecognitionResult(lines: ["should-cancel"])))
        await unwrappedSecond.value

        XCTAssertEqual(published, ["first"])
    }

    func testClampNormalizedRectHandlesBoundsNegativeDimensionsAndInvalidGeometry() throws {
        let valid = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        XCTAssertEqual(RecognitionResult.clampNormalizedRect(valid), valid)

        let clamped = try XCTUnwrap(
            RecognitionResult.clampNormalizedRect(CGRect(x: -0.25, y: 0.85, width: 0.5, height: 0.4))
        )
        XCTAssertEqual(clamped.origin.x, 0, accuracy: 1e-6)
        XCTAssertEqual(clamped.origin.y, 0.85, accuracy: 1e-6)
        XCTAssertEqual(clamped.width, 0.25, accuracy: 1e-6)
        XCTAssertEqual(clamped.height, 0.15, accuracy: 1e-6)

        let flipped = try XCTUnwrap(
            RecognitionResult.clampNormalizedRect(CGRect(x: 0.6, y: 0.5, width: -0.2, height: -0.1))
        )
        XCTAssertEqual(flipped.origin.x, 0.4, accuracy: 1e-6)
        XCTAssertEqual(flipped.origin.y, 0.4, accuracy: 1e-6)
        XCTAssertEqual(flipped.width, 0.2, accuracy: 1e-6)
        XCTAssertEqual(flipped.height, 0.1, accuracy: 1e-6)

        XCTAssertNil(RecognitionResult.clampNormalizedRect(.null))
        XCTAssertNil(RecognitionResult.clampNormalizedRect(.infinite))
        XCTAssertNil(RecognitionResult.clampNormalizedRect(CGRect(x: .nan, y: 0.1, width: 0.2, height: 0.2)))
        XCTAssertNil(RecognitionResult.clampNormalizedRect(CGRect(x: 0.1, y: 0.1, width: .infinity, height: 0.2)))
        XCTAssertNil(RecognitionResult.clampNormalizedRect(CGRect(x: 0.2, y: 0.2, width: 0, height: 0.2)))
        XCTAssertNil(RecognitionResult.clampNormalizedRect(CGRect(x: 1.0, y: 0.2, width: 0.2, height: 0.2)))
        XCTAssertNil(RecognitionResult.clampNormalizedRect(CGRect(x: 1.0, y: 0.2, width: 1e-16, height: 0.2)))
        XCTAssertNil(RecognitionResult.clampNormalizedRect(CGRect(x: -0.5, y: 0.2, width: 0.3, height: 0.2)))
    }

    func testVisionTextAndBarcodeResultFilteringDropsEmptyAndMalformedObservations() throws {
        let textResult = VisionRecognition.textResult(from: [
            .init(text: nil, boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.05)),
            .init(text: "   \n\t ", boundingBox: CGRect(x: 0.1, y: 0.7, width: 0.2, height: 0.05)),
            .init(text: "BadBox", boundingBox: CGRect(x: .nan, y: 0.6, width: 0.2, height: 0.05)),
            .init(text: "Offscreen", boundingBox: CGRect(x: 1.4, y: 0.5, width: 0.2, height: 0.05)),
            .init(text: "  Hello  ", boundingBox: CGRect(x: -0.05, y: 0.8, width: 0.25, height: 0.06)),
            .init(text: "World\n", boundingBox: CGRect(x: 0.0, y: 0.5, width: 0.20, height: 0.06)),
        ])
        XCTAssertEqual(textResult.lines, ["Hello", "World"])

        let emptyText = VisionRecognition.textResult(from: [
            .init(text: "", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.05)),
            .init(text: "   ", boundingBox: CGRect(x: 0.1, y: 0.7, width: 0.2, height: 0.05)),
        ])
        XCTAssertEqual(emptyText, RecognitionResult(lines: []))

        let barcodeResult = VisionRecognition.barcodeResult(from: [
            .init(payload: "   \n ", boundingBox: CGRect(x: .nan, y: 0, width: 0.2, height: 0.2)),
            .init(payload: " https://example.com \n", boundingBox: CGRect(x: 0.8, y: 0.8, width: 0.4, height: 0.4)),
            .init(payload: "CODE-42", boundingBox: CGRect(x: 1.5, y: 0.2, width: 0.2, height: 0.2)),
            .init(payload: nil, boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)),
        ])
        XCTAssertEqual(barcodeResult.lines, ["https://example.com", "CODE-42"])
        XCTAssertEqual(barcodeResult.barcodeRects.count, 2)
        XCTAssertEqual(barcodeResult.barcodeRects[0].origin.x, 0.8, accuracy: 1e-6)
        XCTAssertEqual(barcodeResult.barcodeRects[0].origin.y, 0.8, accuracy: 1e-6)
        XCTAssertEqual(barcodeResult.barcodeRects[0].width, 0.2, accuracy: 1e-6)
        XCTAssertEqual(barcodeResult.barcodeRects[0].height, 0.2, accuracy: 1e-6)
        XCTAssertEqual(barcodeResult.barcodeRects[1], CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
    }

    private func makeImage() throws -> CGImage {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return try XCTUnwrap(context?.makeImage())
    }
}

private enum RecognitionFailure: Error { case failed }

private actor RecognitionStub {
    private var requests: [CheckedContinuation<RecognitionResult, Error>] = []
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private(set) var kinds: [RecognitionKind] = []

    func recognize(_ image: CGImage, _ kind: RecognitionKind) async throws -> RecognitionResult {
        try await withCheckedThrowingContinuation { continuation in
            requests.append(continuation)
            kinds.append(kind)
            let ready = waiters.filter { $0.0 <= requests.count }
            waiters.removeAll { $0.0 <= requests.count }
            for (_, waiter) in ready { waiter.resume() }
        }
    }

    func waitForRequests(_ count: Int) async {
        if requests.count >= count { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    func complete(_ index: Int, with result: Result<RecognitionResult, Error>) {
        requests[index].resume(with: result)
    }
}
