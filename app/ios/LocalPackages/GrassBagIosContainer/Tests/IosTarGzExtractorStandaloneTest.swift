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

  static func writeRawTarGz(rawTar: Data, to url: URL) throws {
    guard let gz = gzopen(url.path, "wb") else {
      throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "gzopen failed"])
    }
    let written: Int32 = rawTar.withUnsafeBytes { ptr in
      guard let base = ptr.baseAddress else { return 0 }
      return gzwrite(gz, base, UInt32(rawTar.count))
    }
    gzclose(gz)
    check(Int(written) == rawTar.count, "gzwrite wrote exact raw tar stream")
  }

  static func writeTarGz(rawTar: Data, to url: URL) throws {
    var full = rawTar
    full.append(Data(count: 1024)) // EOF two 512-byte zero blocks
    try writeRawTarGz(rawTar: full, to: url)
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

  static func connectLoopback(_ port: UInt16) -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    check(fd >= 0, "socket() succeeded")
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
    check(rc == 0, "connect() to 127.0.0.1:\(port) succeeded (errno=\(errno))")
    return fd
  }

  static func sendAllRaw(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var sent = 0
      while sent < data.count {
        let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
        if n < 0 && errno == EINTR { continue }
        check(n > 0, "sendAllRaw wrote bytes")
        sent += n
      }
    }
  }

  static func readAllRaw(_ fd: Int32) -> String {
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
      let n = Darwin.recv(fd, &buf, buf.count, 0)
      if n > 0 {
        out.append(buf, count: n)
      } else if n < 0 && errno == EINTR {
        continue
      } else {
        break
      }
    }
    return String(decoding: out, as: UTF8.self)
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

    // 8. Oversized initial recv buffer Content-Length exact truncation test
    run("IosLocalHttpServer truncates oversized initial recv buffer strictly to Content-Length") {
      let token = "cl-truncate-token-456"
      let server = IosLocalHttpServer(token: token, maxConcurrentConnections: 8) { req in
        if req.path == "/echo-json" {
          if req.body.isEmpty {
            return .json(200, ["ok": true, "bodyLen": 0, "raw": ""])
          }
          guard let obj = try? JSONSerialization.jsonObject(with: req.body, options: []) as? [String: Any] else {
            return .json(400, ["ok": false, "error": "invalid_json", "bodyLen": req.body.count])
          }
          return .json(200, [
            "ok": true,
            "bodyLen": req.body.count,
            "hello": obj["hello"] ?? "",
            "raw": String(data: req.body, encoding: .utf8) ?? ""
          ])
        }
        return .json(404, ["ok": false])
      }
      check(server.start(), "server started for Content-Length truncation test")
      let port = server.port
      defer { server.stop() }

      // Case A: valid JSON body followed immediately by trailing garbage in the same TCP packet
      do {
        let jsonBody = "{\"hello\":\"world\"}"
        let payload =
          "POST /echo-json HTTP/1.1\r\n" +
          "Host: 127.0.0.1:\(port)\r\n" +
          "Authorization: Bearer \(token)\r\n" +
          "Content-Length: \(jsonBody.utf8.count)\r\n" +
          "\r\n" +
          jsonBody +
          "TRAILING_GARBAGE_MUST_NOT_POLLUTE_BODY_1234567890"
        let fd = connectLoopback(port)
        defer { Darwin.close(fd) }
        sendAllRaw(fd, Data(payload.utf8))
        let resp = readAllRaw(fd)
        check(resp.hasPrefix("HTTP/1.1 200 OK"), "oversized initial recv returns 200, got: \(resp)")
        check(resp.contains("\"bodyLen\":\(jsonBody.utf8.count)"), "body length matches exact Content-Length")
        check(resp.contains("\"hello\":\"world\""), "JSON parsed cleanly without trailing bytes")
        check(!resp.contains("TRAILING_GARBAGE"), "trailing bytes never leaked into request body")
      }

      // Case B: Content-Length: 0 with trailing bytes in the same TCP packet
      do {
        let payload =
          "POST /echo-json HTTP/1.1\r\n" +
          "Host: 127.0.0.1:\(port)\r\n" +
          "Authorization: Bearer \(token)\r\n" +
          "Content-Length: 0\r\n" +
          "\r\n" +
          "UNEXPECTED_TRAILING_AFTER_ZERO_CL"
        let fd = connectLoopback(port)
        defer { Darwin.close(fd) }
        sendAllRaw(fd, Data(payload.utf8))
        let resp = readAllRaw(fd)
        check(resp.hasPrefix("HTTP/1.1 200 OK"), "Content-Length 0 with trailing bytes returns 200")
        check(resp.contains("\"bodyLen\":0"), "Content-Length 0 yields empty body")
      }

      // Case C: built-in /v1/python/exec route with trailing bytes after JSON body must not fail with invalid_json_body
      do {
        let jsonBody = "{\"args\":[\"-c\",\"print(1)\"]}"
        let payload =
          "POST /v1/python/exec HTTP/1.1\r\n" +
          "Host: 127.0.0.1:\(port)\r\n" +
          "Authorization: Bearer \(token)\r\n" +
          "Content-Length: \(jsonBody.utf8.count)\r\n" +
          "\r\n" +
          jsonBody +
          "EXTRA_PIPELINED_GARBAGE"
        let fd = connectLoopback(port)
        defer { Darwin.close(fd) }
        sendAllRaw(fd, Data(payload.utf8))
        let resp = readAllRaw(fd)
        check(resp.hasPrefix("HTTP/1.1 200 OK"), "/v1/python/exec with trailing bytes parses JSON cleanly, got: \(resp)")
        check(!resp.contains("invalid_json_body"), "/v1/python/exec did not fail JSON parsing")
      }
    }

    // 9. Concurrent streaming writes during server.stop() single-ownership FD race test
    run("IosLocalHttpServer stop() during concurrent streaming writes avoids FD reuse race") {
      let token = "stream-stop-race-789"
      let rounds = 4
      let streamsPerRound = 6

      for round in 0..<rounds {
        let startedGroup = DispatchGroup()
        let writersDoneGroup = DispatchGroup()
        let stateLock = NSLock()
        var startedCount = 0

        let server = IosLocalHttpServer(token: token, maxConcurrentConnections: 16) { req in
          if req.path == "/stream-race" {
            return .stream { writer in
              stateLock.lock()
              let shouldSignal = startedCount < streamsPerRound
              startedCount += 1
              stateLock.unlock()
              if shouldSignal {
                startedGroup.leave()
              }
              writersDoneGroup.enter()
              DispatchQueue.global(qos: .userInitiated).async {
                defer {
                  writer.finish()
                  writersDoneGroup.leave()
                }
                let pad = String(repeating: "x", count: 512)
                for seq in 0..<2000 {
                  if writer.isClosed { break }
                  writer.writeNdjson(["round": round, "seq": seq, "pad": pad])
                  if seq % 16 == 0 {
                    usleep(1000)
                  }
                }
              }
            }
          }
          return .json(404, ["ok": false])
        }

        check(server.start(), "race round \(round) server started")
        let port = server.port

        var clientFds: [Int32] = []
        let readersDoneGroup = DispatchGroup()

        for _ in 0..<streamsPerRound {
          startedGroup.enter()
          let cfd = connectLoopback(port)
          clientFds.append(cfd)
          let reqText =
            "GET /stream-race HTTP/1.1\r\n" +
            "Host: 127.0.0.1:\(port)\r\n" +
            "Authorization: Bearer \(token)\r\n" +
            "\r\n"
          sendAllRaw(cfd, Data(reqText.utf8))
          readersDoneGroup.enter()
          DispatchQueue.global(qos: .userInitiated).async {
            _ = readAllRaw(cfd)
            readersDoneGroup.leave()
          }
        }

        check(startedGroup.wait(timeout: .now() + 5.0) == .success, "all streams started in round \(round)")
        usleep(15_000) // Let streaming writers actively send chunks

        // Open canary pipes concurrently with stop() to detect any cross-thread close(fd) + FD reuse write pollution
        var canaryPipes: [(Int32, Int32)] = []
        server.stop()
        for _ in 0..<12 {
          var fds: [Int32] = [-1, -1]
          if Darwin.pipe(&fds) == 0 {
            _ = fcntl(fds[0], F_SETFL, O_NONBLOCK)
            canaryPipes.append((fds[0], fds[1]))
          }
        }

        check(readersDoneGroup.wait(timeout: .now() + 5.0) == .success, "all stream clients saw EOF promptly after stop() in round \(round)")
        check(writersDoneGroup.wait(timeout: .now() + 5.0) == .success, "all stream writers exited cleanly after stop() in round \(round)")

        // Verify zero stray bytes were ever written into newly allocated canary pipes
        var probe = [UInt8](repeating: 0, count: 64)
        for (rfd, wfd) in canaryPipes {
          let n = Darwin.read(rfd, &probe, probe.count)
          check(n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK), "canary pipe must never receive stray HTTP/NDJSON writes")
          Darwin.close(rfd)
          Darwin.close(wfd)
        }
        for cfd in clientFds {
          Darwin.close(cfd)
        }
      }
    }

    // 10. Host classification: loopback, unspecified, link-local/metadata, private LAN/ULA/CGNAT, IPv4-mapped/RFC2765/NAT64/6to4/Teredo IPv6
    run("IosRuntimeDownloadPolicy classifies loopback, unspecified, link-local/metadata, private LAN, ULA, CGNAT and embedded-IPv4 IPv6") {
      for h in [
        "127.0.0.1", "127.0.1.1", "127.255.255.254", "127.1",
        "0177.0.0.1", "0x7f.0.0.1", "2130706433",
        "localhost", "LOCALHOST.", "sub.localhost", "a.b.localhost.",
        "::1", "[::1]", "::ffff:127.0.0.1", "[::ffff:127.0.0.1]", "::ffff:7f00:1",
        "::ffff:0:127.0.0.1", "[::ffff:0:7f00:1]",
        "64:ff9b::127.0.0.1", "[64:ff9b::7f00:1]",
        "64:ff9b:1::127.0.0.1", "[64:ff9b:1::7f00:1]",
        "2002:7f00:0001::1", "[2002:7f00:1::1]",
        "2001:0000:4136:e378:8000:63bf:80ff:fffe", "[2001:0:4136:e378:8000:63bf:80ff:fffe]",
      ] {
        check(IosRuntimeDownloadPolicy.isLoopbackHost(h), "expected loopback host: \(h)")
      }
      for h in ["192.168.1.1", "10.0.0.1", "169.254.169.254", "100.100.100.200", "0.0.0.0", "::", "github.com", "notlocalhost"] {
        check(!IosRuntimeDownloadPolicy.isLoopbackHost(h), "expected non-loopback host: \(h)")
      }

      for h in [
        "0.0.0.0", "0.1.2.3", "0", "::", "[::]", "::ffff:0.0.0.0", "[::ffff:0.0.0.0]",
        "::ffff:0:0.0.0.0", "64:ff9b::0.0.0.0", "64:ff9b:1::0.0.0.0",
        "2002:0000:0000::1", "2001:0000:4136:e378:8000:63bf:ffff:ffff",
      ] {
        check(IosRuntimeDownloadPolicy.isUnspecifiedHost(h), "expected unspecified host: \(h)")
      }
      for h in ["127.0.0.1", "::1", "8.8.8.8", "github.com"] {
        check(!IosRuntimeDownloadPolicy.isUnspecifiedHost(h), "expected non-unspecified host: \(h)")
      }

      for h in [
        "169.254.169.254", "169.254.0.1", "169.254.255.254",
        "100.100.100.200", "0x64.0x64.0x64.0xc8", "1684301000",
        "fe80::1", "[fe80::1]", "[fe80::1%en0]", "[fe80::1%25en0]", "febf::1",
        "fec0::1", "[fec0::1]", "feff::1",
        "fd00:ec2::254", "[fd00:ec2::254]", "FD00:0EC2::0254", "[fd00:ec2:0:0:0:0:0:254%en0]",
        "ff02::1", "[ff00::1]", "100::1", "2001:db8::1", "2001:2::1", "2001:10::1", "2001:20::1",
        "224.0.0.1", "239.255.255.250", "240.0.0.1", "255.255.255.255",
        "192.0.2.1", "198.18.0.1", "198.51.100.1", "203.0.113.1",
        "::ffff:169.254.169.254", "[::ffff:169.254.169.254]", "::ffff:a9fe:a9fe",
        "::ffff:100.100.100.200", "::ffff:0:169.254.169.254", "::ffff:0:100.100.100.200",
        "64:ff9b::169.254.169.254", "[64:ff9b::a9fe:a9fe]", "64:ff9b::100.100.100.200",
        "64:ff9b:1::169.254.169.254", "64:ff9b:1::100.100.100.200",
        "2002:a9fe:a9fe::1", "[2002:6464:64c8::1]",
        "2001:0000:4136:e378:8000:63bf:5601:5601",
        "2001:0000:4136:e378:8000:63bf:9b9b:9b37",
        "metadata.google.internal", "metadata.google.internal.", "metadata.goog", "metadata.azure.internal",
      ] {
        check(IosRuntimeDownloadPolicy.isLinkLocalOrMetadataHost(h), "expected link-local/metadata/reserved host: \(h)")
      }
      for h in [
        "169.253.0.1", "169.255.0.1", "fe00::1", "127.0.0.1", "github.com",
        "10.0.0.1", "172.16.0.1", "192.168.1.1", "100.64.0.1", "100.100.100.201",
        "fd00::1", "fd00:ec2::253",
        "64:ff9b::8.8.8.8", "2002:0808:0808::1", "2001:0000:4136:e378:8000:63bf:f7f7:f7f7",
      ] {
        check(!IosRuntimeDownloadPolicy.isLinkLocalOrMetadataHost(h), "expected non-link-local/metadata host: \(h)")
      }

      for h in [
        "10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.50",
        "100.64.0.1", "100.127.255.254",
        "fc00::1", "[fc00::1]", "fd12:3456:789a::1",
        "::ffff:10.0.0.8", "[::ffff:192.168.1.50]", "::ffff:100.64.0.1",
        "::ffff:0:10.0.0.8", "64:ff9b::10.0.0.8", "64:ff9b:1::192.168.1.50",
        "2002:0a00:0001::1", "2001:0000:4136:e378:8000:63bf:f5ff:fffe",
        "macbook.local", "dev.local.",
      ] {
        check(IosRuntimeDownloadPolicy.isPrivateLanHost(h), "expected private/ULA/CGNAT host: \(h)")
      }
      for h in [
        "8.8.8.8", "1.1.1.1", "172.15.0.1", "172.32.0.1", "100.63.255.255", "100.128.0.1",
        "2606:4700::1111", "64:ff9b::8.8.8.8", "2002:0808:0808::1", "github.com",
      ] {
        check(!IosRuntimeDownloadPolicy.isPrivateLanHost(h), "expected public host: \(h)")
      }
    }

    // 11. Redirect SSRF, userinfo, protocol downgrade, metadata, and multi-hop initialURL boundary checks
    run("IosRuntimeDownloadPolicy.isSafeRedirect blocks SSRF, userinfo, downgrade, metadata and embedded-IPv4 IPv6") {
      let publicHttps = URL(string: "https://github.com/moduqishi/grassbag/releases/download/r2/a.gbag")!
      let publicHttpsCdn = URL(string: "https://release-assets.githubusercontent.com/file.gbag")!
      let publicHttp = URL(string: "http://release-assets.githubusercontent.com/file.gbag")!
      let lanHttp = URL(string: "http://192.168.1.10:8080/a.gbag")!
      let lanHttpNext = URL(string: "http://192.168.1.10:8080/files/a.gbag")!
      let loopbackHttp = URL(string: "http://127.0.0.1:8080/a.gbag")!

      // Allowed redirects
      check(
        IosRuntimeDownloadPolicy.isSafeRedirect(from: publicHttps, to: publicHttpsCdn, initialURL: publicHttps),
        "public HTTPS -> public HTTPS allowed"
      )
      check(
        IosRuntimeDownloadPolicy.isSafeRedirect(from: lanHttp, to: lanHttpNext, initialURL: lanHttp),
        "LAN HTTP -> LAN HTTP allowed"
      )
      check(
        IosRuntimeDownloadPolicy.isSafeRedirect(from: lanHttp, to: publicHttpsCdn, initialURL: lanHttp),
        "LAN HTTP -> public HTTPS allowed"
      )

      // Blocked: protocol downgrade & non-HTTP(S) schemes
      check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: publicHttps, to: publicHttp, initialURL: publicHttps), "HTTPS -> HTTP public downgrade blocked")
      check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: publicHttps, to: loopbackHttp, initialURL: publicHttps), "HTTPS -> HTTP loopback downgrade blocked")
      check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: lanHttp, to: publicHttp, initialURL: lanHttp), "LAN HTTP -> public HTTP blocked")
      check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: publicHttps, to: URL(string: "file:///etc/passwd")!, initialURL: publicHttps), "file:// redirect blocked")
      check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: publicHttps, to: URL(string: "ftp://example.com/a.gbag")!, initialURL: publicHttps), "ftp:// redirect blocked")

      // Blocked: embedded userinfo
      for credUrl in [
        "https://user:pass@release-assets.githubusercontent.com/a.gbag",
        "https://user@release-assets.githubusercontent.com/a.gbag",
        "https://@release-assets.githubusercontent.com/a.gbag",
      ] {
        check(
          !IosRuntimeDownloadPolicy.isSafeRedirect(from: publicHttps, to: URL(string: credUrl)!, initialURL: publicHttps),
          "userinfo redirect must be blocked: \(credUrl)"
        )
      }

      // Blocked: link-local / cloud metadata / site-local / multicast / reserved and unspecified in ALL scenarios (even from loopback/LAN)
      for forbiddenTarget in [
        "https://169.254.169.254/latest/meta-data/",
        "http://169.254.169.254/latest/meta-data/",
        "https://100.100.100.200/latest/meta-data/",
        "http://100.100.100.200/latest/meta-data/",
        "https://[fd00:ec2::254]/latest/meta-data/",
        "http://[fd00:ec2::254]/latest/meta-data/",
        "https://[fe80::1]/meta",
        "https://[fec0::1]/site-local",
        "https://[ff02::1]/multicast",
        "https://224.0.0.1/multicast",
        "https://[::ffff:169.254.169.254]/latest/meta-data/",
        "https://[::ffff:100.100.100.200]/latest/meta-data/",
        "https://[::ffff:0:169.254.169.254]/latest/meta-data/",
        "https://[::ffff:0:100.100.100.200]/latest/meta-data/",
        "https://[64:ff9b::169.254.169.254]/latest/meta-data/",
        "https://[64:ff9b:1::169.254.169.254]/latest/meta-data/",
        "https://[64:ff9b::100.100.100.200]/latest/meta-data/",
        "https://[2002:a9fe:a9fe::1]/latest/meta-data/",
        "https://[2002:6464:64c8::1]/latest/meta-data/",
        "https://[2001:0:4136:e378:8000:63bf:5601:5601]/latest/meta-data/",
        "https://[2001:0:4136:e378:8000:63bf:9b9b:9b37]/latest/meta-data/",
        "https://metadata.google.internal/computeMetadata/v1/",
        "https://0.0.0.0/a.gbag",
        "http://0.0.0.0:8080/a.gbag",
        "https://[::]/a.gbag",
        "https://[::ffff:0.0.0.0]/a.gbag",
        "https://[64:ff9b::0.0.0.0]/a.gbag",
      ] {
        let target = URL(string: forbiddenTarget)!
        check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: publicHttps, to: target, initialURL: publicHttps), "public -> metadata/unspecified blocked: \(forbiddenTarget)")
        check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: lanHttp, to: target, initialURL: lanHttp), "LAN -> metadata/unspecified blocked: \(forbiddenTarget)")
        check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: loopbackHttp, to: target, initialURL: loopbackHttp), "loopback -> metadata/unspecified blocked: \(forbiddenTarget)")
      }

      // Blocked: public origin -> loopback / private LAN / ULA / CGNAT / embedded-IPv4 IPv6 SSRF
      for ssrfTarget in [
        "https://127.0.0.1/secret",
        "https://127.0.1.1/secret",
        "https://localhost/secret",
        "https://admin.localhost/secret",
        "https://[::1]/secret",
        "https://[::ffff:127.0.0.1]/secret",
        "https://[::ffff:7f00:1]/secret",
        "https://[::ffff:0:127.0.0.1]/secret",
        "https://[64:ff9b::127.0.0.1]/secret",
        "https://[64:ff9b:1::127.0.0.1]/secret",
        "https://[2002:7f00:1::1]/secret",
        "https://[2001:0:4136:e378:8000:63bf:80ff:fffe]/secret",
        "https://0177.0.0.1/secret",
        "https://192.168.1.1/router",
        "https://10.0.0.1/internal",
        "https://172.16.0.1/internal",
        "https://100.64.0.1/cgnat",
        "https://[fc00::1]/ula",
        "https://[fd12:3456:789a::1]/ula",
        "https://[::ffff:10.0.0.1]/mapped-private",
        "https://[::ffff:0:10.0.0.1]/siit-private",
        "https://[64:ff9b::10.0.0.1]/nat64-private",
        "https://[64:ff9b:1::192.168.1.1]/nat64-local-private",
        "https://[2002:0a00:1::1]/6to4-private",
        "https://[2001:0:4136:e378:8000:63bf:f5ff:fffe]/teredo-private",
        "https://macbook.local/internal",
      ] {
        let target = URL(string: ssrfTarget)!
        check(
          !IosRuntimeDownloadPolicy.isSafeRedirect(from: publicHttps, to: target, initialURL: publicHttps),
          "public -> private/loopback SSRF blocked: \(ssrfTarget)"
        )
      }

      // Multi-hop boundary: LAN -> public HTTPS -> private/loopback must be blocked because current hop is public
      check(
        !IosRuntimeDownloadPolicy.isSafeRedirect(
          from: publicHttpsCdn,
          to: URL(string: "https://127.0.0.1/secret")!,
          initialURL: lanHttp
        ),
        "LAN -> public -> loopback bounce blocked"
      )
      // Multi-hop boundary: public initialURL -> HTTPS downgrade blocked even if current hop were somehow http
      check(
        !IosRuntimeDownloadPolicy.isSafeRedirect(
          from: lanHttp,
          to: lanHttpNext,
          initialURL: publicHttps
        ),
        "public HTTPS initialURL -> LAN HTTP target blocked"
      )
    }

    // 12. Custom mirror URL validation blocks link-local/metadata, IMDS, site-local, multicast/reserved, embedded-IPv4 metadata, unspecified and userinfo
    run("Custom mirror URL validation blocks link-local/metadata, IMDS, site-local, multicast/reserved, unspecified and userinfo") {
      for badMirror in [
        "http://169.254.169.254/latest",
        "https://169.254.169.254/latest",
        "http://100.100.100.200/latest",
        "https://100.100.100.200/latest",
        "http://[fd00:ec2::254]/latest",
        "https://[fd00:ec2::254]/latest",
        "http://[fe80::1]:8080",
        "https://[fe80::1]/mirror",
        "http://[fec0::1]:8080",
        "https://[fec0::1]/mirror",
        "https://[ff02::1]/mirror",
        "https://224.0.0.1/mirror",
        "https://240.0.0.1/mirror",
        "https://[2001:db8::1]/mirror",
        "https://[::ffff:169.254.169.254]/mirror",
        "https://[::ffff:100.100.100.200]/mirror",
        "https://[::ffff:0:169.254.169.254]/mirror",
        "https://[::ffff:0:100.100.100.200]/mirror",
        "https://[64:ff9b::169.254.169.254]/mirror",
        "https://[64:ff9b:1::169.254.169.254]/mirror",
        "https://[64:ff9b::100.100.100.200]/mirror",
        "https://[2002:a9fe:a9fe::1]/mirror",
        "https://[2002:6464:64c8::1]/mirror",
        "https://[2001:0:4136:e378:8000:63bf:5601:5601]/mirror",
        "https://[2001:0:4136:e378:8000:63bf:9b9b:9b37]/mirror",
        "https://metadata.google.internal",
        "http://0.0.0.0:8080",
        "https://[::]/mirror",
        "https://user:pass@mirror.example.com",
        "http://user@127.0.0.1:8080",
      ] {
        if case .success(let v) = IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl(badMirror) {
          check(false, "validateAndNormalizeCustomMirrorUrl must reject \(badMirror), got \(v)")
        }
        if let u = URL(string: badMirror) {
          check(!IosRuntimeDownloadPolicy.isAllowedCustomMirrorURL(u), "isAllowedCustomMirrorURL must reject \(badMirror)")
        }
      }

      for goodMirror in [
        "http://127.0.1.1:8080/rt",
        "http://dev.localhost:8080/rt",
        "http://[::1]:8080/rt",
        "http://10.0.0.2:8080/rt",
        "http://172.16.0.5:8080/rt",
        "http://192.168.1.20:8080/rt",
        "http://100.64.1.2:8080/rt",
        "http://[fd00::1]:8080/rt",
        "https://gh-proxy.org",
      ] {
        if case .failure(let err) = IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl(goodMirror) {
          check(false, "expected valid custom mirror \(goodMirror), got \(err.localizedDescription)")
        }
        if let u = URL(string: goodMirror) {
          check(IosRuntimeDownloadPolicy.isAllowedCustomMirrorURL(u), "isAllowedCustomMirrorURL must allow \(goodMirror)")
        }
      }
    }

    // 13. Cross-origin detection and sensitive request header stripping
    run("Cross-origin redirect strips Authorization, Cookie, Proxy-Authorization while preserving same-origin headers") {
      let origin = URL(string: "https://github.com/moduqishi/grassbag/releases/download/r2/a.gbag")!
      let sameOriginExplicitPort = URL(string: "https://github.com:443/other/path.gbag")!
      let crossHost = URL(string: "https://release-assets.githubusercontent.com/file.gbag")!
      let crossPort = URL(string: "https://github.com:8443/other/path.gbag")!

      check(IosRuntimeDownloadPolicy.isSameOrigin(origin, sameOriginExplicitPort), "same host + default port 443 is same-origin")
      check(!IosRuntimeDownloadPolicy.isSameOrigin(origin, crossHost), "different host is cross-origin")
      check(!IosRuntimeDownloadPolicy.isSameOrigin(origin, crossPort), "different port is cross-origin")

      var req = URLRequest(url: crossHost)
      req.setValue("Bearer secret-token", forHTTPHeaderField: "Authorization")
      req.setValue("session=abc123", forHTTPHeaderField: "Cookie")
      req.setValue("Basic cHJveHk6cGFzcw==", forHTTPHeaderField: "Proxy-Authorization")
      req.setValue("api-key-999", forHTTPHeaderField: "X-Api-Key")
      req.setValue("GrassBag-iOS/1.0", forHTTPHeaderField: "User-Agent")
      req.setValue("bytes=1024-", forHTTPHeaderField: "Range")
      req.httpShouldHandleCookies = true

      // Cross-origin redirect must strip sensitive headers and disable cookies
      let stripped = IosRuntimeDownloadPolicy.sanitizedRedirectRequest(
        req,
        from: origin,
        to: crossHost,
        initialURL: origin
      )
      check(stripped.value(forHTTPHeaderField: "Authorization") == nil, "Authorization stripped on cross-origin redirect")
      check(stripped.value(forHTTPHeaderField: "Cookie") == nil, "Cookie stripped on cross-origin redirect")
      check(stripped.value(forHTTPHeaderField: "Proxy-Authorization") == nil, "Proxy-Authorization stripped on cross-origin redirect")
      check(stripped.value(forHTTPHeaderField: "X-Api-Key") == nil, "X-Api-Key stripped on cross-origin redirect")
      check(!stripped.httpShouldHandleCookies, "httpShouldHandleCookies disabled on cross-origin redirect")
      check(stripped.value(forHTTPHeaderField: "User-Agent") == "GrassBag-iOS/1.0", "User-Agent preserved")
      check(stripped.value(forHTTPHeaderField: "Range") == "bytes=1024-", "Range preserved")

      // Same-origin redirect keeps headers intact
      var sameReq = req
      sameReq.url = sameOriginExplicitPort
      let preserved = IosRuntimeDownloadPolicy.sanitizedRedirectRequest(
        sameReq,
        from: origin,
        to: sameOriginExplicitPort,
        initialURL: origin
      )
      check(preserved.value(forHTTPHeaderField: "Authorization") == "Bearer secret-token", "same-origin preserves Authorization")
      check(preserved.value(forHTTPHeaderField: "Cookie") == "session=abc123", "same-origin preserves Cookie")
      check(preserved.httpShouldHandleCookies, "same-origin preserves httpShouldHandleCookies")

      // Multi-hop: currentURL == nextURL (same host) but initialURL was different origin -> still strips
      let multiHopStripped = IosRuntimeDownloadPolicy.sanitizedRedirectRequest(
        req,
        from: crossHost,
        to: crossHost,
        initialURL: origin
      )
      check(multiHopStripped.value(forHTTPHeaderField: "Authorization") == nil, "multi-hop cross-origin from initialURL strips Authorization")
      check(multiHopStripped.value(forHTTPHeaderField: "Cookie") == nil, "multi-hop cross-origin from initialURL strips Cookie")
    }

    // 14. Truncated TAR header rejected with decompressionFailed
    run("Truncated TAR header throws decompressionFailed instead of silent success") {
      let okContent = Data("hello\n".utf8)
      var tar = Data()
      tar.append(makeTarHeader(name: "ok.txt", typeFlag: UInt8(ascii: "0"), size: Int64(okContent.count)))
      tar.append(padTo512(okContent))
      // Append a non-empty truncated 200-byte TAR header (0 < count < 512)
      let partialHdr = makeTarHeader(name: "cut.txt", typeFlag: UInt8(ascii: "0"), size: 10).prefix(200)
      tar.append(partialHdr)

      let archiveURL = workDir.appendingPathComponent("truncated-header.tar.gz")
      let destURL = workDir.appendingPathComponent("out-trunc-hdr", isDirectory: true)
      try writeRawTarGz(rawTar: tar, to: archiveURL)

      var rejected = false
      do {
        try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
      } catch IosArchiveError.decompressionFailed {
        rejected = true
      }
      check(rejected, "truncated TAR header must throw decompressionFailed")
    }

    // 15. Truncated PAX & GNU LongName metadata payloads and truncated file padding rejected
    run("Truncated PAX/LongName metadata payloads and padding blocks throw decompressionFailed") {
      // Case A: Truncated PAX payload
      let paxPayload = encodePaxRecord(key: "path", value: "deep/very_long_name_for_pax_truncation_test.txt")
      var paxTar = Data()
      paxTar.append(makeTarHeader(name: "PaxHeader/x", typeFlag: UInt8(ascii: "x"), size: Int64(paxPayload.count)))
      // Only write half of the 512-byte padded metadata block
      paxTar.append(paxPayload.prefix(max(1, paxPayload.count / 2)))
      let paxArchive = workDir.appendingPathComponent("truncated-pax.tar.gz")
      let paxDest = workDir.appendingPathComponent("out-trunc-pax", isDirectory: true)
      try writeRawTarGz(rawTar: paxTar, to: paxArchive)

      var paxRejected = false
      do {
        try IosTarGzExtractor.extractTarGz(from: paxArchive, to: paxDest)
      } catch IosArchiveError.decompressionFailed {
        paxRejected = true
      }
      check(paxRejected, "truncated PAX metadata payload must throw decompressionFailed")

      // Case B: Truncated GNU LongName ('L') payload
      let longNameBytes = Data("dir/gnu_long_name_truncated_test_file.txt\0".utf8)
      var gnuTar = Data()
      gnuTar.append(makeTarHeader(name: "././@LongLink", typeFlag: UInt8(ascii: "L"), size: Int64(longNameBytes.count)))
      gnuTar.append(longNameBytes.prefix(10))
      let gnuArchive = workDir.appendingPathComponent("truncated-gnu-longname.tar.gz")
      let gnuDest = workDir.appendingPathComponent("out-trunc-gnu", isDirectory: true)
      try writeRawTarGz(rawTar: gnuTar, to: gnuArchive)

      var gnuRejected = false
      do {
        try IosTarGzExtractor.extractTarGz(from: gnuArchive, to: gnuDest)
      } catch IosArchiveError.decompressionFailed {
        gnuRejected = true
      }
      check(gnuRejected, "truncated GNU LongName metadata payload must throw decompressionFailed")

      // Case C: Truncated regular file padding block
      let body = Data("abc".utf8)
      var padTar = Data()
      padTar.append(makeTarHeader(name: "short-pad.txt", typeFlag: UInt8(ascii: "0"), size: Int64(body.count)))
      padTar.append(body)
      padTar.append(Data(count: 100)) // Missing remaining 409 padding bytes
      let padArchive = workDir.appendingPathComponent("truncated-pad.tar.gz")
      let padDest = workDir.appendingPathComponent("out-trunc-pad", isDirectory: true)
      try writeRawTarGz(rawTar: padTar, to: padArchive)

      var padRejected = false
      do {
        try IosTarGzExtractor.extractTarGz(from: padArchive, to: padDest)
      } catch IosArchiveError.decompressionFailed {
        padRejected = true
      }
      check(padRejected, "truncated file padding block must throw decompressionFailed")
    }

    // 16. Corrupted gzip trailer (CRC32/ISIZE) rejected with decompressionFailed
    run("Corrupted gzip trailer CRC32/ISIZE throws decompressionFailed") {
      let body = Data("gzip integrity check payload\n".utf8)
      var tar = Data()
      tar.append(makeTarHeader(name: "data.txt", typeFlag: UInt8(ascii: "0"), size: Int64(body.count)))
      tar.append(padTo512(body))

      let archiveURL = workDir.appendingPathComponent("corrupt-trailer.tar.gz")
      let destURL = workDir.appendingPathComponent("out-corrupt-gz", isDirectory: true)
      try writeTarGz(rawTar: tar, to: archiveURL)

      // Flip a bit in the last 8 bytes (gzip CRC32/ISIZE trailer)
      var gzData = try Data(contentsOf: archiveURL)
      check(gzData.count > 18, "valid gzip file has header + trailer")
      gzData[gzData.count - 5] ^= 0xFF
      try gzData.write(to: archiveURL)

      var rejected = false
      do {
        try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
      } catch IosArchiveError.decompressionFailed {
        rejected = true
      }
      check(rejected, "corrupted gzip trailer must throw decompressionFailed")
    }

    // 17. Deferred forward-referenced hardlink resolves cleanly after archive extraction
    run("Deferred forward-referenced hardlink resolves to regular file with shared inode") {
      let content = Data("forward hardlink target content\n".utf8)
      var tar = Data()
      // Hardlink appears BEFORE its target regular file
      tar.append(makeTarHeader(name: "links/alias.txt", typeFlag: UInt8(ascii: "1"), size: 0, linkName: "real/source.txt"))
      tar.append(makeTarHeader(name: "real/source.txt", typeFlag: UInt8(ascii: "0"), size: Int64(content.count), mode: 0o755))
      tar.append(padTo512(content))

      let archiveURL = workDir.appendingPathComponent("forward-hardlink.tar.gz")
      let destURL = workDir.appendingPathComponent("out-forward-hl", isDirectory: true)
      try writeTarGz(rawTar: tar, to: archiveURL)
      try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)

      let srcURL = destURL.appendingPathComponent("real/source.txt")
      let dstURL = destURL.appendingPathComponent("links/alias.txt")
      check(try Data(contentsOf: dstURL) == content, "deferred hardlink has matching content")

      var stSrc = stat()
      var stDst = stat()
      check(lstat(srcURL.path, &stSrc) == 0 && lstat(dstURL.path, &stDst) == 0, "lstat succeeded for both source and hardlink")
      check(stSrc.st_ino == stDst.st_ino, "deferred hardlink shares inode with source file")
      check((stSrc.st_mode & 0o777) == 0o755, "fchmod preserved executable 0755 mode on source file")
    }

    // 18. Hardlinks pointing to symlinks, directories, or escaping paths are blocked
    run("Hardlinks targeting symlink, directory, or escaping path are rejected") {
      // Case A: Hardlink targeting a symlink inside destination (both immediate and forward)
      do {
        let payload = Data("real".utf8)
        var tar = Data()
        tar.append(makeTarHeader(name: "real.txt", typeFlag: UInt8(ascii: "0"), size: Int64(payload.count)))
        tar.append(padTo512(payload))
        tar.append(makeTarHeader(name: "sym.txt", typeFlag: UInt8(ascii: "2"), size: 0, linkName: "real.txt"))
        tar.append(makeTarHeader(name: "hl-to-sym.txt", typeFlag: UInt8(ascii: "1"), size: 0, linkName: "sym.txt"))

        let archiveURL = workDir.appendingPathComponent("hl-sym.tar.gz")
        let destURL = workDir.appendingPathComponent("out-hl-sym", isDirectory: true)
        try writeTarGz(rawTar: tar, to: archiveURL)

        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.unsafeArchivePath {
          rejected = true
        }
        check(rejected, "hardlink targeting symlink must throw unsafeArchivePath")
      }

      // Case B: Hardlink targeting a directory (must fail S_IFREG check)
      do {
        var tar = Data()
        tar.append(makeTarHeader(name: "subdir/", typeFlag: UInt8(ascii: "5"), size: 0, mode: 0o755))
        tar.append(makeTarHeader(name: "hl-to-dir", typeFlag: UInt8(ascii: "1"), size: 0, linkName: "subdir"))

        let archiveURL = workDir.appendingPathComponent("hl-dir.tar.gz")
        let destURL = workDir.appendingPathComponent("out-hl-dir", isDirectory: true)
        try writeTarGz(rawTar: tar, to: archiveURL)

        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.unsafeArchivePath {
          rejected = true
        }
        check(rejected, "hardlink targeting directory must throw unsafeArchivePath")
      }

      // Case C: Hardlink with escaping relative path (../) or absolute path (/etc/passwd)
      for badLink in ["../../outside.txt", "/etc/passwd"] {
        var tar = Data()
        tar.append(makeTarHeader(name: "hl-escape.txt", typeFlag: UInt8(ascii: "1"), size: 0, linkName: badLink))
        let archiveURL = workDir.appendingPathComponent("hl-escape-\(UUID().uuidString).tar.gz")
        let destURL = workDir.appendingPathComponent("out-hl-escape-\(UUID().uuidString)", isDirectory: true)
        try writeTarGz(rawTar: tar, to: archiveURL)

        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.unsafeArchivePath {
          rejected = true
        }
        check(rejected, "hardlink with escaping path \(badLink) must throw unsafeArchivePath")
      }

      // Case D: Hardlink targeting file through pre-existing escaping intermediate symlink
      do {
        let outsideDir = workDir.appendingPathComponent("hl-outside-zone", isDirectory: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideFile = outsideDir.appendingPathComponent("secret.txt")
        try Data("top-secret".utf8).write(to: outsideFile)

        let destURL = workDir.appendingPathComponent("out-hl-hop", isDirectory: true)
        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: destURL.appendingPathComponent("hop").path, withDestinationPath: outsideDir.path)

        var tar = Data()
        tar.append(makeTarHeader(name: "stolen.txt", typeFlag: UInt8(ascii: "1"), size: 0, linkName: "hop/secret.txt"))
        let archiveURL = workDir.appendingPathComponent("hl-hop.tar.gz")
        try writeTarGz(rawTar: tar, to: archiveURL)

        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.unsafeArchivePath {
          rejected = true
        }
        check(rejected, "hardlink through escaping intermediate symlink must throw unsafeArchivePath")
        check(!fm.fileExists(atPath: destURL.appendingPathComponent("stolen.txt").path), "stolen hardlink must not exist")
      }
    }

    // 19. Directory entry overwriting pre-existing symlink cleans symlink safely without following
    run("Directory entry overwriting pre-existing symlink removes symlink safely without penetrating target") {
      let outsideDir = workDir.appendingPathComponent("dir-overwrite-outside", isDirectory: true)
      try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
      let sentinel = outsideDir.appendingPathComponent("sentinel.txt")
      try Data("keep-me".utf8).write(to: sentinel)

      let destURL = workDir.appendingPathComponent("out-dir-overwrite", isDirectory: true)
      try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
      let subPath = destURL.appendingPathComponent("sub")
      try fm.createSymbolicLink(atPath: subPath.path, withDestinationPath: outsideDir.path)

      let insidePayload = Data("inside-only".utf8)
      var tar = Data()
      tar.append(makeTarHeader(name: "sub/", typeFlag: UInt8(ascii: "5"), size: 0, mode: 0o755))
      tar.append(makeTarHeader(name: "sub/child.txt", typeFlag: UInt8(ascii: "0"), size: Int64(insidePayload.count)))
      tar.append(padTo512(insidePayload))

      let archiveURL = workDir.appendingPathComponent("dir-overwrite-sym.tar.gz")
      try writeTarGz(rawTar: tar, to: archiveURL)
      try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)

      var st = stat()
      check(lstat(subPath.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR, "sub must now be a real directory, not a symlink")
      check(try Data(contentsOf: subPath.appendingPathComponent("child.txt")) == insidePayload, "child.txt extracted inside real sub/")
      check(!fm.fileExists(atPath: outsideDir.appendingPathComponent("child.txt").path), "child.txt must never penetrate into outsideDir")
      check(try Data(contentsOf: sentinel) == Data("keep-me".utf8), "outsideDir contents must remain untouched")
    }

    // 20. Hop-0 & redirect DNS SSRF validation (validateDownloadTarget with injectable dnsResolver)
    run("IosRuntimeDownloadPolicy.validateDownloadTarget enforces fail-closed DNS SSRF across loopback, private, metadata, NAT64, 6to4, Teredo and redirects") {
      let publicOrigin = URL(string: "https://github.com/moduqishi/grassbag/releases/download/r2/a.gbag")!
      let publicTarget = URL(string: "https://release-assets.githubusercontent.com/file.gbag")!
      let lanOrigin = URL(string: "http://192.168.1.10:8080/a.gbag")!
      let lanLocalDomain = URL(string: "http://nas.local:8080/a.gbag")!
      let loopbackOrigin = URL(string: "http://127.0.0.1:8080/a.gbag")!
      let loopbackDomain = URL(string: "http://localhost:8080/a.gbag")!

      func expectAllowed(
        _ url: URL,
        initialURL: URL? = nil,
        isRedirect: Bool = false,
        ips: [String],
        label: String
      ) {
        let res = IosRuntimeDownloadPolicy.validateDownloadTarget(
          url: url,
          initialURL: initialURL,
          isRedirect: isRedirect,
          dnsResolver: { _ in ips }
        )
        switch res {
        case .success(let resolved):
          check(!resolved.isEmpty, "\(label): expected non-empty resolved IPs")
        case .failure(let err):
          check(false, "\(label): expected success, got failure: \(err.localizedDescription)")
        }
      }

      func expectBlocked(
        _ url: URL,
        initialURL: URL? = nil,
        isRedirect: Bool = false,
        dnsResolver: IosRuntimeDownloadPolicy.DnsResolver,
        label: String
      ) {
        let res = IosRuntimeDownloadPolicy.validateDownloadTarget(
          url: url,
          initialURL: initialURL,
          isRedirect: isRedirect,
          dnsResolver: dnsResolver
        )
        if case .success(let resolved) = res {
          check(false, "\(label): expected failure, but allowed with resolved=\(resolved)")
        }
      }

      // Fail-closed: empty DNS result, thrown DNS error, or unparseable IP string
      expectBlocked(publicOrigin, dnsResolver: { _ in [] }, label: "empty DNS result")
      expectBlocked(
        publicOrigin,
        dnsResolver: { _ in throw NSError(domain: "DNS", code: -1, userInfo: [NSLocalizedDescriptionKey: "NXDOMAIN"]) },
        label: "DNS resolution failure"
      )
      expectBlocked(publicOrigin, dnsResolver: { _ in ["not-an-ip"] }, label: "invalid IP returned by DNS")

      // Hop-0 policy checks: scheme, userinfo, public HTTP, metadata/unspecified literals
      for badHop0 in [
        "http://github.com/a.gbag",
        "ftp://github.com/a.gbag",
        "file:///etc/passwd",
        "https://user:pass@github.com/a.gbag",
        "https://169.254.169.254/latest/meta-data/",
        "http://169.254.169.254/latest/meta-data/",
        "https://100.100.100.200/latest/meta-data/",
        "https://[fd00:ec2::254]/latest/meta-data/",
        "https://metadata.google.internal/computeMetadata/v1/",
        "https://0.0.0.0/a.gbag",
        "https://[::]/a.gbag",
      ] {
        expectBlocked(
          URL(string: badHop0)!,
          dnsResolver: { _ in ["93.184.216.34"] },
          label: "Hop-0 bad URL \(badHop0)"
        )
      }

      // Public domain resolving to loopback, private LAN, ULA, CGNAT, cloud metadata, link-local,
      // reserved, unspecified, NAT64, 6to4, Teredo must all be blocked (both Hop-0 and redirect)
      let forbiddenResolvedIps = [
        "127.0.0.1", "127.0.1.1", "::1", "::ffff:127.0.0.1", "::ffff:0:127.0.0.1",
        "0.0.0.0", "::", "::ffff:0.0.0.0",
        "10.0.0.1", "172.16.0.1", "192.168.1.1", "100.64.0.1", "fc00::1", "fd12:3456:789a::1",
        "169.254.169.254", "100.100.100.200", "fd00:ec2::254",
        "fe80::1", "fe80::1%en0", "fec0::1", "ff02::1", "224.0.0.1", "240.0.0.1",
        "192.0.2.1", "198.18.0.1", "198.51.100.1", "203.0.113.1", "2001:db8::1",
        "64:ff9b::127.0.0.1", "64:ff9b::10.0.0.1", "64:ff9b::169.254.169.254", "64:ff9b::100.100.100.200",
        "64:ff9b:1::192.168.1.1", "64:ff9b:1::169.254.169.254",
        "2002:7f00:0001::1", "2002:0a00:0001::1", "2002:a9fe:a9fe::1", "2002:6464:64c8::1",
        "2001:0000:4136:e378:8000:63bf:80ff:fffe",
        "2001:0000:4136:e378:8000:63bf:f5ff:fffe",
        "2001:0000:4136:e378:8000:63bf:5601:5601",
        "2001:0000:4136:e378:8000:63bf:9b9b:9b37",
      ]
      for badIp in forbiddenResolvedIps {
        expectBlocked(
          publicOrigin,
          isRedirect: false,
          dnsResolver: { _ in [badIp] },
          label: "Hop-0 public domain -> \(badIp)"
        )
        expectBlocked(
          publicTarget,
          initialURL: publicOrigin,
          isRedirect: true,
          dnsResolver: { _ in [badIp] },
          label: "Redirect public domain -> \(badIp)"
        )
        // Mixed dual-record (one public + one forbidden) must fail-closed
        expectBlocked(
          publicTarget,
          initialURL: publicOrigin,
          isRedirect: true,
          dnsResolver: { _ in ["93.184.216.34", badIp] },
          label: "Mixed dual-record public + \(badIp)"
        )
      }

      // Legitimate public HTTPS (including IPv4, IPv6, and NAT64-wrapped public IPv4 on IPv6-only cellular)
      expectAllowed(
        publicOrigin,
        isRedirect: false,
        ips: ["140.82.112.4", "2606:2800:220:1:248:1893:25c8:1946"],
        label: "Hop-0 public HTTPS"
      )
      expectAllowed(
        publicTarget,
        initialURL: publicOrigin,
        isRedirect: true,
        ips: ["64:ff9b::185.199.108.133"],
        label: "Redirect public HTTPS over NAT64 public IPv4"
      )

      // Legitimate custom private LAN mirror & loopback mirror
      expectAllowed(lanOrigin, isRedirect: false, ips: [], label: "Hop-0 custom private LAN IP literal")
      expectAllowed(
        URL(string: "https://10.0.0.5/a.gbag")!,
        isRedirect: false,
        ips: [],
        label: "Hop-0 custom private HTTPS IP literal"
      )
      expectAllowed(
        lanLocalDomain,
        isRedirect: false,
        ips: ["192.168.1.20"],
        label: "Hop-0 custom .local mirror resolving to private LAN IP"
      )
      expectAllowed(
        loopbackOrigin,
        isRedirect: false,
        ips: [],
        label: "Hop-0 custom loopback IP literal"
      )
      expectAllowed(
        loopbackDomain,
        isRedirect: false,
        ips: ["127.0.0.1", "::1"],
        label: "Hop-0 custom localhost mirror resolving to loopback"
      )
      expectAllowed(
        URL(string: "http://192.168.1.10:8080/files/a.gbag")!,
        initialURL: lanOrigin,
        isRedirect: true,
        ips: [],
        label: "Redirect private LAN -> private LAN"
      )
      expectAllowed(
        publicTarget,
        initialURL: lanOrigin,
        isRedirect: true,
        ips: ["185.199.108.133"],
        label: "Redirect private LAN -> public HTTPS"
      )

      // Custom private mirror MUST still reject cloud metadata, unspecified, and cross-domain loopback/rebind
      for forbiddenForLan in ["169.254.169.254", "100.100.100.200", "fd00:ec2::254", "fe80::1", "0.0.0.0", "127.0.0.1", "::1"] {
        expectBlocked(
          lanLocalDomain,
          isRedirect: false,
          dnsResolver: { _ in [forbiddenForLan] },
          label: "Private .local mirror -> \(forbiddenForLan)"
        )
      }
      // Cross-security-domain redirects blocked
      expectBlocked(
        lanOrigin,
        initialURL: publicOrigin,
        isRedirect: true,
        dnsResolver: { _ in [] },
        label: "Public HTTPS -> private LAN HTTP redirect"
      )
      expectBlocked(
        URL(string: "https://192.168.1.10/a.gbag")!,
        initialURL: publicOrigin,
        isRedirect: true,
        dnsResolver: { _ in [] },
        label: "Public HTTPS -> private LAN HTTPS redirect"
      )
      expectBlocked(
        loopbackOrigin,
        initialURL: lanOrigin,
        isRedirect: true,
        dnsResolver: { _ in [] },
        label: "Private LAN -> loopback redirect"
      )
      expectBlocked(
        URL(string: "https://rebind.attacker.example/a.gbag")!,
        initialURL: lanOrigin,
        isRedirect: true,
        dnsResolver: { _ in ["10.0.0.5"] },
        label: "Private LAN -> public-looking domain resolving to private IP"
      )

      // Default POSIX getaddrinfo resolver works on localhost
      let defaultLocalRes = IosRuntimeDownloadPolicy.validateDownloadTarget(
        url: loopbackDomain,
        initialURL: loopbackDomain,
        isRedirect: false
      )
      if case .failure(let err) = defaultLocalRes {
        check(false, "default getaddrinfo on localhost should succeed, got: \(err.localizedDescription)")
      }
    }

    // 21. Post-connect remoteAddress secondary verification (URLSessionTaskMetrics DNS rebinding defense)
    run("IosRuntimeDownloadPolicy.validateRemoteAddress blocks DNS rebinding and cloud metadata peers") {
      let publicOrigin = URL(string: "https://github.com/moduqishi/grassbag/releases/download/r2/a.gbag")!
      let publicCdn = URL(string: "https://release-assets.githubusercontent.com/file.gbag")!
      let lanOrigin = URL(string: "http://192.168.1.10:8080/a.gbag")!

      // Direct public connection to public IP allowed
      if case .failure(let err) = IosRuntimeDownloadPolicy.validateRemoteAddress("185.199.108.133", for: publicCdn, initialURL: publicOrigin) {
        check(false, "expected public remoteAddress allowed, got: \(err.localizedDescription)")
      }
      // Direct private LAN connection to private IP allowed
      if case .failure(let err) = IosRuntimeDownloadPolicy.validateRemoteAddress("192.168.1.10", for: lanOrigin, initialURL: lanOrigin) {
        check(false, "expected private LAN remoteAddress allowed, got: \(err.localizedDescription)")
      }
      // DNS rebinding: public URL actually connected to loopback / private / metadata / NAT64-private -> blocked
      for badPeer in [
        "127.0.0.1", "::1", "10.0.0.1", "192.168.1.1", "169.254.169.254",
        "100.100.100.200", "fd00:ec2::254", "64:ff9b::127.0.0.1",
        "2002:a9fe:a9fe::1", "2001:0000:4136:e378:8000:63bf:5601:5601", "0.0.0.0", "invalid-ip",
      ] {
        if case .success = IosRuntimeDownloadPolicy.validateRemoteAddress(badPeer, for: publicCdn, initialURL: publicOrigin) {
          check(false, "direct public connection to \(badPeer) must be rejected")
        }
      }
      // Proxy connection: local proxy (127.0.0.1) allowed, but cloud metadata / unspecified still blocked
      if case .failure(let err) = IosRuntimeDownloadPolicy.validateRemoteAddress("127.0.0.1", for: publicCdn, initialURL: publicOrigin, isProxyConnection: true) {
        check(false, "local system proxy connection should be allowed, got: \(err.localizedDescription)")
      }
      for badProxyPeer in ["169.254.169.254", "100.100.100.200", "fd00:ec2::254", "0.0.0.0", "::"] {
        if case .success = IosRuntimeDownloadPolicy.validateRemoteAddress(badProxyPeer, for: publicCdn, initialURL: publicOrigin, isProxyConnection: true) {
          check(false, "proxy connection to metadata/unspecified \(badProxyPeer) must still be rejected")
        }
      }
    }

    // 22. Dangling symlink parent directory escape blocked across file, directory, symlink, and hardlink entries (R55-A2)
    run("Dangling symlink parent directory escape blocked and external directory never created") {
      // Case A: Regular file under dangling parent symlink pointing to nonexistent directory outside destDir
      do {
        let outsideNonexistent = workDir.appendingPathComponent("dangling-outside-file-\(UUID().uuidString)", isDirectory: true)
        let destURL = workDir.appendingPathComponent("out-dangling-parent-file", isDirectory: true)
        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: destURL.appendingPathComponent("dangling").path, withDestinationPath: outsideNonexistent.path)

        let evilPayload = Data("escaped-via-dangling-parent".utf8)
        var tar = Data()
        tar.append(makeTarHeader(name: "dangling/nested/pwn.txt", typeFlag: UInt8(ascii: "0"), size: Int64(evilPayload.count)))
        tar.append(padTo512(evilPayload))
        let archiveURL = workDir.appendingPathComponent("dangling-parent-file.tar.gz")
        try writeTarGz(rawTar: tar, to: archiveURL)

        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.unsafeArchivePath {
          rejected = true
        }
        check(rejected, "regular file through dangling parent symlink must throw unsafeArchivePath")
        var st = stat()
        check(lstat(outsideNonexistent.path, &st) != 0, "external directory targeted by dangling symlink must never be created")
      }

      // Case B: Directory entry under dangling parent symlink pointing to nonexistent external directory
      do {
        let outsideNonexistent = workDir.appendingPathComponent("dangling-outside-dir-\(UUID().uuidString)", isDirectory: true)
        let destURL = workDir.appendingPathComponent("out-dangling-parent-dir", isDirectory: true)
        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: destURL.appendingPathComponent("dangling").path, withDestinationPath: outsideNonexistent.path)

        var tar = Data()
        tar.append(makeTarHeader(name: "dangling/sub/", typeFlag: UInt8(ascii: "5"), size: 0, mode: 0o755))
        let archiveURL = workDir.appendingPathComponent("dangling-parent-dir.tar.gz")
        try writeTarGz(rawTar: tar, to: archiveURL)

        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.unsafeArchivePath {
          rejected = true
        }
        check(rejected, "directory entry under dangling parent symlink must throw unsafeArchivePath")
        var st = stat()
        check(lstat(outsideNonexistent.path, &st) != 0, "external directory must never be created for directory entry under dangling symlink")
      }

      // Case C: Symlink chaining through dangling symlink pointing outside destDir
      do {
        let outsideNonexistent = workDir.appendingPathComponent("dangling-outside-sym-\(UUID().uuidString)", isDirectory: true)
        let destURL = workDir.appendingPathComponent("out-dangling-parent-sym", isDirectory: true)
        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: destURL.appendingPathComponent("dangling").path, withDestinationPath: outsideNonexistent.path)

        var tar = Data()
        tar.append(makeTarHeader(name: "sub/chain", typeFlag: UInt8(ascii: "2"), size: 0, linkName: "../dangling/escape.txt"))
        let archiveURL = workDir.appendingPathComponent("dangling-chain-sym.tar.gz")
        try writeTarGz(rawTar: tar, to: archiveURL)

        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.unsafeArchivePath {
          rejected = true
        }
        check(rejected, "symlink targeting path through dangling escaping symlink must throw unsafeArchivePath")
        var st = stat()
        check(lstat(outsideNonexistent.path, &st) != 0, "external directory must not be created via symlink chain")
      }

      // Case D: Non-directory file occupying an intermediate parent component must be rejected
      do {
        let destURL = workDir.appendingPathComponent("out-nondir-parent", isDirectory: true)
        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(to: destURL.appendingPathComponent("blocker"))

        let payload = Data("child".utf8)
        var tar = Data()
        tar.append(makeTarHeader(name: "blocker/child.txt", typeFlag: UInt8(ascii: "0"), size: Int64(payload.count)))
        tar.append(padTo512(payload))
        let archiveURL = workDir.appendingPathComponent("nondir-parent.tar.gz")
        try writeTarGz(rawTar: tar, to: archiveURL)

        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.unsafeArchivePath {
          rejected = true
        }
        check(rejected, "non-directory intermediate parent must throw unsafeArchivePath")
      }
    }

    // 23. High-compression-ratio Zlib bomb blocked in decryptBackupBundle & decompressZlibBounded without OOM (R55-A2)
    run("High-compression-ratio Zlib bomb blocked in decryptBackupBundle and decompressZlibBounded") {
      // Helper: streaming raw-DEFLATE generator so we can create multi-MiB bombs with tiny RAM footprint
      func makeRawDeflateZeroBomb(uncompressedBytes: Int) -> Data {
        var stream = z_stream()
        let initRc = deflateInit2_(
          &stream,
          Z_BEST_COMPRESSION,
          Z_DEFLATED,
          -MAX_WBITS,
          8,
          Z_DEFAULT_STRATEGY,
          ZLIB_VERSION,
          Int32(MemoryLayout<z_stream>.size)
        )
        check(initRc == Z_OK, "deflateInit2_ succeeded for bomb fixture")
        defer { deflateEnd(&stream) }

        let inChunkSize = 64 * 1024
        let zeroChunk = [UInt8](repeating: 0, count: inChunkSize)
        var outChunk = [UInt8](repeating: 0, count: 16 * 1024)
        var compressed = Data()
        var remaining = uncompressedBytes

        while remaining > 0 {
          let feed = min(remaining, inChunkSize)
          remaining -= feed
          let flush: Int32 = (remaining == 0) ? Z_FINISH : Z_NO_FLUSH
          zeroChunk.withUnsafeBytes { inPtr in
            stream.next_in = UnsafeMutablePointer(mutating: inPtr.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(feed)
            while true {
              var produced = 0
              var rc: Int32 = Z_OK
              outChunk.withUnsafeMutableBytes { outPtr in
                stream.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(16 * 1024)
                rc = deflate(&stream, flush)
                produced = (16 * 1024) - Int(stream.avail_out)
              }
              if produced > 0 { compressed.append(outChunk, count: produced) }
              if flush == Z_FINISH {
                if rc == Z_STREAM_END { break }
              } else if stream.avail_in == 0 && produced < 16 * 1024 {
                break
              }
            }
          }
        }
        return compressed
      }

      // Case A: 140 MiB raw-DEFLATE bomb (~140 KiB compressed) rejected against default 128 MiB cap in decryptBackupBundle
      let bombCompressed = makeRawDeflateZeroBomb(uncompressedBytes: 140 * 1024 * 1024)
      check(bombCompressed.count < 512 * 1024, "140 MiB zero bomb compresses under 512 KiB (actual=\(bombCompressed.count))")

      // Seal the bomb into a valid GBIOSBK1 encrypted backup envelope
      let pass = "BombTestPass#2026"
      var salt = Data(count: 16)
      for i in 0..<16 { salt[i] = UInt8(0xA0 + i) }
      let passKey = SymmetricKey(data: Data(pass.utf8))
      var cur = Data(HMAC<SHA256>.authenticationCode(for: salt + Data([0, 0, 0, 1]), using: passKey))
      var block = cur
      for _ in 1..<4096 {
        cur = Data(HMAC<SHA256>.authenticationCode(for: cur, using: passKey))
        for i in 0..<block.count { block[i] ^= cur[i] }
      }
      let key = SymmetricKey(data: block)
      let sealedBomb = try AES.GCM.seal(bombCompressed, using: key)
      var bombEnvelope = Data("GBIOSBK1".utf8)
      bombEnvelope.append(salt)
      bombEnvelope.append(sealedBomb.combined!)

      var defaultCapRejected = false
      do {
        _ = try IosTarGzExtractor.decryptBackupBundle(encryptedData: bombEnvelope, passphrase: pass)
      } catch IosArchiveError.decompressionFailed {
        defaultCapRejected = true
      }
      check(defaultCapRejected, "decryptBackupBundle must reject 140 MiB zlib bomb under default 128 MiB cap")

      // Case B: Custom tighter cap (64 KiB) rejects 2 MiB bomb immediately via decryptBackupBundle
      var customCapRejected = false
      do {
        _ = try IosTarGzExtractor.decryptBackupBundle(
          encryptedData: bombEnvelope,
          passphrase: pass,
          maxUncompressedBytes: 64 * 1024
        )
      } catch IosArchiveError.decompressionFailed {
        customCapRejected = true
      }
      check(customCapRejected, "decryptBackupBundle must enforce custom maxUncompressedBytes cap")

      // Case C: Exact boundary succeeds while +1 byte fails, and truncated/corrupted deflate stream fails
      let exactPlain = Data(repeating: 0x42, count: 4096)
      let exactEnc = try IosTarGzExtractor.encryptBackupBundle(plainJsonData: exactPlain, passphrase: pass)
      let exactDec = try IosTarGzExtractor.decryptBackupBundle(
        encryptedData: exactEnc,
        passphrase: pass,
        maxUncompressedBytes: 4096
      )
      check(exactDec == exactPlain, "exact maxUncompressedBytes boundary succeeds")

      var oneOverRejected = false
      do {
        _ = try IosTarGzExtractor.decryptBackupBundle(
          encryptedData: exactEnc,
          passphrase: pass,
          maxUncompressedBytes: 4095
        )
      } catch IosArchiveError.decompressionFailed {
        oneOverRejected = true
      }
      check(oneOverRejected, "1 byte over maxUncompressedBytes must throw decompressionFailed")

      var truncatedRejected = false
      do {
        let validCompressed = try (exactPlain as NSData).compressed(using: .zlib) as Data
        _ = try IosTarGzExtractor.decompressZlibBounded(
          validCompressed.prefix(max(1, validCompressed.count / 2)),
          maxUncompressedBytes: 8192
        )
      } catch IosArchiveError.decompressionFailed {
        truncatedRejected = true
      }
      check(truncatedRejected, "truncated deflate stream must throw decompressionFailed")
    }

    // 24. TAR double zero-block EOF termination & malicious trailing all-zero stream DoS interception (R55-A2)
    run("TAR double zero-block EOF stops parsing cleanly and massive zero-block DoS stream is blocked") {
      // Case A: Two consecutive 512-byte zero blocks terminate TAR parsing; entries appended after EOF are ignored
      do {
        let beforeData = Data("before-eof\n".utf8)
        let hiddenData = Data("hidden-after-eof\n".utf8)
        var tar = Data()
        tar.append(makeTarHeader(name: "before.txt", typeFlag: UInt8(ascii: "0"), size: Int64(beforeData.count)))
        tar.append(padTo512(beforeData))
        tar.append(Data(count: 1024)) // Double zero-block TAR EOF
        tar.append(makeTarHeader(name: "hidden.txt", typeFlag: UInt8(ascii: "0"), size: Int64(hiddenData.count)))
        tar.append(padTo512(hiddenData))
        tar.append(Data(count: 1024))

        let archiveURL = workDir.appendingPathComponent("double-zero-eof.tar.gz")
        let destURL = workDir.appendingPathComponent("out-double-zero-eof", isDirectory: true)
        try writeRawTarGz(rawTar: tar, to: archiveURL)
        try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)

        check(try Data(contentsOf: destURL.appendingPathComponent("before.txt")) == beforeData, "entry before double zero-block EOF extracted")
        check(!fm.fileExists(atPath: destURL.appendingPathComponent("hidden.txt").path), "entry after double zero-block EOF must not be extracted")
      }

      // Case B: Massive over-compressed all-zero trailing stream (4 MiB zeros) rejected under maxTrailingDrainBytes
      do {
        let archiveURL = workDir.appendingPathComponent("zero-bomb.tar.gz")
        guard let gz = gzopen(archiveURL.path, "wb9") else {
          check(false, "gzopen failed for zero-bomb fixture")
          return
        }
        let okData = Data("ok\n".utf8)
        var head = Data()
        head.append(makeTarHeader(name: "ok.txt", typeFlag: UInt8(ascii: "0"), size: Int64(okData.count)))
        head.append(padTo512(okData))
        _ = head.withUnsafeBytes { ptr in
          gzwrite(gz, ptr.baseAddress, UInt32(head.count))
        }
        // Stream 4 MiB of zero blocks (compiles to ~4 KiB compressed)
        let zeroChunk = [UInt8](repeating: 0, count: 64 * 1024)
        for _ in 0..<64 {
          _ = zeroChunk.withUnsafeBytes { ptr in
            gzwrite(gz, ptr.baseAddress, UInt32(zeroChunk.count))
          }
        }
        gzclose(gz)

        let destURL = workDir.appendingPathComponent("out-zero-bomb", isDirectory: true)
        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.decompressionFailed {
          rejected = true
        }
        check(rejected, "4 MiB trailing zero-block stream must throw decompressionFailed under default 1 MiB cap")
      }

      // Case C: Custom trailing drain cap allows normal padding and rejects over-cap trailing zeros
      do {
        var tar = Data()
        tar.append(makeTarHeader(name: "a.txt", typeFlag: UInt8(ascii: "0"), size: 0))
        tar.append(Data(count: 1024 + 4096)) // 2 EOF zero blocks + 4096 trailing zero bytes
        let archiveURL = workDir.appendingPathComponent("trailing-cap.tar.gz")
        try writeRawTarGz(rawTar: tar, to: archiveURL)

        let destOk = workDir.appendingPathComponent("out-trailing-ok", isDirectory: true)
        try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destOk, maxTrailingDrainBytes: 4096)
        check(fm.fileExists(atPath: destOk.appendingPathComponent("a.txt").path), "exact trailing drain cap allowed")

        let destBad = workDir.appendingPathComponent("out-trailing-bad", isDirectory: true)
        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destBad, maxTrailingDrainBytes: 2048)
        } catch IosArchiveError.decompressionFailed {
          rejected = true
        }
        check(rejected, "trailing zeros exceeding maxTrailingDrainBytes must throw decompressionFailed")
      }
    }

    // 25. maxEntries and maxSingleFileBytes quota enforcement + incomplete target cleanup (R55-A2)
    run("maxEntries and maxSingleFileBytes quotas enforced across all entry types with partial file cleanup") {
      // Case A: maxEntries covers dirs, regular files, symlinks, and hardlinks
      do {
        var tar = Data()
        tar.append(makeTarHeader(name: "d/", typeFlag: UInt8(ascii: "5"), size: 0, mode: 0o755))
        tar.append(makeTarHeader(name: "d/f1.txt", typeFlag: UInt8(ascii: "0"), size: 0))
        tar.append(makeTarHeader(name: "d/sym", typeFlag: UInt8(ascii: "2"), size: 0, linkName: "f1.txt"))
        tar.append(makeTarHeader(name: "d/hl", typeFlag: UInt8(ascii: "1"), size: 0, linkName: "d/f1.txt"))

        let archiveURL = workDir.appendingPathComponent("entries-quota.tar.gz")
        try writeTarGz(rawTar: tar, to: archiveURL)

        let destOk = workDir.appendingPathComponent("out-entries-ok", isDirectory: true)
        try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destOk, maxEntries: 4)
        check(fm.fileExists(atPath: destOk.appendingPathComponent("d/hl").path), "exact maxEntries=4 succeeds")

        let destBad = workDir.appendingPathComponent("out-entries-bad", isDirectory: true)
        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destBad, maxEntries: 3)
        } catch IosArchiveError.decompressionFailed {
          rejected = true
        }
        check(rejected, "4 entries with maxEntries=3 must throw decompressionFailed")
      }

      // Case B: maxSingleFileBytes rejects single file exceeding cap while total stays below maxUncompressedBytes
      do {
        let content513 = Data(repeating: 0x61, count: 513)
        var tar = Data()
        tar.append(makeTarHeader(name: "big.bin", typeFlag: UInt8(ascii: "0"), size: Int64(content513.count)))
        tar.append(padTo512(content513))
        let archiveURL = workDir.appendingPathComponent("single-file-quota.tar.gz")
        try writeTarGz(rawTar: tar, to: archiveURL)

        let destBad = workDir.appendingPathComponent("out-single-bad", isDirectory: true)
        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(
            from: archiveURL,
            to: destBad,
            maxUncompressedBytes: 1024 * 1024,
            maxSingleFileBytes: 512
          )
        } catch IosArchiveError.decompressionFailed {
          rejected = true
        }
        check(rejected, "513-byte file with maxSingleFileBytes=512 must throw decompressionFailed")
        check(!fm.fileExists(atPath: destBad.appendingPathComponent("big.bin").path), "oversized file must not remain on disk")

        let destOk = workDir.appendingPathComponent("out-single-ok", isDirectory: true)
        try IosTarGzExtractor.extractTarGz(
          from: archiveURL,
          to: destOk,
          maxUncompressedBytes: 1024 * 1024,
          maxSingleFileBytes: 513
        )
        check(try Data(contentsOf: destOk.appendingPathComponent("big.bin")) == content513, "exact maxSingleFileBytes=513 succeeds")
      }

      // Case C: Truncated mid-file regular entry cleans up incomplete destination file
      do {
        var tar = Data()
        tar.append(makeTarHeader(name: "partial.bin", typeFlag: UInt8(ascii: "0"), size: 4096))
        tar.append(Data(repeating: 0x55, count: 128)) // Truncated mid-payload
        let archiveURL = workDir.appendingPathComponent("partial-file.tar.gz")
        try writeRawTarGz(rawTar: tar, to: archiveURL)

        let destPartial = workDir.appendingPathComponent("out-partial-cleanup", isDirectory: true)
        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destPartial)
        } catch IosArchiveError.decompressionFailed {
          rejected = true
        }
        check(rejected, "truncated regular file payload must throw decompressionFailed")
        check(!fm.fileExists(atPath: destPartial.appendingPathComponent("partial.bin").path), "incomplete target file must be cleaned up on error")
      }
    }

    // 26. parseOctal strictly rejects invalid octal characters ('8', '9', 'a', embedded garbage) & octal overflow (R55-A2)
    run("parseOctal strictly rejects invalid octal digits ('8', '9', 'a'), embedded garbage, and overflow") {
      // Valid octal cases remain accepted
      check(try IosTarGzExtractor.parseOctal(Array("0000644\0".utf8)[...]) == 0o644, "standard octal 0644")
      check(try IosTarGzExtractor.parseOctal(Array("  00755 \0".utf8)[...]) == 0o755, "leading/trailing space octal 0755")
      check(try IosTarGzExtractor.parseOctal(Array("        ".utf8)[...]) == 0, "all-spaces parses as 0")
      check(try IosTarGzExtractor.parseOctal([0, 0, 0, 0, 0, 0, 0, 0][...]) == 0, "all-NUL parses as 0")

      // Invalid octal characters (previously silently truncated via `break` once started)
      let invalidOctals: [(String, [UInt8])] = [
        ("trailing digit 8", Array("0000128\0".utf8)),
        ("trailing digit 9", Array("0000129\0".utf8)),
        ("trailing letter a", Array("000012a\0".utf8)),
        ("leading digit 8", Array("8\0".utf8)),
        ("leading digit 9", Array("9\0".utf8)),
        ("leading letter a", Array("a\0".utf8)),
        ("space then digit", Array("0012 3\0".utf8)),
        ("space then letter", Array("0012 x\0".utf8)),
        ("negative sign", Array("-1\0".utf8)),
        ("octal Int64 overflow", Array("7777777777777777777777\0".utf8)),
      ]
      for (label, rawBytes) in invalidOctals {
        var rejected = false
        do {
          _ = try IosTarGzExtractor.parseOctal(rawBytes[...])
        } catch IosArchiveError.decompressionFailed {
          rejected = true
        }
        check(rejected, "parseOctal must reject \(label)")
      }

      // End-to-end tar.gz extraction with '8' or 'a' in TAR header size field must throw decompressionFailed
      for (tag, badSizeField) in [
        ("digit8", Array("00000000018\0".utf8)),
        ("digit9", Array("00000000019\0".utf8)),
        ("letterA", Array("0000000001a\0".utf8)),
      ] {
        var badTar = Data()
        badTar.append(makeTarHeader(name: "bad-\(tag).txt", typeFlag: UInt8(ascii: "0"), size: 0, rawSizeOverride: badSizeField))
        let archiveURL = workDir.appendingPathComponent("bad-octal-\(tag).tar.gz")
        let destURL = workDir.appendingPathComponent("out-bad-octal-\(tag)", isDirectory: true)
        try writeTarGz(rawTar: badTar, to: archiveURL)

        var rejected = false
        do {
          try IosTarGzExtractor.extractTarGz(from: archiveURL, to: destURL)
        } catch IosArchiveError.decompressionFailed {
          rejected = true
        }
        check(rejected, "extractTarGz must reject invalid octal size header (\(tag))")
      }
    }

    print("ALL \(passed) STANDALONE SWIFT TESTS PASSED")
  }
}
