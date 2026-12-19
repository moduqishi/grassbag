import AVFoundation
import Cocoa
import FlutterMacOS
@testable import grassbag
import Speech
import XCTest

final class RunnerTests: XCTestCase {

  // MARK: - 1. Speech Recognition Generation Race & Tap Cleanup

  func testSpeechListeningGenerationRaceCancelsInFlightSpeechAuth() {
    let bridge = GrassBagMacBridge()
    var speechAuthCompletion: ((SFSpeechRecognizerAuthorizationStatus) -> Void)?
    var micRequested = false
    var engineStarted = false
    var callbackResult: [String: Any]?
    let exp = expectation(description: "Stale speech auth callback returns cancelled")

    bridge.startSpeechListening(
      localeId: "zh-CN",
      requestSpeechAuth: { completion in
        speechAuthCompletion = completion
      },
      requestMicAccess: { completion in
        micRequested = true
        completion(true)
      },
      beginEngine: { _, _, result in
        engineStarted = true
        result(["ok": true])
      },
      result: { res in
        callbackResult = res as? [String: Any]
        exp.fulfill()
      }
    )

    let genAfterStart = bridge.speechSessionGen
    bridge.stopSpeechListening(cancel: true)
    XCTAssertGreaterThan(bridge.speechSessionGen, genAfterStart)

    DispatchQueue.global().async {
      speechAuthCompletion?(.authorized)
    }

    wait(for: [exp], timeout: 5.0)
    XCTAssertEqual(callbackResult?["ok"] as? Bool, false)
    XCTAssertFalse(micRequested, "Stale speech auth must not request microphone access")
    XCTAssertFalse(engineStarted, "Stale speech auth must not start audio engine")
  }

  func testSpeechListeningGenerationRaceCancelsInFlightMicAuth() {
    let bridge = GrassBagMacBridge()
    var micAuthCompletion: ((Bool) -> Void)?
    var engineStarted = false
    var callbackResult: [String: Any]?
    let micReachedExp = expectation(description: "Mic auth requested")
    let doneExp = expectation(description: "Stale mic auth callback returns cancelled")

    bridge.startSpeechListening(
      localeId: "en-US",
      requestSpeechAuth: { completion in
        DispatchQueue.global().async {
          completion(.authorized)
        }
      },
      requestMicAccess: { completion in
        micAuthCompletion = completion
        micReachedExp.fulfill()
      },
      beginEngine: { _, _, result in
        engineStarted = true
        result(["ok": true])
      },
      result: { res in
        callbackResult = res as? [String: Any]
        doneExp.fulfill()
      }
    )

    wait(for: [micReachedExp], timeout: 5.0)
    bridge.stopSpeechListening(cancel: false)

    DispatchQueue.global().async {
      micAuthCompletion?(true)
    }

    wait(for: [doneExp], timeout: 5.0)
    XCTAssertEqual(callbackResult?["ok"] as? Bool, false)
    XCTAssertFalse(engineStarted, "Stale mic auth must not start audio engine")
  }

  func testSpeechListeningSupersededBySecondStart() {
    let bridge = GrassBagMacBridge()
    var firstSpeechAuth: ((SFSpeechRecognizerAuthorizationStatus) -> Void)?
    var startedLocale: String?
    var startedGen: UInt64 = 0
    var firstResult: [String: Any]?
    var secondResult: [String: Any]?
    let firstExp = expectation(description: "First speech start cancelled")
    let secondExp = expectation(description: "Second speech start succeeded")

    bridge.startSpeechListening(
      localeId: "en-US",
      requestSpeechAuth: { completion in
        firstSpeechAuth = completion
      },
      requestMicAccess: { completion in
        completion(true)
      },
      beginEngine: { locale, gen, result in
        startedLocale = locale
        startedGen = gen
        result(["ok": true, "started": true])
      },
      result: { res in
        firstResult = res as? [String: Any]
        firstExp.fulfill()
      }
    )

    bridge.startSpeechListening(
      localeId: "zh-CN",
      requestSpeechAuth: { completion in
        DispatchQueue.global().async { completion(.authorized) }
      },
      requestMicAccess: { completion in
        DispatchQueue.global().async { completion(true) }
      },
      beginEngine: { locale, gen, result in
        startedLocale = locale
        startedGen = gen
        result(["ok": true, "started": true])
      },
      result: { res in
        secondResult = res as? [String: Any]
        secondExp.fulfill()
      }
    )

    let activeGen = bridge.speechSessionGen
    DispatchQueue.global().async {
      firstSpeechAuth?(.authorized)
    }

    wait(for: [firstExp, secondExp], timeout: 5.0)
    XCTAssertEqual(firstResult?["ok"] as? Bool, false)
    XCTAssertEqual(secondResult?["ok"] as? Bool, true)
    XCTAssertEqual(startedLocale, "zh-CN")
    XCTAssertEqual(startedGen, activeGen)
  }

  func testAudioEngineStartFailureRemovesTapBeforeCleanup() {
    enum StubEngineError: Error { case startFailed }
    var events: [String] = []

    XCTAssertThrowsError(
      try gbRunAudioEngineStartWithTapCleanup(
        installTap: { events.append("installTap") },
        startEngine: {
          events.append("startEngine")
          throw StubEngineError.startFailed
        },
        removeTap: { events.append("removeTap") },
        cleanup: { events.append("cleanup") }
      )
    )

    XCTAssertEqual(events, ["installTap", "startEngine", "removeTap", "cleanup"])
  }

  // MARK: - 2. WAV Recording Generation Race & Temp File Cleanup

  func testWavRecordingGenerationRaceCancelledByStop() {
    let bridge = GrassBagMacBridge()
    var accessCompletion: ((Bool) -> Void)?
    var factoryCalled = false
    var startResult: [String: Any]?
    let startExp = expectation(description: "Stale WAV start cancelled")
    let stopExp = expectation(description: "WAV stop resolves nil")

    bridge.startWavRecording(
      requestAccess: { completion in
        accessCompletion = completion
      },
      recorderFactory: { _, _ in
        factoryCalled = true
        return (nil, true)
      },
      result: { res in
        startResult = res as? [String: Any]
        startExp.fulfill()
      }
    )

    let genBeforeStop = bridge.wavRecordingGen
    bridge.stopWavRecording { res in
      XCTAssertNil(res)
      stopExp.fulfill()
    }
    XCTAssertGreaterThan(bridge.wavRecordingGen, genBeforeStop)

    DispatchQueue.global().async {
      accessCompletion?(true)
    }

    wait(for: [stopExp, startExp], timeout: 5.0)
    XCTAssertEqual(startResult?["ok"] as? Bool, false)
    XCTAssertFalse(factoryCalled, "Cancelled WAV recording must not construct recorder")
  }

  func testWavRecordingCleansUpTempFileWhenRecordReturnsFalse() {
    let bridge = GrassBagMacBridge()
    var createdURL: URL?
    var startResult: [String: Any]?
    let exp = expectation(description: "WAV record() returning false cleans up temp file")

    bridge.startWavRecording(
      requestAccess: { completion in
        DispatchQueue.global().async { completion(true) }
      },
      recorderFactory: { url, _ in
        createdURL = url
        try Data("stub-wav".utf8).write(to: url)
        return (nil, false)
      },
      result: { res in
        startResult = res as? [String: Any]
        exp.fulfill()
      }
    )

    wait(for: [exp], timeout: 5.0)
    XCTAssertEqual(startResult?["ok"] as? Bool, false)
    XCTAssertNotNil(createdURL)
    if let url = createdURL {
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: url.path),
        "Temp WAV file must be removed immediately when rec.record() returns false"
      )
    }
  }

  func testWavRecordingCleansUpTempFileWhenRecorderThrows() {
    enum StubRecorderError: Error { case initFailed }
    let bridge = GrassBagMacBridge()
    var createdURL: URL?
    var startResult: [String: Any]?
    let exp = expectation(description: "WAV recorder throw cleans up temp file")

    bridge.startWavRecording(
      requestAccess: { completion in
        DispatchQueue.global().async { completion(true) }
      },
      recorderFactory: { url, _ in
        createdURL = url
        try Data("partial-wav".utf8).write(to: url)
        throw StubRecorderError.initFailed
      },
      result: { res in
        startResult = res as? [String: Any]
        exp.fulfill()
      }
    )

    wait(for: [exp], timeout: 5.0)
    XCTAssertEqual(startResult?["ok"] as? Bool, false)
    XCTAssertNotNil(createdURL)
    if let url = createdURL {
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: url.path),
        "Temp WAV file must be removed immediately when recorder initialization throws"
      )
    }
  }

  // MARK: - 3. TTS UtteranceId ObjectIdentifier Mapping

  func testTtsUtteranceIdsPreventCrossTalkOnCancelAndFinish() {
    let bridge = GrassBagMacBridge()
    let synth = AVSpeechSynthesizer()
    let utt1 = AVSpeechUtterance(string: "first utterance")
    let utt2 = AVSpeechUtterance(string: "second utterance")

    var emitted: [(state: String, utteranceId: String)] = []
    let exp = expectation(description: "Receive all 5 TTS state events")
    exp.expectedFulfillmentCount = 5

    _ = bridge.onListen(withArguments: nil) { rawEvent in
      guard let event = rawEvent as? [String: Any],
            (event["type"] as? String) == "tts.state",
            let data = event["data"] as? [String: Any] else {
        return
      }
      emitted.append((
        state: (data["state"] as? String) ?? "",
        utteranceId: (data["utteranceId"] as? String) ?? ""
      ))
      exp.fulfill()
    }
    defer { _ = bridge.onCancel(withArguments: nil) }

    bridge.registerTtsUtterance(utt1, utteranceId: "utt-1")
    bridge.registerTtsUtterance(utt2, utteranceId: "utt-2")

    // New utterance starts, then old utterance's cancel arrives late: must NOT overwrite utt-2.
    bridge.speechSynthesizer(synth, didStart: utt2)
    bridge.speechSynthesizer(synth, didCancel: utt1)
    bridge.speechSynthesizer(synth, didFinish: utt2)
    // Duplicate callbacks must yield empty utteranceId because entries were removed.
    bridge.speechSynthesizer(synth, didCancel: utt1)
    bridge.speechSynthesizer(synth, didFinish: utt2)

    wait(for: [exp], timeout: 5.0)
    XCTAssertEqual(emitted.count, 5)
    XCTAssertEqual(emitted[0].state, "speaking")
    XCTAssertEqual(emitted[0].utteranceId, "utt-2")
    XCTAssertEqual(emitted[1].state, "stopped")
    XCTAssertEqual(emitted[1].utteranceId, "utt-1")
    XCTAssertEqual(emitted[2].state, "done")
    XCTAssertEqual(emitted[2].utteranceId, "utt-2")
    XCTAssertEqual(emitted[3].state, "stopped")
    XCTAssertEqual(emitted[3].utteranceId, "")
    XCTAssertEqual(emitted[4].state, "done")
    XCTAssertEqual(emitted[4].utteranceId, "")
  }

  // MARK: - 4. playAudioMac Source Validation

  func testValidateMacAudioSourceAllowsValidHttpAndHttps() {
    if case .allowed(let url) = gbValidateMacAudioSource("https://cdn.example.com/audio/beep.mp3", allowedLocalRoots: []) {
      XCTAssertEqual(url.absoluteString, "https://cdn.example.com/audio/beep.mp3")
    } else {
      XCTFail("Expected valid https URL to be allowed")
    }

    if case .allowed(let url) = gbValidateMacAudioSource("http://127.0.0.1:8080/sound.wav", allowedLocalRoots: []) {
      XCTAssertEqual(url.absoluteString, "http://127.0.0.1:8080/sound.wav")
    } else {
      XCTFail("Expected valid http URL to be allowed")
    }
  }

  func testValidateMacAudioSourceRejectsIllegalSchemesControlCharsAndInvalidHosts() {
    let badInputs: [String?] = [
      nil,
      "",
      "   ",
      "https://example.com/a.mp3\n",
      "https://example.com/a.mp3\r\n",
      "https://example.com/a.mp3\0",
      "javascript:alert(1)",
      "data:audio/wav;base64,UklGRg==",
      "ftp://example.com/a.mp3",
      "smb://fileserver/share/a.mp3",
      "mailto:user@example.com",
      "tel:+1234567890",
      "https:///missing-host.mp3",
      "http://evil\\host/a.mp3",
      "file://remote.example.com/tmp/a.wav",
    ]
    for input in badInputs {
      switch gbValidateMacAudioSource(input, allowedLocalRoots: []) {
      case .allowed(let url):
        XCTFail("Expected input \(String(describing: input)) to be rejected, but allowed \(url)")
      case .rejected:
        break
      }
    }
  }

  func testValidateMacAudioSourceEnforcesLocalRootBoundaryAndRegularFile() throws {
    let fm = FileManager.default
    let sandboxBase = fm.temporaryDirectory.appendingPathComponent("gb_audio_test_\(UUID().uuidString)", isDirectory: true)
    let allowedRoot = sandboxBase.appendingPathComponent("allowed_cache", isDirectory: true)
    let outsideRoot = sandboxBase.appendingPathComponent("outside_secret", isDirectory: true)
    try fm.createDirectory(at: allowedRoot, withIntermediateDirectories: true)
    try fm.createDirectory(at: outsideRoot, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sandboxBase) }

    let validFile = allowedRoot.appendingPathComponent("clip.wav")
    try Data("RIFF".utf8).write(to: validFile)
    let outsideFile = outsideRoot.appendingPathComponent("secret.wav")
    try Data("SECRET".utf8).write(to: outsideFile)
    let subDir = allowedRoot.appendingPathComponent("subdir", isDirectory: true)
    try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
    let symlinkEscape = allowedRoot.appendingPathComponent("escape.wav")
    try fm.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideFile)

    // Allowed: regular file via raw path and file:// URL
    if case .allowed(let resolved) = gbValidateMacAudioSource(validFile.path, allowedLocalRoots: [allowedRoot]) {
      XCTAssertEqual(resolved.path, validFile.standardizedFileURL.resolvingSymlinksInPath().path)
    } else {
      XCTFail("Expected regular file inside allowed root to be allowed")
    }

    if case .allowed(let resolved) = gbValidateMacAudioSource(validFile.absoluteString, allowedLocalRoots: [allowedRoot]) {
      XCTAssertEqual(resolved.path, validFile.standardizedFileURL.resolvingSymlinksInPath().path)
    } else {
      XCTFail("Expected file:// URL inside allowed root to be allowed")
    }

    // Rejected: outside path, traversal, symlink escape, directory, missing file, relative path, NUL byte
    let traversalPath = allowedRoot.path + "/../outside_secret/secret.wav"
    let missingFile = allowedRoot.appendingPathComponent("does_not_exist.wav").path
    let rejectedLocalInputs = [
      outsideFile.path,
      outsideFile.absoluteString,
      traversalPath,
      "file://" + traversalPath,
      symlinkEscape.path,
      symlinkEscape.absoluteString,
      subDir.path,
      allowedRoot.path,
      missingFile,
      "relative/clip.wav",
      validFile.path + "\0.mp3",
    ]
    for input in rejectedLocalInputs {
      switch gbValidateMacAudioSource(input, allowedLocalRoots: [allowedRoot]) {
      case .allowed(let url):
        XCTFail("Expected local input \(input) to be rejected, but allowed \(url)")
      case .rejected:
        break
      }
    }
  }
}
