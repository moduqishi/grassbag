import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import Security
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
  private static let maxMetadataPayloadBytes: Int64 = 1024 * 1024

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
    if raw.contains("\0") {
      throw IosArchiveError.unsafeArchivePath(raw)
    }
    var s = raw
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

  internal static func parseOctal(_ bytes: ArraySlice<UInt8>) throws -> Int64 {
    guard let first = bytes.first else { return 0 }
    if (first & 0x80) != 0 {
      // GNU base-256 binary encoding: only accept non-negative values (0x80 lead byte)
      // and reject negative two's complement (0xFF) or overflowing bit patterns.
      guard first == 0x80 else {
        throw IosArchiveError.decompressionFailed(
          String(format: "非法或负数的 base-256 tar 头字段 (0x%02x)", first)
        )
      }
      var val: UInt64 = 0
      for b in bytes.dropFirst() {
        if val > (UInt64(Int64.max) >> 8) {
          throw IosArchiveError.decompressionFailed("base-256 tar 头字段数值溢出")
        }
        val = (val << 8) | UInt64(b)
      }
      if val > UInt64(Int64.max) {
        throw IosArchiveError.decompressionFailed("base-256 tar 头字段超出上限")
      }
      return Int64(val)
    }
    var val: UInt64 = 0
    var started = false
    for b in bytes {
      if b == 0 { break }
      if b == 0x20 { // ' '
        if started { break }
        continue
      }
      if b >= 0x30 && b <= 0x37 { // '0'...'7'
        started = true
        let digit = UInt64(b - 0x30)
        if val > (UInt64(Int64.max) - digit) / 8 {
          throw IosArchiveError.decompressionFailed("八进制 tar 头字段数值溢出")
        }
        val = (val << 3) | digit
      } else if started {
        break
      } else {
        throw IosArchiveError.decompressionFailed("非法八进制 tar 头字段")
      }
    }
    return Int64(val)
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

  internal static func parsePaxRecords(_ data: Data) -> [String: String] {
    var out: [String: String] = [:]
    let bytes = [UInt8](data)
    var offset = 0
    while offset < bytes.count {
      var sp = offset
      while sp < bytes.count && bytes[sp] != 0x20 { // ' '
        sp += 1
      }
      if sp >= bytes.count { break }
      guard let lenStr = String(bytes: bytes[offset..<sp], encoding: .utf8),
            let recLen = Int(lenStr),
            recLen > 0 else {
        break
      }
      let recEnd = offset + recLen
      let bodyStart = sp + 1
      if recEnd <= bodyStart || recEnd > bytes.count {
        break
      }
      var bodyEnd = recEnd
      if bodyEnd > bodyStart && bytes[bodyEnd - 1] == 0x0A { // '\n'
        bodyEnd -= 1
      }
      let body = String(decoding: bytes[bodyStart..<bodyEnd], as: UTF8.self)
      if let eq = body.firstIndex(of: "="), eq > body.startIndex {
        let key = String(body[..<eq])
        let val = String(body[body.index(after: eq)...])
        out[key] = val
      }
      offset = recEnd
    }
    return out
  }

  /// Symlink-safe recursive removal using `lstat` so cleanup never follows symlinks outside destination.
  private static func deleteTreeNoFollow(_ url: URL) {
    let path = url.path
    var st = stat()
    guard lstat(path, &st) == 0 else { return }
    if (st.st_mode & S_IFMT) == S_IFDIR {
      if (st.st_mode & 0o700) != 0o700 {
        chmod(path, (st.st_mode & 0o7777) | 0o700)
      }
      if let entries = try? FileManager.default.contentsOfDirectory(atPath: path) {
        for entry in entries {
          deleteTreeNoFollow(url.appendingPathComponent(entry))
        }
      }
      _ = rmdir(path)
    } else {
      _ = unlink(path)
    }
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
    let canonicalDestURL = destinationDir.resolvingSymlinksInPath().standardizedFileURL
    let canonicalDestDir = canonicalDestURL.path
    let destPrefix = canonicalDestDir.hasSuffix("/") ? canonicalDestDir : (canonicalDestDir + "/")

    func isWithinCanonicalDest(_ path: String) -> Bool {
      return path == canonicalDestDir || path.hasPrefix(destPrefix)
    }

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
    var createdDirs = Set<String>([canonicalDestDir])

    func verifyParentContained(_ fileURL: URL, rawName: String, createIfNeeded: Bool) throws -> URL {
      let parentURL = fileURL.deletingLastPathComponent().standardizedFileURL
      let parentRawPath = parentURL.path
      let preCanonURL = parentURL.resolvingSymlinksInPath().standardizedFileURL
      guard isWithinCanonicalDest(preCanonURL.path) else {
        throw IosArchiveError.unsafeArchivePath(rawName)
      }
      if createIfNeeded {
        if !createdDirs.contains(parentRawPath) {
          try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)
        }
        let postCanonURL = parentURL.resolvingSymlinksInPath().standardizedFileURL
        guard isWithinCanonicalDest(postCanonURL.path) else {
          throw IosArchiveError.unsafeArchivePath(rawName)
        }
        if postCanonURL.path == parentRawPath {
          createdDirs.insert(parentRawPath)
        }
        return URL(fileURLWithPath: postCanonURL.path, isDirectory: true)
      }
      return URL(fileURLWithPath: preCanonURL.path, isDirectory: true)
    }

    func invalidateCachedDirs(for symlinkPath: String, canonicalSymlinkPath: String?) {
      let symPrefix = symlinkPath.hasSuffix("/") ? symlinkPath : (symlinkPath + "/")
      let canonPrefix = canonicalSymlinkPath.map { $0.hasSuffix("/") ? $0 : ($0 + "/") }
      createdDirs = createdDirs.filter { p in
        if p == canonicalDestDir { return true }
        if p == symlinkPath || p.hasPrefix(symPrefix) { return false }
        if let cp = canonicalSymlinkPath, let cPref = canonPrefix, p == cp || p.hasPrefix(cPref) {
          return false
        }
        return true
      }
    }

    while let headerData = try readExact(512) {
      if headerData.count < 512 { break }
      let bytes = [UInt8](headerData)
      if bytes.allSatisfy({ $0 == 0 }) {
        continue
      }

      let rawName = readNullTerminated(bytes[0..<100])
      let mode = Int(try parseOctal(bytes[100..<108]) & 0o7777)
      let rawSize = try parseOctal(bytes[124..<136])
      if rawSize < 0 {
        throw IosArchiveError.decompressionFailed("归档条目长度为负数：\(rawSize)")
      }
      let typeFlag = bytes[156]
      let rawLink = readNullTerminated(bytes[157..<257])
      let magic = readNullTerminated(bytes[257..<263])
      let prefix = magic.hasPrefix("ustar") ? readNullTerminated(bytes[345..<500]) : ""

      // GNU LongName ('L') / LongLink ('K') / PAX ('x', 'g')
      if typeFlag == UInt8(ascii: "L") || typeFlag == UInt8(ascii: "K")
        || typeFlag == UInt8(ascii: "x") || typeFlag == UInt8(ascii: "g") {
        guard rawSize <= maxMetadataPayloadBytes else {
          throw IosArchiveError.decompressionFailed("归档元数据头超过安全上限：\(rawSize)")
        }
        let metaPadded = Int(((rawSize + 511) / 512) * 512)
        if let payload = try readExact(metaPadded) {
          let trimmed = payload.prefix(Int(rawSize))
          if typeFlag == UInt8(ascii: "L") {
            nextLongName = readNullTerminated([UInt8](trimmed)[...])
          } else if typeFlag == UInt8(ascii: "K") {
            nextLongLink = readNullTerminated([UInt8](trimmed)[...])
          } else {
            let parsed = parsePaxRecords(trimmed)
            if typeFlag == UInt8(ascii: "g") {
              for (k, v) in parsed { globalPax[k] = v }
            } else {
              for (k, v) in parsed { nextPax[k] = v }
            }
          }
        }
        continue
      }

      defer {
        nextLongName = nil
        nextLongLink = nil
        nextPax.removeAll(keepingCapacity: true)
      }

      let size: Int64
      if let rawPaxSize = nextPax["size"] ?? globalPax["size"] {
        guard let parsedPaxSize = Int64(rawPaxSize), parsedPaxSize >= 0 else {
          throw IosArchiveError.decompressionFailed("非法 PAX 长度字段：\(rawPaxSize)")
        }
        size = parsedPaxSize
      } else {
        size = rawSize
      }

      if size < 0 || size > maxUncompressedBytes || totalExtracted > maxUncompressedBytes - size {
        throw IosArchiveError.decompressionFailed("解压体积超过安全上限")
      }
      totalExtracted += size
      let paddedSize = Int(((size + 511) / 512) * 512)

      let combinedUstarName = prefix.isEmpty ? rawName : "\(prefix)/\(rawName)"
      let effectiveName = nextPax["path"] ?? nextLongName ?? globalPax["path"] ?? combinedUstarName
      let effectiveLink = nextPax["linkpath"] ?? nextLongLink ?? globalPax["linkpath"] ?? rawLink

      guard let cleanRel = try sanitizeRelativePath(effectiveName) else {
        if paddedSize > 0 { _ = try readExact(paddedSize) }
        continue
      }

      let targetURL = canonicalDestURL.appendingPathComponent(cleanRel).standardizedFileURL
      let isDir = (typeFlag == UInt8(ascii: "5")) || effectiveName.hasSuffix("/")
      let isSymlink = (typeFlag == UInt8(ascii: "2"))
      let isHardlink = (typeFlag == UInt8(ascii: "1"))
      let isRegular = (typeFlag == 0 || typeFlag == UInt8(ascii: "0") || typeFlag == UInt8(ascii: "7"))

      if isDir {
        _ = try verifyParentContained(targetURL, rawName: effectiveName, createIfNeeded: true)
        let preTargetCanon = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard isWithinCanonicalDest(preTargetCanon) else {
          throw IosArchiveError.unsafeArchivePath(effectiveName)
        }
        try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
        let postTargetCanon = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard isWithinCanonicalDest(postTargetCanon) else {
          throw IosArchiveError.unsafeArchivePath(effectiveName)
        }
        if postTargetCanon == targetURL.path {
          createdDirs.insert(targetURL.path)
        }
        if paddedSize > 0 { _ = try readExact(paddedSize) }
      } else if isSymlink {
        if paddedSize > 0 { _ = try readExact(paddedSize) }
        if effectiveLink.isEmpty { continue }
        if effectiveLink.hasPrefix("/") || effectiveLink.contains("\0") || effectiveLink.contains("\\") {
          throw IosArchiveError.unsafeArchivePath(effectiveLink)
        }
        let parentCanonURL = try verifyParentContained(targetURL, rawName: effectiveName, createIfNeeded: true)
        let lexicalLinkURL = URL(fileURLWithPath: effectiveLink, relativeTo: parentCanonURL).standardizedFileURL
        let resolvedLinkURL = lexicalLinkURL.resolvingSymlinksInPath().standardizedFileURL
        guard isWithinCanonicalDest(lexicalLinkURL.path),
              isWithinCanonicalDest(resolvedLinkURL.path) else {
          throw IosArchiveError.unsafeArchivePath(effectiveLink)
        }
        deleteTreeNoFollow(targetURL)
        try fm.createSymbolicLink(atPath: targetURL.path, withDestinationPath: effectiveLink)
        let canonicalSymPath = parentCanonURL.appendingPathComponent(targetURL.lastPathComponent).standardizedFileURL.path
        invalidateCachedDirs(for: targetURL.path, canonicalSymlinkPath: canonicalSymPath)
      } else if isHardlink {
        if paddedSize > 0 { _ = try readExact(paddedSize) }
        if let cleanTarget = try sanitizeRelativePath(effectiveLink) {
          let srcURL = canonicalDestURL.appendingPathComponent(cleanTarget).standardizedFileURL
          _ = try verifyParentContained(targetURL, rawName: effectiveName, createIfNeeded: true)
          var srcStat = stat()
          if lstat(srcURL.path, &srcStat) == 0 {
            let srcIsSymlink = (srcStat.st_mode & S_IFMT) == S_IFLNK
            let srcCanon = srcURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard !srcIsSymlink && isWithinCanonicalDest(srcCanon) else {
              throw IosArchiveError.unsafeArchivePath(effectiveLink)
            }
            deleteTreeNoFollow(targetURL)
            try? fm.linkItem(at: srcURL, to: targetURL)
          }
        }
      } else if isRegular {
        _ = try verifyParentContained(targetURL, rawName: effectiveName, createIfNeeded: true)
        deleteTreeNoFollow(targetURL)
        let preTargetCanon = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard isWithinCanonicalDest(preTargetCanon) else {
          throw IosArchiveError.unsafeArchivePath(effectiveName)
        }
        let fd = Darwin.open(targetURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else {
          throw IosArchiveError.decompressionFailed("无法安全创建目标文件：\(cleanRel)")
        }
        let outHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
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

  private static let backupMagicV1 = Data("GBIOSBK1".utf8)
  private static let backupMagicV2 = Data("GBIOSBK2".utf8)
  private static let pbkdf2V2Rounds: UInt32 = 100_000

  /// Legacy V1 key derivation (4,096 rounds) preserved strictly for backward-compatible decryption of `GBIOSBK1` backups.
  private static func deriveLegacyV1AesKey(passphrase: String, salt: Data) -> SymmetricKey {
    let passData = Data(passphrase.utf8)
    let passKey = SymmetricKey(data: passData)
    var current = Data(HMAC<SHA256>.authenticationCode(for: salt + Data([0, 0, 0, 1]), using: passKey))
    var block = current
    for _ in 1..<4096 {
      current = Data(HMAC<SHA256>.authenticationCode(for: current, using: passKey))
      for i in 0..<block.count {
        block[i] ^= current[i]
      }
    }
    return SymmetricKey(data: block)
  }

  /// V2 key derivation using CommonCrypto PBKDF2-HMAC-SHA256 (100,000 rounds).
  private static func deriveV2AesKey(passphrase: String, salt: Data) throws -> SymmetricKey {
    var passBytes = Array(passphrase.utf8).map { Int8(bitPattern: $0) }
    let passLen = passBytes.count
    if passBytes.isEmpty {
      passBytes.append(0)
    }
    var derivedKey = Data(count: 32)
    let status: Int32 = derivedKey.withUnsafeMutableBytes { derivedPtr in
      guard let derivedBase = derivedPtr.bindMemory(to: UInt8.self).baseAddress else {
        return Int32(kCCParamError)
      }
      return salt.withUnsafeBytes { saltPtr in
        guard let saltBase = saltPtr.bindMemory(to: UInt8.self).baseAddress else {
          return Int32(kCCParamError)
        }
        return passBytes.withUnsafeBufferPointer { passBuf in
          return CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passBuf.baseAddress,
            passLen,
            saltBase,
            salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            pbkdf2V2Rounds,
            derivedBase,
            32
          )
        }
      }
    }
    guard status == kCCSuccess else {
      throw IosArchiveError.encryptionFailed("PBKDF2 密钥派生失败 (status=\(status))")
    }
    return SymmetricKey(data: derivedKey)
  }

  public static func encryptBackupBundle(plainJsonData: Data, passphrase: String) throws -> Data {
    var salt = Data(count: 16)
    let rngStatus = salt.withUnsafeMutableBytes { rawPtr -> OSStatus in
      guard let base = rawPtr.baseAddress else { return errSecParam }
      return SecRandomCopyBytes(kSecRandomDefault, 16, base)
    }
    guard rngStatus == errSecSuccess else {
      throw IosArchiveError.encryptionFailed("安全随机数生成失败 (status=\(rngStatus))")
    }
    let key = try deriveV2AesKey(passphrase: passphrase, salt: salt)
    let compressed = try (plainJsonData as NSData).compressed(using: .zlib) as Data
    let sealed = try AES.GCM.seal(compressed, using: key)
    guard let combined = sealed.combined else {
      throw IosArchiveError.encryptionFailed("无法封装加密数据")
    }
    var out = Data()
    out.append(backupMagicV2)
    out.append(salt)
    out.append(combined)
    return out
  }

  public static func decryptBackupBundle(encryptedData: Data, passphrase: String) throws -> Data {
    let headerLen = backupMagicV2.count
    guard encryptedData.count > headerLen + 16 + 28 else {
      throw IosArchiveError.encryptionFailed("不是有效的 GrassBag 加密备份文件")
    }
    let magic = encryptedData.prefix(headerLen)
    let saltStart = headerLen
    let salt = encryptedData.subdata(in: saltStart..<(saltStart + 16))
    let combined = encryptedData.subdata(in: (saltStart + 16)..<encryptedData.count)
    let key: SymmetricKey
    if magic == backupMagicV2 {
      key = try deriveV2AesKey(passphrase: passphrase, salt: salt)
    } else if magic == backupMagicV1 {
      key = deriveLegacyV1AesKey(passphrase: passphrase, salt: salt)
    } else {
      throw IosArchiveError.encryptionFailed("不是有效的 GrassBag 加密备份文件")
    }
    let box = try AES.GCM.SealedBox(combined: combined)
    let compressed = try AES.GCM.open(box, using: key)
    return try (compressed as NSData).decompressed(using: .zlib) as Data
  }
}
