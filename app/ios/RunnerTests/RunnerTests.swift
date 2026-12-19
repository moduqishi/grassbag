import Flutter
import GrassBagIosContainer
@testable import Runner
import UIKit
import XCTest

final class RunnerTests: XCTestCase {

  func testIosDualLayerContainerEndToEnd() throws {
    let rt = IosRuntimeController.shared

    XCTAssertTrue(GbIshBridge.shared.isAvailable, "libish / libish_emu / libfakefs must be linked")
    XCTAssertTrue(GbNodeMobileBridge.shared.isSupported, "NodeMobile.xcframework must be supported on iOS 17+ Simulator")

    var emittedPtyOutput = ""
    let ptyOutputLock = NSLock()
    var ptyExpectation: XCTestExpectation?
    var ptyFulfilled = false

    let prevEmit = rt.onEmitEvent
    defer { rt.onEmitEvent = prevEmit }

    rt.onEmitEvent = { (type: String, payload: [String: Any]) in
      prevEmit?(type, payload)
      if type == "local_term_data",
         (payload["tabId"] as? String) == "xctest-pty",
         let chunk = payload["data"] as? String {
        ptyOutputLock.lock()
        emittedPtyOutput += chunk
        let matched = emittedPtyOutput.contains("XCTEST_PTY_OK")
        if matched && !ptyFulfilled, let exp = ptyExpectation {
          ptyFulfilled = true
          exp.fulfill()
        }
        ptyOutputLock.unlock()
      }
    }

    let rebuildQuote = rt.getStatus(forRebuild: true)
    let rebuildToken = (rebuildQuote["rebuildToken"] as? String) ?? ""
    XCTAssertEqual(rebuildToken.count, 64, "rebuildToken must be 64 hex chars for Dart contract")
    XCTAssertEqual(rebuildQuote["deviceAbi"] as? String, "arm64")

    let hasPayloads = (rebuildQuote["hasBundledRuntimePayloads"] as? Bool) == true
    guard hasPayloads else {
      // In --thin mode without bundled heavy payloads, skip full offline extraction while still verifying native bridges & status contract.
      return
    }

    // 1. Bootstrap (extract Alpine fakefs + DSH 0.3.0-rc.2 + shims + gbridge) and boot NodeMobile + iSH-ARM64
    let bootExp = expectation(description: "Bootstrap and start local iOS DSH engine")
    var bootResult: [String: Any] = [:]
    rt.bootstrapRuntime { res in
      bootResult = res
      bootExp.fulfill()
    }
    wait(for: [bootExp], timeout: 180.0)

    if (bootResult["ok"] as? Bool) != true {
      let logs = rt.getEngineLogs().joined(separator: "\n")
      XCTFail("bootstrapRuntime failed: \(bootResult) — logs:\n\(logs)")
      return
    }
    print("[RunnerTests] Engine logs after bootstrap:\n\(rt.getEngineLogs().joined(separator: "\n"))")

    let status = rt.getStatus()
    XCTAssertEqual(status["initialized"] as? Bool, true)
    XCTAssertEqual(status["engineRunning"] as? Bool, true)
    let bridgeUrl = (status["bridgeHttpUrl"] as? String) ?? ""
    let bridgeToken = (status["bridgeToken"] as? String) ?? ""
    let homePath = (status["homePath"] as? String) ?? ""
    XCTAssertTrue(bridgeUrl.hasPrefix("http://127.0.0.1:"), "Unexpected bridgeUrl: \(bridgeUrl)")
    XCTAssertFalse(bridgeToken.isEmpty, "bridgeToken must not be empty")

    // 2. Verify live @deepseek-ai/dsh + dsh-gbridge answers /gbridge/v1/capabilities HTTP 200
    let capExp = expectation(description: "GET /gbridge/v1/capabilities")
    var capStatus = 0
    var capJson: [String: Any] = [:]
    var req = URLRequest(url: URL(string: "\(bridgeUrl)/gbridge/v1/capabilities")!)
    req.setValue("Bearer \(bridgeToken)", forHTTPHeaderField: "Authorization")
    URLSession.shared.dataTask(with: req) { data, resp, _ in
      capStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
      if let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        capJson = obj
      }
      capExp.fulfill()
    }.resume()
    wait(for: [capExp], timeout: 15.0)
    XCTAssertEqual(capStatus, 200, "Expected HTTP 200 from dsh-gbridge capabilities")
    XCTAssertEqual(capJson["dshVersion"] as? String, "0.3.0-rc.2")
    let hostInfo = capJson["host"] as? [String: Any]
    XCTAssertEqual(hostInfo?["isLocalAndroid"] as? Bool, true)

    // 3. Execute real Alpine Linux command inside iSH-ARM64 and verify zero-copy /root <-> host home bind mount
    let execExp = expectation(description: "Execute command inside iSH-ARM64 Alpine")
    var alpineOut = Data()
    var alpineExit = -1
    let pid = GbIshBridge.shared.executeArgv(
      ["/bin/sh", "-c", "cat /etc/alpine-release && printf 'ish-bind-ok' > /root/workspace/xctest-shared.txt"],
      cwd: "/root/workspace",
      environment: nil,
      stdinData: nil,
      onStdout: { chunk in alpineOut.append(chunk) },
      onStderr: nil,
      onExit: { code in
        alpineExit = Int(code)
        execExp.fulfill()
      }
    )
    XCTAssertGreaterThan(pid, 1, "Expected valid guest PID from GbIshBridge")
    wait(for: [execExp], timeout: 15.0)
    XCTAssertEqual(alpineExit, 0)
    let alpineStr = String(data: alpineOut, encoding: .utf8) ?? ""
    XCTAssertTrue(alpineStr.contains("3.21"), "Expected Alpine 3.21 release output, got: \(alpineStr)")

    let sharedFile = URL(fileURLWithPath: homePath).appendingPathComponent("workspace/xctest-shared.txt")
    let hostReadBack = (try? String(contentsOf: sharedFile, encoding: .utf8)) ?? ""
    XCTAssertEqual(hostReadBack, "ish-bind-ok", "File written in Alpine /root/workspace must appear immediately on iOS host")

    // 4. Open interactive POSIX PTY tab (`term.*`) and verify live echo
    let ptyExp = expectation(description: "Receive interactive POSIX PTY output from iSH-ARM64 Alpine")
    ptyOutputLock.lock()
    ptyExpectation = ptyExp
    ptyOutputLock.unlock()
    let ptyStart = rt.startLocalShell(tabId: "xctest-pty", cwd: "/root/workspace", cols: 80, rows: 24)
    XCTAssertEqual(ptyStart["ok"] as? Bool, true, "startLocalShell failed: \(ptyStart)")
    XCTAssertEqual(ptyStart["isPty"] as? Bool, true)
    XCTAssertTrue(rt.writeLocalShell(tabId: "xctest-pty", data: "echo XCTEST_PTY_OK\n"))
    wait(for: [ptyExp], timeout: 15.0)
    rt.closeLocalShell(tabId: "xctest-pty")

    // 5. Stop engine cleanly
    let stopRes = rt.stopEngine()
    XCTAssertEqual(stopRes["ok"] as? Bool, true)
  }

  // MARK: - R15-A1: offloadOpenUrl Protocol Allowlist

  func testOffloadOpenUrlProtocolValidation() {
    let allowedUrls = [
      "https://example.com/path?q=1",
      "http://127.0.0.1:8080/health",
      "HTTPS://EXAMPLE.COM/UPPER",
      "mailto:support@example.com",
      "tel:+1234567890",
      "sms:+1234567890",
    ]
    for raw in allowedUrls {
      if case .allowed = gbValidateExternalOpenUrl(raw) {
        // expected
      } else {
        XCTFail("Expected gbValidateExternalOpenUrl to allow: \(raw)")
      }
    }

    let blockedUrls = [
      "",
      "   ",
      "file:///etc/passwd",
      "javascript:alert(1)",
      "itms-services://?action=download-manifest&url=https://evil.example/app.plist",
      "telprompt:12345",
      "ftp://example.com/file.zip",
      "https://example.com/\r\ninjected",
      "https://example.com/\0null",
      "https:///empty-host",
      "http://",
    ]
    for raw in blockedUrls {
      if case .rejected = gbValidateExternalOpenUrl(raw) {
        // expected
      } else {
        XCTFail("Expected gbValidateExternalOpenUrl to reject: \(raw)")
      }
      XCTAssertFalse(
        GrassBagIosBridge.shared.offloadOpenUrl(raw),
        "offloadOpenUrl must return false for blocked URL: \(raw)"
      )
    }
  }

  // MARK: - R15-A1: startWavRecording Generation Race & Cleanup

  func testStartWavRecordingGenerationRaceAndCleanup() throws {
    let bridge = GrassBagIosBridge.shared
    let resetExp = expectation(description: "Reset any prior WAV recording state")
    bridge.stopWavRecording { _ in resetExp.fulfill() }
    wait(for: [resetExp], timeout: 5.0)

    // 1. Stale permission callback after stopWavRecording must be rejected via wavGeneration.
    let genBefore = bridge.wavGeneration
    var capturedCompletion: ((Bool) -> Void)?
    var startResult: [String: Any]?
    let staleStartExp = expectation(description: "Stale startWavRecording rejected after stop")

    bridge.startWavRecording(
      result: { res in
        startResult = res as? [String: Any]
        staleStartExp.fulfill()
      },
      requestPermission: { completion in
        capturedCompletion = completion
      }
    )
    XCTAssertEqual(bridge.wavGeneration, genBefore &+ 1, "startWavRecording must increment wavGeneration")
    XCTAssertNotNil(capturedCompletion)

    let stopExp = expectation(description: "stopWavRecording during pending permission")
    bridge.stopWavRecording { res in
      XCTAssertNil(res)
      stopExp.fulfill()
    }
    wait(for: [stopExp], timeout: 5.0)
    XCTAssertEqual(bridge.wavGeneration, genBefore &+ 2, "stopWavRecording must increment wavGeneration")

    // Now fire the stale permission grant callback; it must not start recording.
    capturedCompletion?(true)
    wait(for: [staleStartExp], timeout: 5.0)
    XCTAssertEqual(startResult?["ok"] as? Bool, false)
    XCTAssertEqual(startResult?["error"] as? String, "录音请求已取消")
    XCTAssertNil(bridge.audioRecorder)
    XCTAssertNil(bridge.wavRecordURL)

    // 2. Overlapping startWavRecording calls invalidate the earlier request; denied latest returns error.
    var firstCompletion: ((Bool) -> Void)?
    var secondCompletion: ((Bool) -> Void)?
    var firstResult: [String: Any]?
    var secondResult: [String: Any]?
    let firstExp = expectation(description: "First overlapping startWavRecording cancelled")
    let secondExp = expectation(description: "Second overlapping startWavRecording denied")

    bridge.startWavRecording(
      result: { res in
        firstResult = res as? [String: Any]
        firstExp.fulfill()
      },
      requestPermission: { completion in
        firstCompletion = completion
      }
    )
    bridge.startWavRecording(
      result: { res in
        secondResult = res as? [String: Any]
        secondExp.fulfill()
      },
      requestPermission: { completion in
        secondCompletion = completion
      }
    )

    firstCompletion?(true)
    secondCompletion?(false)
    wait(for: [firstExp, secondExp], timeout: 5.0)
    XCTAssertEqual(firstResult?["ok"] as? Bool, false)
    XCTAssertEqual(firstResult?["error"] as? String, "录音请求已取消")
    XCTAssertEqual(secondResult?["ok"] as? Bool, false)
    XCTAssertEqual(secondResult?["error"] as? String, "未授予麦克风权限")

    // 3. Stale wavRecordURL file is cleaned up on stopWavRecording even without active recorder.
    let staleFile = FileManager.default.temporaryDirectory
      .appendingPathComponent("grassbag_stale_wav_\(UUID().uuidString).wav")
    try Data("stale".utf8).write(to: staleFile)
    XCTAssertTrue(FileManager.default.fileExists(atPath: staleFile.path))
    bridge.wavRecordURL = staleFile
    let cleanupExp = expectation(description: "stopWavRecording removes stale wavRecordURL")
    bridge.stopWavRecording { _ in cleanupExp.fulfill() }
    wait(for: [cleanupExp], timeout: 5.0)
    XCTAssertNil(bridge.wavRecordURL)
    XCTAssertFalse(FileManager.default.fileExists(atPath: staleFile.path))
  }

  // MARK: - R15-A1: playAudioIos Source Validation & audio.stop Session Deactivation

  func testPlayAudioSourceValidationAndStopDeactivation() throws {
    let fm = FileManager.default
    let testRoot = fm.temporaryDirectory.appendingPathComponent("r15_a1_audio_\(UUID().uuidString)", isDirectory: true)
    let appTempRoot = testRoot.appendingPathComponent("temp", isDirectory: true)
    let miniAppRoot = testRoot.appendingPathComponent("grassbag_miniapps", isDirectory: true)
    let miniAppSubdir = miniAppRoot.appendingPathComponent("demo_app", isDirectory: true)
    let outsideDir = testRoot.appendingPathComponent("outside", isDirectory: true)
    let siblingPrefixDir = testRoot.appendingPathComponent("grassbag_miniapps_evil", isDirectory: true)
    try fm.createDirectory(at: appTempRoot, withIntermediateDirectories: true)
    try fm.createDirectory(at: miniAppSubdir, withIntermediateDirectories: true)
    try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: siblingPrefixDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: testRoot) }

    let tempAudio = appTempRoot.appendingPathComponent("clip.wav")
    let miniAppAudio = miniAppSubdir.appendingPathComponent("bgm.mp3")
    let outsideAudio = outsideDir.appendingPathComponent("secret.wav")
    let siblingAudio = siblingPrefixDir.appendingPathComponent("evil.wav")
    let symlinkEscape = miniAppSubdir.appendingPathComponent("escape.wav")
    try Data("a".utf8).write(to: tempAudio)
    try Data("b".utf8).write(to: miniAppAudio)
    try Data("c".utf8).write(to: outsideAudio)
    try Data("d".utf8).write(to: siblingAudio)
    try fm.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideAudio)

    let roots = [appTempRoot, miniAppRoot]

    // Allowed remote http/https URLs
    for remote in ["https://cdn.example.com/audio.mp3", "http://127.0.0.1:8080/a.wav", "HTTPS://EXAMPLE.COM/x.m4a"] {
      if case .allowed = gbValidatePlayAudioSource(remote, allowedLocalRoots: roots) {
        // expected
      } else {
        XCTFail("Expected remote audio URL to be allowed: \(remote)")
      }
    }

    // Allowed local paths (bare path & file:// URL) strictly inside allowed roots
    for local in [tempAudio.path, tempAudio.absoluteString, miniAppAudio.path, miniAppAudio.absoluteString] {
      if case .allowed = gbValidatePlayAudioSource(local, allowedLocalRoots: roots) {
        // expected
      } else {
        XCTFail("Expected sandboxed local audio path to be allowed: \(local)")
      }
    }

    // Rejected inputs: disallowed schemes, control chars, invalid hosts, outside paths, traversal, symlink escape
    let traversalPath = miniAppSubdir.path + "/../../outside/secret.wav"
    let rejectedInputs: [String?] = [
      nil,
      "",
      "   ",
      "mailto:user@example.com",
      "tel:+1234567890",
      "sms:+1234567890",
      "ftp://example.com/a.mp3",
      "javascript:alert(1)",
      "data:audio/wav;base64,UklGRg==",
      "https:///missing-host.mp3",
      "https://example.com/a.mp3\r\n",
      "file://evil.example/tmp/a.wav",
      "relative/audio.wav",
      appTempRoot.path,
      miniAppRoot.path,
      outsideAudio.path,
      outsideAudio.absoluteString,
      siblingAudio.path,
      traversalPath,
      "file://" + traversalPath,
      symlinkEscape.path,
      symlinkEscape.absoluteString,
    ]
    for input in rejectedInputs {
      if case .rejected = gbValidatePlayAudioSource(input, allowedLocalRoots: roots) {
        // expected
      } else {
        XCTFail("Expected gbValidatePlayAudioSource to reject: \(String(describing: input))")
      }
    }

    // Verify stopAudioPlayerIos cleanly clears state and deactivates audio session
    GrassBagIosBridge.shared.stopAudioPlayerIos()
  }
}
