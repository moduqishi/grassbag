import Darwin
import Foundation

// Standalone offline verification harness for iOS Route A encrypted backup & persisted state hardening (R28-A2 / #470).
// Compile & run on macOS with:
//   xcrun swiftc -parse-as-library \
//     app/ios/LocalPackages/GrassBagIosContainer/Sources/IosTarGzExtractor.swift \
//     app/ios/LocalPackages/GrassBagIosContainer/Tests/IosBackupAndStateHardeningTest.swift \
//     -lz -o /tmp/ios_backup_state_hardening_test && /tmp/ios_backup_state_hardening_test

private enum TestBackupRestoreValidationError: Error, Equatable {
  case tooManyEntries(count: Int, maxCount: Int)
  case invalidEntryPath(String)
  case duplicateNormalizedPath(String)
  case invalidBase64(String)
  case singleFileTooLarge(path: String, maxMB: Int)
  case totalSizeTooLarge(maxMB: Int)
  case symlinkNotAllowed(String)
  case pathEscapesHome(String)
}

private struct TestValidatedBackupRestoreEntry {
  let cleanRel: String
  let data: Data
}

/// Pure-Swift verification mirror of the backup & persisted state hardening policy in `IosRuntimeController.swift`.
/// Reuses the real `IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl` from `IosTarGzExtractor.swift`.
private enum TestIosBackupAndStatePolicy {
  static let backupMaxEntryCount = 8192
  static let backupMaxSingleFileBytes = 16 * 1024 * 1024
  static let backupMaxTotalUncompressedBytes = 64 * 1024 * 1024
  static let allowedPersistedSlots: Set<String> = ["slot-a", "slot-b"]

  static func stripPathPrefix(_ path: String, prefixDir: String) -> String? {
    let cleanPrefix = prefixDir.count > 1 && prefixDir.hasSuffix("/")
      ? String(prefixDir.dropLast())
      : prefixDir
    if path == cleanPrefix { return "" }
    let prefixWithSlash = cleanPrefix.hasSuffix("/") ? cleanPrefix : (cleanPrefix + "/")
    guard path.hasPrefix(prefixWithSlash) else { return nil }
    return String(path.dropFirst(prefixWithSlash.count))
  }

  static func sanitizePersistedSlot(_ raw: String?, fallback: String = "slot-a") -> String {
    let safeFallback = allowedPersistedSlots.contains(fallback) ? fallback : "slot-a"
    guard let candidate = raw, allowedPersistedSlots.contains(candidate) else {
      return safeFallback
    }
    return candidate
  }

  static func sanitizePersistedCustomMirrorUrl(_ raw: String?) -> String {
    guard let raw = raw else { return "" }
    switch IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl(raw) {
    case let .success(normalized):
      return normalized
    case .failure:
      return ""
    }
  }

  static func normalizeBackupEntryRelativePath(_ raw: String) -> String? {
    if raw.isEmpty || raw.hasPrefix("/") || raw.hasSuffix("/") || raw.contains("\\") || raw.contains("\0") {
      return nil
    }
    let rawParts = raw.split(separator: "/", omittingEmptySubsequences: false)
    if rawParts.isEmpty {
      return nil
    }
    var cleanParts: [String] = []
    for part in rawParts {
      if part.isEmpty || part == ".." {
        return nil
      }
      if part == "." {
        continue
      }
      cleanParts.append(String(part))
    }
    if cleanParts.isEmpty {
      return nil
    }
    return cleanParts.joined(separator: "/")
  }

  static func validateBackupRestoreEntries(
    _ files: [String: String],
    maxEntryCount: Int = backupMaxEntryCount,
    maxSingleFileBytes: Int = backupMaxSingleFileBytes,
    maxTotalUncompressedBytes: Int = backupMaxTotalUncompressedBytes
  ) throws -> [TestValidatedBackupRestoreEntry] {
    guard files.count <= maxEntryCount else {
      throw TestBackupRestoreValidationError.tooManyEntries(count: files.count, maxCount: maxEntryCount)
    }
    let maxBase64Chars = ((maxSingleFileBytes + 2) / 3) * 4
    let singleLimitMB = max(1, maxSingleFileBytes / (1024 * 1024))
    let totalLimitMB = max(1, maxTotalUncompressedBytes / (1024 * 1024))
    var totalUncompressedBytes = 0
    var seenCleanPaths = Set<String>()
    var validated: [TestValidatedBackupRestoreEntry] = []
    validated.reserveCapacity(files.count)

    for rel in files.keys.sorted() {
      guard let b64 = files[rel] else { continue }
      guard let cleanRel = normalizeBackupEntryRelativePath(rel) else {
        throw TestBackupRestoreValidationError.invalidEntryPath(rel)
      }
      guard seenCleanPaths.insert(cleanRel).inserted else {
        throw TestBackupRestoreValidationError.duplicateNormalizedPath(cleanRel)
      }
      if b64.utf8.count > maxBase64Chars {
        throw TestBackupRestoreValidationError.singleFileTooLarge(path: cleanRel, maxMB: singleLimitMB)
      }
      guard let fileBytes = Data(base64Encoded: b64) else {
        throw TestBackupRestoreValidationError.invalidBase64(cleanRel)
      }
      guard fileBytes.count <= maxSingleFileBytes else {
        throw TestBackupRestoreValidationError.singleFileTooLarge(path: cleanRel, maxMB: singleLimitMB)
      }
      let (nextTotal, overflow) = totalUncompressedBytes.addingReportingOverflow(fileBytes.count)
      guard !overflow, nextTotal <= maxTotalUncompressedBytes else {
        throw TestBackupRestoreValidationError.totalSizeTooLarge(maxMB: totalLimitMB)
      }
      totalUncompressedBytes = nextTotal
      validated.append(TestValidatedBackupRestoreEntry(cleanRel: cleanRel, data: fileBytes))
    }

    var dirPrefixes = Set<String>()
    for entry in validated {
      let parts = entry.cleanRel.split(separator: "/")
      if parts.count > 1 {
        var prefix = String(parts[0])
        dirPrefixes.insert(prefix)
        for idx in 1..<(parts.count - 1) {
          prefix += "/\(parts[idx])"
          dirPrefixes.insert(prefix)
        }
      }
    }
    for entry in validated {
      if dirPrefixes.contains(entry.cleanRel) {
        throw TestBackupRestoreValidationError.invalidEntryPath(entry.cleanRel)
      }
    }
    return validated
  }

  static func validateBackupRestoreTargetPath(
    cleanRel: String,
    canonicalHomeURL: URL
  ) throws -> (target: URL, parent: URL) {
    let canonicalHomeDir = canonicalHomeURL.path
    let components = cleanRel.split(separator: "/").map(String.init)
    var cursor = canonicalHomeURL
    for (idx, comp) in components.enumerated() {
      cursor = cursor.appendingPathComponent(comp, isDirectory: idx < components.count - 1)
      var st = stat()
      if lstat(cursor.path, &st) == 0 {
        let mode = st.st_mode & S_IFMT
        if mode == S_IFLNK {
          throw TestBackupRestoreValidationError.symlinkNotAllowed(cleanRel)
        }
        if idx < components.count - 1 {
          if mode != S_IFDIR {
            throw TestBackupRestoreValidationError.invalidEntryPath(cleanRel)
          }
        } else if mode == S_IFDIR {
          throw TestBackupRestoreValidationError.invalidEntryPath(cleanRel)
        }
      }
    }

    let target = canonicalHomeURL.appendingPathComponent(cleanRel).standardizedFileURL
    let parent = target.deletingLastPathComponent()
    let preParentCanon = parent.resolvingSymlinksInPath().standardizedFileURL.path
    guard stripPathPrefix(preParentCanon, prefixDir: canonicalHomeDir) != nil else {
      throw TestBackupRestoreValidationError.pathEscapesHome(cleanRel)
    }
    let targetCanon = target.resolvingSymlinksInPath().standardizedFileURL.path
    guard let relAfterResolve = stripPathPrefix(targetCanon, prefixDir: canonicalHomeDir),
          !relAfterResolve.isEmpty else {
      throw TestBackupRestoreValidationError.pathEscapesHome(cleanRel)
    }
    return (target, parent)
  }

  static func makeEncryptedBackupFilename(now: Date = Date(), randomSuffix: String? = nil) -> String {
    let stampMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
    let suffix: String
    if let provided = randomSuffix {
      suffix = provided
    } else {
      var bytes = [UInt8](repeating: 0, count: 4)
      _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
      suffix = bytes.map { String(format: "%02x", $0) }.joined()
    }
    return "GrassBag-iOS-Backup-\(stampMs)-\(suffix).gbag.enc"
  }

  static func listRegularEncryptedBackups(in backupsDir: URL, fm: FileManager = .default) -> [String] {
    let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
    let urls = (try? fm.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: keys)) ?? []
    let canonicalBackupsDir = backupsDir.resolvingSymlinksInPath().standardizedFileURL.path
    var filenames: [String] = []
    for u in urls where u.pathExtension == "enc" {
      var lst = stat()
      guard lstat(u.path, &lst) == 0,
            (lst.st_mode & S_IFMT) == S_IFREG else {
        continue
      }
      guard let vals = try? u.resourceValues(forKeys: Set(keys)),
            vals.isSymbolicLink == false,
            vals.isRegularFile == true else {
        continue
      }
      let canonicalPath = u.resolvingSymlinksInPath().standardizedFileURL.path
      guard let rel = stripPathPrefix(canonicalPath, prefixDir: canonicalBackupsDir),
            !rel.isEmpty else {
        continue
      }
      filenames.append(u.lastPathComponent)
    }
    return filenames.sorted()
  }

  static func collectExportableFiles(
    homeDir: URL,
    maxEntryCount: Int = backupMaxEntryCount,
    fm: FileManager = .default
  ) -> [String] {
    var collected: [String] = []
    let canonicalHomeDir = homeDir.resolvingSymlinksInPath().standardizedFileURL.path
    if let enumerator = fm.enumerator(
      at: homeDir,
      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]
    ) {
      for case let fileURL as URL in enumerator {
        if collected.count >= maxEntryCount {
          break
        }
        var lst = stat()
        if lstat(fileURL.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
          enumerator.skipDescendants()
          continue
        }
        guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]) else {
          continue
        }
        if vals.isSymbolicLink == true {
          enumerator.skipDescendants()
          continue
        }
        let fileCanonPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard let rel = stripPathPrefix(fileCanonPath, prefixDir: canonicalHomeDir),
              !rel.isEmpty else {
          if vals.isDirectory == true {
            enumerator.skipDescendants()
          }
          continue
        }
        if rel == ".cache" || rel.hasPrefix(".cache/") || rel == "node_modules" || rel.hasPrefix("node_modules/") || rel.contains("/node_modules/") {
          if vals.isDirectory == true {
            enumerator.skipDescendants()
          }
          continue
        }
        guard vals.isRegularFile == true else { continue }
        collected.append(rel)
      }
    }
    return collected.sorted()
  }
}

@main
struct IosBackupAndStateHardeningTests {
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

  static func makeTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  static func main() {
    run("backupMaxEntryCount enforces 8192 limit and rejects 8193 entries") {
      check(TestIosBackupAndStatePolicy.backupMaxEntryCount == 8192, "backupMaxEntryCount must equal 8192")
      let smallPayload = Data("x".utf8).base64EncodedString()

      var exactFiles: [String: String] = [:]
      exactFiles.reserveCapacity(8192)
      for i in 0..<8192 {
        exactFiles["f/file_\(i).txt"] = smallPayload
      }
      let validated = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries(exactFiles)
      check(validated.count == 8192, "8192 entries must pass pre-validation")

      var overFiles = exactFiles
      overFiles["f/file_8192.txt"] = smallPayload
      do {
        _ = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries(overFiles)
        check(false, "8193 entries must be rejected")
      } catch let err as TestBackupRestoreValidationError {
        check(err == .tooManyEntries(count: 8193, maxCount: 8192), "unexpected error: \(err)")
      }
    }

    run("single-file and total uncompressed byte quotas reject oversized payloads") {
      let okBytes = Data(repeating: 0x41, count: 16).base64EncodedString()
      let overSingleBytes = Data(repeating: 0x42, count: 17).base64EncodedString()

      // Exact single-file boundary passes.
      let okEntries = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries(
        ["a.bin": okBytes],
        maxSingleFileBytes: 16,
        maxTotalUncompressedBytes: 32
      )
      check(okEntries.count == 1 && okEntries[0].data.count == 16, "exact single-file limit should pass")

      // Single file exceeding limit is rejected.
      do {
        _ = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries(
          ["big.bin": overSingleBytes],
          maxSingleFileBytes: 16,
          maxTotalUncompressedBytes: 64
        )
        check(false, "single file over limit must fail")
      } catch let err as TestBackupRestoreValidationError {
        if case let .singleFileTooLarge(path, _) = err {
          check(path == "big.bin", "expected big.bin in error")
        } else {
          check(false, "expected singleFileTooLarge, got \(err)")
        }
      }

      // Total uncompressed bytes exceeding limit across multiple files is rejected.
      let tenBytes = Data(repeating: 0x43, count: 10).base64EncodedString()
      do {
        _ = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries(
          ["a.bin": tenBytes, "b.bin": tenBytes, "c.bin": tenBytes],
          maxSingleFileBytes: 16,
          maxTotalUncompressedBytes: 25
        )
        check(false, "total bytes over limit must fail")
      } catch let err as TestBackupRestoreValidationError {
        if case .totalSizeTooLarge = err {
          // expected
        } else {
          check(false, "expected totalSizeTooLarge, got \(err)")
        }
      }

      // Invalid base64 is rejected explicitly.
      do {
        _ = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries(["bad.txt": "!!!not-base64!!!"])
        check(false, "invalid base64 must fail")
      } catch let err as TestBackupRestoreValidationError {
        check(err == .invalidBase64("bad.txt"), "expected invalidBase64, got \(err)")
      }
    }

    run("path normalization rejects traversal, absolute, NUL, backslash, duplicates, and file/dir conflicts") {
      let b64 = Data("ok".utf8).base64EncodedString()
      let rejectedPaths = [
        "",
        "/",
        "/etc/passwd",
        "../secret.txt",
        "workspace/../../secret.txt",
        "workspace\\evil.txt",
        "workspace/a\0b.txt",
        ".",
        "./.",
        "workspace/",
        "workspace//a.txt",
      ]
      for bad in rejectedPaths {
        check(TestIosBackupAndStatePolicy.normalizeBackupEntryRelativePath(bad) == nil, "path must be rejected: \(bad)")
        do {
          _ = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries([bad: b64])
          check(false, "validateBackupRestoreEntries must reject \(bad)")
        } catch let err as TestBackupRestoreValidationError {
          check(err == .invalidEntryPath(bad), "expected invalidEntryPath for \(bad), got \(err)")
        }
      }

      // Leading ./ normalizes cleanly, and duplicate normalized paths are rejected.
      let normalized = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries(["./workspace/hello.txt": b64])
      check(normalized.count == 1 && normalized[0].cleanRel == "workspace/hello.txt", "expected normalized path")

      do {
        _ = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries([
          "workspace/hello.txt": b64,
          "./workspace/hello.txt": b64,
        ])
        check(false, "duplicate normalized paths must be rejected")
      } catch let err as TestBackupRestoreValidationError {
        check(err == .duplicateNormalizedPath("workspace/hello.txt"), "expected duplicateNormalizedPath, got \(err)")
      }

      // File/directory prefix conflict rejected in pre-validation.
      do {
        _ = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries([
          "workspace/item": b64,
          "workspace/item/child.txt": b64,
        ])
        check(false, "file/dir prefix conflict must be rejected")
      } catch let err as TestBackupRestoreValidationError {
        check(err == .invalidEntryPath("workspace/item"), "expected invalidEntryPath for file/dir conflict, got \(err)")
      }
    }

    run("restore pre-validation rejects symlinks before stopping engine and recovers engine on write failure") {
      let tmp = try makeTempDir("gb-restore-hardening")
      defer { try? FileManager.default.removeItem(at: tmp) }
      let home = tmp.appendingPathComponent("home", isDirectory: true)
      let outside = tmp.appendingPathComponent("outside", isDirectory: true)
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

      let canonicalHome = home.resolvingSymlinksInPath().standardizedFileURL
      // Create a symlinked directory inside home pointing outside.
      let symDir = home.appendingPathComponent("linked_dir")
      try FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: outside)
      // Create a symlinked file inside home pointing outside.
      let outsideFile = outside.appendingPathComponent("secret.txt")
      try Data("secret".utf8).write(to: outsideFile)
      let symFile = home.appendingPathComponent("linked_file.txt")
      try FileManager.default.createSymbolicLink(at: symFile, withDestinationURL: outsideFile)

      var stopCalls = 0
      var startCalls = 0
      func simulateRestore(files: [String: String], wasRunning: Bool, failWriteAtIndex: Int? = nil) -> Bool {
        var engineStopped = false
        let recover = {
          if engineStopped {
            engineStopped = false
            startCalls += 1
          }
        }
        defer { recover() }
        do {
          let entries = try TestIosBackupAndStatePolicy.validateBackupRestoreEntries(files)
          var planned: [(entry: TestValidatedBackupRestoreEntry, target: URL, parent: URL)] = []
          for e in entries {
            let r = try TestIosBackupAndStatePolicy.validateBackupRestoreTargetPath(cleanRel: e.cleanRel, canonicalHomeURL: canonicalHome)
            planned.append((e, r.target, r.parent))
          }
          if wasRunning {
            stopCalls += 1
            engineStopped = true
          }
          for (idx, item) in planned.enumerated() {
            if failWriteAtIndex == idx {
              throw NSError(domain: "TestIO", code: 1)
            }
            try FileManager.default.createDirectory(at: item.parent, withIntermediateDirectories: true)
            try item.entry.data.write(to: item.target, options: .atomic)
          }
          recover()
          return true
        } catch {
          recover()
          return false
        }
      }

      let b64 = Data("pwn".utf8).base64EncodedString()
      // 1. Symlink directory traversal attempt: rejected BEFORE stopEngineSync().
      check(!simulateRestore(files: ["linked_dir/nested/pwn.txt": b64], wasRunning: true), "symlink dir must fail")
      check(stopCalls == 0 && startCalls == 0, "engine must NOT be stopped on pre-validation failure")

      // 2. Symlink file overwrite attempt: rejected BEFORE stopEngineSync().
      check(!simulateRestore(files: ["linked_file.txt": b64], wasRunning: true), "symlink file must fail")
      check(stopCalls == 0 && startCalls == 0, "engine must NOT be stopped on symlink target failure")
      check((try? String(contentsOf: outsideFile, encoding: .utf8)) == "secret", "outside file must remain untouched")

      // 3. Write failure after stopEngineSync() still restarts engine to recover running state.
      check(!simulateRestore(files: ["safe/a.txt": b64], wasRunning: true, failWriteAtIndex: 0), "injected write error must fail")
      check(stopCalls == 1 && startCalls == 1, "engine must be restarted after write failure")

      // 4. Valid restore stops engine, writes file, and restarts engine.
      check(simulateRestore(files: ["safe/ok.txt": b64], wasRunning: true), "valid restore must succeed")
      check(stopCalls == 2 && startCalls == 2, "valid restore must stop then restart engine")
      check((try? String(contentsOf: home.appendingPathComponent("safe/ok.txt"), encoding: .utf8)) == "pwn", "restored file content mismatch")
    }

    run("export enforces entry limit, skips symlinked directories, and generates unique millisecond filenames") {
      let tmp = try makeTempDir("gb-export-hardening")
      defer { try? FileManager.default.removeItem(at: tmp) }
      let home = tmp.appendingPathComponent("home", isDirectory: true)
      let outside = tmp.appendingPathComponent("outside", isDirectory: true)
      try FileManager.default.createDirectory(at: home.appendingPathComponent("workspace"), withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

      try Data("external-secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
      try FileManager.default.createSymbolicLink(
        at: home.appendingPathComponent("sym_outside"),
        withDestinationURL: outside
      )
      for i in 0..<5 {
        try Data("f\(i)".utf8).write(to: home.appendingPathComponent("workspace/f\(i).txt"))
      }

      let capped = TestIosBackupAndStatePolicy.collectExportableFiles(homeDir: home, maxEntryCount: 3)
      check(capped.count == 3, "export must cap at maxEntryCount=3, got \(capped.count)")
      check(!capped.contains(where: { $0.contains("secret") || $0.contains("sym_outside") }), "symlinked dir descendants must never be exported")

      let allSafe = TestIosBackupAndStatePolicy.collectExportableFiles(homeDir: home, maxEntryCount: 100)
      check(allSafe.count == 5, "all 5 regular files should be exported without symlinked dir files")

      // Same-millisecond exports must produce distinct filenames.
      let fixedNow = Date(timeIntervalSince1970: 1_770_000_000.123)
      var names = Set<String>()
      for _ in 0..<32 {
        let name = TestIosBackupAndStatePolicy.makeEncryptedBackupFilename(now: fixedNow)
        check(name.hasPrefix("GrassBag-iOS-Backup-1770000000123-"), "filename must embed millisecond timestamp: \(name)")
        check(name.hasSuffix(".gbag.enc"), "filename must end with .gbag.enc: \(name)")
        names.insert(name)
      }
      check(names.count == 32, "same-millisecond backup filenames must be unique via random suffix")
    }

    run("listEncryptedBackups strictly filters symlinks, directories, FIFOs, and non-.enc files") {
      let tmp = try makeTempDir("gb-list-hardening")
      defer { try? FileManager.default.removeItem(at: tmp) }
      let backupsDir = tmp.appendingPathComponent("GrassBagBackups", isDirectory: true)
      let outside = tmp.appendingPathComponent("outside", isDirectory: true)
      try FileManager.default.createDirectory(at: backupsDir, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

      let realBackup = backupsDir.appendingPathComponent("real.gbag.enc")
      try Data("ciphertext".utf8).write(to: realBackup)
      try Data("note".utf8).write(to: backupsDir.appendingPathComponent("readme.txt"))
      try FileManager.default.createDirectory(at: backupsDir.appendingPathComponent("dir.gbag.enc"), withIntermediateDirectories: true)

      let outsideTarget = outside.appendingPathComponent("outside.gbag.enc")
      try Data("outside".utf8).write(to: outsideTarget)
      try FileManager.default.createSymbolicLink(at: backupsDir.appendingPathComponent("sym_out.gbag.enc"), withDestinationURL: outsideTarget)
      try FileManager.default.createSymbolicLink(at: backupsDir.appendingPathComponent("sym_in.gbag.enc"), withDestinationURL: realBackup)

      let fifoPath = backupsDir.appendingPathComponent("pipe.gbag.enc").path
      check(mkfifo(fifoPath, 0o600) == 0, "mkfifo should succeed in temp dir")

      let listed = TestIosBackupAndStatePolicy.listRegularEncryptedBackups(in: backupsDir)
      check(listed == ["real.gbag.enc"], "expected only regular real.gbag.enc, got \(listed)")
    }

    run("loadPersistedState enforces slot whitelist and validates customMirrorUrl via IosRuntimeDownloadPolicy") {
      // Slot whitelist checks.
      check(TestIosBackupAndStatePolicy.sanitizePersistedSlot("slot-a") == "slot-a", "slot-a allowed")
      check(TestIosBackupAndStatePolicy.sanitizePersistedSlot("slot-b") == "slot-b", "slot-b allowed")
      check(TestIosBackupAndStatePolicy.sanitizePersistedSlot("slot-c") == "slot-a", "unknown slot falls back to slot-a")
      check(TestIosBackupAndStatePolicy.sanitizePersistedSlot("../evil") == "slot-a", "traversal slot falls back to slot-a")
      check(TestIosBackupAndStatePolicy.sanitizePersistedSlot("") == "slot-a", "empty slot falls back to slot-a")
      check(TestIosBackupAndStatePolicy.sanitizePersistedSlot(nil) == "slot-a", "nil slot falls back to slot-a")
      check(TestIosBackupAndStatePolicy.sanitizePersistedSlot("../evil", fallback: "slot-b") == "slot-b", "lkgSlot falls back to sanitized activeSlot")
      check(TestIosBackupAndStatePolicy.sanitizePersistedSlot("../evil", fallback: "../also-evil") == "slot-a", "invalid fallback still clamped to slot-a")

      // Persisted customMirrorUrl checks via real IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl.
      check(
        TestIosBackupAndStatePolicy.sanitizePersistedCustomMirrorUrl("  https://mirror.example.com/releases/  ")
          == "https://mirror.example.com/releases",
        "valid https mirror URL normalized"
      )
      check(
        TestIosBackupAndStatePolicy.sanitizePersistedCustomMirrorUrl("http://192.168.1.20:8080/ios/")
          == "http://192.168.1.20:8080/ios",
        "valid LAN http mirror URL normalized"
      )
      check(
        TestIosBackupAndStatePolicy.sanitizePersistedCustomMirrorUrl("http://127.0.0.1:9090/")
          == "http://127.0.0.1:9090",
        "valid loopback http mirror URL normalized"
      )
      check(TestIosBackupAndStatePolicy.sanitizePersistedCustomMirrorUrl("") == "", "empty mirror stays empty")
      check(TestIosBackupAndStatePolicy.sanitizePersistedCustomMirrorUrl(nil) == "", "nil mirror stays empty")

      let invalidMirrors = [
        "http://public.example.com/mirror",
        "http://169.254.169.254/latest/meta-data",
        "http://0.0.0.0:8080/mirror",
        "https://user:pass@mirror.example.com/releases",
        "https://mirror.example.com/releases?token=1",
        "https://mirror.example.com/releases#frag",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "https://mirror.example.com/bad\0path",
      ]
      for bad in invalidMirrors {
        check(
          TestIosBackupAndStatePolicy.sanitizePersistedCustomMirrorUrl(bad) == "",
          "invalid persisted customMirrorUrl must be cleared to empty string: \(bad)"
        )
      }
    }

    print("ALL \(passed) IosBackupAndStateHardening standalone tests passed!")
  }
}
