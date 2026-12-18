import Flutter
import GrassBagIosContainer
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
#if DEBUG
@testable import Runner
#endif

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
}


// Runs with synthetic pixels and callbacks only. Do not link this fixture to
// camera authorization, the system picker, filesystem or the Photos library.
#if DEBUG
final class IosTemporaryCameraTests: XCTestCase {
  func testPixelsRotateWithoutRetainingSourceMetadata() throws {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let image = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 48), format: format).image { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
      UIColor.blue.setFill()
      context.fill(CGRect(x: 48, y: 0, width: 48, height: 48))
    }
    let original = NSMutableData()
    let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
      original as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
    ))
    CGImageDestinationAddImage(destination, try XCTUnwrap(image.cgImage), [
      kCGImagePropertyOrientation: 6,
      kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "SYNTHETIC_METADATA"],
      kCGImagePropertyGPSDictionary: [
        kCGImagePropertyGPSLatitude: 42.0, kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 17.0, kCGImagePropertyGPSLongitudeRef: "E",
      ],
    ] as CFDictionary)
    XCTAssertTrue(CGImageDestinationFinalize(destination))

    let bytes = try XCTUnwrap(IosTemporaryCameraJPEG.encode(original as Data))
    let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
    let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? NSDictionary)
    let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    XCTAssertEqual(decoded.width, 48)
    XCTAssertEqual(decoded.height, 96)
    XCTAssertTrue(properties[kCGImagePropertyOrientation] == nil ||
      (properties[kCGImagePropertyOrientation] as? Int) == 1)
    XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
    XCTAssertNil((properties[kCGImagePropertyExifDictionary] as? NSDictionary)?[kCGImagePropertyExifUserComment])
    XCTAssertNil(bytes.range(of: Data("SYNTHETIC_METADATA".utf8)))
    XCTAssertNil(IosTemporaryCameraJPEG.encode(Data([1, 2, 3])))
  }

  func testCancelBetweenQueuedDeliveryAndReplyDiscardsPixels() {
    let callback = expectation(description: "retired shot never replies")
    callback.isInverted = true
    let shot = IosTemporaryCameraShot { _ in callback.fulfill() }
    shot.receiveJPEG(Data([42]))
    shot.finish(success: true)
    shot.cancel()
    shot.receiveJPEG(Data([43]))
    shot.finish(success: true)
    XCTAssertFalse(shot.isPending)
    withExtendedLifetime(shot) { wait(for: [callback], timeout: 0.05) }
  }

  func testPhotoShotSettlesOnceAndIgnoresLateBytes() {
    let callback = expectation(description: "single private reply")
    callback.assertForOverFulfill = true
    let shot = IosTemporaryCameraShot { result in
      if case .photo(let bytes) = result {
        XCTAssertEqual(bytes, Data([42]))
      } else {
        XCTFail("Expected first synthetic photo")
      }
      callback.fulfill()
    }
    shot.receiveJPEG(Data([42]))
    shot.finish(success: true)
    shot.receiveJPEG(Data([43]))
    shot.finish(success: false)
    withExtendedLifetime(shot) { wait(for: [callback], timeout: 1) }
  }
}
// The clock intentionally can fire a cancelled delivery, as if the main
// queue already dequeued it. No UIKit presentation or camera is performed.
final class IosTemporaryCameraStartupTests: XCTestCase {
  private final class Harness {
    final class Job {
      let seconds: TimeInterval
      let fire: () -> Void
      var cancelled = false

      init(_ seconds: TimeInterval, _ fire: @escaping () -> Void) {
        self.seconds = seconds
        self.fire = fire
      }
    }

    var visibility: IosTemporaryCameraStartup.Scene = .active
    var presenterAccepts = true
    var presentations = 0
    var jobs: [Job] = []
    var outcomes: [IosTemporaryCameraStartup.Stop] = []

    lazy var startup = IosTemporaryCameraStartup(
      scene: { [unowned self] in self.visibility },
      present: { [unowned self] in
        self.presentations += 1
        return self.presenterAccepts
      },
      onStop: { [unowned self] in self.outcomes.append($0) },
      schedule: { [unowned self] seconds, action in
        let job = Job(seconds, action.run)
        self.jobs.append(job)
        return { job.cancelled = true }
      }
    )
  }

  func testSilentlyRefusedPresentationTimesOutAndLateAppearanceCannotStart() throws {
    let h = Harness()
    h.startup.authorizationCompleted(granted: true)
    XCTAssertEqual(h.presentations, 1)
    let timeout = try XCTUnwrap(h.jobs.first)
    XCTAssertEqual(timeout.seconds, 4)
    timeout.fire()
    XCTAssertTrue(timeout.cancelled)
    XCTAssertFalse(h.startup.cameraDidAppear(inOriginalScene: true))
    h.startup.authorizationCompleted(granted: true)
    timeout.fire()
    XCTAssertEqual(h.presentations, 1)
    XCTAssertEqual(h.outcomes, [.unavailable])
  }

  func testImmediatePresenterRefusalDoesNotLeavePendingDeadline() throws {
    let h = Harness()
    h.presenterAccepts = false
    h.startup.authorizationCompleted(granted: true)
    let timeout = try XCTUnwrap(h.jobs.first)
    XCTAssertTrue(timeout.cancelled)
    timeout.fire()
    XCTAssertEqual(h.outcomes, [.unavailable])
    XCTAssertFalse(h.startup.cameraDidAppear(inOriginalScene: true))
  }

  func testPermissionPromptDeactivationIsHarmlessAndLatePermissionAfterDepartureIsInert() {
    let old = Harness()
    old.startup.sceneWillDeactivate()
    XCTAssertTrue(old.outcomes.isEmpty)
    XCTAssertTrue(old.jobs.isEmpty)
    old.startup.sceneDidLeave()

    let replacement = Harness()
    replacement.startup.authorizationCompleted(granted: true)
    old.startup.authorizationCompleted(granted: true)
    old.startup.authorizationCompleted(granted: false)
    XCTAssertEqual(old.presentations, 0)
    XCTAssertEqual(old.outcomes, [.cancelled])
    XCTAssertEqual(replacement.presentations, 1)
    XCTAssertTrue(replacement.startup.cameraDidAppear(inOriginalScene: true))
    XCTAssertTrue(replacement.outcomes.isEmpty)
  }

  func testDeniedPermissionDoesNotAskPresenterOrSchedule() {
    let h = Harness()
    h.startup.authorizationCompleted(granted: false)
    h.startup.authorizationCompleted(granted: true)
    XCTAssertEqual(h.presentations, 0)
    XCTAssertTrue(h.jobs.isEmpty)
    XCTAssertEqual(h.outcomes, [.permissionDenied])
  }

  func testForegroundThenAppearanceDiscardOldTimersAndUseOwnedWindow() throws {
    let h = Harness()
    h.visibility = .awaitingForeground
    h.startup.authorizationCompleted(granted: true)
    XCTAssertEqual(h.presentations, 0)
    let old = try XCTUnwrap(h.jobs.first)
    XCTAssertEqual(old.seconds, 5)
    h.visibility = .active
    h.startup.sceneDidActivate()
    XCTAssertEqual(h.presentations, 1)
    XCTAssertTrue(old.cancelled)
    old.fire()
    let appearing = try XCTUnwrap(h.jobs.last)
    // A normal fullscreen presentation can remove the presenter's old view;
    // the appearance check is about the owned camera's window instead.
    h.visibility = .unavailable
    XCTAssertTrue(h.startup.cameraDidAppear(inOriginalScene: true))
    appearing.fire()
    XCTAssertTrue(h.outcomes.isEmpty)
    h.startup.sceneWillDeactivate()
    h.startup.sceneDidLeave()
    XCTAssertEqual(h.outcomes, [.cancelled])
  }

  func testWrongWindowAndRetiredOwnerCannotStartCamera() throws {
    let wrongWindow = Harness()
    wrongWindow.startup.authorizationCompleted(granted: true)
    XCTAssertFalse(wrongWindow.startup.cameraDidAppear(inOriginalScene: false))
    XCTAssertEqual(wrongWindow.outcomes, [.cancelled])

    let retired = Harness()
    retired.startup.authorizationCompleted(granted: true)
    let expired = try XCTUnwrap(retired.jobs.first)
    retired.startup.retire()
    XCTAssertFalse(retired.startup.cameraDidAppear(inOriginalScene: true))
    expired.fire()
    retired.startup.sceneDidLeave()
    XCTAssertTrue(retired.outcomes.isEmpty)
  }

  func testPermissionReturnWithoutForegroundEventuallyCancels() throws {
    let h = Harness()
    h.visibility = .awaitingForeground
    h.startup.authorizationCompleted(granted: true)
    let timeout = try XCTUnwrap(h.jobs.first)
    timeout.fire()
    h.visibility = .active
    h.startup.sceneDidActivate()
    XCTAssertEqual(h.presentations, 0)
    XCTAssertEqual(h.outcomes, [.cancelled])
  }
}
final class IosTemporaryCameraReplyTests: XCTestCase {
  func testSceneDismissalRevokesEncodedPhotoBeforeLateStopConfirmation() {
    var outcomes: [Any?] = []
    let result = IosTemporaryCameraReply(ticket: "old-ticket", result: { outcomes.append($0) })
    result.stage(.photo(Data([42])))
    XCTAssertTrue(outcomes.isEmpty)
    result.revoke()
    result.confirm(inOriginalScene: true)
    result.stage(.photo(Data([43])))
    XCTAssertEqual(outcomes.count, 1)
    XCTAssertNil(outcomes.first.flatMap { $0 })
  }

  func testOnlyConfirmedOriginalSceneReceivesOneMatchingTicket() throws {
    var responses: [Any?] = []
    let result = IosTemporaryCameraReply(ticket: "current-ticket", result: { responses.append($0) })
    result.stage(.photo(Data([42])))
    XCTAssertTrue(responses.isEmpty)
    result.confirm(inOriginalScene: true)
    result.confirm(inOriginalScene: true)
    XCTAssertEqual(responses.count, 1)
    let reply = try XCTUnwrap(responses.first.flatMap { $0 } as? [String: Any])
    XCTAssertEqual(reply["ticket"] as? String, "current-ticket")
    XCTAssertEqual((reply["bytes"] as? FlutterStandardTypedData)?.data, Data([42]))

    var rejected: [Any?] = []
    let displaced = IosTemporaryCameraReply(ticket: "wrong-scene", result: { rejected.append($0) })
    displaced.stage(.photo(Data([43])))
    displaced.confirm(inOriginalScene: false)
    displaced.confirm(inOriginalScene: true)
    XCTAssertEqual(rejected.count, 1)
    XCTAssertNil(rejected.first.flatMap { $0 })
  }
}
// These tests drive exactly the two acknowledgements used by the private
// coordinator. A fake presenter can close even when fake stop never answers.
final class IosTemporaryCameraTeardownTests: XCTestCase {
  private final class Harness {
    let ticket: String
    var calls: [String] = []
    var results: [Any?] = []
    var releases = 0
    var stop: (() -> Void)?
    var modal: (() -> Void)?

    init(_ ticket: String) { self.ticket = ticket }

    lazy var reply = IosTemporaryCameraReply(ticket: ticket, result: { [unowned self] in
      self.results.append($0)
    })

    lazy var teardown = IosTemporaryCameraTeardown { [unowned self] in
      self.releases += 1
      self.reply.confirm(inOriginalScene: true)
    }

    func begin() {
      teardown.begin(
        retireCapture: { action in
          calls.append("retire preview and queue stop")
          stop = action.run
        },
        dismissModal: { action in
          calls.append("dismiss owned modal immediately")
          modal = action.run
        }
      )
    }
  }

  func testModalCanReturnWithNoHardwareAcknowledgementAndKeepsLease() {
    let h = Harness("old")
    h.reply.stage(.cancelled)
    h.begin()
    XCTAssertEqual(h.calls, ["retire preview and queue stop", "dismiss owned modal immediately"])
    h.modal?() // The user is back in the chat; the backend never acknowledges.
    h.modal?()
    h.begin()
    XCTAssertEqual(h.calls.count, 2)
    XCTAssertEqual(h.releases, 0)
    XCTAssertEqual(h.results.count, 1)
    XCTAssertNil(h.results.first.flatMap { $0 })
  }

  func testLateStopAfterUiReturnAndTimeoutNeverReturnsBytesOrTouchesNextModal() throws {
    let old = Harness("old")
    old.reply.stage(.photo(Data([42])))
    old.begin()
    old.modal?()
    XCTAssertEqual(old.releases, 0)
    XCTAssertTrue(old.results.isEmpty)
    old.reply.revoke() // Unconfirmed teardown expires, so queued JPEG is gone.

    let delayedStop = try XCTUnwrap(old.stop)
    delayedStop()
    XCTAssertEqual(old.releases, 1)
    XCTAssertEqual(old.results.count, 1)
    XCTAssertNil(old.results.first.flatMap { $0 })

    let successor = Harness("new")
    successor.reply.stage(.photo(Data([43])))
    successor.begin()
    old.modal?()
    delayedStop()
    XCTAssertEqual(old.releases, 1)
    XCTAssertEqual(old.calls.count, 2)
    XCTAssertEqual(successor.calls.count, 2)
    XCTAssertEqual(successor.releases, 0)
    XCTAssertTrue(successor.results.isEmpty)
  }

  func testStopBeforeDismissalStillCannotDeliverAndFinalReceiptIsExactlyOnce() throws {
    let h = Harness("owned")
    h.reply.stage(.photo(Data([42])))
    h.begin()
    h.stop?()
    XCTAssertEqual(h.releases, 0)
    XCTAssertTrue(h.results.isEmpty)
    h.modal?()
    h.stop?()
    h.modal?()
    XCTAssertEqual(h.releases, 1)
    XCTAssertEqual(h.results.count, 1)
    let payload = try XCTUnwrap(h.results.first.flatMap { $0 } as? [String: Any])
    XCTAssertEqual(payload["ticket"] as? String, "owned")
    XCTAssertEqual((payload["bytes"] as? FlutterStandardTypedData)?.data, Data([42]))
  }

  func testOnlyTopOwnedModalCanDismissAndAnAlreadyAbsentModalNeedsNoAction() {
    let classify = IosTemporaryCameraTeardown.dismissal
    XCTAssertEqual(classify(true, true, true, false, false), .dismissSelf)
    XCTAssertEqual(classify(true, true, false, false, false), .wait)
    XCTAssertEqual(classify(true, true, true, true, false), .wait)
    XCTAssertEqual(classify(true, true, true, false, true), .wait)
    XCTAssertEqual(classify(false, true, false, false, false), .wait)
    XCTAssertEqual(classify(false, false, false, false, false), .gone)
  }
}
#endif
