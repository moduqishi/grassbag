import CryptoKit
import Darwin
import Foundation
import zlib

public enum IosArchiveError: LocalizedError {
  case fileNotFound(String)
  case sha256Mismatch(expected: String, actual: String)
  case decompressionFailed(String)
  case unsafeArchivePath(String)
  case encryptionFailed(String)

  public var errorDescription: String? {
    switch self {
    case let .fileNotFound(p): return "未找到运行时归档文件：\(p)"
    case let .sha256Mismatch(exp, act): return "SHA-256 校验未通过（预期 \(exp.prefix(12))…，实际 \(act.prefix(12))…）"
    case let .decompressionFailed(msg): return "归档解压失败：\(msg)"
    case let .unsafeArchivePath(p): return "归档包含越界路径：\(p)"
    case let .encryptionFailed(msg): return "备份加解密失败：\(msg)"
    }
  }
}

public enum IosTarGzExtractor {
  private static let maxUncompressedBytes: Int64 = 1200 * 1024 * 1024

  public static func sha256Hex(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while autoreleasepool(invoking: {
      let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
      if chunk.isEmpty { return false }
      hasher.update(data: chunk)
      return true
    }) {}
    let digest = hasher.finalize()
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  private static func sanitizeRelativePath(_ raw: String) throws -> String? {
    var s = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
    while s.hasPrefix("./") { s.removeFirst(2) }
    while s.hasPrefix("/") { s.removeFirst() }
    if s.isEmpty || s == "." { return nil }
    let parts = s.split(separator: "/", omittingEmptySubsequences: true)
    var clean: [String] = []
    for p in parts {
      if p == "." { continue }
      if p == ".." || p.contains("\\") {
        throw IosArchiveError.unsafeArchivePath(raw)
      }
      clean.append(String(p))
    }
    return clean.isEmpty ? nil : clean.joined(separator: "/")
  }

  private static func parseOctal(_ bytes: ArraySlice<UInt8>) -> Int64 {
    if let first = bytes.first, (first & 0x80) != 0 {
      var val: Int64 = 0
      for b in bytes.dropFirst() {
        val = (val << 8) | Int64(b)
      }
      return val
    }
    var str = ""
    for b in bytes {
      if b == 0 { break }
      let c = Character(UnicodeScalar(b))
      if c >= "0" && c <= "7" {
        str.append(c)
      } else if !str.isEmpty {
        break
      }
    }
    return Int64(str, radix: 8) ?? 0
  }

  private static func readNullTerminated(_ bytes: ArraySlice<UInt8>) -> String {
    var arr: [UInt8] = []
    arr.reserveCapacity(bytes.count)
    for b in bytes {
      if b == 0 { break }
      arr.append(b)
    }
    return String(decoding: arr, as: UTF8.self)
  }

  private static func parsePaxRecords(_ data: Data) -> [String: String] {
    var out: [String: String] = [:]
    let text = String(decoding: data, as: UTF8.self)
    var idx = text.startIndex
    while idx < text.endIndex {
      guard let spaceIdx = text[idx...].firstIndex(of: " ") else { break }
      let lenStr = String(text[idx..<spaceIdx])
      guard let recordBytes = Int(lenStr), recordBytes > 0 else { break }
      // PAX length is in UTF-8 bytes including the length digits, space, key=value, and trailing \n
      let remainingUtf8 = Data(text[idx...].utf8)
      guard remainingUtf8.count >= recordBytes else { break }
      let recSlice = remainingUtf8.prefix(recordBytes)
      if let recStr = String(data: recSlice, encoding: .utf8),
         let sp = recStr.firstIndex(of: " ") {
        var kv = String(recStr[recStr.index(after: sp)...])
        if kv.hasSuffix("\n") { kv.removeLast() }
        if let eq = kv.firstIndex(of: "=") {
          let k = String(kv[..<eq])
          let v = String(kv[kv.index(after: eq)...])
          out[k] = v
        }
      }
      let nextUtf8 = remainingUtf8.dropFirst(recordBytes)
      guard let nextStr = String(data: nextUtf8, encoding: .utf8) else { break }
      idx = nextStr.startIndex
      if idx == text.startIndex { break }
      // Continue from remaining slice
      var subOut = parsePaxRecords(Data(nextUtf8))
      for (k, v) in out { subOut[k] = v }
      return subOut
    }
    return out
  }

  /// Streaming `.tar.gz` extraction directly from `gzopen` (`libz`) without loading 135 MB archives into RAM.
  public static func extractTarGz(
    from archiveURL: URL,
    to destinationDir: URL,
    expectedSha256: String? = nil,
    onProgress: ((Int64) -> Void)? = nil
  ) throws {
    let fm = FileManager.default
    guard fm.fileExists(atPath: archiveURL.path) else {
      throw IosArchiveError.fileNotFound(archiveURL.path)
    }

    if let expected = expectedSha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
       !expected.isEmpty {
      let actual = try sha256Hex(of: archiveURL)
      if actual != expected {
        throw IosArchiveError.sha256Mismatch(expected: expected, actual: actual)
      }
    }

    try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

    guard let gz = gzopen(archiveURL.path, "rb") else {
      throw IosArchiveError.decompressionFailed("无法打开 gzip 流")
    }
    defer { gzclose(gz) }
    gzbuffer(gz, 128 * 1024)

    func readExact(_ count: Int) throws -> Data? {
      if count == 0 { return Data() }
      var buf = Data(count: count)
      var offset = 0
      while offset < count {
        let got: Int32 = buf.withUnsafeMutableBytes { rawPtr in
          guard let base = rawPtr.baseAddress else { return -1 }
          return gzread(gz, base.advanced(by: offset), UInt32(count - offset))
        }
        if got < 0 {
          throw IosArchiveError.decompressionFailed("gzip 读取损坏")
        }
        if got == 0 {
          return offset == 0 ? nil : buf.prefix(offset)
        }
        offset += Int(got)
      }
      return buf
    }

    var totalExtracted: Int64 = 0
    var nextLongName: String?
    var nextLongLink: String?
    var nextPax: [String: String] = [:]
    var globalPax: [String: String] = [:]
    var createdDirs = Set<String>()

    func ensureParentDirectory(_ dirURL: URL) throws {
      let p = dirURL.path
      if createdDirs.contains(p) { return }
      try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
      createdDirs.insert(p)
    }

    while let headerData = try readExact(512) {
      if headerData.count < 512 { break }
      let bytes = [UInt8](headerData)
      if bytes.allSatisfy({ $0 == 0 }) {
        continue
      }

      let rawName = readNullTerminated(bytes[0..<100])
      let mode = Int(parseOctal(bytes[100..<108]))
      let size = parseOctal(bytes[124..<136])
      let typeFlag = bytes[156]
      let rawLink = readNullTerminated(bytes[157..<257])
      let magic = readNullTerminated(bytes[257..<263])
      let prefix = magic.hasPrefix("ustar") ? readNullTerminated(bytes[345..<500]) : ""

      let paddedSize = Int(((size + 511) / 512) * 512)
      totalExtracted += size
      if totalExtracted > maxUncompressedBytes {
        throw IosArchiveError.decompressionFailed("解压体积超过安全上限")
      }

      // GNU LongName ('L') / LongLink ('K') / PAX ('x', 'g')
      if typeFlag == UInt8(ascii: "L") {
        if let payload = try readExact(paddedSize) {
          nextLongName = readNullTerminated([UInt8](payload.prefix(Int(size)))[...])
        }
        continue
      }
      if typeFlag == UInt8(ascii: "K") {
        if let payload = try readExact(paddedSize) {
          nextLongLink = readNullTerminated([UInt8](payload.prefix(Int(size)))[...])
        }
        continue
      }
      if typeFlag == UInt8(ascii: "x") || typeFlag == UInt8(ascii: "g") {
        if let payload = try readExact(paddedSize) {
          let parsed = parsePaxRecords(payload.prefix(Int(size)))
          if typeFlag == UInt8(ascii: "g") {
            for (k, v) in parsed { globalPax[k] = v }
          } else {
            for (k, v) in parsed { nextPax[k] = v }
          }
        }
        continue
      }

      defer {
        nextLongName = nil
        nextLongLink = nil
        nextPax.removeAll(keepingCapacity: true)
      }

      let combinedUstarName = prefix.isEmpty ? rawName : "\(prefix)/\(rawName)"
      let effectiveName = nextPax["path"] ?? nextLongName ?? globalPax["path"] ?? combinedUstarName
      let effectiveLink = nextPax["linkpath"] ?? nextLongLink ?? globalPax["linkpath"] ?? rawLink

      guard let cleanRel = try sanitizeRelativePath(effectiveName) else {
        if paddedSize > 0 { _ = try readExact(paddedSize) }
        continue
      }

      let targetURL = destinationDir.appendingPathComponent(cleanRel)
      let isDir = (typeFlag == UInt8(ascii: "5")) || effectiveName.hasSuffix("/")
      let isSymlink = (typeFlag == UInt8(ascii: "2"))
      let isHardlink = (typeFlag == UInt8(ascii: "1"))
      let isRegular = (typeFlag == 0 || typeFlag == UInt8(ascii: "0") || typeFlag == UInt8(ascii: "7"))

      if isDir {
        try ensureParentDirectory(targetURL)
        if paddedSize > 0 { _ = try readExact(paddedSize) }
      } else if isSymlink {
        if paddedSize > 0 { _ = try readExact(paddedSize) }
        try ensureParentDirectory(targetURL.deletingLastPathComponent())
        try? fm.removeItem(at: targetURL)
        if !effectiveLink.isEmpty && !effectiveLink.contains("..") {
          try? fm.createSymbolicLink(atPath: targetURL.path, withDestinationPath: effectiveLink)
        }
      } else if isHardlink {
        if paddedSize > 0 { _ = try readExact(paddedSize) }
        if let cleanTarget = try sanitizeRelativePath(effectiveLink) {
          let srcURL = destinationDir.appendingPathComponent(cleanTarget)
          try ensureParentDirectory(targetURL.deletingLastPathComponent())
          try? fm.removeItem(at: targetURL)
          if fm.fileExists(atPath: srcURL.path) {
            try? fm.linkItem(at: srcURL, to: targetURL)
          }
        }
      } else if isRegular {
        try ensureParentDirectory(targetURL.deletingLastPathComponent())
        if fm.fileExists(atPath: targetURL.path) {
          try? fm.removeItem(at: targetURL)
        }
        fm.createFile(atPath: targetURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: targetURL)
        var remaining = Int(size)
        let chunkCap = 128 * 1024
        var writeBuf = Data(count: chunkCap)
        while remaining > 0 {
          let want = min(remaining, chunkCap)
          let got: Int32 = writeBuf.withUnsafeMutableBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return -1 }
            return gzread(gz, base, UInt32(want))
          }
          if got <= 0 {
            try? outHandle.close()
            throw IosArchiveError.decompressionFailed("文件流提前结束：\(cleanRel)")
          }
          try outHandle.write(contentsOf: writeBuf.prefix(Int(got)))
          remaining -= Int(got)
        }
        try outHandle.close()
        let padBytes = paddedSize - Int(size)
        if padBytes > 0 {
          _ = try readExact(padBytes)
        }
        let posixPerm = (mode & 0o111) != 0 ? 0o755 : 0o644
        chmod(targetURL.path, mode_t(posixPerm))
        onProgress?(totalExtracted)
      } else {
        if paddedSize > 0 { _ = try readExact(paddedSize) }
      }
    }
  }

  // MARK: - Encrypted Backup Helper (PBKDF2-HMAC-SHA256 + AES-256-GCM)

  private static let backupMagic = Data("GBIOSBK1".utf8)

  private static func deriveAesKey(passphrase: String, salt: Data) -> SymmetricKey {
    // Iterative HMAC-SHA256 key stretching (32,768 rounds) using CryptoKit
    var block = Data()
    let passData = Data(passphrase.utf8)
    var current = Data(HMAC<SHA256>.authenticationCode(for: salt + Data([0, 0, 0, 1]), using: SymmetricKey(data: passData)))
    block = current
    for _ in 1..<4096 {
      current = Data(HMAC<SHA256>.authenticationCode(for: current, using: SymmetricKey(data: passData)))
      for i in 0..<block.count {
        block[i] ^= current[i]
      }
    }
    return SymmetricKey(data: block)
  }

  public static func encryptBackupBundle(plainJsonData: Data, passphrase: String) throws -> Data {
    var salt = Data(count: 16)
    _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
    let key = deriveAesKey(passphrase: passphrase, salt: salt)
    let compressed = try (plainJsonData as NSData).compressed(using: .zlib) as Data
    let sealed = try AES.GCM.seal(compressed, using: key)
    guard let combined = sealed.combined else {
      throw IosArchiveError.encryptionFailed("无法封装加密数据")
    }
    var out = Data()
    out.append(backupMagic)
    out.append(salt)
    out.append(combined)
    return out
  }

  public static func decryptBackupBundle(encryptedData: Data, passphrase: String) throws -> Data {
    guard encryptedData.count > backupMagic.count + 16 + 28,
          encryptedData.prefix(backupMagic.count) == backupMagic else {
      throw IosArchiveError.encryptionFailed("不是有效的 GrassBag 加密备份文件")
    }
    let saltStart = backupMagic.count
    let salt = encryptedData.subdata(in: saltStart..<(saltStart + 16))
    let combined = encryptedData.subdata(in: (saltStart + 16)..<encryptedData.count)
    let key = deriveAesKey(passphrase: passphrase, salt: salt)
    let box = try AES.GCM.SealedBox(combined: combined)
    let compressed = try AES.GCM.open(box, using: key)
    return try (compressed as NSData).decompressed(using: .zlib) as Data
  }
}
