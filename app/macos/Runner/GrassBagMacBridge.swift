import AppKit
import AVFoundation
import Contacts
import CoreGraphics
import CoreLocation
import CryptoKit
import Darwin
import EventKit
import FlutterMacOS
import Foundation
import ImageIO
import IOKit.ps
import LocalAuthentication
import PDFKit
import Photos
import Security
import Speech
import UniformTypeIdentifiers
import UserNotifications
import Vision
import WebKit

// MARK: - Helper Utilities

private func gbColorFromArgb(_ argb: Int?) -> NSColor? {
  guard let raw = argb else { return nil }
  let u = UInt32(truncatingIfNeeded: raw)
  let a = CGFloat((u >> 24) & 0xFF) / 255.0
  let r = CGFloat((u >> 16) & 0xFF) / 255.0
  let g = CGFloat((u >> 8) & 0xFF) / 255.0
  let b = CGFloat(u & 0xFF) / 255.0
  return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

private func gbAppearance(isDark: Bool?) -> NSAppearance? {
  guard let isDark = isDark else { return nil }
  return NSAppearance(named: isDark ? .darkAqua : .aqua)
}

private func gbClearMethodChannel(_ channel: FlutterMethodChannel) {
  if Thread.isMainThread {
    channel.setMethodCallHandler(nil)
  } else {
    DispatchQueue.main.async {
      channel.setMethodCallHandler(nil)
    }
  }
}

internal let gbSpeechRmsMinIntervalNs: UInt64 = 60_000_000 // ~16Hz

internal enum GbOpenUrlValidationResult: Equatable {
  case allowed(URL)
  case rejected(reason: String)
}

internal enum GbMacAudioSourceValidationResult: Equatable {
  case allowed(URL)
  case rejected(reason: String)
}

internal final class GbNoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

internal func gbMakeDirectNoRedirectURLSession(
  timeoutIntervalForRequest: TimeInterval,
  timeoutIntervalForResource: TimeInterval? = nil,
  httpMaximumConnectionsPerHost: Int? = nil,
  protocolClasses: [AnyClass]? = nil,
  delegate: URLSessionDelegate? = nil
) -> URLSession {
  let cfg = URLSessionConfiguration.ephemeral
  cfg.connectionProxyDictionary = [:]
  cfg.httpShouldSetCookies = false
  cfg.httpCookieAcceptPolicy = .never
  cfg.urlCache = nil
  cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
  cfg.timeoutIntervalForRequest = timeoutIntervalForRequest
  if let resourceTimeout = timeoutIntervalForResource {
    cfg.timeoutIntervalForResource = resourceTimeout
  }
  if let maxConns = httpMaximumConnectionsPerHost {
    cfg.httpMaximumConnectionsPerHost = maxConns
  }
  if let protocolClasses = protocolClasses {
    cfg.protocolClasses = protocolClasses
  }
  return URLSession(configuration: cfg, delegate: delegate ?? GbNoRedirectSessionDelegate(), delegateQueue: nil)
}

internal struct GbSyncHttpProbeResponse {
  let statusCode: Int
  let data: Data?
  let latencyMs: Int
  let timedOut: Bool
}

internal final class GbSyncHttpProbeState {
  private let lock = NSLock()
  private var settled = false
  private var statusCode = 0
  private var data: Data?
  private var latencyMs = 1
  private var timedOut = false

  @discardableResult
  func complete(statusCode: Int, data: Data?, latencyMs: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !settled else { return false }
    settled = true
    self.statusCode = statusCode
    self.data = data
    self.latencyMs = latencyMs
    self.timedOut = false
    return true
  }

  func markTimedOutIfUnsettled(latencyMs: Int) -> GbSyncHttpProbeResponse {
    lock.lock()
    defer { lock.unlock() }
    if !settled {
      settled = true
      self.timedOut = true
      self.latencyMs = latencyMs
    }
    return GbSyncHttpProbeResponse(
      statusCode: statusCode,
      data: data,
      latencyMs: self.latencyMs,
      timedOut: timedOut
    )
  }

  func snapshot() -> GbSyncHttpProbeResponse {
    lock.lock()
    defer { lock.unlock() }
    return GbSyncHttpProbeResponse(
      statusCode: statusCode,
      data: data,
      latencyMs: latencyMs,
      timedOut: timedOut
    )
  }
}

internal func gbPerformSyncHttpProbe(
  session: URLSession,
  request: URLRequest,
  waitTimeout: TimeInterval
) -> GbSyncHttpProbeResponse {
  let sem = DispatchSemaphore(value: 0)
  let state = GbSyncHttpProbeState()
  let start = DispatchTime.now()

  let task = session.dataTask(with: request) { data, resp, _ in
    let elapsedMs = max(1, Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000))
    let httpStatus = (resp as? HTTPURLResponse)?.statusCode ?? 0
    let body = (resp is HTTPURLResponse) ? data : nil
    if state.complete(statusCode: httpStatus, data: body, latencyMs: elapsedMs) {
      sem.signal()
    }
  }
  task.resume()

  _ = sem.wait(timeout: .now() + waitTimeout)
  let elapsedMs = max(1, Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000))
  let outcome = state.markTimedOutIfUnsettled(latencyMs: elapsedMs)
  if outcome.timedOut {
    task.cancel()
  }
  return outcome
}

internal func gbDefaultMacAudioAllowedLocalRoots() -> [URL] {
  var roots: [URL] = [FileManager.default.temporaryDirectory]
  if let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
    let bundleId = Bundle.main.bundleIdentifier ?? "dev.grassbag.grassbag"
    roots.append(cachesDir.appendingPathComponent(bundleId, isDirectory: true))
  }
  return roots
}

private func gbExtractLeadingUrlScheme(_ value: String) -> String? {
  guard let colonIdx = value.firstIndex(of: ":") else { return nil }
  let prefix = value[..<colonIdx]
  guard let first = prefix.unicodeScalars.first,
        (first.value >= 0x41 && first.value <= 0x5A) || (first.value >= 0x61 && first.value <= 0x7A) else {
    return nil
  }
  for scalar in prefix.unicodeScalars.dropFirst() {
    let v = scalar.value
    let isAlphaNum = (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39)
    if !isAlphaNum && scalar != "+" && scalar != "-" && scalar != "." {
      return nil
    }
  }
  return String(prefix).lowercased()
}

private func gbIsPathStrictlyInsideDirectory(candidateURL: URL, rootDirectoryURL: URL) -> Bool {
  let rootPath = rootDirectoryURL.standardizedFileURL.resolvingSymlinksInPath().path
  let candPath = candidateURL.standardizedFileURL.resolvingSymlinksInPath().path
  guard !rootPath.isEmpty, !candPath.isEmpty, candPath != rootPath else { return false }
  let rootPrefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
  return candPath.hasPrefix(rootPrefix)
}

private func gbHasAuthorityUserInfo(_ rawUrl: String) -> Bool {
  guard let schemeRange = rawUrl.range(of: "://") else { return false }
  let afterScheme = rawUrl[schemeRange.upperBound...]
  let endIdx = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
  return afterScheme[..<endIdx].contains("@")
}

private func gbExtractRawAuthorityHost(_ rawUrl: String) -> String? {
  guard let schemeRange = rawUrl.range(of: "://") else { return nil }
  let afterScheme = rawUrl[schemeRange.upperBound...]
  let endIdx = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
  let authority = afterScheme[..<endIdx]
  guard !authority.isEmpty else { return nil }
  if authority.hasPrefix("[") {
    if let closeIdx = authority.firstIndex(of: "]") {
      return String(authority[...closeIdx])
    }
    return String(authority)
  }
  if let colonIdx = authority.firstIndex(of: ":") {
    return String(authority[..<colonIdx])
  }
  return String(authority)
}

private func gbIsAsciiHexDigit(_ scalar: UnicodeScalar) -> Bool {
  let v = scalar.value
  return (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x66)
}

private func gbIsAsciiOctalDigit(_ scalar: UnicodeScalar) -> Bool {
  let v = scalar.value
  return v >= 0x30 && v <= 0x37
}

private func gbIsAsciiDecimalDigit(_ scalar: UnicodeScalar) -> Bool {
  let v = scalar.value
  return v >= 0x30 && v <= 0x39
}

private func gbNormalizeMacAudioHostLiteral(_ rawHost: String) -> String {
  var h = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  if h.hasPrefix("[") && h.hasSuffix("]") && h.count >= 2 {
    h = String(h.dropFirst().dropLast())
  }
  if let pctIdx = h.firstIndex(of: "%") {
    h = String(h[..<pctIdx])
  }
  while h.hasSuffix(".") {
    h.removeLast()
  }
  return h
}

private func gbTryParseLegacyIpv4(_ normalizedHost: String) -> [UInt8]? {
  guard !normalizedHost.isEmpty else { return nil }
  let parts = normalizedHost.split(separator: ".", omittingEmptySubsequences: false)
  guard !parts.isEmpty, parts.count <= 4 else { return nil }
  var values: [UInt64] = []
  values.reserveCapacity(parts.count)
  for partSub in parts {
    let part = String(partSub)
    guard !part.isEmpty else { return nil }
    let parsed: UInt64?
    if part.hasPrefix("0x") {
      let hex = String(part.dropFirst(2))
      guard !hex.isEmpty, hex.unicodeScalars.allSatisfy(gbIsAsciiHexDigit) else { return nil }
      parsed = UInt64(hex, radix: 16)
    } else if part.count > 1 && part.hasPrefix("0") {
      guard part.unicodeScalars.allSatisfy(gbIsAsciiOctalDigit) else { return nil }
      parsed = UInt64(part, radix: 8)
    } else {
      guard part.unicodeScalars.allSatisfy(gbIsAsciiDecimalDigit) else { return nil }
      parsed = UInt64(part, radix: 10)
    }
    guard let value = parsed, value <= UInt64(UInt32.max) else { return nil }
    values.append(value)
  }
  for i in 0..<(values.count - 1) {
    if values[i] > 255 { return nil }
  }
  let maxLast: UInt64 = 1 << UInt64(8 * (5 - values.count))
  guard let lastValue = values.last, lastValue < maxLast else { return nil }
  var ipv4 = lastValue
  for i in 0..<(values.count - 1) {
    ipv4 += values[i] << UInt64(8 * (3 - i))
  }
  return [
    UInt8((ipv4 >> 24) & 0xFF),
    UInt8((ipv4 >> 16) & 0xFF),
    UInt8((ipv4 >> 8) & 0xFF),
    UInt8(ipv4 & 0xFF),
  ]
}

private func gbLooksLikeAllNumericHost(_ normalizedHost: String) -> Bool {
  guard !normalizedHost.isEmpty else { return false }
  let parts = normalizedHost.split(separator: ".", omittingEmptySubsequences: false)
  guard !parts.isEmpty else { return false }
  return parts.allSatisfy { partSub in
    let part = String(partSub)
    guard !part.isEmpty else { return false }
    if part.hasPrefix("0x") {
      let hex = String(part.dropFirst(2))
      return !hex.isEmpty && hex.unicodeScalars.allSatisfy(gbIsAsciiHexDigit)
    }
    return part.unicodeScalars.allSatisfy(gbIsAsciiDecimalDigit)
  }
}

private func gbExtractEmbeddedIpv4FromIpv6(_ raw: [UInt8]) -> [UInt8]? {
  guard raw.count == 16 else { return nil }
  let first8Zero = raw[0..<8].allSatisfy { $0 == 0 }
  if first8Zero {
    // IPv4-translated IPv6 (SIIT, RFC 2765): ::ffff:0:a.b.c.d
    if raw[8] == 0xFF && raw[9] == 0xFF && raw[10] == 0x00 && raw[11] == 0x00 {
      return Array(raw[12..<16])
    }
    if raw[8] == 0x00 && raw[9] == 0x00 {
      // IPv4-mapped IPv6 (RFC 4291): ::ffff:a.b.c.d
      if raw[10] == 0xFF && raw[11] == 0xFF {
        return Array(raw[12..<16])
      }
      // IPv4-compatible IPv6: ::a.b.c.d (excluding :: and ::1)
      if raw[10] == 0x00 && raw[11] == 0x00
          && (raw[12] != 0 || raw[13] != 0 || raw[14] != 0 || raw[15] > 1) {
        return Array(raw[12..<16])
      }
    }
  }
  // NAT64 well-known prefix (RFC 6052: 64:ff9b::/96)
  if raw[0] == 0x00 && raw[1] == 0x64 && raw[2] == 0xFF && raw[3] == 0x9B
      && raw[4..<12].allSatisfy({ $0 == 0 }) {
    return Array(raw[12..<16])
  }
  // NAT64 local-use prefix (RFC 8215: 64:ff9b:1::/48)
  if raw[0] == 0x00 && raw[1] == 0x64 && raw[2] == 0xFF && raw[3] == 0x9B
      && raw[4] == 0x00 && raw[5] == 0x01 {
    return Array(raw[12..<16])
  }
  // 6to4 (RFC 3056: 2002::/16) embeds IPv4 in bytes 2..<6
  if raw[0] == 0x20 && raw[1] == 0x02 {
    return Array(raw[2..<6])
  }
  // Teredo (RFC 4380: 2001:0000::/32) embeds bitwise-inverted client IPv4 in bytes 12..<16
  if raw[0] == 0x20 && raw[1] == 0x01 && raw[2] == 0x00 && raw[3] == 0x00 {
    return [
      raw[12] ^ 0xFF,
      raw[13] ^ 0xFF,
      raw[14] ^ 0xFF,
      raw[15] ^ 0xFF,
    ]
  }
  return nil
}

private func gbIsRestrictedIpv4Bytes(_ v4: [UInt8]) -> Bool {
  guard v4.count == 4 else { return true }
  // Unspecified: 0.0.0.0/8
  if v4[0] == 0 { return true }
  // Loopback: 127.0.0.0/8
  if v4[0] == 127 { return true }
  // Private RFC 1918: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16
  if v4[0] == 10 { return true }
  if v4[0] == 172 && (16...31).contains(v4[1]) { return true }
  if v4[0] == 192 && v4[1] == 168 { return true }
  // CGNAT (RFC 6598): 100.64.0.0/10 (also covers Alibaba Cloud IMDS 100.100.100.200)
  if v4[0] == 100 && (64...127).contains(v4[1]) { return true }
  // Link-local / AWS / GCP / Azure IMDS: 169.254.0.0/16
  if v4[0] == 169 && v4[1] == 254 { return true }
  // IETF Protocol Assignments (192.0.0.0/24) & TEST-NET-1 (192.0.2.0/24)
  if v4[0] == 192 && v4[1] == 0 && (v4[2] == 0 || v4[2] == 2) { return true }
  // 6to4 Relay Anycast (192.88.99.0/24)
  if v4[0] == 192 && v4[1] == 88 && v4[2] == 99 { return true }
  // Benchmarking (198.18.0.0/15)
  if v4[0] == 198 && (v4[1] == 18 || v4[1] == 19) { return true }
  // TEST-NET-2 (198.51.100.0/24)
  if v4[0] == 198 && v4[1] == 51 && v4[2] == 100 { return true }
  // TEST-NET-3 (203.0.113.0/24)
  if v4[0] == 203 && v4[1] == 0 && v4[2] == 113 { return true }
  // Multicast (224.0.0.0/4) & Reserved / Broadcast (240.0.0.0/4)
  if v4[0] >= 224 { return true }
  return false
}

private func gbIsRestrictedIpv6Bytes(_ v6: [UInt8]) -> Bool {
  guard v6.count == 16 else { return true }
  // Unspecified (::)
  if v6.allSatisfy({ $0 == 0 }) { return true }
  // Loopback (::1)
  if v6[0..<15].allSatisfy({ $0 == 0 }) && v6[15] == 1 { return true }
  // Link-local (fe80::/10) and deprecated site-local (fec0::/10, RFC 3879)
  if v6[0] == 0xFE && ((v6[1] & 0xC0) == 0x80 || (v6[1] & 0xC0) == 0xC0) { return true }
  // Unique Local Address / ULA (fc00::/7, RFC 4193; also covers AWS IPv6 IMDS fd00:ec2::254)
  if (v6[0] & 0xFE) == 0xFC { return true }
  // Multicast (ff00::/8)
  if v6[0] == 0xFF { return true }
  // Discard-Only (100::/64, RFC 6666)
  if v6[0] == 0x01 && v6[1] == 0x00 && v6[2..<8].allSatisfy({ $0 == 0 }) { return true }
  // Documentation (2001:db8::/32, RFC 3849)
  if v6[0] == 0x20 && v6[1] == 0x01 && v6[2] == 0x0D && v6[3] == 0xB8 { return true }
  // Benchmarking (2001:2::/48, RFC 5180)
  if v6[0] == 0x20 && v6[1] == 0x01 && v6[2] == 0x00 && v6[3] == 0x02
      && v6[4] == 0x00 && v6[5] == 0x00 { return true }
  // ORCHID / ORCHIDv2 (2001:10::/28, 2001:20::/28)
  if v6[0] == 0x20 && v6[1] == 0x01 && v6[2] == 0x00
      && ((v6[3] & 0xF0) == 0x10 || (v6[3] & 0xF0) == 0x20) { return true }
  // Fail-closed on local-use NAT64 (64:ff9b:1::/48), 6to4 (2002::/16), and Teredo (2001:0000::/32)
  if (v6[0] == 0x00 && v6[1] == 0x64 && v6[2] == 0xFF && v6[3] == 0x9B && v6[4] == 0x00 && v6[5] == 0x01)
      || (v6[0] == 0x20 && v6[1] == 0x02)
      || (v6[0] == 0x20 && v6[1] == 0x01 && v6[2] == 0x00 && v6[3] == 0x00) {
    return true
  }
  if let embeddedV4 = gbExtractEmbeddedIpv4FromIpv6(v6) {
    return gbIsRestrictedIpv4Bytes(embeddedV4)
  }
  return false
}

internal func gbIsRestrictedMacAudioHost(_ rawHost: String) -> Bool {
  let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return true }
  if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil || trimmed.contains("\\") || trimmed.contains("/") {
    return true
  }
  let hasBrackets = trimmed.contains("[") || trimmed.contains("]")
  let normalized = gbNormalizeMacAudioHostLiteral(trimmed)
  guard !normalized.isEmpty else { return true }

  // IPv6 or bracketed literal: strict RFC parse, fail-closed on malformed IPv6
  if hasBrackets || normalized.contains(":") {
    if hasBrackets && !(trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
      return true
    }
    var addr6 = in6_addr()
    guard normalized.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 else {
      return true
    }
    let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
    return gbIsRestrictedIpv6Bytes(bytes)
  }

  // Malformed DNS labels
  if normalized.hasPrefix(".") || normalized.contains("..") {
    return true
  }

  // Loopback, mDNS link-local, and cloud metadata aliases (aligned with mini_app_host_policy.dart R43)
  if normalized == "localhost"
      || normalized.hasSuffix(".localhost")
      || normalized == "ip6-localhost"
      || normalized == "ip6-loopback"
      || normalized == "local"
      || normalized.hasSuffix(".local")
      || normalized == "metadata.google.internal"
      || normalized.hasSuffix(".metadata.google.internal")
      || normalized == "metadata.goog"
      || normalized.hasSuffix(".metadata.goog")
      || normalized == "metadata.azure.internal"
      || normalized.hasSuffix(".metadata.azure.internal")
      || normalized == "instance-data"
      || normalized.hasSuffix(".instance-data")
      || normalized == "instance-data.ec2.internal"
      || normalized.hasSuffix(".instance-data.ec2.internal")
      || normalized == "metadata.tencentyun.com"
      || normalized.hasSuffix(".metadata.tencentyun.com") {
    return true
  }

  // Standard and legacy 1~4 segment decimal/octal/hex IPv4 literals
  if let v4 = gbTryParseLegacyIpv4(normalized) {
    return gbIsRestrictedIpv4Bytes(v4)
  }

  // All-numeric / malformed numeric IPv4 hostnames fail closed
  if gbLooksLikeAllNumericHost(normalized) {
    return true
  }

  return false
}

internal func gbValidateMacAudioSource(
  _ rawInput: String?,
  allowedLocalRoots: [URL] = gbDefaultMacAudioAllowedLocalRoots()
) -> GbMacAudioSourceValidationResult {
  guard let raw = rawInput else {
    return .rejected(reason: "音频路径或 URL 为空")
  }
  for scalar in raw.unicodeScalars {
    if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.controlCharacters.contains(scalar) {
      return .rejected(reason: "音频路径或 URL 包含非法控制字符或空字节")
    }
  }
  let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " "))
  guard !trimmed.isEmpty else {
    return .rejected(reason: "音频路径或 URL 为空")
  }

  let validateLocalFile: (URL) -> GbMacAudioSourceValidationResult = { candidate in
    let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
    guard allowedLocalRoots.contains(where: {
      gbIsPathStrictlyInsideDirectory(candidateURL: resolved, rootDirectoryURL: $0)
    }) else {
      return .rejected(reason: "本地音频路径超出允许的应用缓存或临时目录")
    }
    guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]),
          values.isRegularFile == true,
          values.isDirectory != true else {
      return .rejected(reason: "本地音频路径不是有效的常规文件")
    }
    return .allowed(resolved)
  }

  if let scheme = gbExtractLeadingUrlScheme(trimmed) {
    if scheme == "http" || scheme == "https" {
      if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil || trimmed.contains("\\") {
        return .rejected(reason: "远程音频 URL 包含非法空白或反斜杠字符")
      }
      if gbHasAuthorityUserInfo(trimmed) {
        return .rejected(reason: "远程音频 URL 不允许包含内嵌凭据或 @ 用户信息")
      }
      guard let comps = URLComponents(string: trimmed) else {
        return .rejected(reason: "无效的远程音频 URL")
      }
      if comps.user != nil || comps.password != nil
          || comps.percentEncodedUser != nil || comps.percentEncodedPassword != nil {
        return .rejected(reason: "远程音频 URL 不允许包含内嵌凭据")
      }
      switch gbValidateExternalOpenUrl(trimmed) {
      case .allowed(let url):
        guard let validatedScheme = url.scheme?.lowercased(),
              validatedScheme == "http" || validatedScheme == "https" else {
          return .rejected(reason: "不支持的音频协议: \(scheme)")
        }
        if url.user != nil || url.password != nil {
          return .rejected(reason: "远程音频 URL 不允许包含内嵌凭据")
        }
        guard let compHost = comps.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !compHost.isEmpty,
              let urlHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !urlHost.isEmpty else {
          return .rejected(reason: "远程音频 URL 缺少有效主机名")
        }
        if gbIsRestrictedMacAudioHost(compHost) || gbIsRestrictedMacAudioHost(urlHost) {
          return .rejected(reason: "远程音频 URL 目标主机受限，禁止访问回环、内网或元数据地址")
        }
        if let rawAuthorityHost = gbExtractRawAuthorityHost(trimmed),
           gbIsRestrictedMacAudioHost(rawAuthorityHost) {
          return .rejected(reason: "远程音频 URL 目标主机受限，禁止访问回环、内网或元数据地址")
        }
        return .allowed(url)
      case .rejected(let reason):
        return .rejected(reason: reason)
      }
    }
    if scheme == "file" {
      guard let fileUrl = URL(string: trimmed), fileUrl.isFileURL else {
        return .rejected(reason: "无效的本地音频 URL")
      }
      if let host = fileUrl.host, !host.isEmpty, host.lowercased() != "localhost" {
        return .rejected(reason: "不支持包含远程主机的 file URL")
      }
      return validateLocalFile(fileUrl)
    }
    return .rejected(reason: "不支持的音频协议: \(scheme)")
  }

  guard trimmed.hasPrefix("/") else {
    return .rejected(reason: "本地音频路径必须为受控目录内的绝对路径")
  }
  return validateLocalFile(URL(fileURLWithPath: trimmed))
}

// MARK: - Protected Atomic File I/O & Locked Fallback Vault (R50-A5)

internal enum GbProtectedFileError: Error, Equatable {
  case invalidPath
  case parentDirectoryInvalid
  case symlinkNotAllowed
  case notRegularFile
  case ioFailed(Int32)
}

private func gbStripTrailingSlashes(_ path: String) -> String {
  var p = path
  while p.count > 1 && p.hasSuffix("/") {
    p.removeLast()
  }
  return p
}

internal func gbNormalizeProtectedPath(_ rawPath: String) -> String? {
  guard !rawPath.isEmpty, !rawPath.contains("\0"), rawPath.hasPrefix("/") else {
    return nil
  }
  let rawComponents = rawPath.split(separator: "/", omittingEmptySubsequences: true)
  var components: [Substring] = []
  components.reserveCapacity(rawComponents.count + 1)
  for comp in rawComponents {
    if comp == "." {
      continue
    }
    if comp == ".." {
      return nil
    }
    components.append(comp)
  }
  if components.isEmpty {
    return "/"
  }
  // Normalize only known Apple fixed top-level system symlink prefixes.
  // Never treat arbitrary user-controlled ancestor symlinks as trusted system links.
  if let first = components.first, first == "var" || first == "tmp" || first == "etc" {
    components.insert("private", at: 0)
  }
  return "/" + components.joined(separator: "/")
}

private func gbTightenProtectedDirectoryFd(at directoryPath: String) throws {
  let fd = Darwin.open(directoryPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
  guard fd >= 0 else {
    let openErr = errno
    if openErr == ELOOP {
      throw GbProtectedFileError.symlinkNotAllowed
    }
    if openErr == ENOTDIR {
      throw GbProtectedFileError.parentDirectoryInvalid
    }
    throw GbProtectedFileError.ioFailed(openErr)
  }
  defer { _ = Darwin.close(fd) }

  var fst = stat()
  guard Darwin.fstat(fd, &fst) == 0 else {
    throw GbProtectedFileError.ioFailed(errno)
  }
  guard (fst.st_mode & S_IFMT) == S_IFDIR else {
    throw GbProtectedFileError.parentDirectoryInvalid
  }
  if (fst.st_mode & 0o777) != 0o700 {
    guard Darwin.fchmod(fd, mode_t(0o700)) == 0 else {
      throw GbProtectedFileError.ioFailed(errno)
    }
  }
}

private func gbEnsureProtectedDirectoryReturningPath(_ directoryURL: URL) throws -> String {
  guard directoryURL.isFileURL else {
    throw GbProtectedFileError.invalidPath
  }
  guard let normalizedPath = gbNormalizeProtectedPath(directoryURL.path),
        normalizedPath != "/" else {
    throw GbProtectedFileError.invalidPath
  }

  let components = normalizedPath.split(separator: "/", omittingEmptySubsequences: true)
  var currentPath = ""
  for component in components {
    currentPath += "/" + component

    var st = stat()
    if Darwin.lstat(currentPath, &st) == 0 {
      let modeType = st.st_mode & S_IFMT
      if modeType == S_IFLNK {
        throw GbProtectedFileError.symlinkNotAllowed
      }
      guard modeType == S_IFDIR else {
        throw GbProtectedFileError.parentDirectoryInvalid
      }
      continue
    }

    let lstatErr = errno
    if lstatErr == ELOOP {
      throw GbProtectedFileError.symlinkNotAllowed
    }
    if lstatErr == ENOTDIR {
      throw GbProtectedFileError.parentDirectoryInvalid
    }
    guard lstatErr == ENOENT else {
      throw GbProtectedFileError.ioFailed(lstatErr)
    }

    var createdThisStep = false
    if Darwin.mkdir(currentPath, mode_t(0o700)) == 0 {
      createdThisStep = true
    } else {
      let mkdirErr = errno
      if mkdirErr == ELOOP {
        throw GbProtectedFileError.symlinkNotAllowed
      }
      if mkdirErr == ENOTDIR {
        throw GbProtectedFileError.parentDirectoryInvalid
      }
      guard mkdirErr == EEXIST else {
        throw GbProtectedFileError.ioFailed(mkdirErr)
      }
    }

    var postSt = stat()
    guard Darwin.lstat(currentPath, &postSt) == 0 else {
      throw GbProtectedFileError.ioFailed(errno)
    }
    let postType = postSt.st_mode & S_IFMT
    if postType == S_IFLNK {
      throw GbProtectedFileError.symlinkNotAllowed
    }
    guard postType == S_IFDIR else {
      throw GbProtectedFileError.parentDirectoryInvalid
    }
    if createdThisStep && (postSt.st_mode & 0o777) != 0o700 {
      try gbTightenProtectedDirectoryFd(at: currentPath)
    }
  }

  try gbTightenProtectedDirectoryFd(at: normalizedPath)
  return normalizedPath
}

internal func gbEnsureProtectedDirectory(_ directoryURL: URL) throws {
  _ = try gbEnsureProtectedDirectoryReturningPath(directoryURL)
}

internal func gbWriteProtectedFileAtomic(data: Data, to destinationURL: URL) throws {
  guard destinationURL.isFileURL else {
    throw GbProtectedFileError.invalidPath
  }
  guard let normalizedDestPath = gbNormalizeProtectedPath(destinationURL.path),
        normalizedDestPath != "/" else {
    throw GbProtectedFileError.invalidPath
  }

  let normalizedDestURL = URL(fileURLWithPath: normalizedDestPath)
  let parentURL = normalizedDestURL.deletingLastPathComponent()
  let parentPath = try gbEnsureProtectedDirectoryReturningPath(parentURL)
  let leafName = normalizedDestURL.lastPathComponent
  guard !leafName.isEmpty, leafName != ".", leafName != "..", leafName != "/" else {
    throw GbProtectedFileError.invalidPath
  }
  let destPath = parentPath + "/" + leafName

  var destSt = stat()
  if Darwin.lstat(destPath, &destSt) == 0 {
    let destType = destSt.st_mode & S_IFMT
    if destType == S_IFLNK {
      throw GbProtectedFileError.symlinkNotAllowed
    }
    guard destType == S_IFREG else {
      throw GbProtectedFileError.notRegularFile
    }
  } else {
    let err = errno
    if err != ENOENT {
      throw GbProtectedFileError.ioFailed(err)
    }
  }

  let tmpName = ".\(leafName).tmp.\(UUID().uuidString)"
  let tmpPath = parentPath + "/" + tmpName
  let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
  guard fd >= 0 else {
    throw GbProtectedFileError.ioFailed(errno)
  }

  var shouldUnlinkTmp = true
  defer {
    if shouldUnlinkTmp {
      _ = Darwin.unlink(tmpPath)
    }
  }

  do {
    try data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress, rawBuf.count > 0 else { return }
      var offset = 0
      while offset < rawBuf.count {
        let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
        if written < 0 {
          let err = errno
          if err == EINTR { continue }
          throw GbProtectedFileError.ioFailed(err)
        }
        if written == 0 {
          throw GbProtectedFileError.ioFailed(EIO)
        }
        offset += written
      }
    }
    if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
      throw GbProtectedFileError.ioFailed(errno)
    }
    if Darwin.fsync(fd) != 0 {
      throw GbProtectedFileError.ioFailed(errno)
    }
  } catch {
    _ = Darwin.close(fd)
    throw error
  }

  if Darwin.close(fd) != 0 {
    throw GbProtectedFileError.ioFailed(errno)
  }

  var postDestSt = stat()
  if Darwin.lstat(destPath, &postDestSt) == 0 {
    let destType = postDestSt.st_mode & S_IFMT
    if destType == S_IFLNK {
      throw GbProtectedFileError.symlinkNotAllowed
    }
    guard destType == S_IFREG else {
      throw GbProtectedFileError.notRegularFile
    }
  } else {
    let err = errno
    if err != ENOENT {
      throw GbProtectedFileError.ioFailed(err)
    }
  }

  guard Darwin.rename(tmpPath, destPath) == 0 else {
    throw GbProtectedFileError.ioFailed(errno)
  }
  shouldUnlinkTmp = false
}

internal func gbReadProtectedFile(at fileURL: URL, maxBytes: Int = 16 * 1024 * 1024) throws -> Data {
  guard fileURL.isFileURL else {
    throw GbProtectedFileError.invalidPath
  }
  let filePath = gbStripTrailingSlashes(fileURL.path)
  guard !filePath.isEmpty else {
    throw GbProtectedFileError.invalidPath
  }

  var st = stat()
  guard Darwin.lstat(filePath, &st) == 0 else {
    throw GbProtectedFileError.ioFailed(errno)
  }
  let modeType = st.st_mode & S_IFMT
  if modeType == S_IFLNK {
    throw GbProtectedFileError.symlinkNotAllowed
  }
  guard modeType == S_IFREG else {
    throw GbProtectedFileError.notRegularFile
  }

  let fd = Darwin.open(filePath, O_RDONLY | O_NOFOLLOW)
  guard fd >= 0 else {
    let err = errno
    if err == ELOOP {
      throw GbProtectedFileError.symlinkNotAllowed
    }
    throw GbProtectedFileError.ioFailed(err)
  }
  defer { _ = Darwin.close(fd) }

  var fst = stat()
  guard Darwin.fstat(fd, &fst) == 0 else {
    throw GbProtectedFileError.ioFailed(errno)
  }
  guard (fst.st_mode & S_IFMT) == S_IFREG else {
    throw GbProtectedFileError.notRegularFile
  }
  if (fst.st_mode & 0o777) != 0o600 {
    _ = Darwin.fchmod(fd, mode_t(0o600))
  }
  if maxBytes > 0 && Int64(fst.st_size) > Int64(maxBytes) {
    throw GbProtectedFileError.ioFailed(EFBIG)
  }

  var result = Data()
  let chunkSize = 64 * 1024
  var buf = [UInt8](repeating: 0, count: chunkSize)
  while true {
    let n = Darwin.read(fd, &buf, chunkSize)
    if n < 0 {
      let err = errno
      if err == EINTR { continue }
      throw GbProtectedFileError.ioFailed(err)
    }
    if n == 0 {
      break
    }
    if maxBytes > 0 && result.count + n > maxBytes {
      throw GbProtectedFileError.ioFailed(EFBIG)
    }
    result.append(buf, count: n)
  }
  return result
}

internal final class GbFallbackVaultStore {
  private enum MapReadResult {
    case map([String: String])
    case missing
    case invalidCiphertext
    case securityRejected
  }

  private let lock = NSLock()
  private let directoryProvider: () -> URL

  internal init(directoryProvider: @escaping () -> URL) {
    self.directoryProvider = directoryProvider
  }

  internal func put(key: String, value: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let dir = ensureDirectoryLocked() else { return false }
    guard let symKey = loadOrCreateKeyLocked(in: dir) else { return false }
    let existing = readMapLocked(in: dir, using: symKey)
    var map: [String: String]
    switch existing {
    case .map(let loaded):
      map = loaded
    case .missing, .invalidCiphertext:
      map = [:]
    case .securityRejected:
      return false
    }
    map[key] = value
    return writeMapLocked(map, in: dir, using: symKey)
  }

  internal func get(key: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    guard let dir = ensureDirectoryLocked() else { return nil }
    guard let symKey = loadExistingKeyLocked(in: dir) else { return nil }
    guard case .map(let map) = readMapLocked(in: dir, using: symKey) else {
      return nil
    }
    return map[key]
  }

  internal func delete(key: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let dir = ensureDirectoryLocked() else { return false }
    guard let symKey = loadExistingKeyLocked(in: dir) else { return true }
    switch readMapLocked(in: dir, using: symKey) {
    case .map(var map):
      if map.removeValue(forKey: key) != nil {
        return writeMapLocked(map, in: dir, using: symKey)
      }
      return true
    case .missing:
      return true
    case .invalidCiphertext, .securityRejected:
      return false
    }
  }

  private func ensureDirectoryLocked() -> URL? {
    let dir = directoryProvider()
    do {
      try gbEnsureProtectedDirectory(dir)
      return dir
    } catch {
      return nil
    }
  }

  private func keyFileURL(in dir: URL) -> URL {
    return dir.appendingPathComponent(".vault_key.bin")
  }

  private func storeFileURL(in dir: URL) -> URL {
    return dir.appendingPathComponent(".vault_store.enc")
  }

  private func loadExistingKeyLocked(in dir: URL) -> SymmetricKey? {
    let keyURL = keyFileURL(in: dir)
    guard let data = try? gbReadProtectedFile(at: keyURL, maxBytes: 1024),
          data.count == 32 else {
      return nil
    }
    return SymmetricKey(data: data)
  }

  private func loadOrCreateKeyLocked(in dir: URL) -> SymmetricKey? {
    let keyURL = keyFileURL(in: dir)
    do {
      let data = try gbReadProtectedFile(at: keyURL, maxBytes: 1024)
      if data.count == 32 {
        return SymmetricKey(data: data)
      }
      // Corrupted key file length on a verified regular file: regenerate atomically
    } catch GbProtectedFileError.ioFailed(let err) where err == ENOENT {
      // First-time initialization
    } catch {
      // Fail closed on symlink, non-regular file, or I/O error
      return nil
    }

    let key = SymmetricKey(size: .bits256)
    let raw = key.withUnsafeBytes { Data($0) }
    do {
      try gbWriteProtectedFileAtomic(data: raw, to: keyURL)
      return key
    } catch {
      return nil
    }
  }

  private func readMapLocked(in dir: URL, using key: SymmetricKey) -> MapReadResult {
    let storeURL = storeFileURL(in: dir)
    let sealedData: Data
    do {
      sealedData = try gbReadProtectedFile(at: storeURL)
    } catch GbProtectedFileError.ioFailed(let err) where err == ENOENT {
      return .missing
    } catch {
      return .securityRejected
    }

    guard let box = try? AES.GCM.SealedBox(combined: sealedData),
          let clear = try? AES.GCM.open(box, using: key),
          let dict = try? JSONSerialization.jsonObject(with: clear) as? [String: String] else {
      return .invalidCiphertext
    }
    return .map(dict)
  }

  private func writeMapLocked(_ map: [String: String], in dir: URL, using key: SymmetricKey) -> Bool {
    guard let clear = try? JSONSerialization.data(withJSONObject: map),
          let box = try? AES.GCM.seal(clear, using: key),
          let combined = box.combined else {
      return false
    }
    do {
      try gbWriteProtectedFileAtomic(data: combined, to: storeFileURL(in: dir))
      return true
    } catch {
      return false
    }
  }
}

// MARK: - Atomic Keychain Upsert (R56-A2)

internal typealias GbKeychainUpdateHandler = (_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus
internal typealias GbKeychainAddHandler = (_ attributes: CFDictionary) -> OSStatus

internal func gbKeychainUpsertGenericPassword(
  service: String,
  account: String,
  data: Data,
  useDataProtectionKeychain: Bool = true,
  accessible: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
  updateItem: GbKeychainUpdateHandler = { SecItemUpdate($0, $1) },
  addItem: GbKeychainAddHandler = { SecItemAdd($0, nil) }
) -> OSStatus {
  var matchQuery: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: account,
  ]
  if useDataProtectionKeychain {
    matchQuery[kSecUseDataProtectionKeychain as String] = true
  }
  let attributesToUpdate: [String: Any] = [
    kSecValueData as String: data,
    kSecAttrAccessible as String: accessible,
  ]

  let updateStatus = updateItem(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
  if updateStatus == errSecSuccess {
    return errSecSuccess
  }
  guard updateStatus == errSecItemNotFound else {
    return updateStatus
  }

  var addQuery = matchQuery
  addQuery[kSecValueData as String] = data
  addQuery[kSecAttrAccessible as String] = accessible
  let addStatus = addItem(addQuery as CFDictionary)
  if addStatus == errSecDuplicateItem {
    return updateItem(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
  }
  return addStatus
}

internal func gbMacVaultPutWithFallback(
  service: String,
  key: String,
  value: String,
  data: Data,
  fallbackStore: GbFallbackVaultStore,
  updateItem: GbKeychainUpdateHandler = { SecItemUpdate($0, $1) },
  addItem: GbKeychainAddHandler = { SecItemAdd($0, nil) }
) -> Bool {
  let status = gbKeychainUpsertGenericPassword(
    service: service,
    account: key,
    data: data,
    useDataProtectionKeychain: true,
    updateItem: updateItem,
    addItem: addItem
  )
  if status == errSecSuccess {
    _ = fallbackStore.delete(key: key)
    return true
  }
  // Ad-hoc unsigned macOS builds lack keychain-access-groups entitlement for DataProtectionKeychain;
  // use locked AES-256-GCM atomic 0600 file in 0700 Application Support directory.
  return fallbackStore.put(key: key, value: value)
}

// MARK: - Remote Audio DNS Validation & Anti-Redirect SSRF Prefetch (R50-A5)

internal let gbMacAudioMaxRedirects = 3
internal let gbMacAudioMaxDownloadBytes = 32 * 1024 * 1024
internal let gbMacAudioRequestTimeoutSeconds: TimeInterval = 15.0
internal let gbMacAudioResourceTimeoutSeconds: TimeInterval = 30.0

internal enum GbMacAudioDnsValidationResult: Equatable {
  case allowed(resolvedAddresses: [String])
  case rejected(reason: String)
}

internal enum GbMacAudioDownloadResult: Equatable {
  case downloaded(fileURL: URL, finalURL: URL, bytes: Int)
  case rejected(reason: String)
  case cancelled
}

internal typealias GbMacAudioDnsResolver = (_ host: String) -> Result<[String], Error>

internal func gbDefaultMacAudioTempDirectory() -> URL {
  return FileManager.default.temporaryDirectory.appendingPathComponent("grassbag_audio_cache", isDirectory: true)
}

internal func gbIsAllowedPublicIpLiteral(_ rawIp: String) -> Bool {
  var ip = rawIp.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !ip.isEmpty else { return false }
  if ip.hasPrefix("[") && ip.hasSuffix("]") && ip.count >= 2 {
    ip = String(ip.dropFirst().dropLast())
  }
  if let pctIdx = ip.firstIndex(of: "%") {
    ip = String(ip[..<pctIdx])
  }
  guard !ip.isEmpty else { return false }

  var addr4 = in_addr()
  if ip.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
    let bytes = withUnsafeBytes(of: &addr4) { Array($0) }
    return !gbIsRestrictedIpv4Bytes(bytes)
  }

  var addr6 = in6_addr()
  if ip.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
    let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
    return !gbIsRestrictedIpv6Bytes(bytes)
  }

  return false
}

internal func gbResolveHostAddressesWithGetaddrinfo(_ rawHost: String) -> Result<[String], Error> {
  var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
  if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
    host = String(host.dropFirst().dropLast())
  }
  guard !host.isEmpty else {
    return .failure(NSError(domain: "GbMacAudioDns", code: Int(EAI_NONAME), userInfo: [NSLocalizedDescriptionKey: "Empty host"]))
  }

  var hints = addrinfo()
  hints.ai_family = AF_UNSPEC
  hints.ai_socktype = SOCK_STREAM
  var resultPtr: UnsafeMutablePointer<addrinfo>?
  let rc = host.withCString { cHost in
    getaddrinfo(cHost, nil, &hints, &resultPtr)
  }
  guard rc == 0, let first = resultPtr else {
    let msg = String(cString: gai_strerror(rc))
    return .failure(NSError(domain: "GbMacAudioDns", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg]))
  }
  defer { freeaddrinfo(first) }

  var addresses: [String] = []
  var seen = Set<String>()
  var cursor: UnsafeMutablePointer<addrinfo>? = first
  while let current = cursor {
    let ai = current.pointee
    if let sa = ai.ai_addr {
      if ai.ai_family == AF_INET {
        var sin = sockaddr_in()
        memcpy(&sin, sa, min(Int(ai.ai_addrlen), MemoryLayout<sockaddr_in>.size))
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
          let ip = String(cString: buf)
          if seen.insert(ip).inserted {
            addresses.append(ip)
          }
        }
      } else if ai.ai_family == AF_INET6 {
        var sin6 = sockaddr_in6()
        memcpy(&sin6, sa, min(Int(ai.ai_addrlen), MemoryLayout<sockaddr_in6>.size))
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
          let ip = String(cString: buf)
          if seen.insert(ip).inserted {
            addresses.append(ip)
          }
        }
      }
    }
    cursor = ai.ai_next
  }
  return .success(addresses)
}

internal func gbValidateMacAudioResolvedHost(
  _ rawHost: String,
  dnsResolver: GbMacAudioDnsResolver = gbResolveHostAddressesWithGetaddrinfo
) -> GbMacAudioDnsValidationResult {
  if gbIsRestrictedMacAudioHost(rawHost) {
    return .rejected(reason: "远程音频 URL 目标主机受限，禁止访问回环、内网或元数据地址")
  }
  let normalized = gbNormalizeMacAudioHostLiteral(rawHost)
  guard !normalized.isEmpty else {
    return .rejected(reason: "远程音频 URL 缺少有效主机名")
  }

  switch dnsResolver(normalized) {
  case .failure:
    return .rejected(reason: "远程音频 URL 主机 DNS 解析失败")
  case .success(let addresses):
    guard !addresses.isEmpty else {
      return .rejected(reason: "远程音频 URL 主机未解析到有效公网 IP 地址")
    }
    for ip in addresses {
      if !gbIsAllowedPublicIpLiteral(ip) {
        return .rejected(reason: "远程音频 URL 主机解析到受限回环、内网或元数据 IP 地址")
      }
    }
    return .allowed(resolvedAddresses: addresses)
  }
}

internal func gbSanitizeMacAudioTempExtension(url: URL, mimeType: String?) -> String {
  let allowedExtensions: Set<String> = [
    "mp3", "m4a", "aac", "wav", "caf", "aif", "aiff", "flac",
    "ogg", "opus", "mp4", "m4r", "3gp", "amr", "au", "ac3", "eac3", "alac",
  ]
  let urlExt = url.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  if !urlExt.isEmpty && allowedExtensions.contains(urlExt) {
    return urlExt
  }
  if let rawMime = mimeType?.split(separator: ";").first {
    let cleanMime = String(rawMime).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch cleanMime {
    case "audio/mpeg", "audio/mp3": return "mp3"
    case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
    case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
    case "audio/aac", "audio/aacp": return "aac"
    case "audio/flac", "audio/x-flac": return "flac"
    case "audio/ogg", "application/ogg": return "ogg"
    case "audio/opus": return "opus"
    case "audio/aiff", "audio/x-aiff": return "aiff"
    case "audio/x-caf": return "caf"
    default:
      if let ut = UTType(mimeType: cleanMime),
         let ext = ut.preferredFilenameExtension?.lowercased(),
         allowedExtensions.contains(ext) {
        return ext
      }
    }
  }
  return ""
}

internal func gbExtractHttpRedirectLocation(from response: HTTPURLResponse) -> String? {
  if #available(macOS 10.15, *) {
    if let val = response.value(forHTTPHeaderField: "Location") {
      return val
    }
  }
  for (key, value) in response.allHeaderFields {
    if let k = key as? String, k.caseInsensitiveCompare("Location") == .orderedSame {
      if let v = value as? String { return v }
      return String(describing: value)
    }
  }
  return nil
}

private enum GbSingleHopAudioDownloadOutcome {
  case downloaded(fileURL: URL, finalURL: URL, bytes: Int)
  case redirect(HTTPURLResponse)
  case rejected(reason: String)
  case cancelled
}

private final class GbSafeRemoteAudioDownloadDelegate: NSObject, URLSessionDataDelegate {
  private let requestURL: URL
  private let maxBytes: Int
  private let tempDirectory: URL
  private let enforceRemoteAddressPolicy: Bool
  private let isCancelled: () -> Bool

  private let lock = NSLock()
  private var completed = false
  private var onComplete: ((GbSingleHopAudioDownloadOutcome) -> Void)?
  private var httpResponse: HTTPURLResponse?
  private var capturedRedirectResponse: HTTPURLResponse?
  private var fileDescriptor: Int32 = -1
  private var tempFileURL: URL?
  private var bytesWritten: Int = 0
  private var failureReason: String?
  private var blockedRemoteAddress: String?

  init(
    requestURL: URL,
    maxBytes: Int,
    tempDirectory: URL,
    enforceRemoteAddressPolicy: Bool,
    isCancelled: @escaping () -> Bool,
    onComplete: @escaping (GbSingleHopAudioDownloadOutcome) -> Void
  ) {
    self.requestURL = requestURL
    self.maxBytes = maxBytes
    self.tempDirectory = tempDirectory
    self.enforceRemoteAddressPolicy = enforceRemoteAddressPolicy
    self.isCancelled = isCancelled
    self.onComplete = onComplete
  }

  private static func isRedirectStatus(_ statusCode: Int) -> Bool {
    return statusCode == 301 || statusCode == 302 || statusCode == 303 || statusCode == 307 || statusCode == 308
  }

  private func closeFdLocked() {
    if fileDescriptor >= 0 {
      _ = Darwin.close(fileDescriptor)
      fileDescriptor = -1
    }
  }

  private func unlinkTempFileLocked() {
    closeFdLocked()
    if let url = tempFileURL {
      _ = Darwin.unlink(url.path)
      tempFileURL = nil
    }
  }

  private func finish(_ outcome: GbSingleHopAudioDownloadOutcome) {
    lock.lock()
    if completed {
      lock.unlock()
      return
    }
    completed = true
    let callback = onComplete
    onComplete = nil
    lock.unlock()
    callback?(outcome)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    lock.lock()
    if capturedRedirectResponse == nil {
      capturedRedirectResponse = response
    }
    lock.unlock()
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    if isCancelled() {
      completionHandler(.cancel)
      return
    }
    guard let httpResp = response as? HTTPURLResponse else {
      lock.lock()
      failureReason = "远程音频响应格式无效"
      lock.unlock()
      completionHandler(.cancel)
      return
    }

    lock.lock()
    httpResponse = httpResp
    if Self.isRedirectStatus(httpResp.statusCode) {
      if capturedRedirectResponse == nil {
        capturedRedirectResponse = httpResp
      }
      lock.unlock()
      completionHandler(.cancel)
      return
    }
    guard (200...299).contains(httpResp.statusCode) else {
      failureReason = "远程音频请求失败（HTTP \(httpResp.statusCode)）"
      lock.unlock()
      completionHandler(.cancel)
      return
    }
    if httpResp.expectedContentLength > Int64(maxBytes) {
      let maxMiB = max(1, maxBytes / (1024 * 1024))
      failureReason = "远程音频体积超出上限（最大 \(maxMiB) MiB）"
      lock.unlock()
      completionHandler(.cancel)
      return
    }

    do {
      try gbEnsureProtectedDirectory(tempDirectory)
      let ext = gbSanitizeMacAudioTempExtension(url: httpResp.url ?? requestURL, mimeType: httpResp.mimeType)
      let fileName = ext.isEmpty ? "audio_\(UUID().uuidString)" : "audio_\(UUID().uuidString).\(ext)"
      let fileURL = tempDirectory.appendingPathComponent(fileName)
      let fd = Darwin.open(fileURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
      guard fd >= 0 else {
        failureReason = "无法创建受保护的音频临时文件"
        lock.unlock()
        completionHandler(.cancel)
        return
      }
      _ = Darwin.fchmod(fd, mode_t(0o600))
      fileDescriptor = fd
      tempFileURL = fileURL
      bytesWritten = 0
      lock.unlock()
      completionHandler(.allow)
    } catch {
      failureReason = "无法准备受保护的音频缓存目录"
      lock.unlock()
      completionHandler(.cancel)
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    if isCancelled() {
      lock.lock()
      unlinkTempFileLocked()
      lock.unlock()
      dataTask.cancel()
      return
    }

    lock.lock()
    guard fileDescriptor >= 0 else {
      lock.unlock()
      return
    }
    if bytesWritten + data.count > maxBytes {
      let maxMiB = max(1, maxBytes / (1024 * 1024))
      failureReason = "远程音频体积超出上限（最大 \(maxMiB) MiB）"
      unlinkTempFileLocked()
      lock.unlock()
      dataTask.cancel()
      return
    }
    let fd = fileDescriptor
    let writeOk: Bool = data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress, rawBuf.count > 0 else { return true }
      var offset = 0
      while offset < rawBuf.count {
        let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
        if written < 0 {
          if errno == EINTR { continue }
          return false
        }
        if written == 0 {
          return false
        }
        offset += written
      }
      return true
    }
    if !writeOk {
      failureReason = "写入音频临时文件失败"
      unlinkTempFileLocked()
      lock.unlock()
      dataTask.cancel()
      return
    }
    bytesWritten += data.count
    lock.unlock()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    guard enforceRemoteAddressPolicy else { return }
    if #available(macOS 10.15, *) {
      for tx in metrics.transactionMetrics {
        if let remoteAddr = tx.remoteAddress, !remoteAddr.isEmpty {
          if !gbIsAllowedPublicIpLiteral(remoteAddr) {
            lock.lock()
            if blockedRemoteAddress == nil {
              blockedRemoteAddress = remoteAddr
            }
            lock.unlock()
            return
          }
        }
      }
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    closeFdLocked()
    let cancelled = isCancelled()
    let blockedIp = blockedRemoteAddress
    let redirectResp = capturedRedirectResponse
    let failMsg = failureReason
    let finalURL = httpResponse?.url ?? requestURL
    let outFile = tempFileURL
    let outBytes = bytesWritten

    if cancelled {
      unlinkTempFileLocked()
      lock.unlock()
      finish(.cancelled)
      return
    }
    if blockedIp != nil {
      unlinkTempFileLocked()
      lock.unlock()
      finish(.rejected(reason: "远程音频实际连接目标解析到受限回环、内网或元数据 IP 地址"))
      return
    }
    if let redirectResp = redirectResp {
      unlinkTempFileLocked()
      lock.unlock()
      finish(.redirect(redirectResp))
      return
    }
    if let failMsg = failMsg {
      unlinkTempFileLocked()
      lock.unlock()
      finish(.rejected(reason: failMsg))
      return
    }
    if let error = error {
      unlinkTempFileLocked()
      lock.unlock()
      let nsErr = error as NSError
      if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
        finish(.cancelled)
      } else {
        finish(.rejected(reason: "远程音频下载失败: \(error.localizedDescription)"))
      }
      return
    }
    guard let fileURL = outFile, outBytes > 0 else {
      unlinkTempFileLocked()
      lock.unlock()
      finish(.rejected(reason: "远程音频内容为空"))
      return
    }
    // Ownership of temp file transfers to caller
    tempFileURL = nil
    lock.unlock()
    finish(.downloaded(fileURL: fileURL, finalURL: finalURL, bytes: outBytes))
  }
}

internal func gbDownloadSafeRemoteMacAudio(
  url: URL,
  maxRedirects: Int = gbMacAudioMaxRedirects,
  maxBytes: Int = gbMacAudioMaxDownloadBytes,
  requestTimeout: TimeInterval = gbMacAudioRequestTimeoutSeconds,
  resourceTimeout: TimeInterval = gbMacAudioResourceTimeoutSeconds,
  tempDirectory: URL = gbDefaultMacAudioTempDirectory(),
  protocolClasses: [AnyClass]? = nil,
  dnsResolver: @escaping GbMacAudioDnsResolver = gbResolveHostAddressesWithGetaddrinfo,
  urlValidator: @escaping (String) -> GbMacAudioSourceValidationResult = { gbValidateMacAudioSource($0, allowedLocalRoots: []) },
  validateInitialHop: Bool = true,
  enforceConnectedRemoteAddressPolicy: Bool = true,
  workQueue: DispatchQueue = DispatchQueue.global(qos: .userInitiated),
  isCancelled: @escaping () -> Bool = { false },
  onActiveTask: ((URLSessionTask?) -> Void)? = nil,
  completion: @escaping (GbMacAudioDownloadResult) -> Void
) {
  let safeMaxRedirects = max(0, maxRedirects)
  let safeMaxBytes = max(1, maxBytes)

  func performHop(currentURL: URL, hop: Int) {
    workQueue.async {
      if isCancelled() {
        onActiveTask?(nil)
        completion(.cancelled)
        return
      }

      let validatedURL: URL
      if hop > 0 || validateInitialHop {
        switch urlValidator(currentURL.absoluteString) {
        case .allowed(let valid):
          guard let scheme = valid.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            onActiveTask?(nil)
            completion(.rejected(reason: "远程音频仅支持 http/https 协议"))
            return
          }
          guard let host = valid.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            onActiveTask?(nil)
            completion(.rejected(reason: "远程音频 URL 缺少有效主机名"))
            return
          }
          switch gbValidateMacAudioResolvedHost(host, dnsResolver: dnsResolver) {
          case .allowed:
            validatedURL = valid
          case .rejected(let reason):
            onActiveTask?(nil)
            completion(.rejected(reason: reason))
            return
          }
        case .rejected(let reason):
          onActiveTask?(nil)
          completion(.rejected(reason: reason))
          return
        }
      } else {
        validatedURL = currentURL
      }

      if isCancelled() {
        onActiveTask?(nil)
        completion(.cancelled)
        return
      }

      var sessionRef: URLSession?
      let delegate = GbSafeRemoteAudioDownloadDelegate(
        requestURL: validatedURL,
        maxBytes: safeMaxBytes,
        tempDirectory: tempDirectory,
        enforceRemoteAddressPolicy: enforceConnectedRemoteAddressPolicy,
        isCancelled: isCancelled
      ) { outcome in
        sessionRef?.finishTasksAndInvalidate()
        sessionRef = nil
        onActiveTask?(nil)

        switch outcome {
        case .downloaded(let fileURL, let finalURL, let bytes):
          if isCancelled() {
            _ = Darwin.unlink(fileURL.path)
            completion(.cancelled)
          } else {
            completion(.downloaded(fileURL: fileURL, finalURL: finalURL, bytes: bytes))
          }
        case .redirect(let redirectResp):
          if isCancelled() {
            completion(.cancelled)
            return
          }
          guard hop < safeMaxRedirects else {
            completion(.rejected(reason: "远程音频重定向次数超过上限（最多 \(safeMaxRedirects) 跳）"))
            return
          }
          guard let rawLocation = gbExtractHttpRedirectLocation(from: redirectResp) else {
            completion(.rejected(reason: "远程音频重定向缺少有效的 Location 目标地址"))
            return
          }
          for scalar in rawLocation.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.controlCharacters.contains(scalar) {
              completion(.rejected(reason: "远程音频重定向 Location 包含非法控制字符"))
              return
            }
          }
          let trimmedLocation = rawLocation.trimmingCharacters(in: CharacterSet(charactersIn: " "))
          guard !trimmedLocation.isEmpty,
                trimmedLocation.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                !trimmedLocation.contains("\\"),
                let nextURL = URL(string: trimmedLocation, relativeTo: validatedURL)?.absoluteURL else {
            completion(.rejected(reason: "远程音频重定向 Location 地址无效"))
            return
          }
          performHop(currentURL: nextURL, hop: hop + 1)
        case .rejected(let reason):
          completion(.rejected(reason: reason))
        case .cancelled:
          completion(.cancelled)
        }
      }

      let session = gbMakeDirectNoRedirectURLSession(
        timeoutIntervalForRequest: requestTimeout,
        timeoutIntervalForResource: resourceTimeout,
        httpMaximumConnectionsPerHost: 2,
        protocolClasses: protocolClasses,
        delegate: delegate
      )
      sessionRef = session

      var req = URLRequest(url: validatedURL)
      req.httpMethod = "GET"
      req.cachePolicy = .reloadIgnoringLocalCacheData
      req.httpShouldHandleCookies = false
      let task = session.dataTask(with: req)

      if isCancelled() {
        onActiveTask?(nil)
        session.invalidateAndCancel()
        sessionRef = nil
        completion(.cancelled)
        return
      }
      onActiveTask?(task)
      task.resume()
      if isCancelled() {
        task.cancel()
      }
    }
  }

  performHop(currentURL: url, hop: 0)
}

internal func gbRunAudioEngineStartWithTapCleanup(
  installTap: () -> Void,
  startEngine: () throws -> Void,
  removeTap: () -> Void,
  cleanup: () -> Void
) throws {
  installTap()
  do {
    try startEngine()
  } catch {
    removeTap()
    cleanup()
    throw error
  }
}

internal func gbValidateExternalOpenUrl(_ raw: String?) -> GbOpenUrlValidationResult {
  guard let raw = raw else {
    return .rejected(reason: "Blocked empty URL")
  }
  for scalar in raw.unicodeScalars {
    if scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.controlCharacters.contains(scalar) {
      return .rejected(reason: "Blocked URL containing illegal control characters")
    }
  }
  let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " "))
  guard !trimmed.isEmpty else {
    return .rejected(reason: "Blocked empty URL")
  }
  guard let url = URL(string: trimmed),
        let scheme = url.scheme?.lowercased(),
        !scheme.isEmpty else {
    return .rejected(reason: "Blocked URL with missing or invalid scheme")
  }
  let allowedSchemes: Set<String> = ["http", "https", "mailto", "tel", "sms"]
  guard allowedSchemes.contains(scheme) else {
    return .rejected(reason: "Blocked disallowed URL scheme: \(scheme)")
  }
  if scheme == "http" || scheme == "https" {
    guard let comps = URLComponents(string: trimmed),
          let compHost = comps.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !compHost.isEmpty,
          let urlHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !urlHost.isEmpty,
          !compHost.contains("/"),
          !compHost.contains("\\") else {
      return .rejected(reason: "Blocked \(scheme) URL with empty or invalid host")
    }
  }
  return .allowed(url)
}

internal func gbCookieMatches(
  domain: String,
  path: String,
  isSecure: Bool,
  expiresDate: Date?,
  requestHost: String,
  requestPath: String,
  requestScheme: String,
  now: Date = Date()
) -> Bool {
  if let expires = expiresDate, expires <= now {
    return false
  }
  if isSecure && requestScheme.lowercased() != "https" {
    return false
  }
  let host = requestHost.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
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

internal struct GbWebViewCookiePair: Equatable {
  let name: String
  let value: String
}

internal struct GbValidatedWebViewCookieRequest: Equatable {
  let url: URL
  let host: String
  let isSecure: Bool
  let pairs: [GbWebViewCookiePair]
}

private let gbWebViewCookieAttributeKeys: Set<String> = [
  "path",
  "domain",
  "expires",
  "max-age",
  "samesite",
  "priority",
  "httponly",
  "secure",
  "partitioned",
]

internal func gbValidateWebViewCookieUrl(_ rawUrl: String?) -> URL? {
  guard let rawUrl = rawUrl else { return nil }
  for scalar in rawUrl.unicodeScalars {
    if scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.controlCharacters.contains(scalar) {
      return nil
    }
  }
  let trimmed = rawUrl.trimmingCharacters(in: CharacterSet(charactersIn: " "))
  guard !trimmed.isEmpty,
        !trimmed.contains("\\"),
        !trimmed.contains(where: { $0.isWhitespace }),
        let url = URL(string: trimmed),
        let scheme = url.scheme?.lowercased(),
        scheme == "http" || scheme == "https",
        let comps = URLComponents(string: trimmed),
        let compHost = comps.host?.trimmingCharacters(in: .whitespacesAndNewlines),
        !compHost.isEmpty,
        let urlHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
        !urlHost.isEmpty,
        compHost.lowercased() == urlHost.lowercased(),
        !compHost.contains("/"),
        !compHost.contains("\\") else {
    return nil
  }
  return url
}

internal func gbParseWebViewCookieHeader(_ rawHeader: String?) -> [GbWebViewCookiePair] {
  guard let rawHeader = rawHeader else { return [] }
  for scalar in rawHeader.unicodeScalars {
    if scalar.value != 0x09 &&
       (scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.controlCharacters.contains(scalar)) {
      return []
    }
  }
  guard !rawHeader.trimmingCharacters(in: .whitespaces).isEmpty else {
    return []
  }
  var pairs: [GbWebViewCookiePair] = []
  for rawPart in rawHeader.split(separator: ";", omittingEmptySubsequences: false) {
    let part = rawPart.trimmingCharacters(in: .whitespaces)
    guard let eq = part.firstIndex(of: "=") else { continue }
    let name = String(part[..<eq]).trimmingCharacters(in: .whitespaces)
    guard !name.isEmpty else { continue }
    if gbWebViewCookieAttributeKeys.contains(name.lowercased()) {
      continue
    }
    let val = String(part[part.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
    pairs.append(GbWebViewCookiePair(name: name, value: val))
  }
  return pairs
}

internal func gbValidateWebViewCookieSetRequest(
  url rawUrl: String?,
  cookieHeader rawHeader: String?
) -> GbValidatedWebViewCookieRequest? {
  guard let url = gbValidateWebViewCookieUrl(rawUrl),
        let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
        !host.isEmpty else {
    return nil
  }
  let pairs = gbParseWebViewCookieHeader(rawHeader)
  guard !pairs.isEmpty else {
    return nil
  }
  let isSecure = url.scheme?.lowercased() == "https"
  return GbValidatedWebViewCookieRequest(url: url, host: host, isSecure: isSecure, pairs: pairs)
}

// MARK: - Incoming URL Confused-Deputy & Domain Bypass Hardening (R52-A1)

internal let gbMacIncomingScriptAllowedExtensions: Set<String> = [
  "scripting", "zip", "tsx", "ts", "jsx", "js",
]
internal let gbMacIncomingScriptMaxFileBytes: Int = 24 * 1024 * 1024
internal let gbJsonStoreMaxBytes: Int = 16 * 1024 * 1024

private func gbContainsControlCharacters(_ value: String) -> Bool {
  for scalar in value.unicodeScalars {
    if scalar.value == 0 || scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.controlCharacters.contains(scalar) {
      return true
    }
  }
  return false
}

private func gbHexDigitValue(_ byte: UInt8) -> UInt8? {
  if byte >= 0x30 && byte <= 0x39 { return byte - 0x30 }
  if byte >= 0x41 && byte <= 0x46 { return byte - 0x41 + 10 }
  if byte >= 0x61 && byte <= 0x66 { return byte - 0x61 + 10 }
  return nil
}

private func gbContainsPercentEncodedControlCharacters(_ value: String) -> Bool {
  let bytes = Array(value.utf8)
  var i = 0
  while i + 2 < bytes.count {
    if bytes[i] == 0x25, // '%'
       let hi = gbHexDigitValue(bytes[i + 1]),
       let lo = gbHexDigitValue(bytes[i + 2]) {
      let decoded = (hi << 4) | lo
      if decoded < 0x20 || decoded == 0x7F {
        return true
      }
      i += 3
      continue
    }
    i += 1
  }
  return false
}

private func gbNormalizedUrlPathSegments(_ path: String) -> [String] {
  var stack: [String] = []
  for part in path.split(separator: "/", omittingEmptySubsequences: true) {
    let segment = String(part)
    if segment == "." {
      continue
    }
    if segment == ".." {
      if !stack.isEmpty {
        stack.removeLast()
      }
      continue
    }
    stack.append(segment)
  }
  return stack
}

internal func gbIsTrustedMacScriptingImportDeepLink(_ url: URL) -> Bool {
  let raw = url.absoluteString
  guard !raw.isEmpty,
        !gbContainsControlCharacters(raw),
        !gbContainsPercentEncodedControlCharacters(raw),
        !gbContainsControlCharacters(url.path) else {
    return false
  }
  if raw.contains("\\")
      || raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
    return false
  }
  guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
    return false
  }

  if scheme == "scripting" {
    guard raw.lowercased().hasPrefix("scripting://"),
          raw.count > "scripting://".count,
          !gbHasAuthorityUserInfo(raw),
          url.user == nil,
          url.password == nil else {
      return false
    }
    if let comps = URLComponents(string: raw), comps.user != nil || comps.password != nil {
      return false
    }
    let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    let pathSegments = gbNormalizedUrlPathSegments(url.standardized.path)
    guard !host.isEmpty || !pathSegments.isEmpty else {
      return false
    }
    if !host.isEmpty {
      let validHost = host.unicodeScalars.allSatisfy { s in
        let v = s.value
        return (v >= 0x61 && v <= 0x7A)
          || (v >= 0x30 && v <= 0x39)
          || v == 0x5F
          || v == 0x2D
          || v == 0x2E
      }
      guard validHost, !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else {
        return false
      }
    }
    return true
  }

  guard scheme == "http" || scheme == "https" else {
    return false
  }
  guard raw.range(of: "://") != nil,
        !gbHasAuthorityUserInfo(raw),
        url.user == nil,
        url.password == nil,
        let comps = URLComponents(string: raw),
        comps.user == nil,
        comps.password == nil else {
    return false
  }
  guard let compHost = comps.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        !compHost.isEmpty,
        let urlHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
        !urlHost.isEmpty,
        let rawHost = gbExtractRawAuthorityHost(raw)?.lowercased(),
        !rawHost.isEmpty,
        rawHost == compHost,
        compHost == urlHost else {
    return false
  }
  guard !compHost.hasPrefix("."),
        !compHost.hasSuffix("."),
        !compHost.contains("..") else {
    return false
  }
  let validDnsHost = compHost.unicodeScalars.allSatisfy { s in
    let v = s.value
    return (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x2D || v == 0x2E
  }
  guard validDnsHost else {
    return false
  }
  let trustedHost = (compHost == "scripting.fun")
    || (compHost.hasSuffix(".scripting.fun") && compHost.count > ".scripting.fun".count)
  guard trustedHost else {
    return false
  }
  let compSegments = gbNormalizedUrlPathSegments(comps.path)
  let stdSegments = gbNormalizedUrlPathSegments(url.standardized.path)
  return compSegments.contains("import_scripts") && stdSegments.contains("import_scripts")
}

internal func gbDefaultMacIncomingImportPrivateRoots() -> [URL] {
  let fm = FileManager.default
  var roots: [URL] = []
  let appSupportDirs = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)
  roots.append(contentsOf: appSupportDirs)
  for base in appSupportDirs {
    let appDir = base.appendingPathComponent("dev.grassbag.grassbag", isDirectory: true)
    roots.append(appDir)
    roots.append(appDir.appendingPathComponent("json_store", isDirectory: true))
  }
  roots.append(contentsOf: fm.urls(for: .cachesDirectory, in: .userDomainMask))
  roots.append(fm.temporaryDirectory)
  let home = fm.homeDirectoryForCurrentUser
  roots.append(home.appendingPathComponent(".dsh", isDirectory: true))
  roots.append(home.appendingPathComponent("Library/Containers/dev.grassbag.grassbag", isDirectory: true))
  if let bundleId = Bundle.main.bundleIdentifier,
     !bundleId.isEmpty,
     bundleId != "dev.grassbag.grassbag" {
    roots.append(home.appendingPathComponent("Library/Containers/\(bundleId)", isDirectory: true))
  }
  roots.append(Bundle.main.bundleURL)
  if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil {
    roots.append(URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
  }
  return roots
}

private func gbRealPathString(_ path: String) -> String? {
  guard !path.isEmpty else { return nil }
  guard let resolvedPtr = path.withCString({ Darwin.realpath($0, nil) }) else {
    return nil
  }
  defer { Darwin.free(resolvedPtr) }
  let resolved = String(cString: resolvedPtr)
  return resolved.isEmpty ? nil : gbStripTrailingSlashes(resolved)
}

private func gbResolveCanonicalFileURL(_ url: URL) -> URL? {
  guard url.isFileURL else { return nil }
  let stdPath = gbStripTrailingSlashes(url.standardizedFileURL.path)
  guard !stdPath.isEmpty, stdPath != "/" else { return nil }
  guard let real = gbRealPathString(stdPath), !real.isEmpty, real != "/" else {
    return nil
  }
  return URL(fileURLWithPath: real).standardizedFileURL
}

private func gbIsCanonicalPathInsidePrivateRoot(_ canonicalFilePath: String, rootURL: URL) -> Bool {
  let stdRoot = rootURL.standardizedFileURL
  var candidateRoots: [String] = []
  let resolvedRoot = gbStripTrailingSlashes(stdRoot.resolvingSymlinksInPath().path)
  if !resolvedRoot.isEmpty {
    candidateRoots.append(resolvedRoot)
  }
  if let realRoot = gbRealPathString(stdRoot.path), !candidateRoots.contains(realRoot) {
    candidateRoots.append(realRoot)
  }
  let fileLower = canonicalFilePath.lowercased()
  for root in candidateRoots {
    if root == "/" { continue }
    let rootPrefix = root.hasSuffix("/") ? root : (root + "/")
    if canonicalFilePath == root || canonicalFilePath.hasPrefix(rootPrefix) {
      return true
    }
    let rootLower = root.lowercased()
    let rootPrefixLower = rootPrefix.lowercased()
    if fileLower == rootLower || fileLower.hasPrefix(rootPrefixLower) {
      return true
    }
  }
  return false
}

internal func gbIsSafeMacIncomingImportFileURL(
  _ url: URL,
  privateRoots: [URL] = gbDefaultMacIncomingImportPrivateRoots(),
  maxBytes: Int = gbMacIncomingScriptMaxFileBytes
) -> Bool {
  guard url.isFileURL, maxBytes > 0 else { return false }
  let raw = url.absoluteString
  guard !raw.isEmpty,
        !gbContainsControlCharacters(raw),
        !gbContainsPercentEncodedControlCharacters(raw) else {
    return false
  }
  if url.user != nil || url.password != nil { return false }
  if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" { return false }

  let incomingExt = url.pathExtension.lowercased()
  guard gbMacIncomingScriptAllowedExtensions.contains(incomingExt) else {
    return false
  }

  let standardizedPath = gbStripTrailingSlashes(url.standardizedFileURL.path)
  guard !standardizedPath.isEmpty,
        standardizedPath != "/",
        !gbContainsControlCharacters(standardizedPath) else {
    return false
  }

  guard let canonicalPath = gbRealPathString(standardizedPath),
        !canonicalPath.isEmpty,
        canonicalPath != "/",
        !gbContainsControlCharacters(canonicalPath) else {
    return false
  }

  let canonicalURL = URL(fileURLWithPath: canonicalPath).standardizedFileURL
  let resolvedExt = canonicalURL.pathExtension.lowercased()
  guard gbMacIncomingScriptAllowedExtensions.contains(resolvedExt) else {
    return false
  }

  var resolvedSt = stat()
  guard Darwin.lstat(canonicalPath, &resolvedSt) == 0,
        (resolvedSt.st_mode & S_IFMT) == S_IFREG,
        resolvedSt.st_size >= 0,
        Int64(resolvedSt.st_size) <= Int64(maxBytes) else {
    return false
  }

  guard let values = try? canonicalURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]),
        values.isRegularFile == true,
        values.isDirectory != true else {
    return false
  }

  let foundationResolvedPath = gbStripTrailingSlashes(url.resolvingSymlinksInPath().standardizedFileURL.path)
  for root in privateRoots {
    if gbIsCanonicalPathInsidePrivateRoot(canonicalPath, rootURL: root) {
      return false
    }
    if !foundationResolvedPath.isEmpty,
       gbIsCanonicalPathInsidePrivateRoot(foundationResolvedPath, rootURL: root) {
      return false
    }
  }

  return true
}

internal func gbIsAllowedMacPairingDeepLink(_ url: URL) -> Bool {
  let raw = url.absoluteString
  guard !raw.isEmpty,
        !gbContainsControlCharacters(raw),
        !gbContainsPercentEncodedControlCharacters(raw),
        !gbContainsControlCharacters(url.path) else {
    return false
  }
  guard let scheme = url.scheme?.lowercased(),
        scheme == "grassbag",
        raw.lowercased().hasPrefix("grassbag://"),
        raw.count > "grassbag://".count else {
    return false
  }
  return true
}

internal func gbSanitizeStoreKey(_ raw: String) -> String {
  var safe = raw.replacingOccurrences(of: "[^A-Za-z0-9_.-]", with: "_", options: .regularExpression)
  while safe.contains("..") {
    safe = safe.replacingOccurrences(of: "..", with: "_")
  }
  while safe.hasPrefix(".") {
    safe.removeFirst()
  }
  return safe.isEmpty ? "default" : safe
}

internal func gbResolveJsonStoreURL(name: String, baseDirectory: URL) -> URL {
  let dir = baseDirectory.standardizedFileURL.resolvingSymlinksInPath()
  let safe = gbSanitizeStoreKey(name)
  let candidate = dir.appendingPathComponent("\(safe).json").standardizedFileURL
  let dirPrefix = dir.path.hasSuffix("/") ? dir.path : (dir.path + "/")
  if candidate.path != dir.path
      && candidate.path.hasPrefix(dirPrefix)
      && candidate.deletingLastPathComponent().path == dir.path {
    return candidate
  }
  return dir.appendingPathComponent("default.json")
}

internal func gbProtectedJsonStoreFileURL(name: String, storeDirectory: URL) -> URL? {
  let dir = storeDirectory.standardizedFileURL
  do {
    try gbEnsureProtectedDirectory(dir)
  } catch {
    return nil
  }
  let resolvedDir = dir.resolvingSymlinksInPath()
  let candidate = gbResolveJsonStoreURL(name: name, baseDirectory: resolvedDir)
  let dirPrefix = resolvedDir.path.hasSuffix("/") ? resolvedDir.path : (resolvedDir.path + "/")
  guard candidate.path != resolvedDir.path,
        candidate.path.hasPrefix(dirPrefix),
        candidate.deletingLastPathComponent().path == resolvedDir.path else {
    return nil
  }
  return candidate
}

internal func gbReadProtectedJsonStore(
  name: String,
  storeDirectory: URL,
  maxBytes: Int = gbJsonStoreMaxBytes
) -> String? {
  guard let url = gbProtectedJsonStoreFileURL(name: name, storeDirectory: storeDirectory) else {
    return nil
  }
  guard let data = try? gbReadProtectedFile(at: url, maxBytes: maxBytes) else {
    return nil
  }
  return String(data: data, encoding: .utf8)
}

internal func gbWriteProtectedJsonStore(
  name: String,
  data: String,
  storeDirectory: URL
) -> Bool {
  guard let url = gbProtectedJsonStoreFileURL(name: name, storeDirectory: storeDirectory),
        let raw = data.data(using: .utf8) else {
    return false
  }
  do {
    try gbWriteProtectedFileAtomic(data: raw, to: url)
    return true
  } catch {
    return false
  }
}

@discardableResult
internal func gbDeleteProtectedJsonStore(name: String, storeDirectory: URL) -> Bool {
  guard let url = gbProtectedJsonStoreFileURL(name: name, storeDirectory: storeDirectory) else {
    return false
  }
  var st = stat()
  guard Darwin.lstat(url.path, &st) == 0 else {
    return false
  }
  guard (st.st_mode & S_IFMT) == S_IFREG else {
    return false
  }
  return Darwin.unlink(url.path) == 0
}

// MARK: - PDF MediaBox Sanitization, Payload Bounds & Safe Temp Cleanup (R53-A5)

internal let gbMacPdfFallbackPageBox = CGRect(x: 0, y: 0, width: 612, height: 792)
internal let gbMacPdfMinBoxPoints: CGFloat = 1.0
internal let gbMacPdfMaxBoxPoints: CGFloat = 100_000
internal let gbMacBridgeMaxPdfBytes: Int = 50 * 1024 * 1024
internal let gbMacPdfMaxReportedPages: Int = 200
internal let gbMacBridgeMaxShareFileBytes: Int = 50 * 1024 * 1024
internal let gbMacBridgeMaxSaveImageBytes: Int = 50 * 1024 * 1024
internal let gbMacBridgeMaxQrDecodeBytes: Int = 20 * 1024 * 1024

internal func gbSanitizeMacPdfPageBox(_ rect: CGRect) -> CGRect {
  guard !rect.isNull,
        !rect.isInfinite,
        !rect.isEmpty,
        rect.origin.x.isFinite,
        rect.origin.y.isFinite,
        abs(rect.origin.x) <= gbMacPdfMaxBoxPoints,
        abs(rect.origin.y) <= gbMacPdfMaxBoxPoints,
        rect.size.width.isFinite,
        rect.size.height.isFinite,
        rect.size.width > 0,
        rect.size.height > 0,
        rect.size.width <= gbMacPdfMaxBoxPoints,
        rect.size.height <= gbMacPdfMaxBoxPoints else {
    return gbMacPdfFallbackPageBox
  }
  let standardized = rect.standardized
  guard !standardized.isNull,
        !standardized.isInfinite,
        !standardized.isEmpty,
        standardized.origin.x.isFinite,
        standardized.origin.y.isFinite,
        abs(standardized.origin.x) <= gbMacPdfMaxBoxPoints,
        abs(standardized.origin.y) <= gbMacPdfMaxBoxPoints,
        standardized.minX.isFinite,
        standardized.minY.isFinite,
        standardized.maxX.isFinite,
        standardized.maxY.isFinite,
        standardized.size.width.isFinite,
        standardized.size.height.isFinite,
        standardized.size.width > 0,
        standardized.size.height > 0,
        standardized.size.width <= gbMacPdfMaxBoxPoints,
        standardized.size.height <= gbMacPdfMaxBoxPoints else {
    return gbMacPdfFallbackPageBox
  }
  let safeWidth = max(gbMacPdfMinBoxPoints, standardized.size.width)
  let safeHeight = max(gbMacPdfMinBoxPoints, standardized.size.height)
  return CGRect(
    x: standardized.origin.x,
    y: standardized.origin.y,
    width: safeWidth,
    height: safeHeight
  )
}

internal func gbSafeMacPdfPageDimensions(_ rect: CGRect) -> (width: Int, height: Int) {
  let box = gbSanitizeMacPdfPageBox(rect)
  let maxDim = Int(gbMacPdfMaxBoxPoints)
  let width = max(1, min(maxDim, Int(box.width.rounded())))
  let height = max(1, min(maxDim, Int(box.height.rounded())))
  return (width: width, height: height)
}

internal func gbIsAllowedMacBridgePayloadSize(
  _ byteCount: Int,
  maxBytes: Int,
  allowEmpty: Bool = false
) -> Bool {
  guard maxBytes > 0 else { return false }
  if allowEmpty {
    return byteCount >= 0 && byteCount <= maxBytes
  }
  return byteCount > 0 && byteCount <= maxBytes
}

internal func gbDefaultMacEphemeralBaseDirectory() -> URL {
  return FileManager.default.temporaryDirectory.appendingPathComponent("grassbag_ephemeral", isDirectory: true)
}

@discardableResult
internal func gbCleanupMacTempDirectorySafely(
  directoryURL: URL,
  removeDirectoryItself: Bool,
  activeFileURL: URL? = nil,
  maxDepth: Int = 8
) -> Int {
  guard directoryURL.isFileURL else { return 0 }
  let dirPath = gbStripTrailingSlashes(directoryURL.path)
  guard !dirPath.isEmpty else { return 0 }

  var st = stat()
  guard Darwin.lstat(dirPath, &st) == 0 else {
    return 0
  }
  let modeType = st.st_mode & S_IFMT
  if modeType == S_IFLNK {
    // Never follow a symlinked temp/cache directory; only remove the symlink itself.
    _ = Darwin.unlink(dirPath)
    return 0
  }
  guard modeType == S_IFDIR else {
    if removeDirectoryItself {
      _ = Darwin.unlink(dirPath)
    }
    return 0
  }

  let activeStdPath = activeFileURL?.standardizedFileURL.path
  let activeResolvedParentChildPath = activeFileURL.map { url -> String in
    url.deletingLastPathComponent()
      .standardizedFileURL
      .resolvingSymlinksInPath()
      .appendingPathComponent(url.lastPathComponent)
      .standardizedFileURL
      .path
  }

  let dirFd = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
  guard dirFd >= 0 else {
    return 0
  }
  let removed = gbCleanupMacTempDirectoryFdRecursive(
    dirFd: dirFd,
    directoryURL: directoryURL,
    activeStandardizedPath: activeStdPath,
    activeResolvedParentChildPath: activeResolvedParentChildPath,
    depth: 0,
    maxDepth: max(0, maxDepth)
  )

  if removeDirectoryItself {
    // rmdir never follows symlinks and only removes an empty real directory.
    _ = Darwin.rmdir(dirPath)
  }
  return removed
}

private func gbCleanupMacTempDirectoryFdRecursive(
  dirFd: Int32,
  directoryURL: URL,
  activeStandardizedPath: String?,
  activeResolvedParentChildPath: String?,
  depth: Int,
  maxDepth: Int
) -> Int {
  guard let dirPtr = Darwin.fdopendir(dirFd) else {
    Darwin.close(dirFd)
    return 0
  }
  defer { Darwin.closedir(dirPtr) }

  guard depth <= maxDepth else { return 0 }
  let rawDirFd = Darwin.dirfd(dirPtr)
  guard rawDirFd >= 0 else { return 0 }

  let resolvedDirURL = directoryURL.standardizedFileURL.resolvingSymlinksInPath()
  var entryNames: [String] = []
  while let entryPtr = Darwin.readdir(dirPtr) {
    let nameLen = Int(entryPtr.pointee.d_namlen)
    let name: String = withUnsafePointer(to: &entryPtr.pointee.d_name) { tuplePtr in
      tuplePtr.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) { cStr in
        String(cString: cStr)
      }
    }
    if name.isEmpty || name == "." || name == ".." {
      continue
    }
    entryNames.append(name)
  }

  var removedCount = 0
  for name in entryNames {
    let itemURL = directoryURL.appendingPathComponent(name)
    let itemStdPath = itemURL.standardizedFileURL.path
    let itemResolvedParentChildPath = resolvedDirURL
      .appendingPathComponent(name)
      .standardizedFileURL
      .path

    if (activeStandardizedPath != nil && itemStdPath == activeStandardizedPath)
      || (activeResolvedParentChildPath != nil && itemResolvedParentChildPath == activeResolvedParentChildPath)
    {
      continue
    }

    var childSt = stat()
    let statResult = name.withCString { cName in
      Darwin.fstatat(rawDirFd, cName, &childSt, AT_SYMLINK_NOFOLLOW)
    }
    guard statResult == 0 else { continue }

    let childType = childSt.st_mode & S_IFMT
    if childType == S_IFDIR {
      let childFd = name.withCString { cName in
        Darwin.openat(rawDirFd, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
      }
      if childFd >= 0 {
        removedCount += gbCleanupMacTempDirectoryFdRecursive(
          dirFd: childFd,
          directoryURL: itemURL,
          activeStandardizedPath: activeStandardizedPath,
          activeResolvedParentChildPath: activeResolvedParentChildPath,
          depth: depth + 1,
          maxDepth: maxDepth
        )
      }
      let rmdirOk = name.withCString { cName in
        Darwin.unlinkat(rawDirFd, cName, AT_REMOVEDIR) == 0
      }
      if rmdirOk {
        removedCount += 1
      }
    } else {
      // Regular files, symlinks (including directory/dangling symlinks), FIFOs, etc.:
      // unlink directly relative to rawDirFd without following symlinks.
      let unlinkOk = name.withCString { cName in
        Darwin.unlinkat(rawDirFd, cName, 0) == 0
      }
      if unlinkOk {
        removedCount += 1
      }
    }
  }
  return removedCount
}

internal func gbSafeChildProcessGroupToSignal(childPid: pid_t, childPgid: pid_t, parentPgid: pid_t) -> pid_t? {
  guard childPid > 0, childPgid > 0, parentPgid > 0 else { return nil }
  guard childPgid != parentPgid else { return nil }
  return childPgid
}

internal struct GbUtf8StreamDecoder {
  private(set) var utf8Remainder: [UInt8] = []

  mutating func decode(_ data: Data) -> String {
    if data.isEmpty { return "" }
    return decode(Array(data))
  }

  mutating func decode(_ bytes: [UInt8]) -> String {
    if bytes.isEmpty { return "" }
    var combined: [UInt8]
    if utf8Remainder.isEmpty {
      combined = bytes
    } else {
      combined = utf8Remainder
      combined.append(contentsOf: bytes)
      utf8Remainder.removeAll(keepingCapacity: true)
    }

    let trailing = Self.incompleteTrailingByteCount(combined)
    let splitIndex = combined.count - trailing
    if trailing > 0 {
      utf8Remainder = Array(combined[splitIndex...])
    }
    guard splitIndex > 0 else { return "" }
    return String(decoding: combined[0..<splitIndex], as: UTF8.self)
  }

  mutating func flush() -> String {
    guard !utf8Remainder.isEmpty else { return "" }
    let text = String(decoding: utf8Remainder, as: UTF8.self)
    utf8Remainder.removeAll(keepingCapacity: false)
    return text
  }

  /// Returns 0...3: number of bytes at the end of `bytes` that form a valid,
  /// incomplete UTF-8 multi-byte prefix according to RFC 3629.
  static func incompleteTrailingByteCount(_ bytes: [UInt8]) -> Int {
    let n = bytes.count
    guard n > 0 else { return 0 }

    let bLast = bytes[n - 1]
    if bLast < 0x80 { return 0 }

    if (bLast >= 0xC2 && bLast <= 0xDF)
      || (bLast >= 0xE0 && bLast <= 0xEF)
      || (bLast >= 0xF0 && bLast <= 0xF4) {
      return 1
    }

    guard bLast >= 0x80 && bLast <= 0xBF else { return 0 }

    if n >= 2 {
      let bPrev = bytes[n - 2]
      if bPrev >= 0xE0 && bPrev <= 0xEF {
        if (bPrev == 0xE0 && bLast < 0xA0) || (bPrev == 0xED && bLast > 0x9F) {
          return 0
        }
        return 2
      }
      if bPrev >= 0xF0 && bPrev <= 0xF4 {
        if (bPrev == 0xF0 && bLast < 0x90) || (bPrev == 0xF4 && bLast > 0x8F) {
          return 0
        }
        return 2
      }
      guard bPrev >= 0x80 && bPrev <= 0xBF else { return 0 }

      if n >= 3 {
        let bLead = bytes[n - 3]
        if bLead >= 0xF0 && bLead <= 0xF4 {
          if (bLead == 0xF0 && bPrev < 0x90) || (bLead == 0xF4 && bPrev > 0x8F) {
            return 0
          }
          return 3
        }
      }
    }

    return 0
  }
}

private final class ManagedPipeHandleBox {
  private let lock = NSLock()
  private let handle: FileHandle
  private var closed = false

  init(_ handle: FileHandle) {
    self.handle = handle
    let fd = handle.fileDescriptor
    if fd >= 0 {
      let flags = fcntl(fd, F_GETFL)
      if flags >= 0 {
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
      }
    }
  }

  /// Non-blocking drain up to 64 KiB. Returns nil if already closed or EAGAIN with 0 bytes.
  func readAvailableNonBlocking() -> (data: Data, eof: Bool)? {
    lock.lock()
    defer { lock.unlock() }
    guard !closed else { return nil }
    let fd = handle.fileDescriptor
    guard fd >= 0 else { return (Data(), true) }

    var out = Data()
    var buf = [UInt8](repeating: 0, count: 8192)
    var hitEof = false
    while out.count < 65536 {
      let n = Darwin.read(fd, &buf, buf.count)
      if n > 0 {
        out.append(buf, count: n)
        continue
      }
      if n == 0 {
        hitEof = true
        break
      }
      if errno == EINTR {
        continue
      }
      if errno == EAGAIN || errno == EWOULDBLOCK {
        break
      }
      hitEof = true
      break
    }
    if out.isEmpty && !hitEof {
      return nil
    }
    return (out, hitEof)
  }

  func closeSafely() {
    lock.lock()
    if closed {
      lock.unlock()
      return
    }
    closed = true
    handle.readabilityHandler = nil
    try? handle.close()
    lock.unlock()
  }
}

// MARK: - Native AppKit PlatformViews (Apple Native Controls & Liquid Glass)

private final class MacGlassContainerView: NSView {
  private let channel: FlutterMethodChannel
  private var currentView: NSView?
  private var fallbackTintOverlay: NSView?

  init(viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_glass_\(viewId)",
      binaryMessenger: messenger
    )
    super.init(frame: .zero)
    wantsLayer = true
    applyParams(args)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      if call.method == "update", let dict = call.arguments as? [String: Any] {
        self.applyParams(dict)
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    gbClearMethodChannel(channel)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    return nil
  }

  func applyParams(_ dict: [String: Any]) {
    let elevated = (dict["elevated"] as? Bool) ?? false
    let isDark = dict["isDark"] as? Bool
    let radius = CGFloat((dict["borderRadius"] as? NSNumber)?.doubleValue ?? 22.0)
    let tintArgb = (dict["tintArgb"] as? NSNumber)?.intValue

    appearance = gbAppearance(isDark: isDark)

    #if compiler(>=6.2)
    if #available(macOS 26.0, *) {
      let glassView: NSGlassEffectView
      if let existing = currentView as? NSGlassEffectView {
        glassView = existing
      } else {
        currentView?.removeFromSuperview()
        fallbackTintOverlay = nil
        let created = NSGlassEffectView(frame: bounds)
        created.autoresizingMask = [.width, .height]
        addSubview(created)
        currentView = created
        glassView = created
      }
      glassView.style = elevated ? .regular : .clear
      glassView.cornerRadius = radius
      glassView.tintColor = gbColorFromArgb(tintArgb)
      return
    }
    #endif
    let fxView: NSVisualEffectView
    if let existing = currentView as? NSVisualEffectView {
      fxView = existing
    } else {
      currentView?.removeFromSuperview()
      fallbackTintOverlay = nil
      let created = NSVisualEffectView(frame: bounds)
      created.autoresizingMask = [.width, .height]
      created.wantsLayer = true
      addSubview(created)
      currentView = created
      fxView = created
    }
    fxView.material = elevated ? .headerView : .hudWindow
    fxView.blendingMode = .withinWindow
    fxView.state = .active
    fxView.layer?.cornerRadius = radius
    fxView.layer?.cornerCurve = .continuous
    fxView.layer?.masksToBounds = true

    let tintOverlay: NSView
    if let existingOverlay = fallbackTintOverlay, existingOverlay.superview === fxView {
      tintOverlay = existingOverlay
    } else {
      fallbackTintOverlay?.removeFromSuperview()
      let overlay = NSView(frame: fxView.bounds)
      overlay.autoresizingMask = [.width, .height]
      overlay.wantsLayer = true
      fxView.addSubview(overlay)
      fallbackTintOverlay = overlay
      tintOverlay = overlay
    }
    tintOverlay.layer?.cornerRadius = radius
    tintOverlay.layer?.cornerCurve = .continuous
    tintOverlay.layer?.masksToBounds = true
    if let tintColor = gbColorFromArgb(tintArgb), tintColor.alphaComponent > 0 {
      // Preserve caller's translucent tint alpha; cap opaque colors so frosted backdrop stays clear
      let resolvedTint = tintColor.alphaComponent > 0.28
        ? tintColor.withAlphaComponent(0.22)
        : tintColor
      tintOverlay.layer?.backgroundColor = resolvedTint.cgColor
      tintOverlay.isHidden = false
    } else {
      tintOverlay.layer?.backgroundColor = nil
      tintOverlay.isHidden = true
    }
  }
}

final class GrassBagMacNativeGlassFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    return FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    return MacGlassContainerView(
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

private final class MacSwitchContainerView: NSView {
  let toggle = NSSwitch()
  let channel: FlutterMethodChannel
  private var suppressCallback = false

  init(viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_switch_\(viewId)",
      binaryMessenger: messenger
    )
    super.init(frame: .zero)
    toggle.target = self
    toggle.action = #selector(onToggled(_:))
    toggle.translatesAutoresizingMaskIntoConstraints = false
    addSubview(toggle)
    NSLayoutConstraint.activate([
      toggle.centerXAnchor.constraint(equalTo: centerXAnchor),
      toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    applyParams(args)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      if call.method == "update", let dict = call.arguments as? [String: Any] {
        self.applyParams(dict)
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    gbClearMethodChannel(channel)
  }

  func applyParams(_ dict: [String: Any]) {
    suppressCallback = true
    defer { suppressCallback = false }
    if let isDark = dict["isDark"] as? Bool {
      appearance = gbAppearance(isDark: isDark)
    }
    let val = (dict["value"] as? Bool) ?? false
    let targetState: NSControl.StateValue = val ? .on : .off
    if toggle.state != targetState {
      toggle.state = targetState
    }
    toggle.isEnabled = (dict["enabled"] as? Bool) ?? true
  }

  @objc private func onToggled(_ sender: NSSwitch) {
    guard !suppressCallback else { return }
    channel.invokeMethod("changed", arguments: ["value": sender.state == .on])
  }
}

final class GrassBagMacNativeSwitchFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    return MacSwitchContainerView(
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

private final class TrackingNSSlider: NSSlider {
  var onDragEnded: (() -> Void)?
  override func mouseDown(with event: NSEvent) {
    super.mouseDown(with: event)
    // AppKit NSSlider runs a modal mouse-tracking loop inside super.mouseDown and returns on mouseUp!
    onDragEnded?()
  }
}

private final class MacSliderContainerView: NSView {
  let slider = TrackingNSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
  let channel: FlutterMethodChannel
  private var divisions: Int?
  private var suppressCallback = false

  init(viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_slider_\(viewId)",
      binaryMessenger: messenger
    )
    super.init(frame: .zero)
    slider.isContinuous = true
    slider.target = self
    slider.action = #selector(onSliderChanged(_:))
    slider.onDragEnded = { [weak self] in
      guard let self = self, !self.suppressCallback else { return }
      let v = self.snappedValue(self.slider.doubleValue)
      self.slider.doubleValue = v
      self.channel.invokeMethod("changeEnd", arguments: ["value": v])
    }
    slider.translatesAutoresizingMaskIntoConstraints = false
    addSubview(slider)
    NSLayoutConstraint.activate([
      slider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      slider.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    applyParams(args)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      if call.method == "update", let dict = call.arguments as? [String: Any] {
        self.applyParams(dict)
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    gbClearMethodChannel(channel)
  }

  private func snappedValue(_ raw: Double) -> Double {
    let minV = slider.minValue
    let maxV = slider.maxValue
    guard maxV > minV else { return minV }
    let clamped = min(max(raw, minV), maxV)
    guard let div = divisions, div > 0 else { return clamped }
    let step = (maxV - minV) / Double(div)
    let idx = ((clamped - minV) / step).rounded()
    return min(max(minV + idx * step, minV), maxV)
  }

  func applyParams(_ dict: [String: Any]) {
    suppressCallback = true
    defer { suppressCallback = false }
    if let isDark = dict["isDark"] as? Bool {
      appearance = gbAppearance(isDark: isDark)
    }
    let minV = (dict["min"] as? NSNumber)?.doubleValue ?? 0.0
    let maxV = (dict["max"] as? NSNumber)?.doubleValue ?? 1.0
    let val = (dict["value"] as? NSNumber)?.doubleValue ?? minV
    divisions = (dict["divisions"] as? NSNumber)?.intValue
    slider.minValue = minV
    slider.maxValue = maxV > minV ? maxV : minV + 1.0
    slider.doubleValue = min(max(val, slider.minValue), slider.maxValue)
    slider.isEnabled = (dict["enabled"] as? Bool) ?? true
    if let activeColor = gbColorFromArgb((dict["activeArgb"] as? NSNumber)?.intValue) {
      slider.trackFillColor = activeColor
    }
  }

  @objc private func onSliderChanged(_ sender: NSSlider) {
    guard !suppressCallback else { return }
    let v = snappedValue(sender.doubleValue)
    if divisions != nil && abs(sender.doubleValue - v) > 0.00001 {
      sender.doubleValue = v
    }
    channel.invokeMethod("changed", arguments: ["value": v])
  }
}

final class GrassBagMacNativeSliderFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    return MacSliderContainerView(
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

private final class MacSegmentedContainerView: NSView {
  let control = NSSegmentedControl()
  let channel: FlutterMethodChannel
  private var currentLabels: [String] = []
  private var suppressCallback = false

  init(viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_segmented_\(viewId)",
      binaryMessenger: messenger
    )
    super.init(frame: .zero)
    control.trackingMode = .selectOne
    control.segmentStyle = .rounded
    control.segmentDistribution = .fillEqually
    control.target = self
    control.action = #selector(onSegmentChanged(_:))
    control.translatesAutoresizingMaskIntoConstraints = false
    addSubview(control)
    NSLayoutConstraint.activate([
      control.leadingAnchor.constraint(equalTo: leadingAnchor),
      control.trailingAnchor.constraint(equalTo: trailingAnchor),
      control.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    applyParams(args)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      if call.method == "update", let dict = call.arguments as? [String: Any] {
        self.applyParams(dict)
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    gbClearMethodChannel(channel)
  }

  func applyParams(_ dict: [String: Any]) {
    suppressCallback = true
    defer { suppressCallback = false }
    if let isDark = dict["isDark"] as? Bool {
      appearance = gbAppearance(isDark: isDark)
    }
    let labels = (dict["labels"] as? [String]) ?? []
    if labels != currentLabels {
      currentLabels = labels
      control.segmentCount = labels.count
      for (i, label) in labels.enumerated() {
        control.setLabel(label, forSegment: i)
      }
    }
    if !labels.isEmpty {
      let idx = min(max((dict["selectedIndex"] as? NSNumber)?.intValue ?? 0, 0), labels.count - 1)
      control.selectedSegment = idx
    }
  }

  @objc private func onSegmentChanged(_ sender: NSSegmentedControl) {
    guard !suppressCallback, sender.selectedSegment >= 0 else { return }
    channel.invokeMethod("selected", arguments: ["index": sender.selectedSegment])
  }
}

final class GrassBagMacNativeSegmentedFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    return MacSegmentedContainerView(
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

// MARK: - Menu Action Target

private final class MacMenuActionTarget: NSObject {
  var selectedId: String?
  @objc func handleSelect(_ sender: NSMenuItem) {
    selectedId = sender.representedObject as? String
  }
}

// MARK: - Local PTY Session (macOS)

private final class PtyFdBox {
  private let lock = NSLock()
  private var fd: Int32
  private var closed = false

  init(fd: Int32) {
    self.fd = fd
  }

  var isClosed: Bool {
    lock.lock()
    defer { lock.unlock() }
    return closed || fd < 0
  }

  func markClosing() {
    lock.lock()
    closed = true
    lock.unlock()
  }

  func withOpenFd<T>(_ body: (Int32) -> T) -> T? {
    lock.lock()
    defer { lock.unlock() }
    guard !closed, fd >= 0 else { return nil }
    return body(fd)
  }

  func closeFdIfNeeded() {
    lock.lock()
    let toClose = fd
    fd = -1
    closed = true
    lock.unlock()
    if toClose >= 0 {
      Darwin.close(toClose)
    }
  }
}

private final class MacLocalPtySession {
  let tabId: String
  let cwdPath: String
  let childPid: pid_t

  private let fdBox: PtyFdBox
  private let readQueue: DispatchQueue
  private let writeQueue: DispatchQueue
  private let stateLock = NSLock()
  private var readSource: DispatchSourceRead?
  private var processSource: DispatchSourceProcess?
  private var childReaped = false
  private var suppressExitCallback = false
  private var exitReported = false
  private var utf8Decoder = GbUtf8StreamDecoder()
  private let onData: (MacLocalPtySession, String) -> Void
  private let onExit: (MacLocalPtySession, Int32) -> Void

  init(
    tabId: String,
    cwd: String?,
    cols: Int,
    rows: Int,
    onData: @escaping (MacLocalPtySession, String) -> Void,
    onExit: @escaping (MacLocalPtySession, Int32) -> Void
  ) throws {
    self.tabId = tabId
    self.onData = onData
    self.onExit = onExit

    let defaultShell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    let shellPath = FileManager.default.isExecutableFile(atPath: defaultShell) ? defaultShell : "/bin/zsh"

    let resolvedCwd: String
    if let cwd = cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) {
      resolvedCwd = cwd
    } else {
      resolvedCwd = FileManager.default.homeDirectoryForCurrentUser.path
    }
    self.cwdPath = resolvedCwd

    var env = ProcessInfo.processInfo.environment
    env["TERM"] = "xterm-256color"
    env["COLORTERM"] = "truecolor"
    env["LANG"] = env["LANG"] ?? "en_US.UTF-8"

    // Pre-allocate all C buffers before forkpty so the child branch executes
    // only async-signal-safe syscalls without Swift runtime/ARC/heap access.
    guard let execPathC = strdup(shellPath), let cwdC = strdup(resolvedCwd) else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOMEM))
    }
    defer {
      free(execPathC)
      free(cwdC)
    }

    let argvStrings = [shellPath, "-l"]
    let argvBuf = UnsafeMutableBufferPointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: argvStrings.count + 1)
    for (i, item) in argvStrings.enumerated() {
      argvBuf[i] = strdup(item)
    }
    argvBuf[argvStrings.count] = nil
    defer {
      for ptr in argvBuf {
        if let p = ptr { free(p) }
      }
      argvBuf.deallocate()
    }

    let envStrings = env.map { "\($0.key)=\($0.value)" }
    let envpBuf = UnsafeMutableBufferPointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: envStrings.count + 1)
    for (i, item) in envStrings.enumerated() {
      envpBuf[i] = strdup(item)
    }
    envpBuf[envStrings.count] = nil
    defer {
      for ptr in envpBuf {
        if let p = ptr { free(p) }
      }
      envpBuf.deallocate()
    }

    var rl = rlimit()
    let maxCloseFd: Int32
    if getrlimit(RLIMIT_NOFILE, &rl) == 0 {
      maxCloseFd = Int32(min(rl.rlim_cur, 4096))
    } else {
      maxCloseFd = 1024
    }

    var master: Int32 = -1
    var win = winsize(
      ws_row: UInt16(clamping: max(10, rows)),
      ws_col: UInt16(clamping: max(20, cols)),
      ws_xpixel: 0,
      ws_ypixel: 0
    )

    // forkpty calls openpty + fork + login_tty (setsid + TIOCSCTTY + dup2)
    // so the child shell becomes session leader with a real controlling TTY.
    let pid = forkpty(&master, nil, nil, &win)
    if pid == 0 {
      _ = Darwin.chdir(cwdC)
      Darwin.signal(SIGPIPE, SIG_DFL)
      var fd: Int32 = 3
      while fd < maxCloseFd {
        _ = Darwin.close(fd)
        fd &+= 1
      }
      Darwin.execve(execPathC, argvBuf.baseAddress, envpBuf.baseAddress)
      Darwin._exit(127)
    }
    guard pid > 0, master >= 0 else {
      let err = errno
      if master >= 0 {
        Darwin.close(master)
      }
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
    }

    let fdFlags = fcntl(master, F_GETFD)
    if fdFlags >= 0 {
      _ = fcntl(master, F_SETFD, fdFlags | FD_CLOEXEC)
    }
    let flFlags = fcntl(master, F_GETFL)
    if flFlags >= 0 {
      _ = fcntl(master, F_SETFL, flFlags | O_NONBLOCK)
    }

    self.childPid = pid
    let box = PtyFdBox(fd: master)
    self.fdBox = box
    let rQueue = DispatchQueue(label: "dev.grassbag.mac.pty.read.\(tabId)", qos: .userInitiated)
    let wQueue = DispatchQueue(label: "dev.grassbag.mac.pty.write.\(tabId)", qos: .userInitiated)
    self.readQueue = rQueue
    self.writeQueue = wQueue

    let rSrc = DispatchSource.makeReadSource(fileDescriptor: master, queue: rQueue)
    rSrc.setEventHandler { [weak self] in
      self?.handleReadEvent()
    }
    rSrc.setCancelHandler {
      box.closeFdIfNeeded()
    }
    self.readSource = rSrc

    let pSrc = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: rQueue)
    pSrc.setEventHandler { [weak self] in
      self?.handleProcessExit()
    }
    self.processSource = pSrc

    rSrc.resume()
    pSrc.resume()

    // Guard against a child that exits before processSource registration completes.
    rQueue.async { [weak self] in
      self?.checkAlreadyExited()
    }
  }

  deinit {
    close()
  }

  private func handleReadEvent(flushRemainder: Bool = false) {
    var dataBytes: [UInt8] = []
    var buf = [UInt8](repeating: 0, count: 8192)
    var shouldCancel = false
    let maxBytesPerEvent = 65536

    while dataBytes.count < maxBytesPerEvent {
      let readResult: (Int, Int32)? = fdBox.withOpenFd { fd in
        let n = Darwin.read(fd, &buf, buf.count)
        return (n, errno)
      }
      guard let (n, err) = readResult else {
        shouldCancel = true
        break
      }
      if n > 0 {
        dataBytes.append(contentsOf: buf[0..<n])
        continue
      }
      if n == 0 {
        shouldCancel = true
        break
      }
      if err == EINTR {
        continue
      }
      if err == EAGAIN || err == EWOULDBLOCK {
        break
      }
      // EIO (macOS PTY slave closed) or other unrecoverable read error.
      shouldCancel = true
      break
    }

    var text = utf8Decoder.decode(dataBytes)
    if shouldCancel || flushRemainder {
      text += utf8Decoder.flush()
    }
    if !text.isEmpty {
      let callback = onData
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        callback(self, text)
      }
    }

    if shouldCancel {
      cancelReadSource()
    }
  }

  private func cancelReadSource() {
    stateLock.lock()
    let sourceToCancel = readSource
    readSource = nil
    stateLock.unlock()

    fdBox.markClosing()
    sourceToCancel?.cancel()
  }

  private func checkAlreadyExited() {
    stateLock.lock()
    if childReaped {
      stateLock.unlock()
      return
    }
    var status: Int32 = 0
    var r: pid_t = 0
    repeat {
      r = waitpid(childPid, &status, WNOHANG)
    } while r < 0 && errno == EINTR
    if r == childPid {
      childReaped = true
      stateLock.unlock()
      handleProcessExit(alreadyReapedStatus: status)
      return
    }
    stateLock.unlock()
  }

  private func handleProcessExit(alreadyReapedStatus: Int32? = nil) {
    var status: Int32 = alreadyReapedStatus ?? 0
    if alreadyReapedStatus == nil {
      stateLock.lock()
      if childReaped {
        stateLock.unlock()
        return
      }
      childReaped = true
      stateLock.unlock()

      while true {
        let r = waitpid(childPid, &status, 0)
        if r >= 0 || errno != EINTR { break }
      }
    }

    // Drain any buffered output from the PTY before emitting exit.
    handleReadEvent(flushRemainder: true)
    cancelReadSource()

    stateLock.lock()
    let procSrc = processSource
    processSource = nil
    let shouldEmit = !suppressExitCallback && !exitReported
    if shouldEmit {
      exitReported = true
    }
    stateLock.unlock()

    procSrc?.cancel()

    if shouldEmit {
      let exitCode = Self.decodeExitCode(status)
      let callback = onExit
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        callback(self, exitCode)
      }
    }
  }

  private static func decodeExitCode(_ status: Int32) -> Int32 {
    let sig = status & 0x7F
    if sig == 0 {
      return (status >> 8) & 0xFF
    }
    return 128 + sig
  }

  private static func writeAllBytes(_ bytes: [UInt8], fdBox: PtyFdBox) {
    let total = bytes.count
    var offset = 0
    var stallStart: TimeInterval?
    var backoffUs: useconds_t = 1_000
    let maxBackoffUs: useconds_t = 10_000
    let maxStallSeconds: TimeInterval = 5.0

    bytes.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return }
      while offset < total {
        if fdBox.isClosed { return }
        let remaining = total - offset
        let ptr = base.advanced(by: offset)
        let writeResult: (Int, Int32)? = fdBox.withOpenFd { fd in
          let n = Darwin.write(fd, ptr, remaining)
          return (n, errno)
        }
        guard let (n, err) = writeResult else { return }
        if n > 0 {
          offset += n
          stallStart = nil
          backoffUs = 1_000
          continue
        }
        if n < 0 && err == EINTR {
          continue
        }
        if n < 0 && (err == EAGAIN || err == EWOULDBLOCK) {
          let now = ProcessInfo.processInfo.systemUptime
          if let start = stallStart {
            if now - start >= maxStallSeconds {
              return
            }
          } else {
            stallStart = now
          }
          usleep(backoffUs)
          if backoffUs < maxBackoffUs {
            backoffUs = min(maxBackoffUs, backoffUs * 2)
          }
          continue
        }
        return
      }
    }
  }

  func write(_ text: String) {
    let bytes = Array(text.utf8)
    guard !bytes.isEmpty, !fdBox.isClosed else { return }
    writeQueue.async { [fdBox] in
      Self.writeAllBytes(bytes, fdBox: fdBox)
    }
  }

  func resize(cols: Int, rows: Int) {
    var win = winsize(
      ws_row: UInt16(clamping: max(2, rows)),
      ws_col: UInt16(clamping: max(10, cols)),
      ws_xpixel: 0,
      ws_ypixel: 0
    )
    _ = fdBox.withOpenFd { fd in
      ioctl(fd, TIOCSWINSZ, &win)
    }
  }

  func signal(_ name: String) {
    stateLock.lock()
    let alive = !childReaped
    stateLock.unlock()
    guard alive else { return }

    let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    let sig: Int32
    switch normalized {
    case "SIGINT", "INT":
      sig = SIGINT
    case "SIGKILL", "KILL":
      sig = SIGKILL
    case "SIGHUP", "HUP":
      sig = SIGHUP
    case "SIGQUIT", "QUIT":
      sig = SIGQUIT
    case "SIGTSTP", "TSTP":
      sig = SIGTSTP
    case "SIGCONT", "CONT":
      sig = SIGCONT
    case "SIGTERM", "TERM":
      sig = SIGTERM
    default:
      sig = SIGTERM
    }

    let fg = fdBox.withOpenFd { fd -> pid_t in
      tcgetpgrp(fd)
    } ?? -1

    if fg > 0, Darwin.kill(-fg, sig) == 0 {
      return
    }
    if Darwin.kill(-childPid, sig) == 0 {
      return
    }
    if Darwin.kill(childPid, sig) == 0 {
      return
    }
    if sig == SIGINT {
      write("\u{03}")
    }
  }

  func close() {
    stateLock.lock()
    suppressExitCallback = true
    let readSrc = readSource
    readSource = nil
    let procSrc = processSource
    processSource = nil
    let pidToReap: pid_t? = childReaped ? nil : childPid
    if pidToReap != nil {
      childReaped = true
    }
    stateLock.unlock()

    let fg = fdBox.withOpenFd { fd -> pid_t in
      tcgetpgrp(fd)
    } ?? -1

    fdBox.markClosing()
    readSrc?.cancel()
    procSrc?.cancel()

    if let pid = pidToReap, pid > 0 {
      if fg > 0 && fg != pid {
        _ = Darwin.kill(-fg, SIGHUP)
        _ = Darwin.kill(-fg, SIGTERM)
      }
      _ = Darwin.kill(-pid, SIGHUP)
      _ = Darwin.kill(-pid, SIGTERM)
      _ = Darwin.kill(pid, SIGTERM)
      DispatchQueue.global(qos: .utility).async {
        var status: Int32 = 0
        for _ in 0..<20 {
          let r = waitpid(pid, &status, WNOHANG)
          if r == pid || (r < 0 && errno != EINTR) { return }
          usleep(50_000)
        }
        if fg > 0 && fg != pid {
          _ = Darwin.kill(-fg, SIGKILL)
        }
        _ = Darwin.kill(-pid, SIGKILL)
        _ = Darwin.kill(pid, SIGKILL)
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
      }
    }
  }
}

// MARK: - Bounded PDF LRU Cache & Safe I/O Helpers

private final class MacPdfDocumentCache<Value> {
  let capacity: Int
  private var storage: [String: Value] = [:]
  private var recencyOrder: [String] = []

  init(capacity: Int) {
    self.capacity = max(1, capacity)
  }

  var count: Int {
    storage.count
  }

  func put(_ key: String, value: Value) {
    if storage[key] != nil {
      recencyOrder.removeAll { $0 == key }
    }
    storage[key] = value
    recencyOrder.append(key)
    while recencyOrder.count > capacity {
      let evicted = recencyOrder.removeFirst()
      storage.removeValue(forKey: evicted)
    }
  }

  func get(_ key: String) -> Value? {
    guard let value = storage[key] else { return nil }
    if recencyOrder.last != key {
      recencyOrder.removeAll { $0 == key }
      recencyOrder.append(key)
    }
    return value
  }

  func remove(_ key: String) {
    storage.removeValue(forKey: key)
    recencyOrder.removeAll { $0 == key }
  }

  func removeAll() {
    storage.removeAll()
    recencyOrder.removeAll()
  }
}

private enum BoundedFileReadResult {
  case ok(Data)
  case tooLarge(size: Int64, maxBytes: Int)
  case notRegularFile
  case unreadable(Error?)
}

// MARK: - Main macOS Native Bridge Plugin

final class GrassBagMacBridge: NSObject, FlutterStreamHandler, AVSpeechSynthesizerDelegate, UNUserNotificationCenterDelegate, CLLocationManagerDelegate {
  static let shared = GrassBagMacBridge()

  private weak var mainWindow: NSWindow?
  private weak var flutterVC: FlutterViewController?
  private var methodChannel: FlutterMethodChannel?
  private var eventChannel: FlutterEventChannel?
  private var eventSink: FlutterEventSink?

  internal private(set) var pendingPairingLink: String?
  private var pendingNotificationPayload: [String: String]?
  internal private(set) var pendingScriptingImports: [[String: Any]] = []

  // Native Audio Player & CoreLocation
  private var mediaPlayer: AVPlayer?
  private var mediaPlayerEndObserver: NSObjectProtocol?
  internal private(set) var activeRemoteAudioTempFileURL: URL?
  private var activeAudioDownloadTask: URLSessionTask?
  private var pendingAudioPlayCancel: (() -> Void)?
  internal private(set) var audioPlaybackGen: UInt64 = 0
  private let audioStateLock = NSLock()
  private let audioDownloadQueue = DispatchQueue(label: "dev.grassbag.mac.audio-download", qos: .userInitiated)
  private var locationManager: CLLocationManager?
  private var pendingLocationResults: [FlutterResult] = []
  private var locationTimeoutWork: DispatchWorkItem?

  // PDFKit serial worker queue & bounded LRU cache (off main thread)
  private static let pdfMaxCachedDocs = 8
  private static let pdfMinRequestedWidthPx = 120
  private static let pdfMaxDimensionPx = 4096
  private static let pdfMaxPixelArea = 16_000_000
  private let pdfQueue = DispatchQueue(label: "dev.grassbag.mac.pdf", qos: .userInitiated)
  private let pdfCache = MacPdfDocumentCache<PDFDocument>(capacity: GrassBagMacBridge.pdfMaxCachedDocs)

  // Clipboard & file binary I/O serial queue and size limits (off main thread)
  private static let clipboardMaxBytes = 32 * 1024 * 1024
  private static let clipboardMaxRawTiffBytes = 64 * 1024 * 1024
  private static let clipboardMaxImageDimensionPx = 8192
  private static let clipboardMaxImagePixelArea = 36_000_000
  private static let pickerMaxFileBytes = 64 * 1024 * 1024
  private static let incomingScriptMaxFileBytes = gbMacIncomingScriptMaxFileBytes
  private let clipboardQueue = DispatchQueue(label: "dev.grassbag.mac.clipboard", qos: .userInitiated)
  private var observersRegistered = false
  private var memoryPressureSource: DispatchSourceMemoryPressure?

  // Speech & WAV recording & TTS
  private var audioRecorder: AVAudioRecorder?
  private var wavRecordURL: URL?
  internal private(set) var wavRecordingGen: UInt64 = 0
  private var audioEngine: AVAudioEngine?
  private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
  private var speechTask: SFSpeechRecognitionTask?
  internal private(set) var speechSessionGen: UInt64 = 0
  private let ttsSynth = AVSpeechSynthesizer()
  private let utteranceIdsLock = NSLock()
  private var activeUtteranceIds: [ObjectIdentifier: String] = [:]

  // Local PTY sessions
  private var ptySessions: [String: MacLocalPtySession] = [:]

  // Serialized off-main-thread JSON store queue
  private let jsonStoreQueue = DispatchQueue(label: "dev.grassbag.mac.json-store", qos: .userInitiated)

  // Phase 3-A: EventKit serial queue & shared store
  private let eventKitQueue = DispatchQueue(label: "dev.grassbag.mac.eventkit", qos: .userInitiated)
  private lazy var eventStore = EKEventStore()

  // Cached local Mac host environment info
  private let hostInfoLock = NSLock()
  private var cachedNodeVersion: String?
  private var cachedNodePath: String?
  private var nodeVersionProbed = false

  // GrassBag-managed headless macOS DSH core engine (Desktop & CLI zero-config controller)
  private let managedEngineQueue = DispatchQueue(label: "dev.grassbag.mac.dsh.engine")
  private let managedEngineLock = NSLock()
  private var managedProcess: Process?
  private var managedStdinPipe: Pipe?
  private var managedStdoutBox: ManagedPipeHandleBox?
  private var managedStderrBox: ManagedPipeHandleBox?
  private var managedEngineState: String = "stopped" // stopped | starting | running | error
  private var managedEngineError: String?
  private var managedBridgeUrl: String = ""
  private var managedBridgeToken: String = ""
  private var managedDshVersion: String = ""
  private var managedBridgeVersion: String = "0.2.2"
  private var managedActiveCore: String = "" // desktop | cli
  private var managedActiveProfile: String = "" // desktop | web
  private var managedLogs: [String] = []
  private var managedEngineGen: Int = 0
  private var installingCliCore: Bool = false
  private static let kMacDshEngineModeKey = "gb_mac_dsh_engine_mode"

  internal override init() {
    super.init()
    ttsSynth.delegate = self
  }

  deinit {
    removeNotificationObservers()
    stopMemoryPressureMonitor()
    if let ch = methodChannel {
      gbClearMethodChannel(ch)
    }
    if let ech = eventChannel {
      if Thread.isMainThread {
        ech.setStreamHandler(nil)
      } else {
        DispatchQueue.main.async {
          ech.setStreamHandler(nil)
        }
      }
    }
    locationTimeoutWork?.cancel()
    locationTimeoutWork = nil
    cleanupAudioResourcesOnTeardown()
    for (_, sess) in ptySessions {
      sess.close()
    }
    ptySessions.removeAll()
  }

  private func removeNotificationObservers() {
    if observersRegistered {
      NotificationCenter.default.removeObserver(self)
      observersRegistered = false
    }
  }

  private func setupMemoryPressureMonitor() {
    guard memoryPressureSource == nil else { return }
    let source = DispatchSource.makeMemoryPressureSource(
      eventMask: [.warning, .critical],
      queue: pdfQueue
    )
    source.setEventHandler { [weak self] in
      guard let self = self else { return }
      let event = self.memoryPressureSource?.data ?? []
      let isSevere = event.contains(.critical)
      self.handleMemoryPressure(severe: isSevere)
    }
    source.resume()
    memoryPressureSource = source
  }

  private func stopMemoryPressureMonitor() {
    if let source = memoryPressureSource {
      source.cancel()
      memoryPressureSource = nil
    }
  }

  private func handleMemoryPressure(severe: Bool) {
    pdfCache.removeAll()
    emitEvent("device.memory_pressure", data: [
      "severe": severe,
      "level": severe ? "critical" : "warning",
    ])
  }

  func attach(to controller: FlutterViewController, window: NSWindow) {
    self.flutterVC = controller
    self.mainWindow = window
    let messenger = controller.engine.binaryMessenger

    if let oldChannel = self.methodChannel {
      oldChannel.setMethodCallHandler(nil)
    }
    let mChannel = FlutterMethodChannel(name: "dev.grassbag/native", binaryMessenger: messenger)
    mChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
    self.methodChannel = mChannel

    if let oldEventChannel = self.eventChannel {
      oldEventChannel.setStreamHandler(nil)
    }
    let eChannel = FlutterEventChannel(name: "dev.grassbag/native_events", binaryMessenger: messenger)
    eChannel.setStreamHandler(self)
    self.eventChannel = eChannel

    // Register Apple Native Component PlatformView Factories
    let registrar = controller.registrar(forPlugin: "GrassBagMacNativeViews")
    registrar.register(GBSurfaceFactory(messenger: messenger), withId: GBSurfaceFactory.name)
    registrar.register(GBComposerFactory(messenger: messenger), withId: GBComposerFactory.name)
    registrar.register(GrassBagMacNativeGlassFactory(messenger: messenger), withId: "dev.grassbag/native_glass")
    registrar.register(GrassBagMacNativeSwitchFactory(messenger: messenger), withId: "dev.grassbag/native_switch")
    registrar.register(GrassBagMacNativeSliderFactory(messenger: messenger), withId: "dev.grassbag/native_slider")
    registrar.register(GrassBagMacNativeSegmentedFactory(messenger: messenger), withId: "dev.grassbag/native_segmented")

    UNUserNotificationCenter.current().delegate = self

    removeNotificationObservers()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onWindowFullScreenChanged(_:)),
      name: NSWindow.didEnterFullScreenNotification,
      object: window
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onWindowFullScreenChanged(_:)),
      name: NSWindow.didExitFullScreenNotification,
      object: window
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onThermalChanged(_:)),
      name: ProcessInfo.thermalStateDidChangeNotification,
      object: nil
    )
    if #available(macOS 12.0, *) {
      NotificationCenter.default.addObserver(
        self,
        selector: #selector(onThermalChanged(_:)),
        name: NSNotification.Name.NSProcessInfoPowerStateDidChange,
        object: nil
      )
    }
    observersRegistered = true
    setupMemoryPressureMonitor()
  }

  func handleIncomingURL(_ url: URL) {
    let raw = url.absoluteString
    guard !raw.isEmpty,
          !gbContainsControlCharacters(raw),
          !gbContainsPercentEncodedControlCharacters(raw) else {
      return
    }
    if gbIsTrustedMacScriptingImportDeepLink(url) {
      enqueueScriptingImport(["kind": "url", "uri": raw])
      return
    }
    if url.isFileURL {
      let ext = url.pathExtension.lowercased()
      if gbMacIncomingScriptAllowedExtensions.contains(ext) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
          autoreleasepool {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
              if accessed { url.stopAccessingSecurityScopedResource() }
            }
            guard gbIsSafeMacIncomingImportFileURL(url),
                  let resolvedURL = gbResolveCanonicalFileURL(url) else {
              return
            }
            guard case .ok(let data) = Self.readBoundedFileData(
              at: resolvedURL,
              maxBytes: Self.incomingScriptMaxFileBytes
            ), !data.isEmpty else {
              return
            }
            let payload: [String: Any] = [
              "kind": "file",
              "name": resolvedURL.lastPathComponent,
              "uri": resolvedURL.absoluteString,
              "bytes": FlutterStandardTypedData(bytes: data),
            ]
            DispatchQueue.main.async {
              self?.enqueueScriptingImport(payload)
            }
          }
        }
      }
      return
    }
    guard gbIsAllowedMacPairingDeepLink(url) else {
      return
    }
    if eventSink != nil {
      emitEvent("pairing.deeplink", data: ["uri": raw])
    } else {
      pendingPairingLink = raw
    }
  }

  private func enqueueScriptingImport(_ payload: [String: Any]) {
    if eventSink != nil {
      emitEvent("scripting.incoming", data: payload)
    } else {
      if pendingScriptingImports.count >= 8 {
        pendingScriptingImports.removeFirst()
      }
      pendingScriptingImports.append(payload)
    }
  }

  // MARK: - FlutterStreamHandler

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    self.eventSink = events
    emitEvent("device.power_thermal", data: currentPowerThermalMap())
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    self.eventSink = nil
    return nil
  }

  private func emitEvent(_ type: String, data: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      self?.eventSink?(["type": type, "data": data])
    }
  }

  @objc private func onWindowFullScreenChanged(_ note: Notification) {
    guard let win = mainWindow else { return }
    let full = win.styleMask.contains(.fullScreen)
    emitEvent("window.fullscreen", data: ["isFullScreen": full])
  }

  @objc private func onThermalChanged(_ note: Notification) {
    emitEvent("device.power_thermal", data: currentPowerThermalMap())
  }

  // MARK: - MethodChannel Dispatcher

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = (call.arguments as? [String: Any]) ?? [:]

    switch call.method {
    // 1. Window Chrome & Native Apple Menus / Alerts
    case "window.startDrag":
      if let win = mainWindow, let ev = NSApp.currentEvent {
        win.performDrag(with: ev)
        result(true)
      } else {
        result(false)
      }
    case "window.zoom":
      mainWindow?.performZoom(nil)
      result(true)
    case "window.status":
      let full = mainWindow?.styleMask.contains(.fullScreen) ?? false
      result(["isFullScreen": full, "trafficLightsWidth": full ? 0.0 : 76.0])
    case "ui.showContextMenu":
      showNativeContextMenu(args: args, result: result)
    case "ui.showConfirmDialog":
      showNativeConfirmDialog(args: args, result: result)
    case "sfSymbol.render":
      renderSfSymbol(args: args, result: result)

    // 2. App Metadata & Theme Sync
    case "app.getVersion":
      let info = Bundle.main.infoDictionary ?? [:]
      let ver = (info["CFBundleShortVersionString"] as? String) ?? "0.1.0"
      let buildStr = (info["CFBundleVersion"] as? String) ?? "1"
      let pkg = Bundle.main.bundleIdentifier ?? "dev.grassbag.grassbag"
      result([
        "versionName": ver,
        "buildNumber": Int(buildStr) ?? 1,
        "packageName": pkg,
      ])
    case "app.syncThemeMode":
      let followSystem = (args["followSystemTheme"] as? Bool) ?? false
      let isDark = (args["isDark"] as? Bool) ?? false
      if followSystem {
        NSApp.appearance = nil
        mainWindow?.appearance = nil
      } else {
        let app = NSAppearance(named: isDark ? .darkAqua : .aqua)
        NSApp.appearance = app
        mainWindow?.appearance = app
      }
      if let bgSolid = (args["bgSolid"] as? NSNumber)?.intValue, let color = gbColorFromArgb(bgSolid) {
        mainWindow?.backgroundColor = color
      }
      result(true)
    case "app.syncActiveHost":
      result(true)

    // 3. Vault (Keychain + Protected AppSupport Fallback for Ad-Hoc Signed Dev Builds)
    case "vault.put":
      guard let key = args["key"] as? String, let val = args["value"] as? String else {
        result(false)
        return
      }
      result(vaultPut(key: key, value: val))
    case "vault.get":
      guard let key = args["key"] as? String else {
        result(nil)
        return
      }
      result(vaultGet(key: key))
    case "vault.getBatch":
      let keys = (args["keys"] as? [String]) ?? []
      result(vaultGetBatch(keys: keys))
    case "vault.delete":
      if let key = args["key"] as? String {
        _ = vaultDelete(key: key)
      }
      result(true)

    // 4. Off-NSUserDefaults JSON File Store (serialized background I/O, main-thread callback)
    case "storage.readJson":
      guard let name = args["name"] as? String else { result(nil); return }
      jsonStoreQueue.async { [weak self] in
        let value = self?.readJsonStore(name: name)
        DispatchQueue.main.async {
          result(value)
        }
      }
    case "storage.writeJson":
      guard let name = args["name"] as? String, let data = args["data"] as? String else {
        result(false)
        return
      }
      jsonStoreQueue.async { [weak self] in
        let ok = self?.writeJsonStore(name: name, data: data) ?? false
        DispatchQueue.main.async {
          result(ok)
        }
      }
    case "storage.deleteJson":
      guard let name = args["name"] as? String else {
        result(true)
        return
      }
      jsonStoreQueue.async { [weak self] in
        self?.deleteJsonStore(name: name)
        DispatchQueue.main.async {
          result(true)
        }
      }

    // 5. Pickers, Save, Share, External URL, Clipboard, QR Vision & PDFKit
    case "picker.pickFile":
      pickFileMac(mime: (args["mime"] as? String) ?? "*/*", result: result)
    case "picker.takePhoto":
      result(["error": "macOS 请直接选择图片文件或粘贴截图（⌘V）"])
    case "device.openUrl":
      switch gbValidateExternalOpenUrl(args["url"] as? String) {
      case .allowed(let url):
        result(NSWorkspace.shared.open(url))
      case .rejected(let reason):
        result(FlutterError(code: "URL_SCHEME_BLOCKED", message: reason, details: nil))
      }
    case "auth.openWebBrowser":
      switch gbValidateExternalOpenUrl(args["url"] as? String) {
      case .allowed(let url):
        let scheme = (url.scheme ?? "").lowercased()
        guard scheme == "http" || scheme == "https" else {
          result(FlutterError(code: "URL_SCHEME_BLOCKED", message: "Only http/https auth URLs are allowed", details: nil))
          return
        }
        result(NSWorkspace.shared.open(url))
      case .rejected(let reason):
        result(FlutterError(code: "URL_SCHEME_BLOCKED", message: reason, details: nil))
      }
    case "auth.activateApp":
      DispatchQueue.main.async { [weak self] in
        NSApp.activate(ignoringOtherApps: true)
        self?.mainWindow?.makeKeyAndOrderFront(nil)
        result(true)
      }
    case "device.shareText":
      let text = (args["text"] as? String) ?? ""
      shareItemsMac([text], args: args, result: result)
    case "device.shareFile":
      saveOrShareFileMac(args: args, forceSavePanel: false, result: result)
    case "device.saveFile":
      saveOrShareFileMac(args: args, forceSavePanel: true, result: result)
    case "device.saveImage":
      saveImageMac(args: args, result: result)
    case "clipboard.readItem":
      readClipboardBinaryMac(result: result)
    case "qr.decodeImage":
      guard let typed = args["bytes"] as? FlutterStandardTypedData else {
        result(nil)
        return
      }
      decodeQrFromBytes(typed.data, result: result)
    case "ephemeral.clearTempFiles":
      clearTempFiles()
      result(true)
    case "pdf.open":
      guard let typed = args["bytes"] as? FlutterStandardTypedData else {
        result(["ok": false, "error": "missing_bytes"])
        return
      }
      openPdfAsync(typed.data, result: result)
    case "pdf.renderPage":
      renderPdfPageAsync(args: args, result: result)
    case "pdf.close":
      closePdfAsync(docId: args["docId"] as? String, result: result)

    // 6. LAN Discovery, Local Mac DSH Auto-Discovery, Host Info & Local IPs
    case "device.localIps":
      result(getLocalIPv4Addresses())
    case "lan.scan":
      let port = (args["port"] as? NSNumber)?.intValue ?? 3080
      scanLanHosts(port: port, result: result)
    case "mac.hostInfo":
      DispatchQueue.global(qos: .userInitiated).async {
        let info = self.collectMacHostInfo()
        DispatchQueue.main.async { result(info) }
      }
    case "mac.discoverLocalDsh":
      discoverLocalMacDsh(result: result)
    case "mac.engineCatalog":
      DispatchQueue.global(qos: .userInitiated).async {
        let catalog = self.collectMacDshCoreCatalog()
        DispatchQueue.main.async { result(catalog) }
      }
    case "mac.installCliCore":
      installDshCliCoreOnMac(result: result)

    // 6B. Unified Local Runtime Engine Controls (Zero-Config Managed DSH Desktop & CLI Core)
    case "runtime.status":
      DispatchQueue.global(qos: .userInitiated).async {
        let status = self.buildMacRuntimeStatusMap()
        DispatchQueue.main.async { result(status) }
      }
    case "runtime.startEngine":
      startManagedMacDshEngine(result: result)
    case "runtime.stopEngine":
      stopManagedMacDshEngine(result: result)
    case "runtime.restartEngine":
      restartManagedMacDshEngine(result: result)
    case "runtime.ensureHealthy":
      let allowRestart = (args["allowRestart"] as? Bool) ?? true
      ensureManagedMacDshHealthy(allowRestart: allowRestart, result: result)
    case "runtime.engineLogs":
      managedEngineLock.lock()
      let snap = managedLogs
      managedEngineLock.unlock()
      result(snap)
    case "runtime.setExecutor":
      let mode = (args["mode"] as? String) ?? "auto"
      setMacDshEngineMode(mode: mode, result: result)

    // 7. Local Mac PTY Shell
    case "term.start":
      startLocalPty(args: args, result: result)
    case "term.write":
      guard let tabId = args["tabId"] as? String, let data = args["data"] as? String,
            let sess = ptySessions[tabId] else {
        result(false)
        return
      }
      sess.write(data)
      result(true)
    case "term.resize":
      guard let tabId = args["tabId"] as? String,
            let cols = (args["cols"] as? NSNumber)?.intValue,
            let rows = (args["rows"] as? NSNumber)?.intValue,
            let sess = ptySessions[tabId] else {
        result(false)
        return
      }
      sess.resize(cols: cols, rows: rows)
      result(true)
    case "term.signal":
      guard let tabId = args["tabId"] as? String,
            let sig = args["signal"] as? String,
            let sess = ptySessions[tabId] else {
        result(false)
        return
      }
      sess.signal(sig)
      result(true)
    case "term.close":
      if let tabId = args["tabId"] as? String {
        ptySessions.removeValue(forKey: tabId)?.close()
      }
      result(true)

    // 8. WKWebView Cookie Store
    case "webview.getCookies":
      guard let urlStr = args["url"] as? String,
            let url = gbValidateWebViewCookieUrl(urlStr) else {
        result(nil)
        return
      }
      getWebViewCookies(for: url, result: result)
    case "webview.setCookies":
      guard let urlStr = args["url"] as? String,
            let header = args["cookieHeader"] as? String else {
        result(false)
        return
      }
      setWebViewCookies(forUrlString: urlStr, cookieHeader: header, result: result)
    case "webview.clearCookies":
      clearWebViewCookies(result: result)

    // 9. Speech Recognition, WAV Recording & TTS
    case "speech.isAvailable":
      let rec = SFSpeechRecognizer()
      result(rec?.isAvailable ?? false)
    case "speech.startListening":
      startSpeechListening(localeId: args["locale"] as? String, result: result)
    case "speech.stopListening":
      stopSpeechListening(cancel: false)
      result(true)
    case "speech.cancelListening":
      stopSpeechListening(cancel: true)
      result(true)
    case "speech.startWavRecording":
      startWavRecording(result: result)
    case "speech.stopWavRecording":
      stopWavRecording(result: result)
    case "tts.speak":
      speakTts(text: (args["text"] as? String) ?? "", utteranceId: (args["utteranceId"] as? String) ?? UUID().uuidString)
      result(true)
    case "tts.stop":
      ttsSynth.stopSpeaking(at: .immediate)
      result(true)
    case "audio.play":
      playAudioMac(args: args, result: result)
    case "audio.pause":
      mediaPlayer?.pause()
      result(true)
    case "audio.resume":
      mediaPlayer?.play()
      result(mediaPlayer != nil)
    case "audio.stop":
      stopAudioMac()
      result(true)
    case "audio.setVolume":
      let vol = Float((args["volume"] as? NSNumber)?.doubleValue ?? 1.0)
      mediaPlayer?.volume = max(0.0, min(1.0, vol))
      result(true)
    case "device.getLocation":
      requestCurrentLocationMac(result: result)
    case "scripting.takePending":
      let items = pendingScriptingImports
      pendingScriptingImports.removeAll()
      result(items)

    // 10. Notifications, Deep Links, Power/Thermal & Permissions
    case "service.notify":
      postLocalNotification(args: args, result: result)
    case "service.cancelNotify":
      if let tag = args["tag"] as? String {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [tag])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [tag])
      }
      result(true)
    case "service.takePendingNotification":
      let payload = pendingNotificationPayload
      pendingNotificationPayload = nil
      result(payload)
    case "service.takePendingNotificationActions":
      result([])
    case "pairing.takePendingLink":
      let link = pendingPairingLink
      pendingPairingLink = nil
      result(link)
    case "share.takePending":
      result([])
    case "device.powerThermalStatus":
      result(currentPowerThermalMap())
    case "permissions.status":
      getPermissionsStatus(result: result)
    case "permissions.requestRuntime":
      requestRuntimePermission(target: (args["target"] as? String) ?? "", result: result)
    case "permissions.openSettings":
      openSystemPrivacySettings(target: (args["target"] as? String) ?? "")
      result(true)

    // 11. Phase 3-A: Scripting System Bridges (LocalAuth / EventKit / Contacts / Vision OCR / Device Status)
    case "localAuth.canEvaluate":
      handleLocalAuthCanEvaluate(args: args, result: result)
    case "localAuth.authenticate":
      handleLocalAuthAuthenticate(args: args, result: result)
    case "calendar.listCalendars":
      handleCalendarListCalendars(args: args, result: result)
    case "calendar.listEvents":
      handleCalendarListEvents(args: args, result: result)
    case "calendar.createEvent":
      handleCalendarCreateEvent(args: args, result: result)
    case "calendar.deleteEvent":
      handleCalendarDeleteEvent(args: args, result: result)
    case "reminder.list":
      handleReminderList(args: args, result: result)
    case "reminder.create":
      handleReminderCreate(args: args, result: result)
    case "reminder.complete":
      handleReminderComplete(args: args, result: result)
    case "contacts.search":
      handleContactsSearch(args: args, result: result)
    case "contacts.getAll":
      handleContactsGetAll(args: args, result: result)
    case "vision.recognizeText":
      handleVisionRecognizeText(args: args, result: result)
    case "device.getStatus":
      handleDeviceGetStatus(result: result)
    case "device.setBrightness":
      handleDeviceSetBrightness(args: args, result: result)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Native AppKit NSMenu & NSAlert

  private func showNativeContextMenu(args: [String: Any], result: @escaping FlutterResult) {
    guard let view = flutterVC?.view else {
      result(nil)
      return
    }
    let menu = NSMenu(title: (args["headerTitle"] as? String) ?? "")
    menu.autoenablesItems = false
    let target = MacMenuActionTarget()

    if let title = args["headerTitle"] as? String, !title.isEmpty {
      let headerText: String
      if let sub = args["headerSubtitle"] as? String, !sub.isEmpty {
        headerText = "\(title) · \(sub)"
      } else {
        headerText = title
      }
      if #available(macOS 14.0, *) {
        menu.addItem(NSMenuItem.sectionHeader(title: headerText))
      } else {
        let headerItem = NSMenuItem(title: headerText, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
      }
    }

    if let quickActions = args["quickActions"] as? [[String: Any]], !quickActions.isEmpty {
      for qa in quickActions {
        guard let id = qa["id"] as? String, let label = qa["label"] as? String else { continue }
        let item = NSMenuItem(title: label, action: #selector(MacMenuActionTarget.handleSelect(_:)), keyEquivalent: "")
        item.target = target
        item.representedObject = id
        if let sym = qa["sfSymbol"] as? String, !sym.isEmpty,
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: label) {
          item.image = img
        }
        if (qa["isDestructive"] as? Bool) == true {
          item.attributedTitle = NSAttributedString(
            string: label,
            attributes: [.foregroundColor: NSColor.systemRed]
          )
        }
        menu.addItem(item)
      }
      menu.addItem(.separator())
    }

    if let items = args["items"] as? [[String: Any]] {
      for entry in items {
        guard let id = entry["id"] as? String, let label = entry["label"] as? String else { continue }
        if (entry["showDividerBefore"] as? Bool) == true && !menu.items.isEmpty && !menu.items.last!.isSeparatorItem {
          menu.addItem(.separator())
        }
        let sub = (entry["subtitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fullTitle = sub.isEmpty ? label : "\(label)  (\(sub))"
        let enabled = (entry["enabled"] as? Bool) ?? true
        let item = NSMenuItem(
          title: fullTitle,
          action: enabled ? #selector(MacMenuActionTarget.handleSelect(_:)) : nil,
          keyEquivalent: ""
        )
        item.target = enabled ? target : nil
        item.isEnabled = enabled
        item.representedObject = id
        if (entry["isSelected"] as? Bool) == true {
          item.state = .on
        }
        if let sym = entry["sfSymbol"] as? String, !sym.isEmpty,
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: label) {
          item.image = img
        }
        if (entry["isDestructive"] as? Bool) == true && enabled {
          item.attributedTitle = NSAttributedString(
            string: fullTitle,
            attributes: [.foregroundColor: NSColor.systemRed]
          )
        }
        menu.addItem(item)
      }
    }

    let anchorX = CGFloat((args["anchorX"] as? NSNumber)?.doubleValue ?? (args["targetX"] as? NSNumber)?.doubleValue ?? 24.0)
    let flutterY: CGFloat
    if let ty = (args["targetY"] as? NSNumber)?.doubleValue,
       let th = (args["targetH"] as? NSNumber)?.doubleValue {
      let preferAbove = (args["preferAbove"] as? Bool) ?? false
      flutterY = CGFloat(preferAbove ? ty : (ty + th + 4.0))
    } else {
      flutterY = CGFloat((args["anchorY"] as? NSNumber)?.doubleValue ?? 24.0)
    }

    let nsY = view.isFlipped ? flutterY : (view.bounds.height - flutterY)
    let pt = NSPoint(x: max(4, min(anchorX, view.bounds.width - 16)), y: max(4, min(nsY, view.bounds.height - 4)))

    DispatchQueue.main.async {
      _ = menu.popUp(positioning: nil, at: pt, in: view)
      result(target.selectedId)
    }
  }

  private func showNativeConfirmDialog(args: [String: Any], result: @escaping FlutterResult) {
    let title = (args["title"] as? String) ?? ""
    let message = (args["message"] as? String) ?? ""
    let cancelLabel = (args["cancelLabel"] as? String) ?? "取消"
    let confirmLabel = (args["confirmLabel"] as? String) ?? "确定"
    let isDestructive = (args["isDestructive"] as? Bool) ?? false

    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.alertStyle = isDestructive ? .warning : .informational
    if let sym = args["sfSymbol"] as? String, !sym.isEmpty,
       let img = NSImage(systemSymbolName: sym, accessibilityDescription: title) {
      let cfg = NSImage.SymbolConfiguration(pointSize: 32, weight: .medium)
      alert.icon = img.withSymbolConfiguration(cfg) ?? img
    }
    let confirmBtn = alert.addButton(withTitle: confirmLabel)
    if #available(macOS 11.0, *) {
      confirmBtn.hasDestructiveAction = isDestructive
    }
    if isDestructive {
      confirmBtn.keyEquivalent = ""
    }
    let cancelBtn = alert.addButton(withTitle: cancelLabel)
    cancelBtn.keyEquivalent = "\u{1b}" // Escape

    if let win = mainWindow {
      alert.beginSheetModal(for: win) { resp in
        result(resp == .alertFirstButtonReturn)
      }
    } else {
      let resp = alert.runModal()
      result(resp == .alertFirstButtonReturn)
    }
  }

  // MARK: - Keychain + Protected AES-GCM Vault

  private let vaultService = "dev.grassbag.grassbag.vault"
  private let vaultLock = NSLock()
  private lazy var fallbackVaultStore: GbFallbackVaultStore = GbFallbackVaultStore { [weak self] in
    return self?.appSupportDir() ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      .appendingPathComponent("dev.grassbag.grassbag", isDirectory: true)
  }

  private func appSupportDir() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let dir = base.appendingPathComponent("dev.grassbag.grassbag", isDirectory: true)
    try? gbEnsureProtectedDirectory(dir)
    return dir
  }

  private func vaultPut(key: String, value: String) -> Bool {
    guard let data = value.data(using: .utf8) else { return false }
    vaultLock.lock()
    defer { vaultLock.unlock() }
    return vaultPutLocked(key: key, value: value, data: data)
  }

  private func vaultPutLocked(key: String, value: String, data: Data) -> Bool {
    return gbMacVaultPutWithFallback(
      service: vaultService,
      key: key,
      value: value,
      data: data,
      fallbackStore: fallbackVaultStore
    )
  }

  private func vaultGet(key: String) -> String? {
    vaultLock.lock()
    defer { vaultLock.unlock() }
    return vaultGetLocked(key: key)
  }

  private func vaultGetLocked(key: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: vaultService,
      kSecAttrAccount as String: key,
      kSecUseDataProtectionKeychain as String: true,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecSuccess, let data = item as? Data, let str = String(data: data, encoding: .utf8) {
      return str
    }
    return fallbackVaultStore.get(key: key)
  }

  private func vaultGetBatch(keys: [String]) -> [String: String] {
    vaultLock.lock()
    defer { vaultLock.unlock() }
    var out: [String: String] = [:]
    for k in keys {
      if let v = vaultGetLocked(key: k) {
        out[k] = v
      }
    }
    return out
  }

  private func vaultDelete(key: String) -> Bool {
    vaultLock.lock()
    defer { vaultLock.unlock() }
    return vaultDeleteLocked(key: key)
  }

  private func vaultDeleteLocked(key: String) -> Bool {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: vaultService,
      kSecAttrAccount as String: key,
      kSecUseDataProtectionKeychain as String: true,
    ]
    SecItemDelete(query as CFDictionary)
    _ = fallbackVaultStore.delete(key: key)
    return true
  }

  // MARK: - JSON Store

  private static func sanitizeStoreKey(_ raw: String) -> String {
    return gbSanitizeStoreKey(raw)
  }

  private static func sanitizeFilename(_ raw: String?, fallback: String) -> String {
    guard let input = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty else {
      return fallback
    }
    let filteredScalars = input
      .replacingOccurrences(of: "\\", with: "/")
      .unicodeScalars
      .filter { $0.value >= 0x20 && $0.value != 0x7F }
    let normalized = String(String.UnicodeScalarView(filteredScalars))
    var base = (normalized as NSString).lastPathComponent
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: ":", with: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if base.isEmpty || base == "." || base == ".." {
      return fallback
    }
    while base.contains("..") {
      base = base.replacingOccurrences(of: "..", with: "_")
    }
    while base.hasPrefix(".") {
      base.removeFirst()
    }
    base = base.trimmingCharacters(in: .whitespacesAndNewlines)
    if base.isEmpty || base == "." || base == ".." {
      return fallback
    }
    return base
  }

  private func jsonStoreDirectory() -> URL? {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    let appDir = base.appendingPathComponent("dev.grassbag.grassbag", isDirectory: true).standardizedFileURL
    do {
      try gbEnsureProtectedDirectory(appDir)
    } catch {
      return nil
    }
    return appDir.appendingPathComponent("json_store", isDirectory: true).standardizedFileURL
  }

  private func jsonStoreURL(name: String) -> URL? {
    guard let dir = jsonStoreDirectory() else { return nil }
    return gbProtectedJsonStoreFileURL(name: name, storeDirectory: dir)
  }

  private func readJsonStore(name: String) -> String? {
    guard let dir = jsonStoreDirectory() else { return nil }
    return gbReadProtectedJsonStore(name: name, storeDirectory: dir)
  }

  private func writeJsonStore(name: String, data: String) -> Bool {
    guard let dir = jsonStoreDirectory() else { return false }
    return gbWriteProtectedJsonStore(name: name, data: data, storeDirectory: dir)
  }

  private func deleteJsonStore(name: String) {
    guard let dir = jsonStoreDirectory() else { return }
    _ = gbDeleteProtectedJsonStore(name: name, storeDirectory: dir)
  }

  // MARK: - File Picker, Save, Share, Clipboard, QR & PDFKit

  private func mimeForURL(_ url: URL) -> String {
    if let ut = UTType(filenameExtension: url.pathExtension), let mime = ut.preferredMIMEType {
      return mime
    }
    return "application/octet-stream"
  }

  private static func readBoundedFileData(at url: URL, maxBytes: Int) -> BoundedFileReadResult {
    guard maxBytes > 0 else { return .tooLarge(size: 0, maxBytes: maxBytes) }
    let fm = FileManager.default
    let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL

    // 1. Pre-flight metadata check before allocating or reading bytes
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

    // POSIX stat follows symlinks, rejects FIFOs/devices/directories, and provides exact 64-bit size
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

    // 2. Bounded streaming read so even growing or virtual files cannot allocate beyond maxBytes + 1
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

  private static func encodePngData(from cgImage: CGImage) -> Data? {
    let mutableData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(
      mutableData as CFMutableData,
      UTType.png.identifier as CFString,
      1,
      nil
    ) else {
      return nil
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else {
      return nil
    }
    return mutableData as Data
  }

  private func pickFileMac(mime: String, result: @escaping FlutterResult) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    if mime.hasPrefix("image/") {
      panel.allowedContentTypes = [.image]
    }
    let handler: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
      guard resp == .OK, let url = panel.url else {
        result(nil)
        return
      }
      guard let self = self else {
        result(nil)
        return
      }
      self.clipboardQueue.async { [weak self] in
        autoreleasepool {
          guard let self = self else {
            DispatchQueue.main.async { result(nil) }
            return
          }
          let scoped = url.startAccessingSecurityScopedResource()
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          switch Self.readBoundedFileData(at: url, maxBytes: Self.pickerMaxFileBytes) {
          case .ok(let data):
            let payload: [String: Any] = [
              "name": url.lastPathComponent,
              "mimeType": self.mimeForURL(url),
              "size": data.count,
              "bytes": FlutterStandardTypedData(bytes: data),
            ]
            DispatchQueue.main.async { result(payload) }
          case .tooLarge(let size, let maxBytes):
            let maxMb = maxBytes / (1024 * 1024)
            DispatchQueue.main.async {
              result([
                "error": "文件体积超过上限（最大 \(maxMb) MB）",
                "code": "file_too_large",
                "size": size,
                "maxBytes": maxBytes,
              ])
            }
          case .notRegularFile:
            DispatchQueue.main.async {
              result(["error": "仅支持选择常规文件"])
            }
          case .unreadable(let err):
            let desc = err?.localizedDescription ?? "无法读取所选文件"
            DispatchQueue.main.async {
              result(["error": "读取文件失败：\(desc)"])
            }
          }
        }
      }
    }
    if let win = mainWindow {
      panel.beginSheetModal(for: win, completionHandler: handler)
    } else {
      handler(panel.runModal())
    }
  }

  private func shareItemsMac(_ items: [Any], args: [String: Any], result: @escaping FlutterResult) {
    guard let view = flutterVC?.view else {
      result(false)
      return
    }
    let picker = NSSharingServicePicker(items: items)
    let x = CGFloat((args["originX"] as? NSNumber)?.doubleValue ?? Double(view.bounds.midX))
    let y = CGFloat((args["originY"] as? NSNumber)?.doubleValue ?? Double(view.bounds.midY))
    let w = max(1.0, CGFloat((args["originW"] as? NSNumber)?.doubleValue ?? 24.0))
    let h = max(1.0, CGFloat((args["originH"] as? NSNumber)?.doubleValue ?? 24.0))
    let nsY = view.isFlipped ? y : (view.bounds.height - y - h)
    picker.show(relativeTo: NSRect(x: x, y: nsY, width: w, height: h), of: view, preferredEdge: .minY)
    result(true)
  }

  internal func saveOrShareFileMac(args: [String: Any], forceSavePanel: Bool, result: @escaping FlutterResult) {
    let filename = Self.sanitizeFilename(args["filename"] as? String, fallback: "export.bin")
    let payloadData: Data
    if let typed = args["bytes"] as? FlutterStandardTypedData {
      guard gbIsAllowedMacBridgePayloadSize(
        typed.data.count,
        maxBytes: gbMacBridgeMaxShareFileBytes,
        allowEmpty: true
      ) else {
        result(false)
        return
      }
      payloadData = typed.data
    } else if let text = args["text"] as? String {
      guard gbIsAllowedMacBridgePayloadSize(
        text.utf8.count,
        maxBytes: gbMacBridgeMaxShareFileBytes,
        allowEmpty: true
      ), let d = text.data(using: .utf8) else {
        result(false)
        return
      }
      payloadData = d
    } else {
      result(false)
      return
    }

    let panel = NSSavePanel()
    panel.nameFieldStringValue = filename
    panel.canCreateDirectories = true
    let handler: (NSApplication.ModalResponse) -> Void = { resp in
      guard resp == .OK, let url = panel.url else {
        result(false)
        return
      }
      do {
        try payloadData.write(to: url, options: [.atomic])
        result(true)
      } catch {
        result(false)
      }
    }
    if let win = mainWindow {
      panel.beginSheetModal(for: win, completionHandler: handler)
    } else {
      handler(panel.runModal())
    }
  }

  internal func saveImageMac(args: [String: Any], result: @escaping FlutterResult) {
    guard let typed = args["bytes"] as? FlutterStandardTypedData, !typed.data.isEmpty else {
      result(["ok": false, "error": "missing_bytes"])
      return
    }
    guard gbIsAllowedMacBridgePayloadSize(typed.data.count, maxBytes: gbMacBridgeMaxSaveImageBytes) else {
      let maxMb = gbMacBridgeMaxSaveImageBytes / (1024 * 1024)
      result(["ok": false, "error": "图片文件过大（上限 \(maxMb) MiB）"])
      return
    }
    let filename = Self.sanitizeFilename(args["filename"] as? String, fallback: "grassbag-image.png")
    let panel = NSSavePanel()
    panel.nameFieldStringValue = filename
    panel.canCreateDirectories = true
    panel.allowedContentTypes = [.png, .jpeg, .webP, .gif]
    let handler: (NSApplication.ModalResponse) -> Void = { resp in
      guard resp == .OK, let url = panel.url else {
        result(["ok": false, "error": "cancelled"])
        return
      }
      do {
        try typed.data.write(to: url, options: [.atomic])
        result(["ok": true, "location": url.path])
      } catch {
        result(["ok": false, "error": error.localizedDescription])
      }
    }
    if let win = mainWindow {
      panel.beginSheetModal(for: win, completionHandler: handler)
    } else {
      handler(panel.runModal())
    }
  }

  private func readClipboardFilePayload(url: URL, maxBytes: Int) -> [String: Any]? {
    switch Self.readBoundedFileData(at: url, maxBytes: maxBytes) {
    case .ok(let data):
      guard !data.isEmpty else { return nil }
      return [
        "name": url.lastPathComponent,
        "mimeType": mimeForURL(url),
        "size": data.count,
        "bytes": FlutterStandardTypedData(bytes: data),
      ]
    case .tooLarge(let size, let limit):
      let maxMb = limit / (1024 * 1024)
      return [
        "error": "file_too_large",
        "message": "剪贴板文件体积超过上限（最大 \(maxMb) MB）",
        "size": size,
        "maxBytes": limit,
      ]
    case .notRegularFile, .unreadable:
      return nil
    }
  }

  private static func transcodeClipboardTiffToPngPayload(
    tiffData: Data,
    maxRawTiffBytes: Int,
    maxOutputPngBytes: Int
  ) -> [String: Any]? {
    guard !tiffData.isEmpty else { return nil }
    if tiffData.count > maxRawTiffBytes {
      let maxMb = maxRawTiffBytes / (1024 * 1024)
      return [
        "error": "clipboard_too_large",
        "message": "剪贴板图像原始数据超过上限（最大 \(maxMb) MB）",
        "size": tiffData.count,
        "maxBytes": maxRawTiffBytes,
      ]
    }
    guard let source = CGImageSourceCreateWithData(tiffData as CFData, nil) else {
      return nil
    }
    var pixelW = 0
    var pixelH = 0
    if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
      pixelW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
      pixelH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    }
    let exceedsPixelBudget =
      pixelW > clipboardMaxImageDimensionPx ||
      pixelH > clipboardMaxImageDimensionPx ||
      (pixelW > 0 && pixelH > 0 && Int64(pixelW) * Int64(pixelH) > Int64(clipboardMaxImagePixelArea))

    let cgImage: CGImage?
    if exceedsPixelBudget {
      let thumbOpts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: pdfMaxDimensionPx,
      ]
      cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
    } else {
      cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    guard let image = cgImage,
          let png = encodePngData(from: image),
          !png.isEmpty else {
      return nil
    }
    if png.count > maxOutputPngBytes {
      let maxMb = maxOutputPngBytes / (1024 * 1024)
      return [
        "error": "clipboard_too_large",
        "message": "剪贴板图片编码后超过上限（最大 \(maxMb) MB）",
        "size": png.count,
        "maxBytes": maxOutputPngBytes,
      ]
    }
    return [
      "name": "clipboard-\(Int(Date().timeIntervalSince1970)).png",
      "mimeType": "image/png",
      "size": png.count,
      "bytes": FlutterStandardTypedData(bytes: png),
    ]
  }

  private func readClipboardBinaryMac(result: @escaping FlutterResult) {
    // Only touch NSPasteboard on the main thread; move file stat/read and TIFF->PNG transcoding off-main.
    let pb = NSPasteboard.general
    if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
       let first = urls.first {
      clipboardQueue.async { [weak self] in
        autoreleasepool {
          guard let self = self else {
            DispatchQueue.main.async { result(nil) }
            return
          }
          let payload = self.readClipboardFilePayload(url: first, maxBytes: Self.clipboardMaxBytes)
          DispatchQueue.main.async { result(payload) }
        }
      }
      return
    }
    if let png = pb.data(forType: .png) {
      if png.count > Self.clipboardMaxBytes {
        let maxMb = Self.clipboardMaxBytes / (1024 * 1024)
        result([
          "error": "clipboard_too_large",
          "message": "剪贴板图片体积超过上限（最大 \(maxMb) MB）",
          "size": png.count,
          "maxBytes": Self.clipboardMaxBytes,
        ])
        return
      }
      guard !png.isEmpty else {
        result(nil)
        return
      }
      result([
        "name": "clipboard-\(Int(Date().timeIntervalSince1970)).png",
        "mimeType": "image/png",
        "size": png.count,
        "bytes": FlutterStandardTypedData(bytes: png),
      ])
      return
    }
    if let tiff = pb.data(forType: .tiff) {
      clipboardQueue.async {
        autoreleasepool {
          let payload = Self.transcodeClipboardTiffToPngPayload(
            tiffData: tiff,
            maxRawTiffBytes: Self.clipboardMaxRawTiffBytes,
            maxOutputPngBytes: Self.clipboardMaxBytes
          )
          DispatchQueue.main.async { result(payload) }
        }
      }
      return
    }
    result(nil)
  }

  internal func decodeQrFromBytes(_ data: Data, result: @escaping FlutterResult) {
    guard gbIsAllowedMacBridgePayloadSize(data.count, maxBytes: gbMacBridgeMaxQrDecodeBytes) else {
      result(nil)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let req = VNDetectBarcodesRequest()
      req.symbologies = [.qr]
      let handler = VNImageRequestHandler(data: data, options: [:])
      do {
        try handler.perform([req])
        let payload = req.results?.compactMap { $0.payloadStringValue }.first(where: { !$0.isEmpty })
        DispatchQueue.main.async { result(payload) }
      } catch {
        DispatchQueue.main.async { result(nil) }
      }
    }
  }

  internal func clearTempFiles(
    ephemeralDirectory: URL = gbDefaultMacEphemeralBaseDirectory(),
    audioTempDirectory: URL = gbDefaultMacAudioTempDirectory()
  ) {
    _ = gbCleanupMacTempDirectorySafely(
      directoryURL: ephemeralDirectory,
      removeDirectoryItself: true,
      activeFileURL: nil
    )

    audioStateLock.lock()
    let activeAudioURL = activeRemoteAudioTempFileURL
    audioStateLock.unlock()

    _ = gbCleanupMacTempDirectorySafely(
      directoryURL: audioTempDirectory,
      removeDirectoryItself: false,
      activeFileURL: activeAudioURL
    )
  }

  internal static func computeClampedPdfRenderSize(
    pageBounds: CGRect,
    requestedWidthPx: Int,
    maxDimensionPx: Int = pdfMaxDimensionPx,
    maxPixelArea: Int = pdfMaxPixelArea
  ) -> (width: Int, height: Int) {
    let safeMaxDim = max(1, maxDimensionPx)
    let safeMaxArea = max(1, maxPixelArea)
    let safeBox = gbSanitizeMacPdfPageBox(pageBounds)
    let boxW = Double(safeBox.size.width)
    let boxH = Double(safeBox.size.height)
    let aspect = boxH / boxW

    let minReqW = min(pdfMinRequestedWidthPx, safeMaxDim)
    var w = Double(max(minReqW, min(safeMaxDim, requestedWidthPx)))
    var h = w * aspect

    // 1. Clamp both width and height to maxDimensionPx while preserving aspect ratio
    let maxSide = max(w, h)
    if maxSide > Double(safeMaxDim) {
      let scale = Double(safeMaxDim) / maxSide
      w *= scale
      h *= scale
    }

    // 2. Clamp total pixel area to maxPixelArea while preserving aspect ratio
    let area = w * h
    if area > Double(safeMaxArea) {
      let scale = sqrt(Double(safeMaxArea) / area)
      w *= scale
      h *= scale
    }

    var finalW = max(1, min(safeMaxDim, Int(w.rounded())))
    var finalH = max(1, min(safeMaxDim, Int(h.rounded())))
    if Int64(finalW) * Int64(finalH) > Int64(safeMaxArea) {
      finalW = max(1, min(safeMaxDim, Int(floor(w))))
      finalH = max(1, min(safeMaxDim, Int(floor(h))))
    }
    while Int64(finalW) * Int64(finalH) > Int64(safeMaxArea) {
      if finalW >= finalH && finalW > 1 {
        finalW -= 1
      } else if finalH > 1 {
        finalH -= 1
      } else {
        break
      }
    }
    return (finalW, finalH)
  }

  internal func openPdfAsync(_ data: Data, result: @escaping FlutterResult) {
    guard !data.isEmpty else {
      result(["ok": false, "error": "无法解析 PDF 文档"])
      return
    }
    guard gbIsAllowedMacBridgePayloadSize(data.count, maxBytes: gbMacBridgeMaxPdfBytes) else {
      let maxMb = gbMacBridgeMaxPdfBytes / (1024 * 1024)
      result(["ok": false, "error": "PDF 文件过大（上限 \(maxMb) MiB）"])
      return
    }
    pdfQueue.async { [weak self] in
      autoreleasepool {
        guard let self = self else {
          DispatchQueue.main.async { result(["ok": false, "error": "bridge_unavailable"]) }
          return
        }
        guard let doc = PDFDocument(data: data), doc.pageCount > 0 else {
          DispatchQueue.main.async { result(["ok": false, "error": "无法解析 PDF 文档"]) }
          return
        }
        let docId = UUID().uuidString
        self.pdfCache.put(docId, value: doc)
        let totalPages = doc.pageCount
        let reportedPageCount = min(totalPages, gbMacPdfMaxReportedPages)
        var pages: [[String: Int]] = []
        pages.reserveCapacity(reportedPageCount)
        for i in 0..<reportedPageCount {
          let rawBounds = doc.page(at: i)?.bounds(for: .mediaBox) ?? gbMacPdfFallbackPageBox
          let dims = gbSafeMacPdfPageDimensions(rawBounds)
          pages.append([
            "width": dims.width,
            "height": dims.height,
          ])
        }
        let payload: [String: Any] = [
          "ok": true,
          "docId": docId,
          "pageCount": totalPages,
          "pages": pages,
        ]
        DispatchQueue.main.async { result(payload) }
      }
    }
  }

  internal func renderPdfPageAsync(args: [String: Any], result: @escaping FlutterResult) {
    guard let docId = args["docId"] as? String,
          let pageIdx = (args["pageIndex"] as? NSNumber)?.intValue else {
      result(nil)
      return
    }
    let requestedWidthPx = (args["widthPx"] as? NSNumber)?.intValue ?? 1200
    pdfQueue.async { [weak self] in
      autoreleasepool {
        guard let self = self,
              let doc = self.pdfCache.get(docId),
              pageIdx >= 0,
              pageIdx < doc.pageCount,
              let page = doc.page(at: pageIdx) else {
          DispatchQueue.main.async { result(nil) }
          return
        }
        let box = gbSanitizeMacPdfPageBox(page.bounds(for: .mediaBox))
        let (targetW, targetH) = Self.computeClampedPdfRenderSize(
          pageBounds: box,
          requestedWidthPx: requestedWidthPx
        )
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let cg = CGContext(
          data: nil,
          width: targetW,
          height: targetH,
          bitsPerComponent: 8,
          bytesPerRow: 0,
          space: colorSpace,
          bitmapInfo: bitmapInfo
        ) else {
          DispatchQueue.main.async { result(nil) }
          return
        }
        cg.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        cg.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
        let scaleX = CGFloat(targetW) / box.size.width
        let scaleY = CGFloat(targetH) / box.size.height
        cg.scaleBy(x: scaleX, y: scaleY)
        cg.translateBy(x: -box.minX, y: -box.minY)
        page.draw(with: .mediaBox, to: cg)
        guard let cgImage = cg.makeImage(),
              let png = Self.encodePngData(from: cgImage) else {
          DispatchQueue.main.async { result(nil) }
          return
        }
        let typed = FlutterStandardTypedData(bytes: png)
        DispatchQueue.main.async { result(typed) }
      }
    }
  }

  private func closePdfAsync(docId: String?, result: @escaping FlutterResult) {
    guard let docId = docId, !docId.isEmpty else {
      result(true)
      return
    }
    pdfQueue.async { [weak self] in
      self?.pdfCache.remove(docId)
      DispatchQueue.main.async { result(true) }
    }
  }

  // MARK: - LAN Scan, Bonjour (_grassbag._tcp), Mac Host Info & Local Mac DSH Discovery

  private func resolveDshHomeDir() -> URL {
    if let envHome = ProcessInfo.processInfo.environment["DSH_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !envHome.isEmpty {
      return URL(fileURLWithPath: envHome, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dsh", isDirectory: true)
  }

  private func sanitizeDshVersion(_ raw: String?) -> String {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return ""
    }
    let lower = trimmed.lowercased()
    if lower == "desktop" || lower == "unknown" || lower == "web" || lower == "gbridge" || lower == "lan-bridge" {
      return ""
    }
    return trimmed.rangeOfCharacter(from: .decimalDigits) != nil ? trimmed : ""
  }

  private func readLocalDshLanToken() -> String? {
    let tokenURL = resolveDshHomeDir().appendingPathComponent("gbridge-lan-token")
    guard let raw = try? String(contentsOf: tokenURL, encoding: .utf8) else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.count >= 8 ? trimmed : nil
  }

  private func readLocalCandidateTokens() -> [String] {
    var out: [String] = []
    func add(_ raw: String?) {
      guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), t.count >= 8 else { return }
      if !out.contains(t) { out.append(t) }
    }
    add(readLocalDshLanToken())
    let env = ProcessInfo.processInfo.environment
    add(env["GBRIDGE_LAN_TOKEN"])
    add(env["GBRIDGE_TOKEN"])
    add(vaultGet(key: "host_token_local"))
    // Also check profile-local gbridge-lan-token if present
    let profileToken = resolveDshHomeDir()
      .appendingPathComponent("profiles/desktop/gbridge-lan-token")
    if let raw = try? String(contentsOf: profileToken, encoding: .utf8) {
      add(raw)
    }
    return out
  }

  private func readLocalDshRuntimeInfo() -> [String: Any]? {
    let runtimeURL = resolveDshHomeDir().appendingPathComponent("gbridge-runtime.json")
    guard let data = try? Data(contentsOf: runtimeURL),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    return json
  }

  private func terminateTimedOutProcess(_ proc: Process, outputPipe: Pipe, graceSec: TimeInterval = 1.5) {
    try? outputPipe.fileHandleForReading.close()
    let pid = proc.processIdentifier
    if proc.isRunning {
      proc.terminate()
    }
    guard pid > 0 else { return }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + graceSec) {
      if proc.isRunning {
        _ = Darwin.kill(pid, SIGKILL)
      }
    }
  }

  private func runCommandSync(executable: String, arguments: [String], timeoutSec: TimeInterval = 0.75) -> String? {
    guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = arguments
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do {
      try proc.run()
      try? pipe.fileHandleForWriting.close()
    } catch {
      try? pipe.fileHandleForWriting.close()
      try? pipe.fileHandleForReading.close()
      return nil
    }
    let sem = DispatchSemaphore(value: 0)
    var data = Data()
    DispatchQueue.global(qos: .utility).async {
      data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
      proc.waitUntilExit()
      sem.signal()
    }
    if sem.wait(timeout: .now() + timeoutSec) == .timedOut {
      terminateTimedOutProcess(proc, outputPipe: pipe, graceSec: 1.5)
      return nil
    }
    try? pipe.fileHandleForReading.close()
    return String(data: data, encoding: .utf8)
  }

  private func detectMacCpuArch() -> (arch: String, display: String) {
    var sysinfo = utsname()
    uname(&sysinfo)
    let machine = withUnsafePointer(to: &sysinfo.machine) {
      $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
        String(cString: $0)
      }
    }
    if machine.contains("arm64") {
      return ("arm64", "Apple Silicon")
    }
    return (machine.isEmpty ? "x86_64" : machine, machine.contains("x86_64") ? "Intel" : machine)
  }

  private func detectInstalledNodeVersion() -> String? {
    hostInfoLock.lock()
    if nodeVersionProbed {
      let cached = cachedNodeVersion
      hostInfoLock.unlock()
      return cached
    }
    hostInfoLock.unlock()

    var candidates = [
      "/opt/homebrew/bin/node",
      "/usr/local/bin/node",
      "/usr/bin/node",
    ]
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
      for dir in pathEnv.split(separator: ":") {
        let p = "\(dir)/node"
        if !candidates.contains(p) { candidates.append(p) }
      }
    }
    let nvmDir = "\(home)/.nvm/versions/node"
    if let entries = try? FileManager.default.contentsOfDirectory(atPath: nvmDir) {
      for ver in entries.sorted().reversed() {
        candidates.append("\(nvmDir)/\(ver)/bin/node")
      }
    }
    let extraNodeDirs = [
      "\(home)/.volta/bin/node",
      "\(home)/.fnm/current/bin/node",
      "\(home)/.asdf/shims/node",
      "\(home)/.local/share/mise/shims/node",
    ]
    for p in extraNodeDirs where !candidates.contains(p) {
      candidates.append(p)
    }

    var detected: String?
    var detectedPath: String?
    for path in candidates {
      if let out = runCommandSync(executable: path, arguments: ["-v"], timeoutSec: 0.60) {
        let clean = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("v") && clean.count >= 2 {
          detected = clean
          detectedPath = path
          break
        }
      }
    }

    hostInfoLock.lock()
    cachedNodeVersion = detected
    cachedNodePath = detectedPath
    nodeVersionProbed = true
    hostInfoLock.unlock()
    return detected
  }

  private func detectInstalledNodeExecutable() -> String? {
    _ = detectInstalledNodeVersion()
    hostInfoLock.lock()
    let p = cachedNodePath
    hostInfoLock.unlock()
    return p
  }

  private func detectInstalledNpmExecutable() -> String? {
    let fm = FileManager.default
    var candidates: [String] = []
    if let nodePath = detectInstalledNodeExecutable() {
      let sibling = URL(fileURLWithPath: nodePath).deletingLastPathComponent().appendingPathComponent("npm").path
      candidates.append(sibling)
    }
    candidates.append(contentsOf: [
      "/opt/homebrew/bin/npm",
      "/usr/local/bin/npm",
      "/usr/bin/npm",
    ])
    for c in candidates where fm.isExecutableFile(atPath: c) {
      return c
    }
    return nil
  }

  private func detectInstalledDshDesktopVersion() -> String? {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let plistPaths = [
      "/Applications/DeepSeek Harness.app/Contents/Info.plist",
      "\(home)/Applications/DeepSeek Harness.app/Contents/Info.plist",
      "/Applications/DeepSeek.app/Contents/Info.plist",
    ]
    for path in plistPaths {
      guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
            let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
        continue
      }
      if let raw = plist["CFBundleShortVersionString"] as? String {
        let clean = sanitizeDshVersion(raw)
        if !clean.isEmpty { return clean }
      }
    }
    return nil
  }

  private func discoverLocalListeningDshPorts() -> (lanPorts: [Int], internalPorts: [Int], dshProcessRunning: Bool) {
    guard let out = runCommandSync(
      executable: "/usr/sbin/lsof",
      arguments: ["-nP", "-a", "-iTCP", "-sTCP:LISTEN"],
      timeoutSec: 0.85
    ) else {
      return ([], [], false)
    }
    var lanPorts: [Int] = []
    var internalPorts: [Int] = []
    var dshRunning = false
    for line in out.components(separatedBy: .newlines) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      guard !trimmed.isEmpty, !trimmed.hasPrefix("COMMAND") else { continue }
      let lower = trimmed.lowercased()
      let isDeepSeek = lower.hasPrefix("deepseek") || lower.hasPrefix("dsh")
      let isNode = lower.hasPrefix("node") || lower.hasPrefix("electron")
      guard isDeepSeek || isNode else { continue }
      if isDeepSeek { dshRunning = true }
      // Parse last TCP endpoint token before "(LISTEN)", e.g. "*:3081" or "127.0.0.1:56885" or "[::1]:3080"
      let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
      guard parts.count >= 9 else { continue }
      var endpointToken = String(parts[parts.count - 1])
      if endpointToken == "(LISTEN)" && parts.count >= 10 {
        endpointToken = String(parts[parts.count - 2])
      }
      guard let colonIdx = endpointToken.lastIndex(of: ":") else { continue }
      let portStr = String(endpointToken[endpointToken.index(after: colonIdx)...])
      guard let port = Int(portStr), port > 0, port <= 65535 else { continue }
      let hostPart = String(endpointToken[..<colonIdx])
      let isWildcard = hostPart == "*" || hostPart == "0.0.0.0" || hostPart == "[::]"
      let isLoopback = hostPart == "127.0.0.1" || hostPart == "[::1]" || hostPart == "localhost"
      guard isWildcard || isLoopback else { continue }
      if isDeepSeek {
        if isWildcard || (port >= 3080 && port <= 3099) {
          if !lanPorts.contains(port) { lanPorts.append(port) }
        } else {
          if !internalPorts.contains(port) { internalPorts.append(port) }
        }
      } else if isNode && (port >= 3080 && port <= 3099) {
        if !lanPorts.contains(port) { lanPorts.append(port) }
      }
    }
    return (lanPorts, internalPorts, dshRunning)
  }

  private func collectMacHostInfo(dshProcessRunningOverride: Bool? = nil) -> [String: Any] {
    let osVer = ProcessInfo.processInfo.operatingSystemVersion
    let osLabel = osVer.patchVersion > 0
      ? "macOS \(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
      : "macOS \(osVer.majorVersion).\(osVer.minorVersion)"
    let (archRaw, archDisplay) = detectMacCpuArch()
    let nodeVer = detectInstalledNodeVersion()
    let dshAppVer = detectInstalledDshDesktopVersion() ?? ""
    let hostEnv: String
    if let nv = nodeVer, !nv.isEmpty {
      let cleanNode = nv.hasPrefix("v") ? "Node \(nv.dropFirst())" : "Node \(nv)"
      hostEnv = "\(osLabel) (\(archDisplay)) · \(cleanNode)"
    } else {
      hostEnv = "\(osLabel) (\(archDisplay) · \(archRaw))"
    }
    let hasDshProcess: Bool
    if let explicit = dshProcessRunningOverride {
      hasDshProcess = explicit
    } else {
      hasDshProcess = NSWorkspace.shared.runningApplications.contains { app in
        let name = (app.localizedName ?? "").lowercased()
        let bid = (app.bundleIdentifier ?? "").lowercased()
        return name.contains("deepseek") || bid.contains("deepseek") || bid.contains("dsh")
      }
    }
    return [
      "platform": "darwin",
      "osVersion": osLabel,
      "arch": archRaw,
      "archDisplay": archDisplay,
      "nodeVersion": nodeVer ?? "",
      "hostEnv": hostEnv,
      "dshAppVersion": dshAppVer,
      "dshInstalled": !dshAppVer.isEmpty,
      "dshProcessRunning": hasDshProcess,
      "tokenFilePresent": readLocalDshLanToken() != nil,
      "hostName": Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
    ]
  }

  private func discoverBonjourServicesSync(timeoutSec: TimeInterval = 0.65) -> [(host: String, port: Int, name: String)] {
    guard !Thread.isMainThread else { return [] }
    final class Collector: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
      let lock = NSLock()
      var resolving: [NetService] = []
      var results: [(host: String, port: Int, name: String)] = []

      func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        lock.lock()
        resolving.append(service)
        lock.unlock()
        service.delegate = self
        service.resolve(withTimeout: 0.5)
      }

      func netServiceDidResolveAddress(_ sender: NetService) {
        let port = sender.port
        guard port > 0 else { return }
        var resolvedIp: String?
        if let addrs = sender.addresses {
          for data in addrs {
            data.withUnsafeBytes { rawBuf in
              guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return }
              if base.pointee.sa_family == UInt8(AF_INET) {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(base, socklen_t(base.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                  let ip = String(cString: hostBuf)
                  if !ip.hasPrefix("169.254.") {
                    resolvedIp = ip
                  }
                }
              }
            }
            if resolvedIp != nil { break }
          }
        }
        let targetHost = resolvedIp ?? sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
        guard !targetHost.isEmpty else { return }
        lock.lock()
        if !results.contains(where: { $0.host == targetHost && $0.port == port }) {
          results.append((host: targetHost, port: port, name: sender.name))
        }
        lock.unlock()
      }
    }

    let collector = Collector()
    let doneSem = DispatchSemaphore(value: 0)
    DispatchQueue.main.async {
      let browser = NetServiceBrowser()
      browser.delegate = collector
      browser.searchForServices(ofType: "_grassbag._tcp.", inDomain: "local.")
      DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec) {
        browser.stop()
        collector.lock.lock()
        for s in collector.resolving { s.stop() }
        collector.resolving.removeAll()
        collector.lock.unlock()
        doneSem.signal()
      }
    }
    _ = doneSem.wait(timeout: .now() + timeoutSec + 0.35)
    collector.lock.lock()
    let out = collector.results
    collector.lock.unlock()
    return out
  }

  private func getLocalIPv4Addresses() -> [String] {
    var addresses: [String] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return [] }
    defer { freeifaddrs(ifaddr) }
    var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
    while let cur = ptr {
      let flags = Int32(cur.pointee.ifa_flags)
      if (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
         (flags & IFF_LOOPBACK) == 0,
         let addr = cur.pointee.ifa_addr,
         addr.pointee.sa_family == UInt8(AF_INET) {
        var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
          let ip = String(cString: hostname)
          if !ip.hasPrefix("169.254.") && !addresses.contains(ip) {
            addresses.append(ip)
          }
        }
      }
      ptr = cur.pointee.ifa_next
    }
    return addresses
  }

  private func parseSseProbeJson(_ data: Data?) -> [String: Any]? {
    guard let data = data, let text = String(data: data, encoding: .utf8) else { return nil }
    for rawLine in text.components(separatedBy: .newlines) {
      let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      guard trimmed.hasPrefix("data:") else { continue }
      let jsonStr = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
      if let jsonData = jsonStr.data(using: .utf8),
         let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
        return obj
      }
    }
    return nil
  }

  internal func probeEndpointSync(
    host: String,
    port: Int,
    session: URLSession,
    candidateTokens: [String] = [],
    candidateCookie: String? = nil
  ) -> [String: Any]? {
    let isLoopback = host == "127.0.0.1" || host == "localhost"
    var probeMeta: [String: Any]?
    var latencyMs = 0

    // 1. Unauthenticated DSH / dsh-gbridge discovery probe (`/plugins/events?probe=1`)
    if let probeURL = URL(string: "http://\(host):\(port)/plugins/events?probe=1") {
      var pReq = URLRequest(url: probeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.45)
      pReq.httpMethod = "GET"
      let probeResp = gbPerformSyncHttpProbe(session: session, request: pReq, waitTimeout: 0.55)
      if !probeResp.timedOut,
         probeResp.statusCode == 200,
         let parsed = self.parseSseProbeJson(probeResp.data) {
        probeMeta = parsed
        latencyMs = max(1, probeResp.latencyMs)
      }
    }

    // 2. Verify `/gbridge/v1/capabilities` (testing each candidate token + saved cookie when available on local Mac)
    if let capsURL = URL(string: "http://\(host):\(port)/gbridge/v1/capabilities") {
      var authAttempts: [(token: String?, cookie: String?)] = []
      for tok in candidateTokens where !tok.isEmpty {
        authAttempts.append((token: tok, cookie: nil))
      }
      if let ck = candidateCookie?.trimmingCharacters(in: .whitespacesAndNewlines), !ck.isEmpty {
        authAttempts.append((token: nil, cookie: ck))
      }
      if authAttempts.isEmpty {
        authAttempts.append((token: nil, cookie: nil))
      }

      var lastUnauthorizedHit: [String: Any]?
      for attempt in authAttempts {
        var req = URLRequest(url: capsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.55)
        req.httpMethod = "GET"
        if let tok = attempt.token, !tok.isEmpty {
          req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }
        if let ck = attempt.cookie, !ck.isEmpty {
          req.setValue(ck, forHTTPHeaderField: "Cookie")
        }
        let capsResp = gbPerformSyncHttpProbe(session: session, request: req, waitTimeout: 0.65)
        let statusCode = capsResp.timedOut ? 0 : capsResp.statusCode
        let respData = capsResp.timedOut ? nil : capsResp.data
        let ms = max(1, capsResp.latencyMs)
        if statusCode == 200 || statusCode == 401 || statusCode == 403 {
          var dshVer = ""
          var bridgeVer = (probeMeta?["bridgeVersion"] as? String) ?? ""
          let surfaceRaw = (probeMeta?["surface"] as? String) ?? (port == 3081 ? "desktop" : "gbridge")
          let hostNameRaw = (probeMeta?["hostName"] as? String) ?? ""
          if let graph = probeMeta?["graph"] as? [String: Any],
             let release = graph["release"] as? [String: Any],
             let ver = release["version"] as? String {
            dshVer = self.sanitizeDshVersion(ver)
          }
          if let data = respData,
             let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let v = self.sanitizeDshVersion(json["dshVersion"] as? String)
            if !v.isEmpty { dshVer = v }
            if let bv = json["bridgeVersion"] as? String, !bv.isEmpty { bridgeVer = bv }
          }
          let tokenAuthorized = statusCode == 200 && (attempt.token?.isEmpty == false)
          let cookieAuthorized = statusCode == 200 && (attempt.cookie?.isEmpty == false)
          let requiresAuth = statusCode == 401 || statusCode == 403
          let defaultName: String
          if isLoopback {
            defaultName = surfaceRaw == "desktop" ? "本机 DSH Desktop" : "本机 Mac (DSH)"
          } else if !hostNameRaw.isEmpty {
            let cleanHost = hostNameRaw.replacingOccurrences(of: ".local", with: "")
            defaultName = "\(cleanHost) (:\(port))"
          } else {
            defaultName = "DSH (\(host):\(port))"
          }
          var map: [String: Any] = [
            "name": defaultName,
            "address": "http://\(host):\(port)",
            "port": port,
            "latencyMs": latencyMs > 0 ? min(ms, latencyMs) : ms,
            "isDsh": true,
            "hasGbridge": true,
            "requiresAuth": requiresAuth,
            "tokenValid": tokenAuthorized,
            "cookieValid": cookieAuthorized,
            "surface": surfaceRaw == "desktop" ? "lan-bridge" : surfaceRaw,
            "hostName": hostNameRaw,
            "bridgeVersion": bridgeVer,
            "dshVersion": dshVer,
          ]
          if tokenAuthorized, let tok = attempt.token {
            map["token"] = tok
          }
          if cookieAuthorized, let ck = attempt.cookie {
            map["cookie"] = ck
          }
          if statusCode == 200 {
            return map
          }
          lastUnauthorizedHit = map
        } else {
          // Non-gbridge endpoint (e.g. 404 or refused); stop retrying additional tokens on this port
          break
        }
      }
      if let unauth = lastUnauthorizedHit {
        return unauth
      }
    }

    // 3. If `/plugins/events?probe=1` answered with valid DSH metadata, return it even if `/gbridge/v1/capabilities` missed
    if let meta = probeMeta {
      let hasGbridge = (meta["hasGbridge"] as? Bool) ?? false
      let surfaceRaw = (meta["surface"] as? String) ?? (hasGbridge ? "lan-bridge" : "vanilla")
      let hostNameRaw = (meta["hostName"] as? String) ?? ""
      let bridgeVer = (meta["bridgeVersion"] as? String) ?? ""
      var dshVer = ""
      if let graph = meta["graph"] as? [String: Any],
         let release = graph["release"] as? [String: Any],
         let ver = release["version"] as? String {
        dshVer = sanitizeDshVersion(ver)
      }
      return [
        "name": isLoopback
          ? (surfaceRaw == "desktop" ? "本机 DSH Desktop" : "本机 Mac (DSH)")
          : (hostNameRaw.isEmpty ? "DSH (\(host):\(port))" : "\(hostNameRaw.replacingOccurrences(of: ".local", with: "")) (:\(port))"),
        "address": "http://\(host):\(port)",
        "port": port,
        "latencyMs": max(1, latencyMs),
        "isDsh": true,
        "hasGbridge": hasGbridge,
        "requiresAuth": (meta["requiresAuth"] as? Bool) ?? true,
        "tokenValid": false,
        "cookieValid": false,
        "surface": surfaceRaw == "desktop" ? "lan-bridge" : surfaceRaw,
        "hostName": hostNameRaw,
        "bridgeVersion": bridgeVer,
        "dshVersion": dshVer,
      ]
    }

    // 4. Fallback: vanilla `dsh web` `/api/health`
    guard let healthURL = URL(string: "http://\(host):\(port)/api/health") else { return nil }
    var hReq = URLRequest(url: healthURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.50)
    hReq.httpMethod = "GET"
    let healthResp = gbPerformSyncHttpProbe(session: session, request: hReq, waitTimeout: 0.60)
    if !healthResp.timedOut,
       healthResp.statusCode == 200 || healthResp.statusCode == 401 || healthResp.statusCode == 403 {
      return [
        "name": isLoopback ? "本机 Mac (dsh web)" : "dsh web (\(host):\(port))",
        "address": "http://\(host):\(port)",
        "port": port,
        "latencyMs": max(1, healthResp.latencyMs),
        "isDsh": true,
        "hasGbridge": false,
        "requiresAuth": healthResp.statusCode == 401 || healthResp.statusCode == 403,
        "tokenValid": false,
        "cookieValid": false,
        "surface": "vanilla",
      ]
    }
    return nil
  }

  private func rankLocalDshHit(_ hit: [String: Any]) -> Int {
    let hasGbridge = (hit["hasGbridge"] as? Bool) == true
    let tokenValid = (hit["tokenValid"] as? Bool) == true
    let cookieValid = (hit["cookieValid"] as? Bool) == true
    let requiresAuth = (hit["requiresAuth"] as? Bool) ?? true
    let surface = (hit["surface"] as? String) ?? ""
    if hasGbridge && (tokenValid || cookieValid || !requiresAuth) { return 100 }
    if !requiresAuth { return 80 }
    if hasGbridge && surface == "lan-bridge" { return 60 }
    if hasGbridge { return 50 }
    return 20
  }

  private func scanLanHosts(port: Int, result: @escaping FlutterResult) {
    DispatchQueue.global(qos: .userInitiated).async {
      let session = gbMakeDirectNoRedirectURLSession(
        timeoutIntervalForRequest: 0.55,
        timeoutIntervalForResource: 0.65,
        httpMaximumConnectionsPerHost: 4
      )
      defer { session.invalidateAndCancel() }

      let localTokens = self.readLocalCandidateTokens()
      let localCookie = self.vaultGet(key: "host_cookie_local")
      let localIps = self.getLocalIPv4Addresses()
      let bonjourHits = self.discoverBonjourServicesSync(timeoutSec: 0.60)
      let liveLocal = self.discoverLocalListeningDshPorts()

      let ports = Array(Set([port, 3081, 3080] + liveLocal.lanPorts)).sorted()
      var targets: [(String, Int)] = ports.map { ("127.0.0.1", $0) }
      if let rtPort = (self.readLocalDshRuntimeInfo()?["port"] as? NSNumber)?.intValue,
         rtPort > 0,
         !targets.contains(where: { $0.0 == "127.0.0.1" && $0.1 == rtPort }) {
        targets.insert(("127.0.0.1", rtPort), at: 0)
      }
      for b in bonjourHits {
        if !targets.contains(where: { $0.0 == b.host && $0.1 == b.port }) {
          targets.insert((b.host, b.port), at: 0)
        }
      }
      for ip in localIps.prefix(2) {
        let parts = ip.split(separator: ".")
        guard parts.count == 4, parts[0] == "192" || parts[0] == "10" || parts[0] == "172" else { continue }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
        for hostOctet in 1...254 {
          let candidate = "\(prefix).\(hostOctet)"
          if localIps.contains(candidate) { continue }
          for p in [port, 3081, 3080] {
            targets.append((candidate, p))
          }
        }
      }

      let lock = NSLock()
      var discovered: [[String: Any]] = []
      var seenAddresses = Set<String>()
      let queue = OperationQueue()
      queue.maxConcurrentOperationCount = 48
      for (h, p) in targets {
        queue.addOperation {
          let isSelf = (h == "127.0.0.1" || localIps.contains(h))
          if let hit = self.probeEndpointSync(
            host: h,
            port: p,
            session: session,
            candidateTokens: isSelf ? localTokens : [],
            candidateCookie: isSelf ? localCookie : nil
          ),
             let addr = hit["address"] as? String {
            lock.lock()
            if seenAddresses.insert(addr).inserted {
              discovered.append(hit)
            }
            lock.unlock()
          }
        }
      }
      queue.waitUntilAllOperationsAreFinished()
      discovered.sort { (($0["latencyMs"] as? Int) ?? 999) < (($1["latencyMs"] as? Int) ?? 999) }
      DispatchQueue.main.async { result(discovered) }
    }
  }

  private func discoverLocalMacDsh(result: @escaping FlutterResult) {
    DispatchQueue.global(qos: .userInitiated).async {
      let session = gbMakeDirectNoRedirectURLSession(
        timeoutIntervalForRequest: 0.55,
        timeoutIntervalForResource: 0.65
      )
      defer { session.invalidateAndCancel() }

      let catalog = self.collectMacDshCoreCatalog()
      let configuredMode = self.readConfiguredMacDshEngineMode()

      // Priority 0: If GrassBag's own zero-config managed DSH core is already running, return it immediately!
      self.managedEngineLock.lock()
      let mState = self.managedEngineState
      let mUrl = self.managedBridgeUrl
      let mToken = self.managedBridgeToken
      let mDshVer = self.managedDshVersion
      let mBridgeVer = self.managedBridgeVersion
      let mCore = self.managedActiveCore
      let mProfile = self.managedActiveProfile
      let mRunning = (self.managedProcess?.isRunning == true) && mState == "running" && !mUrl.isEmpty
      self.managedEngineLock.unlock()

      if mRunning {
        let hostInfo = self.collectMacHostInfo(dshProcessRunningOverride: true)
        let parsedPort = URL(string: mUrl)?.port ?? 0
        let coreTitle = mCore == "cli" ? "本机 DSH 命令行核心" : "本机 DSH Desktop 核心"
        DispatchQueue.main.async {
          result([
            "found": true,
            "managedByGrassBag": true,
            "address": mUrl,
            "port": parsedPort,
            "name": coreTitle,
            "hasGbridge": true,
            "requiresAuth": false,
            "tokenValid": true,
            "cookieValid": false,
            "token": mToken,
            "surface": "webServer",
            "hostName": hostInfo["hostName"] ?? "",
            "bridgeVersion": mBridgeVer,
            "dshVersion": mDshVer,
            "activeCore": mCore,
            "activeProfile": mProfile,
            "configuredMode": configuredMode,
            "hostEnv": hostInfo["hostEnv"] ?? "",
            "osVersion": hostInfo["osVersion"] ?? "",
            "arch": hostInfo["arch"] ?? "",
            "nodeVersion": hostInfo["nodeVersion"] ?? "",
            "dshAppVersion": hostInfo["dshAppVersion"] ?? "",
            "dshInstalled": (catalog["anyHealthy"] as? Bool) ?? (hostInfo["dshInstalled"] as? Bool) ?? false,
            "dshProcessRunning": true,
            "tokenFilePresent": hostInfo["tokenFilePresent"] ?? false,
            "catalog": catalog,
          ])
        }
        return
      }

      let runtimeInfo = self.readLocalDshRuntimeInfo()
      let localTokens = self.readLocalCandidateTokens()
      let localCookie = self.vaultGet(key: "host_cookie_local")
      let livePorts = self.discoverLocalListeningDshPorts()
      let hostInfo = self.collectMacHostInfo(dshProcessRunningOverride: livePorts.dshProcessRunning ? true : nil)
      let anyHealthyCore = (catalog["anyHealthy"] as? Bool) == true

      // When user explicitly pinned managed Desktop/CLI mode, skip external port/Bonjour scanning
      // so GrassBag boots the requested managed core immediately without artificial discovery delay.
      let skipExternalProbe = (configuredMode == "desktop" || configuredMode == "cli") && anyHealthyCore

      var candidatePorts: [Int] = []
      func appendPort(_ p: Int) {
        if p > 0 && p <= 65535 && !candidatePorts.contains(p) {
          candidatePorts.append(p)
        }
      }
      if !skipExternalProbe {
        if let rtPort = (runtimeInfo?["port"] as? NSNumber)?.intValue {
          appendPort(rtPort)
        }
        for p in livePorts.lanPorts { appendPort(p) }
        // In `auto` mode with a healthy managed core ready to boot, only probe active listening ports
        // plus standard 3081/3080 so we fall through to zero-config managed boot in <100ms instead of
        // waiting on 10 closed ports + Bonjour timeout.
        if configuredMode == "external" || !anyHealthyCore {
          for p in [3081, 3080, 3082, 3083, 3084, 3085, 3086, 3087, 3088, 3089] {
            appendPort(p)
          }
        } else {
          for p in [3081, 3080] {
            appendPort(p)
          }
        }
      }

      var bestHit: [String: Any]?
      var bestRank = -1
      func consider(_ hit: [String: Any]) {
        let rank = self.rankLocalDshHit(hit)
        if rank > bestRank {
          bestRank = rank
          bestHit = hit
        }
      }

      for port in candidatePorts {
        if let hit = self.probeEndpointSync(
          host: "127.0.0.1",
          port: port,
          session: session,
          candidateTokens: localTokens,
          candidateCookie: localCookie
        ) {
          consider(hit)
          if bestRank >= 100 { break }
        }
      }

      // Only spend 550ms on Bonjour `_grassbag._tcp.` when explicitly connecting to external instances
      // or when no local managed core is available to auto-boot.
      if !skipExternalProbe && bestRank < 100 && (configuredMode == "external" || !anyHealthyCore) {
        let localIps = Set(self.getLocalIPv4Addresses() + ["127.0.0.1"])
        for svc in self.discoverBonjourServicesSync(timeoutSec: 0.55) {
          if localIps.contains(svc.host) || svc.host.hasSuffix(".local") {
            if !candidatePorts.contains(svc.port),
               let hit = self.probeEndpointSync(
                 host: "127.0.0.1",
                 port: svc.port,
                 session: session,
                 candidateTokens: localTokens,
                 candidateCookie: localCookie
               ) {
              consider(hit)
              if bestRank >= 100 { break }
            }
          }
        }
      }

      // Enrich real DSH version if the LAN bridge probe didn't return a semver string
      var resolvedDshVer = self.sanitizeDshVersion(bestHit?["dshVersion"] as? String)
      if resolvedDshVer.isEmpty {
        resolvedDshVer = self.sanitizeDshVersion(runtimeInfo?["dshVersion"] as? String)
      }
      if resolvedDshVer.isEmpty {
        for internalPort in livePorts.internalPorts {
          if let probeURL = URL(string: "http://127.0.0.1:\(internalPort)/plugins/events?probe=1") {
            var pReq = URLRequest(url: probeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.40)
            pReq.httpMethod = "GET"
            let verResp = gbPerformSyncHttpProbe(session: session, request: pReq, waitTimeout: 0.50)
            if !verResp.timedOut,
               verResp.statusCode == 200,
               let meta = self.parseSseProbeJson(verResp.data),
               let graph = meta["graph"] as? [String: Any],
               let release = graph["release"] as? [String: Any],
               let ver = release["version"] as? String {
              let foundVer = self.sanitizeDshVersion(ver)
              if !foundVer.isEmpty {
                resolvedDshVer = foundVer
                break
              }
            }
          }
        }
      }
      if resolvedDshVer.isEmpty, let appVer = hostInfo["dshAppVersion"] as? String {
        resolvedDshVer = self.sanitizeDshVersion(appVer)
      }

      DispatchQueue.main.async {
        if let hit = bestHit {
          var out: [String: Any] = [
            "found": true,
            "managedByGrassBag": false,
            "address": hit["address"] ?? "http://127.0.0.1:3081",
            "port": hit["port"] ?? 3081,
            "name": hit["name"] ?? "本机 DSH Desktop",
            "hasGbridge": hit["hasGbridge"] ?? false,
            "requiresAuth": hit["requiresAuth"] ?? true,
            "tokenValid": hit["tokenValid"] ?? false,
            "cookieValid": hit["cookieValid"] ?? false,
            "surface": hit["surface"] ?? "gbridge",
            "hostName": hit["hostName"] ?? (hostInfo["hostName"] ?? ""),
            "bridgeVersion": hit["bridgeVersion"] ?? "",
            "dshVersion": resolvedDshVer,
            "configuredMode": configuredMode,
            "hostEnv": hostInfo["hostEnv"] ?? "",
            "osVersion": hostInfo["osVersion"] ?? "",
            "arch": hostInfo["arch"] ?? "",
            "nodeVersion": hostInfo["nodeVersion"] ?? "",
            "dshAppVersion": hostInfo["dshAppVersion"] ?? "",
            "dshInstalled": (catalog["anyHealthy"] as? Bool) ?? (hostInfo["dshInstalled"] as? Bool) ?? false,
            "dshProcessRunning": hostInfo["dshProcessRunning"] ?? false,
            "tokenFilePresent": hostInfo["tokenFilePresent"] ?? false,
            "catalog": catalog,
          ]
          if let tok = hit["token"] as? String, !tok.isEmpty {
            out["token"] = tok
          }
          if let ck = hit["cookie"] as? String, !ck.isEmpty {
            out["cookie"] = ck
          }
          result(out)
        } else {
          result([
            "found": false,
            "managedByGrassBag": false,
            "dshVersion": resolvedDshVer,
            "configuredMode": configuredMode,
            "hostEnv": hostInfo["hostEnv"] ?? "",
            "osVersion": hostInfo["osVersion"] ?? "",
            "arch": hostInfo["arch"] ?? "",
            "nodeVersion": hostInfo["nodeVersion"] ?? "",
            "dshAppVersion": hostInfo["dshAppVersion"] ?? "",
            "dshInstalled": (catalog["anyHealthy"] as? Bool) ?? (hostInfo["dshInstalled"] as? Bool) ?? false,
            "dshProcessRunning": hostInfo["dshProcessRunning"] ?? false,
            "tokenFilePresent": hostInfo["tokenFilePresent"] ?? false,
            "catalog": catalog,
          ])
        }
      }
    }
  }

  // MARK: - Managed Local macOS DSH Core Engine (Desktop & CLI Zero-Config Controller)

  private struct DetectedDesktopCore {
    let installed: Bool
    let healthy: Bool
    let appPath: String
    let executablePath: String
    let resourcesPath: String
    let version: String
    let profileReady: Bool
    let error: String
  }

  private struct DetectedCliCore {
    let installed: Bool
    let healthy: Bool
    let binPath: String
    let resolvedBinPath: String
    let nodePath: String
    let version: String
    let error: String
  }

  private func readConfiguredMacDshEngineMode() -> String {
    let raw = (UserDefaults.standard.string(forKey: Self.kMacDshEngineModeKey) ?? "auto")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    switch raw {
    case "desktop", "cli", "external", "auto":
      return raw
    default:
      return "auto"
    }
  }

  private func saveConfiguredMacDshEngineMode(_ mode: String) -> String {
    let clean = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let normalized: String
    switch clean {
    case "desktop", "cli", "external":
      normalized = clean
    default:
      normalized = "auto"
    }
    UserDefaults.standard.set(normalized, forKey: Self.kMacDshEngineModeKey)
    return normalized
  }

  private func appendManagedLog(_ line: String) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    managedEngineLock.lock()
    managedLogs.append(trimmed)
    if managedLogs.count > 250 {
      managedLogs.removeFirst(managedLogs.count - 250)
    }
    managedEngineLock.unlock()
  }

  private func generateSecureRandomHex(byteCount: Int = 24) -> String {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  private func buildEnrichedMacPath() -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    var parts = [
      "/opt/homebrew/bin",
      "/opt/homebrew/sbin",
      "/usr/local/bin",
      "/usr/bin",
      "/bin",
      "/usr/sbin",
      "/sbin",
      "\(home)/.volta/bin",
      "\(home)/.local/bin",
      "\(home)/.npm-global/bin",
      "\(home)/.local/share/pnpm",
    ]
    if let nodePath = detectInstalledNodeExecutable() {
      let nodeDir = URL(fileURLWithPath: nodePath).deletingLastPathComponent().path
      if !parts.contains(nodeDir) {
        parts.insert(nodeDir, at: 0)
      }
    }
    if let existing = ProcessInfo.processInfo.environment["PATH"] {
      for dir in existing.split(separator: ":") {
        let s = String(dir)
        if !s.isEmpty && !parts.contains(s) {
          parts.append(s)
        }
      }
    }
    return parts.joined(separator: ":")
  }

  private func resolveBundledGbridgePaths() -> (gbridgeEntry: String, launcherScript: String)? {
    let fm = FileManager.default
    var candidateRoots: [URL] = []

    if let envDir = ProcessInfo.processInfo.environment["GRASSBAG_GBRIDGE_DIR"], !envDir.isEmpty {
      candidateRoots.append(URL(fileURLWithPath: envDir, isDirectory: true))
    }
    if let resURL = Bundle.main.resourceURL {
      candidateRoots.append(resURL.appendingPathComponent("dsh-gbridge", isDirectory: true))
    }
    // Walk up from `.app` bundle (covers `flutter run -d macos` inside `app/build/macos/...`)
    var cursor = Bundle.main.bundleURL
    for _ in 0..<8 {
      let pkgCand = cursor.appendingPathComponent("packages/dsh-gbridge", isDirectory: true)
      candidateRoots.append(pkgCand)
      let parent = cursor.deletingLastPathComponent()
      if parent.path == cursor.path { break }
      cursor = parent
    }

    for root in candidateRoots {
      let entry = root.appendingPathComponent("lib/index.js").path
      let launcher = root.appendingPathComponent("scripts/mac-dsh-host.mjs").path
      if fm.fileExists(atPath: entry) && fm.fileExists(atPath: launcher) {
        return (entry, launcher)
      }
    }
    return nil
  }

  private func detectMacDesktopCore() -> DetectedDesktopCore {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let appCandidates = [
      "/Applications/DeepSeek Harness.app",
      "\(home)/Applications/DeepSeek Harness.app",
      "/Applications/DeepSeek.app",
      "\(home)/Applications/DeepSeek.app",
    ]
    let desktopProfilePkg = resolveDshHomeDir()
      .appendingPathComponent("profiles/desktop/package.json")
      .path
    let profileReady = fm.fileExists(atPath: desktopProfilePkg)

    for appPath in appCandidates {
      guard fm.fileExists(atPath: appPath) else { continue }
      let plistPath = "\(appPath)/Contents/Info.plist"
      var version = ""
      var execName = "DeepSeek Harness"
      if let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
         let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
        if let rawVer = plist["CFBundleShortVersionString"] as? String {
          version = sanitizeDshVersion(rawVer)
        }
        if let rawExec = plist["CFBundleExecutable"] as? String, !rawExec.isEmpty {
          execName = rawExec
        }
      }
      let execPath = "\(appPath)/Contents/MacOS/\(execName)"
      let resourcesPath = "\(appPath)/Contents/Resources"
      let asarPath = "\(resourcesPath)/app.asar"
      let healthy = fm.isExecutableFile(atPath: execPath) && fm.fileExists(atPath: asarPath)
      return DetectedDesktopCore(
        installed: true,
        healthy: healthy,
        appPath: appPath,
        executablePath: execPath,
        resourcesPath: resourcesPath,
        version: version,
        profileReady: profileReady,
        error: healthy ? "" : "DeepSeek Harness.app 缺少内置运行资源（app.asar）"
      )
    }
    return DetectedDesktopCore(
      installed: false,
      healthy: false,
      appPath: "",
      executablePath: "",
      resourcesPath: "",
      version: "",
      profileReady: profileReady,
      error: ""
    )
  }

  private func detectMacCliCore() -> DetectedCliCore {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser.path
    let nodePath = detectInstalledNodeExecutable() ?? ""

    var candidates = [
      "/opt/homebrew/bin/dsh",
      "/usr/local/bin/dsh",
      "\(home)/.npm-global/bin/dsh",
      "\(home)/.local/share/pnpm/dsh",
      "\(home)/.volta/bin/dsh",
      "\(home)/.fnm/current/bin/dsh",
      "\(home)/.asdf/shims/dsh",
      "\(home)/.local/share/mise/shims/dsh",
    ]
    let nvmDir = "\(home)/.nvm/versions/node"
    if let entries = try? fm.contentsOfDirectory(atPath: nvmDir) {
      for ver in entries.sorted().reversed() {
        candidates.append("\(nvmDir)/\(ver)/bin/dsh")
      }
    }
    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
      for dir in pathEnv.split(separator: ":") {
        let p = "\(dir)/dsh"
        if !candidates.contains(p) { candidates.append(p) }
      }
    }

    var firstBroken: DetectedCliCore?

    for cand in candidates {
      guard fm.isExecutableFile(atPath: cand) else { continue }
      let resolved = URL(fileURLWithPath: cand).resolvingSymlinksInPath().path
      let libDir = URL(fileURLWithPath: resolved).deletingLastPathComponent()
      let pkgJson = libDir.deletingLastPathComponent().appendingPathComponent("package.json")
      var ver = ""
      if let data = try? Data(contentsOf: pkgJson),
         let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
         let raw = obj["version"] as? String {
        ver = sanitizeDshVersion(raw)
      }
      if ver.isEmpty, let out = runCommandSync(executable: cand, arguments: ["--version"], timeoutSec: 0.70) {
        ver = sanitizeDshVersion(out)
      }

      // Fast integrity check: verify relative `./profile-boot-*.js` chunk imported by `bin.js` exists!
      var healthErr = ""
      if nodePath.isEmpty {
        healthErr = "未检测到本机 Node.js，无法启动 DSH 命令行核心"
      } else if let binSrc = try? String(contentsOfFile: resolved, encoding: .utf8),
                let regex = try? NSRegularExpression(pattern: #"\./profile-boot-[A-Za-z0-9_-]+\.js"#),
                let match = regex.firstMatch(in: binSrc, range: NSRange(binSrc.startIndex..., in: binSrc)),
                let range = Range(match.range, in: binSrc) {
        let relChunk = String(binSrc[range]).replacingOccurrences(of: "./", with: "")
        let chunkPath = libDir.appendingPathComponent(relChunk).path
        if !fm.fileExists(atPath: chunkPath) {
          healthErr = "CLI 文件不完整（缺少 \(relChunk)，可能是旧版第三方补丁导致），可点击一键重装修复"
        }
      }

      let found = DetectedCliCore(
        installed: true,
        healthy: healthErr.isEmpty,
        binPath: cand,
        resolvedBinPath: resolved,
        nodePath: nodePath,
        version: ver,
        error: healthErr
      )
      if found.healthy {
        return found
      }
      if firstBroken == nil {
        firstBroken = found
      }
    }

    if let broken = firstBroken {
      return broken
    }
    return DetectedCliCore(
      installed: false,
      healthy: false,
      binPath: "",
      resolvedBinPath: "",
      nodePath: nodePath,
      version: "",
      error: ""
    )
  }

  private func collectMacDshCoreCatalog() -> [String: Any] {
    let desktop = detectMacDesktopCore()
    let cli = detectMacCliCore()
    let configured = readConfiguredMacDshEngineMode()
    let npmPath = detectInstalledNpmExecutable() ?? ""
    let hasBundledBridge = resolveBundledGbridgePaths() != nil

    managedEngineLock.lock()
    let activeCore = managedActiveCore
    let activeProfile = managedActiveProfile
    let state = managedEngineState
    let err = managedEngineError ?? ""
    let url = managedBridgeUrl
    let dshVer = managedDshVersion
    let installingCli = installingCliCore
    managedEngineLock.unlock()

    var recommendedCore = "none"
    if desktop.healthy {
      recommendedCore = "desktop"
    } else if cli.healthy {
      recommendedCore = "cli"
    }

    return [
      "configuredMode": configured,
      "activeCore": activeCore,
      "activeProfile": activeProfile,
      "engineState": state,
      "engineError": err,
      "bridgeUrl": url,
      "managedDshVersion": dshVer,
      "recommendedCore": recommendedCore,
      "anyHealthy": desktop.healthy || cli.healthy,
      "hasBundledBridge": hasBundledBridge,
      "canInstallCli": !npmPath.isEmpty,
      "installingCli": installingCli,
      "desktop": [
        "installed": desktop.installed,
        "healthy": desktop.healthy,
        "version": desktop.version,
        "appPath": desktop.appPath,
        "profileReady": desktop.profileReady,
        "error": desktop.error,
      ],
      "cli": [
        "installed": cli.installed,
        "healthy": cli.healthy,
        "version": cli.version,
        "binPath": cli.binPath,
        "error": cli.error,
      ],
    ]
  }

  private func buildMacRuntimeStatusMap() -> [String: Any] {
    let hostInfo = collectMacHostInfo()
    let desktop = detectMacDesktopCore()
    let cli = detectMacCliCore()
    let configured = readConfiguredMacDshEngineMode()

    managedEngineLock.lock()
    let running = (managedProcess?.isRunning == true) && managedEngineState == "running" && !managedBridgeUrl.isEmpty
    let state = running ? "running" : managedEngineState
    let err = managedEngineError
    let url = managedBridgeUrl
    let token = managedBridgeToken
    let dshVer = managedDshVersion
    let bridgeVer = managedBridgeVersion
    let activeCore = managedActiveCore
    managedEngineLock.unlock()

    let bestVer = !dshVer.isEmpty
      ? dshVer
      : (!desktop.version.isEmpty ? desktop.version : cli.version)
    let anyHealthy = desktop.healthy || cli.healthy
    let effectiveExecutor = !activeCore.isEmpty
      ? activeCore
      : (configured == "auto" ? (desktop.healthy ? "desktop" : (cli.healthy ? "cli" : "none")) : configured)

    var out: [String: Any] = [
      "initialized": anyHealthy,
      "containerExtracted": anyHealthy,
      "slotExtracted": anyHealthy,
      "engineState": state,
      "engineRunning": running,
      "activeSlot": effectiveExecutor,
      "lkgSlot": effectiveExecutor,
      "canRollback": false,
      "dshVersion": bestVer.isEmpty ? "未安装" : bestVer,
      "bridgeVersion": bridgeVer.isEmpty ? "0.2.2" : bridgeVer,
      "containerVersion": hostInfo["hostEnv"] ?? "macOS",
      "executorMode": effectiveExecutor,
      "configuredExecutorMode": configured,
      "hasBundledAssets": true,
      "hasBundledRuntimePayloads": true,
      "runtimeDelivery": "mac_managed",
      "homePath": FileManager.default.homeDirectoryForCurrentUser.path,
      "bridgeSocketPath": "",
      "bridgeHttpUrl": url,
      "dshWebUrl": url,
      "bridgeToken": token,
      "udsReady": false,
      "bridgeReady": running,
      "sdcardMounted": false,
      "useSystemProxy": false,
      "deviceAbi": hostInfo["arch"] ?? "arm64",
    ]
    if let e = err, !e.isEmpty {
      out["engineError"] = e
    }
    return out
  }

  private func emitManagedRuntimeState() {
    emitEvent("runtime.state", data: buildMacRuntimeStatusMap())
  }

  private func stopManagedProcessLockedSync() {
    let proc = managedProcess
    let stdinPipe = managedStdinPipe
    let stdoutBox = managedStdoutBox
    let stderrBox = managedStderrBox
    managedProcess = nil
    managedStdinPipe = nil
    managedStdoutBox = nil
    managedStderrBox = nil
    managedEngineGen += 1
    managedEngineState = "stopped"
    managedEngineError = nil
    managedBridgeUrl = ""
    managedBridgeToken = ""
    managedActiveCore = ""
    managedActiveProfile = ""
    managedEngineLock.unlock()

    try? stdinPipe?.fileHandleForWriting.close()
    if let p = proc {
      let pid = p.processIdentifier
      let myPgid = getpgid(getpid())
      let childPgid = pid > 0 ? getpgid(pid) : -1
      let safeGroupPgid = gbSafeChildProcessGroupToSignal(
        childPid: pid,
        childPgid: childPgid,
        parentPgid: myPgid
      )

      if p.isRunning {
        if let pgid = safeGroupPgid {
          _ = kill(-pgid, SIGTERM)
        }
        p.terminate()
        let deadline = Date().addingTimeInterval(2.5)
        while p.isRunning && Date() < deadline {
          Thread.sleep(forTimeInterval: 0.05)
        }
        if p.isRunning {
          if let pgid = safeGroupPgid {
            _ = kill(-pgid, SIGKILL)
          }
          if pid > 0 {
            _ = kill(pid, SIGKILL)
          }
        }
      } else if let pgid = safeGroupPgid {
        _ = kill(-pgid, SIGTERM)
      }

      if pid > 0 {
        let exitSem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
          p.waitUntilExit()
          exitSem.signal()
        }
        _ = exitSem.wait(timeout: .now() + 2.0)
      }

      if let pgid = safeGroupPgid {
        _ = kill(-pgid, SIGKILL)
      }
    }
    stdoutBox?.closeSafely()
    stderrBox?.closeSafely()
    managedEngineLock.lock()
  }

  func shutdownManagedDshSync() {
    removeNotificationObservers()
    for (_, sess) in ptySessions {
      sess.close()
    }
    ptySessions.removeAll()
    pdfQueue.async { [weak self] in
      self?.pdfCache.removeAll()
    }
    managedEngineLock.lock()
    stopManagedProcessLockedSync()
    managedEngineLock.unlock()
  }

  private func startManagedMacDshEngine(result: @escaping FlutterResult) {
    managedEngineQueue.async {
      self.managedEngineLock.lock()
      if let p = self.managedProcess, p.isRunning, self.managedEngineState == "running", !self.managedBridgeUrl.isEmpty {
        let url = self.managedBridgeUrl
        let token = self.managedBridgeToken
        let core = self.managedActiveCore
        let ver = self.managedDshVersion
        self.managedEngineLock.unlock()
        DispatchQueue.main.async {
          result([
            "ok": true,
            "address": url,
            "token": token,
            "activeCore": core,
            "dshVersion": ver,
          ])
        }
        return
      }
      self.managedEngineLock.unlock()

      let outcome = self.startManagedEngineSync()
      DispatchQueue.main.async {
        result(outcome)
      }
    }
  }

  private func stopManagedMacDshEngine(result: @escaping FlutterResult) {
    managedEngineQueue.async {
      self.managedEngineLock.lock()
      self.stopManagedProcessLockedSync()
      self.managedEngineLock.unlock()
      self.appendManagedLog("[grassbag] 本机 DSH 核心已停止")
      self.emitManagedRuntimeState()
      DispatchQueue.main.async {
        result(["ok": true])
      }
    }
  }

  private func restartManagedMacDshEngine(result: @escaping FlutterResult) {
    managedEngineQueue.async {
      self.managedEngineLock.lock()
      self.stopManagedProcessLockedSync()
      self.managedEngineLock.unlock()
      let outcome = self.startManagedEngineSync()
      DispatchQueue.main.async {
        result(outcome)
      }
    }
  }

  private func ensureManagedMacDshHealthy(allowRestart: Bool, result: @escaping FlutterResult) {
    managedEngineQueue.async {
      self.managedEngineLock.lock()
      let p = self.managedProcess
      let url = self.managedBridgeUrl
      let token = self.managedBridgeToken
      let running = (p?.isRunning == true) && self.managedEngineState == "running" && !url.isEmpty
      self.managedEngineLock.unlock()

      if running, let capsURL = URL(string: "\(url)/gbridge/v1/capabilities") {
        let session = gbMakeDirectNoRedirectURLSession(
          timeoutIntervalForRequest: 1.5,
          timeoutIntervalForResource: 2.0
        )
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: capsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.5)
        req.httpMethod = "GET"
        if !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let healthResp = gbPerformSyncHttpProbe(session: session, request: req, waitTimeout: 2.0)
        if !healthResp.timedOut && healthResp.statusCode == 200 {
          DispatchQueue.main.async {
            result(["ok": true, "address": url, "token": token])
          }
          return
        }
      }

      if !allowRestart {
        DispatchQueue.main.async {
          result(["ok": false, "error": "本机 DSH 核心未运行"])
        }
        return
      }
      self.managedEngineLock.lock()
      self.stopManagedProcessLockedSync()
      self.managedEngineLock.unlock()
      let outcome = self.startManagedEngineSync()
      DispatchQueue.main.async {
        result(outcome)
      }
    }
  }

  private func setMacDshEngineMode(mode: String, result: @escaping FlutterResult) {
    let saved = saveConfiguredMacDshEngineMode(mode)
    managedEngineQueue.async {
      self.managedEngineLock.lock()
      let wasRunning = self.managedProcess?.isRunning == true
      if saved == "external" || wasRunning {
        self.stopManagedProcessLockedSync()
      }
      self.managedEngineLock.unlock()

      if saved != "external" {
        _ = self.startManagedEngineSync()
      } else {
        self.emitManagedRuntimeState()
      }

      let status = self.buildMacRuntimeStatusMap()
      DispatchQueue.main.async {
        result(["ok": true, "mode": saved, "status": status])
      }
    }
  }

  private func startManagedEngineSync() -> [String: Any] {
    let mode = readConfiguredMacDshEngineMode()
    if mode == "external" {
      return ["ok": false, "error": "当前设置为仅连接外部 DSH 实例"]
    }

    guard let gbridge = resolveBundledGbridgePaths() else {
      let msg = "未找到 GrassBag 内置 dsh-gbridge 启动器，请重新构建 macOS 应用"
      managedEngineLock.lock()
      managedEngineState = "error"
      managedEngineError = msg
      managedEngineLock.unlock()
      emitManagedRuntimeState()
      return ["ok": false, "error": msg]
    }

    let desktop = detectMacDesktopCore()
    let cli = detectMacCliCore()

    let chosenCore: String
    switch mode {
    case "desktop":
      if !desktop.healthy {
        let msg = desktop.installed ? desktop.error : "未检测到 DeepSeek Harness.app"
        managedEngineLock.lock()
        managedEngineState = "error"
        managedEngineError = msg
        managedEngineLock.unlock()
        emitManagedRuntimeState()
        return ["ok": false, "error": msg]
      }
      chosenCore = "desktop"
    case "cli":
      if !cli.healthy {
        let msg = cli.installed
          ? cli.error
          : "未检测到 DSH CLI，可一键安装或切换 Desktop 核心"
        managedEngineLock.lock()
        managedEngineState = "error"
        managedEngineError = msg
        managedEngineLock.unlock()
        emitManagedRuntimeState()
        return ["ok": false, "error": msg]
      }
      chosenCore = "cli"
    default:
      if desktop.healthy {
        chosenCore = "desktop"
      } else if cli.healthy {
        chosenCore = "cli"
      } else {
        let detail: String
        if cli.installed && !cli.error.isEmpty {
          detail = cli.error
        } else if desktop.installed && !desktop.error.isEmpty {
          detail = desktop.error
        } else {
          detail = "未检测到本机 DSH，请安装 DSH CLI 或 DeepSeek Harness.app"
        }
        managedEngineLock.lock()
        managedEngineState = "error"
        managedEngineError = detail
        managedEngineLock.unlock()
        emitManagedRuntimeState()
        return ["ok": false, "error": detail]
      }
    }

    let token = generateSecureRandomHex(byteCount: 24)
    let proc = Process()
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = buildEnrichedMacPath()
    env["GBRIDGE_TOKEN"] = token
    env["GBRIDGE_LAN_ENABLED"] = "0"
    env["GBRIDGE_MDNS"] = "0"

    if chosenCore == "desktop" {
      env["ELECTRON_RUN_AS_NODE"] = "1"
      proc.executableURL = URL(fileURLWithPath: desktop.executablePath)
      proc.arguments = [
        "--expose-internals",
        gbridge.launcherScript,
        "--mode", "desktop",
        "--app-resources", desktop.resourcesPath,
        "--gbridge-entry", gbridge.gbridgeEntry,
        "--port", "0",
        "--parent-pid", "\(getpid())",
      ]
    } else {
      proc.executableURL = URL(fileURLWithPath: cli.nodePath)
      proc.arguments = [
        gbridge.launcherScript,
        "--mode", "cli",
        "--node-bin", cli.nodePath,
        "--dsh-bin", cli.resolvedBinPath,
        "--gbridge-entry", gbridge.gbridgeEntry,
        "--profile", "web",
        "--port", "0",
        "--parent-pid", "\(getpid())",
      ]
    }
    proc.environment = env

    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    proc.standardInput = stdinPipe
    proc.standardOutput = stdoutPipe
    proc.standardError = stderrPipe
    let stdoutBox = ManagedPipeHandleBox(stdoutPipe.fileHandleForReading)
    let stderrBox = ManagedPipeHandleBox(stderrPipe.fileHandleForReading)

    managedEngineLock.lock()
    managedEngineGen += 1
    let myGen = managedEngineGen
    managedProcess = proc
    managedStdinPipe = stdinPipe
    managedStdoutBox = stdoutBox
    managedStderrBox = stderrBox
    managedEngineState = "starting"
    managedEngineError = nil
    managedBridgeUrl = ""
    managedBridgeToken = token
    managedActiveCore = chosenCore
    managedActiveProfile = (chosenCore == "desktop" && desktop.profileReady) ? "desktop" : "web"
    managedDshVersion = chosenCore == "desktop" ? desktop.version : cli.version
    managedLogs = ["[grassbag] 正在以零配置托管模式启动本机 \(chosenCore == "desktop" ? "DSH Desktop" : "DSH CLI") 核心…"]
    managedEngineLock.unlock()
    emitManagedRuntimeState()

    let readySem = DispatchSemaphore(value: 0)
    let readyLock = NSLock()
    var readySignaled = false
    var readyPayload: [String: Any]?
    var lastFatalLine = ""

    func signalOnce() {
      readyLock.lock()
      let shouldSignal = !readySignaled
      readySignaled = true
      readyLock.unlock()
      if shouldSignal { readySem.signal() }
    }

    let pipeQueue = DispatchQueue(label: "dev.grassbag.mac.dsh.engine.pipe.\(myGen)", qos: .utility)
    var stdoutDecoder = GbUtf8StreamDecoder()
    var stdoutRemainder = ""
    var stderrDecoder = GbUtf8StreamDecoder()
    var stderrRemainder = ""

    func handleStdoutLine(_ rawLine: String, bridge: GrassBagMacBridge?) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty { return }
      if line.hasPrefix("GRASSBAG_READY ") {
        let jsonPart = String(line.dropFirst("GRASSBAG_READY ".count))
        if let jData = jsonPart.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: jData) as? [String: Any] {
          readyLock.lock()
          readyPayload = obj
          readyLock.unlock()
          bridge?.appendManagedLog("[grassbag] 核心已就绪：\(obj["url"] ?? "")")
          signalOnce()
        }
      } else {
        bridge?.appendManagedLog(line)
      }
    }

    func handleStderrLine(_ rawLine: String, bridge: GrassBagMacBridge?) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty { return }
      bridge?.appendManagedLog("[stderr] \(line)")
      if line.lowercased().contains("error") || line.lowercased().contains("fatal") {
        readyLock.lock()
        lastFatalLine = line
        readyLock.unlock()
      }
    }

    func ingestStdoutChunk(_ data: Data, eof: Bool, bridge: GrassBagMacBridge?) {
      var text = stdoutDecoder.decode(data)
      if eof {
        text += stdoutDecoder.flush()
      }
      if !text.isEmpty {
        let combined = (stdoutRemainder + text).replacingOccurrences(of: "\r\n", with: "\n")
        let lines = combined.components(separatedBy: "\n")
        stdoutRemainder = combined.hasSuffix("\n") ? "" : (lines.last ?? "")
        let completeCount = combined.hasSuffix("\n") ? lines.count : max(0, lines.count - 1)
        for i in 0..<completeCount {
          handleStdoutLine(lines[i], bridge: bridge)
        }
      }
      if eof && !stdoutRemainder.isEmpty {
        let rem = stdoutRemainder
        stdoutRemainder = ""
        handleStdoutLine(rem, bridge: bridge)
      }
    }

    func ingestStderrChunk(_ data: Data, eof: Bool, bridge: GrassBagMacBridge?) {
      var text = stderrDecoder.decode(data)
      if eof {
        text += stderrDecoder.flush()
      }
      if !text.isEmpty {
        let combined = (stderrRemainder + text).replacingOccurrences(of: "\r\n", with: "\n")
        let lines = combined.components(separatedBy: "\n")
        stderrRemainder = combined.hasSuffix("\n") ? "" : (lines.last ?? "")
        let completeCount = combined.hasSuffix("\n") ? lines.count : max(0, lines.count - 1)
        for i in 0..<completeCount {
          handleStderrLine(lines[i], bridge: bridge)
        }
      }
      if eof && !stderrRemainder.isEmpty {
        let rem = stderrRemainder
        stderrRemainder = ""
        handleStderrLine(rem, bridge: bridge)
      }
    }

    stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] _ in
      guard let chunk = stdoutBox.readAvailableNonBlocking() else { return }
      if chunk.eof {
        stdoutBox.closeSafely()
      }
      pipeQueue.async { [weak self] in
        ingestStdoutChunk(chunk.data, eof: chunk.eof, bridge: self)
      }
    }

    stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] _ in
      guard let chunk = stderrBox.readAvailableNonBlocking() else { return }
      if chunk.eof {
        stderrBox.closeSafely()
      }
      pipeQueue.async { [weak self] in
        ingestStderrChunk(chunk.data, eof: chunk.eof, bridge: self)
      }
    }

    proc.terminationHandler = { [weak self] finished in
      let finalOut = stdoutBox.readAvailableNonBlocking()
      stdoutBox.closeSafely()
      let finalErr = stderrBox.readAvailableNonBlocking()
      stderrBox.closeSafely()
      pipeQueue.sync {
        ingestStdoutChunk(finalOut?.data ?? Data(), eof: true, bridge: self)
        ingestStderrChunk(finalErr?.data ?? Data(), eof: true, bridge: self)
      }

      guard let self = self else { return }
      self.managedEngineLock.lock()
      let isCurrent = (self.managedEngineGen == myGen)
      if isCurrent {
        let wasRunning = self.managedEngineState == "running"
        self.managedProcess = nil
        self.managedStdinPipe = nil
        self.managedStdoutBox = nil
        self.managedStderrBox = nil
        self.managedBridgeUrl = ""
        if finished.terminationStatus != 0 {
          self.managedEngineState = "error"
          readyLock.lock()
          let reason = lastFatalLine
          readyLock.unlock()
          self.managedEngineError = reason.isEmpty
            ? "本机 DSH 核心异常退出（code \(finished.terminationStatus)）"
            : reason
        } else {
          self.managedEngineState = "stopped"
          if wasRunning {
            self.managedEngineError = nil
          }
        }
      }
      self.managedEngineLock.unlock()
      signalOnce()
      if isCurrent {
        self.emitManagedRuntimeState()
      }
    }

    do {
      try proc.run()
    } catch {
      stdoutBox.closeSafely()
      stderrBox.closeSafely()
      try? stdinPipe.fileHandleForWriting.close()
      let msg = "无法拉起本机 DSH 核心进程：\(error.localizedDescription)"
      managedEngineLock.lock()
      if managedEngineGen == myGen {
        managedProcess = nil
        managedStdinPipe = nil
        managedStdoutBox = nil
        managedStderrBox = nil
        managedEngineState = "error"
        managedEngineError = msg
      }
      managedEngineLock.unlock()
      appendManagedLog("[grassbag] \(msg)")
      emitManagedRuntimeState()
      return ["ok": false, "error": msg]
    }

    let waitResult = readySem.wait(timeout: .now() + 25.0)
    readyLock.lock()
    let payload = readyPayload
    let fatalMsg = lastFatalLine
    readyLock.unlock()

    if waitResult == .timedOut || payload == nil {
      let msg = !fatalMsg.isEmpty
        ? "本机 DSH 核心启动失败：\(fatalMsg)"
        : (waitResult == .timedOut ? "本机 DSH 核心启动超时（25s），请查看引擎日志" : "本机 DSH 核心未就绪即退出，请查看引擎日志")
      managedEngineLock.lock()
      if managedEngineGen == myGen {
        stopManagedProcessLockedSync()
        managedEngineState = "error"
        managedEngineError = msg
      }
      managedEngineLock.unlock()
      appendManagedLog("[grassbag] \(msg)")
      emitManagedRuntimeState()
      return ["ok": false, "error": msg]
    }

    let boundUrl = (payload?["url"] as? String) ?? ""
    let dshVer = sanitizeDshVersion(payload?["dshVersion"] as? String)
    let bridgeVer = (payload?["bridgeVersion"] as? String) ?? "0.2.2"
    let profile = (payload?["profile"] as? String) ?? (chosenCore == "desktop" ? "desktop" : "web")

    managedEngineLock.lock()
    if managedEngineGen == myGen {
      managedEngineState = "running"
      managedEngineError = nil
      managedBridgeUrl = boundUrl
      managedBridgeToken = token
      if !dshVer.isEmpty { managedDshVersion = dshVer }
      if !bridgeVer.isEmpty { managedBridgeVersion = bridgeVer }
      managedActiveCore = chosenCore
      managedActiveProfile = profile
    }
    let finalVer = managedDshVersion
    managedEngineLock.unlock()
    emitManagedRuntimeState()

    return [
      "ok": true,
      "address": boundUrl,
      "token": token,
      "activeCore": chosenCore,
      "activeProfile": profile,
      "dshVersion": finalVer,
      "bridgeVersion": bridgeVer,
    ]
  }

  private func installDshCliCoreOnMac(result: @escaping FlutterResult) {
    guard let npmPath = detectInstalledNpmExecutable() else {
      result(["ok": false, "error": "未检测到本机 npm，请先安装 Node.js 或直接安装 DeepSeek Harness.app"])
      return
    }
    managedEngineLock.lock()
    if installingCliCore {
      managedEngineLock.unlock()
      result(["ok": false, "error": "正在安装 DSH 命令行核心，请稍候…"])
      return
    }
    installingCliCore = true
    managedEngineLock.unlock()

    DispatchQueue.global(qos: .userInitiated).async {
      defer {
        self.managedEngineLock.lock()
        self.installingCliCore = false
        self.managedEngineLock.unlock()
      }
      self.appendManagedLog("[grassbag] 正在执行 npm install -g @deepseek-ai/dsh@latest …")
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: npmPath)
      proc.arguments = ["install", "-g", "@deepseek-ai/dsh@latest"]
      var env = ProcessInfo.processInfo.environment
      env["PATH"] = self.buildEnrichedMacPath()
      proc.environment = env
      let pipe = Pipe()
      proc.standardOutput = pipe
      proc.standardError = pipe
      let installTimeoutSec: TimeInterval = 240
      do {
        try proc.run()
        try? pipe.fileHandleForWriting.close()
        let sem = DispatchSemaphore(value: 0)
        var data = Data()
        DispatchQueue.global(qos: .utility).async {
          data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
          proc.waitUntilExit()
          sem.signal()
        }
        if sem.wait(timeout: .now() + installTimeoutSec) == .timedOut {
          self.terminateTimedOutProcess(proc, outputPipe: pipe, graceSec: 1.5)
          let timeoutMsg = "安装 DSH 命令行核心超时（超过 \(Int(installTimeoutSec)) 秒），已终止安装进程，请检查网络连接或 npm 镜像源后重试"
          self.appendManagedLog("[grassbag] \(timeoutMsg)")
          DispatchQueue.main.async {
            result(["ok": false, "error": timeoutMsg])
          }
          return
        }
        try? pipe.fileHandleForReading.close()
        let outText = String(data: data, encoding: .utf8) ?? ""
        for line in outText.components(separatedBy: .newlines).suffix(20) {
          self.appendManagedLog(line)
        }
        if proc.terminationStatus == 0 {
          let cli = self.detectMacCliCore()
          DispatchQueue.main.async {
            result([
              "ok": cli.healthy,
              "version": cli.version,
              "binPath": cli.binPath,
              "error": cli.healthy ? "" : (cli.error.isEmpty ? "安装完成但未检测到可用 dsh 命令" : cli.error),
            ])
          }
        } else {
          let tail = outText.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.last ?? "npm 安装失败"
          DispatchQueue.main.async {
            result(["ok": false, "error": tail])
          }
        }
      } catch {
        try? pipe.fileHandleForWriting.close()
        try? pipe.fileHandleForReading.close()
        DispatchQueue.main.async {
          result(["ok": false, "error": error.localizedDescription])
        }
      }
    }
  }

  // MARK: - Local Mac PTY

  private func startLocalPty(args: [String: Any], result: @escaping FlutterResult) {
    let tabId = (args["tabId"] as? String) ?? UUID().uuidString
    let rawCwd = args["cwd"] as? String
    let cols = (args["cols"] as? NSNumber)?.intValue ?? 80
    let rows = (args["rows"] as? NSNumber)?.intValue ?? 24
    ptySessions.removeValue(forKey: tabId)?.close()
    do {
      let sess = try MacLocalPtySession(
        tabId: tabId,
        cwd: rawCwd,
        cols: cols,
        rows: rows,
        onData: { [weak self] session, chunk in
          guard let self = self, self.ptySessions[tabId] === session else { return }
          self.emitEvent("local_term_data", data: ["tabId": tabId, "data": chunk])
        },
        onExit: { [weak self] session, code in
          guard let self = self, self.ptySessions[tabId] === session else { return }
          self.ptySessions.removeValue(forKey: tabId)
          self.emitEvent("local_term_exit", data: ["tabId": tabId, "exitCode": Int(code)])
        }
      )
      ptySessions[tabId] = sess
      emitEvent("local_term_mode", data: ["tabId": tabId, "isPty": true, "mode": "pty"])
      result([
        "ok": true,
        "tabId": tabId,
        "isPty": true,
        "supportsResize": true,
        "mode": "pty",
        "cwd": sess.cwdPath,
      ])
    } catch {
      result([
        "ok": false,
        "error": "本机沙盒终端不可用，请先连接本地或远程 DSH 服务（\(error.localizedDescription)）",
      ])
    }
  }

  // MARK: - WKWebView Cookies

  private func getWebViewCookies(for url: URL, result: @escaping FlutterResult) {
    guard let validatedUrl = gbValidateWebViewCookieUrl(url.absoluteString),
          let reqHost = validatedUrl.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !reqHost.isEmpty else {
      result(nil)
      return
    }
    let reqPath = validatedUrl.path.isEmpty ? "/" : validatedUrl.path
    let reqScheme = validatedUrl.scheme?.lowercased() ?? ""
    let now = Date()
    WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
      let matched = cookies.filter { c in
        gbCookieMatches(
          domain: c.domain,
          path: c.path,
          isSecure: c.isSecure,
          expiresDate: c.expiresDate,
          requestHost: reqHost,
          requestPath: reqPath,
          requestScheme: reqScheme,
          now: now
        )
      }
      DispatchQueue.main.async {
        if matched.isEmpty {
          result(nil)
        } else {
          let header = matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
          result(header)
        }
      }
    }
  }

  private func setWebViewCookies(forUrlString rawUrl: String, cookieHeader: String, result: @escaping FlutterResult) {
    guard let request = gbValidateWebViewCookieSetRequest(url: rawUrl, cookieHeader: cookieHeader) else {
      result(false)
      return
    }
    let store = WKWebsiteDataStore.default().httpCookieStore
    let group = DispatchGroup()
    var count = 0
    for pair in request.pairs {
      var props: [HTTPCookiePropertyKey: Any] = [
        .domain: request.host,
        .path: "/",
        .name: pair.name,
        .value: pair.value,
      ]
      if request.isSecure { props[.secure] = "TRUE" }
      if let cookie = HTTPCookie(properties: props) {
        count += 1
        group.enter()
        store.setCookie(cookie) { group.leave() }
      }
    }
    group.notify(queue: .main) { result(count > 0) }
  }

  private func clearWebViewCookies(result: @escaping FlutterResult) {
    let types: Set<String> = [WKWebsiteDataTypeCookies]
    WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
      result(true)
    }
  }

  // MARK: - Speech, WAV Recording & TTS

  internal func startSpeechListening(
    localeId: String?,
    requestSpeechAuth: @escaping (@escaping (SFSpeechRecognizerAuthorizationStatus) -> Void) -> Void = { completion in
      SFSpeechRecognizer.requestAuthorization(completion)
    },
    requestMicAccess: @escaping (@escaping (Bool) -> Void) -> Void = { completion in
      AVCaptureDevice.requestAccess(for: .audio, completionHandler: completion)
    },
    beginEngine: ((String?, UInt64, @escaping FlutterResult) -> Void)? = nil,
    result: @escaping FlutterResult
  ) {
    stopSpeechListening(cancel: true)
    speechSessionGen &+= 1
    let expectedGen = speechSessionGen
    requestSpeechAuth { [weak self] auth in
      DispatchQueue.main.async { [weak self] in
        guard let self = self, self.speechSessionGen == expectedGen else {
          result(["ok": false, "error": "语音识别请求已取消"])
          return
        }
        guard auth == .authorized else {
          result(["ok": false, "error": "未授予系统语音识别权限"])
          return
        }
        requestMicAccess { [weak self] micGranted in
          DispatchQueue.main.async { [weak self] in
            guard let self = self, self.speechSessionGen == expectedGen else {
              result(["ok": false, "error": "语音识别请求已取消"])
              return
            }
            guard micGranted else {
              result(["ok": false, "error": "未授予麦克风权限"])
              return
            }
            if let beginEngine = beginEngine {
              beginEngine(localeId, expectedGen, result)
            } else {
              self.beginSpeechEngine(localeId: localeId, expectedGen: expectedGen, result: result)
            }
          }
        }
      }
    }
  }

  private func beginSpeechEngine(localeId: String?, expectedGen: UInt64, result: @escaping FlutterResult) {
    guard speechSessionGen == expectedGen else {
      result(["ok": false, "error": "语音识别请求已取消"])
      return
    }
    let locale = (localeId != nil && !localeId!.isEmpty) ? Locale(identifier: localeId!) : Locale.current
    guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(),
          recognizer.isAvailable else {
      result(["ok": false, "error": "当前语言环境暂不支持系统语音识别"])
      return
    }

    let engine = AVAudioEngine()
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    let inputNode = engine.inputNode
    let format = inputNode.outputFormat(forBus: 0)
    inputNode.removeTap(onBus: 0)
    var lastRmsEmitNs: UInt64 = 0

    do {
      try gbRunAudioEngineStartWithTapCleanup(
        installTap: {
          inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            req.append(buffer)
            let nowNs = DispatchTime.now().uptimeNanoseconds
            guard lastRmsEmitNs == 0 || nowNs &- lastRmsEmitNs >= gbSpeechRmsMinIntervalNs else { return }
            if let ch = buffer.floatChannelData?[0] {
              let len = Int(buffer.frameLength)
              if len > 0 {
                lastRmsEmitNs = nowNs
                var sum: Float = 0
                for i in 0..<len { sum += ch[i] * ch[i] }
                let rms = sqrt(sum / Float(len))
                let db = 20.0 * log10(max(rms, 0.00001))
                self?.emitEvent("speech.rms", data: ["rms": Double(rms), "rmsDb": Double(db)])
              }
            }
          }
        },
        startEngine: {
          engine.prepare()
          try engine.start()
        },
        removeTap: {
          inputNode.removeTap(onBus: 0)
        },
        cleanup: {
          engine.stop()
          engine.reset()
          req.endAudio()
        }
      )
      self.audioEngine = engine
      self.speechRequest = req
      emitEvent("speech.state", data: ["state": "listening"])
      self.speechTask = recognizer.recognitionTask(with: req) { [weak self] res, err in
        let text = res?.bestTranscription.formattedString
        let isFinal = res?.isFinal ?? false
        let errMessage = err?.localizedDescription
        DispatchQueue.main.async { [weak self] in
          guard let self = self, self.speechSessionGen == expectedGen else { return }
          if let text = text {
            if isFinal {
              self.emitEvent("speech.final", data: ["text": text])
            } else {
              self.emitEvent("speech.partial", data: ["text": text])
            }
          }
          if let errMessage = errMessage {
            self.emitEvent("speech.error", data: ["code": "speech_error", "message": errMessage])
            self.stopSpeechListening(cancel: false)
          }
        }
      }
      result(["ok": true, "started": true])
    } catch {
      result(["ok": false, "error": error.localizedDescription])
    }
  }

  internal func stopSpeechListening(cancel: Bool) {
    let stopWork = {
      self.speechSessionGen &+= 1
      if let engine = self.audioEngine {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
      }
      self.speechRequest?.endAudio()
      if cancel {
        self.speechTask?.cancel()
      } else {
        self.speechTask?.finish()
      }
      self.audioEngine = nil
      self.speechRequest = nil
      self.speechTask = nil
    }
    if Thread.isMainThread {
      stopWork()
    } else {
      DispatchQueue.main.async(execute: stopWork)
    }
  }

  internal func startWavRecording(
    requestAccess: @escaping (@escaping (Bool) -> Void) -> Void = { completion in
      AVCaptureDevice.requestAccess(for: .audio, completionHandler: completion)
    },
    recorderFactory: ((URL, [String: Any]) throws -> (AVAudioRecorder?, Bool))? = nil,
    result: @escaping FlutterResult
  ) {
    if audioRecorder?.isRecording == true {
      result(["ok": true, "alreadyRecording": true])
      return
    }
    wavRecordingGen &+= 1
    let expectedGen = wavRecordingGen
    requestAccess { [weak self] granted in
      DispatchQueue.main.async { [weak self] in
        guard let self = self, self.wavRecordingGen == expectedGen else {
          result(["ok": false, "error": "录音请求已取消"])
          return
        }
        if self.audioRecorder?.isRecording == true {
          result(["ok": true, "alreadyRecording": true])
          return
        }
        guard granted else {
          result(["ok": false, "error": "未授予麦克风权限"])
          return
        }
        if let staleRec = self.audioRecorder {
          staleRec.stop()
          self.audioRecorder = nil
        }
        if let staleURL = self.wavRecordURL {
          self.wavRecordURL = nil
          try? FileManager.default.removeItem(at: staleURL)
        }
        let tmpURL = FileManager.default.temporaryDirectory
          .appendingPathComponent("grassbag_voice_\(UUID().uuidString).wav")
        let settings: [String: Any] = [
          AVFormatIDKey: Int(kAudioFormatLinearPCM),
          AVSampleRateKey: 16000.0,
          AVNumberOfChannelsKey: 1,
          AVLinearPCMBitDepthKey: 16,
          AVLinearPCMIsBigEndianKey: false,
          AVLinearPCMIsFloatKey: false,
        ]
        do {
          let rec: AVAudioRecorder?
          let started: Bool
          if let factory = recorderFactory {
            (rec, started) = try factory(tmpURL, settings)
          } else {
            let created = try AVAudioRecorder(url: tmpURL, settings: settings)
            created.isMeteringEnabled = true
            rec = created
            started = created.record()
          }
          guard started else {
            rec?.stop()
            try? FileManager.default.removeItem(at: tmpURL)
            result(["ok": false, "error": "无法启动麦克风录音"])
            return
          }
          self.wavRecordURL = tmpURL
          self.audioRecorder = rec
          self.emitEvent("speech.state", data: ["state": "listening"])
          result(["ok": true])
        } catch {
          try? FileManager.default.removeItem(at: tmpURL)
          result(["ok": false, "error": error.localizedDescription])
        }
      }
    }
  }

  internal func stopWavRecording(result: @escaping FlutterResult) {
    wavRecordingGen &+= 1
    guard let rec = audioRecorder, let url = wavRecordURL else {
      if let staleRec = audioRecorder {
        staleRec.stop()
        audioRecorder = nil
      }
      if let staleURL = wavRecordURL {
        wavRecordURL = nil
        try? FileManager.default.removeItem(at: staleURL)
      }
      result(nil)
      return
    }
    rec.stop()
    audioRecorder = nil
    wavRecordURL = nil
    defer { try? FileManager.default.removeItem(at: url) }
    if let data = try? Data(contentsOf: url), !data.isEmpty {
      result(FlutterStandardTypedData(bytes: data))
    } else {
      result(nil)
    }
  }

  internal func registerTtsUtterance(_ utterance: AVSpeechUtterance, utteranceId: String) {
    utteranceIdsLock.lock()
    activeUtteranceIds[ObjectIdentifier(utterance)] = utteranceId
    utteranceIdsLock.unlock()
  }

  private func lookupTtsUtteranceId(_ utterance: AVSpeechUtterance) -> String {
    utteranceIdsLock.lock()
    let id = activeUtteranceIds[ObjectIdentifier(utterance)] ?? ""
    utteranceIdsLock.unlock()
    return id
  }

  private func takeTtsUtteranceId(_ utterance: AVSpeechUtterance) -> String {
    utteranceIdsLock.lock()
    let id = activeUtteranceIds.removeValue(forKey: ObjectIdentifier(utterance)) ?? ""
    utteranceIdsLock.unlock()
    return id
  }

  private func speakTts(text: String, utteranceId: String) {
    guard !text.isEmpty else { return }
    ttsSynth.stopSpeaking(at: .immediate)
    let utt = AVSpeechUtterance(string: text)
    utt.rate = AVSpeechUtteranceDefaultSpeechRate
    registerTtsUtterance(utt, utteranceId: utteranceId)
    ttsSynth.speak(utt)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    emitEvent("tts.state", data: ["state": "speaking", "utteranceId": lookupTtsUtteranceId(utterance)])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    emitEvent("tts.state", data: ["state": "done", "utteranceId": takeTtsUtteranceId(utterance)])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    emitEvent("tts.state", data: ["state": "stopped", "utteranceId": takeTtsUtteranceId(utterance)])
  }

  // MARK: - Notifications, Power/Thermal & Permissions

  private func postLocalNotification(args: [String: Any], result: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
      guard granted else {
        DispatchQueue.main.async { result(false) }
        return
      }
      let content = UNMutableNotificationContent()
      content.title = (args["title"] as? String) ?? "GrassBag"
      content.body = (args["text"] as? String) ?? ""
      content.sound = .default
      var userInfo: [String: String] = [:]
      for key in ["kind", "hostId", "sessionId", "interactionId", "jobId"] {
        if let v = args[key] as? String { userInfo[key] = v }
      }
      content.userInfo = userInfo
      let id = (args["tag"] as? String) ?? UUID().uuidString
      let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
      center.add(req) { err in
        DispatchQueue.main.async { result(err == nil) }
      }
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    var payload: [String: String] = [:]
    for (k, v) in response.notification.request.content.userInfo {
      if let ks = k as? String, let vs = v as? String { payload[ks] = vs }
    }
    if eventSink != nil {
      emitEvent("notification.opened", data: payload)
    } else {
      pendingNotificationPayload = payload
    }
    completionHandler()
  }

  private func currentPowerThermalMap() -> [String: Any] {
    let state = ProcessInfo.processInfo.thermalState
    let level: Int
    switch state {
    case .nominal: level = 0
    case .fair: level = 1
    case .serious: level = 2
    case .critical: level = 3
    @unknown default: level = 0
    }
    var lowPower = false
    if #available(macOS 12.0, *) {
      lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    }
    let reliefLevel = max(level, lowPower ? 1 : 0)
    return [
      "powerSaveMode": lowPower,
      "thermalStatus": level,
      "thermalReliefLevel": reliefLevel,
      "shouldThrottleGlass": lowPower || level >= 2,
      "platform": "macos",
    ]
  }

  private func getPermissionsStatus(result: @escaping FlutterResult) {
    let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    let cam = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    let speech = SFSpeechRecognizer.authorizationStatus() == .authorized
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let notif = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
      DispatchQueue.main.async {
        result([
          "accessibility": false,
          "overlay": false,
          "notifications": notif,
          "microphone": mic,
          "camera": cam,
          "speech": speech,
          "storage": true,
          "manageExternalStorage": true,
          "ignoringBatteryOptimizations": true,
          "notificationListener": false,
          "manufacturer": "Apple",
          "brand": "Apple",
          "oemFamily": "macos",
          "hasOemAutostartSettings": false,
          "sdkInt": ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
          "shizukuInstalled": false,
          "shizukuRunning": false,
          "shizukuGranted": false,
        ])
      }
    }
  }

  private func requestRuntimePermission(target: String, result: @escaping FlutterResult) {
    switch target {
    case "microphone":
      AVCaptureDevice.requestAccess(for: .audio) { granted in
        DispatchQueue.main.async {
          result(["granted": granted, "permanentlyDenied": !granted && AVCaptureDevice.authorizationStatus(for: .audio) == .denied])
        }
      }
    case "camera":
      AVCaptureDevice.requestAccess(for: .video) { granted in
        DispatchQueue.main.async {
          result(["granted": granted, "permanentlyDenied": !granted && AVCaptureDevice.authorizationStatus(for: .video) == .denied])
        }
      }
    case "speech":
      SFSpeechRecognizer.requestAuthorization { status in
        DispatchQueue.main.async {
          result(["granted": status == .authorized, "permanentlyDenied": status == .denied || status == .restricted])
        }
      }
    case "notifications":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
        DispatchQueue.main.async {
          result(["granted": granted, "permanentlyDenied": !granted])
        }
      }
    case "location":
      let mgr = ensureLocationManager()
      let st = mgr.authorizationStatus
      if st == .authorizedAlways || st == .authorized {
        result(["granted": true, "permanentlyDenied": false])
      } else if st == .denied || st == .restricted {
        result(["granted": false, "permanentlyDenied": true])
      } else {
        mgr.requestWhenInUseAuthorization()
        result(["granted": false, "permanentlyDenied": false])
      }
    default:
      result(["granted": true, "permanentlyDenied": false])
    }
  }

  // MARK: - Native Audio Player & CoreLocation (macOS)

  private func currentAudioGen() -> UInt64 {
    audioStateLock.lock()
    defer { audioStateLock.unlock() }
    return audioPlaybackGen
  }

  private func makeOneShotAudioResult(_ result: @escaping FlutterResult) -> ([String: Any]) -> Void {
    let lock = NSLock()
    var settled = false
    return { payload in
      lock.lock()
      let already = settled
      settled = true
      lock.unlock()
      guard !already else { return }
      if Thread.isMainThread {
        result(payload)
      } else {
        DispatchQueue.main.async {
          result(payload)
        }
      }
    }
  }

  private func cleanupAudioResourcesOnTeardown() {
    audioStateLock.lock()
    audioPlaybackGen &+= 1
    let task = activeAudioDownloadTask
    activeAudioDownloadTask = nil
    let pendingCancel = pendingAudioPlayCancel
    pendingAudioPlayCancel = nil
    let tempFile = activeRemoteAudioTempFileURL
    activeRemoteAudioTempFileURL = nil
    let observer = mediaPlayerEndObserver
    mediaPlayerEndObserver = nil
    let player = mediaPlayer
    mediaPlayer = nil
    audioStateLock.unlock()

    task?.cancel()
    if let observer = observer {
      NotificationCenter.default.removeObserver(observer)
    }
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    if let tempFile = tempFile {
      _ = Darwin.unlink(tempFile.path)
    }
    pendingCancel?()
  }

  @discardableResult
  private func resetAudioPlaybackState(bumpGeneration: Bool = true) -> UInt64 {
    audioStateLock.lock()
    if bumpGeneration {
      audioPlaybackGen &+= 1
    }
    let gen = audioPlaybackGen
    let task = activeAudioDownloadTask
    activeAudioDownloadTask = nil
    let pendingCancel = pendingAudioPlayCancel
    pendingAudioPlayCancel = nil
    let tempFile = activeRemoteAudioTempFileURL
    activeRemoteAudioTempFileURL = nil
    let observer = mediaPlayerEndObserver
    mediaPlayerEndObserver = nil
    let player = mediaPlayer
    mediaPlayer = nil
    audioStateLock.unlock()

    task?.cancel()
    if let observer = observer {
      NotificationCenter.default.removeObserver(observer)
    }
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    if let tempFile = tempFile {
      _ = Darwin.unlink(tempFile.path)
    }
    pendingCancel?()
    return gen
  }

  internal func stopAudioMac() {
    _ = resetAudioPlaybackState(bumpGeneration: true)
  }

  private func startPlaybackWithValidatedLocalURL(
    _ localURL: URL,
    volume: Float?,
    expectedGen: UInt64,
    isManagedRemoteTempFile: Bool,
    playerStarter: ((URL, Float?, UInt64, Bool) -> Void)?
  ) {
    if let starter = playerStarter {
      audioStateLock.lock()
      activeRemoteAudioTempFileURL = isManagedRemoteTempFile ? localURL : nil
      audioStateLock.unlock()
      starter(localURL, volume, expectedGen, isManagedRemoteTempFile)
      return
    }

    let player = AVPlayer(url: localURL)
    if let vol = volume {
      player.volume = max(0.0, min(1.0, vol))
    }
    var observer: NSObjectProtocol?
    if isManagedRemoteTempFile, let item = player.currentItem {
      observer = NotificationCenter.default.addObserver(
        forName: .AVPlayerItemDidPlayToEndTime,
        object: item,
        queue: .main
      ) { [weak self] _ in
        guard let self = self else { return }
        self.audioStateLock.lock()
        guard self.audioPlaybackGen == expectedGen else {
          self.audioStateLock.unlock()
          return
        }
        let obs = self.mediaPlayerEndObserver
        self.mediaPlayerEndObserver = nil
        let finishedPlayer = self.mediaPlayer
        self.mediaPlayer = nil
        let finishedTemp = self.activeRemoteAudioTempFileURL
        self.activeRemoteAudioTempFileURL = nil
        self.audioStateLock.unlock()

        if let obs = obs {
          NotificationCenter.default.removeObserver(obs)
        }
        finishedPlayer?.pause()
        finishedPlayer?.replaceCurrentItem(with: nil)
        if let finishedTemp = finishedTemp {
          _ = Darwin.unlink(finishedTemp.path)
        }
      }
    }

    audioStateLock.lock()
    mediaPlayer = player
    mediaPlayerEndObserver = observer
    activeRemoteAudioTempFileURL = isManagedRemoteTempFile ? localURL : nil
    audioStateLock.unlock()

    player.play()
  }

  internal func playAudioMac(
    args: [String: Any],
    allowedLocalRoots: [URL] = gbDefaultMacAudioAllowedLocalRoots(),
    remoteAudioFetcher: ((URL, @escaping () -> Bool, @escaping (URLSessionTask?) -> Void, @escaping (GbMacAudioDownloadResult) -> Void) -> Void)? = nil,
    playerStarter: ((URL, Float?, UInt64, Bool) -> Void)? = nil,
    result: @escaping FlutterResult
  ) {
    let raw = (args["source"] as? String) ?? (args["url"] as? String)
    let url: URL
    switch gbValidateMacAudioSource(raw, allowedLocalRoots: allowedLocalRoots) {
    case .allowed(let validUrl):
      url = validUrl
    case .rejected(let reason):
      result(["ok": false, "error": reason])
      return
    }

    let volume = (args["volume"] as? NSNumber)?.floatValue
    let gen = resetAudioPlaybackState(bumpGeneration: true)

    if url.isFileURL {
      startPlaybackWithValidatedLocalURL(
        url,
        volume: volume,
        expectedGen: gen,
        isManagedRemoteTempFile: false,
        playerStarter: playerStarter
      )
      result(["ok": true, "source": url.absoluteString])
      return
    }

    let settleResult = makeOneShotAudioResult(result)
    audioStateLock.lock()
    pendingAudioPlayCancel = {
      settleResult(["ok": false, "error": "音频播放已取消"])
    }
    audioStateLock.unlock()

    let isCancelled: () -> Bool = { [weak self] in
      guard let self = self else { return true }
      return self.currentAudioGen() != gen
    }

    let setActiveTask: (URLSessionTask?) -> Void = { [weak self] task in
      guard let self = self else {
        task?.cancel()
        return
      }
      self.audioStateLock.lock()
      let stale = (self.audioPlaybackGen != gen)
      if !stale {
        self.activeAudioDownloadTask = task
      }
      self.audioStateLock.unlock()
      if stale {
        task?.cancel()
      }
    }

    let handleDownloadResult: (GbMacAudioDownloadResult) -> Void = { [weak self] downloadResult in
      DispatchQueue.main.async { [weak self] in
        guard let self = self else {
          if case .downloaded(let tempFileURL, _, _) = downloadResult {
            _ = Darwin.unlink(tempFileURL.path)
          }
          settleResult(["ok": false, "error": "音频播放已取消"])
          return
        }

        self.audioStateLock.lock()
        let isCurrent = (self.audioPlaybackGen == gen)
        if isCurrent {
          self.activeAudioDownloadTask = nil
          self.pendingAudioPlayCancel = nil
        }
        self.audioStateLock.unlock()

        guard isCurrent else {
          if case .downloaded(let tempFileURL, _, _) = downloadResult {
            _ = Darwin.unlink(tempFileURL.path)
          }
          settleResult(["ok": false, "error": "音频播放已取消"])
          return
        }

        switch downloadResult {
        case .downloaded(let tempFileURL, _, _):
          self.startPlaybackWithValidatedLocalURL(
            tempFileURL,
            volume: volume,
            expectedGen: gen,
            isManagedRemoteTempFile: true,
            playerStarter: playerStarter
          )
          settleResult(["ok": true, "source": url.absoluteString])
        case .rejected(let reason):
          settleResult(["ok": false, "error": reason])
        case .cancelled:
          settleResult(["ok": false, "error": "音频播放已取消"])
        }
      }
    }

    if let fetcher = remoteAudioFetcher {
      fetcher(url, isCancelled, setActiveTask, handleDownloadResult)
    } else {
      gbDownloadSafeRemoteMacAudio(
        url: url,
        workQueue: audioDownloadQueue,
        isCancelled: isCancelled,
        onActiveTask: setActiveTask,
        completion: handleDownloadResult
      )
    }
  }

  private func ensureLocationManager() -> CLLocationManager {
    if let existing = locationManager { return existing }
    let mgr = CLLocationManager()
    mgr.delegate = self
    mgr.desiredAccuracy = kCLLocationAccuracyHundredMeters
    locationManager = mgr
    return mgr
  }

  private func resolvePendingLocations(_ payload: [String: Any]) {
    locationTimeoutWork?.cancel()
    locationTimeoutWork = nil
    let waiters = pendingLocationResults
    pendingLocationResults.removeAll()
    for cb in waiters {
      cb(payload)
    }
  }

  private func requestCurrentLocationMac(result: @escaping FlutterResult) {
    let mgr = ensureLocationManager()
    let st = mgr.authorizationStatus
    if st == .denied || st == .restricted {
      result([
        "available": false,
        "permissionDenied": true,
        "latitude": 0.0,
        "longitude": 0.0,
        "accuracy": 0.0,
        "message": "macOS 系统定位权限未开启，请在系统设置 → 隐私与安全性 → 定位服务中允许 GrassBag",
      ])
      return
    }
    pendingLocationResults.append(result)
    if locationTimeoutWork == nil {
      let work = DispatchWorkItem { [weak self] in
        self?.resolvePendingLocations([
          "available": false,
          "latitude": 0.0,
          "longitude": 0.0,
          "accuracy": 0.0,
          "message": "定位请求超时，请检查 macOS 定位服务与网络连接",
        ])
      }
      locationTimeoutWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: work)
    }
    if st == .notDetermined {
      mgr.requestWhenInUseAuthorization()
    } else {
      mgr.requestLocation()
    }
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    guard !pendingLocationResults.isEmpty else { return }
    let st = manager.authorizationStatus
    if st == .authorizedAlways || st == .authorized {
      manager.requestLocation()
    } else if st == .denied || st == .restricted {
      resolvePendingLocations([
        "available": false,
        "permissionDenied": true,
        "latitude": 0.0,
        "longitude": 0.0,
        "accuracy": 0.0,
        "message": "用户拒绝了 macOS 定位权限",
      ])
    }
  }

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    guard let loc = locations.last else { return }
    resolvePendingLocations([
      "available": true,
      "latitude": loc.coordinate.latitude,
      "longitude": loc.coordinate.longitude,
      "altitude": loc.altitude,
      "accuracy": loc.horizontalAccuracy,
      "speed": max(0.0, loc.speed),
      "timestamp": Int64(loc.timestamp.timeIntervalSince1970 * 1000.0),
    ])
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    resolvePendingLocations([
      "available": false,
      "latitude": 0.0,
      "longitude": 0.0,
      "accuracy": 0.0,
      "message": error.localizedDescription,
    ])
  }

  private func openSystemPrivacySettings(target: String) {
    let pane: String
    switch target {
    case "microphone": pane = "Privacy_Microphone"
    case "camera": pane = "Privacy_Camera"
    case "speech": pane = "Privacy_SpeechRecognition"
    case "location": pane = "Privacy_LocationServices"
    case "notifications":
      if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
        NSWorkspace.shared.open(url)
        return
      }
      pane = "Privacy"
    default: pane = "Privacy_AllFiles"
    }
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
      NSWorkspace.shared.open(url)
    }
  }

  // MARK: - Native SF Symbols Renderer (macOS 6,000+ Full Coverage)

  private static func parseSfSymbolColor(_ raw: Any) -> NSColor? {
    if let num = raw as? NSNumber {
      return gbColorFromArgb(num.intValue)
    }
    guard var hex = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
          !hex.isEmpty else {
      return nil
    }
    if hex.hasPrefix("#") {
      hex.removeFirst()
    } else if hex.lowercased().hasPrefix("0x") {
      hex.removeFirst(2)
    }
    if hex.count == 3 {
      let chars = Array(hex)
      hex = "FF\(chars[0])\(chars[0])\(chars[1])\(chars[1])\(chars[2])\(chars[2])"
    } else if hex.count == 4 {
      let chars = Array(hex)
      hex = "\(chars[0])\(chars[0])\(chars[1])\(chars[1])\(chars[2])\(chars[2])\(chars[3])\(chars[3])"
    } else if hex.count == 6 {
      hex = "FF\(hex)"
    } else if hex.count != 8 {
      return nil
    }
    guard let value = UInt64(hex, radix: 16) else { return nil }
    let a = CGFloat((value >> 24) & 0xFF) / 255.0
    let r = CGFloat((value >> 16) & 0xFF) / 255.0
    let g = CGFloat((value >> 8) & 0xFF) / 255.0
    let b = CGFloat(value & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
  }

  private static func parseSfSymbolWeight(_ raw: String?) -> NSFont.Weight {
    switch (raw ?? "regular").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "ultralight", "ultra_light", "w100":
      return .ultraLight
    case "thin", "w200":
      return .thin
    case "light", "w300":
      return .light
    case "medium", "w500":
      return .medium
    case "semibold", "semi_bold", "w600":
      return .semibold
    case "bold", "w700":
      return .bold
    case "heavy", "w800":
      return .heavy
    case "black", "w900":
      return .black
    default:
      return .regular
    }
  }

  private static func parseSfSymbolScale(_ raw: String?) -> NSImage.SymbolScale {
    switch (raw ?? "medium").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "small":
      return .small
    case "large":
      return .large
    default:
      return .medium
    }
  }

  private func renderSfSymbol(args: [String: Any], result: @escaping FlutterResult) {
    guard let rawName = args["name"] as? String else {
      result(nil)
      return
    }
    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 160 else {
      result(nil)
      return
    }
    for scalar in name.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
      result(nil)
      return
    }

    let rawPointSize = (args["pointSize"] as? NSNumber)?.doubleValue ?? 20.0
    let pointSize = CGFloat(max(6.0, min(256.0, rawPointSize.isFinite ? rawPointSize : 20.0)))
    let weight = Self.parseSfSymbolWeight(args["weight"] as? String)
    let scale = Self.parseSfSymbolScale(args["scale"] as? String)
    let renderingMode = ((args["renderingMode"] as? String) ?? "monochrome")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let defaultScale = Double(mainWindow?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
    let rawDpr = (args["devicePixelRatio"] as? NSNumber)?.doubleValue ?? defaultScale
    let dpr = CGFloat(max(1.0, min(4.0, rawDpr.isFinite ? rawDpr : defaultScale)))
    let variableValue: Double? = {
      guard let n = args["variableValue"] as? NSNumber else { return nil }
      let v = n.doubleValue
      return v.isFinite ? max(0.0, min(1.0, v)) : nil
    }()
    let parsedColors: [NSColor] = {
      guard let rawColors = args["colors"] as? [Any] else { return [] }
      return rawColors.compactMap { Self.parseSfSymbolColor($0) }
    }()

    let baseImage: NSImage?
    if #available(macOS 13.0, *), let varVal = variableValue {
      baseImage = NSImage(systemSymbolName: name, variableValue: varVal, accessibilityDescription: nil)
    } else {
      baseImage = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }
    guard let symbolImage = baseImage else {
      result(nil)
      return
    }

    var config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight, scale: scale)
    switch renderingMode {
    case "hierarchical":
      if let primary = parsedColors.first {
        config = config.applying(NSImage.SymbolConfiguration(hierarchicalColor: primary))
      }
    case "palette":
      if !parsedColors.isEmpty {
        config = config.applying(NSImage.SymbolConfiguration(paletteColors: parsedColors))
      }
    case "multicolor":
      config = config.applying(NSImage.SymbolConfiguration.preferringMulticolor())
    default:
      if #available(macOS 13.0, *) {
        config = config.applying(NSImage.SymbolConfiguration.preferringMonochrome())
      }
      if let primary = parsedColors.first {
        config = config.applying(NSImage.SymbolConfiguration(paletteColors: [primary]))
      }
    }

    let configuredImage = symbolImage.withSymbolConfiguration(config) ?? symbolImage
    let rawSize = configuredImage.size
    guard rawSize.width > 0, rawSize.height > 0, rawSize.width.isFinite, rawSize.height.isFinite else {
      result(nil)
      return
    }

    let maxPt = 1024.0 / dpr
    let clampRatio = min(1.0, maxPt / max(rawSize.width, rawSize.height))
    let canvasW = max(1.0, (rawSize.width * clampRatio).rounded(.up))
    let canvasH = max(1.0, (rawSize.height * clampRatio).rounded(.up))
    let pixelsW = max(1, Int((canvasW * dpr).rounded()))
    let pixelsH = max(1, Int((canvasH * dpr).rounded()))

    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: pixelsW,
      pixelsHigh: pixelsH,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    ) else {
      result(nil)
      return
    }
    rep.size = NSSize(width: canvasW, height: canvasH)

    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
      result(nil)
      return
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    NSColor.clear.setFill()
    NSRect(x: 0, y: 0, width: canvasW, height: canvasH).fill()

    let drawRect = NSRect(
      x: (canvasW - rawSize.width * clampRatio) * 0.5,
      y: (canvasH - rawSize.height * clampRatio) * 0.5,
      width: rawSize.width * clampRatio,
      height: rawSize.height * clampRatio
    )
    configuredImage.draw(
      in: drawRect,
      from: .zero,
      operation: .sourceOver,
      fraction: 1.0
    )
    ctx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()

    guard let pngData = rep.representation(using: .png, properties: [:]), !pngData.isEmpty else {
      result(nil)
      return
    }
    result(FlutterStandardTypedData(bytes: pngData))
  }

  // MARK: - Phase 3-A: Scripting System Bridges (LocalAuth / EventKit / Contacts / Vision OCR / Device Status)

  private static func mapBiometryType(_ type: LABiometryType) -> String {
    switch type {
    case .faceID:
      return "faceID"
    case .touchID:
      return "touchID"
    default:
      if #available(macOS 15.0, *), type == .opticID {
        return "opticID"
      }
      return "none"
    }
  }

  private func handleLocalAuthCanEvaluate(args: [String: Any], result: @escaping FlutterResult) {
    let allowDeviceCredential = (args["allowDeviceCredential"] as? Bool) ?? true
    let policy: LAPolicy = allowDeviceCredential
      ? .deviceOwnerAuthentication
      : .deviceOwnerAuthenticationWithBiometrics
    let context = LAContext()
    var authError: NSError?
    let canEvaluate = context.canEvaluatePolicy(policy, error: &authError)
    let biometryType = Self.mapBiometryType(context.biometryType)
    var payload: [String: Any] = [
      "ok": true,
      "canEvaluate": canEvaluate,
      "biometryType": biometryType,
    ]
    if let err = authError {
      payload["error"] = err.localizedDescription
    }
    result(payload)
  }

  private func handleLocalAuthAuthenticate(args: [String: Any], result: @escaping FlutterResult) {
    let reasonRaw = (args["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let reason = reasonRaw.isEmpty ? "验证身份以继续" : reasonRaw
    let allowDeviceCredential = (args["allowDeviceCredential"] as? Bool) ?? true
    let policy: LAPolicy = allowDeviceCredential
      ? .deviceOwnerAuthentication
      : .deviceOwnerAuthenticationWithBiometrics

    let context = LAContext()
    if let cancelTitle = args["cancelTitle"] as? String, !cancelTitle.isEmpty {
      context.localizedCancelTitle = cancelTitle
    }
    if let fallbackTitle = args["fallbackTitle"] as? String {
      context.localizedFallbackTitle = fallbackTitle
    }

    var authError: NSError?
    let canEvaluate = context.canEvaluatePolicy(policy, error: &authError)
    let biometryType = Self.mapBiometryType(context.biometryType)
    guard canEvaluate else {
      result([
        "ok": false,
        "biometryType": biometryType,
        "error": authError?.localizedDescription ?? "当前设备不支持本地身份验证",
      ])
      return
    }

    context.evaluatePolicy(policy, localizedReason: reason) { success, evalError in
      DispatchQueue.main.async {
        var payload: [String: Any] = [
          "ok": success,
          "biometryType": biometryType,
        ]
        if let err = evalError {
          payload["error"] = err.localizedDescription
        }
        result(payload)
      }
    }
  }

  private static func parseSystemBridgeDate(_ value: Any?) -> Date? {
    if let num = value as? NSNumber {
      let raw = num.doubleValue
      guard raw.isFinite else { return nil }
      let seconds = abs(raw) > 10_000_000_000 ? (raw / 1000.0) : raw
      return Date(timeIntervalSince1970: seconds)
    }
    if let str = value as? String {
      let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return nil }
      if let num = Double(trimmed), num.isFinite {
        let seconds = abs(num) > 10_000_000_000 ? (num / 1000.0) : num
        return Date(timeIntervalSince1970: seconds)
      }
      let fracFmt = ISO8601DateFormatter()
      fracFmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      if let d = fracFmt.date(from: trimmed) {
        return d
      }
      let baseFmt = ISO8601DateFormatter()
      baseFmt.formatOptions = [.withInternetDateTime]
      return baseFmt.date(from: trimmed)
    }
    return nil
  }

  private static func formatIsoDate(_ date: Date) -> String {
    let fmt = ISO8601DateFormatter()
    fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fmt.string(from: date)
  }

  private static func cgColorToHex(_ cgColor: CGColor?) -> String? {
    guard let cgColor = cgColor,
          let nsColor = NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB) else {
      return nil
    }
    var r: CGFloat = 0
    var g: CGFloat = 0
    var b: CGFloat = 0
    var a: CGFloat = 0
    nsColor.getRed(&r, green: &g, blue: &b, alpha: &a)
    return String(
      format: "#%02X%02X%02X",
      max(0, min(255, Int((r * 255.0).rounded()))),
      max(0, min(255, Int((g * 255.0).rounded()))),
      max(0, min(255, Int((b * 255.0).rounded())))
    )
  }

  private func ensureEventKitAccess(
    entityType: EKEntityType,
    completion: @escaping (Bool, String?) -> Void
  ) {
    if #available(macOS 14.0, *) {
      let status = EKEventStore.authorizationStatus(for: entityType)
      if status == .fullAccess {
        completion(true, nil)
        return
      }
      if status == .notDetermined {
        let handler: (Bool, Error?) -> Void = { granted, error in
          completion(granted, error?.localizedDescription)
        }
        if entityType == .event {
          eventStore.requestFullAccessToEvents(completion: handler)
        } else {
          eventStore.requestFullAccessToReminders(completion: handler)
        }
        return
      }
      completion(false, entityType == .event ? "未授予日历完全访问权限" : "未授予提醒事项完全访问权限")
    } else {
      let status = EKEventStore.authorizationStatus(for: entityType)
      if status == .authorized {
        completion(true, nil)
        return
      }
      if status == .notDetermined {
        eventStore.requestAccess(to: entityType) { granted, error in
          completion(granted, error?.localizedDescription)
        }
        return
      }
      completion(false, entityType == .event ? "未授予日历访问权限" : "未授予提醒事项访问权限")
    }
  }

  private static func serializeCalendar(_ cal: EKCalendar) -> [String: Any] {
    let typeName: String
    switch cal.type {
    case .local: typeName = "local"
    case .calDAV: typeName = "calDAV"
    case .exchange: typeName = "exchange"
    case .subscription: typeName = "subscription"
    case .birthday: typeName = "birthday"
    @unknown default: typeName = "unknown"
    }
    var item: [String: Any] = [
      "id": cal.calendarIdentifier,
      "title": cal.title,
      "type": typeName,
      "allowsContentModifications": cal.allowsContentModifications,
      "source": cal.source?.title ?? "",
    ]
    if let hex = cgColorToHex(cal.cgColor) {
      item["color"] = hex
    }
    return item
  }

  private static func serializeEvent(_ event: EKEvent) -> [String: Any] {
    let start = event.startDate ?? Date()
    let end = event.endDate ?? start
    var item: [String: Any] = [
      "id": event.eventIdentifier ?? "",
      "calendarId": event.calendar?.calendarIdentifier ?? "",
      "title": event.title ?? "",
      "startDate": formatIsoDate(start),
      "endDate": formatIsoDate(end),
      "startTimestampMs": Int64((start.timeIntervalSince1970 * 1000.0).rounded()),
      "endTimestampMs": Int64((end.timeIntervalSince1970 * 1000.0).rounded()),
      "isAllDay": event.isAllDay,
    ]
    if let notes = event.notes, !notes.isEmpty {
      item["notes"] = notes
    }
    if let location = event.location, !location.isEmpty {
      item["location"] = location
    }
    if let url = event.url?.absoluteString, !url.isEmpty {
      item["url"] = url
    }
    return item
  }

  private static func serializeReminder(_ rem: EKReminder) -> [String: Any] {
    var item: [String: Any] = [
      "id": rem.calendarItemIdentifier,
      "calendarId": rem.calendar?.calendarIdentifier ?? "",
      "title": rem.title ?? "",
      "isCompleted": rem.isCompleted,
      "priority": rem.priority,
    ]
    if let notes = rem.notes, !notes.isEmpty {
      item["notes"] = notes
    }
    if let dueComps = rem.dueDateComponents, let dueDate = Calendar.current.date(from: dueComps) {
      item["dueDate"] = formatIsoDate(dueDate)
      item["dueTimestampMs"] = Int64((dueDate.timeIntervalSince1970 * 1000.0).rounded())
    }
    if let compDate = rem.completionDate {
      item["completionDate"] = formatIsoDate(compDate)
      item["completionTimestampMs"] = Int64((compDate.timeIntervalSince1970 * 1000.0).rounded())
    }
    return item
  }

  private func handleCalendarListCalendars(args: [String: Any], result: @escaping FlutterResult) {
    let rawEntity = (args["entityType"] as? String)?.lowercased() ?? "event"
    let entityType: EKEntityType = (rawEntity == "reminder") ? .reminder : .event
    ensureEventKitAccess(entityType: entityType) { [weak self] granted, errMsg in
      guard let self = self else {
        DispatchQueue.main.async { result(["ok": false, "error": "桥接实例已释放"]) }
        return
      }
      guard granted else {
        DispatchQueue.main.async {
          result([
            "ok": false,
            "permissionDenied": true,
            "error": errMsg ?? "未授予日历访问权限",
          ])
        }
        return
      }
      self.eventKitQueue.async {
        let calendars = self.eventStore.calendars(for: entityType).map { Self.serializeCalendar($0) }
        DispatchQueue.main.async {
          result(["ok": true, "calendars": calendars])
        }
      }
    }
  }

  private func handleCalendarListEvents(args: [String: Any], result: @escaping FlutterResult) {
    let now = Date()
    let startDate = Self.parseSystemBridgeDate(args["startDate"]) ?? now.addingTimeInterval(-7 * 86400)
    let endDate = Self.parseSystemBridgeDate(args["endDate"]) ?? now.addingTimeInterval(30 * 86400)
    let safeEndDate = endDate >= startDate ? endDate : startDate.addingTimeInterval(86400)
    let calendarIds = (args["calendarIds"] as? [String])?.filter { !$0.isEmpty }
    let limit = max(1, min(1000, (args["limit"] as? NSNumber)?.intValue ?? 200))

    ensureEventKitAccess(entityType: .event) { [weak self] granted, errMsg in
      guard let self = self else {
        DispatchQueue.main.async { result(["ok": false, "error": "桥接实例已释放"]) }
        return
      }
      guard granted else {
        DispatchQueue.main.async {
          result([
            "ok": false,
            "permissionDenied": true,
            "error": errMsg ?? "未授予日历访问权限",
          ])
        }
        return
      }
      self.eventKitQueue.async {
        var targetCalendars: [EKCalendar]? = nil
        if let ids = calendarIds, !ids.isEmpty {
          let idSet = Set(ids)
          let matchedCalendars = self.eventStore.calendars(for: .event).filter { idSet.contains($0.calendarIdentifier) }
          guard !matchedCalendars.isEmpty else {
            DispatchQueue.main.async {
              result(["ok": true, "events": []])
            }
            return
          }
          targetCalendars = matchedCalendars
        }
        let predicate = self.eventStore.predicateForEvents(
          withStart: startDate,
          end: safeEndDate,
          calendars: targetCalendars
        )
        let events = self.eventStore.events(matching: predicate)
          .sorted { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
          .prefix(limit)
          .map { Self.serializeEvent($0) }
        DispatchQueue.main.async {
          result(["ok": true, "events": Array(events)])
        }
      }
    }
  }

  private func handleCalendarCreateEvent(args: [String: Any], result: @escaping FlutterResult) {
    let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else {
      result(["ok": false, "error": "日程标题不能为空"])
      return
    }
    let startDate = Self.parseSystemBridgeDate(args["startDate"]) ?? Date()
    let endDate = Self.parseSystemBridgeDate(args["endDate"]) ?? startDate.addingTimeInterval(3600)
    let safeEndDate = endDate >= startDate ? endDate : startDate.addingTimeInterval(3600)
    let notes = args["notes"] as? String
    let location = args["location"] as? String
    let urlString = args["url"] as? String
    var validatedEventUrl: URL? = nil
    if let rawUrl = urlString?.trimmingCharacters(in: .whitespacesAndNewlines), !rawUrl.isEmpty {
      switch gbValidateExternalOpenUrl(rawUrl) {
      case .allowed(let url):
        validatedEventUrl = url
      case .rejected(let reason):
        result(["ok": false, "error": "日程链接协议不受支持或无效: \(reason)"])
        return
      }
    }
    let isAllDay = (args["isAllDay"] as? Bool) ?? false
    let calendarId = args["calendarId"] as? String

    ensureEventKitAccess(entityType: .event) { [weak self] granted, errMsg in
      guard let self = self else {
        DispatchQueue.main.async { result(["ok": false, "error": "桥接实例已释放"]) }
        return
      }
      guard granted else {
        DispatchQueue.main.async {
          result([
            "ok": false,
            "permissionDenied": true,
            "error": errMsg ?? "未授予日历访问权限",
          ])
        }
        return
      }
      self.eventKitQueue.async {
        let targetCalendar: EKCalendar?
        if let cid = calendarId, !cid.isEmpty {
          targetCalendar = self.eventStore.calendar(withIdentifier: cid)
        } else {
          targetCalendar = self.eventStore.defaultCalendarForNewEvents
        }
        guard let cal = targetCalendar else {
          DispatchQueue.main.async { result(["ok": false, "error": "未找到可用的目标日历"]) }
          return
        }
        let event = EKEvent(eventStore: self.eventStore)
        event.calendar = cal
        event.title = title
        event.startDate = startDate
        event.endDate = safeEndDate
        event.isAllDay = isAllDay
        if let notes = notes { event.notes = notes }
        if let location = location { event.location = location }
        if let parsedUrl = validatedEventUrl { event.url = parsedUrl }
        do {
          try self.eventStore.save(event, span: .thisEvent, commit: true)
          let serialized = Self.serializeEvent(event)
          DispatchQueue.main.async {
            result([
              "ok": true,
              "id": event.eventIdentifier ?? "",
              "event": serialized,
            ])
          }
        } catch {
          DispatchQueue.main.async {
            result(["ok": false, "error": error.localizedDescription])
          }
        }
      }
    }
  }

  private func handleCalendarDeleteEvent(args: [String: Any], result: @escaping FlutterResult) {
    let eventId = ((args["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !eventId.isEmpty else {
      result(["ok": false, "error": "缺少日程 id"])
      return
    }
    ensureEventKitAccess(entityType: .event) { [weak self] granted, errMsg in
      guard let self = self else {
        DispatchQueue.main.async { result(["ok": false, "error": "桥接实例已释放"]) }
        return
      }
      guard granted else {
        DispatchQueue.main.async {
          result([
            "ok": false,
            "permissionDenied": true,
            "error": errMsg ?? "未授予日历访问权限",
          ])
        }
        return
      }
      self.eventKitQueue.async {
        guard let event = self.eventStore.event(withIdentifier: eventId) else {
          DispatchQueue.main.async {
            result(["ok": false, "error": "未找到对应日程"])
          }
          return
        }
        do {
          try self.eventStore.remove(event, span: .thisEvent, commit: true)
          DispatchQueue.main.async {
            result(["ok": true, "deleted": true, "id": eventId])
          }
        } catch {
          DispatchQueue.main.async {
            result(["ok": false, "error": error.localizedDescription])
          }
        }
      }
    }
  }

  private func handleReminderList(args: [String: Any], result: @escaping FlutterResult) {
    let completedFilter = args["completed"] as? Bool
    let calendarIds = (args["calendarIds"] as? [String])?.filter { !$0.isEmpty }
    let limit = max(1, min(1000, (args["limit"] as? NSNumber)?.intValue ?? 200))

    ensureEventKitAccess(entityType: .reminder) { [weak self] granted, errMsg in
      guard let self = self else {
        DispatchQueue.main.async { result(["ok": false, "error": "桥接实例已释放"]) }
        return
      }
      guard granted else {
        DispatchQueue.main.async {
          result([
            "ok": false,
            "permissionDenied": true,
            "error": errMsg ?? "未授予提醒事项访问权限",
          ])
        }
        return
      }
      self.eventKitQueue.async {
        var targetCalendars: [EKCalendar]? = nil
        if let ids = calendarIds, !ids.isEmpty {
          let idSet = Set(ids)
          let matchedCalendars = self.eventStore.calendars(for: .reminder).filter { idSet.contains($0.calendarIdentifier) }
          guard !matchedCalendars.isEmpty else {
            DispatchQueue.main.async {
              result(["ok": true, "reminders": []])
            }
            return
          }
          targetCalendars = matchedCalendars
        }
        let predicate: NSPredicate
        if let completed = completedFilter {
          if completed {
            predicate = self.eventStore.predicateForCompletedReminders(
              withCompletionDateStarting: nil,
              ending: nil,
              calendars: targetCalendars
            )
          } else {
            predicate = self.eventStore.predicateForIncompleteReminders(
              withDueDateStarting: nil,
              ending: nil,
              calendars: targetCalendars
            )
          }
        } else {
          predicate = self.eventStore.predicateForReminders(in: targetCalendars)
        }
        self.eventStore.fetchReminders(matching: predicate) { reminders in
          let mapped = (reminders ?? []).prefix(limit).map { Self.serializeReminder($0) }
          DispatchQueue.main.async {
            result(["ok": true, "reminders": Array(mapped)])
          }
        }
      }
    }
  }

  private func handleReminderCreate(args: [String: Any], result: @escaping FlutterResult) {
    let title = ((args["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else {
      result(["ok": false, "error": "提醒标题不能为空"])
      return
    }
    let notes = args["notes"] as? String
    let dueDate = Self.parseSystemBridgeDate(args["dueDate"])
    let priority = max(0, min(9, (args["priority"] as? NSNumber)?.intValue ?? 0))
    let calendarId = args["calendarId"] as? String

    ensureEventKitAccess(entityType: .reminder) { [weak self] granted, errMsg in
      guard let self = self else {
        DispatchQueue.main.async { result(["ok": false, "error": "桥接实例已释放"]) }
        return
      }
      guard granted else {
        DispatchQueue.main.async {
          result([
            "ok": false,
            "permissionDenied": true,
            "error": errMsg ?? "未授予提醒事项访问权限",
          ])
        }
        return
      }
      self.eventKitQueue.async {
        let targetCalendar: EKCalendar?
        if let cid = calendarId, !cid.isEmpty {
          targetCalendar = self.eventStore.calendar(withIdentifier: cid)
        } else {
          targetCalendar = self.eventStore.defaultCalendarForNewReminders()
        }
        guard let cal = targetCalendar else {
          DispatchQueue.main.async { result(["ok": false, "error": "未找到可用的提醒列表"]) }
          return
        }
        let reminder = EKReminder(eventStore: self.eventStore)
        reminder.calendar = cal
        reminder.title = title
        if let notes = notes { reminder.notes = notes }
        reminder.priority = priority
        if let due = dueDate {
          reminder.dueDateComponents = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: due
          )
        }
        do {
          try self.eventStore.save(reminder, commit: true)
          let serialized = Self.serializeReminder(reminder)
          DispatchQueue.main.async {
            result([
              "ok": true,
              "id": reminder.calendarItemIdentifier,
              "reminder": serialized,
            ])
          }
        } catch {
          DispatchQueue.main.async {
            result(["ok": false, "error": error.localizedDescription])
          }
        }
      }
    }
  }

  private func handleReminderComplete(args: [String: Any], result: @escaping FlutterResult) {
    let reminderId = ((args["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !reminderId.isEmpty else {
      result(["ok": false, "error": "缺少提醒 id"])
      return
    }
    let completed = (args["completed"] as? Bool) ?? true
    ensureEventKitAccess(entityType: .reminder) { [weak self] granted, errMsg in
      guard let self = self else {
        DispatchQueue.main.async { result(["ok": false, "error": "桥接实例已释放"]) }
        return
      }
      guard granted else {
        DispatchQueue.main.async {
          result([
            "ok": false,
            "permissionDenied": true,
            "error": errMsg ?? "未授予提醒事项访问权限",
          ])
        }
        return
      }
      self.eventKitQueue.async {
        guard let reminder = self.eventStore.calendarItem(withIdentifier: reminderId) as? EKReminder else {
          DispatchQueue.main.async {
            result(["ok": false, "error": "未找到对应提醒事项"])
          }
          return
        }
        reminder.isCompleted = completed
        reminder.completionDate = completed ? Date() : nil
        do {
          try self.eventStore.save(reminder, commit: true)
          DispatchQueue.main.async {
            result([
              "ok": true,
              "id": reminderId,
              "isCompleted": completed,
            ])
          }
        } catch {
          DispatchQueue.main.async {
            result(["ok": false, "error": error.localizedDescription])
          }
        }
      }
    }
  }

  private func ensureContactsAccess(completion: @escaping (Bool, String?) -> Void) {
    let status = CNContactStore.authorizationStatus(for: .contacts)
    if status == .authorized {
      completion(true, nil)
      return
    }
    if status == .notDetermined {
      CNContactStore().requestAccess(for: .contacts) { granted, error in
        completion(granted, error?.localizedDescription)
      }
      return
    }
    completion(false, "未授予通讯录访问权限")
  }

  private static func serializeContact(_ c: CNContact) -> [String: Any] {
    let phones = c.phoneNumbers.map { $0.value.stringValue }.filter { !$0.isEmpty }
    let emails = c.emailAddresses.map { String($0.value) }.filter { !$0.isEmpty }
    let display = [c.givenName, c.familyName]
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    return [
      "id": c.identifier,
      "givenName": c.givenName,
      "familyName": c.familyName,
      "displayName": display.isEmpty ? c.organizationName : display,
      "organization": c.organizationName,
      "phones": phones,
      "emails": emails,
    ]
  }

  private static let safeContactKeys: [CNKeyDescriptor] = [
    CNContactIdentifierKey as CNKeyDescriptor,
    CNContactGivenNameKey as CNKeyDescriptor,
    CNContactFamilyNameKey as CNKeyDescriptor,
    CNContactOrganizationNameKey as CNKeyDescriptor,
    CNContactPhoneNumbersKey as CNKeyDescriptor,
    CNContactEmailAddressesKey as CNKeyDescriptor,
  ]

  private func handleContactsSearch(args: [String: Any], result: @escaping FlutterResult) {
    let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let limit = max(1, min(500, (args["limit"] as? NSNumber)?.intValue ?? 50))
    ensureContactsAccess { granted, errMsg in
      guard granted else {
        DispatchQueue.main.async {
          result([
            "ok": false,
            "permissionDenied": true,
            "error": errMsg ?? "未授予通讯录访问权限",
          ])
        }
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let store = CNContactStore()
        let request = CNContactFetchRequest(keysToFetch: Self.safeContactKeys)
        let needle = query.lowercased()
        var matched: [[String: Any]] = []
        do {
          try store.enumerateContacts(with: request) { contact, stop in
            if needle.isEmpty {
              matched.append(Self.serializeContact(contact))
            } else {
              let fullName = "\(contact.givenName) \(contact.familyName) \(contact.familyName)\(contact.givenName)".lowercased()
              let org = contact.organizationName.lowercased()
              let phoneMatch = contact.phoneNumbers.contains { $0.value.stringValue.lowercased().contains(needle) }
              let emailMatch = contact.emailAddresses.contains { String($0.value).lowercased().contains(needle) }
              if fullName.contains(needle) || org.contains(needle) || phoneMatch || emailMatch {
                matched.append(Self.serializeContact(contact))
              }
            }
            if matched.count >= limit {
              stop.pointee = true
            }
          }
          DispatchQueue.main.async {
            result(["ok": true, "contacts": matched, "total": matched.count])
          }
        } catch {
          DispatchQueue.main.async {
            result(["ok": false, "error": error.localizedDescription])
          }
        }
      }
    }
  }

  private func handleContactsGetAll(args: [String: Any], result: @escaping FlutterResult) {
    let limit = max(1, min(1000, (args["limit"] as? NSNumber)?.intValue ?? 200))
    let offset = max(0, (args["offset"] as? NSNumber)?.intValue ?? 0)
    ensureContactsAccess { granted, errMsg in
      guard granted else {
        DispatchQueue.main.async {
          result([
            "ok": false,
            "permissionDenied": true,
            "error": errMsg ?? "未授予通讯录访问权限",
          ])
        }
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let store = CNContactStore()
        let request = CNContactFetchRequest(keysToFetch: Self.safeContactKeys)
        var items: [[String: Any]] = []
        var total = 0
        do {
          try store.enumerateContacts(with: request) { contact, _ in
            if total >= offset && items.count < limit {
              items.append(Self.serializeContact(contact))
            }
            total += 1
          }
          DispatchQueue.main.async {
            result(["ok": true, "contacts": items, "total": total])
          }
        } catch {
          DispatchQueue.main.async {
            result(["ok": false, "error": error.localizedDescription])
          }
        }
      }
    }
  }

  private static func loadVisionImageData(args: [String: Any]) -> (data: Data?, error: String?) {
    let maxBytes = clipboardMaxBytes
    if let typed = args["bytes"] as? FlutterStandardTypedData {
      guard !typed.data.isEmpty, typed.data.count <= maxBytes else {
        return (nil, "图片数据为空或超过 32MB 限制")
      }
      return (typed.data, nil)
    }
    if let rawBase64 = args["base64"] as? String {
      let trimmed = rawBase64.trimmingCharacters(in: .whitespacesAndNewlines)
      let payload: String
      if let commaIdx = trimmed.firstIndex(of: ","), trimmed.hasPrefix("data:") {
        payload = String(trimmed[trimmed.index(after: commaIdx)...])
      } else {
        payload = trimmed
      }
      let maxBase64Bytes = (maxBytes * 4 / 3) + 16
      guard !payload.isEmpty, payload.utf8.count <= maxBase64Bytes else {
        return (nil, "Base64 图片数据为空或超过 32MB 限制")
      }
      guard let decoded = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
            !decoded.isEmpty,
            decoded.count <= maxBytes else {
        return (nil, "Base64 图片解码失败或超过 32MB 限制")
      }
      return (decoded, nil)
    }
    if let rawPath = args["path"] as? String {
      let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, !trimmed.contains("\0"), trimmed.hasPrefix("/") else {
        return (nil, "图片路径无效")
      }
      let resolvedUrl = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath()
      let allowedRoots = gbDefaultMacAudioAllowedLocalRoots()
      guard allowedRoots.contains(where: {
        gbIsPathStrictlyInsideDirectory(candidateURL: resolvedUrl, rootDirectoryURL: $0)
      }) else {
        return (nil, "图片路径超出允许的沙盒目录")
      }
      switch Self.readBoundedFileData(at: resolvedUrl, maxBytes: maxBytes) {
      case .ok(let data):
        guard !data.isEmpty, data.count <= maxBytes else {
          return (nil, "图片文件为空或超过 32MB 限制")
        }
        return (data, nil)
      case .tooLarge:
        return (nil, "图片文件超过 32MB 限制")
      case .notRegularFile:
        return (nil, "图片文件不存在或不是常规文件")
      case .unreadable:
        return (nil, "无法读取图片文件")
      }
    }
    return (nil, "缺少图片输入（需提供 base64、bytes 或 path）")
  }

  private func handleVisionRecognizeText(args: [String: Any], result: @escaping FlutterResult) {
    let accurate = (args["accurate"] as? Bool) ?? true
    let usesLanguageCorrection = (args["usesLanguageCorrection"] as? Bool) ?? true
    let languages = (args["languages"] as? [String])?.filter { !$0.isEmpty } ?? []

    DispatchQueue.global(qos: .userInitiated).async {
      let loaded = Self.loadVisionImageData(args: args)
      guard let imageData = loaded.data else {
        DispatchQueue.main.async {
          result(["ok": false, "error": loaded.error ?? "图片数据无效"])
        }
        return
      }

      let request = VNRecognizeTextRequest()
      request.recognitionLevel = accurate ? .accurate : .fast
      request.usesLanguageCorrection = usesLanguageCorrection
      if #available(macOS 13.0, *) {
        request.automaticallyDetectsLanguage = true
      }
      if !languages.isEmpty {
        request.recognitionLanguages = languages
      }

      let handler = VNImageRequestHandler(data: imageData, options: [:])
      do {
        try handler.perform([request])
        let observations = request.results ?? []
        var lines: [String] = []
        var blocks: [[String: Any]] = []
        for obs in observations {
          guard let candidate = obs.topCandidates(1).first else { continue }
          let box = obs.boundingBox
          let topY = max(0.0, min(1.0, 1.0 - box.origin.y - box.size.height))
          lines.append(candidate.string)
          blocks.append([
            "text": candidate.string,
            "confidence": Double(candidate.confidence),
            "boundingBox": [
              "x": Double(box.origin.x),
              "y": Double(topY),
              "width": Double(box.size.width),
              "height": Double(box.size.height),
            ],
          ])
        }
        DispatchQueue.main.async {
          result([
            "ok": true,
            "text": lines.joined(separator: "\n"),
            "blocks": blocks,
          ])
        }
      } catch {
        DispatchQueue.main.async {
          result(["ok": false, "error": error.localizedDescription])
        }
      }
    }
  }

  private static func readMacBatteryStatus() -> (level: Double, state: String) {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
      return (-1.0, "unknown")
    }
    for src in sources {
      guard let desc = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any] else {
        continue
      }
      guard let current = (desc[kIOPSCurrentCapacityKey as String] as? NSNumber)?.doubleValue,
            let maxCap = (desc[kIOPSMaxCapacityKey as String] as? NSNumber)?.doubleValue,
            maxCap > 0 else {
        continue
      }
      let level = max(0.0, min(1.0, current / maxCap))
      let isCharging = (desc[kIOPSIsChargingKey as String] as? Bool) ?? false
      let isCharged = (desc[kIOPSIsChargedKey as String] as? Bool) ?? false
      let powerState = desc[kIOPSPowerSourceStateKey as String] as? String
      let state: String
      if isCharged || (level >= 0.999 && powerState == (kIOPSACPowerValue as String)) {
        state = "full"
      } else if isCharging {
        state = "charging"
      } else if powerState == (kIOPSBatteryPowerValue as String) {
        state = "unplugged"
      } else if powerState == (kIOPSACPowerValue as String) {
        state = "charging"
      } else {
        state = "unknown"
      }
      return (level, state)
    }
    return (-1.0, "unknown")
  }

  private func handleDeviceGetStatus(result: @escaping FlutterResult) {
    let battery = Self.readMacBatteryStatus()
    let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    let frame = (mainWindow?.screen ?? NSScreen.main)?.frame ?? .zero
    let orientation: String
    if frame.width > 0 && frame.height > 0 {
      orientation = frame.width >= frame.height ? "landscapeLeft" : "portrait"
    } else {
      orientation = "unknown"
    }
    result([
      "ok": true,
      "batteryLevel": battery.level,
      "batteryState": battery.state,
      "isLowPowerMode": isLowPower,
      "brightness": -1.0,
      "orientation": orientation,
      "platform": "macos",
    ])
  }

  private func handleDeviceSetBrightness(args: [String: Any], result: @escaping FlutterResult) {
    result([
      "ok": false,
      "unsupported": true,
      "error": "macOS 不支持通过公开应用 API 修改屏幕亮度",
    ])
  }
}
