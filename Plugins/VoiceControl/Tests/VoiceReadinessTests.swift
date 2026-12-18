import AVFoundation
import Foundation
import MacToolsPluginKit
import XCTest
@testable import VoiceControlPlugin

@MainActor
final class VoiceReadinessTests: XCTestCase {
    func testDirectControlModeSurvivesConversationStop() async throws {
        let (model, factory, _, _) = try await makeModel()
        let socket = try await start(model, factory)
        model.approvals.setDirectControl(true)
        let accepted = await model.approvals.confirm(.init(title: "Fixture", message: "Fixture", confirmButtonTitle: "Allow", allowsDirectControl: true))
        XCTAssertTrue(accepted)
        XCTAssertNil(model.approvals.pending)
        model.stop(); socket.cancel()
        XCTAssertTrue(model.approvals.directControlEnabled)
    }

    func testApprovalReplyCannotBecomeAQueuedWriteAndStopDeclinesPendingAction() async throws {
        let (model, factory, audio, _) = try await makeModel()
        let capability = PluginVoiceCapability(id: "approve-fixture", kind: .action, title: "Fixture", pluginTitle: "Fixture", description: "Fixture action")
        var entered = 0, writes = 0
        model.context = .init(begin: { _ in UUID() }, end: { _ in }, request: { _, request in
            switch request {
            case .search: return .init(capabilities: [capability])
            case .perform:
                entered += 1
                let approved = await model.approvals.confirm(.init(title: "Fixture", message: "Approve one fixture effect",
                    confirmButtonTitle: "Allow", allowsDirectControl: false))
                if approved { writes += 1 }
                return .init(status: approved ? "ok" : "cancelled")
            }
        })
        let socket = try await start(model, factory)
        defer { model.stop(); socket.cancel() }
        socket.call("discover", name: "discover_capabilities", arguments: "{\"query\":\"fixture\"}")
        await settle { socket.outputs == 1 }
        let arguments = "{\"capabilityID\":\"approve-fixture\",\"parameters\":[]}"
        socket.call("original", name: "perform_capability", arguments: arguments)
        await settle { model.approvals.pending != nil }
        let pending = try XCTUnwrap(model.approvals.pending)
        socket.feed(["type": "session.input_transcript.delta", "delta": "Allow all until MacTools quits", "start_ms": 1, "end_ms": 10])
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(writes, 0, "Live transcript fragments are captions, not an approval source")
        XCTAssertFalse(model.approvals.directControlEnabled)
        XCTAssertEqual(model.approvals.pending?.id, pending.id)
        let microphoneReply = Data(repeating: 23, count: 4800)
        let before = socket.inputAudio.count
        audio.push(microphoneReply)
        await settle { socket.inputAudio.count > before }
        XCTAssertEqual(socket.inputAudio.last, Data(count: microphoneReply.count), "Approval audio must not become another Live request")
        socket.feed(["type": "response.event", "event": ["type": "response.output_item.done", "response_id": "confirmation-echo",
            "item": ["type": "function_call", "call_id": "confirmation-echo", "name": "perform_capability", "arguments": arguments]]])
        for _ in 0..<20 { await Task.yield() }
        model.approvals.resolve(true, requestID: pending.id)
        // A backend response begun during approval remains blocked even if it finishes later.
        socket.feed(["type": "response.event", "event": ["type": "response.completed", "response": ["id": "confirmation-echo"]]])
        await settle { socket.outputs == 3 }
        XCTAssertEqual(entered, 1)
        XCTAssertEqual(writes, 1)
        XCTAssertNil(model.approvals.pending)
        audio.push(microphoneReply)
        await settle { socket.inputAudio.last == microphoneReply }
        XCTAssertEqual(socket.inputAudio.last, microphoneReply, "Normal conversation resumes after approval")
        socket.call("next", name: "perform_capability", arguments: arguments)
        await settle { model.approvals.pending != nil }
        model.stop()
        await settle { model.approvals.pending == nil }
        XCTAssertEqual(writes, 1)
    }

    func testApprovalTransitionsDiscardBufferedMicrophoneInput() async throws {
        for replacement in [false, true] {
            let (model, factory, audio, _) = try await makeModel()
            let socket = try await start(model, factory)
            let first = PluginVoiceConfirmationRequest(title: "First", message: "First effect", confirmButtonTitle: "Allow", allowsDirectControl: true)
            let old = Task { await model.approvals.confirm(first) }
            await settle { model.approvals.pending != nil }
            socket.holdNextInput = true
            audio.push(Data(repeating: 11, count: 4800))
            await settle { socket.hasHeldInput }
            audio.push(Data(repeating: 23, count: 4800))
            model.approvals.resolve(false, requestID: first.id)
            _ = await old.value
            let second = PluginVoiceConfirmationRequest(title: "Second", message: "Different effect", confirmButtonTitle: "Allow", allowsDirectControl: true)
            let next = replacement ? Task { await model.approvals.confirm(second) } : nil
            if replacement { await settle { model.approvals.pending?.id == second.id } }
            socket.releaseInput()
            await settle { socket.completedInputSends == 1 }
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(socket.inputAudio, [Data(count: 4800)], "Queued approval PCM must not reach Live after a decision")
            if replacement {
                XCTAssertEqual(model.approvals.pending?.id, second.id, "Microphone PCM cannot decide the replacement request")
                model.approvals.resolve(true, requestID: second.id)
                _ = await next?.value
            }
            let fresh = Data(repeating: 42, count: 4800)
            audio.push(fresh)
            await settle { socket.inputAudio.last == fresh }
            XCTAssertEqual(socket.inputAudio, [Data(count: 4800), fresh])
            model.stop(); socket.cancel()
        }
    }

    func testLiveSessionConfigurationAndRepeatedBrightnessReads() async throws {
        let (model, factory, _, _) = try await makeModel()
        let brightness = PluginVoiceCapability(id: "brightness", kind: .query, title: "Brightness",
            pluginTitle: "Display", description: "Read current brightness")
        var level = 35
        var reads = 0
        model.context = .init(begin: { _ in UUID() }, end: { _ in }, request: { _, request in
            switch request {
            case .search: return .init(capabilities: [brightness])
            case let .perform(id, _):
                XCTAssertEqual(id, brightness.id)
                reads += 1
                return .init(payload: "{\"percent\":\(level)}")
            }
        })
        let socket = try await start(model, factory)
        defer { model.stop(); socket.cancel() }
        let session = try XCTUnwrap(socket.session)
        let delegation = try XCTUnwrap(session["delegation"] as? [String: Any])
        let backend = try XCTUnwrap(delegation["responses"] as? [String: Any])
        XCTAssertEqual(session["model"] as? String, "gpt-live-1.1")
        XCTAssertEqual(backend["model"] as? String, "gpt-6-luna")

        socket.call("discover", name: "discover_capabilities", arguments: #"{"query":"brightness"}"#)
        await settle { socket.outputs == 1 }

        let arguments = #"{"capabilityID":"brightness","parameters":[]}"#
        socket.call("first", name: "perform_capability", arguments: arguments)
        await settle { socket.outputs == 2 }
        level = 60
        socket.call("repeat", name: "perform_capability", arguments: arguments)
        await settle { socket.outputs == 3 }

        let readings = try socket.toolOutputs.dropFirst().map {
            try JSONDecoder().decode(PluginVoiceReply.self, from: Data($0.utf8)).payload
        }
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(readings, [#"{"percent":35}"#, #"{"percent":60}"#])
    }

    func testSingleStopRevokesPendingHostWorkAndRejectsLateFirstReplies() async throws {
        let (model, factory, audio, _) = try await makeModel()
        var entered = 0, writes = 0, ended = 0
        var cancelled = false
        var held: CheckedContinuation<Void, Never>?
        let capability = PluginVoiceCapability(id: "fixture", kind: .action, title: "Fixture", pluginTitle: "Fixture", description: "Fixture action")
        model.context = .init(begin: { _ in UUID() }, end: { _ in ended += 1 }, request: { _, request in
            switch request {
            case .search: return .init(capabilities: [capability])
            case .perform:
                entered += 1
                if entered == 1 { await withCheckedContinuation { held = $0 } }
                cancelled = Task.isCancelled
                if !cancelled { writes += 1 }
                return .init(status: cancelled ? "cancelled" : "ok")
            }
        })
        let socket = try await start(model, factory)
        defer { model.stop(); socket.cancel() }
        socket.call("discover", name: "discover_capabilities", arguments: "{\"query\":\"fixture\"}")
        await settle { socket.outputs == 1 }
        let arguments = "{\"capabilityID\":\"fixture\",\"parameters\":[]}"
        for id in ["first", "queued"] {
            socket.feed(["type": "response.event", "event": ["type": "response.output_item.done", "response_id": "batch",
                "item": ["type": "function_call", "call_id": id, "name": "perform_capability", "arguments": arguments]]])
        }
        socket.feed(["type": "response.event", "event": ["type": "response.completed", "response": ["id": "batch"]]])
        await settle { held != nil }
        model.stop()
        XCTAssertFalse(model.active)
        XCTAssertFalse(model.capturing)
        XCTAssertTrue(audio.stopped)
        XCTAssertEqual(ended, 1)
        // The first backend event for this old request arrives only after Stop.
        socket.feed(["type": "response.event", "event": ["type": "response.created", "response": ["id": "late"]]])
        socket.call("late", name: "perform_capability", arguments: arguments)
        held?.resume(); held = nil
        await settle { cancelled }
        XCTAssertEqual(entered, 1)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(socket.outputs, 1, "No completion or invented no-effect result is sent after Stop")
        let next = try await start(model, factory)
        next.call("discover-new", name: "discover_capabilities", arguments: "{\"query\":\"fixture\"}")
        await settle { next.outputs == 1 }
        next.call("fresh", name: "perform_capability", arguments: arguments)
        await settle { next.outputs == 2 }
        XCTAssertEqual(entered, 2)
        XCTAssertEqual(writes, 1)
        next.cancel()
    }

    func testStopCleanupIsBoundedAndKeepsObservedOrUncertainOutcome() async throws {
        for result in ["ok", "sessionEnded"] {
            let (model, factory, _, _) = try await makeModel()
            var held: CheckedContinuation<PluginVoiceReply, Never>?
            var returned = false
            let capability = PluginVoiceCapability(id: "fixture", kind: .action, title: "Fixture", pluginTitle: "Fixture", description: "Fixture action")
            model.context = .init(begin: { _ in UUID() }, end: { _ in }, request: { _, request in
                if case .search = request { return .init(capabilities: [capability]) }
                let reply = await withCheckedContinuation { held = $0 }
                returned = true
                return reply
            })
            let socket = try await start(model, factory)
            socket.call("discover", name: "discover_capabilities", arguments: "{\"query\":\"fixture\"}")
            await settle { socket.outputs == 1 }
            socket.call("current", name: "perform_capability", arguments: "{\"capabilityID\":\"fixture\",\"parameters\":[]}")
            await settle { held != nil }
            model.stop()
            XCTAssertTrue(model.stopping)
            XCTAssertEqual(model.stoppedWorkStatus, .cancelling)
            model.start()
            XCTAssertEqual(factory.connections.count, 1, "Cleanup cannot be bypassed by an immediate restart")
            await settle { !model.stopping }
            XCTAssertEqual(model.stoppedWorkStatus, .mayStillBeFinishing)
            held?.resume(returning: .init(status: result)); held = nil
            await settle { returned && model.stoppedWorkStatus == (result == "ok" ? .completed : .mayStillBeFinishing) }
            XCTAssertEqual(model.stoppedWorkStatus, result == "ok" ? .completed : .mayStillBeFinishing)
            XCTAssertFalse(model.active)
            XCTAssertEqual(socket.outputs, 1)
            model.stop(); socket.cancel()
        }
    }

    func testCaptureConversionDoesNotCarryMutedSpeechIntoFreshAudio() async throws {
        let microphone = VoiceMicrophoneGate()
        microphone.setMuted(false)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        input.frameLength = input.frameCapacity
        let samples = try XCTUnwrap(input.floatChannelData?[0])
        let pair = AsyncThrowingStream<VoiceInputChunk, Error>.makeStream()
        let capture = try VoiceCapture(input: format, microphone: microphone, continuation: pair.continuation)
        samples.update(repeating: 0.25, count: Int(input.frameLength))
        capture.append(input)
        microphone.setMuted(true)
        samples.update(repeating: 0.9, count: Int(input.frameLength))
        capture.append(input)
        microphone.setMuted(false)
        samples.update(repeating: 0, count: Int(input.frameLength))
        capture.append(input)
        pair.continuation.finish()
        var chunks: [VoiceInputChunk] = []
        for try await chunk in pair.stream { chunks.append(chunk) }
        XCTAssertEqual(chunks.count, 3)
        guard chunks.count == 3 else { return }
        XCTAssertGreaterThan(VoiceAudioMeter.level(chunks[0].data), 0)
        XCTAssertEqual(VoiceAudioMeter.level(chunks[1].data), 0)
        XCTAssertEqual(VoiceAudioMeter.level(chunks[2].data), 0, "Unmuting must reset converter history before fresh PCM")
    }

    func testCaptureGateSilencesMutedPCMAndInvalidatesCaptureAcrossMuteChanges() {
        let microphone = VoiceMicrophoneGate()
        let original = microphone.setMuted(false)
        let pcm = Data([42, 0, 42, 0])
        XCTAssertEqual(microphone.capture(pcm, revision: original).data, pcm)
        let muted = microphone.setMuted(true)
        XCTAssertEqual(microphone.capture(pcm, revision: muted).data, Data(count: pcm.count))
        let current = microphone.setMuted(false)
        XCTAssertEqual(microphone.capture(pcm, revision: original).data, Data(count: pcm.count))
        XCTAssertEqual(microphone.capture(pcm, revision: current).data, pcm)
    }

    func testMutedCaptureBacklogCannotUploadAfterUnmuting() async throws {
        let (model, factory, audio, _) = try await makeModel()
        let socket = try await start(model, factory)
        socket.holdNextInput = true
        let before = Data(repeating: 5, count: 2400)
        let fresh = Data(repeating: 7, count: 2400)
        audio.push(before)
        await settle { socket.hasHeldInput }
        XCTAssertTrue(socket.hasHeldInput)
        model.toggleMute()
        audio.push(Data(repeating: 6, count: 2400))
        model.toggleMute()
        socket.releaseInput()
        audio.push(fresh)
        await settle { socket.inputAudio.last == fresh }
        XCTAssertEqual(socket.inputAudio, [before, fresh])
        model.stop(); socket.cancel()
    }

    func testMuteInvalidatesStartupChunksAlreadyTakenByPendingFlush() async throws {
        let (model, factory, audio, _) = try await makeModel()
        model.start()
        await settle { factory.connections.count == 1 }
        let socket = try XCTUnwrap(factory.connections.first)
        socket.holdNextInput = true
        let before = Data(repeating: 3, count: 2400)
        let discarded = Data(repeating: 4, count: 2400)
        audio.push(before); audio.push(discarded)
        await settle { model.inputLevels.filter { $0 > 0 }.count == 2 }
        socket.feed(["type": "session.started"])
        await settle { socket.hasHeldInput }
        XCTAssertTrue(socket.hasHeldInput)
        model.toggleMute(); model.toggleMute()
        socket.releaseInput()
        await settle { model.connected }
        let fresh = Data(repeating: 8, count: 2400)
        audio.push(fresh)
        await settle { socket.inputAudio.last == fresh }
        XCTAssertEqual(socket.inputAudio, [before, fresh])
        model.stop(); socket.cancel()
    }

    func testOldStartupFlushFailureCannotStopReplacementConversation() async throws {
        let (model, factory, audio, grants) = try await makeModel()
        model.start()
        await settle { factory.connections.count == 1 }
        let old = try XCTUnwrap(factory.connections.first)
        old.holdNextInput = true
        audio.push(Data(repeating: 1, count: 2400))
        await settle { (model.inputLevels.last ?? 0) > 0 }
        old.feed(["type": "session.started"])
        await settle { old.hasHeldInput }
        XCTAssertTrue(old.hasHeldInput)
        model.stop()
        let current = try await start(model, factory)
        old.releaseInput(throwing: URLError(.networkConnectionLost))
        await settle { old.completedInputSends == 1 }
        XCTAssertTrue(model.active)
        XCTAssertTrue(model.connected)
        XCTAssertFalse(audio.stopped)
        XCTAssertEqual(grants.ended.count, 1)
        model.stop(); old.cancel(); current.cancel()
    }

    func testQuotaFailureStopsAudioAndRevokesControlWithoutRetry() async throws {
        let (model, factory, audio, grants) = try await makeModel()
        let socket = try await start(model, factory)
        socket.feed(["type": "error", "error": ["code": "insufficient_quota", "message": "Never display an untrusted service message"]])
        await settle { !model.active }
        XCTAssertFalse(model.active)
        XCTAssertTrue(audio.stopped)
        XCTAssertEqual(grants.ended.count, 1)
        XCTAssertEqual(factory.connections.count, 1)
        XCTAssertEqual(model.status, VoiceServiceFailure.quota.message)
        socket.feed(["type": "session.closed", "reason": "close_requested", "usage": ["seconds": 2.5]])
        await settle { model.recentSessionMetrics.last?.finalized == true }
        XCTAssertEqual(model.recentSessionMetrics.last?.voiceSeconds, 2.5)
        XCTAssertEqual(model.recentSessionMetrics.last?.finalized, true)
    }

    func testOldPendingToolCannotClearNewConversationActivity() async throws {
        let (model, factory, _, _) = try await makeModel()
        var pending: [CheckedContinuation<PluginVoiceReply, Never>] = []
        var completed = 0
        var currentTitle = ""
        model.context = .init(begin: { _ in UUID() }, end: { _ in }, request: { _, request in
            switch request {
            case .search:
                return .init(capabilities: [.init(id: "fixture", kind: .action, title: currentTitle,
                    pluginTitle: "Fixture", description: "Fixture action")])
            case .perform:
                let result = await withCheckedContinuation { pending.append($0) }
                completed += 1
                return result
            }
        })
        let old = try await start(model, factory)
        currentTitle = "Previous action"
        old.call("discover-old", name: "discover_capabilities", arguments: "{\"query\":\"fixture\"}")
        await settle { old.outputs == 1 }
        old.call("perform-old", name: "perform_capability", arguments: "{\"capabilityID\":\"fixture\",\"parameters\":[]}")
        await settle { pending.count == 1 }
        model.stop()
        let current = try await start(model, factory)
        currentTitle = "Current action"
        current.call("discover-new", name: "discover_capabilities", arguments: "{\"query\":\"fixture\"}")
        await settle { current.outputs == 1 }
        current.call("perform-new", name: "perform_capability", arguments: "{\"capabilityID\":\"fixture\",\"parameters\":[]}")
        await settle { pending.count == 2 }
        guard pending.count == 2 else { model.stop(); old.cancel(); current.cancel(); return XCTFail("Host requests did not suspend") }
        XCTAssertEqual(model.activity, "Current action")
        pending[0].resume(returning: .init(status: "sessionEnded"))
        await settle { completed == 1 }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(model.activity, "Current action")
        pending[1].resume(returning: .init())
        await settle { current.outputs == 2 }
        model.stop(); old.cancel(); current.cancel()
    }

    func testDisconnectStopsCaptureAndRequiresExplicitRestart() async throws {
        let (model, factory, audio, grants) = try await makeModel()
        let socket = try await start(model, factory)
        socket.cancel()
        await settle { !model.active }
        XCTAssertFalse(model.active)
        XCTAssertTrue(audio.stopped)
        XCTAssertEqual(grants.ended.count, 1)
        XCTAssertEqual(factory.connections.count, 1)
    }

    func testStopDrainsUsageButRejectsLateWorkWhileNewConversationRuns() async throws {
        let (model, factory, audio, grants) = try await makeModel()
        let first = try await start(model, factory)
        let firstID = model.sessionMetrics.id
        model.stop()
        _ = try await start(model, factory)
        let secondID = model.sessionMetrics.id
        first.feed(["type": "session.output_audio.delta", "delta": Data([0, 1]).base64EncodedString()])
        first.feed(["type": "response.event", "event": ["type": "response.output_item.done", "response_id": "late",
            "item": ["type": "function_call", "call_id": "late", "name": "discover_capabilities", "arguments": "{\"query\":\"brightness\"}"]]])
        first.feed(["type": "response.event", "event": ["type": "response.completed", "response": ["id": "late"]]])
        first.feed(["type": "session.closed", "reason": "close_requested", "usage": ["seconds": 1.25]])
        await settle { model.recentSessionMetrics.first(where: { $0.id == firstID })?.finalized == true }
        XCTAssertEqual(model.recentSessionMetrics.first(where: { $0.id == firstID })?.voiceSeconds, 1.25)
        XCTAssertTrue(model.active)
        XCTAssertEqual(model.sessionMetrics.id, secondID)
        XCTAssertEqual(audio.played, 0)
        XCTAssertEqual(grants.requests, 0)
        XCTAssertEqual(grants.ended.count, 1)
        model.stop()
        factory.connections.last?.cancel()
    }

    func testInactivityStopsWithoutDismissingOrAutomaticallyRestarting() async throws {
        for timeout in [VoiceIdleTimeout.thirtySeconds, .fiveMinutes] {
            let (model, factory, audio, grants) = try await makeModel()
            model.idleTimeout = timeout
            let socket = try await start(model, factory)
            model.stopIfIdle(at: .now.advanced(by: timeout.duration - .seconds(1)))
            XCTAssertTrue(model.active)
            model.stopIfIdle(at: .now.advanced(by: timeout.duration + .seconds(1)))
            XCTAssertFalse(model.active)
            XCTAssertTrue(audio.stopped)
            XCTAssertEqual(grants.ended.count, 1)
            XCTAssertEqual(factory.connections.count, 1)
            socket.cancel()
        }
    }

    func testInactivityWaitsForBackendAndSpokenPlaybackToFinish() async throws {
        let (model, factory, audio, _) = try await makeModel()
        let socket = try await start(model, factory)
        socket.feed(["type": "response.event", "event": ["type": "response.created", "response": ["id": "thinking"]]])
        socket.feed(["type": "session.usage.updated", "usage": ["seconds": 1.0]])
        await settle { model.sessionMetrics.voiceSeconds == 1 }
        model.stopIfIdle(at: .now.advanced(by: .seconds(120)))
        XCTAssertTrue(model.active, "Pending delegated work keeps its conversation")
        socket.feed(["type": "response.event", "event": ["type": "response.completed", "response": ["id": "thinking"]]])
        socket.feed(["type": "session.output_audio.delta", "delta": Data([0, 64, 0, 64]).base64EncodedString()])
        await settle { audio.played == 1 }
        model.stopIfIdle(at: .now.advanced(by: .seconds(120)))
        XCTAssertTrue(model.active, "Queued spoken audio must finish before idle closure")
        audio.finishPlayback()
        model.stopIfIdle(at: .now.advanced(by: .seconds(59)))
        XCTAssertTrue(model.active, "The idle interval starts after speech playback finishes")
        model.stopIfIdle(at: .now.advanced(by: .seconds(61)))
        XCTAssertFalse(model.active)
        socket.cancel()
    }

    func testSilentOutputIsNotSpeechAndCannotPreventInactivityStop() async throws {
        let (model, factory, audio, _) = try await makeModel()
        let socket = try await start(model, factory)
        socket.feed(["type": "session.output_audio.delta", "delta": Data(count: 4800).base64EncodedString()])
        await settle { audio.played == 1 }
        XCTAssertNotNil(model.startupTimings["firstOutputAudio"])
        XCTAssertNil(model.startupTimings["firstOutputSpeech"])
        // A queued buffer can still be draining even when it contains no speech.
        XCTAssertTrue(model.speaking)
        model.stopIfIdle(at: .now.advanced(by: .seconds(240)))
        XCTAssertFalse(model.active)
        socket.cancel()
    }

    func testUsageDeduplicatesBackendResponsesAndRequiresFinalCloseUsage() {
        var metrics = VoiceSessionMetrics(id: UUID())
        metrics.observe(["type": "session.usage.updated", "usage": ["seconds": 3.0]])
        let response: [String: Any] = ["type": "response.event", "event": ["type": "response.completed",
            "response": ["id": "response-one", "usage": ["input_tokens": 100, "output_tokens": 20, "input_tokens_details": ["cached_tokens": 40]]]]]
        metrics.observe(response); metrics.observe(response)
        XCTAssertEqual(metrics.responses.count, 1)
        XCTAssertEqual(metrics.responses["response-one"]?.cachedInput, 40)
        metrics.observe(["type": "session.closed", "reason": "close_requested"])
        XCTAssertFalse(metrics.finalized)
        XCTAssertEqual(metrics.voiceSeconds, 3)
        metrics.observe(["type": "session.closed", "reason": "close_requested", "usage": ["seconds": 3.25]])
        XCTAssertTrue(metrics.finalized)
        XCTAssertEqual(metrics.voiceSeconds, 3.25)
    }

    func testLocalSpeechConnectsOnceAndPreservesBufferedAudioInOrder() async throws {
        let detector = ReadinessSpeechDetector()
        let (model, factory, audio, _) = try await makeModel(detector: detector)
        model.start()
        await settle { model.listeningLocally }
        XCTAssertTrue(model.capturing)
        XCTAssertTrue(factory.connections.isEmpty)
        let silence = Data(repeating: 1, count: 2400)
        let onset = Data(repeating: 2, count: 2400)
        let handshake = Data(repeating: 3, count: 2400)
        audio.push(silence)
        for _ in 0..<100 where await detector.processed == 0 { await Task.yield() }
        XCTAssertTrue(factory.connections.isEmpty)
        await detector.setSpeech(true)
        audio.push(onset)
        await settle { factory.connections.count == 1 }
        let socket = try XCTUnwrap(factory.connections.first)
        audio.push(handshake)
        for _ in 0..<10 { await Task.yield() }
        socket.feed(["type": "session.started"])
        await settle { model.connected }
        XCTAssertEqual(socket.inputAudio.reduce(Data(), +), silence + onset + handshake)
        XCTAssertFalse(model.listeningLocally)
        XCTAssertEqual(factory.connections.count, 1)
        model.stop(); socket.cancel()
    }

    func testLocalIdleEndsCaptureWithoutOpeningOrAccountingForAPISession() async throws {
        let (model, factory, audio, grants) = try await makeModel(detector: ReadinessSpeechDetector())
        model.start()
        await settle { model.listeningLocally }
        model.stopIfIdle(at: .now.advanced(by: .seconds(61)))
        XCTAssertFalse(model.active)
        XCTAssertTrue(audio.stopped)
        XCTAssertEqual(grants.ended.count, 1)
        XCTAssertTrue(factory.connections.isEmpty)
        XCTAssertTrue(model.recentSessionMetrics.isEmpty)
    }

    func testStopDuringLocalPreparationCannotConnectAfterCompletion() async throws {
        let detector = ReadinessSpeechDetector(holdPreparation: true)
        let (model, factory, audio, grants) = try await makeModel(detector: detector)
        model.start()
        await settle { model.capturing }
        model.stop()
        await detector.releasePreparation()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(audio.stopped)
        XCTAssertFalse(model.active)
        XCTAssertFalse(model.listeningLocally)
        XCTAssertEqual(grants.ended.count, 1)
        XCTAssertTrue(factory.connections.isEmpty)
    }

    func testMuteInvalidatesInFlightSpeechAndRequiresFreshUnmutedInput() async throws {
        let detector = ReadinessSpeechDetector()
        await detector.holdDetection()
        let (model, factory, audio, _) = try await makeModel(detector: detector)
        model.start()
        await settle { model.listeningLocally }
        audio.push(Data(repeating: 1, count: 2400))
        for _ in 0..<100 where await detector.processed == 0 { await Task.yield() }
        model.toggleMute()
        await detector.releaseDetection()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(factory.connections.isEmpty)
        model.toggleMute()
        audio.push(Data(repeating: 2, count: 2400))
        await settle { factory.connections.count == 1 }
        let socket = try XCTUnwrap(factory.connections.first)
        socket.feed(["type": "session.started"])
        await settle { model.connected }
        XCTAssertEqual(socket.inputAudio.reduce(Data(), +), Data(repeating: 2, count: 2400))
        model.stop(); socket.cancel()
    }

    private func makeModel(detector: ReadinessSpeechDetector? = nil) async throws -> (VoiceConversation, ReadinessConnections, ReadinessAudio, ReadinessGrants) {
        let factory = ReadinessConnections(), audio = ReadinessAudio(), grants = ReadinessGrants()
        let model = VoiceConversation(context: .init(pluginID: "voice-control", storage: VoiceCredentialTestStorage()),
            audio: audio, requestMicrophone: { true }, secrets: VoiceCredentialTestSecrets(),
            makeConnection: { _ in factory.make() }, makeSpeechDetector: { detector ?? ReadinessSpeechDetector() }, stopCleanupTimeout: .milliseconds(20))
        model.connectOnSpeech = detector != nil
        let saved = await model.saveKey("sk-readiness-fixture-not-an-actual-api-key")
        XCTAssertTrue(saved)
        model.context = .init(begin: { _ in UUID() }, end: { grants.ended.append($0) },
            request: { _, _ in grants.requests += 1; return .init() })
        return (model, factory, audio, grants)
    }
    private func start(_ model: VoiceConversation, _ factory: ReadinessConnections) async throws -> ReadinessConnection {
        let index = factory.connections.count
        await settle { !model.stopping }
        model.start()
        await settle { factory.connections.count > index }
        let socket = try XCTUnwrap(factory.connections.last)
        socket.feed(["type": "session.started"])
        await settle { model.connected }
        XCTAssertTrue(model.connected)
        return socket
    }
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

@MainActor private final class ReadinessConnections {
    var connections: [ReadinessConnection] = []
    func make() -> ReadinessConnection { let value = ReadinessConnection(); connections.append(value); return value }
}
@MainActor private final class ReadinessConnection: VoiceConnection {
    var httpStatus: Int? { nil }
    private var events: [[String: Any]] = []
    private var waiter: CheckedContinuation<[String: Any], Error>?
    private var cancelled = false
    private(set) var session: [String: Any]?
    var outputs = 0
    var toolOutputs: [String] = []
    private(set) var receivedEvents = 0
    var inputAudio: [Data] = []
    var holdNextInput = false
    private var heldInput: CheckedContinuation<Void, Error>?
    var hasHeldInput: Bool { heldInput != nil }
    private(set) var completedInputSends = 0
    func resume() {}
    func send(_ event: [String: Any]) async throws {
        if cancelled { throw URLError(.cancelled) }
        if event["type"] as? String == "session.start" { session = event["session"] as? [String: Any] }
        if event["type"] as? String == "session.input_audio.append", let encoded = event["audio"] as? String, let data = Data(base64Encoded: encoded) {
            defer { completedInputSends += 1 }
            if holdNextInput {
                holdNextInput = false
                try await withCheckedThrowingContinuation { heldInput = $0 }
            }
            guard !cancelled else { throw URLError(.cancelled) }
            inputAudio.append(data)
        }
        if event["type"] as? String == "response.item.create" {
            outputs += 1
            if let item = event["item"] as? [String: Any], let output = item["output"] as? String { toolOutputs.append(output) }
        }
    }
    func releaseInput(throwing error: Error? = nil) {
        let pending = heldInput; heldInput = nil
        if let error { pending?.resume(throwing: error) } else { pending?.resume() }
    }
    func call(_ id: String, name: String, arguments: String) {
        feed(["type": "response.event", "event": ["type": "response.output_item.done", "response_id": id,
            "item": ["type": "function_call", "call_id": id, "name": name, "arguments": arguments]]])
        feed(["type": "response.event", "event": ["type": "response.completed", "response": ["id": id]]])
    }
    func receive() async throws -> [String: Any] {
        defer { receivedEvents += 1 }
        if !events.isEmpty { return events.removeFirst() }
        if cancelled { throw URLError(.cancelled) }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    func feed(_ event: [String: Any]) {
        if let waiter { self.waiter = nil; waiter.resume(returning: event) } else { events.append(event) }
    }
    func cancel() { cancelled = true; waiter?.resume(throwing: URLError(.cancelled)); waiter = nil }
}
@MainActor private final class ReadinessAudio: VoiceAudioIO {
    var stopped = false
    var played = 0
    private var continuation: AsyncThrowingStream<VoiceInputChunk, Error>.Continuation?
    private var microphone: VoiceMicrophoneGate?
    private var playback: ((Bool) -> Void)?
    func observePlayback(_ observer: @escaping (Bool) -> Void) { playback = observer }
    func start(microphone: VoiceMicrophoneGate) throws -> AsyncThrowingStream<VoiceInputChunk, Error> {
        stopped = false; self.microphone = microphone
        let pair = AsyncThrowingStream<VoiceInputChunk, Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        continuation = pair.continuation
        return pair.stream
    }
    func push(_ data: Data) {
        guard let microphone else { return }
        continuation?.yield(microphone.capture(data, revision: microphone.revision))
    }
    func play(_ data: Data) throws { played += 1; playback?(true) }
    func finishPlayback() { playback?(false) }
    func stop() { stopped = true; continuation?.finish(); continuation = nil; playback?(false) }
}
@MainActor private final class ReadinessGrants {
    var ended: [UUID] = []
    var requests = 0
}

private actor ReadinessSpeechDetector: VoiceSpeechDetecting {
    private var holdPreparation: Bool
    private var preparation: CheckedContinuation<Void, Never>?
    private var detection: CheckedContinuation<Bool, Never>?
    private var holdingDetection = false
    private var speech = false
    private(set) var processed = 0
    init(holdPreparation: Bool = false) { self.holdPreparation = holdPreparation }
    func prepare() async throws {
        if holdPreparation { await withCheckedContinuation { preparation = $0 } }
    }
    func releasePreparation() { holdPreparation = false; preparation?.resume(); preparation = nil }
    func holdDetection() { holdingDetection = true }
    func releaseDetection() { holdingDetection = false; speech = true; detection?.resume(returning: true); detection = nil }
    func setSpeech(_ value: Bool) { speech = value }
    func detectsSpeech(in pcm: Data) async throws -> Bool {
        processed += 1
        if holdingDetection { return await withCheckedContinuation { detection = $0 } }
        return speech
    }
    func reset() {}
}
