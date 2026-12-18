import CryptoKit
import Darwin
import Foundation
import zlib

// Standalone offline verification harness for IosTarGzExtractor & IosLocalHttpServer.
// Compile & run on macOS with:
//   xcrun swiftc -parse-as-library \
//     app/ios/LocalPackages/GrassBagIosContainer/Sources/IosTarGzExtractor.swift \
//     app/ios/LocalPackages/GrassBagIosContainer/Sources/IosLocalHttpServer.swift \
//     app/ios/LocalPackages/GrassBagIosContainer/Tests/IosTarGzExtractorStandaloneTest.swift \
//     -lz -o /tmp/ios_container_test && /tmp/ios_container_test

@main
struct IosContainerStandaloneTests {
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

  // MARK: - Tar / Gzip Test Builders

  static func encodePaxRecord(key: String, value: String) -> Data {
    let body = " \(key)=\(value)\n"
    let bodyBytes = Array(body.utf8)
    var totalLen = bodyBytes.count + 1
    while true {
      let digits = String(totalLen).utf8.count
      if digits + bodyBytes.count == totalLen {
        break
      }
      totalLen = digits + bodyBytes.count
    }
    return Data("\(totalLen)\(body)".utf8)
  }

  static func makeTarHeader(
    name: String,
    typeFlag: UInt8,
    size: Int64,
    mode: Int = 0o644,
    linkName: String = "",
    rawSizeOverride: [UInt8]? = nil
  ) -> Data {
    var hdr = [UInt8](repeating: 0, count: 512)
    func putString(_ s: String, at offset: Int, maxLen: Int) {
      let bytes = Array(s.utf8.prefix(maxLen))
      for (i, b) in bytes.enumerated() { hdr[offset + i] = b }
    }
    func putOctal(_ val: Int64, at offset: Int, width: Int) {
      let s = String(format: "%0\(width - 1)llo", val)
      putString(s, at: offset, maxLen: width - 1)
    }

    putString(name, at: 0, maxLen: 100)
    putOctal(Int64(mode), at: 100, width: 8)
    putOctal(0, at: 108, width: 8)
    putOctal(0, at: 116, width: 8)
    if let raw = rawSizeOverride {
      for (i, b) in raw.prefix(12).enumerated() { hdr[124 + i] = b }
    } else {
      putOctal(size, at: 124, width: 12)
    }
    putOctal(1_700_000_000, at: 136, width: 12)
    for i in 148..<156 { hdr[i] = 0x20 }
    hdr[156] = typeFlag
    putString(linkName, at: 157, maxLen: 100)
    putString("ustar", at: 257, maxLen: 6)
    hdr[263] = UInt8(ascii: "0")
    hdr[264] = UInt8(ascii: "0")

    let sum = hdr.reduce(0) { $0 + Int($1) }
    putOctal(Int64(sum), at: 148, width: 7)
    hdr[155] = 0x20
    return Data(hdr)
  }

  static func padTo512(_ data: Data) -> Data {
    let rem = data.count % 512
    if rem == 0 { return data }
    var out = data
    out.append(Data(count: 512 - rem))
    return out
  }

  static func writeTarGz(rawTar: Data, to url: URL) throws {
    var full = rawTar
    full.append(Data(count: 1024)) // EOF two 512-byte zero blocks
    guard let gz = gzopen(url.path, "wb") else {
      throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "gzopen failed"])
    }
    let written: Int32 = full.withUnsafeBytes { ptr in
      guard let base = ptr.baseAddress else { return 0 }
      return gzwrite(gz, base, UInt32(full.count))
    }
    gzclose(gz)
    check(Int(written) == full.count, "gzwrite wrote full tar stream")
  }

  static func makeLegacyV1Backup(plainJsonData: Data, passphrase: String) throws -> Data {
    var salt = Data(count: 16)
    for i in 0..<16 { salt[i] = UInt8(i + 1) }
    let passKey = SymmetricKey(data: Data(passphrase.utf8))
    var current = Data(HMAC<SHA256>.authenticationCode(for: salt + Data([0, 0, 0, 1]), using: passKey))
    var block = current
    for _ in 1..<4096 {
      current = Data(HMAC<SHA256>.authenticationCode(for: current, using: passKey))
      for i in 0..<block.count { block[i] ^= current[i] }
    }
    let key = SymmetricKey(data: block)
    let compressed = try (plainJsonData as NSData).compressed(using: .zlib) as Data
    let sealed = try AES.GCM.seal(compressed, using: key)
    var out = Data("GBIOSBK1".utf8)
    out.append(salt)
    out.append(sealed.combined!)
    return out
  }

  static func main() {
    let fm = FileManager.default
    let workDir = URL(fileURLWithPath: NSTemporaryDirectory())
      .appendingPathComponent("gb-ios-standalone-test-\(UUID().uuidString)", isDirectory: true)
    try! fm.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: workDir) }

    // 1. Multi-record PAX parsing with UTF-8 Chinese long path (>100 bytes) and override order
    run("PAX multi-record UTF-8 long path and later-value overwrite") {
      let longChinesePath =
        "深层目录/中文超长路径测试_第一段_包含多字节字符/" +
        "第二段_确保远超过一百字节限制_避免USTAR截断/" +
        "第三段_最终配置文件_grassbag_ios_runtime.json"
      check(longChinesePath.utf8.count > 140, "test path exceeds 100 UTF-8 bytes")

      var paxPayload = Data()
      paxPayload.append(encodePaxRecord(key: "mtime", value: "1700000123.456"))
      paxPayload.append(encodePaxRecord(key: "path", value: "old/should-be-overwritten.txt"))
      paxPayload.append(encodePaxRecord(key: "uid", value: "0"))
      paxPayload.append(encodePaxRecord(key: "path", value: longChinesePath))

      let parsed = IosTarGzExtractor.parsePaxRecords(paxPayload)
      check(parsed["mtime"] == "1700000123.456", "parsed mtime")
      check(parsed["uid"] == "0", "parsed uid")
      check(parsed["path"] == longChinesePath, "later PAX path overwrote earlier path")

      // End-to-end tar.gz extraction with PAX record
      let content = Data("{\"ok\":true,\"lang\":\"中文\"}\n".utf8)
      var tar = Data()
      tar.append(makeTarHeader(name: "PaxHeader/file", typeFlag: UInt8(ascii: "x"), size: Int64(paxPayload.count)))
      tar.append(padTo512(paxPayload))
      tar.append(makeTarHeader(name: "truncated_placeholder", typeFlag: UInt8(ascii: "0"), size: Int64(content.count)))
      tar.append(padTo512(content))

      let archiveURL = workDir.appendingPathComponent("pax-long-zh.tar.gz")
      let destURL = workDir.appendingPathComponent("out-pax", isDirectory: true)
      try writeTarGz(rawTar: tar, to: archiveURL)
      try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)

      let extractedFile = destURL.appendingPathComponent(longChinesePath)
      check(fm.fileExists(atPath: extractedFile.path), "extracted long UTF-8 PAX file exists")
      check(try Data(contentsOf: extractedFile) == content, "extracted file contents match")
      check(!fm.fileExists(atPath: destURL.appendingPathComponent("truncated_placeholder").path), "placeholder name not used")
    }

    // 2. Absolute symlink Zip-Slip rejection
    run("Absolute symlink Zip-Slip rejected") {
      var tar = Data()
      tar.append(makeTarHeader(name: "evil-abs", typeFlag: UInt8(ascii: "2"), size: 0, linkName: "/etc/passwd"))
      let archiveURL = workDir.appendingPathComponent("abs-symlink.tar.gz")
      let destURL = workDir.appendingPathComponent("out-abs-sym", isDirectory: true)
      try writeTarGz(rawTar: tar, to: archiveURL)

      var rejected = false
      do {
        try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
      } catch IosArchiveError.unsafeArchivePath {
        rejected = true
      }
      check(rejected, "absolute symlink must throw unsafeArchivePath")
      var st = stat()
      check(lstat(destURL.appendingPathComponent("evil-abs").path, &st) != 0, "evil-abs symlink must not be created")
    }

    // 3. Relative escaping symlink Zip-Slip rejection + valid internal relative symlink allowed
    run("Relative escaping symlink rejected while valid internal relative symlink succeeds") {
      // Escaping relative symlink
      var badTar = Data()
      badTar.append(makeTarHeader(name: "sub/escape-rel", typeFlag: UInt8(ascii: "2"), size: 0, linkName: "../../outside.txt"))
      let badArchive = workDir.appendingPathComponent("rel-escape.tar.gz")
      let badDest = workDir.appendingPathComponent("out-rel-bad", isDirectory: true)
      try writeTarGz(rawTar: badTar, to: badArchive)

      var rejected = false
      do {
        try IosTarGzExtractor.extractTarGz(from: badArchive, to: badDest)
      } catch IosArchiveError.unsafeArchivePath {
        rejected = true
      }
      check(rejected, "relative escaping symlink must throw unsafeArchivePath")

      // Valid internal relative symlink (like node_modules/.bin/dsh -> ../@deepseek-ai/dsh/lib/bin.js)
      let payload = Data("console.log('ok')\n".utf8)
      var goodTar = Data()
      goodTar.append(makeTarHeader(name: "pkg/bin.js", typeFlag: UInt8(ascii: "0"), size: Int64(payload.count), mode: 0o755))
      goodTar.append(padTo512(payload))
      goodTar.append(makeTarHeader(name: "bin/run", typeFlag: UInt8(ascii: "2"), size: 0, linkName: "../pkg/bin.js"))
      let goodArchive = workDir.appendingPathComponent("rel-valid.tar.gz")
      let goodDest = workDir.appendingPathComponent("out-rel-good", isDirectory: true)
      try writeTarGz(rawTar: goodTar, to: goodArchive)
      try IosTarGzExtractor.extractTarGz(from: goodArchive, to: goodDest)

      let linkTarget = try fm.destinationOfSymbolicLink(atPath: goodDest.appendingPathComponent("bin/run").path)
      check(linkTarget == "../pkg/bin.js", "valid relative symlink preserved")
    }

    // 4. Intermediate symlink & dangling symlink leaf escape rejection
    run("Pre-existing intermediate symlink escape and dangling leaf symlink blocked") {
      let outsideDir = workDir.appendingPathComponent("outside-zone", isDirectory: true)
      try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)

      let destURL = workDir.appendingPathComponent("out-intermediate", isDirectory: true)
      try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
      try fm.createSymbolicLink(atPath: destURL.appendingPathComponent("hop").path, withDestinationPath: outsideDir.path)

      let evilPayload = Data("pwned".utf8)
      var tar = Data()
      tar.append(makeTarHeader(name: "hop/pwned.txt", typeFlag: UInt8(ascii: "0"), size: Int64(evilPayload.count)))
      tar.append(padTo512(evilPayload))
      let archiveURL = workDir.appendingPathComponent("intermediate-escape.tar.gz")
      try writeTarGz(rawTar: tar, to: archiveURL)

      var rejected = false
      do {
        try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
      } catch IosArchiveError.unsafeArchivePath {
        rejected = true
      }
      check(rejected, "write through escaping intermediate symlink must throw unsafeArchivePath")
      check(!fm.fileExists(atPath: outsideDir.appendingPathComponent("pwned.txt").path), "outside file must not be written")

      // Dangling leaf symlink pointing outside must be replaced safely without following
      let destDangling = workDir.appendingPathComponent("out-dangling", isDirectory: true)
      try fm.createDirectory(at: destDangling, withIntermediateDirectories: true)
      let outsideLeaf = outsideDir.appendingPathComponent("should-not-exist.txt")
      try fm.createSymbolicLink(atPath: destDangling.appendingPathComponent("leaf.txt").path, withDestinationPath: outsideLeaf.path)

      let safePayload = Data("safe-inside".utf8)
      var tar2 = Data()
      tar2.append(makeTarHeader(name: "leaf.txt", typeFlag: UInt8(ascii: "0"), size: Int64(safePayload.count)))
      tar2.append(padTo512(safePayload))
      let archive2 = workDir.appendingPathComponent("dangling-leaf.tar.gz")
      try writeTarGz(rawTar: tar2, to: archive2)
      try IosTarGzExtractor.extractTarGz(from: archive2, to: destDangling)
      check(!fm.fileExists(atPath: outsideLeaf.path), "dangling symlink target outside destination must not be created")
      check(try Data(contentsOf: destDangling.appendingPathComponent("leaf.txt")) == safePayload, "leaf.txt replaced safely inside destination")
    }

    // 5. parseOctal negative base-256 and overflow rejection
    run("parseOctal rejects negative base-256 and overflow values") {
      // Negative two's complement (0xFF...)
      let negBytes: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE, 0x00]
      var negRejected = false
      do {
        _ = try IosTarGzExtractor.parseOctal(negBytes[...])
      } catch IosArchiveError.decompressionFailed {
        negRejected = true
      }
      check(negRejected, "negative base-256 rejected")

      // Overflowing base-256 (> Int64.max)
      let overflowBytes: [UInt8] = [0x80, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
      var overflowRejected = false
      do {
        _ = try IosTarGzExtractor.parseOctal(overflowBytes[...])
      } catch IosArchiveError.decompressionFailed {
        overflowRejected = true
      }
      check(overflowRejected, "overflow base-256 rejected")

      // Valid non-negative base-256 (0x80 ... 0x10 0x00 == 4096)
      let validBase256: [UInt8] = [0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10, 0x00]
      check(try IosTarGzExtractor.parseOctal(validBase256[...]) == 4096, "valid base-256 parses as 4096")

      // End-to-end tar.gz with negative base-256 size header must fail extraction
      var badTar = Data()
      badTar.append(makeTarHeader(name: "neg.bin", typeFlag: UInt8(ascii: "0"), size: 0, rawSizeOverride: negBytes))
      let badArchive = workDir.appendingPathComponent("neg-base256.tar.gz")
      let badDest = workDir.appendingPathComponent("out-neg", isDirectory: true)
      try writeTarGz(rawTar: badTar, to: badArchive)

      var tarRejected = false
      do {
        try IosTarGzExtractor.extractTarGz(from: badArchive, to: badDest)
      } catch IosArchiveError.decompressionFailed {
        tarRejected = true
      }
      check(tarRejected, "tar with negative base-256 size rejected")
    }

    // 6. GBIOSBK2 PBKDF2-100k encryption + GBIOSBK1 legacy decryption compatibility
    run("GBIOSBK2 PBKDF2-HMAC-SHA256 100k round-trip and GBIOSBK1 backward compatibility") {
      let sample = Data("{\"format\":\"grassbag-ios-backup-v1\",\"files\":{\"workspace/demo.txt\":\"aGVsbG8=\"}}".utf8)
      let pass = "StrongPass#2026!"

      let encV2 = try IosTarGzExtractor.encryptBackupBundle(plainJsonData: sample, passphrase: pass)
      check(encV2.prefix(8) == Data("GBIOSBK2".utf8), "new backups use GBIOSBK2 header")
      let decV2 = try IosTarGzExtractor.decryptBackupBundle(encryptedData: encV2, passphrase: pass)
      check(decV2 == sample, "GBIOSBK2 round-trip matches plaintext")

      var wrongPassFailed = false
      do {
        _ = try IosTarGzExtractor.decryptBackupBundle(encryptedData: encV2, passphrase: "wrong-password")
      } catch {
        wrongPassFailed = true
      }
      check(wrongPassFailed, "wrong passphrase fails GBIOSBK2 decryption")

      let legacyV1 = try makeLegacyV1Backup(plainJsonData: sample, passphrase: pass)
      check(legacyV1.prefix(8) == Data("GBIOSBK1".utf8), "legacy fixture uses GBIOSBK1 header")
      let decV1 = try IosTarGzExtractor.decryptBackupBundle(encryptedData: legacyV1, passphrase: pass)
      check(decV1 == sample, "GBIOSBK1 legacy backup remains decryptable")
    }

    // 7. IosLocalHttpServer lock safety, auth, immediate & streaming smoke test
    run("IosLocalHttpServer auth, immediate JSON, streaming NDJSON, and clean stop") {
      let token = "unit-test-token-123"
      let server = IosLocalHttpServer(token: token, maxConcurrentConnections: 8) { req in
        if req.path == "/ping" {
          return .json(200, ["ok": true, "method": req.method])
        }
        if req.path == "/stream" {
          return .stream { writer in
            DispatchQueue.global().async {
              writer.writeNdjson(["type": "stdout", "msg": "chunk1"])
              writer.writeNdjson(["type": "exit", "exitCode": 0])
              writer.finish()
            }
          }
        }
        return .json(404, ["ok": false])
      }
      check(server.start(), "server started")
      let port = server.port
      check(port > 0, "server bound loopback port")
      defer { server.stop() }

      func fetch(_ path: String, auth: String?) -> (Int, String) {
        let sem = DispatchSemaphore(value: 0)
        var status = -1
        var bodyStr = ""
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        if let auth { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        let cfg = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        session.dataTask(with: req) { data, resp, _ in
          status = (resp as? HTTPURLResponse)?.statusCode ?? -1
          bodyStr = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
          sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 5)
        return (status, bodyStr)
      }

      let unauth = fetch("/ping", auth: nil)
      check(unauth.0 == 401, "missing auth returns 401")

      let ping = fetch("/ping", auth: "Bearer \(token)")
      check(ping.0 == 200 && ping.1.contains("\"ok\":true"), "authorized /ping returns 200 JSON")

      let stream = fetch("/stream", auth: "Bearer \(token)")
      check(stream.0 == 200 && stream.1.contains("\"chunk1\"") && stream.1.contains("\"exitCode\":0"), "streaming NDJSON works")

      server.stop()
      check(server.port == 0, "stop resets port to 0")
    }

    print("ALL \(passed) STANDALONE SWIFT TESTS PASSED")
  }
}
