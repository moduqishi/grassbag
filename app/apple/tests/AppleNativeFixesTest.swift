// Standalone offline Apple native fixes test suite.
// Run with FlutterMacOS.framework (from `app/build/macos/...` or Flutter SDK engine cache):
//   FW=$(find app/build/macos/Build/Products/Debug -name "FlutterMacOS.framework" -type d | head -n 1)
//   FW_DIR=$(dirname "$FW")
//   xcrun swiftc -F "$FW_DIR" -framework FlutterMacOS -Xlinker -rpath -Xlinker "$FW_DIR" \
//     app/apple/GbSurfaceWire.swift app/apple/GbSurfaceFactory.swift app/apple/GbComposerFactory.swift \
//     app/macos/Runner/GrassBagMacBridge.swift \
//     app/ios/LocalPackages/GrassBagIosContainer/Sources/IosLocalHttpServer.swift \
//     app/apple/tests/AppleNativeFixesTest.swift -o /tmp/gb-apple-fixes-test && /tmp/gb-apple-fixes-test

import AppKit
import FlutterMacOS
import Foundation
import Security

// MARK: - Minimal Test Messenger (same protocol as MacSmoke)

private final class FixesTestMessenger: NSObject, FlutterBinaryMessenger {
  var handlers: [String: FlutterBinaryMessageHandler] = [:]
  var clearedOnMainThread: [String: Bool] = [:]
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
      clearedOnMainThread[channel] = Thread.isMainThread
      handlers.removeValue(forKey: channel)
    }
    connection += 1
    connections[channel] = connection
    return connection
  }

  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {
    guard let channel = connections.first(where: { $0.value == connection })?.key else { return }
    clearedOnMainThread[channel] = Thread.isMainThread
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

// Mirrors IosRuntimeController.BackgroundTaskBox one-shot locking contract
private final class TestBackgroundTaskBox {
  private let lock = NSLock()
  private var taskId: Int = 0 // 0 == .invalid
  private var ended = false
  private let onEnd: (Int) -> Void

  init(onEnd: @escaping (Int) -> Void) {
    self.onEnd = onEnd
  }

  func assign(_ id: Int) {
    var immediateEnd = 0
    lock.lock()
    if ended {
      immediateEnd = id
    } else {
      taskId = id
    }
    lock.unlock()
    if immediateEnd != 0 {
      onEnd(immediateEnd)
    }
  }

  @discardableResult
  func takeForEnd() -> Int {
    lock.lock()
    defer { lock.unlock() }
    guard !ended else { return 0 }
    ended = true
    let id = taskId
    taskId = 0
    return id
  }

  func endOnce() {
    let id = takeForEnd()
    guard id != 0 else { return }
    onEnd(id)
  }
}

private enum TestBoundedFileReadResult {
  case ok(Data)
  case tooLarge(size: Int64, maxBytes: Int)
  case notRegularFile
  case unreadable(Error?)
}

private func testReadBoundedFileData(at url: URL, maxBytes: Int) -> TestBoundedFileReadResult {
  guard maxBytes > 0 else { return .tooLarge(size: 0, maxBytes: maxBytes) }
  let fm = FileManager.default
  let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL

  if let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]) {
    if values.isDirectory == true || values.isRegularFile == false {
      return .notRegularFile
    }
    if let fileSize = values.fileSize, Int64(fileSize) > Int64(maxBytes) {
      return .tooLarge(size: Int64(fileSize), maxBytes: maxBytes)
    }
  } else if let attrs = try? fm.attributesOfItem(atPath: resolvedURL.path) {
    if let fileType = attrs[.type] as? FileAttributeType, fileType != .typeRegular {
      return .notRegularFile
    }
    if let sizeNum = attrs[.size] as? NSNumber, sizeNum.int64Value > Int64(maxBytes) {
      return .tooLarge(size: sizeNum.int64Value, maxBytes: maxBytes)
    }
  }

  var st = stat()
  if stat(resolvedURL.path, &st) == 0 {
    let modeType = st.st_mode & S_IFMT
    if modeType != S_IFREG {
      return .notRegularFile
    }
    if Int64(st.st_size) > Int64(maxBytes) {
      return .tooLarge(size: Int64(st.st_size), maxBytes: maxBytes)
    }
  }

  do {
    let handle = try FileHandle(forReadingFrom: resolvedURL)
    defer { try? handle.close() }
    var buffer = Data()
    let chunkSize = 256 * 1024
    while true {
      let remaining = (maxBytes + 1) - buffer.count
      guard remaining > 0 else { break }
      let toRead = min(chunkSize, remaining)
      guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
        break
      }
      buffer.append(chunk)
      if buffer.count > maxBytes {
        return .tooLarge(size: Int64(buffer.count), maxBytes: maxBytes)
      }
    }
    return .ok(buffer)
  } catch {
    return .unreadable(error)
  }
}

private func testStripPathPrefix(_ path: String, prefixDir: String) -> String? {
  let cleanPrefix = prefixDir.count > 1 && prefixDir.hasSuffix("/")
    ? String(prefixDir.dropLast())
    : prefixDir
  if path == cleanPrefix { return "" }
  let prefixWithSlash = cleanPrefix.hasSuffix("/") ? cleanPrefix : (cleanPrefix + "/")
  guard path.hasPrefix(prefixWithSlash) else { return nil }
  return String(path.dropFirst(prefixWithSlash.count))
}

private func testCollectSafeBackupFiles(
  homeDir: URL,
  maxSingleFileBytes: Int = 16 * 1024 * 1024,
  maxTotalBytes: Int = 64 * 1024 * 1024
) -> (files: [String: Int], totalBytes: Int) {
  let fm = FileManager.default
  let canonicalHomeDir = homeDir.resolvingSymlinksInPath().standardizedFileURL.path
  var files: [String: Int] = [:]
  var totalBytes = 0
  guard let enumerator = fm.enumerator(
    at: homeDir,
    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
  ) else {
    return (files, totalBytes)
  }
  for case let fileURL as URL in enumerator {
    autoreleasepool {
      guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
            vals.isSymbolicLink == false,
            vals.isRegularFile == true else {
        return
      }
      var lst = stat()
      guard lstat(fileURL.path, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFREG else {
        return
      }
      let fileCanonPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
      guard let rel = testStripPathPrefix(fileCanonPath, prefixDir: canonicalHomeDir),
            !rel.isEmpty else {
        return
      }
      if rel == ".cache" || rel.hasPrefix(".cache/") || rel == "node_modules" || rel.hasPrefix("node_modules/") || rel.contains("/node_modules/") {
        return
      }
      let remaining = maxTotalBytes - totalBytes
      guard remaining >= 0 else { return }
      let size = vals.fileSize ?? Int(lst.st_size)
      guard size >= 0, size <= maxSingleFileBytes, size <= remaining else {
        return
      }
      totalBytes += size
      files[rel] = size
    }
  }
  return (files, totalBytes)
}

private func testValidateBackupArchiveForRead(
  path: String,
  backupsDir: URL,
  maxArchiveBytes: Int = 96 * 1024 * 1024
) -> Bool {
  guard !path.isEmpty, !path.contains("\0") else { return false }
  let candidateURL = URL(fileURLWithPath: path)
  if (try? candidateURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
    return false
  }
  var lst = stat()
  if lstat(candidateURL.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
    return false
  }
  let canonicalBackupsDir = backupsDir.resolvingSymlinksInPath().standardizedFileURL.path
  let canonicalCandidateURL = candidateURL.resolvingSymlinksInPath().standardizedFileURL
  guard let rel = testStripPathPrefix(canonicalCandidateURL.path, prefixDir: canonicalBackupsDir),
        !rel.isEmpty else {
    return false
  }
  guard let vals = try? canonicalCandidateURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
        vals.isSymbolicLink != true,
        vals.isRegularFile == true,
        let size = vals.fileSize,
        size >= 0,
        size <= maxArchiveBytes else {
    return false
  }
  return true
}

// MARK: - Test Runner

@main
private enum AppleNativeFixesTests {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)

    testRunOnMainSyncNoDeadlock()
    testBackgroundTaskBoxConcurrentOneShotEnd()
    testPdfClampAndLru()
    testShareFilenameAndBackupPathConfinement()
    testBackupExportAndReadSecurityAndLimits()
    testReadBoundedFileDataChunkedAndRejections()
    testRfc6265CookieFiltering()
    testOpenUrlSchemeAllowlist()
    testMacOsGbCookieMatchesProduction()
    testUtf8StreamDecoderAndReadyLineAcrossChunks()
    testSanitizeStoreKeyAndPathConfinement()
    testSafeChildProcessGroupGuard()
    testConstantTimeTokenCompareAndHttpServerStop()
    testSurfaceFactoryDeinitAndProgressClamp()
    testMainThreadSafeChannelTeardownAndSurfaceAppearanceSync()
    testComposerSelectionAndPasteAndAsyncLayout()
    testKeychainAtomicUpsertAndFallbackCleanup()
    testProtectedDirectoryAncestorSymlinkBlockingAndFchmod()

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

  private static func testBackgroundTaskBoxConcurrentOneShotEnd() {
    // 1. Concurrent expiration + finish across 16 threads must call end strictly once per task
    let countLock = NSLock()
    let concurrentQueue = DispatchQueue(label: "test.bgtask.race", attributes: .concurrent)
    for iter in 1...120 {
      var endCalls: [Int] = []
      let box = TestBackgroundTaskBox { endedId in
        countLock.lock()
        endCalls.append(endedId)
        countLock.unlock()
      }
      box.assign(iter)

      let group = DispatchGroup()
      for _ in 0..<16 {
        group.enter()
        concurrentQueue.async {
          box.endOnce()
          group.leave()
        }
      }
      precondition(group.wait(timeout: .now() + 5.0) == .success)
      countLock.lock()
      let snapshot = endCalls
      countLock.unlock()
      precondition(snapshot == [iter], "Expected strictly one endBackgroundTask call, got \(snapshot)")
    }

    // 2. endOnce() called before assign(id) immediately ends on assign and never double-ends
    var earlyEndCalls: [Int] = []
    let earlyBox = TestBackgroundTaskBox { earlyEndCalls.append($0) }
    earlyBox.endOnce()
    precondition(earlyEndCalls.isEmpty)
    earlyBox.assign(77)
    precondition(earlyEndCalls == [77])
    earlyBox.endOnce()
    precondition(earlyEndCalls == [77])

    // 3. Invalid ID (0) never triggers end handler
    var invalidCalls = 0
    let invalidBox = TestBackgroundTaskBox { _ in invalidCalls += 1 }
    invalidBox.assign(0)
    invalidBox.endOnce()
    precondition(invalidCalls == 0)
  }

  private static func testBackupExportAndReadSecurityAndLimits() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("gb_r5b3_backup_\(UUID().uuidString)", isDirectory: true)
    let home = root.appendingPathComponent("home", isDirectory: true)
    let sub = home.appendingPathComponent("workspace", isDirectory: true)
    let cache = home.appendingPathComponent(".cache", isDirectory: true)
    let outside = root.appendingPathComponent("outside", isDirectory: true)
    let backups = root.appendingPathComponent("GrassBagBackups", isDirectory: true)
    let siblingBackups = root.appendingPathComponent("GrassBagBackups2", isDirectory: true)
    defer { try? fm.removeItem(at: root) }

    try! fm.createDirectory(at: sub, withIntermediateDirectories: true)
    try! fm.createDirectory(at: cache, withIntermediateDirectories: true)
    try! fm.createDirectory(at: outside, withIntermediateDirectories: true)
    try! fm.createDirectory(at: backups, withIntermediateDirectories: true)
    try! fm.createDirectory(at: siblingBackups, withIntermediateDirectories: true)

    func createSparseFile(_ url: URL, size: Int64) {
      fm.createFile(atPath: url.path, contents: nil)
      let fd = open(url.path, O_WRONLY)
      precondition(fd >= 0)
      precondition(ftruncate(fd, off_t(size)) == 0)
      close(fd)
    }

    let okFile = sub.appendingPathComponent("note.txt")
    let cacheFile = cache.appendingPathComponent("skip.bin")
    let secretFile = outside.appendingPathComponent("preferences.plist")
    let escapeLink = home.appendingPathComponent("escape.plist")
    let internalLink = home.appendingPathComponent("internal_link.txt")
    let escapeDirLink = home.appendingPathComponent("outside_dir")
    let overSingleLimit = home.appendingPathComponent("huge_17mb.bin")

    try! Data("hello".utf8).write(to: okFile)
    try! Data("cached".utf8).write(to: cacheFile)
    try! Data("SECRET_TOKEN".utf8).write(to: secretFile)
    try! fm.createSymbolicLink(at: escapeLink, withDestinationURL: secretFile)
    try! fm.createSymbolicLink(at: internalLink, withDestinationURL: okFile)
    try! fm.createSymbolicLink(at: escapeDirLink, withDestinationURL: outside)
    createSparseFile(overSingleLimit, size: 16 * 1024 * 1024 + 1)

    // Symlink escapes, internal symlinks, caches, and >16MB files must all be rejected
    let scan1 = testCollectSafeBackupFiles(homeDir: home)
    precondition(scan1.files.keys.contains("workspace/note.txt"))
    precondition(!scan1.files.keys.contains("escape.plist"), "Symlink pointing outside home must be rejected")
    precondition(!scan1.files.keys.contains("internal_link.txt"), "Symlinks inside home must be rejected")
    precondition(!scan1.files.keys.contains("outside_dir/preferences.plist"), "Symlink directory escape must be rejected")
    precondition(!scan1.files.keys.contains(".cache/skip.bin"), "Cache directory must be excluded")
    precondition(!scan1.files.keys.contains("huge_17mb.bin"), "Single file > 16MB must be rejected")
    precondition(scan1.files.count == 1 && scan1.totalBytes == 5)

    // Cumulative total uncompressed limit (> 64 MB) must be enforced
    let budgetHome = root.appendingPathComponent("budget_home", isDirectory: true)
    try! fm.createDirectory(at: budgetHome, withIntermediateDirectories: true)
    for i in 1...5 {
      createSparseFile(budgetHome.appendingPathComponent("chunk_\(i).bin"), size: 15 * 1024 * 1024)
    }
    let scanBudget = testCollectSafeBackupFiles(homeDir: budgetHome)
    precondition(scanBudget.files.count == 4, "Expected 4x15MB=60MB accepted before 64MB cap, got \(scanBudget.files.count)")
    precondition(scanBudget.totalBytes == 60 * 1024 * 1024)
    precondition(scanBudget.totalBytes <= 64 * 1024 * 1024)

    // Preview/Restore archive confinement (strictly inside backupsDir & <= 96 MB)
    let validArchive = backups.appendingPathComponent("GrassBag-iOS-Backup-1.gbag.enc")
    let oversizedArchive = backups.appendingPathComponent("GrassBag-iOS-Backup-oversized.gbag.enc")
    let symlinkArchive = backups.appendingPathComponent("symlink.enc")
    let siblingArchive = siblingBackups.appendingPathComponent("other.enc")
    let subdirInBackups = backups.appendingPathComponent("subdir", isDirectory: true)
    try! Data("encrypted".utf8).write(to: validArchive)
    createSparseFile(oversizedArchive, size: 96 * 1024 * 1024 + 1)
    try! fm.createSymbolicLink(at: symlinkArchive, withDestinationURL: secretFile)
    try! Data("sibling".utf8).write(to: siblingArchive)
    try! fm.createDirectory(at: subdirInBackups, withIntermediateDirectories: true)

    precondition(testValidateBackupArchiveForRead(path: validArchive.path, backupsDir: backups))
    precondition(!testValidateBackupArchiveForRead(path: oversizedArchive.path, backupsDir: backups))
    precondition(!testValidateBackupArchiveForRead(path: symlinkArchive.path, backupsDir: backups))
    precondition(!testValidateBackupArchiveForRead(path: secretFile.path, backupsDir: backups))
    precondition(!testValidateBackupArchiveForRead(path: siblingArchive.path, backupsDir: backups))
    precondition(!testValidateBackupArchiveForRead(
      path: backups.appendingPathComponent("../outside/preferences.plist").path,
      backupsDir: backups
    ))
    precondition(!testValidateBackupArchiveForRead(path: subdirInBackups.path, backupsDir: backups))
    precondition(!testValidateBackupArchiveForRead(path: backups.path, backupsDir: backups))
  }

  private static func testReadBoundedFileDataChunkedAndRejections() {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("gb_r5b3_bounded_\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)

    // 1. Multi-chunk normal read (600 KB across 3 chunks of 256 KB)
    let chunkedFile = dir.appendingPathComponent("multi_chunk.bin")
    var expected = Data(count: 600 * 1024)
    for i in 0..<expected.count {
      expected[i] = UInt8((i * 31) & 0xFF)
    }
    try! expected.write(to: chunkedFile)
    switch testReadBoundedFileData(at: chunkedFile, maxBytes: 1024 * 1024) {
    case .ok(let actual):
      precondition(actual == expected, "Chunked bounded read data mismatch")
    default:
      fatalError("Expected .ok for 600 KB file within 1 MB bound")
    }

    // 2. Exact boundary match
    switch testReadBoundedFileData(at: chunkedFile, maxBytes: expected.count) {
    case .ok(let actual):
      precondition(actual.count == expected.count)
    default:
      fatalError("Expected .ok for exact boundary match")
    }

    // 3. Exceeds bound by 1 byte -> .tooLarge
    switch testReadBoundedFileData(at: chunkedFile, maxBytes: expected.count - 1) {
    case .tooLarge(let size, let maxBytes):
      precondition(size == Int64(expected.count) && maxBytes == expected.count - 1)
    default:
      fatalError("Expected .tooLarge when file exceeds bound by 1 byte")
    }

    // 4. Huge 64 MB sparse file rejected via pre-flight size check without OOM
    let hugeFile = dir.appendingPathComponent("proraw_64mb.dng")
    fm.createFile(atPath: hugeFile.path, contents: nil)
    let fd = open(hugeFile.path, O_WRONLY)
    precondition(fd >= 0 && ftruncate(fd, off_t(64 * 1024 * 1024)) == 0)
    close(fd)
    switch testReadBoundedFileData(at: hugeFile, maxBytes: 32 * 1024 * 1024) {
    case .tooLarge(let size, let maxBytes):
      precondition(size == 64 * 1024 * 1024 && maxBytes == 32 * 1024 * 1024)
    default:
      fatalError("Expected .tooLarge for 64 MB file with 32 MB cap")
    }

    // 5. Directory -> .notRegularFile
    switch testReadBoundedFileData(at: dir, maxBytes: 1024) {
    case .notRegularFile:
      break
    default:
      fatalError("Expected .notRegularFile for directory URL")
    }

    // 6. Missing file -> .unreadable
    switch testReadBoundedFileData(at: dir.appendingPathComponent("missing.bin"), maxBytes: 1024) {
    case .unreadable:
      break
    default:
      fatalError("Expected .unreadable for nonexistent file")
    }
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

  private static func testOpenUrlSchemeAllowlist() {
    // Allowed schemes (case-insensitive normalization)
    let allowedUrls = [
      "https://example.com",
      "https://example.com/path?a=1&b=2#frag",
      "HTTP://EXAMPLE.COM:8080/hello",
      "http://127.0.0.1:3080/status",
      "mailto:support@example.com",
      "mailto:",
      "MAILTO:User@Example.com?subject=Hi",
      "tel:+8613800138000",
      "tel:",
      "sms:+8613800138000",
    ]
    for raw in allowedUrls {
      switch gbValidateExternalOpenUrl(raw) {
      case .allowed(let url):
        precondition(url.scheme != nil && !url.scheme!.isEmpty, "Allowed URL must keep scheme: \(raw)")
      case .rejected(let reason):
        fatalError("Expected URL to be allowed: \(raw), but rejected: \(reason)")
      }
    }

    // Disallowed schemes, empty host, empty scheme, and control characters
    let blockedUrls: [String?] = [
      nil,
      "",
      "   ",
      "example.com/no-scheme",
      "://example.com",
      "file:///etc/passwd",
      "FILE:///System/Applications/Calculator.app",
      "smb://evil.local/share",
      "ssh://root@10.0.0.1",
      "afp://files.local/vol",
      "javascript:alert(1)",
      "JAVASCRIPT:void(0)",
      "data:text/html,<script>alert(1)</script>",
      "ftp://ftp.example.com/file.bin",
      "customscheme://open",
      "https://",
      "http://",
      "https:///only-path",
      "http://:8080/no-host",
      "https://?query=only",
      "https://example.com/a\r\nb",
      "https://example.com/a\nb",
      "https://example.com/a\0b",
      "https://example.com/\u{0007}bell",
      "mailto:user@example.com\nBcc:evil@example.com",
    ]
    for raw in blockedUrls {
      switch gbValidateExternalOpenUrl(raw) {
      case .allowed(let url):
        fatalError("Expected URL to be rejected: \(String(describing: raw)), got allowed: \(url)")
      case .rejected(let reason):
        precondition(!reason.isEmpty, "Rejection must carry a clear error message")
      }
    }
  }

  private static func testMacOsGbCookieMatchesProduction() {
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let future = now.addingTimeInterval(3600)
    let past = now.addingTimeInterval(-1)

    // 1. Valid exact domain + path + secure over https
    precondition(gbCookieMatches(
      domain: "example.com", path: "/admin", isSecure: true, expiresDate: future,
      requestHost: "example.com", requestPath: "/admin", requestScheme: "https", now: now
    ))
    // 2. Subdomain + nested path segment
    precondition(gbCookieMatches(
      domain: ".example.com", path: "/admin", isSecure: true, expiresDate: nil,
      requestHost: "sub.example.com", requestPath: "/admin/panel", requestScheme: "HTTPS", now: now
    ))
    // 3. Expired cookie rejected (including exact boundary expires == now)
    precondition(!gbCookieMatches(
      domain: "example.com", path: "/", isSecure: false, expiresDate: past,
      requestHost: "example.com", requestPath: "/", requestScheme: "https", now: now
    ))
    precondition(!gbCookieMatches(
      domain: "example.com", path: "/", isSecure: false, expiresDate: now,
      requestHost: "example.com", requestPath: "/", requestScheme: "https", now: now
    ))
    // 4. Secure cookie rejected on plaintext http
    precondition(!gbCookieMatches(
      domain: "example.com", path: "/", isSecure: true, expiresDate: future,
      requestHost: "example.com", requestPath: "/", requestScheme: "http", now: now
    ))
    // 5. Domain boundary: evil-example.com & empty host / empty domain rejected
    precondition(!gbCookieMatches(
      domain: "example.com", path: "/", isSecure: false, expiresDate: future,
      requestHost: "evil-example.com", requestPath: "/", requestScheme: "https", now: now
    ))
    precondition(!gbCookieMatches(
      domain: "", path: "/", isSecure: false, expiresDate: future,
      requestHost: "", requestPath: "/", requestScheme: "https", now: now
    ))
    precondition(!gbCookieMatches(
      domain: ".", path: "/", isSecure: false, expiresDate: future,
      requestHost: "example.com", requestPath: "/", requestScheme: "https", now: now
    ))
    precondition(!gbCookieMatches(
      domain: "example.com", path: "/", isSecure: false, expiresDate: future,
      requestHost: "", requestPath: "/", requestScheme: "https", now: now
    ))
    // 6. Path segment boundary: /admin must NOT leak to /administrator or /
    precondition(!gbCookieMatches(
      domain: "example.com", path: "/admin", isSecure: false, expiresDate: future,
      requestHost: "example.com", requestPath: "/administrator", requestScheme: "https", now: now
    ))
    precondition(!gbCookieMatches(
      domain: "example.com", path: "/admin", isSecure: false, expiresDate: future,
      requestHost: "example.com", requestPath: "/", requestScheme: "https", now: now
    ))
    precondition(gbCookieMatches(
      domain: "example.com", path: "/admin/", isSecure: false, expiresDate: future,
      requestHost: "example.com", requestPath: "/admin/users", requestScheme: "https", now: now
    ))
    precondition(!gbCookieMatches(
      domain: "example.com", path: "/admin/", isSecure: false, expiresDate: future,
      requestHost: "example.com", requestPath: "/admin", requestScheme: "https", now: now
    ))
  }

  private static func testUtf8StreamDecoderAndReadyLineAcrossChunks() {
    // 1. 3-byte Chinese characters split across every byte boundary (1-byte chunks & arbitrary cuts)
    let chineseSample = "你好世界！草袋子终端输出测试—中文无撕裂"
    let chineseBytes = Array(chineseSample.utf8)
    for chunkSize in [1, 2, 3, 4, 5, 7] {
      var decoder = GbUtf8StreamDecoder()
      var assembled = ""
      var offset = 0
      while offset < chineseBytes.count {
        let end = min(chineseBytes.count, offset + chunkSize)
        assembled += decoder.decode(Array(chineseBytes[offset..<end]))
        precondition(decoder.utf8Remainder.count <= 3, "UTF-8 remainder must never exceed 3 bytes")
        offset = end
      }
      assembled += decoder.flush()
      precondition(assembled == chineseSample, "Chinese chunkSize=\(chunkSize) mismatch: \(assembled)")
      precondition(!assembled.contains("\u{FFFD}"), "Must produce zero U+FFFD for valid Chinese chunks")
    }

    // 2. 4-byte Emoji & ZWJ sequences split byte-by-byte and across 2/3-byte boundaries
    let emojiSample = "🚀🎉🧪🔥👨‍👩‍👧‍👦中文+ASCII"
    let emojiBytes = Array(emojiSample.utf8)
    for chunkSize in [1, 2, 3, 4, 5] {
      var decoder = GbUtf8StreamDecoder()
      var assembled = ""
      var offset = 0
      while offset < emojiBytes.count {
        let end = min(emojiBytes.count, offset + chunkSize)
        assembled += decoder.decode(Array(emojiBytes[offset..<end]))
        precondition(decoder.utf8Remainder.count <= 3)
        offset = end
      }
      assembled += decoder.flush()
      precondition(assembled == emojiSample, "Emoji chunkSize=\(chunkSize) mismatch: \(assembled)")
      precondition(!assembled.contains("\u{FFFD}"), "Must produce zero U+FFFD for valid Emoji chunks")
    }

    // 3. Managed engine stdout split right inside a 4-byte emoji immediately before GRASSBAG_READY
    let engineOutput = "[boot] 引擎启动 🚀\nGRASSBAG_READY {\"url\":\"http://127.0.0.1:43210\",\"profile\":\"web\"}\n"
    let engineBytes = Array(engineOutput.utf8)
    // Locate the emoji lead byte 0xF0 and split right after 2 bytes of the 4-byte emoji
    let f0Idx = engineBytes.firstIndex(of: 0xF0)!
    let chunk1 = Data(engineBytes[0..<(f0Idx + 2)])
    let chunk2 = Data(engineBytes[(f0Idx + 2)...])
    var engDecoder = GbUtf8StreamDecoder()
    let part1 = engDecoder.decode(chunk1)
    precondition(engDecoder.utf8Remainder.count == 2)
    let part2 = engDecoder.decode(chunk2)
    precondition(engDecoder.utf8Remainder.isEmpty)
    let fullEngineText = part1 + part2 + engDecoder.flush()
    precondition(fullEngineText == engineOutput)
    precondition(fullEngineText.contains("GRASSBAG_READY {\"url\":\"http://127.0.0.1:43210\",\"profile\":\"web\"}"))

    // 4. Truly invalid UTF-8 bytes do not wedge remainder buffer or drop valid trailing text
    var invalidDecoder = GbUtf8StreamDecoder()
    let mixedInvalid: [UInt8] = [0xFF, 0xE0, 0x80, 0xED, 0xA0, 0x4F, 0x4B] // invalid + "OK"
    let decodedMixed = invalidDecoder.decode(mixedInvalid) + invalidDecoder.flush()
    precondition(invalidDecoder.utf8Remainder.isEmpty)
    precondition(decodedMixed.hasSuffix("OK"))
  }

  private static func testSanitizeStoreKeyAndPathConfinement() {
    let cases: [(raw: String, expectedNonEmpty: Bool)] = [
      ("settings", true),
      ("user_profile-v2.1", true),
      ("../secret", true),
      ("../../etc/passwd", true),
      ("..", true),
      ("...", true),
      (".", true),
      ("", true),
      (".hidden_key", true),
      ("...leading", true),
      ("dir/sub/file", true),
      ("dir\\sub\\file", true),
      ("a..b..c", true),
      ("evil\0key", true),
    ]

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("gb_r7s1_json_store_\(UUID().uuidString)", isDirectory: true)
    let storeDir = root.appendingPathComponent("json_store", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    try! fm.createDirectory(at: storeDir, withIntermediateDirectories: true)

    let canonicalStoreDir = storeDir.standardizedFileURL.resolvingSymlinksInPath().path
    let storePrefix = canonicalStoreDir.hasSuffix("/") ? canonicalStoreDir : (canonicalStoreDir + "/")

    for item in cases {
      let safe = gbSanitizeStoreKey(item.raw)
      precondition(!safe.isEmpty)
      precondition(!safe.contains(".."), "Sanitized key must not contain '..': \(safe)")
      precondition(!safe.hasPrefix("."), "Sanitized key must not start with '.': \(safe)")
      precondition(!safe.contains("/") && !safe.contains("\\"), "Sanitized key must not contain path separators: \(safe)")

      let resolved = gbResolveJsonStoreURL(name: item.raw, baseDirectory: storeDir)
      let resolvedPath = resolved.standardizedFileURL.resolvingSymlinksInPath().path
      precondition(
        resolvedPath != canonicalStoreDir && resolvedPath.hasPrefix(storePrefix),
        "Resolved JSON store path escaped base directory: \(resolvedPath) vs \(storePrefix)"
      )
      precondition(resolved.lastPathComponent.hasSuffix(".json"))
    }

    // Specific expected normalizations
    precondition(gbSanitizeStoreKey("") == "default")
    precondition(gbSanitizeStoreKey(".") == "default")
    precondition(gbSanitizeStoreKey(".hidden") == "hidden")
    precondition(gbSanitizeStoreKey("settings") == "settings")
  }

  private static func testSafeChildProcessGroupGuard() {
    // Same process group as parent -> MUST return nil to avoid killing parent!
    precondition(gbSafeChildProcessGroupToSignal(childPid: 200, childPgid: 100, parentPgid: 100) == nil)
    // Invalid / non-positive PIDs or PGIDs -> MUST return nil
    precondition(gbSafeChildProcessGroupToSignal(childPid: 0, childPgid: 200, parentPgid: 100) == nil)
    precondition(gbSafeChildProcessGroupToSignal(childPid: 200, childPgid: -1, parentPgid: 100) == nil)
    precondition(gbSafeChildProcessGroupToSignal(childPid: 200, childPgid: 200, parentPgid: 0) == nil)
    // Distinct dedicated child process group -> safe to signal
    precondition(gbSafeChildProcessGroupToSignal(childPid: 200, childPgid: 200, parentPgid: 100) == 200)
  }

  private static func testConstantTimeTokenCompareAndHttpServerStop() {
    // 1. Constant-time comparison correctness
    precondition(IosLocalHttpServer.constantTimeEqual("", ""))
    precondition(IosLocalHttpServer.constantTimeEqual("Bearer secret-token-123", "Bearer secret-token-123"))
    precondition(!IosLocalHttpServer.constantTimeEqual("Bearer secret-token-123", "Bearer secret-token-124"))
    precondition(!IosLocalHttpServer.constantTimeEqual("Bearer secret-token-123", "bearer secret-token-123"))
    precondition(!IosLocalHttpServer.constantTimeEqual("Bearer secret-token-123", "Bearer secret-token-12"))
    precondition(!IosLocalHttpServer.constantTimeEqual("Bearer secret-token-12", "Bearer secret-token-123"))
    precondition(!IosLocalHttpServer.constantTimeEqual("", "Bearer secret-token-123"))
    precondition(!IosLocalHttpServer.constantTimeEqual("Bearer secret-token-123", ""))
    precondition(IosLocalHttpServer.constantTimeEqual("令牌-🚀", "令牌-🚀"))
    precondition(!IosLocalHttpServer.constantTimeEqual("令牌-🚀", "令牌-🔥"))

    // 2. Live loopback IosLocalHttpServer test: auth check + stop() unblocks active streaming FD
    let token = "r7s1-test-token-\(UUID().uuidString)"
    let streamStarted = DispatchSemaphore(value: 0)
    var heldWriter: IosHttpStreamWriter?
    let writerLock = NSLock()

    let server = IosLocalHttpServer(token: token) { req in
      if req.path == "/ping" {
        return .json(200, ["ok": true])
      }
      if req.path == "/stream" {
        return .stream { writer in
          writerLock.lock()
          heldWriter = writer
          writerLock.unlock()
          writer.writeNdjson(["event": "ready"])
          streamStarted.signal()
          // Deliberately leave stream open until server.stop() shuts down active client FDs.
        }
      }
      return .json(404, ["ok": false])
    }
    precondition(server.start(), "Failed to start loopback IosLocalHttpServer")
    let port = server.port
    precondition(port > 0)

    func connectLoopback(port: UInt16) -> Int32 {
      let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
      precondition(fd >= 0)
      var tv = timeval(tv_sec: 3, tv_usec: 0)
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
      setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
      var addr = sockaddr_in()
      addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      addr.sin_family = sa_family_t(AF_INET)
      addr.sin_port = port.bigEndian
      addr.sin_addr.s_addr = inet_addr("127.0.0.1")
      let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
          Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      precondition(rc == 0, "Loopback connect failed: errno=\(errno)")
      return fd
    }

    func sendText(_ fd: Int32, _ text: String) {
      let data = Data(text.utf8)
      data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var sent = 0
        while sent < data.count {
          let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
          precondition(n > 0)
          sent += n
        }
      }
    }

    func readAll(_ fd: Int32) -> String {
      var out = Data()
      var buf = [UInt8](repeating: 0, count: 4096)
      while true {
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        if n > 0 {
          out.append(buf, count: n)
        } else {
          break
        }
      }
      return String(decoding: out, as: UTF8.self)
    }

    // 2a. Wrong Bearer token -> 401
    do {
      let fd = connectLoopback(port: port)
      defer { Darwin.close(fd) }
      sendText(fd, "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer wrong-token\r\n\r\n")
      let resp = readAll(fd)
      precondition(resp.hasPrefix("HTTP/1.1 401 "), "Expected 401 for wrong token, got: \(resp)")
    }

    // 2b. Correct Bearer token -> 200
    do {
      let fd = connectLoopback(port: port)
      defer { Darwin.close(fd) }
      sendText(fd, "GET /ping HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\n\r\n")
      let resp = readAll(fd)
      precondition(resp.hasPrefix("HTTP/1.1 200 "), "Expected 200 for valid token, got: \(resp)")
    }

    // 2c. Active streaming connection must terminate promptly when server.stop() runs
    do {
      let fd = connectLoopback(port: port)
      defer { Darwin.close(fd) }
      sendText(fd, "GET /stream HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\n\r\n")
      precondition(streamStarted.wait(timeout: .now() + 3.0) == .success, "Stream did not start in time")

      // Drain initial chunk asynchronously, then call stop() and verify recv unblocks promptly with EOF
      let eofSem = DispatchSemaphore(value: 0)
      var streamPayload = ""
      DispatchQueue.global(qos: .userInitiated).async {
        streamPayload = readAll(fd)
        eofSem.signal()
      }
      Thread.sleep(forTimeInterval: 0.05)
      server.stop()
      precondition(eofSem.wait(timeout: .now() + 2.0) == .success, "server.stop() did not close active streaming client FD")
      precondition(streamPayload.contains("\"event\":\"ready\""))

      writerLock.lock()
      let closedAfterStop = heldWriter?.isClosed ?? false
      heldWriter = nil
      writerLock.unlock()
      precondition(closedAfterStop, "Active IosHttpStreamWriter must be marked closed after server.stop()")
    }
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

  @MainActor private static func testMainThreadSafeChannelTeardownAndSurfaceAppearanceSync() {
    // 1. Direct gbClearMethodChannelOnMain on main thread clears synchronously on main thread
    let messenger = FixesTestMessenger()
    let mainChName = "dev.grassbag/test_main_clear"
    let mainCh = FlutterMethodChannel(name: mainChName, binaryMessenger: messenger)
    mainCh.setMethodCallHandler { _, result in result(true) }
    precondition(messenger.handlers[mainChName] != nil)
    gbClearMethodChannelOnMain(mainCh)
    precondition(messenger.handlers[mainChName] == nil)
    precondition(messenger.clearedOnMainThread[mainChName] == true)

    // 2. gbClearMethodChannelOnMain called from background queue hops onto main thread
    let bgChName = "dev.grassbag/test_bg_clear"
    let bgCh = FlutterMethodChannel(name: bgChName, binaryMessenger: messenger)
    bgCh.setMethodCallHandler { _, result in result(true) }
    precondition(messenger.handlers[bgChName] != nil)

    let bgDone = DispatchGroup()
    bgDone.enter()
    struct UncheckedSendable<T>: @unchecked Sendable { let value: T }
    let bgChBox = UncheckedSendable(value: bgCh)
    DispatchQueue.global(qos: .userInitiated).async {
      precondition(!Thread.isMainThread)
      gbClearMethodChannelOnMain(bgChBox.value)
      bgDone.leave()
    }
    precondition(bgDone.wait(timeout: .now() + 2.0) == .success)
    let deadline = Date().addingTimeInterval(2.0)
    while messenger.handlers[bgChName] != nil {
      precondition(Date() < deadline, "Background channel teardown did not execute on main queue")
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(messenger.clearedOnMainThread[bgChName] == true, "Channel teardown must run on main thread")

    // 3. Releasing GBSurfaceFactory on a background queue tears down probe on main thread safely
    let bgFactoryMessenger = FixesTestMessenger()
    final class MutableSendableBox<T>: @unchecked Sendable {
      var value: T?
      init(_ value: T) { self.value = value }
    }
    let factoryHolder = MutableSendableBox(GBSurfaceFactory(messenger: bgFactoryMessenger))
    precondition(bgFactoryMessenger.handlers[GBSurfaceFactory.name] != nil)
    let deinitDone = DispatchGroup()
    deinitDone.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      precondition(!Thread.isMainThread)
      factoryHolder.value = nil // drops last strong reference on background thread
      deinitDone.leave()
    }
    precondition(deinitDone.wait(timeout: .now() + 2.0) == .success)
    let deinitDeadline = Date().addingTimeInterval(2.0)
    while bgFactoryMessenger.handlers[GBSurfaceFactory.name] != nil {
      precondition(Date() < deinitDeadline, "GBSurfaceFactory background deinit did not clear probe on main")
      RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(bgFactoryMessenger.clearedOnMainThread[GBSurfaceFactory.name] == true)

    // 4. GBSurfaceFactory NSHostingView.appearance stays synchronized with style["dark"]
    let surfaceMessenger = FixesTestMessenger()
    let factory = GBSurfaceFactory(messenger: surfaceMessenger)
    let page: GBProps = ["id": "root", "kind": "page", "events": [], "props": GBProps(), "children": []]
    let lightFrame: GBProps = [
      "version": 1, "token": 31, "revision": 1, "ack": 0,
      "style": ["dark": false], "tree": page,
    ]
    let darkPatch: GBProps = [
      "version": 1, "token": 31, "revision": 2, "ack": 1,
      "props": GBProps(), "style": ["dark": true],
    ]
    let lightPatch: GBProps = [
      "version": 1, "token": 31, "revision": 3, "ack": 2,
      "props": GBProps(), "style": ["dark": false],
    ]

    let seededView = factory.create(withViewIdentifier: 201, arguments: lightFrame)
    precondition(seededView.appearance?.name == .aqua, "Expected .aqua on initial light frame")
    let ch201 = GBSurfaceFactory.name + "/201"
    precondition(surfaceMessenger.call(ch201, "apply", darkPatch) as? Bool == true)
    precondition(seededView.appearance?.name == .darkAqua, "Expected .darkAqua after dark patch")
    precondition(surfaceMessenger.call(ch201, "apply", lightPatch) as? Bool == true)
    precondition(seededView.appearance?.name == .aqua, "Expected .aqua after light patch")
    _ = surfaceMessenger.call(ch201, "dispose")

    let unseededView = factory.create(withViewIdentifier: 202, arguments: nil)
    precondition(unseededView.appearance == nil)
    let ch202 = GBSurfaceFactory.name + "/202"
    let darkFrame: GBProps = [
      "version": 1, "token": 32, "revision": 1, "ack": 0,
      "style": ["dark": true], "tree": page,
    ]
    precondition(surfaceMessenger.call(ch202, "apply", darkFrame) as? Bool == true)
    precondition(unseededView.appearance?.name == .darkAqua, "Expected .darkAqua after dark frame apply")
    _ = surfaceMessenger.call(ch202, "dispose")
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

  private static func testKeychainAtomicUpsertAndFallbackCleanup() {
    let service = "dev.grassbag.test.vault"

    // 1. Existing key updates in-place via SecItemUpdate without delete or add
    do {
      var store: [String: Data] = ["api_key": Data("old-secret".utf8)]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "api_key",
        data: Data("new-secret".utf8),
        useDataProtectionKeychain: true,
        updateItem: { query, attrs in
          ops.append("update")
          let q = query as NSDictionary
          let a = attrs as NSDictionary
          precondition(q[kSecClass] as? String == (kSecClassGenericPassword as String))
          precondition(q[kSecAttrService] as? String == service)
          precondition(q[kSecAttrAccount] as? String == "api_key")
          precondition(q[kSecUseDataProtectionKeychain] as? Bool == true)
          precondition(a[kSecClass] == nil, "kSecClass must not appear in attributesToUpdate")
          precondition(a[kSecAttrAccessible] != nil)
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
      precondition(status == errSecSuccess)
      precondition(ops == ["update"], "Updating existing key must only call update, got \(ops)")
      precondition(store["api_key"] == Data("new-secret".utf8))
    }

    // 2. Update failure (e.g. locked keychain errSecInteractionNotAllowed) preserves old value without delete/add
    do {
      let store: [String: Data] = ["token": Data("existing-token".utf8)]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "token",
        data: Data("replacement".utf8),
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
      precondition(status == errSecInteractionNotAllowed)
      precondition(ops == ["update"], "Non-notFound update failure must not fall through to add, got \(ops)")
      precondition(store["token"] == Data("existing-token".utf8), "Existing credential must remain untouched")
    }

    // 3. Missing key falls through from errSecItemNotFound to SecItemAdd
    do {
      var store: [String: Data] = [:]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "fresh_key",
        data: Data("fresh-val".utf8),
        useDataProtectionKeychain: true,
        updateItem: { query, attrs in
          ops.append("update")
          let q = query as NSDictionary
          guard let key = q[kSecAttrAccount] as? String, store[key] != nil,
                let newData = (attrs as NSDictionary)[kSecValueData] as? Data else {
            return errSecItemNotFound
          }
          store[key] = newData
          return errSecSuccess
        },
        addItem: { attrs in
          ops.append("add")
          let a = attrs as NSDictionary
          precondition(a[kSecAttrAccessible] != nil)
          precondition(a[kSecUseDataProtectionKeychain] as? Bool == true)
          guard let key = a[kSecAttrAccount] as? String,
                let val = a[kSecValueData] as? Data else {
            return errSecParam
          }
          if store[key] != nil { return errSecDuplicateItem }
          store[key] = val
          return errSecSuccess
        }
      )
      precondition(status == errSecSuccess)
      precondition(ops == ["update", "add"], "Missing key must try update then add, got \(ops)")
      precondition(store["fresh_key"] == Data("fresh-val".utf8))
    }

    // 4. Concurrent race: add collides with errSecDuplicateItem -> automatically retries update and succeeds
    do {
      var store: [String: Data] = [:]
      var ops: [String] = []
      let status = gbKeychainUpsertGenericPassword(
        service: service,
        account: "race_key",
        data: Data("winner-val".utf8),
        useDataProtectionKeychain: true,
        updateItem: { query, attrs in
          ops.append("update")
          let q = query as NSDictionary
          guard let key = q[kSecAttrAccount] as? String, store[key] != nil,
                let newData = (attrs as NSDictionary)[kSecValueData] as? Data else {
            return errSecItemNotFound
          }
          store[key] = newData
          return errSecSuccess
        },
        addItem: { attrs in
          ops.append("add")
          // Simulate concurrent writer inserting the key right before our SecItemAdd
          let a = attrs as NSDictionary
          if let key = a[kSecAttrAccount] as? String {
            store[key] = Data("concurrent-peer".utf8)
          }
          return errSecDuplicateItem
        }
      )
      precondition(status == errSecSuccess)
      precondition(ops == ["update", "add", "update"], "Duplicate race must retry update, got \(ops)")
      precondition(store["race_key"] == Data("winner-val".utf8))
    }

    // 5. macOS vaultPutWithFallback clears stale fallbackVaultStore entry on Keychain success and preserves other keys
    do {
      let fm = FileManager.default
      let root = fm.temporaryDirectory.appendingPathComponent("gb_r56_a2_vault_\(UUID().uuidString)", isDirectory: true)
      let vaultDir = root.appendingPathComponent("vault", isDirectory: true)
      defer { try? fm.removeItem(at: root) }

      let fallback = GbFallbackVaultStore { vaultDir }
      precondition(fallback.put(key: "migrated_key", value: "stale-fallback-secret"))
      precondition(fallback.put(key: "other_key", value: "keep-in-fallback"))
      precondition(fallback.get(key: "migrated_key") == "stale-fallback-secret")

      var keychainStore: [String: Data] = [:]
      let ok = gbMacVaultPutWithFallback(
        service: service,
        key: "migrated_key",
        value: "fresh-keychain-secret",
        data: Data("fresh-keychain-secret".utf8),
        fallbackStore: fallback,
        updateItem: { query, attrs in
          let q = query as NSDictionary
          guard let key = q[kSecAttrAccount] as? String, keychainStore[key] != nil,
                let newData = (attrs as NSDictionary)[kSecValueData] as? Data else {
            return errSecItemNotFound
          }
          keychainStore[key] = newData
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
      precondition(ok)
      precondition(keychainStore["migrated_key"] == Data("fresh-keychain-secret".utf8))
      precondition(fallback.get(key: "migrated_key") == nil, "Stale fallback key must be removed after Keychain success")
      precondition(fallback.get(key: "other_key") == "keep-in-fallback", "Unrelated fallback keys must remain intact")

      // When Keychain returns errSecMissingEntitlement, falls back to fallbackVaultStore without deleting keychainStore
      let fallbackOk = gbMacVaultPutWithFallback(
        service: service,
        key: "migrated_key",
        value: "fallback-after-err",
        data: Data("fallback-after-err".utf8),
        fallbackStore: fallback,
        updateItem: { _, _ in errSecMissingEntitlement },
        addItem: { _ in fatalError("addItem must not be called on errSecMissingEntitlement") }
      )
      precondition(fallbackOk)
      precondition(keychainStore["migrated_key"] == Data("fresh-keychain-secret".utf8))
      precondition(fallback.get(key: "migrated_key") == "fallback-after-err")
    }
  }

  private static func testProtectedDirectoryAncestorSymlinkBlockingAndFchmod() {
    // 1. Known Apple system symlink prefix normalization only applies to top-level /var, /tmp, /etc
    precondition(gbNormalizeProtectedPath("/var/folders/ab/cd/T/foo") == "/private/var/folders/ab/cd/T/foo")
    precondition(gbNormalizeProtectedPath("/tmp/grassbag/sub/") == "/private/tmp/grassbag/sub")
    precondition(gbNormalizeProtectedPath("/etc/sub") == "/private/etc/sub")
    precondition(gbNormalizeProtectedPath("/private/var/folders/ab/T") == "/private/var/folders/ab/T")
    precondition(gbNormalizeProtectedPath("/var_evil/foo") == "/var_evil/foo")
    precondition(gbNormalizeProtectedPath("/Users/test/var/foo") == "/Users/test/var/foo")
    precondition(gbNormalizeProtectedPath("/var/folders/ab/../escape") == nil)
    precondition(gbNormalizeProtectedPath("/tmp/a\0b") == nil)
    precondition(gbNormalizeProtectedPath("relative/path") == nil)

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("gb_r56_a2_symlink_\(UUID().uuidString)", isDirectory: true)
    let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
    let outsideExistingSub = outsideDir.appendingPathComponent("existing_sub", isDirectory: true)
    try! fm.createDirectory(at: outsideExistingSub, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 2. Intermediate symlink ancestor pointing to outsideDir must be rejected (both missing and existing child)
    let midSymlink = root.appendingPathComponent("mid_sym", isDirectory: true)
    try! fm.createSymbolicLink(at: midSymlink, withDestinationURL: outsideDir)

    let throughMidMissing = midSymlink.appendingPathComponent("new_child/leaf", isDirectory: true)
    do {
      try gbEnsureProtectedDirectory(throughMidMissing)
      fatalError("Expected .symlinkNotAllowed for intermediate symlink ancestor")
    } catch let err as GbProtectedFileError {
      precondition(err == .symlinkNotAllowed)
    } catch {
      fatalError("Unexpected error: \(error)")
    }
    precondition(!fm.fileExists(atPath: outsideDir.appendingPathComponent("new_child").path))

    let throughMidExisting = midSymlink.appendingPathComponent("existing_sub", isDirectory: true)
    do {
      try gbEnsureProtectedDirectory(throughMidExisting)
      fatalError("Expected .symlinkNotAllowed for existing subdir behind intermediate symlink")
    } catch let err as GbProtectedFileError {
      precondition(err == .symlinkNotAllowed)
    } catch {
      fatalError("Unexpected error: \(error)")
    }

    let atomicThroughMid = throughMidExisting.appendingPathComponent("secret.json")
    do {
      try gbWriteProtectedFileAtomic(data: Data("evil".utf8), to: atomicThroughMid)
      fatalError("Expected .symlinkNotAllowed for atomic write under intermediate symlink")
    } catch let err as GbProtectedFileError {
      precondition(err == .symlinkNotAllowed)
    } catch {
      fatalError("Unexpected error: \(error)")
    }
    precondition(!fm.fileExists(atPath: outsideExistingSub.appendingPathComponent("secret.json").path))

    // 3. Dangling intermediate symlink must be rejected without creating target
    let danglingTarget = root.appendingPathComponent("never_created_target", isDirectory: true)
    let danglingMid = root.appendingPathComponent("dangling_mid", isDirectory: true)
    try! fm.createSymbolicLink(at: danglingMid, withDestinationURL: danglingTarget)

    do {
      try gbEnsureProtectedDirectory(danglingMid.appendingPathComponent("sub/leaf", isDirectory: true))
      fatalError("Expected .symlinkNotAllowed for dangling intermediate symlink")
    } catch let err as GbProtectedFileError {
      precondition(err == .symlinkNotAllowed)
    } catch {
      fatalError("Unexpected error: \(error)")
    }
    precondition(!fm.fileExists(atPath: danglingTarget.path))

    do {
      try gbWriteProtectedFileAtomic(
        data: Data("evil".utf8),
        to: danglingMid.appendingPathComponent("sub/file.json")
      )
      fatalError("Expected .symlinkNotAllowed for atomic write under dangling intermediate symlink")
    } catch let err as GbProtectedFileError {
      precondition(err == .symlinkNotAllowed)
    } catch {
      fatalError("Unexpected error: \(error)")
    }
    precondition(!fm.fileExists(atPath: danglingTarget.path))

    // 4. Leaf symlink, dangling leaf symlink, and plain file (leaf or intermediate) must be rejected
    let leafSymlink = root.appendingPathComponent("leaf_sym", isDirectory: true)
    try! fm.createSymbolicLink(at: leafSymlink, withDestinationURL: outsideDir)
    do {
      try gbEnsureProtectedDirectory(leafSymlink)
      fatalError("Expected .symlinkNotAllowed for leaf symlink")
    } catch let err as GbProtectedFileError {
      precondition(err == .symlinkNotAllowed)
    } catch {
      fatalError("Unexpected error: \(error)")
    }

    let plainFile = root.appendingPathComponent("plain.txt")
    try! Data("hi".utf8).write(to: plainFile)
    do {
      try gbEnsureProtectedDirectory(plainFile)
      fatalError("Expected .parentDirectoryInvalid for plain file leaf")
    } catch let err as GbProtectedFileError {
      precondition(err == .parentDirectoryInvalid)
    } catch {
      fatalError("Unexpected error: \(error)")
    }
    do {
      try gbEnsureProtectedDirectory(plainFile.appendingPathComponent("child", isDirectory: true))
      fatalError("Expected .parentDirectoryInvalid for plain file intermediate ancestor")
    } catch let err as GbProtectedFileError {
      precondition(err == .parentDirectoryInvalid)
    } catch {
      fatalError("Unexpected error: \(error)")
    }

    // 5. Legitimate nested path under /var/folders/... creates 0700 dirs and tightens loose 0755 via fchmod
    let varPrefixPath: String
    if root.path.hasPrefix("/private/var/") {
      varPrefixPath = String(root.path.dropFirst("/private".count))
    } else {
      varPrefixPath = root.path
    }
    let nestedUnderVar = URL(fileURLWithPath: varPrefixPath)
      .appendingPathComponent("nested_a/nested_b/nested_c", isDirectory: true)
    try! gbEnsureProtectedDirectory(nestedUnderVar)

    var st = stat()
    precondition(Darwin.lstat(nestedUnderVar.path, &st) == 0)
    precondition((st.st_mode & S_IFMT) == S_IFDIR)
    precondition((st.st_mode & 0o777) == 0o700, "Nested leaf dir must have 0700 mode")

    let midDir = URL(fileURLWithPath: varPrefixPath).appendingPathComponent("nested_a/nested_b", isDirectory: true)
    precondition(Darwin.lstat(midDir.path, &st) == 0)
    precondition((st.st_mode & 0o777) == 0o700, "Newly created intermediate dir must have 0700 mode")

    // Loose existing directory (0755) is tightened to 0700 via fchmod
    precondition(Darwin.chmod(nestedUnderVar.path, 0o755) == 0)
    try! gbEnsureProtectedDirectory(nestedUnderVar)
    precondition(Darwin.lstat(nestedUnderVar.path, &st) == 0)
    precondition((st.st_mode & 0o777) == 0o700)

    // Atomic file write under /var/... nested dir succeeds with 0600 permissions
    let nestedFile = nestedUnderVar.appendingPathComponent("state.json")
    let payload = Data("{\"ok\":true}".utf8)
    try! gbWriteProtectedFileAtomic(data: payload, to: nestedFile)
    precondition(Darwin.lstat(nestedFile.path, &st) == 0)
    precondition((st.st_mode & S_IFMT) == S_IFREG)
    precondition((st.st_mode & 0o777) == 0o600)
    precondition((try! gbReadProtectedFile(at: nestedFile)) == payload)
  }
}
