import Flutter
import GrassBagIosContainer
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
}
