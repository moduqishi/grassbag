// Standalone offline Apple native fixes test suite.
// Run with FlutterMacOS.framework built (after `cd app && flutter build macos --debug`):
//   FW=$(find app/build/macos/Build/Products/Debug -name "FlutterMacOS.framework" -type d | head -n 1)
//   FW_DIR=$(dirname "$FW")
//   xcrun swiftc -F "$FW_DIR" -framework FlutterMacOS -Xlinker -rpath -Xlinker "$FW_DIR" \
//     app/apple/GbSurfaceWire.swift app/apple/GbSurfaceFactory.swift app/apple/GbComposerFactory.swift \
//     app/apple/tests/AppleNativeFixesTest.swift -o /tmp/gb-apple-fixes-test && /tmp/gb-apple-fixes-test

import AppKit
import FlutterMacOS
import Foundation

// MARK: - Minimal Test Messenger (same protocol as MacSmoke)

private final class FixesTestMessenger: NSObject, FlutterBinaryMessenger {
  var handlers: [String: FlutterBinaryMessageHandler] = [:]
  private var connection: FlutterBinaryMessengerConnection = 0
  private var connections: [String: FlutterBinaryMessengerConnection] = [:]
  private let codec = FlutterStandardMethodCodec.sharedInstance()

  var events: [GBProps] = []

  func send(onChannel channel: String, message: Data?) {
    guard channel.hasPrefix(GBComposerFactory.name), let message else { return }
    let call = codec.decodeMethodCall(message)
    if let event = call.arguments as? GBProps { events.append(event) }
  }

  func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply?) {
    send(onChannel: channel, message: message)
    callback?(codec.encodeSuccessEnvelope(true))
  }

  func setMessageHandlerOnChannel(
    _ channel: String,
    binaryMessageHandler handler: FlutterBinaryMessageHandler?
  ) -> FlutterBinaryMessengerConnection {
    if let handler {
      handlers[channel] = handler
    } else {
      handlers.removeValue(forKey: channel)
    }
    connection += 1
    connections[channel] = connection
    return connection
  }

  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {
    guard let channel = connections.first(where: { $0.value == connection })?.key else { return }
    connections.removeValue(forKey: channel)
    handlers.removeValue(forKey: channel)
  }

  func call(_ channel: String, _ method: String, _ payload: GBProps = [:]) -> Any? {
    let call = FlutterMethodCall(methodName: method, arguments: payload)
    var response: Any?
    handlers[channel]?(codec.encode(call)) { result in
      if let result = result { response = self.codec.decodeEnvelope(result) }
    }
    return response
  }
}

// MARK: - Pure Logic Mirrors for iOS Bridge Algorithms (Cross-platform Foundation)

private func testRunOnMainSync<T>(_ block: () -> T) -> T {
  if Thread.isMainThread {
    return block()
  }
  return DispatchQueue.main.sync(execute: block)
}

private func testComputePdfRenderSize(
  boxWidth: CGFloat,
  boxHeight: CGFloat,
  requestedWidth: Int,
  maxDimension: Int = 4096,
  maxPixels: Int = 16_000_000
) -> (width: Int, height: Int) {
  let safeBoxW = (boxWidth.isFinite && boxWidth > 0) ? Double(boxWidth) : 612.0
  let safeBoxH = (boxHeight.isFinite && boxHeight > 0) ? Double(boxHeight) : 792.0
  let aspect = safeBoxH / safeBoxW
  let clampedDim = max(1, maxDimension)
  let clampedPixels = max(1, maxPixels)
  let reqW = max(120, min(clampedDim, requestedWidth))

  var w = Double(reqW)
  var h = w * aspect
  if !h.isFinite || h <= 0 {
    h = Double(reqW) * 1.414
  }
  if h > Double(clampedDim) {
    let scale = Double(clampedDim) / h
    w *= scale
    h = Double(clampedDim)
  }
  if w > Double(clampedDim) {
    let scale = Double(clampedDim) / w
    h *= scale
    w = Double(clampedDim)
  }
  let area = w * h
  if area > Double(clampedPixels) {
    let scale = sqrt(Double(clampedPixels) / area)
    w *= scale
    h *= scale
  }
  var targetW = max(1, min(clampedDim, Int(w.rounded())))
  var targetH = max(1, min(clampedDim, Int(h.rounded())))
  while Int64(targetW) * Int64(targetH) > Int64(clampedPixels) {
    if targetW >= targetH && targetW > 1 {
      targetW -= 1
    } else if targetH > 1 {
      targetH -= 1
    } else {
      break
    }
  }
  return (targetW, targetH)
}

private struct PdfLruCache<Value> {
  let maxDocs: Int
  var docs: [String: Value] = [:]
  var order: [String] = []

  mutating func insert(_ id: String, value: Value) {
    docs[id] = value
    order.removeAll { $0 == id }
    order.append(id)
    while order.count > maxDocs {
      let evicted = order.removeFirst()
      docs.removeValue(forKey: evicted)
    }
  }

  mutating func get(_ id: String) -> Value? {
    guard let val = docs[id] else { return nil }
    order.removeAll { $0 == id }
    order.append(id)
    return val
  }

  mutating func removeAll() {
    docs.removeAll()
    order.removeAll()
  }
}

private func testSanitizeShareFilename(_ rawName: String?) -> String {
  guard let raw = rawName, !raw.isEmpty else { return "export.bin" }
  let cleaned = raw
    .replacingOccurrences(of: "\0", with: "")
    .replacingOccurrences(of: "\\", with: "/")
  let candidate = (cleaned as NSString).lastPathComponent
    .trimmingCharacters(in: .whitespacesAndNewlines)
  let filteredScalars = candidate.unicodeScalars.filter { scalar in
    !CharacterSet.controlCharacters.contains(scalar) && scalar != "/" && scalar != "\\"
  }
  let safe = String(String.UnicodeScalarView(filteredScalars))
    .trimmingCharacters(in: .whitespacesAndNewlines)
  if safe.isEmpty || safe == "." || safe == ".." || safe.allSatisfy({ $0 == "." }) {
    return "export.bin"
  }
  if safe.count > 180 {
    let ns = safe as NSString
    let ext = ns.pathExtension
    if !ext.isEmpty && ext.count <= 16 {
      let stemMax = max(1, 180 - ext.count - 1)
      let stem = String(ns.deletingPathExtension.prefix(stemMax))
      if !stem.isEmpty && stem != "." && stem != ".." {
        return "\(stem).\(ext)"
      }
    }
    return String(safe.prefix(180))
  }
  return safe
}

private func testIsPathStrictlyInsideDirectory(candidateURL: URL, rootDirectoryURL: URL) -> Bool {
  let rootPath = rootDirectoryURL.standardizedFileURL.resolvingSymlinksInPath().path
  let candPath = candidateURL.standardizedFileURL.resolvingSymlinksInPath().path
  guard !rootPath.isEmpty, !candPath.isEmpty, candPath != rootPath else { return false }
  let rootPrefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
  return candPath.hasPrefix(rootPrefix)
}

private func testCookieMatches(
  domain: String,
  path: String,
  isSecure: Bool,
  expiresDate: Date?,
  requestHost: String,
  requestPath: String,
  requestScheme: String,
  now: Date
) -> Bool {
  if let expires = expiresDate, expires <= now {
    return false
  }
  if isSecure && requestScheme.lowercased() != "https" {
    return false
  }
  let host = requestHost.lowercased()
  let dom = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
  guard !host.isEmpty, !dom.isEmpty, host == dom || host.hasSuffix(".\(dom)") else {
    return false
  }
  let reqPath = requestPath.isEmpty ? "/" : requestPath
  let cookiePath = path.isEmpty ? "/" : path
  if reqPath == cookiePath {
    return true
  }
  guard reqPath.hasPrefix(cookiePath) else {
    return false
  }
  if cookiePath.hasSuffix("/") {
    return true
  }
  return reqPath[cookiePath.endIndex] == "/"
}

// MARK: - Test Runner

@main
private enum AppleNativeFixesTests {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)

    testRunOnMainSyncNoDeadlock()
    testPdfClampAndLru()
    testShareFilenameAndBackupPathConfinement()
    testRfc6265CookieFiltering()
    testSurfaceFactoryDeinitAndProgressClamp()
    testComposerSelectionAndPasteAndAsyncLayout()

    print("All Apple native P0/P1/P2 offline unit tests passed!")
  }

  private static func testRunOnMainSyncNoDeadlock() {
    precondition(Thread.isMainThread)
    // Calling from main thread must execute inline without deadlocking
    let inlineVal = testRunOnMainSync { Thread.isMainThread ? 42 : -1 }
    precondition(inlineVal == 42)

    // Calling from background thread must hop onto main thread safely
    let bgQueue = DispatchQueue(label: "test.bg")
    var bgExecutedOnMain = false
    let done = DispatchGroup()
    done.enter()
    bgQueue.async {
      bgExecutedOnMain = testRunOnMainSync { Thread.isMainThread }
      done.leave()
    }
    let deadline = Date().addingTimeInterval(2.0)
    while done.wait(timeout: .now()) == .timedOut {
      precondition(Date() < deadline, "runOnMainSync background dispatch timed out")
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(bgExecutedOnMain)
  }

  private static func testPdfClampAndLru() {
    // 1. Normal A4 page
    let normal = testComputePdfRenderSize(boxWidth: 612, boxHeight: 792, requestedWidth: 1200)
    precondition(normal.width == 1200 && normal.height == 1553)
    precondition(normal.width <= 4096 && normal.height <= 4096)
    precondition(Int64(normal.width) * Int64(normal.height) <= 16_000_000)

    // 2. Ultra-tall strip (Jetsam OOM trigger in old code: 100x50000 -> 600,000px height!)
    let tall = testComputePdfRenderSize(boxWidth: 100, boxHeight: 50000, requestedWidth: 1200)
    precondition(tall.height <= 4096 && tall.width >= 1 && tall.width <= 4096)
    precondition(Int64(tall.width) * Int64(tall.height) <= 16_000_000)
    precondition(tall.height == 4096 && tall.width <= 12)

    // 3. Large square requesting 4096 -> clamped to <= 16_000_000 pixels (4000x4000)
    let square = testComputePdfRenderSize(boxWidth: 1000, boxHeight: 1000, requestedWidth: 4096)
    precondition(square.width <= 4096 && square.height <= 4096)
    precondition(Int64(square.width) * Int64(square.height) <= 16_000_000)
    precondition(square.width == 4000 && square.height == 4000)

    // 4. Ultra-wide strip
    let wide = testComputePdfRenderSize(boxWidth: 50000, boxHeight: 100, requestedWidth: 4096)
    precondition(wide.width <= 4096 && wide.height >= 1 && wide.height <= 4096)
    precondition(Int64(wide.width) * Int64(wide.height) <= 16_000_000)

    // 5. NaN / zero box dimensions fall back safely
    let invalid = testComputePdfRenderSize(boxWidth: .nan, boxHeight: 0, requestedWidth: 50)
    precondition(invalid.width == 120 && invalid.height > 0 && invalid.height <= 4096)

    // 6. LRU cache eviction cap (8 docs)
    var cache = PdfLruCache<Int>(maxDocs: 8)
    for i in 1...8 { cache.insert("doc-\(i)", value: i) }
    precondition(cache.docs.count == 8)
    // Touch doc-1 so doc-2 becomes LRU
    precondition(cache.get("doc-1") == 1)
    cache.insert("doc-9", value: 9)
    precondition(cache.docs.count == 8)
    precondition(cache.docs["doc-1"] == 1)
    precondition(cache.docs["doc-2"] == nil)
    precondition(cache.docs["doc-9"] == 9)
    cache.removeAll()
    precondition(cache.docs.isEmpty && cache.order.isEmpty)
  }

  private static func testShareFilenameAndBackupPathConfinement() {
    precondition(testSanitizeShareFilename(nil) == "export.bin")
    precondition(testSanitizeShareFilename("") == "export.bin")
    precondition(testSanitizeShareFilename(".") == "export.bin")
    precondition(testSanitizeShareFilename("..") == "export.bin")
    precondition(testSanitizeShareFilename("...") == "export.bin")
    precondition(testSanitizeShareFilename("../../..") == "export.bin")
    precondition(testSanitizeShareFilename("..\\..\\..") == "export.bin")
    precondition(testSanitizeShareFilename("/etc/passwd") == "passwd")
    precondition(testSanitizeShareFilename("foo/bar/报告.pdf") == "报告.pdf")
    precondition(testSanitizeShareFilename("evil\0name.txt") == "evilname.txt")
    let longName = String(repeating: "a", count: 240) + ".gbag"
    let sanitizedLong = testSanitizeShareFilename(longName)
    precondition(sanitizedLong.count <= 180 && sanitizedLong.hasSuffix(".gbag"))

    // Real filesystem confinement test including symlink escape
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("gb_backup_test_\(UUID().uuidString)", isDirectory: true)
    let backups = base.appendingPathComponent("GrassBagBackups", isDirectory: true)
    let sibling = base.appendingPathComponent("GrassBagBackups2", isDirectory: true)
    let outsideFile = base.appendingPathComponent("secret.txt")
    let validBackup = backups.appendingPathComponent("GrassBag-iOS-Backup-1.gbag.enc")
    let siblingFile = sibling.appendingPathComponent("other.enc")
    let escapeLink = backups.appendingPathComponent("escape.enc")
    defer { try? fm.removeItem(at: base) }
    try! fm.createDirectory(at: backups, withIntermediateDirectories: true)
    try! fm.createDirectory(at: sibling, withIntermediateDirectories: true)
    try! Data("secret".utf8).write(to: outsideFile)
    try! Data("ok".utf8).write(to: validBackup)
    try! Data("sibling".utf8).write(to: siblingFile)
    try! fm.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)

    precondition(testIsPathStrictlyInsideDirectory(candidateURL: validBackup, rootDirectoryURL: backups))
    precondition(!testIsPathStrictlyInsideDirectory(candidateURL: backups, rootDirectoryURL: backups))
    precondition(!testIsPathStrictlyInsideDirectory(candidateURL: outsideFile, rootDirectoryURL: backups))
    precondition(!testIsPathStrictlyInsideDirectory(candidateURL: siblingFile, rootDirectoryURL: backups))
    precondition(!testIsPathStrictlyInsideDirectory(
      candidateURL: backups.appendingPathComponent("../secret.txt"),
      rootDirectoryURL: backups
    ))
    precondition(!testIsPathStrictlyInsideDirectory(candidateURL: escapeLink, rootDirectoryURL: backups))
  }

  private static func testRfc6265CookieFiltering() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let future = now.addingTimeInterval(3600)
    let past = now.addingTimeInterval(-10)

    // Valid exact match
    precondition(testCookieMatches(
      domain: "example.com", path: "/app", isSecure: true, expiresDate: future,
      requestHost: "example.com", requestPath: "/app", requestScheme: "https", now: now
    ))
    // Subdomain + child path
    precondition(testCookieMatches(
      domain: ".example.com", path: "/app", isSecure: true, expiresDate: nil,
      requestHost: "api.example.com", requestPath: "/app/v1", requestScheme: "https", now: now
    ))
    // Path boundary: /app must NOT match /apple!
    precondition(!testCookieMatches(
      domain: "example.com", path: "/app", isSecure: false, expiresDate: future,
      requestHost: "example.com", requestPath: "/apple", requestScheme: "https", now: now
    ))
    // Trailing slash path /app/ matches /app/x, not /app
    precondition(testCookieMatches(
      domain: "example.com", path: "/app/", isSecure: false, expiresDate: future,
      requestHost: "example.com", requestPath: "/app/x", requestScheme: "http", now: now
    ))
    precondition(!testCookieMatches(
      domain: "example.com", path: "/app/", isSecure: false, expiresDate: future,
      requestHost: "example.com", requestPath: "/app", requestScheme: "http", now: now
    ))
    // isSecure rejected on http
    precondition(!testCookieMatches(
      domain: "example.com", path: "/", isSecure: true, expiresDate: future,
      requestHost: "example.com", requestPath: "/", requestScheme: "http", now: now
    ))
    // Expired cookie rejected
    precondition(!testCookieMatches(
      domain: "example.com", path: "/", isSecure: false, expiresDate: past,
      requestHost: "example.com", requestPath: "/", requestScheme: "https", now: now
    ))
    // Wrong domain rejected
    precondition(!testCookieMatches(
      domain: "example.com", path: "/", isSecure: false, expiresDate: future,
      requestHost: "notexample.com", requestPath: "/", requestScheme: "https", now: now
    ))
  }

  @MainActor private static func testSurfaceFactoryDeinitAndProgressClamp() {
    let messenger = FixesTestMessenger()
    do {
      let factory = GBSurfaceFactory(messenger: messenger)
      precondition(messenger.handlers[GBSurfaceFactory.name] != nil)
      let view = factory.create(withViewIdentifier: 101, arguments: nil)
      view.frame = NSRect(x: 0, y: 0, width: 320, height: 480)
      let channel = GBSurfaceFactory.name + "/101"
      let progressNodes: [GBProps] = [
        ["id": "p_nan", "kind": "progress", "events": [], "children": [], "props": ["title": "NaN", "value": Double.nan]],
        ["id": "p_inf", "kind": "progress", "events": [], "children": [], "props": ["title": "Inf", "value": Double.infinity]],
        ["id": "p_neg", "kind": "progress", "events": [], "children": [], "props": ["title": "Neg", "value": -0.5]],
        ["id": "p_hi", "kind": "progress", "events": [], "children": [], "props": ["title": "High", "value": 2.5]],
        ["id": "p_ok", "kind": "progress", "events": [], "children": [], "props": ["title": "Mid", "value": 0.42]],
        ["id": "p_bool", "kind": "progress", "events": [], "children": [], "props": ["title": "Bool", "value": true]],
        ["id": "p_nil", "kind": "progress", "events": [], "children": [], "props": ["title": "Indeterminate"]],
      ]
      let page: GBProps = ["id": "root", "kind": "page", "events": [], "props": GBProps(), "children": progressNodes]
      let frameDict: GBProps = ["version": 1, "token": 7, "revision": 1, "ack": 0, "style": GBProps(), "tree": page]
      guard let parsed = GBFrame(frameDict, previous: nil) else {
        fatalError("Failed to parse progress test frame")
      }
      let kids = parsed.tree.children
      precondition(kids[0].clampedProgress() == nil)
      precondition(kids[1].clampedProgress() == nil)
      precondition(kids[2].clampedProgress() == 0.0)
      precondition(kids[3].clampedProgress() == 1.0)
      precondition(abs((kids[4].clampedProgress() ?? -1) - 0.42) < 0.0001)
      precondition(kids[5].clampedProgress() == nil)
      precondition(kids[6].clampedProgress() == nil)

      precondition(messenger.call(channel, "apply", frameDict) as? Bool == true)
      view.layoutSubtreeIfNeeded()
      _ = messenger.call(channel, "dispose")
      precondition(messenger.handlers[channel] == nil)
    }
    // GBSurfaceFactory deinit must clear probe handler!
    precondition(messenger.handlers[GBSurfaceFactory.name] == nil)
  }

  @MainActor private static func testComposerSelectionAndPasteAndAsyncLayout() {
    // 1. GBSelection negative length rejection
    precondition(GBSelection("hello", NSRange(location: 2, length: -1)) == nil)
    precondition(GBSelection("hello", NSRange(location: 0, length: -5)) == nil)
    precondition(GBSelection("hello", NSRange(location: NSNotFound, length: 0)) == nil)
    precondition(GBSelection("hello", NSRange(location: 2, length: 0), NSRange(location: 2, length: -1)) == nil)
    precondition(GBSelection("hello", NSRange(location: 2, length: 0), NSRange(location: NSNotFound, length: -1)) == nil)
    // Valid cases
    precondition(GBSelection("hello", NSRange(location: 2, length: 0), NSRange(location: NSNotFound, length: 0)) != nil)
    precondition(GBSelection("你🍰", NSRange(location: 3, length: 0), NSRange(location: 1, length: 2)) != nil)
    // Splitting surrogate pair must still be rejected
    precondition(GBSelection("你🍰", NSRange(location: 2, length: 0)) == nil)

    // 2. Paste routing policy
    // Pure text -> plain text paste (false)
    precondition(!gbShouldRoutePasteToBinaryAttachment(
      hasFileAttachment: false, hasImageAttachment: false, hasString: true, hasURL: false,
      stringPreview: { "hello world" }
    ))
    // Pure image -> binary paste (true)
    precondition(gbShouldRoutePasteToBinaryAttachment(
      hasFileAttachment: false, hasImageAttachment: true, hasString: false, hasURL: false,
      stringPreview: { nil }
    ))
    // Browser image + URL + string -> binary paste (true)
    precondition(gbShouldRoutePasteToBinaryAttachment(
      hasFileAttachment: false, hasImageAttachment: true, hasString: true, hasURL: true,
      stringPreview: { "https://example.com/pic.png" }
    ))
    // Finder file + filename string -> binary paste (true)
    precondition(gbShouldRoutePasteToBinaryAttachment(
      hasFileAttachment: true, hasImageAttachment: false, hasString: true, hasURL: false,
      stringPreview: { "report.pdf" }
    ))
    // Image + single-line auxiliary filename -> binary paste (true)
    precondition(gbShouldRoutePasteToBinaryAttachment(
      hasFileAttachment: false, hasImageAttachment: true, hasString: true, hasURL: false,
      stringPreview: { "IMG_001.PNG" }
    ))
    // Spreadsheet multi-line/tabbed cells + preview image without URL/file -> keep text paste (false)
    precondition(!gbShouldRoutePasteToBinaryAttachment(
      hasFileAttachment: false, hasImageAttachment: true, hasString: true, hasURL: false,
      stringPreview: { "col1\tcol2\n1\t2" }
    ))

    // 3. GBDesktopEditor.layout() must NOT synchronously re-enter wire.measure(height),
    //    instead coalescing onto the next runloop turn when geometry width changes.
    let messenger = FixesTestMessenger()
    let factory = GBComposerFactory(messenger: messenger)
    let channel = GBComposerFactory.name + "/99"
    let scroll = factory.create(withViewIdentifier: 99, arguments: nil) as! NSScrollView
    scroll.frame = NSRect(x: 0, y: 0, width: 320, height: 40)
    let style: GBProps = [
      "placeholder": "发消息", "lines": 6, "private": false, "send": true,
      "hardwareSend": true, "dark": false, "active": true, "font": 15.0,
      "textColor": 0xff101010, "accent": 0xff0044ff, "hintColor": 0xff3a4f61,
    ]
    let longText = String(repeating: "这是一段会自动换行的测试消息 ", count: 8)
    let compose: GBProps = [
      "version": 1, "token": 22, "epoch": 1, "style": style,
      "text": longText, "start": 0, "end": 0, "focus": false,
    ]
    precondition(messenger.call(channel, "apply", compose) as? Bool == true)
    let initialHeightCount = messenger.events.filter { $0["kind"] as? String == "height" }.count
    precondition(initialHeightCount >= 1)

    // Resize narrower -> layout() changes contentSize.width -> must NOT emit synchronously inside layout()
    scroll.frame = NSRect(x: 0, y: 0, width: 120, height: 40)
    scroll.layoutSubtreeIfNeeded()
    let duringLayoutCount = messenger.events.filter { $0["kind"] as? String == "height" }.count
    precondition(duringLayoutCount == initialHeightCount, "layout() must not synchronously emit height")

    // Drain main runloop once -> coalesced async measure emits updated height
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    let afterRunloopCount = messenger.events.filter { $0["kind"] as? String == "height" }.count
    precondition(afterRunloopCount == initialHeightCount + 1, "coalesced async height did not fire on next runloop")

    _ = messenger.call(channel, "dispose")
  }
}
