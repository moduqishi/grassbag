import AVFoundation
import Darwin
import Flutter
import GrassBagIosContainer
@testable import Runner
import Security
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

    // Allowed remote http/https URLs (public hosts only)
    for remote in ["https://cdn.example.com/audio.mp3", "http://93.184.216.34:8080/a.wav", "HTTPS://EXAMPLE.COM/x.m4a"] {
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

  // MARK: - R44-A2: playAudioIos Remote SSRF Host Policy & Local Regular File Boundary

  func testPlayAudioSourceRemoteSsrfHostPolicyRejectsRestrictedAndAllowsPublic() {
    let allowedRemoteUrls = [
      "https://cdn.example.com/audio.mp3",
      "https://93.184.216.34/audio.mp3",
      "http://1.1.1.1:8080/track.wav",
      "HTTPS://EXAMPLE.COM/UPPER.m4a",
      "https://metadata.example.com/a.mp3",
      "https://instance-data.example.com/a.mp3",
      "https://123.example.com/a.mp3",
      "https://[2606:2800:220:1:248:1893:25c8:1946]/audio.mp3",
      "https://[::ffff:93.184.216.34]/audio.mp3",
      "https://[64:ff9b::93.184.216.34]/audio.mp3",
    ]
    for raw in allowedRemoteUrls {
      if case .allowed = gbValidatePlayAudioSource(raw, allowedLocalRoots: []) {
        // expected
      } else {
        XCTFail("Expected public remote audio URL to be allowed: \(raw)")
      }
    }

    let blockedRemoteUrls = [
      // UserInfo / @ credentials
      "https://user:pass@cdn.example.com/a.mp3",
      "https://user@cdn.example.com/a.mp3",
      "https://@cdn.example.com/a.mp3",
      "https://cdn.example.com@127.0.0.1/a.mp3",
      // Whitespace & backslashes
      "https://cdn.example.com/a b.mp3",
      "https://cdn.example.com/a\\b.mp3",
      "https://cdn.example.com\\@127.0.0.1/a.mp3",
      "https://cdn.example.com\t/a.mp3",
      // Loopback hostnames & IPv4/IPv6/legacy forms
      "http://localhost/a.mp3",
      "http://localhost./a.mp3",
      "http://sub.localhost/a.mp3",
      "http://ip6-localhost/a.mp3",
      "http://ip6-loopback/a.mp3",
      "http://127.0.0.1:8080/a.wav",
      "http://127.1/a.mp3",
      "http://0177.0.0.1/a.mp3",
      "http://0x7f000001/a.mp3",
      "http://2130706433/a.mp3",
      "http://[::1]/a.mp3",
      // Unspecified
      "http://0.0.0.0/a.mp3",
      "http://0/a.mp3",
      "http://[::]/a.mp3",
      // Link-local & cloud IMDS (IPv4, legacy IPv4, IPv6, domains)
      "http://169.254.169.254/latest/meta-data/",
      "http://169.254.43518/latest/meta-data/",
      "http://0xa9fea9fe/latest/meta-data/",
      "http://100.100.100.200/latest/meta-data/",
      "http://0144.0144.0144.0310/latest/meta-data/",
      "http://0x646464c8/latest/meta-data/",
      "http://1684301000/latest/meta-data/",
      "http://[fd00:ec2::254]/latest/meta-data/",
      "http://[fe80::1]/a.mp3",
      "http://[fe80::1%25en0]/a.mp3",
      "http://metadata.google.internal/computeMetadata/v1/",
      "http://sub.metadata.google.internal/computeMetadata/v1/",
      "http://metadata.goog/computeMetadata/v1/",
      "http://metadata.azure.internal/metadata/instance",
      "http://instance-data/latest/meta-data/",
      "http://instance-data.ec2.internal/latest/meta-data/",
      "http://metadata.tencentyun.com/latest/meta-data/",
      "http://printer.local/a.mp3",
      // Private / CGNAT / reserved IPv4
      "http://10.0.0.1/a.mp3",
      "http://10.1/a.mp3",
      "http://012.0.0.1/a.mp3",
      "http://172.16.0.1/a.mp3",
      "http://172.31.255.254/a.mp3",
      "http://192.168.1.1/a.mp3",
      "http://100.64.0.1/a.mp3",
      "http://224.0.0.1/a.mp3",
      "http://255.255.255.255/a.mp3",
      // IPv6 ULA / site-local / multicast / reserved / embedded / transition prefixes
      "http://[fc00::1]/a.mp3",
      "http://[fd12:3456:789a::1]/a.mp3",
      "http://[fec0::1]/a.mp3",
      "http://[ff02::1]/a.mp3",
      "http://[2001:db8::1]/a.mp3",
      "http://[::ffff:127.0.0.1]/a.mp3",
      "http://[::ffff:169.254.169.254]/a.mp3",
      "http://[::ffff:100.100.100.200]/a.mp3",
      "http://[::ffff:10.0.0.1]/a.mp3",
      "http://[::ffff:192.168.1.1]/a.mp3",
      "http://[::ffff:0:127.0.0.1]/a.mp3",
      "http://[::ffff:0:169.254.169.254]/a.mp3",
      "http://[::127.0.0.1]/a.mp3",
      "http://[64:ff9b::127.0.0.1]/a.mp3",
      "http://[64:ff9b::169.254.169.254]/a.mp3",
      "http://[64:ff9b::10.0.0.1]/a.mp3",
      "http://[64:ff9b:1:abcd::93.184.216.34]/a.mp3",
      "http://[2002:5db8:d822::1]/a.mp3",
      "http://[2002:7f00:0001::1]/a.mp3",
      "http://[2001:0000:4136:e378:8000:63bf:80ff:fffe]/a.mp3",
      "http://[2001:0000:4136:e378:8000:63bf:a247:27dd]/a.mp3",
      // Malformed IPv6 & all-numeric malformed hosts (fail-closed)
      "http://[2001:db8::1::2]/a.mp3",
      "http://[::ffff:999.0.0.1]/a.mp3",
      "http://[::1/a.mp3",
      "http://999.999.999.999/a.mp3",
      "http://127.0.0.256/a.mp3",
      "http://08.0.0.1/a.mp3",
      "http://1.2.3.4.5/a.mp3",
      "http://4294967296/a.mp3",
      "http://0x100000000/a.mp3",
    ]
    for raw in blockedRemoteUrls {
      if case .rejected = gbValidatePlayAudioSource(raw, allowedLocalRoots: []) {
        // expected
      } else {
        XCTFail("Expected restricted/malformed remote audio URL to be rejected: \(raw)")
      }
    }

    // Direct host-level fail-closed assertions for malformed IPv6 and all-numeric malformed hosts
    let failClosedHosts = [
      "",
      "[::1",
      "::1]",
      "[not-ipv6]",
      "2001:db8::1::2",
      "[2606:2800::1.]",
      "999.999.999.999",
      "08.0.0.1",
      "127.0.0.256",
      "1.2.3.4.5",
      "4294967296",
      "0x100000000",
      "0x",
    ]
    for host in failClosedHosts {
      XCTAssertTrue(
        gbIsRestrictedAudioRemoteHost(host),
        "Expected malformed host to fail closed: \(host)"
      )
    }
  }

  func testPlayAudioSourceLocalRegularFileBoundary() throws {
    let fm = FileManager.default
    let testRoot = fm.temporaryDirectory.appendingPathComponent("r44_a2_audio_\(UUID().uuidString)", isDirectory: true)
    let sandboxRoot = testRoot.appendingPathComponent("sandbox", isDirectory: true)
    let nestedDir = sandboxRoot.appendingPathComponent("nested_dir", isDirectory: true)
    try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: testRoot) }

    let regularAudio = nestedDir.appendingPathComponent("ok.wav")
    try Data("RIFF".utf8).write(to: regularAudio)

    let validSymlinkToRegular = sandboxRoot.appendingPathComponent("link_ok.wav")
    try fm.createSymbolicLink(at: validSymlinkToRegular, withDestinationURL: regularAudio)

    let symlinkToDir = sandboxRoot.appendingPathComponent("link_dir")
    try fm.createSymbolicLink(at: symlinkToDir, withDestinationURL: nestedDir)

    let missingFile = sandboxRoot.appendingPathComponent("does_not_exist.wav")
    let brokenSymlink = sandboxRoot.appendingPathComponent("broken_link.wav")
    try fm.createSymbolicLink(at: brokenSymlink, withDestinationURL: missingFile)

    let fifoPath = sandboxRoot.appendingPathComponent("audio.fifo")
    let fifoRc = fifoPath.path.withCString { mkfifo($0, 0o600) }
    XCTAssertEqual(fifoRc, 0, "Expected mkfifo to succeed in temp sandbox")

    let roots = [sandboxRoot]
    let expectedCanonical = regularAudio.standardizedFileURL.resolvingSymlinksInPath()

    // Regular file and in-sandbox symlink to regular file are allowed and resolve to canonical URL
    for validInput in [
      regularAudio.path,
      regularAudio.absoluteString,
      validSymlinkToRegular.path,
      validSymlinkToRegular.absoluteString,
    ] {
      if case .allowed(let resolvedUrl) = gbValidatePlayAudioSource(validInput, allowedLocalRoots: roots) {
        XCTAssertEqual(resolvedUrl.path, expectedCanonical.path)
      } else {
        XCTFail("Expected regular file audio source to be allowed: \(validInput)")
      }
    }

    // Directories, symlinks to directories, non-existent files, broken symlinks, and FIFOs must be rejected
    let rejectedLocalInputs = [
      nestedDir.path,
      nestedDir.absoluteString,
      symlinkToDir.path,
      symlinkToDir.absoluteString,
      missingFile.path,
      missingFile.absoluteString,
      brokenSymlink.path,
      brokenSymlink.absoluteString,
      fifoPath.path,
      fifoPath.absoluteString,
    ]
    for badInput in rejectedLocalInputs {
      if case .rejected = gbValidatePlayAudioSource(badInput, allowedLocalRoots: roots) {
        // expected
      } else {
        XCTFail("Expected non-regular local audio source to be rejected: \(badInput)")
      }
    }
  }

  // MARK: - R33-A3: WebView Cookie Bridge Policy Validation & Attribute Filtering

  func testWebViewCookieBridgeAllowsValidHttpAndMultiCookieHeader() {
    let validUrls = [
      ("https://example.com/app", "example.com", true),
      ("http://127.0.0.1:8080/preview", "127.0.0.1", false),
      ("HTTPS://SSO.EXAMPLE.COM/callback?code=1", "SSO.EXAMPLE.COM", true),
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
      XCTAssertEqual(req?.isSecure, expectedSecure)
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

  // MARK: - R51-A1: Protected Atomic 0600 File I/O & Anti-Symlink Hardening

  func testProtectedFileAtomicWriteCreates0600AndBlocksSymlinkOverwrite() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("r51_a1_protected_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. gbEnsureProtectedDirectory creates 0700 dir, tightens loose 0755 dir, and rejects symlinks/files
    let protectedDir = root.appendingPathComponent("json_store", isDirectory: true)
    try gbEnsureProtectedDirectory(protectedDir)
    var dirSt = stat()
    XCTAssertEqual(Darwin.lstat(protectedDir.path, &dirSt), 0)
    XCTAssertEqual(dirSt.st_mode & S_IFMT, S_IFDIR)
    XCTAssertEqual(dirSt.st_mode & 0o777, 0o700)

    let looseDir = root.appendingPathComponent("loose_dir", isDirectory: true)
    try fm.createDirectory(at: looseDir, withIntermediateDirectories: true)
    XCTAssertEqual(Darwin.chmod(looseDir.path, 0o755), 0)
    try gbEnsureProtectedDirectory(looseDir)
    var looseSt = stat()
    XCTAssertEqual(Darwin.lstat(looseDir.path, &looseSt), 0)
    XCTAssertEqual(looseSt.st_mode & 0o777, 0o700)

    let symlinkDir = root.appendingPathComponent("symlink_dir", isDirectory: true)
    try fm.createSymbolicLink(at: symlinkDir, withDestinationURL: protectedDir)
    XCTAssertThrowsError(try gbEnsureProtectedDirectory(symlinkDir)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }

    let plainFile = root.appendingPathComponent("not_a_dir.txt")
    try Data("x".utf8).write(to: plainFile)
    XCTAssertThrowsError(try gbEnsureProtectedDirectory(plainFile)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .parentDirectoryInvalid)
    }

    // 2. gbWriteProtectedFileAtomic writes strict 0600 file and leaves zero temp files after overwrite
    let storeFile = protectedDir.appendingPathComponent("prefs.json")
    let payload1 = Data("{\"v\":1}".utf8)
    try gbWriteProtectedFileAtomic(data: payload1, to: storeFile)
    var fileSt = stat()
    XCTAssertEqual(Darwin.lstat(storeFile.path, &fileSt), 0)
    XCTAssertEqual(fileSt.st_mode & S_IFMT, S_IFREG)
    XCTAssertEqual(fileSt.st_mode & 0o777, 0o600)
    XCTAssertEqual(try gbReadProtectedFile(at: storeFile), payload1)

    let payload2 = Data("{\"v\":2,\"ok\":true}".utf8)
    try gbWriteProtectedFileAtomic(data: payload2, to: storeFile)
    XCTAssertEqual(Darwin.lstat(storeFile.path, &fileSt), 0)
    XCTAssertEqual(fileSt.st_mode & 0o777, 0o600)
    XCTAssertEqual(try gbReadProtectedFile(at: storeFile), payload2)
    XCTAssertEqual(try fm.contentsOfDirectory(atPath: protectedDir.path), ["prefs.json"])

    // 3. Reject symlink destination & symlink parent without modifying victim target
    let victimFile = root.appendingPathComponent("victim.txt")
    let victimOriginal = Data("must-stay-intact".utf8)
    try victimOriginal.write(to: victimFile)
    let symlinkDest = protectedDir.appendingPathComponent("escape.json")
    try fm.createSymbolicLink(at: symlinkDest, withDestinationURL: victimFile)

    XCTAssertThrowsError(try gbWriteProtectedFileAtomic(data: Data("evil".utf8), to: symlinkDest)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertEqual(try Data(contentsOf: victimFile), victimOriginal)

    let underSymlinkParent = symlinkDir.appendingPathComponent("sub.json")
    XCTAssertThrowsError(try gbWriteProtectedFileAtomic(data: Data("evil".utf8), to: underSymlinkParent)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }

    // 4. gbReadProtectedFile rejects symlinks, directories, and oversized files; tightens loose 0644 -> 0600
    XCTAssertThrowsError(try gbReadProtectedFile(at: symlinkDest)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertThrowsError(try gbReadProtectedFile(at: protectedDir)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .notRegularFile)
    }
    XCTAssertThrowsError(try gbReadProtectedFile(at: storeFile, maxBytes: 4)) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .ioFailed(EFBIG))
    }
    XCTAssertEqual(Darwin.chmod(storeFile.path, 0o644), 0)
    XCTAssertEqual(try gbReadProtectedFile(at: storeFile), payload2)
    XCTAssertEqual(Darwin.lstat(storeFile.path, &fileSt), 0)
    XCTAssertEqual(fileSt.st_mode & 0o777, 0o600)
  }

  // MARK: - R51-A1: playAudioIos Full-Chain DNS, No-Redirect SSRF, Rebinding & Size Prefetch

  func testIosAudioDnsValidationRejectsLoopbackPrivateImdsAndMixedRecords() {
    let blockedCases: [(String, [String])] = [
      ("loopback-v4.example.com", ["127.0.0.1"]),
      ("loopback-v6.example.com", ["::1"]),
      ("private-10.example.com", ["10.0.0.8"]),
      ("private-172.example.com", ["172.16.4.2"]),
      ("private-192.example.com", ["192.168.1.50"]),
      ("cgnat.example.com", ["100.64.0.1"]),
      ("imds-aws.example.com", ["169.254.169.254"]),
      ("imds-ali.example.com", ["100.100.100.200"]),
      ("imds-v6.example.com", ["fd00:ec2::254"]),
      ("linklocal-v6.example.com", ["fe80::1"]),
      ("testnet1.example.com", ["192.0.2.1"]),
      ("testnet2.example.com", ["198.51.100.1"]),
      ("testnet3.example.com", ["203.0.113.1"]),
      ("multicast-v4.example.com", ["224.0.0.1"]),
      ("doc-v6.example.com", ["2001:db8::1"]),
      ("multicast-v6.example.com", ["ff02::1"]),
      ("mapped-loopback.example.com", ["::ffff:127.0.0.1"]),
      ("mapped-imds.example.com", ["::ffff:169.254.169.254"]),
      ("mixed-public-and-private.example.com", ["93.184.216.34", "10.0.0.1"]),
      ("mixed-public-and-loopback-v6.example.com", ["1.1.1.1", "::1"]),
      ("empty-dns.example.com", []),
    ]

    for (host, ips) in blockedCases {
      let res = gbValidateIosAudioResolvedHost(host) { _ in .success(ips) }
      if case .allowed = res {
        XCTFail("Expected host \(host) resolving to \(ips) to be rejected")
      }
    }

    // DNS failure must fail closed
    let dnsErr = NSError(domain: "TestIosDns", code: -1)
    if case .allowed = gbValidateIosAudioResolvedHost("nxdomain.example.com", dnsResolver: { _ in .failure(dnsErr) }) {
      XCTFail("Expected DNS failure to fail closed")
    }

    // Public IPv4 + IPv6 allowed
    let allowedRes = gbValidateIosAudioResolvedHost("cdn.example.com") { _ in
      .success(["93.184.216.34", "2606:4700:4700::1111"])
    }
    XCTAssertEqual(allowedRes, .allowed(resolvedAddresses: ["93.184.216.34", "2606:4700:4700::1111"]))

    // Real getaddrinfo check
    if case .success(let resolved) = gbResolveIosAudioHostAddresses("127.0.0.1") {
      XCTAssertTrue(resolved.contains("127.0.0.1"))
    } else {
      XCTFail("Expected getaddrinfo to resolve 127.0.0.1")
    }
    if case .allowed = gbValidateIosAudioResolvedHost("127.0.0.1") {
      XCTFail("Expected 127.0.0.1 to be rejected")
    }
  }

  func testIosRemoteAudioDownloadBlocksRedirectToInternalAndDnsRebindingWithZeroLeftoverTempFiles() throws {
    // Verify ephemeral no-proxy/no-cookie/no-cache session settings
    let session = gbMakeDirectNoRedirectIosURLSession(
      timeoutIntervalForRequest: gbIosAudioRequestTimeoutSeconds,
      timeoutIntervalForResource: gbIosAudioResourceTimeoutSeconds
    )
    defer { session.invalidateAndCancel() }
    XCTAssertNotNil(session.configuration.connectionProxyDictionary)
    XCTAssertTrue(session.configuration.connectionProxyDictionary?.isEmpty == true)
    XCTAssertFalse(session.configuration.httpShouldSetCookies)
    XCTAssertEqual(session.configuration.httpCookieAcceptPolicy, .never)
    XCTAssertNil(session.configuration.httpCookieStorage)
    XCTAssertNil(session.configuration.urlCache)

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("r51_a1_audio_ssrf_\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tempDir) }

    // 1. Real loopback HTTP server returning 302 -> loopback trap server (must never contact trap)
    let trapServer = try GbIosLoopbackHttpServer { _ in
      return "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: 4\r\nConnection: close\r\n\r\nRIFF"
    }
    defer { trapServer.stop() }

    let primaryServer = try GbIosLoopbackHttpServer { _ in
      return "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(trapServer.port)/secret.wav\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }
    defer { primaryServer.stop() }

    let redirectExp = expectation(description: "302 redirect to loopback rejected")
    var redirectOutcome: GbIosAudioDownloadResult?
    gbDownloadSafeRemoteIosAudio(
      url: URL(string: "http://127.0.0.1:\(primaryServer.port)/audio.wav")!,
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
      XCTFail("Expected 302 redirect to loopback to be rejected, got: \(String(describing: redirectOutcome))")
    }
    XCTAssertEqual(primaryServer.receivedRequests().count, 1)
    XCTAssertTrue(trapServer.receivedRequests().isEmpty, "Internal redirect trap server must never be contacted")

    // 2. Multi-hop redirect chain: public hop0 -> public hop1 -> internal IMDS DNS (169.254.169.254)
    GbIosAudioMockURLProtocol.reset()
    defer { GbIosAudioMockURLProtocol.reset() }
    GbIosAudioMockURLProtocol.setHandler { req in
      let path = req.url?.path ?? ""
      if path == "/start" {
        return .redirect(statusCode: 301, location: URL(string: "https://edge.example.com/hop2")!)
      }
      if path == "/hop2" {
        return .redirect(statusCode: 307, location: URL(string: "https://imds-rebind.example.com/final.mp3")!)
      }
      return .respond(statusCode: 200, body: Data("SHOULD_NOT_REACH".utf8), headers: nil)
    }

    let multiHopExp = expectation(description: "Multi-hop redirect to internal DNS rejected")
    var multiHopOutcome: GbIosAudioDownloadResult?
    gbDownloadSafeRemoteIosAudio(
      url: URL(string: "https://cdn.example.com/start")!,
      tempDirectory: tempDir,
      protocolClasses: [GbIosAudioMockURLProtocol.self],
      dnsResolver: { host in
        if host == "imds-rebind.example.com" {
          return .success(["169.254.169.254"])
        }
        return .success(["93.184.216.34"])
      }
    ) { result in
      multiHopOutcome = result
      multiHopExp.fulfill()
    }
    wait(for: [multiHopExp], timeout: 5.0)
    if case .rejected = multiHopOutcome {
      // expected
    } else {
      XCTFail("Expected multi-hop redirect resolving to 169.254.169.254 to be rejected, got: \(String(describing: multiHopOutcome))")
    }
    XCTAssertEqual(
      GbIosAudioMockURLProtocol.recordedRequests().map { $0.url?.host ?? "" },
      ["cdn.example.com", "edge.example.com"],
      "Final IMDS hop must be blocked before any HTTP request is issued"
    )

    // 3. DNS Rebinding guard: connected transactionMetrics.remoteAddress is 127.0.0.1 -> rejected & temp unlinked
    let rebindServer = try GbIosLoopbackHttpServer { _ in
      return "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nContent-Length: 8\r\nConnection: close\r\n\r\nID3AUDIO"
    }
    defer { rebindServer.stop() }

    let rebindExp = expectation(description: "DNS rebinding loopback remoteAddress rejected")
    var rebindOutcome: GbIosAudioDownloadResult?
    gbDownloadSafeRemoteIosAudio(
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
      XCTFail("Expected DNS rebinding connected remoteAddress=127.0.0.1 to be rejected, got: \(String(describing: rebindOutcome))")
    }
    let leftover = (try? fm.contentsOfDirectory(atPath: tempDir.path)) ?? []
    XCTAssertTrue(leftover.isEmpty, "Rejected downloads must leave zero temp files behind: \(leftover)")
  }

  func testIosRemoteAudioDownloadAllowsUpTo5RedirectsAndEnforcesOver5HopAndSizeLimits() throws {
    GbIosAudioMockURLProtocol.reset()
    defer { GbIosAudioMockURLProtocol.reset() }

    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("r51_a1_audio_limits_\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tempDir) }

    let audioPayload = Data("ID3-ios-safe-audio-payload".utf8)
    GbIosAudioMockURLProtocol.setHandler { req in
      let path = req.url?.path ?? ""
      if path == "/direct.mp3" {
        return .respond(statusCode: 200, body: audioPayload, headers: ["Content-Type": "audio/mpeg"])
      }
      if path == "/five-0" { return .redirect(statusCode: 302, location: URL(string: "https://cdn.example.com/five-1")!) }
      if path == "/five-1" { return .redirect(statusCode: 301, location: URL(string: "https://cdn.example.com/five-2")!) }
      if path == "/five-2" { return .redirect(statusCode: 303, location: URL(string: "https://cdn.example.com/five-3")!) }
      if path == "/five-3" { return .redirect(statusCode: 307, location: URL(string: "https://cdn.example.com/five-4")!) }
      if path == "/five-4" { return .redirect(statusCode: 308, location: URL(string: "https://media.example.com/five-final.m4a")!) }
      if path == "/five-final.m4a" {
        return .respond(statusCode: 200, body: audioPayload, headers: ["Content-Type": "audio/mp4"])
      }
      if path == "/six-0" { return .redirect(statusCode: 302, location: URL(string: "https://cdn.example.com/six-1")!) }
      if path == "/six-1" { return .redirect(statusCode: 302, location: URL(string: "https://cdn.example.com/six-2")!) }
      if path == "/six-2" { return .redirect(statusCode: 302, location: URL(string: "https://cdn.example.com/six-3")!) }
      if path == "/six-3" { return .redirect(statusCode: 302, location: URL(string: "https://cdn.example.com/six-4")!) }
      if path == "/six-4" { return .redirect(statusCode: 302, location: URL(string: "https://cdn.example.com/six-5")!) }
      if path == "/six-5" { return .redirect(statusCode: 302, location: URL(string: "https://cdn.example.com/six-6.mp3")!) }
      if path == "/six-6.mp3" {
        return .respond(statusCode: 200, body: audioPayload, headers: nil)
      }
      if path == "/huge-header.mp3" {
        return .respond(
          statusCode: 200,
          body: Data("tiny".utf8),
          headers: ["Content-Length": "\(gbIosAudioMaxDownloadBytes + 1024)"]
        )
      }
      if path == "/huge-stream.mp3" {
        return .respond(statusCode: 200, body: Data(repeating: 0x42, count: 256), headers: nil)
      }
      return .respond(statusCode: 404, body: Data(), headers: nil)
    }

    let publicDns: GbIosAudioDnsResolver = { _ in .success(["93.184.216.34"]) }

    // 1. Direct download succeeds with 0700 dir & 0600 file
    let directExp = expectation(description: "Direct public audio download succeeds")
    var directResult: GbIosAudioDownloadResult?
    gbDownloadSafeRemoteIosAudio(
      url: URL(string: "https://cdn.example.com/direct.mp3")!,
      tempDirectory: tempDir,
      protocolClasses: [GbIosAudioMockURLProtocol.self],
      dnsResolver: publicDns
    ) { res in
      directResult = res
      directExp.fulfill()
    }
    wait(for: [directExp], timeout: 5.0)
    guard case .downloaded(let directFile, _, let directBytes) = directResult else {
      XCTFail("Expected direct download to succeed, got: \(String(describing: directResult))")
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
    _ = Darwin.unlink(directFile.path)

    // 2. Exactly 5 redirects (default gbIosAudioMaxRedirects = 5) succeeds
    XCTAssertEqual(gbIosAudioMaxRedirects, 5)
    XCTAssertEqual(gbIosAudioMaxDownloadBytes, 25 * 1024 * 1024)
    let fiveExp = expectation(description: "5 redirects allowed")
    var fiveResult: GbIosAudioDownloadResult?
    gbDownloadSafeRemoteIosAudio(
      url: URL(string: "https://cdn.example.com/five-0")!,
      tempDirectory: tempDir,
      protocolClasses: [GbIosAudioMockURLProtocol.self],
      dnsResolver: publicDns
    ) { res in
      fiveResult = res
      fiveExp.fulfill()
    }
    wait(for: [fiveExp], timeout: 5.0)
    guard case .downloaded(let fiveFile, let finalURL, _) = fiveResult else {
      XCTFail("Expected 5-hop redirect chain to succeed, got: \(String(describing: fiveResult))")
      return
    }
    XCTAssertEqual(finalURL.absoluteString, "https://media.example.com/five-final.m4a")
    XCTAssertEqual(fiveFile.pathExtension, "m4a")
    _ = Darwin.unlink(fiveFile.path)

    // 3. 6 redirects (> 5 hops) rejected
    let sixExp = expectation(description: "Over 5 redirects rejected")
    var sixResult: GbIosAudioDownloadResult?
    gbDownloadSafeRemoteIosAudio(
      url: URL(string: "https://cdn.example.com/six-0")!,
      tempDirectory: tempDir,
      protocolClasses: [GbIosAudioMockURLProtocol.self],
      dnsResolver: publicDns
    ) { res in
      sixResult = res
      sixExp.fulfill()
    }
    wait(for: [sixExp], timeout: 5.0)
    if case .rejected = sixResult {
      // expected
    } else {
      XCTFail("Expected 6-hop redirect chain to be rejected, got: \(String(describing: sixResult))")
    }

    // 4. Oversized expectedContentLength rejected before creating temp file
    let hugeHdrExp = expectation(description: "Oversized expectedContentLength rejected")
    var hugeHdrResult: GbIosAudioDownloadResult?
    gbDownloadSafeRemoteIosAudio(
      url: URL(string: "https://cdn.example.com/huge-header.mp3")!,
      tempDirectory: tempDir,
      protocolClasses: [GbIosAudioMockURLProtocol.self],
      dnsResolver: publicDns
    ) { res in
      hugeHdrResult = res
      hugeHdrExp.fulfill()
    }
    wait(for: [hugeHdrExp], timeout: 5.0)
    if case .rejected = hugeHdrResult {
      // expected
    } else {
      XCTFail("Expected oversized expectedContentLength to be rejected, got: \(String(describing: hugeHdrResult))")
    }

    // 5. Oversized streaming bytes rejected and temp file unlinked
    let hugeStreamExp = expectation(description: "Oversized streaming payload rejected")
    var hugeStreamResult: GbIosAudioDownloadResult?
    gbDownloadSafeRemoteIosAudio(
      url: URL(string: "https://cdn.example.com/huge-stream.mp3")!,
      maxBytes: 64,
      tempDirectory: tempDir,
      protocolClasses: [GbIosAudioMockURLProtocol.self],
      dnsResolver: publicDns
    ) { res in
      hugeStreamResult = res
      hugeStreamExp.fulfill()
    }
    wait(for: [hugeStreamExp], timeout: 5.0)
    if case .rejected = hugeStreamResult {
      // expected
    } else {
      XCTFail("Expected oversized streaming payload to be rejected, got: \(String(describing: hugeStreamResult))")
    }

    let remaining = (try? fm.contentsOfDirectory(atPath: tempDir.path)) ?? []
    XCTAssertTrue(remaining.isEmpty, "Oversized / excessive-redirect failures must leave zero temp files: \(remaining)")
  }

  func testPlayAudioIosGenerationCancelTrackSwitchStopAndEndTimeCleanup() throws {
    let fm = FileManager.default
    let tempDir = fm.temporaryDirectory.appendingPathComponent("r51_a1_audio_lifecycle_\(UUID().uuidString)", isDirectory: true)
    try gbEnsureProtectedDirectory(tempDir)
    defer { try? fm.removeItem(at: tempDir) }

    let bridge = GrassBagIosBridge.shared
    bridge.stopAudioPlayerIos()
    defer { bridge.stopAudioPlayerIos() }

    // 1. In-flight remote download cancelled on stopAudioPlayerIos; late completion unlinks stale temp file
    var firstFetchComplete: ((GbIosAudioDownloadResult) -> Void)?
    var startedURLs: [URL] = []
    var firstResult: [String: Any]?
    let firstExp = expectation(description: "First playAudioIos cancelled by stopAudioPlayerIos")
    let genBefore = bridge.audioGeneration

    bridge.playAudioIos(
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
    XCTAssertEqual(bridge.audioGeneration, genBefore &+ 1)

    bridge.stopAudioPlayerIos()
    wait(for: [firstExp], timeout: 5.0)
    XCTAssertEqual(firstResult?["ok"] as? Bool, false)
    XCTAssertEqual(bridge.audioGeneration, genBefore &+ 2)

    let staleTemp = tempDir.appendingPathComponent("stale.mp3")
    try gbWriteProtectedFileAtomic(data: Data("stale-audio".utf8), to: staleTemp)
    firstFetchComplete?(.downloaded(fileURL: staleTemp, finalURL: URL(string: "https://cdn.example.com/first.mp3")!, bytes: 11))

    let drainExp = expectation(description: "Drain main queue after stale remote download completion")
    DispatchQueue.main.async { drainExp.fulfill() }
    wait(for: [drainExp], timeout: 5.0)

    XCTAssertTrue(startedURLs.isEmpty, "Cancelled remote download must never start AVPlayer")
    XCTAssertFalse(fm.fileExists(atPath: staleTemp.path), "Stale downloaded temp file must be unlinked immediately")

    // 2. Track A -> switch to Track B deletes Track A temp file -> stopAudioPlayerIos deletes Track B temp file
    let trackA = tempDir.appendingPathComponent("trackA.mp3")
    let trackB = tempDir.appendingPathComponent("trackB.mp3")
    try gbWriteProtectedFileAtomic(data: Data("audio-A".utf8), to: trackA)
    try gbWriteProtectedFileAtomic(data: Data("audio-B".utf8), to: trackB)

    let expA = expectation(description: "Track A started")
    var resA: [String: Any]?
    bridge.playAudioIos(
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
    XCTAssertEqual(bridge.activeRemoteAudioTempURL?.path, trackA.path)
    XCTAssertTrue(fm.fileExists(atPath: trackA.path))

    let expB = expectation(description: "Track B replaces Track A")
    var resB: [String: Any]?
    bridge.playAudioIos(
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
    XCTAssertFalse(fm.fileExists(atPath: trackA.path), "Track A temp file must be deleted on track switch")
    XCTAssertEqual(bridge.activeRemoteAudioTempURL?.path, trackB.path)
    XCTAssertTrue(fm.fileExists(atPath: trackB.path))

    bridge.stopAudioPlayerIos()
    XCTAssertNil(bridge.activeRemoteAudioTempURL)
    XCTAssertFalse(fm.fileExists(atPath: trackB.path), "Track B temp file must be deleted on stopAudioPlayerIos")

    // 3. AVPlayerItemDidPlayToEndTime unlinks managed remote temp file
    let trackEnd = tempDir.appendingPathComponent("trackEnd.wav")
    try gbWriteProtectedFileAtomic(data: Data("RIFF\u{24}\u{00}\u{00}\u{00}WAVE".utf8), to: trackEnd)
    let expEnd = expectation(description: "Track End started with AVPlayer")
    var resEnd: [String: Any]?
    bridge.playAudioIos(
      args: ["source": "https://cdn.example.com/end.wav"],
      remoteAudioFetcher: { url, _, _, completion in
        completion(.downloaded(fileURL: trackEnd, finalURL: url, bytes: 12))
      },
      result: { res in
        resEnd = res as? [String: Any]
        expEnd.fulfill()
      }
    )
    wait(for: [expEnd], timeout: 5.0)
    XCTAssertEqual(resEnd?["ok"] as? Bool, true)
    XCTAssertNotNil(bridge.mediaPlayer?.currentItem)
    XCTAssertTrue(fm.fileExists(atPath: trackEnd.path))

    if let item = bridge.mediaPlayer?.currentItem {
      NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
    }
    let endDrainExp = expectation(description: "Drain main queue after AVPlayerItemDidPlayToEndTime")
    DispatchQueue.main.async { endDrainExp.fulfill() }
    wait(for: [endDrainExp], timeout: 5.0)
    XCTAssertNil(bridge.activeRemoteAudioTempURL)
    XCTAssertFalse(fm.fileExists(atPath: trackEnd.path), "Managed remote temp file must be deleted when playback finishes")
  }

  // MARK: - R51-A1: handleIncomingURL Trusted DeepLink & Confused-Deputy File Validation

  func testIsTrustedScriptingImportDeepLinkPositiveAndNegativeCases() {
    let allowedLinks = [
      "scripting://import_scripts?urls=%5B%22https%3A%2F%2Fexample.com%2Fa.scripting%22%5D",
      "scripting://run/my_miniapp",
      "SCRIPTING://import_scripts?urls=abc",
      "https://scripting.fun/import_scripts?urls=%5B%5D",
      "http://scripting.fun/import_scripts",
      "HTTPS://SCRIPTING.FUN/import_scripts",
      "https://app.scripting.fun/v1/import_scripts?urls=abc",
      "https://sub.cdn.scripting.fun:443/import_scripts",
    ]
    for raw in allowedLinks {
      guard let url = URL(string: raw) else {
        XCTFail("Expected valid URL literal: \(raw)")
        continue
      }
      XCTAssertTrue(
        gbIsTrustedScriptingImportDeepLink(url),
        "Expected trusted scripting deep link to be allowed: \(raw)"
      )
    }

    let rejectedLinks = [
      "javascript://scripting.fun/import_scripts",
      "javascript:alert(1)",
      "ftp://scripting.fun/import_scripts",
      "file://scripting.fun/import_scripts",
      "data:text/html,scripting.fun/import_scripts",
      "scripting:import_scripts",
      "scripting://",
      "scripting://user:pass@import_scripts",
      "https://evil-scripting.fun/import_scripts",
      "https://scripting.fun.attacker.com/import_scripts",
      "https://sub.scripting.fun.evil.org/import_scripts",
      "https://.scripting.fun/import_scripts",
      "https://a..scripting.fun/import_scripts",
      "https://scripting.fun./import_scripts",
      "https://user:pass@scripting.fun/import_scripts",
      "https://@scripting.fun/import_scripts",
      "https://scripting.fun@attacker.com/import_scripts",
      "https://scripting.fun/other_path",
      "https://scripting.fun/other?q=import_scripts",
      "https://scripting.fun/other#import_scripts",
      "https://scripting.fun/import_scripts/../other",
      "grassbag://pair?host=127.0.0.1&port=3081",
    ]
    for raw in rejectedLinks {
      if let url = URL(string: raw) {
        XCTAssertFalse(
          gbIsTrustedScriptingImportDeepLink(url),
          "Expected untrusted/spoofed deep link to be rejected: \(raw)"
        )
      }
    }

    // Control characters & backslashes constructed via URLComponents / URL
    var badCtrlComps = URLComponents()
    badCtrlComps.scheme = "https"
    badCtrlComps.host = "scripting.fun"
    badCtrlComps.path = "/import_scripts"
    badCtrlComps.percentEncodedQuery = "a=1"
    if let validBase = badCtrlComps.url {
      XCTAssertTrue(gbIsTrustedScriptingImportDeepLink(validBase))
    }
    if let ctrlUrl = URL(string: "https://scripting.fun/import_scripts%00") {
      XCTAssertFalse(
        gbIsTrustedScriptingImportDeepLink(ctrlUrl),
        "Expected percent-encoded NUL control char URL to be rejected"
      )
    }
    if let crlfUrl = URL(string: "https://scripting.fun/import_scripts%0D%0A") {
      XCTAssertFalse(
        gbIsTrustedScriptingImportDeepLink(crlfUrl),
        "Expected percent-encoded CRLF control char URL to be rejected"
      )
    }
    let literalControlUrls = [
      "scripting://import_scripts\r\nevil",
      "https://scripting.fun/import_scripts\n",
      "https://scripting.fun/import_scripts\u{0000}",
      "https://scripting.fun\\@attacker.com/import_scripts",
    ]
    for raw in literalControlUrls {
      let url = URL(dataRepresentation: Data(raw.utf8), relativeTo: nil)
      if let u = url {
        XCTAssertFalse(
          gbIsTrustedScriptingImportDeepLink(u),
          "Expected control-char/backslash URL to be rejected: \(raw)"
        )
      }
    }
  }

  func testIsSafeIncomingImportFileURLPositiveAndNegativeCases() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("r51_a1_incoming_file_\(UUID().uuidString)", isDirectory: true)
    let appContainer = root.appendingPathComponent("AppContainer", isDirectory: true)
    let docsDir = appContainer.appendingPathComponent("Documents", isDirectory: true)
    let inboxDir = docsDir.appendingPathComponent("Inbox", isDirectory: true)
    let inboxSubdir = inboxDir.appendingPathComponent("nested", isDirectory: true)
    let libraryDir = appContainer.appendingPathComponent("Library", isDirectory: true)
    let jsonStoreDir = libraryDir.appendingPathComponent("Application Support/json_store", isDirectory: true)
    let tmpDir = appContainer.appendingPathComponent("tmp", isDirectory: true)
    let bundleDir = root.appendingPathComponent("Runner.app", isDirectory: true)
    let externalDir = root.appendingPathComponent("ExternalProvider", isDirectory: true)

    for d in [inboxSubdir, jsonStoreDir, tmpDir, bundleDir, externalDir] {
      try fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    defer { try? fm.removeItem(at: root) }

    let inboxScript = inboxDir.appendingPathComponent("demo.scripting")
    let inboxNestedTsx = inboxSubdir.appendingPathComponent("widget.tsx")
    let docsPrivateJs = docsDir.appendingPathComponent("private_notes.js")
    let librarySecretJs = jsonStoreDir.appendingPathComponent("vault.js")
    let tmpSecretJs = tmpDir.appendingPathComponent("ephemeral.js")
    let bundleJs = bundleDir.appendingPathComponent("embedded.js")
    let externalScript = externalDir.appendingPathComponent("shared.scripting")

    for f in [inboxScript, inboxNestedTsx, docsPrivateJs, librarySecretJs, tmpSecretJs, bundleJs, externalScript] {
      try Data("console.log('ok');".utf8).write(to: f)
    }

    // Symlink escape attempts & special files
    let inboxSymlinkToLibrary = inboxDir.appendingPathComponent("escape_lib.js")
    try fm.createSymbolicLink(at: inboxSymlinkToLibrary, withDestinationURL: librarySecretJs)

    let inboxSymlinkToInbox = inboxDir.appendingPathComponent("link_in_inbox.js")
    try fm.createSymbolicLink(at: inboxSymlinkToInbox, withDestinationURL: inboxScript)

    let inboxDirSymlinkToLibrary = inboxDir.appendingPathComponent("lib_link")
    try fm.createSymbolicLink(at: inboxDirSymlinkToLibrary, withDestinationURL: jsonStoreDir)
    let escapedViaDirSymlink = inboxDirSymlinkToLibrary.appendingPathComponent("vault.js")

    let externalSymlinkToBundle = externalDir.appendingPathComponent("escape_bundle.js")
    try fm.createSymbolicLink(at: externalSymlinkToBundle, withDestinationURL: bundleJs)

    let missingInInbox = inboxDir.appendingPathComponent("missing.js")
    let brokenSymlink = inboxDir.appendingPathComponent("broken.js")
    try fm.createSymbolicLink(at: brokenSymlink, withDestinationURL: missingInInbox)

    let fifoInInbox = inboxDir.appendingPathComponent("pipe.js")
    XCTAssertEqual(fifoInInbox.path.withCString { mkfifo($0, 0o600) }, 0)

    let forbiddenRoots = [libraryDir, bundleDir, tmpDir]

    // Positive cases
    XCTAssertTrue(
      gbIsSafeIncomingImportFileURL(
        inboxScript,
        hasSecurityScopeAccess: false,
        documentsInboxDirectory: inboxDir,
        forbiddenPrivateRoots: forbiddenRoots,
        appContainerRoot: appContainer
      ),
      "Regular file in Documents/Inbox must be allowed without security-scoped access"
    )
    XCTAssertTrue(
      gbIsSafeIncomingImportFileURL(
        inboxNestedTsx,
        hasSecurityScopeAccess: false,
        documentsInboxDirectory: inboxDir,
        forbiddenPrivateRoots: forbiddenRoots,
        appContainerRoot: appContainer
      ),
      "Nested regular file in Documents/Inbox must be allowed"
    )
    XCTAssertTrue(
      gbIsSafeIncomingImportFileURL(
        externalScript,
        hasSecurityScopeAccess: true,
        documentsInboxDirectory: inboxDir,
        forbiddenPrivateRoots: forbiddenRoots,
        appContainerRoot: appContainer
      ),
      "External regular file with security-scoped access must be allowed"
    )

    // Negative cases
    let alwaysRejected: [(URL, String)] = [
      (librarySecretJs, "Library/ private file"),
      (bundleJs, "Bundle.main private file"),
      (tmpSecretJs, "App tmp/ private file"),
      (docsPrivateJs, "Documents/ file outside Inbox"),
      (inboxSymlinkToLibrary, "Inbox leaf symlink pointing to Library/"),
      (inboxSymlinkToInbox, "Inbox leaf symlink"),
      (escapedViaDirSymlink, "Inbox directory symlink escaping to Library/"),
      (externalSymlinkToBundle, "External symlink pointing to Bundle.main"),
      (inboxDir, "Directory itself"),
      (missingInInbox, "Non-existent file"),
      (brokenSymlink, "Broken symlink"),
      (fifoInInbox, "FIFO special file"),
      (URL(string: "https://scripting.fun/a.js")!, "Non-file URL"),
      (URL(string: "file://evil.example/tmp/a.js")!, "Remote-host file URL"),
    ]
    for (candidate, label) in alwaysRejected {
      for scopeGranted in [false, true] {
        XCTAssertFalse(
          gbIsSafeIncomingImportFileURL(
            candidate,
            hasSecurityScopeAccess: scopeGranted,
            documentsInboxDirectory: inboxDir,
            forbiddenPrivateRoots: forbiddenRoots,
            appContainerRoot: appContainer
          ),
          "Expected \(label) to be rejected (hasSecurityScopeAccess=\(scopeGranted))"
        )
      }
    }

    // External regular file WITHOUT security-scoped access must be rejected
    XCTAssertFalse(
      gbIsSafeIncomingImportFileURL(
        externalScript,
        hasSecurityScopeAccess: false,
        documentsInboxDirectory: inboxDir,
        forbiddenPrivateRoots: forbiddenRoots,
        appContainerRoot: appContainer
      ),
      "External regular file without security-scoped access must be rejected"
    )
  }

  // MARK: - R52-A5: PDF MediaBox Sanitization, Audio Cache Cleanup & Protected shareFileIos Write

  func testSanitizeIosPdfPageBoxFallsBackOnMalformedRectsAndPreservesValidMediaBox() {
    let malformedRects: [(CGRect, String)] = [
      (.null, "CGRect.null"),
      (.zero, "CGRect.zero"),
      (.infinite, "CGRect.infinite"),
      (CGRect(x: CGFloat.nan, y: 0, width: 612, height: 792), "NaN origin.x"),
      (CGRect(x: 0, y: CGFloat.nan, width: 612, height: 792), "NaN origin.y"),
      (CGRect(x: CGFloat.infinity, y: 0, width: 612, height: 792), "+Inf origin.x"),
      (CGRect(x: 0, y: -CGFloat.infinity, width: 612, height: 792), "-Inf origin.y"),
      (CGRect(x: 0, y: 0, width: CGFloat.nan, height: 792), "NaN width"),
      (CGRect(x: 0, y: 0, width: 612, height: CGFloat.nan), "NaN height"),
      (CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 792), "+Inf width"),
      (CGRect(x: 0, y: 0, width: 612, height: CGFloat.infinity), "+Inf height"),
      (CGRect(x: 0, y: 0, width: -CGFloat.infinity, height: 792), "-Inf width"),
      (CGRect(x: 0, y: 0, width: 612, height: -CGFloat.infinity), "-Inf height"),
      (CGRect(x: 0, y: 0, width: -612, height: 792), "Negative width"),
      (CGRect(x: 0, y: 0, width: 612, height: -792), "Negative height"),
      (CGRect(x: 10, y: 20, width: -100, height: -200), "Negative width & height"),
      (CGRect(x: 0, y: 0, width: 0, height: 792), "Zero width"),
      (CGRect(x: 0, y: 0, width: 612, height: 0), "Zero height"),
      (CGRect(x: 0, y: 0, width: 1_000_001, height: 792), "Oversized width > 1_000_000"),
      (CGRect(x: 0, y: 0, width: 612, height: 1_000_001), "Oversized height > 1_000_000"),
      (CGRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 792), "greatestFiniteMagnitude width"),
      (CGRect(x: 0, y: 0, width: 612, height: CGFloat.greatestFiniteMagnitude), "greatestFiniteMagnitude height"),
      (CGRect(x: CGFloat.greatestFiniteMagnitude, y: 0, width: 612, height: 792), "Overflow maxX"),
    ]

    for (rawRect, label) in malformedRects {
      let box = gbSanitizeIosPdfPageBox(rawRect)
      XCTAssertEqual(box, gbIosPdfFallbackPageBox, "Expected fallback 612x792 for \(label)")
      let pageW = max(1, Int(box.width.rounded()))
      let pageH = max(1, Int(box.height.rounded()))
      XCTAssertEqual(pageW, 612, "Expected safe Int width 612 for \(label)")
      XCTAssertEqual(pageH, 792, "Expected safe Int height 792 for \(label)")

      let (targetW, targetH) = gbComputePdfRenderSize(
        boxWidth: box.width,
        boxHeight: box.height,
        requestedWidth: 1200
      )
      XCTAssertGreaterThan(targetW, 0)
      XCTAssertGreaterThan(targetH, 0)
      let scaleX = CGFloat(targetW) / max(1.0, box.width)
      let scaleY = CGFloat(targetH) / max(1.0, box.height)
      XCTAssertTrue(scaleX.isFinite && scaleX > 0, "Expected finite positive scaleX for \(label)")
      XCTAssertTrue(scaleY.isFinite && scaleY > 0, "Expected finite positive scaleY for \(label)")
      XCTAssertTrue((-box.minX).isFinite && (-box.minY).isFinite, "Expected finite CTM translation for \(label)")
    }

    let validRects: [CGRect] = [
      CGRect(x: 0, y: 0, width: 595.28, height: 841.89),
      CGRect(x: 12.5, y: 24.0, width: 612, height: 792),
      CGRect(x: -50, y: -25, width: 400, height: 600),
      CGRect(x: 0, y: 0, width: 1_000_000, height: 1_000_000),
    ]
    for valid in validRects {
      let box = gbSanitizeIosPdfPageBox(valid)
      XCTAssertEqual(box, valid.standardized, "Valid MediaBox must be preserved: \(valid)")
      XCTAssertEqual(max(1, Int(box.width.rounded())), Int(valid.width.rounded()))
      XCTAssertEqual(max(1, Int(box.height.rounded())), Int(valid.height.rounded()))
    }
  }

  func testCleanupIosAudioTempDirectorySkipsActiveAndUnlinksInactiveAndSymlinksSafely() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("r52_a5_audio_cleanup_\(UUID().uuidString)", isDirectory: true)
    let audioCacheDir = root.appendingPathComponent("grassbag_audio_cache", isDirectory: true)
    let nestedSubdir = audioCacheDir.appendingPathComponent("nested_sub", isDirectory: true)
    let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
    let outsideNestedDir = outsideDir.appendingPathComponent("keep_dir", isDirectory: true)
    try fm.createDirectory(at: nestedSubdir, withIntermediateDirectories: true)
    try fm.createDirectory(at: outsideNestedDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    let activeAudio = audioCacheDir.appendingPathComponent("active_playing.mp3")
    let staleAudio1 = audioCacheDir.appendingPathComponent("stale_1.mp3")
    let staleAudio2 = audioCacheDir.appendingPathComponent("stale_2.wav")
    let nestedStale = nestedSubdir.appendingPathComponent("nested_stale.m4a")
    let outsideSecret = outsideDir.appendingPathComponent("outside_secret.txt")
    let outsideDirFile = outsideNestedDir.appendingPathComponent("keep_me.txt")

    let activePayload = Data("active-audio-bytes".utf8)
    let outsidePayload = Data("outside-must-survive".utf8)
    try activePayload.write(to: activeAudio)
    try Data("stale1".utf8).write(to: staleAudio1)
    try Data("stale2".utf8).write(to: staleAudio2)
    try Data("nested".utf8).write(to: nestedStale)
    try outsidePayload.write(to: outsideSecret)
    try outsidePayload.write(to: outsideDirFile)

    let linkToOutsideFile = audioCacheDir.appendingPathComponent("escape_file.mp3")
    let linkToOutsideDir = audioCacheDir.appendingPathComponent("escape_dir")
    let nestedLinkToOutsideFile = nestedSubdir.appendingPathComponent("nested_escape.mp3")
    let danglingLink = audioCacheDir.appendingPathComponent("dangling_audio.wav")
    try fm.createSymbolicLink(at: linkToOutsideFile, withDestinationURL: outsideSecret)
    try fm.createSymbolicLink(at: linkToOutsideDir, withDestinationURL: outsideNestedDir)
    try fm.createSymbolicLink(at: nestedLinkToOutsideFile, withDestinationURL: outsideSecret)
    try fm.createSymbolicLink(
      at: danglingLink,
      withDestinationURL: outsideDir.appendingPathComponent("does_not_exist.wav")
    )

    // Pass resolved active URL to ensure canonical path matching works across /var vs /private/var.
    let removed = gbCleanupIosAudioTempDirectory(
      audioTempDirectory: audioCacheDir,
      activeAudioFileURL: activeAudio.standardizedFileURL.resolvingSymlinksInPath()
    )
    XCTAssertGreaterThanOrEqual(removed, 7)

    // Active file must be preserved untouched.
    XCTAssertEqual(try Data(contentsOf: activeAudio), activePayload)

    // All inactive files, symlinks (including dangling), and emptied subdirectories must be unlinked.
    for removedURL in [staleAudio1, staleAudio2, nestedStale, nestedSubdir, linkToOutsideFile, linkToOutsideDir, danglingLink] {
      var st = stat()
      XCTAssertNotEqual(Darwin.lstat(removedURL.path, &st), 0, "Expected entry to be removed: \(removedURL.lastPathComponent)")
    }

    // External symlink targets must remain completely intact.
    XCTAssertEqual(try Data(contentsOf: outsideSecret), outsidePayload)
    XCTAssertEqual(try Data(contentsOf: outsideDirFile), outsidePayload)

    // If audioTempDirectory itself is a symlink to an external directory, cleanup must refuse to traverse it.
    let symlinkCacheDir = root.appendingPathComponent("symlink_audio_cache", isDirectory: true)
    try fm.createSymbolicLink(at: symlinkCacheDir, withDestinationURL: outsideNestedDir)
    XCTAssertEqual(gbCleanupIosAudioTempDirectory(audioTempDirectory: symlinkCacheDir, activeAudioFileURL: nil), 0)
    XCTAssertEqual(try Data(contentsOf: outsideDirFile), outsidePayload)

    // End-to-end check through GrassBagIosBridge.clearTempFiles with activeRemoteAudioTempURL.
    let ephemeralDir = root.appendingPathComponent("grassbag_ephemeral", isDirectory: true)
    try fm.createDirectory(at: ephemeralDir, withIntermediateDirectories: true)
    let ephemeralFile = ephemeralDir.appendingPathComponent("temp_share.txt")
    try Data("ephemeral".utf8).write(to: ephemeralFile)
    let extraInactiveAudio = audioCacheDir.appendingPathComponent("extra_stale.mp3")
    try Data("extra".utf8).write(to: extraInactiveAudio)

    let bridge = GrassBagIosBridge.shared
    bridge.stopAudioPlayerIos()
    let prevActive = bridge.activeRemoteAudioTempURL
    bridge.activeRemoteAudioTempURL = activeAudio
    defer {
      bridge.activeRemoteAudioTempURL = prevActive
      bridge.stopAudioPlayerIos()
    }
    bridge.clearTempFiles(ephemeralDirectory: ephemeralDir, audioTempDirectory: audioCacheDir)
    XCTAssertFalse(fm.fileExists(atPath: ephemeralDir.path), "clearTempFiles must remove grassbag_ephemeral")
    XCTAssertTrue(fm.fileExists(atPath: activeAudio.path), "clearTempFiles must keep activeRemoteAudioTempURL")
    XCTAssertFalse(fm.fileExists(atPath: extraInactiveAudio.path), "clearTempFiles must remove inactive audio cache files")
  }

  func testWriteProtectedShareFileEnforces0700And0600AndBlocksSymlinkTargets() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("r52_a5_share_\(UUID().uuidString)", isDirectory: true)
    let baseDir = root.appendingPathComponent("grassbag_ephemeral", isDirectory: true)
    let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
    try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. Writes share file under strict 0700 baseDir/shareDir and 0600 regular file with sanitized name.
    let payload = Data("sensitive-share-payload".utf8)
    let written = try gbWriteProtectedShareFile(
      data: payload,
      rawFilename: "../../secret_report\0.pdf",
      baseDirectory: baseDir,
      shareDirectoryName: "share-session-1"
    )
    XCTAssertEqual(written.fileURL.lastPathComponent, "secret_report.pdf")
    XCTAssertTrue(gbIsPathStrictlyInsideDirectory(candidateURL: written.fileURL, rootDirectoryURL: written.shareDir))

    var baseSt = stat()
    XCTAssertEqual(Darwin.lstat(baseDir.path, &baseSt), 0)
    XCTAssertEqual(baseSt.st_mode & S_IFMT, S_IFDIR)
    XCTAssertEqual(baseSt.st_mode & 0o777, 0o700)

    var shareDirSt = stat()
    XCTAssertEqual(Darwin.lstat(written.shareDir.path, &shareDirSt), 0)
    XCTAssertEqual(shareDirSt.st_mode & S_IFMT, S_IFDIR)
    XCTAssertEqual(shareDirSt.st_mode & 0o777, 0o700)

    var fileSt = stat()
    XCTAssertEqual(Darwin.lstat(written.fileURL.path, &fileSt), 0)
    XCTAssertEqual(fileSt.st_mode & S_IFMT, S_IFREG)
    XCTAssertEqual(fileSt.st_mode & 0o777, 0o600)
    XCTAssertEqual(try gbReadProtectedFile(at: written.fileURL), payload)
    XCTAssertEqual(try fm.contentsOfDirectory(atPath: written.shareDir.path), ["secret_report.pdf"])

    // 2. Tightens loose 0755 permissions on pre-existing base/share directories to 0700.
    XCTAssertEqual(Darwin.chmod(baseDir.path, 0o755), 0)
    XCTAssertEqual(Darwin.chmod(written.shareDir.path, 0o755), 0)
    let updatedPayload = Data("updated-payload".utf8)
    let overwritten = try gbWriteProtectedShareFile(
      data: updatedPayload,
      rawFilename: "secret_report.pdf",
      baseDirectory: baseDir,
      shareDirectoryName: "share-session-1"
    )
    XCTAssertEqual(Darwin.lstat(baseDir.path, &baseSt), 0)
    XCTAssertEqual(baseSt.st_mode & 0o777, 0o700)
    XCTAssertEqual(Darwin.lstat(overwritten.shareDir.path, &shareDirSt), 0)
    XCTAssertEqual(shareDirSt.st_mode & 0o777, 0o700)
    XCTAssertEqual(Darwin.lstat(overwritten.fileURL.path, &fileSt), 0)
    XCTAssertEqual(fileSt.st_mode & 0o777, 0o600)
    XCTAssertEqual(try gbReadProtectedFile(at: overwritten.fileURL), updatedPayload)

    // 3. Rejects overwriting an existing symlink destination (both live target and dangling symlink).
    let victimFile = outsideDir.appendingPathComponent("victim.txt")
    let victimOriginal = Data("victim-intact".utf8)
    try victimOriginal.write(to: victimFile)

    let symlinkFile = written.shareDir.appendingPathComponent("evil.txt")
    try fm.createSymbolicLink(at: symlinkFile, withDestinationURL: victimFile)
    XCTAssertThrowsError(
      try gbWriteProtectedShareFile(
        data: Data("pwned".utf8),
        rawFilename: "evil.txt",
        baseDirectory: baseDir,
        shareDirectoryName: "share-session-1"
      )
    ) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertEqual(try Data(contentsOf: victimFile), victimOriginal)

    let neverCreated = outsideDir.appendingPathComponent("never_created.txt")
    let danglingDest = written.shareDir.appendingPathComponent("dangling.txt")
    try fm.createSymbolicLink(at: danglingDest, withDestinationURL: neverCreated)
    XCTAssertThrowsError(
      try gbWriteProtectedShareFile(
        data: Data("pwned".utf8),
        rawFilename: "dangling.txt",
        baseDirectory: baseDir,
        shareDirectoryName: "share-session-1"
      )
    ) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertFalse(fm.fileExists(atPath: neverCreated.path))

    // 4. Rejects symlink shareDir and symlink baseDir without touching outsideDir.
    let symlinkShareDir = baseDir.appendingPathComponent("symlink-share", isDirectory: true)
    try fm.createSymbolicLink(at: symlinkShareDir, withDestinationURL: outsideDir)
    XCTAssertThrowsError(
      try gbWriteProtectedShareFile(
        data: Data("pwned".utf8),
        rawFilename: "escape.txt",
        baseDirectory: baseDir,
        shareDirectoryName: "symlink-share"
      )
    ) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertFalse(fm.fileExists(atPath: outsideDir.appendingPathComponent("escape.txt").path))

    let symlinkBaseDir = root.appendingPathComponent("symlink_ephemeral", isDirectory: true)
    try fm.createSymbolicLink(at: symlinkBaseDir, withDestinationURL: outsideDir)
    XCTAssertThrowsError(
      try gbWriteProtectedShareFile(
        data: Data("pwned".utf8),
        rawFilename: "escape2.txt",
        baseDirectory: symlinkBaseDir,
        shareDirectoryName: "child"
      )
    ) { err in
      XCTAssertEqual(err as? GbProtectedFileError, .symlinkNotAllowed)
    }
    XCTAssertFalse(fm.fileExists(atPath: outsideDir.appendingPathComponent("child").path))
  }

  // MARK: - R56-A2: Atomic Keychain Upsert & Ancestor Symlink Hardening

  func testKeychainAtomicUpsertUpdatesInPlacePreservesOnErrorAndRetriesDuplicate() {
    let service = "dev.grassbag.ios.test.vault"

    // 1. Existing key updates in-place without calling add or delete
    do {
      var store: [String: Data] = ["token": Data("old-val".utf8)]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "token",
        data: Data("new-val".utf8),
        updateItem: { query, attrs in
          ops.append("update")
          let q = query as NSDictionary
          let a = attrs as NSDictionary
          XCTAssertEqual(q[kSecClass] as? String, kSecClassGenericPassword as String)
          XCTAssertEqual(q[kSecAttrService] as? String, service)
          XCTAssertEqual(q[kSecAttrAccount] as? String, "token")
          XCTAssertNil(a[kSecClass])
          XCTAssertNotNil(a[kSecAttrAccessible])
          guard let key = q[kSecAttrAccount] as? String, store[key] != nil,
                let data = a[kSecValueData] as? Data else {
            return errSecItemNotFound
          }
          store[key] = data
          return errSecSuccess
        },
        addItem: { _ in
          ops.append("add")
          return errSecSuccess
        }
      )
      XCTAssertEqual(status, errSecSuccess)
      XCTAssertEqual(ops, ["update"])
      XCTAssertEqual(store["token"], Data("new-val".utf8))
    }

    // 2. Update failure (errSecInteractionNotAllowed) preserves existing credential
    do {
      let store: [String: Data] = ["token": Data("preserve-me".utf8)]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "token",
        data: Data("new-val".utf8),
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
      XCTAssertEqual(store["token"], Data("preserve-me".utf8))
    }

    // 3. Missing key falls through to add
    do {
      var store: [String: Data] = [:]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "fresh",
        data: Data("created".utf8),
        updateItem: { _, _ in
          ops.append("update")
          return errSecItemNotFound
        },
        addItem: { attrs in
          ops.append("add")
          let a = attrs as NSDictionary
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
      XCTAssertEqual(store["fresh"], Data("created".utf8))
    }

    // 4. Duplicate collision on add retries update and succeeds
    do {
      var store: [String: Data] = [:]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "race",
        data: Data("winner".utf8),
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
            store[key] = Data("peer".utf8)
          }
          return errSecDuplicateItem
        }
      )
      XCTAssertEqual(status, errSecSuccess)
      XCTAssertEqual(ops, ["update", "add", "update"])
      XCTAssertEqual(store["race"], Data("winner".utf8))
    }
  }

  func testEnsureProtectedDirectoryAndAtomicWriteBlockAncestorSymlinksAndSupportVarFolders() throws {
    XCTAssertEqual(gbNormalizeProtectedPath("/var/folders/x/y/T/app"), "/private/var/folders/x/y/T/app")
    XCTAssertEqual(gbNormalizeProtectedPath("/tmp/app/sub/"), "/private/tmp/app/sub")
    XCTAssertEqual(gbNormalizeProtectedPath("/etc/app"), "/private/etc/app")
    XCTAssertEqual(gbNormalizeProtectedPath("/var_other/app"), "/var_other/app")
    XCTAssertNil(gbNormalizeProtectedPath("/var/folders/x/../escape"))
    XCTAssertNil(gbNormalizeProtectedPath("relative/dir"))

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("r56_a2_ios_sym_\(UUID().uuidString)", isDirectory: true)
    let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
    let outsideSub = outsideDir.appendingPathComponent("existing", isDirectory: true)
    try fm.createDirectory(at: outsideSub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // Intermediate symlink ancestor (missing & existing child)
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

    let targetFile = nestedDir.appendingPathComponent("state.json")
    let payload = Data("{\"secure\":true}".utf8)
    try gbWriteProtectedFileAtomic(data: payload, to: targetFile)
    XCTAssertEqual(Darwin.lstat(targetFile.path, &st), 0)
    XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG)
    XCTAssertEqual(st.st_mode & 0o777, 0o600)
    XCTAssertEqual(try gbReadProtectedFile(at: targetFile), payload)
  }
}

private enum GbIosAudioMockAction {
  case respond(statusCode: Int, body: Data, headers: [String: String]?)
  case redirect(statusCode: Int, location: URL)
}

private final class GbIosAudioMockURLProtocol: URLProtocol {
  private static let lock = NSLock()
  private static var handler: ((URLRequest) -> GbIosAudioMockAction)?
  private static var requests: [URLRequest] = []

  private let stopLock = NSLock()
  private var stopped = false

  static func reset() {
    lock.lock()
    handler = nil
    requests.removeAll()
    lock.unlock()
  }

  static func setHandler(_ block: @escaping (URLRequest) -> GbIosAudioMockAction) {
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
    let currentHandler: ((URLRequest) -> GbIosAudioMockAction)?
    Self.lock.lock()
    Self.requests.append(request)
    currentHandler = Self.handler
    Self.lock.unlock()

    guard let url = request.url, let action = currentHandler?(request) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }

    switch action {
    case .respond(let statusCode, let body, let headers):
      stopLock.lock()
      let isStopped = stopped
      stopLock.unlock()
      guard !isStopped else { return }
      if let resp = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers) {
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
          client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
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
    }
  }

  override func stopLoading() {
    stopLock.lock()
    stopped = true
    stopLock.unlock()
  }
}

private final class GbIosLoopbackHttpServer {
  enum ServerError: Error { case socketFailed, bindFailed, listenFailed, getsocknameFailed }

  let port: UInt16
  private let listenFd: Int32
  private let lock = NSLock()
  private var stopped = false
  private var requests: [String] = []
  private let queue = DispatchQueue(label: "dev.grassbag.ios.test.loopback.http", qos: .userInitiated)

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
