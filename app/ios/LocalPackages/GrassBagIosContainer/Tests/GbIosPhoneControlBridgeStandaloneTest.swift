import Foundation

// Standalone offline verification harness for GbIosPhoneControlBridge pure core.
// Compile & run on macOS with:
//   xcrun swiftc -parse-as-library \
//     app/ios/LocalPackages/GrassBagIosContainer/Sources/GbIosPhoneControlBridge.swift \
//     app/ios/LocalPackages/GrassBagIosContainer/Tests/GbIosPhoneControlBridgeStandaloneTest.swift \
//     -o /tmp/ios_phone_control_test && /tmp/ios_phone_control_test

@main
struct GbIosPhoneControlBridgeStandaloneTests {
  static var passed = 0

  static func check(_ condition: Bool, _ message: String) {
    if !condition {
      fputs("FAIL: \(message)\n", stderr)
      exit(1)
    }
  }

  static func run(_ name: String, _ block: () throws -> Void) {
    do {
      try block()
      passed += 1
      print("PASS: \(name)")
    } catch {
      fputs("FAIL: \(name) -> \(error)\n", stderr)
      exit(1)
    }
  }

  static func main() {
    run("Shortcut URL strict percent-encoding prevents query injection") {
      let url = try GbIosShortcutUrlBuilder.build(
        name: "早安播报 & 日程=汇总",
        input: "a=1&input=clipboard&text=evil#frag"
      )
      check(url.scheme == "shortcuts", "scheme must be shortcuts")
      check(url.host == "run-shortcut", "host must be run-shortcut")
      let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let items = comps?.queryItems ?? []
      check(items.first(where: { $0.name == "name" })?.value == "早安播报 & 日程=汇总", "name decoded cleanly")
      check(items.first(where: { $0.name == "input" })?.value == "text", "input must be text")
      check(items.first(where: { $0.name == "text" })?.value == "a=1&input=clipboard&text=evil#frag", "payload preserved")
      check(!url.absoluteString.contains("&input=clipboard"), "raw injected param must be encoded")
    }

    run("Shortcut URL builder rejects empty/control/scheme inputs") {
      var threw = false
      do { _ = try GbIosShortcutUrlBuilder.build(name: "   ") } catch { threw = true }
      check(threw, "empty name must throw")

      threw = false
      do { _ = try GbIosShortcutUrlBuilder.build(name: "bad\nname") } catch { threw = true }
      check(threw, "newline in name must throw")

      threw = false
      do { _ = try GbIosShortcutUrlBuilder.build(name: "javascript://evil") } catch { threw = true }
      check(threw, "scheme prefix in name must throw")

      threw = false
      do { _ = try GbIosShortcutUrlBuilder.build(name: "ok", input: "nul\u{0000}byte") } catch { threw = true }
      check(threw, "NUL byte in input must throw")
    }

    run("DeepLinkValidator blocks dangerous and unlisted schemes fail-closed") {
      for bad in [
        "javascript:alert(1)",
        "file:///etc/passwd",
        "data:text/html,hi",
        "vbscript:msgbox(1)",
        "itms-services://?action=download-manifest",
        "evil-app://launch",
        "https://example.com/\nheader",
      ] {
        if case .allowed = GbIosDeepLinkValidator.validate(bad) {
          check(false, "Expected \(bad) to be blocked")
        }
      }
      if case .allowed(let okUrl) = GbIosDeepLinkValidator.validate("https://example.com/docs") {
        check(okUrl.host == "example.com", "https url allowed")
      } else {
        check(false, "https url should be allowed")
      }
      if case .allowed = GbIosDeepLinkValidator.validate("shortcuts://run-shortcut?name=Daily") {
        // ok
      } else {
        check(false, "valid shortcuts url should be allowed")
      }
      if case .allowed = GbIosDeepLinkValidator.validate("shortcuts://open-gallery") {
        check(false, "non-run-shortcut shortcuts url should be blocked")
      }
    }

    run("DisplayMetrics normalizes portrait and landscape coordinates") {
      let portrait = GbIosDisplayMetrics(logicalWidth: 390, logicalHeight: 844, scale: 3, orientation: "portrait")
      let p = portrait.normalizedToLogical(nx: 0.5, ny: 0.5)
      check(p.x == 195.0 && p.y == 422.0, "portrait center")
      check(portrait.physicalWidth == 1170.0 && portrait.physicalHeight == 2532.0, "portrait physical")

      let landscape = GbIosDisplayMetrics(logicalWidth: 390, logicalHeight: 844, scale: 3, orientation: "landscapeLeft")
      let l = landscape.normalizedToLogical(nx: 0.5, ny: 0.5)
      check(l.x == 422.0 && l.y == 195.0, "landscape center")
    }

    run("Shortcut URL encodes spaces as %20 and plus signs as %2B") {
      let url = try GbIosShortcutUrlBuilder.build(
        name: "My Morning Brief + News",
        input: "hello world+1&k=v#frag"
      )
      check(url.absoluteString.contains("name=My%20Morning%20Brief%20%2B%20News"), "name must encode space as %20 and + as %2B")
      check(url.absoluteString.contains("text=hello%20world%2B1%26k%3Dv%23frag"), "text must encode space as %20 and delimiters")
      check(!url.absoluteString.contains("+"), "encoded URL must not contain raw +")
    }

    run("CalendarAuthorizationState splits writeOnly canRead=false vs canWrite=true") {
      let writeOnly = GbIosCalendarAuthorizationState.fromStatusName("writeOnly")
      check(writeOnly.statusName == "writeOnly", "statusName should be writeOnly")
      check(writeOnly.canRead == false, "writeOnly must not grant read access")
      check(writeOnly.canWrite == true, "writeOnly must grant write access")
      check(writeOnly.authorized == true, "backward-compatible authorized stays true for writeOnly")
      check(writeOnly.guidance.contains("完全访问"), "writeOnly guidance should mention full access")
      let dict = writeOnly.toStatusDictionary()
      check((dict["canRead"] as? Bool) == false, "status dict canRead=false")
      check((dict["canWrite"] as? Bool) == true, "status dict canWrite=true")
      check((dict["authorized"] as? Bool) == true, "status dict authorized=true")

      for full in ["fullAccess", "authorized"] {
        let state = GbIosCalendarAuthorizationState.fromStatusName(full)
        check(state.canRead == true && state.canWrite == true && state.authorized == true, "\(full) grants read+write")
      }

      for denied in ["denied", "restricted", "notDetermined", "unknown"] {
        let state = GbIosCalendarAuthorizationState.fromStatusName(denied)
        check(state.canRead == false && state.canWrite == false && state.authorized == false, "\(denied) grants neither read nor write")
      }
    }

    run("ThreadSafeOpenResultBox handles completion, timeout, and late callbacks without races") {
      let okBox = GbIosThreadSafeOpenResultBox()
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) {
        let won = okBox.complete(opened: true, errorMessage: nil)
        check(won, "first completion before timeout should settle box")
        let duplicate = okBox.complete(opened: false, errorMessage: "ignored")
        check(!duplicate, "second completion must be ignored")
      }
      let okOutcome = okBox.wait(timeoutSeconds: 1.0)
      check(okOutcome == .completed(opened: true, errorMessage: nil), "should receive completed(true)")

      let failBox = GbIosThreadSafeOpenResultBox()
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) {
        _ = failBox.complete(opened: false, errorMessage: "not installed")
      }
      let failOutcome = failBox.wait(timeoutSeconds: 1.0)
      check(failOutcome == .completed(opened: false, errorMessage: "not installed"), "should receive completed(false, msg)")

      let timeoutBox = GbIosThreadSafeOpenResultBox()
      let lateDone = DispatchSemaphore(value: 0)
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
        let wonAfterTimeout = timeoutBox.complete(opened: true, errorMessage: nil)
        check(!wonAfterTimeout, "late callback after timeout must not settle box")
        lateDone.signal()
      }
      let timedOut = timeoutBox.wait(timeoutSeconds: 0.01)
      check(timedOut == .timedOut, "should time out before late callback")
      check(lateDone.wait(timeout: .now() + 1.0) == .success, "late callback should finish cleanly")

      // Concurrent boundary race stress check
      let group = DispatchGroup()
      for _ in 0..<50 {
        let raceBox = GbIosThreadSafeOpenResultBox()
        group.enter()
        DispatchQueue.global().async {
          _ = raceBox.complete(opened: true, errorMessage: nil)
          group.leave()
        }
        let outcome = raceBox.wait(timeoutSeconds: 0.0001)
        check(
          outcome == .timedOut || outcome == .completed(opened: true, errorMessage: nil),
          "concurrent race must produce a single consistent outcome"
        )
      }
      check(group.wait(timeout: .now() + 2.0) == .success, "all concurrent race tasks completed")
    }

    print("ALL \(passed) GbIosPhoneControlBridge standalone tests passed!")
  }
}
