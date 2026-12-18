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

    print("ALL \(passed) GbIosPhoneControlBridge standalone tests passed!")
  }
}
