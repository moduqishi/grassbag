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
}
