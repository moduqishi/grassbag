import AVFoundation
import Cocoa
import Darwin
import FlutterMacOS
@testable import grassbag
import PDFKit
import Security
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
    let validUrls = [
      "https://cdn.example.com/audio/beep.mp3",
      "https://cdn.example.com/audio/beep@2x.mp3",
      "http://media.example.com:8080/sound.wav",
      "https://1.1.1.1/audio/sample.mp3",
      "https://[2606:4700:4700::1111]/audio/sample.mp3",
      "https://12345.example.com/audio/sample.mp3",
    ]
    for raw in validUrls {
      if case .allowed(let url) = gbValidateMacAudioSource(raw, allowedLocalRoots: []) {
        XCTAssertEqual(url.absoluteString, raw)
      } else {
        XCTFail("Expected valid public URL to be allowed: \(raw)")
      }
    }
  }

  func testValidateMacAudioSourceRejectsCredentialUrlsWhitespaceAndBackslash() {
    let badInputs = [
      "https://user:pass@cdn.example.com/a.mp3",
      "https://user@cdn.example.com/a.mp3",
      "https://@cdn.example.com/a.mp3",
      "http://:@cdn.example.com/a.mp3",
      "https://cdn.example.com@127.0.0.1/a.mp3",
      "https://cdn.example.com/my audio.mp3",
      "https://cdn.example.com/a.mp3\u{00A0}",
      "https://cdn.example.com\\@127.0.0.1/a.mp3",
      "https://cdn.example.com/a\\b.mp3",
    ]
    for input in badInputs {
      switch gbValidateMacAudioSource(input, allowedLocalRoots: []) {
      case .allowed(let url):
        XCTFail("Expected credential/whitespace/backslash URL \(input) to be rejected, but allowed \(url)")
      case .rejected:
        break
      }
    }
  }

  func testValidateMacAudioSourceRejectsSsrfLoopbackPrivateMetadataAndNonStandardIpv4() {
    let ssrfUrls = [
      // Restricted hostnames (loopback, mDNS .local, cloud metadata)
      "http://localhost/sound.wav",
      "https://localhost:8080/sound.wav",
      "https://localhost./sound.wav",
      "https://api.localhost/sound.wav",
      "https://sub.api.localhost./sound.wav",
      "http://my-mac.local/sound.wav",
      "https://printer.local./sound.wav",
      "http://ip6-localhost/sound.wav",
      "http://ip6-loopback/sound.wav",
      "http://metadata.google.internal/computeMetadata/v1/",
      "https://metadata.google.internal./computeMetadata/v1/",
      "https://sub.metadata.google.internal/a.mp3",
      "https://metadata.goog/a.mp3",
      "https://metadata.azure.internal/a.mp3",
      "http://instance-data/latest/meta-data/",
      "http://instance-data.ec2.internal/latest/meta-data/",
      "http://metadata.tencentyun.com/latest/meta-data/",
      // Standard IPv4 loopback, unspecified, private, CGNAT, IMDS, link-local, reserved
      "http://127.0.0.1:8080/sound.wav",
      "https://127.0.0.1/a.mp3",
      "http://127.1.2.3/a.mp3",
      "http://0.0.0.0/a.mp3",
      "http://0.1.2.3/a.mp3",
      "http://10.0.0.1/a.mp3",
      "http://172.16.0.1/a.mp3",
      "http://172.31.255.254/a.mp3",
      "http://192.168.1.1/a.mp3",
      "http://100.64.0.1/a.mp3",
      "http://100.100.100.200/latest/meta-data",
      "http://169.254.169.254/latest/meta-data",
      "https://169.254.0.1/a.mp3",
      "http://224.0.0.1/a.mp3",
      "http://255.255.255.255/a.mp3",
      // Non-standard octal, hex, shorthand, and single-integer IPv4 literals
      "http://0177.0.0.1/a.mp3",
      "http://0x7f.0.0.1/a.mp3",
      "http://0x7f000001/a.mp3",
      "http://2130706433/a.mp3",
      "http://127.1/a.mp3",
      "http://0/a.mp3",
      "http://0251.0376.0251.0376/latest/meta-data",
      "http://0xa9fea9fe/latest/meta-data",
      "http://2852039166/latest/meta-data",
      "http://169.254.43518/latest/meta-data",
      "http://1684301000/latest/meta-data",
      "http://0x646464c8/latest/meta-data",
      "http://012.0.0.1/a.mp3",
      "http://3232235777/a.mp3",
      // Malformed / overflowing all-numeric hosts (fail-closed)
      "http://999999999999/a.mp3",
      "http://0178.0.0.1/a.mp3",
      "http://127.0.0.256/a.mp3",
      "http://0x100000000/a.mp3",
    ]
    for input in ssrfUrls {
      switch gbValidateMacAudioSource(input, allowedLocalRoots: []) {
      case .allowed(let url):
        XCTFail("Expected SSRF URL \(input) to be rejected, but allowed \(url)")
      case .rejected:
        break
      }
    }
  }

  func testValidateMacAudioSourceRejectsRestrictedIpv6AndMalformedHosts() {
    let ipv6SsrfUrls = [
      // Loopback & unspecified
      "http://[::1]:8080/a.mp3",
      "https://[::]/a.mp3",
      // Link-local (with and without zone ID) & deprecated site-local
      "http://[fe80::1]/a.mp3",
      "http://[fe80::1%25en0]/a.mp3",
      "http://[fec0::1]/a.mp3",
      // ULA & AWS IPv6 IMDS
      "http://[fc00::1]/a.mp3",
      "http://[fd00::1]/a.mp3",
      "http://[fd00:ec2::254]/latest/meta-data",
      // IPv4-mapped IPv6
      "http://[::ffff:127.0.0.1]/a.mp3",
      "http://[::ffff:7f00:1]/a.mp3",
      "http://[::ffff:169.254.169.254]/latest/meta-data",
      "http://[::ffff:10.0.0.1]/a.mp3",
      "http://[::ffff:100.100.100.200]/latest/meta-data",
      // IPv4-compatible & IPv4-translated (SIIT)
      "http://[::127.0.0.1]/a.mp3",
      "http://[::ffff:0:169.254.169.254]/a.mp3",
      // NAT64 well-known (64:ff9b::/96) & local-use (64:ff9b:1::/48)
      "http://[64:ff9b::127.0.0.1]/a.mp3",
      "http://[64:ff9b::169.254.169.254]/a.mp3",
      "http://[64:ff9b::10.0.0.1]/a.mp3",
      "http://[64:ff9b:1::1.1.1.1]/a.mp3",
      // 6to4 (2002::/16) & Teredo (2001:0000::/32) fail-closed
      "http://[2002:7f00:0001::1]/a.mp3",
      "http://[2002:0101:0101::1]/a.mp3",
      "http://[2001:0000:4136:e378:8000:63bf:3fff:fdd2]/a.mp3",
    ]
    for input in ipv6SsrfUrls {
      switch gbValidateMacAudioSource(input, allowedLocalRoots: []) {
      case .allowed(let url):
        XCTFail("Expected IPv6 SSRF URL \(input) to be rejected, but allowed \(url)")
      case .rejected:
        break
      }
    }

    // Direct host policy fail-closed checks for malformed IPv6 & numeric literals
    let malformedHosts = [
      "",
      "[::1",
      "::1]",
      "[invalid::ipv6]",
      "fe80::zzzz",
      ":::1",
      "99999999999999",
      "0178.0.0.1",
      "127.0.0.256",
      "1.2.3.4.5",
      "0x100000000",
    ]
    for host in malformedHosts {
      XCTAssertTrue(
        gbIsRestrictedMacAudioHost(host),
        "Expected malformed host '\(host)' to fail closed as restricted"
      )
    }

    XCTAssertFalse(gbIsRestrictedMacAudioHost("cdn.example.com"))
    XCTAssertFalse(gbIsRestrictedMacAudioHost("1.1.1.1"))
    XCTAssertFalse(gbIsRestrictedMacAudioHost("[2606:4700:4700::1111]"))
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

  // MARK: - 5. Direct No-Redirect Probe Session & Sync Timeout Hardening (R21-A1)

  func testDirectNoRedirectSessionDisablesProxyAndUsesNoRedirectDelegate() {
    let session = gbMakeDirectNoRedirectURLSession(
      timeoutIntervalForRequest: 0.55,
      timeoutIntervalForResource: 0.65,
      httpMaximumConnectionsPerHost: 4
    )
    defer { session.invalidateAndCancel() }

    let proxyDict = session.configuration.connectionProxyDictionary
    XCTAssertNotNil(proxyDict, "Direct probe session must explicitly set connectionProxyDictionary")
    XCTAssertTrue(proxyDict?.isEmpty == true, "Direct probe session must set connectionProxyDictionary to empty dictionary [:]")
    XCTAssertTrue(session.delegate is GbNoRedirectSessionDelegate, "Direct probe session must attach GbNoRedirectSessionDelegate")
    XCTAssertFalse(session.configuration.httpShouldSetCookies)
    XCTAssertEqual(session.configuration.httpCookieAcceptPolicy, .never)
  }

  func testSyncHttpProbeDoesNotFollow302RedirectOrLeakCredentials() throws {
    let trapServer = try GbLoopbackHttpServer { _ in
      return "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}"
    }
    defer { trapServer.stop() }

    let primaryServer = try GbLoopbackHttpServer { _ in
      return "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(trapServer.port)/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }
    defer { primaryServer.stop() }

    let session = gbMakeDirectNoRedirectURLSession(
      timeoutIntervalForRequest: 1.0,
      timeoutIntervalForResource: 1.5
    )
    defer { session.invalidateAndCancel() }

    let targetURL = URL(string: "http://127.0.0.1:\(primaryServer.port)/gbridge/v1/capabilities")!
    var req = URLRequest(url: targetURL)
    req.httpMethod = "GET"
    req.setValue("Bearer super-secret-local-token", forHTTPHeaderField: "Authorization")
    req.setValue("dsh_session=secret-cookie-value", forHTTPHeaderField: "Cookie")

    let resp = gbPerformSyncHttpProbe(session: session, request: req, waitTimeout: 1.5)
    XCTAssertFalse(resp.timedOut, "302 response should complete immediately without timing out")
    XCTAssertEqual(resp.statusCode, 302, "302 redirect must be returned as-is without following")

    let primaryReqs = primaryServer.receivedRequests()
    XCTAssertEqual(primaryReqs.count, 1)
    XCTAssertTrue(primaryReqs[0].contains("Authorization: Bearer super-secret-local-token"))
    XCTAssertTrue(primaryReqs[0].contains("Cookie: dsh_session=secret-cookie-value"))

    let trapReqs = trapServer.receivedRequests()
    XCTAssertTrue(
      trapReqs.isEmpty,
      "Redirect target must never be contacted or receive Authorization/Cookie headers"
    )
  }

  func testProbeEndpointSyncRejects302CaptivePortalAndDoesNotLeakCredentials() throws {
    let portalTrap = try GbLoopbackHttpServer { _ in
      return "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 22\r\nConnection: close\r\n\r\n{\"dshVersion\":\"1.0.0\"}"
    }
    defer { portalTrap.stop() }

    let spoofedHost = try GbLoopbackHttpServer { _ in
      return "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(portalTrap.port)/login\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }
    defer { spoofedHost.stop() }

    let session = gbMakeDirectNoRedirectURLSession(
      timeoutIntervalForRequest: 0.55,
      timeoutIntervalForResource: 0.65
    )
    defer { session.invalidateAndCancel() }

    let bridge = GrassBagMacBridge()
    let hit = bridge.probeEndpointSync(
      host: "127.0.0.1",
      port: Int(spoofedHost.port),
      session: session,
      candidateTokens: ["tok-secret-1"],
      candidateCookie: "sid=cookie-secret-1"
    )

    XCTAssertNil(hit, "302 redirect from captive portal or spoofed host must not produce a valid DSH hit")
    XCTAssertTrue(
      portalTrap.receivedRequests().isEmpty,
      "probeEndpointSync must never follow 302 redirects or leak Bearer/Cookie credentials"
    )
  }

  func testSyncHttpProbeCancelsSlowTaskOnTimeoutAndIgnoresLateCallback() {
    GbProbeMockURLProtocol.reset()
    defer { GbProbeMockURLProtocol.reset() }

    let cancelledExp = expectation(description: "Timed-out URLSession task is cancelled")
    let lateSentExp = expectation(description: "Late callback fired after timeout")
    let slowURL = URL(string: "http://127.0.0.1:3081/slow-probe")!

    GbProbeMockURLProtocol.setHandler { _ in
      return .slow(
        delay: 0.30,
        statusCode: 200,
        body: Data("{\"late\":true}".utf8),
        onCancel: { cancelledExp.fulfill() },
        onLateAttempt: { lateSentExp.fulfill() }
      )
    }

    let session = gbMakeDirectNoRedirectURLSession(
      timeoutIntervalForRequest: 2.0,
      timeoutIntervalForResource: 2.0,
      protocolClasses: [GbProbeMockURLProtocol.self]
    )
    defer { session.invalidateAndCancel() }

    var req = URLRequest(url: slowURL)
    req.httpMethod = "GET"
    let resp = gbPerformSyncHttpProbe(session: session, request: req, waitTimeout: 0.08)

    XCTAssertTrue(resp.timedOut, "Slow probe exceeding waitTimeout must time out")
    XCTAssertEqual(resp.statusCode, 0, "Timed-out probe must not report HTTP status")
    XCTAssertNil(resp.data, "Timed-out probe must not return partial/late data")

    wait(for: [cancelledExp, lateSentExp], timeout: 2.0)

    // Verify one-shot state box rejects late completions after timeout without data race or overwrite.
    let state = GbSyncHttpProbeState()
    let timedOutSnapshot = state.markTimedOutIfUnsettled(latencyMs: 80)
    XCTAssertTrue(timedOutSnapshot.timedOut)
    XCTAssertEqual(timedOutSnapshot.statusCode, 0)
    XCTAssertNil(timedOutSnapshot.data)

    let group = DispatchGroup()
    for i in 1...16 {
      group.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        let accepted = state.complete(statusCode: 200, data: Data("late-\(i)".utf8), latencyMs: 5)
        XCTAssertFalse(accepted, "Late completion after timeout must be rejected")
        group.leave()
      }
    }
    group.wait()

    let afterLate = state.snapshot()
    XCTAssertTrue(afterLate.timedOut)
    XCTAssertEqual(afterLate.statusCode, 0)
    XCTAssertNil(afterLate.data)
    XCTAssertEqual(afterLate.latencyMs, 80)
  }

  func testProbeEndpointSyncUsesMinimumPositiveLatencyAcrossStages() {
    GbProbeMockURLProtocol.reset()
    defer { GbProbeMockURLProtocol.reset() }

    GbProbeMockURLProtocol.setHandler { request in
      let path = request.url?.path ?? ""
      if path == "/plugins/events" {
        let sse = "data: {\"bridgeVersion\":\"1.2.3\",\"surface\":\"desktop\",\"graph\":{\"release\":{\"version\":\"2.0.0\"}}}\n\n"
        return .respond(statusCode: 200, body: Data(sse.utf8), delay: 0.01)
      }
      if path == "/gbridge/v1/capabilities" {
        return .respond(statusCode: 200, body: Data("{\"dshVersion\":\"2.0.0\",\"bridgeVersion\":\"1.2.3\"}".utf8), delay: 0.14)
      }
      return .respond(statusCode: 404, body: Data(), delay: 0)
    }

    let session = gbMakeDirectNoRedirectURLSession(
      timeoutIntervalForRequest: 1.0,
      timeoutIntervalForResource: 1.5,
      protocolClasses: [GbProbeMockURLProtocol.self]
    )
    defer { session.invalidateAndCancel() }

    let bridge = GrassBagMacBridge()
    let hit = bridge.probeEndpointSync(
      host: "127.0.0.1",
      port: 3081,
      session: session,
      candidateTokens: ["valid-token"]
    )

    XCTAssertNotNil(hit)
    let recordedLatency = (hit?["latencyMs"] as? Int) ?? 999
    XCTAssertGreaterThanOrEqual(recordedLatency, 1)
    XCTAssertLessThan(recordedLatency, 120, "latencyMs should use min(stage2Ms, stage1LatencyMs) rather than discarding stage 1 latency")
  }

  // MARK: - 6. WebView Cookie Bridge Security Policy (R45-A3)

  func testWebViewCookieBridgeAllowsValidHttpAndPreservesUppercaseHttpsSecureFlag() {
    let validUrls = [
      ("https://example.com/app", "example.com", true),
      ("http://127.0.0.1:8080/preview", "127.0.0.1", false),
      ("HTTPS://SSO.EXAMPLE.COM/callback?code=1", "SSO.EXAMPLE.COM", true),
      ("HtTpS://secure.example.com/login", "secure.example.com", true),
      ("  http://localhost:3000/  ", "localhost", false),
    ]
    for (rawUrl, expectedHost, expectedSecure) in validUrls {
      let validated = gbValidateWebViewCookieUrl(rawUrl)
      XCTAssertNotNil(validated, "Expected valid cookie URL: \(rawUrl)")
      XCTAssertEqual(validated?.host, expectedHost)
      let req = gbValidateWebViewCookieSetRequest(
        url: rawUrl,
        cookieHeader: "session=abc123; token=base64==; cleared=; \t theme = dark "
      )
      XCTAssertNotNil(req, "Expected valid cookie set request for \(rawUrl)")
      XCTAssertEqual(req?.host, expectedHost)
      XCTAssertEqual(req?.isSecure, expectedSecure, "Expected isSecure=\(expectedSecure) for \(rawUrl)")
      XCTAssertEqual(req?.pairs, [
        GbWebViewCookiePair(name: "session", value: "abc123"),
        GbWebViewCookiePair(name: "token", value: "base64=="),
        GbWebViewCookiePair(name: "cleared", value: ""),
        GbWebViewCookiePair(name: "theme", value: "dark"),
      ])
    }
  }

  func testWebViewCookieBridgeFiltersRfc6265AttributesAndEmptyNames() {
    let header = [
      "sid=real_value",
      "Path=/admin",
      "path=/",
      "Domain=.evil.example",
      "DOMAIN=example.com",
      "Expires=Wed, 21 Oct 2026 07:28:00 GMT",
      "Max-Age=3600",
      "SameSite=None",
      "Priority=High",
      "HttpOnly",
      "HttpOnly=true",
      "Secure",
      "secure=1",
      "Partitioned",
      "PARTITIONED=true",
      "=empty_name_1",
      "   =empty_name_2",
      "malformed_no_equals",
      "prefs=compact",
    ].joined(separator: "; ")

    let pairs = gbParseWebViewCookieHeader(header)
    XCTAssertEqual(pairs, [
      GbWebViewCookiePair(name: "sid", value: "real_value"),
      GbWebViewCookiePair(name: "prefs", value: "compact"),
    ])

    let req = gbValidateWebViewCookieSetRequest(url: "https://example.com/", cookieHeader: header)
    XCTAssertEqual(req?.pairs, pairs)
  }

  func testWebViewCookieBridgeRejectsDisallowedSchemesEmptyHostAndControlChars() {
    let blockedUrls: [String?] = [
      nil,
      "",
      "   ",
      "file:///etc/passwd",
      "javascript:alert(1)",
      "data:text/html,<h1>x</h1>",
      "ftp://example.com/a",
      "mailto:test@example.com",
      "ws://example.com/socket",
      "https:///missing-host",
      "http://",
      "https://:8443/path",
      "https://example.com/\r\nSet-Cookie: evil=1",
      "https://example.com/\nfoo",
      "https://example.com/\rfoo",
      "https://example.com/\u{0}null",
      "https://example.com/\u{7F}del",
      "https://example.com/a b",
      "https://example.com/a\\b",
    ]
    for raw in blockedUrls {
      XCTAssertNil(gbValidateWebViewCookieUrl(raw), "Expected URL to be rejected: \(String(describing: raw))")
      XCTAssertNil(
        gbValidateWebViewCookieSetRequest(url: raw, cookieHeader: "session=ok"),
        "Expected cookie set request to reject URL: \(String(describing: raw))"
      )
    }

    let blockedHeaders: [String?] = [
      nil,
      "",
      "   ",
      "session=ok\r\nSet-Cookie: admin=1",
      "session=ok\nadmin=1",
      "session=ok\radmin=1",
      "session=ok\u{0}admin=1",
      "session=ok\u{7F}bad",
    ]
    for header in blockedHeaders {
      XCTAssertTrue(
        gbParseWebViewCookieHeader(header).isEmpty,
        "Expected header to produce empty pairs: \(String(describing: header))"
      )
      XCTAssertNil(
        gbValidateWebViewCookieSetRequest(url: "https://example.com/", cookieHeader: header),
        "Expected cookie set request to reject header: \(String(describing: header))"
      )
    }
  }

  func testWebViewCookieBridgeReturnsNilWhenNoEffectiveCookiePairs() {
    let emptyEffectiveHeaders = [
      "Path=/; Domain=example.com; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Max-Age=60; SameSite=Lax; Priority=Medium; HttpOnly=true; Secure=true; Partitioned=1",
      "HttpOnly; Secure; Partitioned",
      "=missing_name;   =another_missing",
      ";;;   ;;",
      "no_equals_token",
    ]
    for header in emptyEffectiveHeaders {
      XCTAssertTrue(gbParseWebViewCookieHeader(header).isEmpty, "Expected no valid pairs for: \(header)")
      XCTAssertNil(
        gbValidateWebViewCookieSetRequest(url: "https://example.com/", cookieHeader: header),
        "Expected nil request (false result) when no effective cookie pairs remain: \(header)"
      )
    }
  }

  // MARK: - 7. Atomic 0600 Protected File I/O & Locked Fallback Vault (R50-A5)

  func testWriteProtectedFileAtomicCreatesStrict0600AndRejectsSymlinks() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("gb_vault_atomic_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. gbEnsureProtectedDirectory creates 0700 dir, tightens loose 0755 dir, and rejects symlink dir
    let protectedDir = root.appendingPathComponent("protected_dir", isDirectory: true)
    try gbEnsureProtectedDirectory(protectedDir)
    var dirSt = stat()
    XCTAssertEqual(Darwin.lstat(protectedDir.path, &dirSt), 0)
    XCTAssertEqual(dirSt.st_mode & S_IFMT, S_IFDIR)
    XCTAssertEqual(dirSt.st_mode & 0o777, 0o700, "Protected directory must be created with strict 0700 permissions")

    let looseDir = root.appendingPathComponent("loose_dir", isDirectory: true)
    try fm.createDirectory(at: looseDir, withIntermediateDirectories: true)
    XCTAssertEqual(Darwin.chmod(looseDir.path, 0o755), 0)
    try gbEnsureProtectedDirectory(looseDir)
    var looseSt = stat()
    XCTAssertEqual(Darwin.lstat(looseDir.path, &looseSt), 0)
    XCTAssertEqual(looseSt.st_mode & 0o777, 0o700, "Existing loose directory must be tightened to 0700")

    let symlinkDir = root.appendingPathComponent("symlink_dir", isDirectory: true)
    try fm.createSymbolicLink(at: symlinkDir, withDestinationURL: protectedDir)
    XCTAssertThrowsError(try gbEnsureProtectedDirectory(symlinkDir)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }

    // 2. gbWriteProtectedFileAtomic writes strict 0600 file with intact payload and leaves no temp files
    let secretFile = protectedDir.appendingPathComponent(".vault_key.bin")
    let payload1 = Data((0..<32).map { UInt8($0) })
    try gbWriteProtectedFileAtomic(data: payload1, to: secretFile)

    var fileSt = stat()
    XCTAssertEqual(Darwin.lstat(secretFile.path, &fileSt), 0)
    XCTAssertEqual(fileSt.st_mode & S_IFMT, S_IFREG)
    XCTAssertEqual(fileSt.st_mode & 0o777, 0o600, "Atomic protected write must create strict 0600 file")
    XCTAssertEqual(try gbReadProtectedFile(at: secretFile), payload1)

    // Overwrite atomically and confirm no stale temp files remain
    let payload2 = Data("updated-secret-vault-blob-1234567890".utf8)
    try gbWriteProtectedFileAtomic(data: payload2, to: secretFile)
    XCTAssertEqual(Darwin.lstat(secretFile.path, &fileSt), 0)
    XCTAssertEqual(fileSt.st_mode & 0o777, 0o600)
    XCTAssertEqual(try gbReadProtectedFile(at: secretFile), payload2)
    let dirEntries = try fm.contentsOfDirectory(atPath: protectedDir.path)
    XCTAssertEqual(dirEntries, [".vault_key.bin"], "No leftover .tmp files should remain after atomic rename")

    // 3. Reject symlink destination without touching target file
    let victimFile = root.appendingPathComponent("victim.txt")
    let victimOriginal = Data("do-not-overwrite".utf8)
    try victimOriginal.write(to: victimFile)
    let symlinkTarget = protectedDir.appendingPathComponent("link_target.bin")
    try fm.createSymbolicLink(at: symlinkTarget, withDestinationURL: victimFile)

    XCTAssertThrowsError(try gbWriteProtectedFileAtomic(data: Data("evil".utf8), to: symlinkTarget)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertEqual(try Data(contentsOf: victimFile), victimOriginal, "Symlink destination target must remain unmodified")

    // 4. gbReadProtectedFile rejects symlinks and directories
    XCTAssertThrowsError(try gbReadProtectedFile(at: symlinkTarget)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertThrowsError(try gbReadProtectedFile(at: protectedDir)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .notRegularFile)
    }
  }

  func testFallbackVaultConcurrentInitAndReadModifyWriteHasZeroKeyLossOrCorruption() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("gb_vault_race_\(UUID().uuidString)", isDirectory: true)
    let vaultDir = root.appendingPathComponent("vault_home", isDirectory: true)
    defer { try? fm.removeItem(at: root) }

    let store = GbFallbackVaultStore { vaultDir }
    let workerCount = 10
    let keysPerWorker = 12
    let startGate = DispatchGroup()
    startGate.enter()
    let doneGroup = DispatchGroup()
    let failureLock = NSLock()
    var failures: [String] = []

    func recordFailure(_ msg: String) {
      failureLock.lock()
      failures.append(msg)
      failureLock.unlock()
    }

    for worker in 0..<workerCount {
      doneGroup.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        startGate.wait()
        for idx in 0..<keysPerWorker {
          let key = "w\(worker)_k\(idx)"
          let val = "value-\(worker)-\(idx)-payload"
          if !store.put(key: key, value: val) {
            recordFailure("put failed for \(key)")
          }
          if store.get(key: key) != val {
            recordFailure("immediate get mismatch for \(key)")
          }
          let ephemeralKey = "w\(worker)_tmp_\(idx)"
          if !store.put(key: ephemeralKey, value: "tmp") {
            recordFailure("ephemeral put failed for \(ephemeralKey)")
          }
          if !store.delete(key: ephemeralKey) {
            recordFailure("ephemeral delete failed for \(ephemeralKey)")
          }
        }
        doneGroup.leave()
      }
    }

    // Concurrent readers racing against initial key creation and writes
    for reader in 0..<4 {
      doneGroup.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        startGate.wait()
        for i in 0..<60 {
          _ = store.get(key: "w\(reader % workerCount)_k\(i % keysPerWorker)")
        }
        doneGroup.leave()
      }
    }

    // Release all threads at once to stress first-time key creation + RMW locking
    startGate.leave()
    doneGroup.wait()

    XCTAssertTrue(failures.isEmpty, "Unexpected concurrent vault failures: \(failures)")

    // Verify permissions on vault directory, key file, and encrypted store file
    var dirSt = stat()
    XCTAssertEqual(Darwin.lstat(vaultDir.path, &dirSt), 0)
    XCTAssertEqual(dirSt.st_mode & 0o777, 0o700)

    let keyFile = vaultDir.appendingPathComponent(".vault_key.bin")
    let storeFile = vaultDir.appendingPathComponent(".vault_store.enc")
    var keySt = stat()
    var storeSt = stat()
    XCTAssertEqual(Darwin.lstat(keyFile.path, &keySt), 0)
    XCTAssertEqual(keySt.st_mode & 0o777, 0o600)
    XCTAssertEqual(keySt.st_size, 32)
    XCTAssertEqual(Darwin.lstat(storeFile.path, &storeSt), 0)
    XCTAssertEqual(storeSt.st_mode & 0o777, 0o600)

    // Every single persistent key must survive with exact value; every ephemeral key must be deleted
    for worker in 0..<workerCount {
      for idx in 0..<keysPerWorker {
        let key = "w\(worker)_k\(idx)"
        let expected = "value-\(worker)-\(idx)-payload"
        XCTAssertEqual(store.get(key: key), expected, "Missing or corrupted key after concurrent writes: \(key)")
        XCTAssertNil(store.get(key: "w\(worker)_tmp_\(idx)"))
      }
    }

    // Symlink hardening on vault files: replace .vault_store.enc with symlink -> must fail closed
    let outsideSecret = root.appendingPathComponent("outside.txt")
    try Data("outside-original".utf8).write(to: outsideSecret)
    try fm.removeItem(at: storeFile)
    try fm.createSymbolicLink(at: storeFile, withDestinationURL: outsideSecret)
    XCTAssertFalse(store.put(key: "after_symlink", value: "should_fail"))
    XCTAssertNil(store.get(key: "w0_k0"))
    XCTAssertEqual(try Data(contentsOf: outsideSecret), Data("outside-original".utf8))
  }

  // MARK: - 8. Remote Audio DNS Validation & Anti-Redirect SSRF Prefetch (R50-A5)

  func testRemoteAudioDnsValidationRejectsLoopbackPrivateMetadataAndMixedIps() {
    let blockedCases: [(String, [String])] = [
      ("loopback-v4.example.com", ["127.0.0.1"]),
      ("loopback-v6.example.com", ["::1"]),
      ("private-10.example.com", ["10.0.0.8"]),
      ("private-172.example.com", ["172.16.4.2"]),
      ("private-192.example.com", ["192.168.1.50"]),
      ("imds-aws.example.com", ["169.254.169.254"]),
      ("imds-ali.example.com", ["100.100.100.200"]),
      ("imds-v6.example.com", ["fd00:ec2::254"]),
      ("linklocal-v6.example.com", ["fe80::1"]),
      ("mapped-loopback.example.com", ["::ffff:127.0.0.1"]),
      ("mapped-imds.example.com", ["::ffff:169.254.169.254"]),
      ("mixed-public-and-private.example.com", ["93.184.216.34", "10.0.0.1"]),
      ("mixed-public-and-loopback-v6.example.com", ["1.1.1.1", "::1"]),
      ("empty-dns.example.com", []),
    ]

    for (host, ips) in blockedCases {
      let res = gbValidateMacAudioResolvedHost(host) { _ in .success(ips) }
      if case .allowed = res {
        XCTFail("Expected host \(host) resolving to \(ips) to be rejected")
      }
    }

    // DNS failure must fail closed
    let dnsErr = NSError(domain: "TestDns", code: -1)
    if case .allowed = gbValidateMacAudioResolvedHost("nxdomain.example.com", dnsResolver: { _ in .failure(dnsErr) }) {
      XCTFail("Expected DNS resolution failure to fail closed")
    }

    // Public IPv4 / IPv6 addresses must be allowed
    let allowedRes = gbValidateMacAudioResolvedHost("cdn.example.com") { _ in
      .success(["93.184.216.34", "2606:4700:4700::1111"])
    }
    XCTAssertEqual(allowedRes, .allowed(resolvedAddresses: ["93.184.216.34", "2606:4700:4700::1111"]))

    // Real getaddrinfo check on loopback literal
    if case .success(let resolved) = gbResolveHostAddressesWithGetaddrinfo("127.0.0.1") {
      XCTAssertTrue(resolved.contains("127.0.0.1"))
    } else {
      XCTFail("Expected getaddrinfo to resolve 127.0.0.1")
    }
    if case .allowed = gbValidateMacAudioResolvedHost("127.0.0.1") {
      XCTFail("Expected 127.0.0.1 to be rejected")
    }
  }

  func testRemoteAudioDownloadBlocks302RedirectToLoopbackAndMetadataDns() throws {
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("gb_audio_ssrf_\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 1. Real loopback ephemeral HTTP server returning 302 -> loopback trap server
    let trapServer = try GbLoopbackHttpServer { _ in
      return "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: 4\r\nConnection: close\r\n\r\nRIFF"
    }
    defer { trapServer.stop() }

    let primaryServer = try GbLoopbackHttpServer { _ in
      return "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(trapServer.port)/internal-secret.wav\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }
    defer { primaryServer.stop() }

    let redirectExp = expectation(description: "302 redirect to loopback is blocked")
    var redirectOutcome: GbMacAudioDownloadResult?
    let startURL = URL(string: "http://127.0.0.1:\(primaryServer.port)/audio.wav")!

    gbDownloadSafeRemoteMacAudio(
      url: startURL,
      tempDirectory: tempDir,
      validateInitialHop: false,
      enforceConnectedRemoteAddressPolicy: false
    ) { result in
      redirectOutcome = result
      redirectExp.fulfill()
    }

    wait(for: [redirectExp], timeout: 5.0)
    if case .rejected = redirectOutcome {
      // expected
    } else {
      XCTFail("Expected 302 redirect to 127.0.0.1 to be rejected, got: \(String(describing: redirectOutcome))")
    }
    XCTAssertEqual(primaryServer.receivedRequests().count, 1)
    XCTAssertTrue(
      trapServer.receivedRequests().isEmpty,
      "Loopback redirect target must never be contacted"
    )

    // 2. 302 redirect to domain whose DNS resolves to cloud metadata IP 169.254.169.254
    let metadataRedirectServer = try GbLoopbackHttpServer { _ in
      return "HTTP/1.1 302 Found\r\nLocation: http://rebind-meta.example.com/audio.mp3\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }
    defer { metadataRedirectServer.stop() }

    let metaExp = expectation(description: "302 redirect to metadata DNS is blocked")
    var metaOutcome: GbMacAudioDownloadResult?
    gbDownloadSafeRemoteMacAudio(
      url: URL(string: "http://127.0.0.1:\(metadataRedirectServer.port)/start.mp3")!,
      tempDirectory: tempDir,
      dnsResolver: { host in
        if host == "rebind-meta.example.com" {
          return .success(["169.254.169.254"])
        }
        return .success(["93.184.216.34"])
      },
      validateInitialHop: false,
      enforceConnectedRemoteAddressPolicy: false
    ) { result in
      metaOutcome = result
      metaExp.fulfill()
    }

    wait(for: [metaExp], timeout: 5.0)
    if case .rejected = metaOutcome {
      // expected
    } else {
      XCTFail("Expected 302 redirect resolving to 169.254.169.254 to be rejected, got: \(String(describing: metaOutcome))")
    }

    // 3. Real loopback server returning 200 OK is still blocked when connected remoteAddress policy is enabled (DNS rebinding guard)
    let rebindServer = try GbLoopbackHttpServer { _ in
      return "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: 8\r\nConnection: close\r\n\r\nID3AUDIO"
    }
    defer { rebindServer.stop() }

    let rebindExp = expectation(description: "Connected loopback remoteAddress rejected")
    var rebindOutcome: GbMacAudioDownloadResult?
    gbDownloadSafeRemoteMacAudio(
      url: URL(string: "http://127.0.0.1:\(rebindServer.port)/rebound.mp3")!,
      tempDirectory: tempDir,
      validateInitialHop: false,
      enforceConnectedRemoteAddressPolicy: true
    ) { result in
      rebindOutcome = result
      rebindExp.fulfill()
    }

    wait(for: [rebindExp], timeout: 5.0)
    if case .rejected = rebindOutcome {
      // expected
    } else {
      XCTFail("Expected connected loopback remoteAddress to be rejected, got: \(String(describing: rebindOutcome))")
    }
    let leftoverFiles = (try? fm.contentsOfDirectory(atPath: tempDir.path)) ?? []
    XCTAssertTrue(leftoverFiles.isEmpty, "Rejected download must not leave temp files behind: \(leftoverFiles)")
  }

  func testRemoteAudioDownloadAllowsValidPublicDirectAndRedirectAndEnforcesLimits() throws {
    GbProbeMockURLProtocol.reset()
    defer { GbProbeMockURLProtocol.reset() }

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("gb_audio_ok_\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tempDir) }

    let audioPayload = Data("ID3-valid-remote-mp3-payload".utf8)
    GbProbeMockURLProtocol.setHandler { req in
      let path = req.url?.path ?? ""
      if path == "/direct.mp3" {
        return .respond(statusCode: 200, body: audioPayload, delay: 0)
      }
      if path == "/hop1" {
        return .redirect(statusCode: 302, location: URL(string: "https://media.example.com/final.m4a")!)
      }
      if path == "/final.m4a" {
        return .respond(statusCode: 200, body: audioPayload, delay: 0)
      }
      if path == "/loop" {
        return .redirect(statusCode: 302, location: URL(string: "https://cdn.example.com/loop")!)
      }
      if path == "/huge.mp3" {
        return .respond(statusCode: 200, body: Data(repeating: 0x41, count: 256), delay: 0)
      }
      return .respond(statusCode: 404, body: Data(), delay: 0)
    }

    let publicDns: GbMacAudioDnsResolver = { _ in .success(["93.184.216.34"]) }

    // 1. Valid direct public download
    let directExp = expectation(description: "Valid direct public audio download succeeds")
    var directResult: GbMacAudioDownloadResult?
    gbDownloadSafeRemoteMacAudio(
      url: URL(string: "https://cdn.example.com/direct.mp3")!,
      tempDirectory: tempDir,
      protocolClasses: [GbProbeMockURLProtocol.self],
      dnsResolver: publicDns
    ) { res in
      directResult = res
      directExp.fulfill()
    }
    wait(for: [directExp], timeout: 5.0)
    guard case .downloaded(let directFile, _, let directBytes) = directResult else {
      XCTFail("Expected valid direct download to succeed, got: \(String(describing: directResult))")
      return
    }
    XCTAssertEqual(directBytes, audioPayload.count)
    XCTAssertEqual(directFile.pathExtension, "mp3")
    XCTAssertEqual(try Data(contentsOf: directFile), audioPayload)
    var dirSt = stat()
    var fileSt = stat()
    XCTAssertEqual(Darwin.lstat(tempDir.path, &dirSt), 0)
    XCTAssertEqual(dirSt.st_mode & 0o777, 0o700)
    XCTAssertEqual(Darwin.lstat(directFile.path, &fileSt), 0)
    XCTAssertEqual(fileSt.st_mode & 0o777, 0o600)
    try? fm.removeItem(at: directFile)

    // 2. Valid public 302 redirect preserves final extension
    let redirectExp = expectation(description: "Valid public redirect succeeds")
    var redirectResult: GbMacAudioDownloadResult?
    gbDownloadSafeRemoteMacAudio(
      url: URL(string: "https://cdn.example.com/hop1")!,
      tempDirectory: tempDir,
      protocolClasses: [GbProbeMockURLProtocol.self],
      dnsResolver: publicDns
    ) { res in
      redirectResult = res
      redirectExp.fulfill()
    }
    wait(for: [redirectExp], timeout: 5.0)
    guard case .downloaded(let redirectedFile, let finalURL, _) = redirectResult else {
      XCTFail("Expected valid public redirect to succeed, got: \(String(describing: redirectResult))")
      return
    }
    XCTAssertEqual(finalURL.absoluteString, "https://media.example.com/final.m4a")
    XCTAssertEqual(redirectedFile.pathExtension, "m4a")
    try? fm.removeItem(at: redirectedFile)

    // 3. Excessive redirect hops (> maxRedirects) rejected
    let tooManyExp = expectation(description: "Excessive redirect chain rejected")
    var tooManyResult: GbMacAudioDownloadResult?
    gbDownloadSafeRemoteMacAudio(
      url: URL(string: "https://cdn.example.com/loop")!,
      maxRedirects: 2,
      tempDirectory: tempDir,
      protocolClasses: [GbProbeMockURLProtocol.self],
      dnsResolver: publicDns
    ) { res in
      tooManyResult = res
      tooManyExp.fulfill()
    }
    wait(for: [tooManyExp], timeout: 5.0)
    if case .rejected = tooManyResult {
      // expected
    } else {
      XCTFail("Expected excessive redirect chain to be rejected, got: \(String(describing: tooManyResult))")
    }

    // 4. Oversized audio payload rejected and temp file removed
    let hugeExp = expectation(description: "Oversized audio rejected")
    var hugeResult: GbMacAudioDownloadResult?
    gbDownloadSafeRemoteMacAudio(
      url: URL(string: "https://cdn.example.com/huge.mp3")!,
      maxBytes: 64,
      tempDirectory: tempDir,
      protocolClasses: [GbProbeMockURLProtocol.self],
      dnsResolver: publicDns
    ) { res in
      hugeResult = res
      hugeExp.fulfill()
    }
    wait(for: [hugeExp], timeout: 5.0)
    if case .rejected = hugeResult {
      // expected
    } else {
      XCTFail("Expected oversized audio payload to be rejected, got: \(String(describing: hugeResult))")
    }
    let remaining = (try? fm.contentsOfDirectory(atPath: tempDir.path)) ?? []
    XCTAssertTrue(remaining.isEmpty, "Oversized download must clean up temp file immediately")
  }

  func testPlayAudioMacCancelsStaleRemoteDownloadAndDeletesTempFilesOnReplaceAndStop() throws {
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("gb_audio_lifecycle_\(UUID().uuidString)", isDirectory: true)
    try gbEnsureProtectedDirectory(tempDir)
    defer { try? fm.removeItem(at: tempDir) }

    let bridge = GrassBagMacBridge()
    var firstFetchComplete: ((GbMacAudioDownloadResult) -> Void)?
    var startedURLs: [URL] = []
    var firstResult: [String: Any]?
    let firstExp = expectation(description: "First playAudioMac cancelled by stop")

    bridge.playAudioMac(
      args: ["source": "https://cdn.example.com/first.mp3", "volume": 0.5],
      remoteAudioFetcher: { _, _, _, completion in
        firstFetchComplete = completion
      },
      playerStarter: { url, _, _, _ in
        startedURLs.append(url)
      },
      result: { res in
        firstResult = res as? [String: Any]
        firstExp.fulfill()
      }
    )

    bridge.stopAudioMac()
    wait(for: [firstExp], timeout: 5.0)
    XCTAssertEqual(firstResult?["ok"] as? Bool, false)

    // Late completion after stop must delete its downloaded temp file and must not start playback
    let staleTemp = tempDir.appendingPathComponent("stale.mp3")
    try gbWriteProtectedFileAtomic(data: Data("stale-audio".utf8), to: staleTemp)
    firstFetchComplete?(.downloaded(fileURL: staleTemp, finalURL: URL(string: "https://cdn.example.com/first.mp3")!, bytes: 11))

    let drainExp = expectation(description: "Drain main queue after late completion")
    DispatchQueue.main.async { drainExp.fulfill() }
    wait(for: [drainExp], timeout: 5.0)

    XCTAssertTrue(startedURLs.isEmpty, "Cancelled download must never start player")
    XCTAssertFalse(fm.fileExists(atPath: staleTemp.path), "Stale temp audio file must be deleted on late completion")

    // Track A plays -> replaced by Track B -> Track A temp file deleted -> stop deletes Track B temp file
    let trackA = tempDir.appendingPathComponent("trackA.mp3")
    let trackB = tempDir.appendingPathComponent("trackB.mp3")
    try gbWriteProtectedFileAtomic(data: Data("audio-A".utf8), to: trackA)
    try gbWriteProtectedFileAtomic(data: Data("audio-B".utf8), to: trackB)

    let expA = expectation(description: "Track A started")
    var resA: [String: Any]?
    bridge.playAudioMac(
      args: ["source": "https://cdn.example.com/a.mp3"],
      remoteAudioFetcher: { url, _, _, completion in
        completion(.downloaded(fileURL: trackA, finalURL: url, bytes: 7))
      },
      playerStarter: { url, _, _, _ in
        startedURLs.append(url)
      },
      result: { res in
        resA = res as? [String: Any]
        expA.fulfill()
      }
    )
    wait(for: [expA], timeout: 5.0)
    XCTAssertEqual(resA?["ok"] as? Bool, true)
    XCTAssertEqual(resA?["source"] as? String, "https://cdn.example.com/a.mp3")
    XCTAssertTrue(fm.fileExists(atPath: trackA.path))

    let expB = expectation(description: "Track B replaced Track A")
    var resB: [String: Any]?
    bridge.playAudioMac(
      args: ["source": "https://cdn.example.com/b.mp3"],
      remoteAudioFetcher: { url, _, _, completion in
        completion(.downloaded(fileURL: trackB, finalURL: url, bytes: 7))
      },
      playerStarter: { url, _, _, _ in
        startedURLs.append(url)
      },
      result: { res in
        resB = res as? [String: Any]
        expB.fulfill()
      }
    )
    wait(for: [expB], timeout: 5.0)
    XCTAssertEqual(resB?["ok"] as? Bool, true)
    XCTAssertFalse(fm.fileExists(atPath: trackA.path), "Previous remote audio temp file must be deleted when replaced")
    XCTAssertTrue(fm.fileExists(atPath: trackB.path))

    bridge.stopAudioMac()
    XCTAssertFalse(fm.fileExists(atPath: trackB.path), "Active remote audio temp file must be deleted on stop")
  }

  // MARK: - 9. handleIncomingURL Security & Protected json_store Hardening (R52-A1)

  func testIsTrustedMacScriptingImportDeepLinkPositiveAndNegativeCases() {
    let allowedLinks = [
      "scripting://import_scripts?urls=%5B%22https%3A%2F%2Fexample.com%2Fa.scripting%22%5D",
      "SCRIPTING://import_scripts?urls=abc",
      "scripting://run/my_miniapp",
      "scripting://run_single/demo_widget",
      "scripting:///import_scripts?urls=abc",
      "https://scripting.fun/import_scripts?urls=%5B%5D",
      "http://scripting.fun/import_scripts",
      "HTTPS://SCRIPTING.FUN/import_scripts/",
      "https://sub.scripting.fun/import_scripts",
      "https://app.scripting.fun/v1/import_scripts?urls=abc",
      "https://sub.cdn.scripting.fun:443/import_scripts",
    ]
    for raw in allowedLinks {
      guard let url = URL(string: raw) else {
        XCTFail("Expected valid URL literal: \(raw)")
        continue
      }
      XCTAssertTrue(
        gbIsTrustedMacScriptingImportDeepLink(url),
        "Expected trusted scripting deep link to be allowed: \(raw)"
      )
    }

    let rejectedLinks = [
      "https://evil-scripting.fun.attacker.com/import_scripts",
      "https://scripting.fun.evil.com/import_scripts",
      "https://evil-scripting.fun/import_scripts",
      "https://.scripting.fun/import_scripts",
      "https://a..scripting.fun/import_scripts",
      "https://scripting.fun./import_scripts",
      "ftp://scripting.fun/import_scripts",
      "file://scripting.fun/import_scripts",
      "javascript://scripting.fun/import_scripts",
      "javascript:alert(1)",
      "data:text/html,scripting.fun/import_scripts",
      "http://user@scripting.fun/import_scripts",
      "https://user:pass@scripting.fun/import_scripts",
      "https://@scripting.fun/import_scripts",
      "https://scripting.fun@attacker.com/import_scripts",
      "scripting://",
      "scripting:///",
      "scripting://?urls=abc",
      "scripting:import_scripts",
      "scripting://user:pass@import_scripts",
      // Non-import paths & substring spoofing
      "https://scripting.fun/other_path",
      "https://scripting.fun/not_import_scripts",
      "https://scripting.fun/import_scripts_evil",
      "https://scripting.fun/import_scripts.html",
      "https://scripting.fun/other?q=import_scripts",
      "https://scripting.fun/other#import_scripts",
      "https://scripting.fun/import_scripts/../other",
      "https://scripting.fun/import_scripts/%2e%2e/other",
      // Pairing scheme is handled separately
      "grassbag://pair?host=127.0.0.1&port=3081",
      // Percent-encoded control chars
      "https://scripting.fun/import_scripts%00",
      "https://scripting.fun/import_scripts%0D%0A",
      "https://scripting.fun/import_scripts?a=1%7F",
      "scripting://import_scripts?urls=abc%00",
    ]
    for raw in rejectedLinks {
      if let url = URL(string: raw) {
        XCTAssertFalse(
          gbIsTrustedMacScriptingImportDeepLink(url),
          "Expected untrusted/spoofed deep link to be rejected: \(raw)"
        )
      }
    }

    let literalControlUrls = [
      "scripting://import_scripts\r\nevil",
      "https://scripting.fun/import_scripts\n",
      "https://scripting.fun/import_scripts\u{0000}",
      "https://scripting.fun\\@attacker.com/import_scripts",
    ]
    for raw in literalControlUrls {
      if let url = URL(dataRepresentation: Data(raw.utf8), relativeTo: nil) {
        XCTAssertFalse(
          gbIsTrustedMacScriptingImportDeepLink(url),
          "Expected control-char/backslash URL to be rejected: \(raw)"
        )
      }
    }
  }

  func testIsSafeMacIncomingImportFileURLPositiveAndNegativeCases() throws {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("r52_a1_incoming_file_\(UUID().uuidString)", isDirectory: true)
    let externalDir = sandbox.appendingPathComponent("ExternalDownloads", isDirectory: true)
    let appSupportDir = sandbox.appendingPathComponent("ApplicationSupport/dev.grassbag.grassbag", isDirectory: true)
    let jsonStoreDir = appSupportDir.appendingPathComponent("json_store", isDirectory: true)
    let cachesDir = sandbox.appendingPathComponent("Caches", isDirectory: true)
    let privateTmpDir = sandbox.appendingPathComponent("PrivateTmp", isDirectory: true)
    let dshDir = sandbox.appendingPathComponent(".dsh", isDirectory: true)
    let containerDir = sandbox.appendingPathComponent("Containers/dev.grassbag.grassbag", isDirectory: true)

    for dir in [externalDir, jsonStoreDir, cachesDir, privateTmpDir, dshDir, containerDir] {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    defer { try? fm.removeItem(at: sandbox) }

    let extScripting = externalDir.appendingPathComponent("demo.scripting")
    let extZip = externalDir.appendingPathComponent("bundle.zip")
    let extTsx = externalDir.appendingPathComponent("widget.tsx")
    let extDisallowed = externalDir.appendingPathComponent("notes.json")
    let extOversized = externalDir.appendingPathComponent("huge.scripting")
    let extNonScriptTarget = externalDir.appendingPathComponent("id_rsa")
    let extDirNamedScripting = externalDir.appendingPathComponent("folder.scripting", isDirectory: true)
    try fm.createDirectory(at: extDirNamedScripting, withIntermediateDirectories: true)

    let privateAppSupportJs = appSupportDir.appendingPathComponent("vault_leak.js")
    let privateJsonStoreJs = jsonStoreDir.appendingPathComponent("store_leak.js")
    let privateCacheZip = cachesDir.appendingPathComponent("cache_leak.zip")
    let privateTmpTs = privateTmpDir.appendingPathComponent("tmp_leak.ts")
    let privateDshJs = dshDir.appendingPathComponent("dsh_plugin.js")
    let privateContainerScripting = containerDir.appendingPathComponent("inner.scripting")

    for file in [
      extScripting, extZip, extTsx, extDisallowed, extNonScriptTarget,
      privateAppSupportJs, privateJsonStoreJs, privateCacheZip,
      privateTmpTs, privateDshJs, privateContainerScripting,
    ] {
      try Data("console.log('ok');".utf8).write(to: file)
    }
    try Data(repeating: 0x41, count: 64).write(to: extOversized)

    // Symlink attacks & special files
    let symlinkToDsh = externalDir.appendingPathComponent("escape_dsh.js")
    try fm.createSymbolicLink(at: symlinkToDsh, withDestinationURL: privateDshJs)

    let symlinkToJsonStore = externalDir.appendingPathComponent("escape_store.scripting")
    try fm.createSymbolicLink(at: symlinkToJsonStore, withDestinationURL: privateJsonStoreJs)

    let dirSymlinkToPrivate = externalDir.appendingPathComponent("linked_dsh")
    try fm.createSymbolicLink(at: dirSymlinkToPrivate, withDestinationURL: dshDir)
    let fileViaDirSymlink = dirSymlinkToPrivate.appendingPathComponent("dsh_plugin.js")

    let symlinkToNonScript = externalDir.appendingPathComponent("steal_key.js")
    try fm.createSymbolicLink(at: symlinkToNonScript, withDestinationURL: extNonScriptTarget)

    let brokenSymlink = externalDir.appendingPathComponent("broken.scripting")
    try fm.createSymbolicLink(
      at: brokenSymlink,
      withDestinationURL: externalDir.appendingPathComponent("does_not_exist.scripting")
    )

    let fifoFile = externalDir.appendingPathComponent("pipe.js")
    XCTAssertEqual(fifoFile.path.withCString { mkfifo($0, 0o600) }, 0)

    let privateRoots = [appSupportDir, cachesDir, privateTmpDir, dshDir, containerDir]

    // Positive cases
    for allowed in [extScripting, extZip, extTsx] {
      XCTAssertTrue(
        gbIsSafeMacIncomingImportFileURL(allowed, privateRoots: privateRoots),
        "Expected external regular import file to be allowed: \(allowed.lastPathComponent)"
      )
    }

    // Negative cases
    let rejected: [(URL, String)] = [
      (privateAppSupportJs, "file directly in appSupportDir"),
      (privateJsonStoreJs, "file directly in json_store"),
      (privateCacheZip, "file directly in cachesDir"),
      (privateTmpTs, "file directly in privateTmpDir"),
      (privateDshJs, "file directly in ~/.dsh"),
      (privateContainerScripting, "file directly in app container"),
      (symlinkToDsh, "symlink pointing to ~/.dsh file"),
      (symlinkToJsonStore, "symlink pointing to json_store file"),
      (fileViaDirSymlink, "file reached via directory symlink to ~/.dsh"),
      (symlinkToNonScript, "symlink pointing to non-whitelisted extension file"),
      (extDirNamedScripting, "directory with .scripting suffix"),
      (externalDir, "plain directory"),
      (extDisallowed, "disallowed .json extension"),
      (extNonScriptTarget, "file without extension"),
      (brokenSymlink, "broken symlink"),
      (externalDir.appendingPathComponent("missing.scripting"), "non-existent file"),
      (fifoFile, "FIFO special file"),
      (URL(string: "https://scripting.fun/demo.scripting")!, "non-file URL"),
      (URL(string: "file://evil.example/tmp/demo.scripting")!, "remote-host file URL"),
    ]
    for (candidate, label) in rejected {
      XCTAssertFalse(
        gbIsSafeMacIncomingImportFileURL(candidate, privateRoots: privateRoots),
        "Expected \(label) to be rejected"
      )
    }

    // Oversized file rejected by maxBytes
    XCTAssertFalse(
      gbIsSafeMacIncomingImportFileURL(extOversized, privateRoots: privateRoots, maxBytes: 32),
      "Expected file exceeding maxBytes to be rejected"
    )
    XCTAssertTrue(
      gbIsSafeMacIncomingImportFileURL(extOversized, privateRoots: privateRoots, maxBytes: 64),
      "Expected file within maxBytes to be allowed"
    )

    // Default private roots must cover temporaryDirectory (and reject files inside it)
    XCTAssertFalse(
      gbIsSafeMacIncomingImportFileURL(extScripting),
      "Default privateRoots must reject files located under temporaryDirectory"
    )
  }

  func testHandleIncomingURLRestrictsPairingDeeplinkAndDropsUnknownOrFileSchemes() {
    let bridge = GrassBagMacBridge()

    // Pairing helper unit checks
    XCTAssertTrue(gbIsAllowedMacPairingDeepLink(URL(string: "grassbag://pair?host=127.0.0.1&port=3081")!))
    XCTAssertTrue(gbIsAllowedMacPairingDeepLink(URL(string: "GRASSBAG://pair?code=ABC123")!))
    XCTAssertFalse(gbIsAllowedMacPairingDeepLink(URL(string: "grassbag://")!))
    XCTAssertFalse(gbIsAllowedMacPairingDeepLink(URL(string: "grassbag:pair")!))
    XCTAssertFalse(gbIsAllowedMacPairingDeepLink(URL(string: "file:///Users/test/.ssh/id_rsa")!))
    XCTAssertFalse(gbIsAllowedMacPairingDeepLink(URL(string: "unknown://pair?host=127.0.0.1")!))
    XCTAssertFalse(gbIsAllowedMacPairingDeepLink(URL(string: "https://example.com/pair")!))
    XCTAssertFalse(gbIsAllowedMacPairingDeepLink(URL(string: "grassbag://pair?code=1%00")!))
    XCTAssertFalse(gbIsAllowedMacPairingDeepLink(URL(string: "grassbag://pair?code=1%0D%0A")!))

    // Unknown schemes & non-whitelisted file:// must be silently dropped and never enter pendingPairingLink
    let droppedURLs = [
      "file:///Users/test/.ssh/id_rsa",
      "file:///etc/passwd",
      "unknownscheme://open/something",
      "javascript:alert(1)",
      "https://evil-scripting.fun.attacker.com/import_scripts",
      "https://scripting.fun.evil.com/import_scripts",
      "https://scripting.fun/other_path",
      "ftp://scripting.fun/import_scripts",
      "grassbag://pair?code=bad%00",
    ]
    for raw in droppedURLs {
      if let url = URL(string: raw) {
        bridge.handleIncomingURL(url)
      }
    }
    XCTAssertNil(bridge.pendingPairingLink, "Non-grassbag and malformed URLs must never enter pendingPairingLink")
    XCTAssertTrue(bridge.pendingScriptingImports.isEmpty, "Untrusted URLs must never enter pendingScriptingImports")

    // Trusted scripting import URL enters pendingScriptingImports, NOT pendingPairingLink
    let trustedScripting = URL(string: "https://sub.scripting.fun/import_scripts?urls=abc")!
    bridge.handleIncomingURL(trustedScripting)
    XCTAssertNil(bridge.pendingPairingLink)
    XCTAssertEqual(bridge.pendingScriptingImports.count, 1)
    XCTAssertEqual(bridge.pendingScriptingImports.first?["kind"] as? String, "url")
    XCTAssertEqual(bridge.pendingScriptingImports.first?["uri"] as? String, trustedScripting.absoluteString)

    // Legitimate grassbag:// pairing link enters pendingPairingLink
    let validPairing = URL(string: "grassbag://pair?host=127.0.0.1&port=3081")!
    bridge.handleIncomingURL(validPairing)
    XCTAssertEqual(bridge.pendingPairingLink, validPairing.absoluteString)

    // Subsequent unknown scheme / control-char URL must NOT overwrite pendingPairingLink
    bridge.handleIncomingURL(URL(string: "file:///Users/test/.ssh/id_rsa")!)
    if let ctrlPairing = URL(dataRepresentation: Data("grassbag://pair?code=1\r\n".utf8), relativeTo: nil) {
      bridge.handleIncomingURL(ctrlPairing)
    }
    XCTAssertEqual(bridge.pendingPairingLink, validPairing.absoluteString)
  }

  func testProtectedJsonStoreEnforces0700Dir0600FileAndRejectsSymlinks() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("r52_a1_json_store_\(UUID().uuidString)", isDirectory: true)
    let storeDir = root.appendingPathComponent("json_store", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. Missing key returns nil; write creates 0700 dir and 0600 file; read & empty-string round-trip work
    XCTAssertNil(gbReadProtectedJsonStore(name: "missing_key", storeDirectory: storeDir))

    let payload1 = "{\"theme\":\"dark\",\"count\":42}"
    XCTAssertTrue(gbWriteProtectedJsonStore(name: "prefs", data: payload1, storeDirectory: storeDir))
    XCTAssertEqual(gbReadProtectedJsonStore(name: "prefs", storeDirectory: storeDir), payload1)

    var dirSt = stat()
    XCTAssertEqual(Darwin.lstat(storeDir.path, &dirSt), 0)
    XCTAssertEqual(dirSt.st_mode & S_IFMT, S_IFDIR)
    XCTAssertEqual(dirSt.st_mode & 0o777, 0o700, "json_store directory must have strict 0700 permissions")

    let prefsURL = storeDir.appendingPathComponent("prefs.json")
    var fileSt = stat()
    XCTAssertEqual(Darwin.lstat(prefsURL.path, &fileSt), 0)
    XCTAssertEqual(fileSt.st_mode & S_IFMT, S_IFREG)
    XCTAssertEqual(fileSt.st_mode & 0o777, 0o600, "json_store file must have strict 0600 permissions")

    // Loose existing directory (0755) is tightened back to 0700
    XCTAssertEqual(Darwin.chmod(storeDir.path, 0o755), 0)
    XCTAssertTrue(gbWriteProtectedJsonStore(name: "empty_val", data: "", storeDirectory: storeDir))
    XCTAssertEqual(gbReadProtectedJsonStore(name: "empty_val", storeDirectory: storeDir), "")
    XCTAssertEqual(Darwin.lstat(storeDir.path, &dirSt), 0)
    XCTAssertEqual(dirSt.st_mode & 0o777, 0o700, "Loose json_store directory must be tightened to 0700")

    // Path traversal key stays strictly inside storeDir
    XCTAssertTrue(gbWriteProtectedJsonStore(name: "../../outside_escape", data: "{\"ok\":true}", storeDirectory: storeDir))
    XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("outside_escape.json").path))
    XCTAssertEqual(gbReadProtectedJsonStore(name: "../../outside_escape", storeDirectory: storeDir), "{\"ok\":true}")

    // Oversized read rejected by maxBytes
    XCTAssertNil(gbReadProtectedJsonStore(name: "prefs", storeDirectory: storeDir, maxBytes: 8))

    // Normal regular file delete removes file
    XCTAssertTrue(gbDeleteProtectedJsonStore(name: "empty_val", storeDirectory: storeDir))
    XCTAssertNil(gbReadProtectedJsonStore(name: "empty_val", storeDirectory: storeDir))

    // 2. Symlink target outside storeDir: read, write, and delete must all be rejected without touching victim or default.json
    let victimFile = root.appendingPathComponent("victim.txt")
    let victimOriginal = Data("original-victim-secret".utf8)
    try victimOriginal.write(to: victimFile)
    let symlinkOutside = storeDir.appendingPathComponent("sym_out.json")
    try fm.createSymbolicLink(at: symlinkOutside, withDestinationURL: victimFile)

    XCTAssertNil(gbReadProtectedJsonStore(name: "sym_out", storeDirectory: storeDir))
    XCTAssertFalse(gbWriteProtectedJsonStore(name: "sym_out", data: "{\"pwned\":true}", storeDirectory: storeDir))
    XCTAssertFalse(gbDeleteProtectedJsonStore(name: "sym_out", storeDirectory: storeDir))
    XCTAssertEqual(try Data(contentsOf: victimFile), victimOriginal, "External symlink target must not be modified")
    XCTAssertTrue(Darwin.lstat(symlinkOutside.path, &fileSt) == 0 && (fileSt.st_mode & S_IFMT) == S_IFLNK)
    XCTAssertFalse(
      fm.fileExists(atPath: storeDir.appendingPathComponent("default.json").path),
      "Rejected symlink key must not silently fall back to writing default.json"
    )

    // 3. Symlink target inside storeDir: must not follow to modify/read/delete sibling regular file
    let symlinkInside = storeDir.appendingPathComponent("sym_in.json")
    try fm.createSymbolicLink(at: symlinkInside, withDestinationURL: prefsURL)
    XCTAssertNil(gbReadProtectedJsonStore(name: "sym_in", storeDirectory: storeDir))
    XCTAssertFalse(gbWriteProtectedJsonStore(name: "sym_in", data: "{\"clobbered\":true}", storeDirectory: storeDir))
    XCTAssertFalse(gbDeleteProtectedJsonStore(name: "sym_in", storeDirectory: storeDir))
    XCTAssertEqual(
      gbReadProtectedJsonStore(name: "prefs", storeDirectory: storeDir),
      payload1,
      "Internal symlink target must remain unmodified"
    )

    // 4. Directory and FIFO at <key>.json must be rejected on read/write/delete
    let dirKey = storeDir.appendingPathComponent("dir_key.json", isDirectory: true)
    try fm.createDirectory(at: dirKey, withIntermediateDirectories: true)
    XCTAssertNil(gbReadProtectedJsonStore(name: "dir_key", storeDirectory: storeDir))
    XCTAssertFalse(gbWriteProtectedJsonStore(name: "dir_key", data: "{}", storeDirectory: storeDir))
    XCTAssertFalse(gbDeleteProtectedJsonStore(name: "dir_key", storeDirectory: storeDir))
    XCTAssertTrue(fm.fileExists(atPath: dirKey.path), "Directory target must not be deleted")

    let fifoKey = storeDir.appendingPathComponent("fifo_key.json")
    XCTAssertEqual(fifoKey.path.withCString { mkfifo($0, 0o600) }, 0)
    XCTAssertNil(gbReadProtectedJsonStore(name: "fifo_key", storeDirectory: storeDir))
    XCTAssertFalse(gbWriteProtectedJsonStore(name: "fifo_key", data: "{}", storeDirectory: storeDir))
    XCTAssertFalse(gbDeleteProtectedJsonStore(name: "fifo_key", storeDirectory: storeDir))

    // 5. Symlinked storeDirectory itself must fail closed on read/write/delete
    let symlinkStoreDir = root.appendingPathComponent("sym_store_dir", isDirectory: true)
    try fm.createSymbolicLink(at: symlinkStoreDir, withDestinationURL: storeDir)
    XCTAssertNil(gbReadProtectedJsonStore(name: "prefs", storeDirectory: symlinkStoreDir))
    XCTAssertFalse(gbWriteProtectedJsonStore(name: "prefs", data: "{\"bad\":1}", storeDirectory: symlinkStoreDir))
    XCTAssertFalse(gbDeleteProtectedJsonStore(name: "prefs", storeDirectory: symlinkStoreDir))
    XCTAssertEqual(gbReadProtectedJsonStore(name: "prefs", storeDirectory: storeDir), payload1)
  }

  // MARK: - 10. PDF MediaBox Sanitization, Payload Bounds & Symlink-Safe Temp Cleanup (R53-A5)

  func testSanitizeMacPdfPageBoxAndSafeDimensionsHandlesNormalAndMalformedBoxes() {
    // 1. Normal A4 / custom origin boxes are preserved accurately
    let a4 = CGRect(x: 10, y: 20, width: 595.28, height: 841.89)
    XCTAssertEqual(gbSanitizeMacPdfPageBox(a4), a4)
    let a4Dims = gbSafeMacPdfPageDimensions(a4)
    XCTAssertEqual(a4Dims.width, 595)
    XCTAssertEqual(a4Dims.height, 842)

    // Exact upper boundary is preserved
    let boundaryBox = CGRect(
      x: -gbMacPdfMaxBoxPoints,
      y: gbMacPdfMaxBoxPoints,
      width: gbMacPdfMaxBoxPoints,
      height: gbMacPdfMaxBoxPoints
    )
    XCTAssertEqual(gbSanitizeMacPdfPageBox(boundaryBox), boundaryBox)
    let boundaryDims = gbSafeMacPdfPageDimensions(boundaryBox)
    XCTAssertEqual(boundaryDims.width, Int(gbMacPdfMaxBoxPoints))
    XCTAssertEqual(boundaryDims.height, Int(gbMacPdfMaxBoxPoints))

    // 2. Null, infinite, zero, negative, NaN/Inf, and overflowing finite boxes fall back safely
    let malformedBoxes: [CGRect] = [
      .null,
      .infinite,
      .zero,
      CGRect(x: 0, y: 0, width: 0, height: 500),
      CGRect(x: 0, y: 0, width: 500, height: 0),
      CGRect(x: 0, y: 0, width: -100, height: 200),
      CGRect(x: 0, y: 0, width: 200, height: -0.5),
      CGRect(x: 0, y: 0, width: -50, height: -50),
      CGRect(x: 0, y: 0, width: CGFloat.nan, height: 792),
      CGRect(x: 0, y: 0, width: 612, height: CGFloat.nan),
      CGRect(x: CGFloat.nan, y: 0, width: 612, height: 792),
      CGRect(x: 0, y: CGFloat.infinity, width: 612, height: 792),
      CGRect(x: 0, y: -CGFloat.infinity, width: 612, height: 792),
      CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 792),
      CGRect(x: 0, y: 0, width: 612, height: -CGFloat.infinity),
      CGRect(x: 0, y: 0, width: CGFloat(1e20), height: CGFloat(1e20)),
      CGRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
      CGRect(x: 0, y: 0, width: gbMacPdfMaxBoxPoints + 1, height: 792),
      CGRect(x: 0, y: 0, width: 612, height: gbMacPdfMaxBoxPoints + 0.1),
      CGRect(x: CGFloat(1e20), y: 0, width: 612, height: 792),
      CGRect(x: 0, y: -CGFloat.greatestFiniteMagnitude, width: 612, height: 792),
    ]
    for rect in malformedBoxes {
      let sanitized = gbSanitizeMacPdfPageBox(rect)
      XCTAssertEqual(sanitized, gbMacPdfFallbackPageBox, "Expected fallback box for \(rect)")
      let dims = gbSafeMacPdfPageDimensions(rect)
      XCTAssertEqual(dims.width, 612)
      XCTAssertEqual(dims.height, 792)
    }

    // 3. Sub-pixel tiny positive boxes are clamped to >= 1.0 to avoid divide-by-zero / huge scale factors
    let tinyBoth = CGRect(x: 4, y: 8, width: 0.0001, height: 0.25)
    let sanitizedTinyBoth = gbSanitizeMacPdfPageBox(tinyBoth)
    XCTAssertEqual(sanitizedTinyBoth.origin.x, 4)
    XCTAssertEqual(sanitizedTinyBoth.origin.y, 8)
    XCTAssertEqual(sanitizedTinyBoth.width, 1.0)
    XCTAssertEqual(sanitizedTinyBoth.height, 1.0)
    let tinyBothDims = gbSafeMacPdfPageDimensions(tinyBoth)
    XCTAssertEqual(tinyBothDims.width, 1)
    XCTAssertEqual(tinyBothDims.height, 1)

    let tinyOneSide = CGRect(x: 0, y: 0, width: CGFloat.leastNonzeroMagnitude, height: 500)
    let sanitizedTinyOne = gbSanitizeMacPdfPageBox(tinyOneSide)
    XCTAssertEqual(sanitizedTinyOne.width, 1.0)
    XCTAssertEqual(sanitizedTinyOne.height, 500)
    let tinyOneDims = gbSafeMacPdfPageDimensions(tinyOneSide)
    XCTAssertEqual(tinyOneDims.width, 1)
    XCTAssertEqual(tinyOneDims.height, 500)

    // 4. Render target size clamping handles extreme aspect ratios, huge requestedWidthPx, and malformed boxes
    let renderBoxes: [CGRect] = [
      .null,
      CGRect(x: 0, y: 0, width: CGFloat(1e20), height: CGFloat(1e20)),
      CGRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 100),
      CGRect(x: 0, y: 0, width: 0.0001, height: 100_000),
      CGRect(x: 0, y: 0, width: 100_000, height: 0.0001),
      CGRect(x: 0, y: 0, width: 1, height: 100_000),
      CGRect(x: 0, y: 0, width: 100_000, height: 1),
    ]
    let requestedWidths = [-100, 0, 120, 1200, 50_000, Int.max]
    for box in renderBoxes {
      for reqW in requestedWidths {
        let size = GrassBagMacBridge.computeClampedPdfRenderSize(pageBounds: box, requestedWidthPx: reqW)
        XCTAssertGreaterThanOrEqual(size.width, 1)
        XCTAssertGreaterThanOrEqual(size.height, 1)
        XCTAssertLessThanOrEqual(size.width, 4096)
        XCTAssertLessThanOrEqual(size.height, 4096)
        XCTAssertLessThanOrEqual(Int64(size.width) * Int64(size.height), 16_000_000)
      }
    }
  }

  func testOpenPdfAsyncEnforcesSizeLimitPageCapAndExtremeMediaBoxSafety() {
    let bridge = GrassBagMacBridge()

    // 1. Empty PDF rejected immediately
    var emptyRes: [String: Any]?
    bridge.openPdfAsync(Data()) { res in
      emptyRes = res as? [String: Any]
    }
    XCTAssertEqual(emptyRes?["ok"] as? Bool, false)

    // 2. Oversized PDF (> 50 MiB) rejected before parsing
    var oversizedRes: [String: Any]?
    let oversizedPdf = Data(count: gbMacBridgeMaxPdfBytes + 1)
    bridge.openPdfAsync(oversizedPdf) { res in
      oversizedRes = res as? [String: Any]
    }
    XCTAssertEqual(oversizedRes?["ok"] as? Bool, false)
    XCTAssertTrue((oversizedRes?["error"] as? String)?.contains("50") == true)

    // 3. Synthetic PDF with > 200 pages caps reported pages array to gbMacPdfMaxReportedPages (200)
    let multiPageData = NSMutableData()
    var mediaBox = CGRect(x: 0, y: 0, width: 200, height: 300)
    if let consumer = CGDataConsumer(data: multiPageData as CFMutableData),
       let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) {
      for _ in 0..<(gbMacPdfMaxReportedPages + 5) {
        ctx.beginPDFPage(nil)
        ctx.endPDFPage()
      }
      ctx.closePDF()
    }
    XCTAssertGreaterThan(multiPageData.length, 0)

    let openExp = expectation(description: "openPdfAsync completes for 205-page PDF")
    var openPayload: [String: Any]?
    bridge.openPdfAsync(multiPageData as Data) { res in
      openPayload = res as? [String: Any]
      openExp.fulfill()
    }
    wait(for: [openExp], timeout: 10.0)
    XCTAssertEqual(openPayload?["ok"] as? Bool, true)
    XCTAssertEqual(openPayload?["pageCount"] as? Int, gbMacPdfMaxReportedPages + 5)
    let reportedPages = openPayload?["pages"] as? [[String: Int]]
    XCTAssertEqual(reportedPages?.count, gbMacPdfMaxReportedPages)
    XCTAssertEqual(reportedPages?.first?["width"], 200)
    XCTAssertEqual(reportedPages?.first?["height"], 300)

    // 4. Extreme MediaBox PDF must never SIGILL on openPdfAsync or renderPdfPageAsync
    let extremePdfString = """
    %PDF-1.4
    1 0 obj
    << /Type /Catalog /Pages 2 0 R >>
    endobj
    2 0 obj
    << /Type /Pages /Kids [3 0 R] /Count 1 >>
    endobj
    3 0 obj
    << /Type /Page /Parent 2 0 R /MediaBox [0 0 100000000000000000000 100000000000000000000] >>
    endobj
    xref
    0 4
    0000000000 65535 f 
    0000000009 00000 n 
    0000000058 00000 n 
    0000000115 00000 n 
    trailer
    << /Size 4 /Root 1 0 R >>
    startxref
    231
    %%EOF
    """
    let extremeOpenExp = expectation(description: "openPdfAsync handles extreme MediaBox safely")
    var extremePayload: [String: Any]?
    bridge.openPdfAsync(Data(extremePdfString.utf8)) { res in
      extremePayload = res as? [String: Any]
      extremeOpenExp.fulfill()
    }
    wait(for: [extremeOpenExp], timeout: 5.0)
    if extremePayload?["ok"] as? Bool == true, let docId = extremePayload?["docId"] as? String {
      let pages = extremePayload?["pages"] as? [[String: Int]]
      XCTAssertEqual(pages?.count, 1)
      if let first = pages?.first {
        XCTAssertGreaterThanOrEqual(first["width"] ?? 0, 1)
        XCTAssertLessThanOrEqual(first["width"] ?? Int.max, Int(gbMacPdfMaxBoxPoints))
        XCTAssertGreaterThanOrEqual(first["height"] ?? 0, 1)
        XCTAssertLessThanOrEqual(first["height"] ?? Int.max, Int(gbMacPdfMaxBoxPoints))
      }
      let renderExp = expectation(description: "renderPdfPageAsync handles extreme MediaBox safely")
      bridge.renderPdfPageAsync(args: ["docId": docId, "pageIndex": 0, "widthPx": 800]) { _ in
        renderExp.fulfill()
      }
      wait(for: [renderExp], timeout: 5.0)
    }
  }

  func testMacBridgePayloadSizeValidationAndMethodBounds() {
    // 1. Direct helper checks: 0, negative, within bounds, exact limit, over limit, invalid maxBytes
    XCTAssertFalse(gbIsAllowedMacBridgePayloadSize(0, maxBytes: 1024))
    XCTAssertTrue(gbIsAllowedMacBridgePayloadSize(0, maxBytes: 1024, allowEmpty: true))
    XCTAssertFalse(gbIsAllowedMacBridgePayloadSize(-1, maxBytes: 1024))
    XCTAssertFalse(gbIsAllowedMacBridgePayloadSize(-1, maxBytes: 1024, allowEmpty: true))
    XCTAssertFalse(gbIsAllowedMacBridgePayloadSize(10, maxBytes: 0))
    XCTAssertFalse(gbIsAllowedMacBridgePayloadSize(10, maxBytes: -10))

    let limits = [
      gbMacBridgeMaxShareFileBytes,
      gbMacBridgeMaxSaveImageBytes,
      gbMacBridgeMaxQrDecodeBytes,
      gbMacBridgeMaxPdfBytes,
    ]
    XCTAssertEqual(gbMacBridgeMaxShareFileBytes, 50 * 1024 * 1024)
    XCTAssertEqual(gbMacBridgeMaxSaveImageBytes, 50 * 1024 * 1024)
    XCTAssertEqual(gbMacBridgeMaxQrDecodeBytes, 20 * 1024 * 1024)
    XCTAssertEqual(gbMacBridgeMaxPdfBytes, 50 * 1024 * 1024)

    for limit in limits {
      XCTAssertTrue(gbIsAllowedMacBridgePayloadSize(1, maxBytes: limit))
      XCTAssertTrue(gbIsAllowedMacBridgePayloadSize(limit - 1, maxBytes: limit))
      XCTAssertTrue(gbIsAllowedMacBridgePayloadSize(limit, maxBytes: limit))
      XCTAssertFalse(gbIsAllowedMacBridgePayloadSize(limit + 1, maxBytes: limit))
    }

    // 2. Bridge methods reject oversized/empty payloads cleanly before touching NSSavePanel or Vision
    let bridge = GrassBagMacBridge()

    let oversizedShareBytes = FlutterStandardTypedData(bytes: Data(count: gbMacBridgeMaxShareFileBytes + 1))
    var shareBytesOk: Bool?
    bridge.saveOrShareFileMac(
      args: ["bytes": oversizedShareBytes, "filename": "huge.bin"],
      forceSavePanel: true
    ) { res in
      shareBytesOk = res as? Bool
    }
    XCTAssertEqual(shareBytesOk, false)

    let oversizedShareText = String(repeating: "a", count: gbMacBridgeMaxShareFileBytes + 1)
    var shareTextOk: Bool?
    bridge.saveOrShareFileMac(
      args: ["text": oversizedShareText, "filename": "huge.txt"],
      forceSavePanel: false
    ) { res in
      shareTextOk = res as? Bool
    }
    XCTAssertEqual(shareTextOk, false)

    var emptyImageRes: [String: Any]?
    bridge.saveImageMac(args: ["bytes": FlutterStandardTypedData(bytes: Data())]) { res in
      emptyImageRes = res as? [String: Any]
    }
    XCTAssertEqual(emptyImageRes?["ok"] as? Bool, false)

    let oversizedImageBytes = FlutterStandardTypedData(bytes: Data(count: gbMacBridgeMaxSaveImageBytes + 1))
    var oversizedImageRes: [String: Any]?
    bridge.saveImageMac(args: ["bytes": oversizedImageBytes, "filename": "huge.png"]) { res in
      oversizedImageRes = res as? [String: Any]
    }
    XCTAssertEqual(oversizedImageRes?["ok"] as? Bool, false)
    XCTAssertTrue((oversizedImageRes?["error"] as? String)?.contains("50") == true)

    var emptyQrRes: Any? = "sentinel"
    bridge.decodeQrFromBytes(Data()) { res in
      emptyQrRes = res
    }
    XCTAssertNil(emptyQrRes)

    var oversizedQrRes: Any? = "sentinel"
    bridge.decodeQrFromBytes(Data(count: gbMacBridgeMaxQrDecodeBytes + 1)) { res in
      oversizedQrRes = res
    }
    XCTAssertNil(oversizedQrRes)
  }

  func testClearTempFilesRefusesSymlinkDirectoriesAndDoesNotTraverseExternalLinks() throws {
    let fm = FileManager.default
    let sandbox = fm.temporaryDirectory.appendingPathComponent("r53_a5_clear_tmp_\(UUID().uuidString)", isDirectory: true)
    let victimDir = sandbox.appendingPathComponent("victim_outside", isDirectory: true)
    let victimFile = victimDir.appendingPathComponent("keep_me.txt")
    try fm.createDirectory(at: victimDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sandbox) }

    let victimPayload = Data("do-not-delete".utf8)
    try victimPayload.write(to: victimFile)

    let bridge = GrassBagMacBridge()

    // 1. Root directories replaced by symlinks pointing to victimDir must never delete victimDir contents
    let symlinkEphemeral = sandbox.appendingPathComponent("grassbag_ephemeral", isDirectory: true)
    let symlinkAudio = sandbox.appendingPathComponent("grassbag_audio_cache", isDirectory: true)
    try fm.createSymbolicLink(at: symlinkEphemeral, withDestinationURL: victimDir)
    try fm.createSymbolicLink(at: symlinkAudio, withDestinationURL: victimDir)

    bridge.clearTempFiles(ephemeralDirectory: symlinkEphemeral, audioTempDirectory: symlinkAudio)

    XCTAssertTrue(fm.fileExists(atPath: victimDir.path), "Victim directory must remain intact")
    XCTAssertEqual(try Data(contentsOf: victimFile), victimPayload, "Victim file must remain untouched")
    var linkSt = stat()
    XCTAssertNotEqual(Darwin.lstat(symlinkEphemeral.path, &linkSt), 0, "Root ephemeral symlink itself should be unlinked")
    XCTAssertNotEqual(Darwin.lstat(symlinkAudio.path, &linkSt), 0, "Root audio symlink itself should be unlinked")

    // 2. Real temp directories containing regular files, nested subdirs, and child symlinks to victimDir/victimFile
    let realEphemeral = sandbox.appendingPathComponent("real_ephemeral", isDirectory: true)
    let realEphemeralSub = realEphemeral.appendingPathComponent("nested", isDirectory: true)
    let realAudio = sandbox.appendingPathComponent("real_audio_cache", isDirectory: true)
    let realAudioSub = realAudio.appendingPathComponent("sub", isDirectory: true)
    try fm.createDirectory(at: realEphemeralSub, withIntermediateDirectories: true)
    try fm.createDirectory(at: realAudioSub, withIntermediateDirectories: true)

    let ephemeralRegular = realEphemeralSub.appendingPathComponent("share.bin")
    try Data("tmp".utf8).write(to: ephemeralRegular)
    let ephemeralDirLink = realEphemeral.appendingPathComponent("escape_dir")
    try fm.createSymbolicLink(at: ephemeralDirLink, withDestinationURL: victimDir)
    let ephemeralFileLink = realEphemeralSub.appendingPathComponent("escape_file")
    try fm.createSymbolicLink(at: ephemeralFileLink, withDestinationURL: victimFile)

    let staleAudio = realAudio.appendingPathComponent("stale.mp3")
    let activeAudio = realAudio.appendingPathComponent("active.mp3")
    let nestedAudio = realAudioSub.appendingPathComponent("nested.mp3")
    try Data("stale".utf8).write(to: staleAudio)
    try Data("active".utf8).write(to: activeAudio)
    try Data("nested".utf8).write(to: nestedAudio)
    let audioDirLink = realAudio.appendingPathComponent("escape_dir")
    let audioFileLink = realAudioSub.appendingPathComponent("escape_file")
    let audioDanglingLink = realAudio.appendingPathComponent("dangling")
    try fm.createSymbolicLink(at: audioDirLink, withDestinationURL: victimDir)
    try fm.createSymbolicLink(at: audioFileLink, withDestinationURL: victimFile)
    try fm.createSymbolicLink(
      at: audioDanglingLink,
      withDestinationURL: victimDir.appendingPathComponent("does_not_exist.txt")
    )

    _ = gbCleanupMacTempDirectorySafely(
      directoryURL: realEphemeral,
      removeDirectoryItself: true,
      activeFileURL: nil
    )
    _ = gbCleanupMacTempDirectorySafely(
      directoryURL: realAudio,
      removeDirectoryItself: false,
      activeFileURL: activeAudio
    )

    // External victim directory & file remain 100% untouched
    XCTAssertTrue(fm.fileExists(atPath: victimDir.path))
    XCTAssertEqual(try Data(contentsOf: victimFile), victimPayload)

    // Ephemeral directory was cleaned and removed itself
    XCTAssertFalse(fm.fileExists(atPath: realEphemeral.path))

    // Audio cache directory kept active file and removed stale files, nested subdir, and symlinks safely
    XCTAssertTrue(fm.fileExists(atPath: realAudio.path))
    XCTAssertTrue(fm.fileExists(atPath: activeAudio.path))
    XCTAssertFalse(fm.fileExists(atPath: staleAudio.path))
    XCTAssertFalse(fm.fileExists(atPath: realAudioSub.path))
    XCTAssertNotEqual(Darwin.lstat(audioDirLink.path, &linkSt), 0)
    XCTAssertNotEqual(Darwin.lstat(audioDanglingLink.path, &linkSt), 0)
  }

  // MARK: - 11. Atomic Keychain Upsert, Fallback Cleanup & Ancestor Symlink Hardening (R56-A2)

  func testKeychainAtomicUpsertPreservesCredentialOnErrorRetriesDuplicateAndCleansFallback() throws {
    let service = "dev.grassbag.mac.test.vault"

    // 1. Existing key updates in-place via updateItem without add or delete
    do {
      var store: [String: Data] = ["host_token": Data("v1-secret".utf8)]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "host_token",
        data: Data("v2-secret".utf8),
        useDataProtectionKeychain: true,
        updateItem: { query, attrs in
          ops.append("update")
          let q = query as NSDictionary
          let a = attrs as NSDictionary
          XCTAssertEqual(q[kSecClass] as? String, kSecClassGenericPassword as String)
          XCTAssertEqual(q[kSecAttrService] as? String, service)
          XCTAssertEqual(q[kSecAttrAccount] as? String, "host_token")
          XCTAssertEqual(q[kSecUseDataProtectionKeychain] as? Bool, true)
          XCTAssertNil(a[kSecClass])
          XCTAssertNotNil(a[kSecAttrAccessible])
          guard let key = q[kSecAttrAccount] as? String, store[key] != nil,
                let newData = a[kSecValueData] as? Data else {
            return errSecItemNotFound
          }
          store[key] = newData
          return errSecSuccess
        },
        addItem: { _ in
          ops.append("add")
          return errSecSuccess
        }
      )
      XCTAssertEqual(status, errSecSuccess)
      XCTAssertEqual(ops, ["update"])
      XCTAssertEqual(store["host_token"], Data("v2-secret".utf8))
    }

    // 2. Update failure (errSecInteractionNotAllowed) preserves old value without calling add
    do {
      let store: [String: Data] = ["host_token": Data("keep-old-secret".utf8)]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "host_token",
        data: Data("new-secret".utf8),
        useDataProtectionKeychain: true,
        updateItem: { _, _ in
          ops.append("update")
          return errSecInteractionNotAllowed
        },
        addItem: { _ in
          ops.append("add")
          return errSecSuccess
        }
      )
      XCTAssertEqual(status, errSecInteractionNotAllowed)
      XCTAssertEqual(ops, ["update"])
      XCTAssertEqual(store["host_token"], Data("keep-old-secret".utf8))
    }

    // 3. Missing key falls through to addItem
    do {
      var store: [String: Data] = [:]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "new_key",
        data: Data("created-secret".utf8),
        useDataProtectionKeychain: true,
        updateItem: { _, _ in
          ops.append("update")
          return errSecItemNotFound
        },
        addItem: { attrs in
          ops.append("add")
          let a = attrs as NSDictionary
          XCTAssertEqual(a[kSecUseDataProtectionKeychain] as? Bool, true)
          guard let key = a[kSecAttrAccount] as? String,
                let data = a[kSecValueData] as? Data else {
            return errSecParam
          }
          store[key] = data
          return errSecSuccess
        }
      )
      XCTAssertEqual(status, errSecSuccess)
      XCTAssertEqual(ops, ["update", "add"])
      XCTAssertEqual(store["new_key"], Data("created-secret".utf8))
    }

    // 4. Concurrent add collision (errSecDuplicateItem) retries update and succeeds
    do {
      var store: [String: Data] = [:]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "race_key",
        data: Data("final-secret".utf8),
        useDataProtectionKeychain: true,
        updateItem: { query, attrs in
          ops.append("update")
          let q = query as NSDictionary
          guard let key = q[kSecAttrAccount] as? String, store[key] != nil,
                let data = (attrs as NSDictionary)[kSecValueData] as? Data else {
            return errSecItemNotFound
          }
          store[key] = data
          return errSecSuccess
        },
        addItem: { attrs in
          ops.append("add")
          if let key = (attrs as NSDictionary)[kSecAttrAccount] as? String {
            store[key] = Data("peer-inserted".utf8)
          }
          return errSecDuplicateItem
        }
      )
      XCTAssertEqual(status, errSecSuccess)
      XCTAssertEqual(ops, ["update", "add", "update"])
      XCTAssertEqual(store["race_key"], Data("final-secret".utf8))
    }

    // 5. Keychain success clears stale fallbackVaultStore entry while retaining unrelated fallback keys
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("r56_a2_mac_vault_\(UUID().uuidString)", isDirectory: true)
    let vaultDir = root.appendingPathComponent("vault", isDirectory: true)
    defer { try? fm.removeItem(at: root) }

    let fallback = GbFallbackVaultStore { vaultDir }
    XCTAssertTrue(fallback.put(key: "stale_key", value: "stale-ciphertext"))
    XCTAssertTrue(fallback.put(key: "keep_key", value: "keep-value"))

    var keychainStore: [String: Data] = [:]
    let putOk = gbMacVaultPutWithFallback(
      service: service,
      key: "stale_key",
      value: "keychain-value",
      data: Data("keychain-value".utf8),
      fallbackStore: fallback,
      updateItem: { query, attrs in
        let q = query as NSDictionary
        guard let key = q[kSecAttrAccount] as? String, keychainStore[key] != nil,
              let data = (attrs as NSDictionary)[kSecValueData] as? Data else {
          return errSecItemNotFound
        }
        keychainStore[key] = data
        return errSecSuccess
      },
      addItem: { attrs in
        let a = attrs as NSDictionary
        guard let key = a[kSecAttrAccount] as? String,
              let data = a[kSecValueData] as? Data else {
          return errSecParam
        }
        keychainStore[key] = data
        return errSecSuccess
      }
    )
    XCTAssertTrue(putOk)
    XCTAssertEqual(keychainStore["stale_key"], Data("keychain-value".utf8))
    XCTAssertNil(fallback.get(key: "stale_key"), "Stale fallback entry must be deleted after Keychain upsert succeeds")
    XCTAssertEqual(fallback.get(key: "keep_key"), "keep-value")
  }

  func testEnsureProtectedDirectoryAndAtomicWriteBlockAncestorSymlinksAndSupportVarFolders() throws {
    XCTAssertEqual(gbNormalizeProtectedPath("/var/folders/x/y/T/app"), "/private/var/folders/x/y/T/app")
    XCTAssertEqual(gbNormalizeProtectedPath("/tmp/app/sub/"), "/private/tmp/app/sub")
    XCTAssertEqual(gbNormalizeProtectedPath("/etc/app"), "/private/etc/app")
    XCTAssertEqual(gbNormalizeProtectedPath("/var_other/app"), "/var_other/app")
    XCTAssertNil(gbNormalizeProtectedPath("/var/folders/x/../escape"))
    XCTAssertNil(gbNormalizeProtectedPath("relative/dir"))

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("r56_a2_mac_sym_\(UUID().uuidString)", isDirectory: true)
    let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
    let outsideSub = outsideDir.appendingPathComponent("existing", isDirectory: true)
    try fm.createDirectory(at: outsideSub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // Intermediate symlink ancestor (missing leaf & existing leaf)
    let midSymlink = root.appendingPathComponent("mid_sym", isDirectory: true)
    try fm.createSymbolicLink(at: midSymlink, withDestinationURL: outsideDir)

    XCTAssertThrowsError(try gbEnsureProtectedDirectory(midSymlink.appendingPathComponent("child/leaf", isDirectory: true))) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertFalse(fm.fileExists(atPath: outsideDir.appendingPathComponent("child").path))

    XCTAssertThrowsError(try gbEnsureProtectedDirectory(midSymlink.appendingPathComponent("existing", isDirectory: true))) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertThrowsError(
      try gbWriteProtectedFileAtomic(
        data: Data("evil".utf8),
        to: midSymlink.appendingPathComponent("existing/escape.json")
      )
    ) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertFalse(fm.fileExists(atPath: outsideSub.appendingPathComponent("escape.json").path))

    // Dangling intermediate symlink
    let danglingTarget = root.appendingPathComponent("dangling_target", isDirectory: true)
    let danglingMid = root.appendingPathComponent("dangling_mid", isDirectory: true)
    try fm.createSymbolicLink(at: danglingMid, withDestinationURL: danglingTarget)

    XCTAssertThrowsError(try gbEnsureProtectedDirectory(danglingMid.appendingPathComponent("sub/leaf", isDirectory: true))) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertThrowsError(
      try gbWriteProtectedFileAtomic(data: Data("evil".utf8), to: danglingMid.appendingPathComponent("sub/f.json"))
    ) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertFalse(fm.fileExists(atPath: danglingTarget.path))

    // Leaf symlink & plain file (leaf and intermediate)
    let leafSymlink = root.appendingPathComponent("leaf_sym", isDirectory: true)
    try fm.createSymbolicLink(at: leafSymlink, withDestinationURL: outsideDir)
    XCTAssertThrowsError(try gbEnsureProtectedDirectory(leafSymlink)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }

    let plainFile = root.appendingPathComponent("not_a_dir.txt")
    try Data("x".utf8).write(to: plainFile)
    XCTAssertThrowsError(try gbEnsureProtectedDirectory(plainFile)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .parentDirectoryInvalid)
    }
    XCTAssertThrowsError(try gbEnsureProtectedDirectory(plainFile.appendingPathComponent("child", isDirectory: true))) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .parentDirectoryInvalid)
    }

    // Legitimate nested directory under /var/folders/... succeeds with 0700 & atomic write 0600
    let varBasePath = root.path.hasPrefix("/private/var/")
      ? String(root.path.dropFirst("/private".count))
      : root.path
    let nestedDir = URL(fileURLWithPath: varBasePath).appendingPathComponent("a/b/c", isDirectory: true)
    try gbEnsureProtectedDirectory(nestedDir)

    var st = stat()
    XCTAssertEqual(Darwin.lstat(nestedDir.path, &st), 0)
    XCTAssertEqual(st.st_mode & S_IFMT, S_IFDIR)
    XCTAssertEqual(st.st_mode & 0o777, 0o700)

    XCTAssertEqual(Darwin.chmod(nestedDir.path, 0o755), 0)
    try gbEnsureProtectedDirectory(nestedDir)
    XCTAssertEqual(Darwin.lstat(nestedDir.path, &st), 0)
    XCTAssertEqual(st.st_mode & 0o777, 0o700)

    let targetFile = nestedDir.appendingPathComponent("vault.json")
    let payload = Data("{\"secure\":true}".utf8)
    try gbWriteProtectedFileAtomic(data: payload, to: targetFile)
    XCTAssertEqual(Darwin.lstat(targetFile.path, &st), 0)
    XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG)
    XCTAssertEqual(st.st_mode & 0o777, 0o600)
    XCTAssertEqual(try gbReadProtectedFile(at: targetFile), payload)
  }
}

private enum GbProbeMockAction {
  case respond(statusCode: Int, body: Data, delay: TimeInterval)
  case redirect(statusCode: Int, location: URL)
  case slow(delay: TimeInterval, statusCode: Int, body: Data, onCancel: () -> Void, onLateAttempt: () -> Void)
}

private final class GbProbeMockURLProtocol: URLProtocol {
  private static let lock = NSLock()
  private static var handler: ((URLRequest) -> GbProbeMockAction)?
  private static var requests: [URLRequest] = []

  private let stopLock = NSLock()
  private var stopped = false
  private var cancelCallback: (() -> Void)?

  static func reset() {
    lock.lock()
    handler = nil
    requests.removeAll()
    lock.unlock()
  }

  static func setHandler(_ block: @escaping (URLRequest) -> GbProbeMockAction) {
    lock.lock()
    handler = block
    lock.unlock()
  }

  static func recordedRequests() -> [URLRequest] {
    lock.lock()
    defer { lock.unlock() }
    return requests
  }

  override class func canInit(with request: URLRequest) -> Bool {
    return true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    return request
  }

  override func startLoading() {
    let currentHandler: ((URLRequest) -> GbProbeMockAction)?
    Self.lock.lock()
    Self.requests.append(request)
    currentHandler = Self.handler
    Self.lock.unlock()

    guard let url = request.url, let action = currentHandler?(request) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }

    switch action {
    case .respond(let statusCode, let body, let delay):
      let send = { [weak self] in
        guard let self = self else { return }
        self.stopLock.lock()
        let isStopped = self.stopped
        self.stopLock.unlock()
        guard !isStopped else { return }
        if let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil) {
          self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
          self.client?.urlProtocol(self, didLoad: body)
          self.client?.urlProtocolDidFinishLoading(self)
        }
      }
      if delay > 0 {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: send)
      } else {
        send()
      }

    case .redirect(let statusCode, let location):
      let headers = ["Location": location.absoluteString]
      guard let redirectResp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers) else {
        client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
        return
      }
      var nextReq = URLRequest(url: location)
      nextReq.httpMethod = request.httpMethod
      nextReq.allHTTPHeaderFields = request.allHTTPHeaderFields
      client?.urlProtocol(self, wasRedirectedTo: nextReq, redirectResponse: redirectResp)
      stopLock.lock()
      let isStopped = stopped
      stopLock.unlock()
      if !isStopped {
        client?.urlProtocol(self, didReceive: redirectResp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
      }

    case .slow(let delay, let statusCode, let body, let onCancel, let onLateAttempt):
      stopLock.lock()
      cancelCallback = onCancel
      stopLock.unlock()
      DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self] in
        defer { onLateAttempt() }
        guard let self = self else { return }
        self.stopLock.lock()
        let isStopped = self.stopped
        self.stopLock.unlock()
        guard !isStopped else { return }
        if let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil) {
          self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
          self.client?.urlProtocol(self, didLoad: body)
          self.client?.urlProtocolDidFinishLoading(self)
        }
      }
    }
  }

  override func stopLoading() {
    stopLock.lock()
    stopped = true
    let cb = cancelCallback
    cancelCallback = nil
    stopLock.unlock()
    cb?()
  }
}

private final class GbLoopbackHttpServer {
  enum ServerError: Error { case socketFailed, bindFailed, listenFailed, getsocknameFailed }

  let port: UInt16
  private let listenFd: Int32
  private let lock = NSLock()
  private var stopped = false
  private var requests: [String] = []
  private let queue = DispatchQueue(label: "dev.grassbag.test.loopback.http", qos: .userInitiated)

  init(responder: @escaping (String) -> String) throws {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ServerError.socketFailed }
    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindRes = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindRes == 0 else {
      Darwin.close(fd)
      throw ServerError.bindFailed
    }
    guard Darwin.listen(fd, 16) == 0 else {
      Darwin.close(fd)
      throw ServerError.listenFailed
    }

    var boundAddr = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.getsockname(fd, sa, &boundLen)
      }
    }
    guard nameRes == 0 else {
      Darwin.close(fd)
      throw ServerError.getsocknameFailed
    }

    self.listenFd = fd
    self.port = UInt16(bigEndian: boundAddr.sin_port)

    queue.async { [weak self] in
      while let self = self {
        self.lock.lock()
        let isStopped = self.stopped
        self.lock.unlock()
        if isStopped { break }

        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
          ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.accept(self.listenFd, sa, &clientLen)
          }
        }
        if clientFd < 0 { break }

        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(clientFd, &buf, buf.count)
        let rawReq = n > 0 ? (String(bytes: buf[0..<n], encoding: .utf8) ?? "") : ""
        self.lock.lock()
        self.requests.append(rawReq)
        self.lock.unlock()

        let rawResp = responder(rawReq)
        let respBytes = Array(rawResp.utf8)
        _ = respBytes.withUnsafeBytes { rawBuf in
          Darwin.write(clientFd, rawBuf.baseAddress, respBytes.count)
        }
        Darwin.close(clientFd)
      }
    }
  }

  func receivedRequests() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return requests
  }

  func stop() {
    lock.lock()
    if stopped {
      lock.unlock()
      return
    }
    stopped = true
    lock.unlock()
    _ = Darwin.shutdown(listenFd, SHUT_RDWR)
    Darwin.close(listenFd)
  }

  deinit {
    stop()
  }
}
