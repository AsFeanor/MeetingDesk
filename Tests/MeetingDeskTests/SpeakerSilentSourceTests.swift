import FluidAudio
import Foundation
import XCTest
@testable import MeetingDesk

final class SpeakerSilentSourceTests: XCTestCase {
    @MainActor
    private func makeStore() throws -> (AppStore, Meeting) {
        let root = try SpeakerTestAudio.makeFolder()
        let suite = "SpeakerSilentSourceTests-\(UUID())"
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let store = AppStore(root: root, initializeSystemServices: false, audioRetentionDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let meeting = store.newMeeting()
        let microphone = TranscriptSegment(id: "mic", speaker: "Mikrofon", start: 0, end: 1, text: "Bir", audioSource: .microphone)
        let system = TranscriptSegment(id: "sys", speaker: "Toplantı sesi", start: 1, end: 2, text: "İki", audioSource: .system)
        XCTAssertTrue(store.update(meeting.id) {
            $0.segments = [microphone, system]
            $0.speakerRecognitionNotice = "Previous recognition notice"
            $0.audioFileName = "recording.m4a"
            $0.transcriptSourceSeparated = true
        })
        for source in ["microphone", "system"] {
            let url = store.library.directory(for: meeting.id).appendingPathComponent("recording-\(source).m4a")
            try Data().write(to: url)
        }
        return (store, try XCTUnwrap(store.selected))
    }

    @MainActor
    func testSilentChannelKeepsOtherChannelsSpeakersAndTranscript() async throws {
        for speaking in [SpeakerAudioSource.system, .microphone] {
            let (store, original) = try makeStore()
            let speaker = "\(speaking.rawValue):1"
            let turn = SpeakerTurn(speakerID: speaker, source: speaking, start: 0, end: 2)
            var visited: [SpeakerAudioSource] = []
            try await store.recognizeMeeting(original.id) { _, source in
                visited.append(source)
                guard source == speaking else { throw OfflineDiarizationError.noSpeechDetected }
                return SpeakerAnalysis(turns: [turn], samples: [])
            }
            let saved = try XCTUnwrap(store.library.load().meetings.first)
            XCTAssertEqual(visited, [.microphone, .system])
            XCTAssertEqual(saved.speakerTurns, [turn])
            XCTAssertEqual(saved.speakerNames[speaker], "Konuşmacı 1")
            XCTAssertNotEqual(saved.speakerRecognitionNotice, original.speakerRecognitionNotice)
            XCTAssertEqual(saved.segments.map(\.text), original.segments.map(\.text))
            XCTAssertEqual(saved.segments.map(\.audioSource), original.segments.map(\.audioSource))
            XCTAssertEqual(saved.segments.first { $0.audioSource == speaking }?.speaker, speaker)
            XCTAssertEqual(try store.library.latestTranscriptVersion(for: original.id)?.segments, original.segments)
        }
    }

    @MainActor
    func testNoSpeechOnEitherChannelLeavesPreviousTranscriptUntouched() async throws {
        let (store, original) = try makeStore()
        var visited: [SpeakerAudioSource] = []
        do {
            try await store.recognizeMeeting(original.id) { _, source in
                visited.append(source)
                throw OfflineDiarizationError.noSpeechDetected
            }
            XCTFail("A silent meeting must not overwrite the saved recognition result")
        } catch MeetingError.message(let message) {
            XCTAssertTrue(message.contains("konuşmacı"))
        }
        XCTAssertEqual(visited, [.microphone, .system])
        XCTAssertEqual(try store.library.load().meetings.first, original)
        XCTAssertFalse(store.library.hasTranscriptVersion(for: original.id))
    }

    @MainActor
    func testCancellationOnSilentFirstChannelStopsBeforeAnalyzingSecondChannel() async throws {
        let (store, original) = try makeStore()
        var visited: [SpeakerAudioSource] = []
        let task = Task { @MainActor in
            try await store.recognizeMeeting(original.id) { _, source in
                visited.append(source)
                withUnsafeCurrentTask { $0?.cancel() }
                throw OfflineDiarizationError.noSpeechDetected
            }
        }
        do {
            try await task.value
            XCTFail("Cancellation must stop analysis")
        } catch is CancellationError { }
        XCTAssertEqual(visited, [.microphone])
        XCTAssertEqual(try store.library.load().meetings.first, original)
        XCTAssertFalse(store.library.hasTranscriptVersion(for: original.id))
    }

    @MainActor
    func testOtherDiarizerFailuresAreNotInterpretedAsSilence() async throws {
        let (store, original) = try makeStore()
        do {
            try await store.recognizeMeeting(original.id) { _, source in
                if source == .system { throw OfflineDiarizationError.processingFailed("No speech detected in audio") }
                return SpeakerAnalysis(turns: [SpeakerTurn(speakerID: "microphone:1", source: .microphone, start: 0, end: 1)], samples: [])
            }
            XCTFail("A genuine processing error must not save a partial result")
        } catch OfflineDiarizationError.processingFailed(let message) {
            XCTAssertEqual(message, "No speech detected in audio")
        }
        XCTAssertEqual(try store.library.load().meetings.first, original)
        XCTAssertFalse(store.library.hasTranscriptVersion(for: original.id))
    }
}
