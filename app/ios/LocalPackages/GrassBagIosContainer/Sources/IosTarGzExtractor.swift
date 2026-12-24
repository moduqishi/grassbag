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

public enum IosDownloadError: LocalizedError, Equatable {
  case releaseAssetNotFound(releaseTag: String, artifactName: String, hosts: [String])
  case httpStatus(code: Int, host: String)
  case networkUnreachable(host: String, reason: String)
  case insufficientDiskSpace(requiredMB: Int64, availableMB: Int64)
  case invalidMirrorUrl(String)
  case invalidResponse(host: String, reason: String)
  case noAvailableSource(filename: String)
  case allMirrorsFailed(label: String, releaseTag: String, allNotFound: Bool, summary: String)
  case cancelled

  public var isNotFound: Bool {
    switch self {
    case .releaseAssetNotFound:
      return true
    case let .httpStatus(code, _):
      return code == 404
    case let .allMirrorsFailed(_, _, allNotFound, _):
      return allNotFound
    default:
      return false
    }
  }

  public var isDiskSpaceError: Bool {
    if case .insufficientDiskSpace = self { return true }
    return false
  }

  public var errorDescription: String? {
    switch self {
    case let .releaseAssetNotFound(releaseTag, _, _):
      let tagSuffix = releaseTag.isEmpty ? "" : "（版本 \(releaseTag)）"
      return "远端运行包未就绪或资产不存在（HTTP 404）\(tagSuffix)。请切换可用下载源，或稍后等待发布完成。"
    case let .httpStatus(code, host):
      let target = host.isEmpty ? "下载源" : "下载源 \(host)"
      switch code {
      case 404:
        return "\(target) 返回 HTTP 404（远端资产不存在）"
      case 403, 429:
        return "\(target) 拒绝访问或触发限流（HTTP \(code)）"
      case 416:
        return "\(target) 拒绝断点续传偏移（HTTP 416）"
      case 500...599:
        return "\(target) 服务暂不可用（HTTP \(code)）"
      default:
        return "\(target) 返回异常状态（HTTP \(code)）"
      }
    case let .networkUnreachable(host, reason):
      let target = host.isEmpty ? "下载源" : "下载源 \(host)"
      return "\(target) 网络或 TLS 不可达（\(reason)）"
    case let .insufficientDiskSpace(requiredMB, availableMB):
      if requiredMB > 0 {
        return "本地磁盘空间不足（需要约 \(requiredMB) MB，当前可用 \(availableMB) MB），请清理空间后重试。"
      }
      return "本地磁盘空间不足，请清理设备存储空间后重试。"
    case let .invalidMirrorUrl(msg):
      return msg
    case let .invalidResponse(host, reason):
      let target = host.isEmpty ? "下载源" : "下载源 \(host)"
      return "\(target) 响应异常（\(reason)）"
    case let .noAvailableSource(filename):
      return "无可用的安全下载源（\(filename)），请检查下载源配置。"
    case let .allMirrorsFailed(label, releaseTag, allNotFound, summary):
      if allNotFound {
        let tagSuffix = releaseTag.isEmpty ? "" : "（版本 \(releaseTag)）"
        return "远端运行包未就绪或资产不存在（全部下载源均返回 HTTP 404）\(tagSuffix)。请切换下载源或稍后重试。"
      }
      return "下载 \(label) 失败：\(summary)。可尝试切换下载源或检查网络后重试。"
    case .cancelled:
      return "已取消下载"
    }
  }
}

public enum IosRuntimeDownloadPolicy {
  public static let defaultMirrorPrefixes: [String] = [
    "https://gh-proxy.com/",
    "https://gh-proxy.org/",
  ]

  public static let retiredMirrorHosts: Set<String> = [
    "ghfast.top",
  ]

  public static let maxRedirectHops: Int = 8
  public static let maxArchiveBytes: Int64 = 512 * 1024 * 1024

  private static func normalizeHostForPolicy(_ rawHost: String) -> String {
    var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
      host = String(host.dropFirst().dropLast())
    }
    while host.hasSuffix(".") {
      host.removeLast()
    }
    return host
  }

  private static func tryParseLegacyIpv4(_ host: String) -> [UInt8]? {
    if host.isEmpty { return nil }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard !parts.isEmpty, parts.count <= 4 else { return nil }
    var values: [UInt64] = []
    values.reserveCapacity(parts.count)
    for part in parts {
      if part.isEmpty { return nil }
      let parsed: UInt64?
      if part.hasPrefix("0x") {
        let hex = part.dropFirst(2)
        guard !hex.isEmpty, hex.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
          return nil
        }
        parsed = UInt64(hex, radix: 16)
      } else if part.count > 1 && part.hasPrefix("0") {
        guard part.allSatisfy({ $0 >= "0" && $0 <= "7" }) else {
          return nil
        }
        parsed = UInt64(part, radix: 8)
      } else {
        guard part.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
          return nil
        }
        parsed = UInt64(part, radix: 10)
      }
      guard let value = parsed, value <= UInt64(UInt32.max) else {
        return nil
      }
      values.append(value)
    }
    for i in 0..<(values.count - 1) {
      if values[i] > 255 { return nil }
    }
    let maxLast: UInt64 = 1 << UInt64(8 * (5 - values.count))
    guard let lastValue = values.last, lastValue < maxLast else {
      return nil
    }
    var ipv4 = lastValue
    for i in 0..<(values.count - 1) {
      ipv4 += values[i] << UInt64(8 * (3 - i))
    }
    return [
      UInt8((ipv4 >> 24) & 0xff),
      UInt8((ipv4 >> 16) & 0xff),
      UInt8((ipv4 >> 8) & 0xff),
      UInt8(ipv4 & 0xff),
    ]
  }

  private static func parseIpLiteral(_ normalizedHost: String) -> (isIpv6: Bool, bytes: [UInt8])? {
    if normalizedHost.isEmpty { return nil }
    let stripped: String
    if let pctIdx = normalizedHost.firstIndex(of: "%") {
      stripped = String(normalizedHost[..<pctIdx])
    } else {
      stripped = normalizedHost
    }
    if stripped.isEmpty { return nil }
    if let v4 = tryParseLegacyIpv4(stripped) {
      return (false, v4)
    }
    var addr6 = in6_addr()
    if stripped.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
      let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
      if bytes.count == 16 {
        return (true, bytes)
      }
    }
    return nil
  }

  private static let awsIpv6ImdsBytes: [UInt8] = [
    0xfd, 0x00, 0x0e, 0xc2,
    0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x02, 0x54,
  ]

  private static func extractEmbeddedIpv4FromIpv6(_ raw: [UInt8]) -> [UInt8]? {
    guard raw.count == 16 else { return nil }
    let first8Zero = raw[0..<8].allSatisfy { $0 == 0 }
    if first8Zero {
      // RFC 2765 SIIT IPv4-translated IPv6 (::ffff:0:a.b.c.d)
      if raw[8] == 0xff && raw[9] == 0xff && raw[10] == 0x00 && raw[11] == 0x00 {
        return Array(raw[12..<16])
      }
      if raw[8] == 0x00 && raw[9] == 0x00 {
        // IPv4-mapped IPv6 (::ffff:a.b.c.d)
        if raw[10] == 0xff && raw[11] == 0xff {
          return Array(raw[12..<16])
        }
        // IPv4-compatible IPv6 (::a.b.c.d), excluding :: and ::1
        if raw[10] == 0x00 && raw[11] == 0x00
            && (raw[12] != 0 || raw[13] != 0 || raw[14] != 0 || raw[15] > 1) {
          return Array(raw[12..<16])
        }
      }
    }
    // NAT64 Well-Known Prefix (64:ff9b::/96, RFC 6052)
    if raw[0] == 0x00 && raw[1] == 0x64 && raw[2] == 0xff && raw[3] == 0x9b
        && raw[4..<12].allSatisfy({ $0 == 0 }) {
      return Array(raw[12..<16])
    }
    // NAT64 Local-Use Prefix (64:ff9b:1::/96, RFC 8215)
    if raw[0] == 0x00 && raw[1] == 0x64 && raw[2] == 0xff && raw[3] == 0x9b
        && raw[4] == 0x00 && raw[5] == 0x01 && raw[6..<12].allSatisfy({ $0 == 0 }) {
      return Array(raw[12..<16])
    }
    // 6to4 (2002::/16, RFC 3056): embedded IPv4 occupies bytes 2..<6
    if raw[0] == 0x20 && raw[1] == 0x02 {
      return Array(raw[2..<6])
    }
    // Teredo (2001:0000::/32, RFC 4380): client IPv4 is bitwise-inverted in the last 4 bytes
    if raw[0] == 0x20 && raw[1] == 0x01 && raw[2] == 0x00 && raw[3] == 0x00 {
      return [
        raw[12] ^ 0xff,
        raw[13] ^ 0xff,
        raw[14] ^ 0xff,
        raw[15] ^ 0xff,
      ]
    }
    return nil
  }

  private static func isLinkLocalOrMetadataOrReservedIpv4(_ v4: [UInt8]) -> Bool {
    guard v4.count == 4 else { return false }
    // Link-local / AWS / GCP / Azure IPv4 IMDS: 169.254.0.0/16
    if v4[0] == 169 && v4[1] == 254 { return true }
    // Alibaba Cloud IMDS: 100.100.100.200
    if v4[0] == 100 && v4[1] == 100 && v4[2] == 100 && v4[3] == 200 { return true }
    // RFC 6890 IETF Protocol Assignments (192.0.0.0/24) & RFC 5737 TEST-NET-1 (192.0.2.0/24)
    if v4[0] == 192 && v4[1] == 0 && (v4[2] == 0 || v4[2] == 2) { return true }
    // RFC 7526 6to4 Relay Anycast (192.88.99.0/24)
    if v4[0] == 192 && v4[1] == 88 && v4[2] == 99 { return true }
    // RFC 2544 Benchmarking (198.18.0.0/15)
    if v4[0] == 198 && (v4[1] == 18 || v4[1] == 19) { return true }
    // RFC 5737 TEST-NET-2 (198.51.100.0/24)
    if v4[0] == 198 && v4[1] == 51 && v4[2] == 100 { return true }
    // RFC 5737 TEST-NET-3 (203.0.113.0/24)
    if v4[0] == 203 && v4[1] == 0 && v4[2] == 113 { return true }
    // Multicast (224.0.0.0/4) & Reserved / Broadcast (240.0.0.0/4)
    if v4[0] >= 224 { return true }
    return false
  }

  private static func isPrivateIpv4(_ v4: [UInt8]) -> Bool {
    guard v4.count == 4 else { return false }
    if v4[0] == 10 { return true }
    if v4[0] == 172 && (16...31).contains(v4[1]) { return true }
    if v4[0] == 192 && v4[1] == 168 { return true }
    // CGNAT (RFC 6598): 100.64.0.0/10
    if v4[0] == 100 && (64...127).contains(v4[1]) { return true }
    return false
  }

  private static func hasEmbeddedUserInfo(_ url: URL) -> Bool {
    if url.user != nil || url.password != nil {
      return true
    }
    if let comps = URLComponents(url: url, resolvingAgainstBaseURL: true),
       comps.user != nil || comps.password != nil {
      return true
    }
    return false
  }

  public static func isLoopbackHost(_ rawHost: String) -> Bool {
    let host = normalizeHostForPolicy(rawHost)
    if host.isEmpty { return false }
    if host == "localhost"
        || (host.hasSuffix(".localhost") && !host.hasPrefix(".") && !host.contains("..")) {
      return true
    }
    guard let ip = parseIpLiteral(host) else { return false }
    if !ip.isIpv6 {
      return ip.bytes[0] == 127
    }
    if ip.bytes[0..<15].allSatisfy({ $0 == 0 }) && ip.bytes[15] == 1 {
      return true
    }
    if let v4 = extractEmbeddedIpv4FromIpv6(ip.bytes) {
      return v4[0] == 127
    }
    return false
  }

  public static func isUnspecifiedHost(_ rawHost: String) -> Bool {
    let host = normalizeHostForPolicy(rawHost)
    guard let ip = parseIpLiteral(host) else { return false }
    if !ip.isIpv6 {
      return ip.bytes[0] == 0
    }
    if ip.bytes.allSatisfy({ $0 == 0 }) {
      return true
    }
    if let v4 = extractEmbeddedIpv4FromIpv6(ip.bytes) {
      return v4[0] == 0
    }
    return false
  }

  public static func isLinkLocalOrMetadataHost(_ rawHost: String) -> Bool {
    let host = normalizeHostForPolicy(rawHost)
    if host.isEmpty { return false }
    if host == "metadata.google.internal"
        || host == "metadata.goog"
        || host == "metadata.azure.internal" {
      return true
    }
    guard let ip = parseIpLiteral(host) else { return false }
    if !ip.isIpv6 {
      return isLinkLocalOrMetadataOrReservedIpv4(ip.bytes)
    }
    // AWS IPv6 IMDS: fd00:ec2::254
    if ip.bytes == awsIpv6ImdsBytes {
      return true
    }
    // IPv6 link-local: fe80::/10
    if ip.bytes[0] == 0xfe && (ip.bytes[1] & 0xc0) == 0x80 {
      return true
    }
    // IPv6 site-local (deprecated, RFC 3879): fec0::/10
    if ip.bytes[0] == 0xfe && (ip.bytes[1] & 0xc0) == 0xc0 {
      return true
    }
    // IPv6 multicast: ff00::/8
    if ip.bytes[0] == 0xff {
      return true
    }
    // IPv6 Discard-Only (100::/64, RFC 6666)
    if ip.bytes[0] == 0x01 && ip.bytes[1] == 0x00 && ip.bytes[2..<8].allSatisfy({ $0 == 0 }) {
      return true
    }
    // IPv6 Documentation (2001:db8::/32, RFC 3849)
    if ip.bytes[0] == 0x20 && ip.bytes[1] == 0x01 && ip.bytes[2] == 0x0d && ip.bytes[3] == 0xb8 {
      return true
    }
    // IPv6 Benchmarking (2001:2::/48, RFC 5180)
    if ip.bytes[0] == 0x20 && ip.bytes[1] == 0x01 && ip.bytes[2] == 0x00 && ip.bytes[3] == 0x02
        && ip.bytes[4] == 0x00 && ip.bytes[5] == 0x00 {
      return true
    }
    // IPv6 ORCHID / ORCHIDv2 (2001:10::/28, 2001:20::/28)
    if ip.bytes[0] == 0x20 && ip.bytes[1] == 0x01 && ip.bytes[2] == 0x00
        && ((ip.bytes[3] & 0xf0) == 0x10 || (ip.bytes[3] & 0xf0) == 0x20) {
      return true
    }
    if let v4 = extractEmbeddedIpv4FromIpv6(ip.bytes) {
      return isLinkLocalOrMetadataOrReservedIpv4(v4)
    }
    return false
  }

  public static func isPrivateLanHost(_ rawHost: String) -> Bool {
    let host = normalizeHostForPolicy(rawHost)
    if host.isEmpty { return false }
    if host.hasSuffix(".local") && !host.hasPrefix(".") && !host.contains("..") {
      return true
    }
    guard let ip = parseIpLiteral(host) else { return false }
    if !ip.isIpv6 {
      return isPrivateIpv4(ip.bytes)
    }
    // IPv6 ULA (RFC 4193): fc00::/7
    if (ip.bytes[0] & 0xfe) == 0xfc {
      return true
    }
    if let v4 = extractEmbeddedIpv4FromIpv6(ip.bytes) {
      return isPrivateIpv4(v4)
    }
    return false
  }

  public static func isAllowedCustomMirrorURL(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(),
          let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !host.isEmpty,
          !hasEmbeddedUserInfo(url) else {
      return false
    }
    if isLinkLocalOrMetadataHost(host) || isUnspecifiedHost(host) {
      return false
    }
    if scheme == "https" {
      return true
    }
    if scheme == "http" {
      return isLoopbackHost(host) || isPrivateLanHost(host)
    }
    return false
  }

  public static func validateAndNormalizeCustomMirrorUrl(_ raw: String) -> Result<String, IosDownloadError> {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      return .success("")
    }
    if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil || trimmed.contains("\0") {
      return .failure(.invalidMirrorUrl("镜像地址不能包含空格或非法字符，请检查后重试"))
    }
    let normalized = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard let comps = URLComponents(string: normalized),
          let scheme = comps.scheme?.lowercased(),
          let host = comps.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !host.isEmpty else {
      return .failure(.invalidMirrorUrl("镜像地址格式无效，请填写完整的 https:// 或局域网/本机 http:// 地址"))
    }
    if comps.user != nil || comps.password != nil {
      return .failure(.invalidMirrorUrl("镜像地址不支持内嵌账号密码，请移除后重试"))
    }
    if comps.query != nil || comps.fragment != nil {
      return .failure(.invalidMirrorUrl("镜像地址请填写基础路径，不要包含查询参数或锚点"))
    }
    if isLinkLocalOrMetadataHost(host) {
      return .failure(.invalidMirrorUrl("镜像地址禁止指向链路本地或云元数据地址"))
    }
    if isUnspecifiedHost(host) {
      return .failure(.invalidMirrorUrl("镜像地址禁止指向未指定地址（0.0.0.0 / ::）"))
    }
    if scheme == "https" {
      return .success(normalized)
    }
    if scheme == "http" {
      if isLoopbackHost(host) || isPrivateLanHost(host) {
        return .success(normalized)
      }
      return .failure(.invalidMirrorUrl("公网镜像必须使用 https:// 加密协议（http:// 仅允许本机回环或局域网私网地址）"))
    }
    return .failure(.invalidMirrorUrl("镜像地址必须以 https:// 开头（本机或局域网调试源允许 http://）"))
  }

  public static func looksLikeGitHubProxy(_ urlString: String) -> Bool {
    let lower = urlString.lowercased()
    return lower.contains("gh-proxy")
      || lower.contains("ghproxy")
      || lower.contains("ghfast")
      || lower.contains("ghp.")
  }

  public static func candidateUrlsForArtifact(
    item: [String: Any],
    manifest: [String: Any],
    customMirrorUrl: String
  ) -> [URL] {
    let filename = (item["filename"] as? String) ?? ""
    guard !filename.isEmpty else { return [] }
    let repo = ((manifest["githubRepo"] as? String) ?? "moduqishi/grassbag")
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let tag = ((manifest["runtimeTag"] as? String) ?? "ios-runtime-arm64-r2")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let directUrl = "https://github.com/\(repo)/releases/download/\(tag)/\(filename)"

    var rawUrls: [String] = []
    if case let .success(cleanCustom) = validateAndNormalizeCustomMirrorUrl(customMirrorUrl),
       !cleanCustom.isEmpty {
      if looksLikeGitHubProxy(cleanCustom) {
        rawUrls.append("\(cleanCustom)/\(directUrl)")
        rawUrls.append("\(cleanCustom)/\(filename)")
      } else if cleanCustom.contains("/releases/download/") {
        rawUrls.append("\(cleanCustom)/\(filename)")
      } else {
        rawUrls.append("\(cleanCustom)/\(filename)")
        rawUrls.append("\(cleanCustom)/\(directUrl)")
      }
    }

    if let urls = item["urls"] as? [String], !urls.isEmpty {
      for u in urls {
        if let parsed = URL(string: u),
           let host = parsed.host?.lowercased(),
           retiredMirrorHosts.contains(host) {
          continue
        }
        rawUrls.append(u)
      }
    }
    for prefix in defaultMirrorPrefixes {
      let cleanPrefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      rawUrls.append("\(cleanPrefix)/\(directUrl)")
    }
    rawUrls.append(directUrl)

    var out: [URL] = []
    var seen = Set<String>()
    for s in rawUrls {
      guard seen.insert(s).inserted,
            let u = URL(string: s),
            isAllowedCustomMirrorURL(u) else { continue }
      out.append(u)
    }
    return out
  }

  private static let sensitiveCrossOriginHeaderNames: Set<String> = [
    "authorization",
    "proxy-authorization",
    "cookie",
    "cookie2",
    "x-api-key",
    "x-auth-token",
  ]

  public static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
    guard let lScheme = lhs.scheme?.lowercased(),
          let rScheme = rhs.scheme?.lowercased(),
          !lScheme.isEmpty,
          lScheme == rScheme,
          let lHost = lhs.host,
          let rHost = rhs.host else {
      return false
    }
    let normL = normalizeHostForPolicy(lHost)
    let normR = normalizeHostForPolicy(rHost)
    guard !normL.isEmpty, normL == normR else { return false }
    let defaultPort: (String) -> Int? = { scheme in
      if scheme == "https" { return 443 }
      if scheme == "http" { return 80 }
      return nil
    }
    let lPort = lhs.port ?? defaultPort(lScheme)
    let rPort = rhs.port ?? defaultPort(rScheme)
    return lPort == rPort
  }

  public typealias DnsResolver = (_ host: String) throws -> [String]

  public static func resolveHostAddresses(_ rawHost: String) throws -> [String] {
    let host = normalizeHostForPolicy(rawHost)
    guard !host.isEmpty else {
      throw IosDownloadError.networkUnreachable(host: rawHost, reason: "域名为空，无法解析")
    }
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = SOCK_STREAM
    var res: UnsafeMutablePointer<addrinfo>?
    let rc = host.withCString { cHost in
      getaddrinfo(cHost, nil, &hints, &res)
    }
    guard rc == 0, let first = res else {
      let msg = rc != 0 ? String(cString: gai_strerror(rc)) : "DNS 解析返回空结果"
      throw IosDownloadError.networkUnreachable(host: host, reason: "域名解析失败（\(msg)）")
    }
    defer { freeaddrinfo(first) }
    var addresses: [String] = []
    var seen = Set<String>()
    var cur: UnsafeMutablePointer<addrinfo>? = first
    while let ptr = cur {
      let info = ptr.pointee
      if let sa = info.ai_addr {
        var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let nameRc = getnameinfo(
          sa,
          info.ai_addrlen,
          &hostBuf,
          socklen_t(hostBuf.count),
          nil,
          0,
          NI_NUMERICHOST
        )
        if nameRc == 0 {
          let ip = String(cString: hostBuf)
          if !ip.isEmpty && seen.insert(ip).inserted {
            addresses.append(ip)
          }
        }
      }
      cur = info.ai_next
    }
    if addresses.isEmpty {
      throw IosDownloadError.networkUnreachable(host: host, reason: "域名未解析到有效 IP 地址")
    }
    return addresses
  }

  private static func validateResolvedIp(
    _ rawIp: String,
    targetHost: String,
    initialHost: String,
    hostForError: String,
    fromDns: Bool
  ) -> IosDownloadError? {
    let normIp = normalizeHostForPolicy(rawIp)
    guard !normIp.isEmpty, parseIpLiteral(normIp) != nil else {
      return .invalidResponse(
        host: hostForError,
        reason: fromDns ? "域名解析返回无效 IP 地址（\(rawIp)）" : "实际连接远端地址无效（\(rawIp)）"
      )
    }
    if isUnspecifiedHost(normIp) {
      return .invalidResponse(
        host: hostForError,
        reason: fromDns ? "拒绝访问解析到未指定地址（0.0.0.0 / ::）的域名" : "检测到异常连接指向未指定地址（\(normIp)）"
      )
    }
    if isLinkLocalOrMetadataHost(normIp) {
      return .invalidResponse(
        host: hostForError,
        reason: fromDns ? "拒绝访问解析到链路本地、云元数据或保留网段的域名" : "检测到异常连接指向链路本地、云元数据或保留网段（\(normIp)）"
      )
    }
    let originIsLoopback = isLoopbackHost(initialHost)
    let originIsPrivate = isPrivateLanHost(initialHost)
    let targetIsLoopback = isLoopbackHost(targetHost)
    let targetIsPrivate = isPrivateLanHost(targetHost)

    if isLoopbackHost(normIp) {
      guard originIsLoopback && targetIsLoopback else {
        return .invalidResponse(
          host: hostForError,
          reason: fromDns ? "拒绝访问解析到本机回环地址的域名" : "检测到异常连接指向本机回环地址（\(normIp)）"
        )
      }
      return nil
    }
    if isPrivateLanHost(normIp) {
      guard originIsPrivate && targetIsPrivate else {
        return .invalidResponse(
          host: hostForError,
          reason: fromDns ? "拒绝访问解析到私网地址的域名（禁止公网跳私网或未授权私网解析）" : "检测到异常连接指向未授权私网地址（\(normIp)）"
        )
      }
      return nil
    }
    return nil
  }

  public static func validateDownloadTarget(
    url: URL,
    initialURL: URL? = nil,
    isRedirect: Bool = false,
    dnsResolver: DnsResolver = resolveHostAddresses
  ) -> Result<[String], IosDownloadError> {
    guard let scheme = url.scheme?.lowercased(),
          let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !rawHost.isEmpty else {
      return .failure(.invalidResponse(host: url.host ?? "", reason: "下载地址缺少有效协议或主机名"))
    }
    if scheme != "https" && scheme != "http" {
      return .failure(.invalidResponse(host: rawHost, reason: "拒绝不受支持的下载协议（仅允许 https / 局域网与本机 http）"))
    }
    if hasEmbeddedUserInfo(url) {
      return .failure(.invalidResponse(host: rawHost, reason: "拒绝包含内嵌账号密码的下载地址"))
    }
    let originURL = initialURL ?? url
    guard let originScheme = originURL.scheme?.lowercased(),
          let originHost = originURL.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !originHost.isEmpty,
          !hasEmbeddedUserInfo(originURL) else {
      return .failure(.invalidResponse(host: rawHost, reason: "初始下载源地址无效"))
    }
    if isRedirect && originScheme == "https" && scheme != "https" {
      return .failure(.invalidResponse(host: rawHost, reason: "拒绝从 HTTPS 降级到非加密协议的重定向"))
    }
    if isLinkLocalOrMetadataHost(rawHost) || isUnspecifiedHost(rawHost)
        || isLinkLocalOrMetadataHost(originHost) || isUnspecifiedHost(originHost) {
      return .failure(.invalidResponse(host: rawHost, reason: "拒绝访问链路本地、云元数据、保留网段或未指定地址"))
    }

    let originIsLoopback = isLoopbackHost(originHost)
    let originIsPrivate = isPrivateLanHost(originHost)
    let targetIsLoopback = isLoopbackHost(rawHost)
    let targetIsPrivate = isPrivateLanHost(rawHost)
    let targetIsLocalOrPrivate = targetIsLoopback || targetIsPrivate

    if scheme == "http" && !targetIsLocalOrPrivate {
      return .failure(.invalidResponse(host: rawHost, reason: "公网下载源必须使用 https:// 加密协议"))
    }
    if isRedirect {
      if targetIsLoopback && !originIsLoopback {
        return .failure(.invalidResponse(host: rawHost, reason: "拒绝跨安全域重定向到本机回环地址"))
      }
      if targetIsPrivate && !originIsPrivate {
        return .failure(.invalidResponse(host: rawHost, reason: "拒绝跨安全域重定向到私网地址（禁止公网跳私网）"))
      }
    }

    let normHost = normalizeHostForPolicy(rawHost)
    let resolvedAddresses: [String]
    if parseIpLiteral(normHost) != nil {
      resolvedAddresses = [normHost]
    } else {
      do {
        resolvedAddresses = try dnsResolver(normHost)
      } catch let dlErr as IosDownloadError {
        return .failure(dlErr)
      } catch {
        return .failure(.networkUnreachable(host: rawHost, reason: "域名解析失败（\(error.localizedDescription)）"))
      }
    }

    guard !resolvedAddresses.isEmpty else {
      return .failure(.networkUnreachable(host: rawHost, reason: "域名解析返回空结果（fail-closed）"))
    }

    for ip in resolvedAddresses {
      if let err = validateResolvedIp(
        ip,
        targetHost: rawHost,
        initialHost: originHost,
        hostForError: rawHost,
        fromDns: true
      ) {
        return .failure(err)
      }
    }
    return .success(resolvedAddresses)
  }

  public static func validateRemoteAddress(
    _ remoteAddress: String,
    for requestURL: URL,
    initialURL: URL? = nil,
    isProxyConnection: Bool = false
  ) -> Result<Void, IosDownloadError> {
    let targetHost = requestURL.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let originURL = initialURL ?? requestURL
    let originHost = originURL.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let hostForError = targetHost.isEmpty ? originHost : targetHost
    let normIp = normalizeHostForPolicy(remoteAddress)
    guard !normIp.isEmpty, parseIpLiteral(normIp) != nil else {
      return .failure(.invalidResponse(host: hostForError, reason: "实际连接远端地址无效（\(remoteAddress)）"))
    }
    if isUnspecifiedHost(normIp) {
      return .failure(.invalidResponse(host: hostForError, reason: "检测到异常连接指向未指定地址（\(normIp)）"))
    }
    if isLinkLocalOrMetadataHost(normIp) {
      return .failure(.invalidResponse(host: hostForError, reason: "检测到异常连接指向链路本地、云元数据或保留网段（\(normIp)）"))
    }
    if isProxyConnection {
      return .success(())
    }
    if let err = validateResolvedIp(
      remoteAddress,
      targetHost: targetHost,
      initialHost: originHost,
      hostForError: hostForError,
      fromDns: false
    ) {
      return .failure(err)
    }
    return .success(())
  }

  public static func isSafeRedirect(
    from currentURL: URL,
    to nextURL: URL,
    initialURL: URL? = nil
  ) -> Bool {
    guard let nextScheme = nextURL.scheme?.lowercased(),
          let nextHost = nextURL.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !nextHost.isEmpty else {
      return false
    }
    if nextScheme != "https" && nextScheme != "http" {
      return false
    }
    if hasEmbeddedUserInfo(nextURL) {
      return false
    }
    let originURL = initialURL ?? currentURL
    let curScheme = currentURL.scheme?.lowercased() ?? ""
    let originScheme = originURL.scheme?.lowercased() ?? ""
    if (curScheme == "https" || originScheme == "https") && nextScheme != "https" {
      return false
    }
    // Always block link-local / cloud metadata and unspecified targets in any scenario.
    if isLinkLocalOrMetadataHost(nextHost) || isUnspecifiedHost(nextHost) {
      return false
    }
    guard let curHost = currentURL.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !curHost.isEmpty,
          let originHost = originURL.host?.trimmingCharacters(in: .whitespacesAndNewlines),
          !originHost.isEmpty else {
      return false
    }
    let nextIsLocalOrPrivate = isLoopbackHost(nextHost) || isPrivateLanHost(nextHost)
    let originIsLocalOrPrivate = isLoopbackHost(originHost) || isPrivateLanHost(originHost)
    let currentIsLocalOrPrivate = isLoopbackHost(curHost) || isPrivateLanHost(curHost)
    // Block SSRF from public origins (or public intermediate hops) into loopback/private hosts.
    if (!originIsLocalOrPrivate || !currentIsLocalOrPrivate) && nextIsLocalOrPrivate {
      return false
    }
    if nextScheme == "http" && !nextIsLocalOrPrivate {
      return false
    }
    return true
  }

  public static func sanitizedRedirectRequest(
    _ request: URLRequest,
    from currentURL: URL,
    to nextURL: URL,
    initialURL: URL? = nil
  ) -> URLRequest {
    var forwarded = request
    let originURL = initialURL ?? currentURL
    let crossOrigin = !isSameOrigin(currentURL, nextURL) || !isSameOrigin(originURL, nextURL)
    if crossOrigin {
      if let headers = forwarded.allHTTPHeaderFields {
        for key in headers.keys {
          if sensitiveCrossOriginHeaderNames.contains(key.lowercased()) {
            forwarded.setValue(nil, forHTTPHeaderField: key)
          }
        }
      }
      forwarded.setValue(nil, forHTTPHeaderField: "Authorization")
      forwarded.setValue(nil, forHTTPHeaderField: "Cookie")
      forwarded.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
      forwarded.httpShouldHandleCookies = false
    }
    return forwarded
  }

  public static func isHtmlContentType(_ contentType: String?) -> Bool {
    guard let ct = contentType?.lowercased() else { return false }
    return ct.contains("text/html") || ct.contains("application/xhtml+xml")
  }

  public static func expectsGzipMagic(for filename: String) -> Bool {
    let lower = filename.lowercased()
    return lower.hasSuffix(".gbag") || lower.hasSuffix(".gz") || lower.hasSuffix(".tgz")
  }

  public static func hasValidGzipMagic(_ bytes: [UInt8]) -> Bool {
    bytes.count >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B
  }

  public static func validateContentRange(
    _ header: String?,
    expectedOffset: Int64,
    expectedTotal: Int64
  ) -> Bool {
    guard expectedOffset > 0, let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return false
    }
    let expectedPrefix = "bytes \(expectedOffset)-"
    guard raw.lowercased().hasPrefix(expectedPrefix) else { return false }
    if let slashIdx = raw.lastIndex(of: "/") {
      let totalPart = String(raw[raw.index(after: slashIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
      if totalPart != "*", let declaredTotal = Int64(totalPart), expectedTotal > 0, declaredTotal != expectedTotal {
        return false
      }
    }
    return true
  }

  public static func shortSourceLabel(for url: URL) -> String {
    let host = (url.host ?? "").lowercased()
    if host.contains("gh-proxy.com") { return "国内镜像 1" }
    if host.contains("gh-proxy.org") { return "国内镜像 2" }
    if host == "github.com" { return "GitHub 官方源" }
    return host.isEmpty ? "在线源" : host
  }

  public static func classifyHttpStatus(
    _ statusCode: Int,
    host: String,
    releaseTag: String,
    artifactName: String
  ) -> IosDownloadError {
    if statusCode == 404 {
      return .releaseAssetNotFound(releaseTag: releaseTag, artifactName: artifactName, hosts: host.isEmpty ? [] : [host])
    }
    return .httpStatus(code: statusCode, host: host)
  }

  public static func classifyTransportError(_ error: Error, host: String) -> IosDownloadError {
    if let dlErr = error as? IosDownloadError {
      return dlErr
    }
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError {
      return .insufficientDiskSpace(requiredMB: 0, availableMB: 0)
    }
    if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC) {
      return .insufficientDiskSpace(requiredMB: 0, availableMB: 0)
    }
    if ns.domain == NSURLErrorDomain {
      switch ns.code {
      case NSURLErrorCancelled:
        return .cancelled
      case NSURLErrorTimedOut:
        return .networkUnreachable(host: host, reason: "连接或读取超时")
      case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed:
        return .networkUnreachable(host: host, reason: "当前设备无网络连接")
      case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
        return .networkUnreachable(host: host, reason: "域名解析失败")
      case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost:
        return .networkUnreachable(host: host, reason: "连接中断或被拒绝")
      case NSURLErrorSecureConnectionFailed,
           NSURLErrorServerCertificateHasBadDate,
           NSURLErrorServerCertificateUntrusted,
           NSURLErrorServerCertificateHasUnknownRoot,
           NSURLErrorServerCertificateNotYetValid,
           NSURLErrorClientCertificateRejected,
           NSURLErrorClientCertificateRequired:
        return .networkUnreachable(host: host, reason: "TLS/SSL 握手失败")
      default:
        return .networkUnreachable(host: host, reason: "网络错误 \(ns.code)")
      }
    }
    return .networkUnreachable(host: host, reason: error.localizedDescription)
  }

  public static func summarizeMirrorFailures(
    _ failures: [(host: String, error: Error)],
    label: String,
    releaseTag: String
  ) -> IosDownloadError {
    if let diskErr = failures.compactMap({ $0.error as? IosDownloadError }).first(where: { $0.isDiskSpaceError }) {
      return diskErr
    }
    guard !failures.isEmpty else {
      return .allMirrorsFailed(label: label, releaseTag: releaseTag, allNotFound: false, summary: "未尝试任何可用下载源")
    }
    let allNotFound = failures.allSatisfy { item in
      if let dlErr = item.error as? IosDownloadError {
        return dlErr.isNotFound
      }
      return false
    }
    if allNotFound {
      return .allMirrorsFailed(
        label: label,
        releaseTag: releaseTag,
        allNotFound: true,
        summary: "全部下载源均返回 HTTP 404"
      )
    }
    var parts: [String] = []
    for (host, err) in failures.prefix(3) {
      let tag = host.isEmpty ? "下载源" : host
      if let dlErr = err as? IosDownloadError {
        switch dlErr {
        case .releaseAssetNotFound:
          parts.append("\(tag): HTTP 404")
        case let .httpStatus(code, _):
          parts.append("\(tag): HTTP \(code)")
        case let .networkUnreachable(_, reason):
          parts.append("\(tag): \(reason)")
        case let .invalidResponse(_, reason):
          parts.append("\(tag): \(reason)")
        default:
          parts.append("\(tag): \(dlErr.localizedDescription)")
        }
      } else if let archErr = err as? IosArchiveError {
        parts.append("\(tag): \(archErr.localizedDescription)")
      } else {
        parts.append("\(tag): \(err.localizedDescription)")
      }
    }
    return .allMirrorsFailed(
      label: label,
      releaseTag: releaseTag,
      allNotFound: false,
      summary: parts.joined(separator: "；")
    )
  }

  public static func buildSetMirrorResult(
    ok: Bool,
    normalizedUrl: String,
    error: String?,
    status: [String: Any]
  ) -> [String: Any] {
    var payload: [String: Any] = [
      "ok": ok,
      "customRuntimeMirrorUrl": normalizedUrl,
      "url": normalizedUrl,
      "status": status,
    ]
    if let error, !error.isEmpty {
      payload["error"] = error
    }
    return payload
  }

  public static func buildCancelBootstrapResult(
    wasActive: Bool,
    kind: String = "bootstrap"
  ) -> [String: Any] {
    return [
      "ok": true,
      "cancelling": wasActive,
      "kind": kind,
      "cancelled": wasActive,
    ]
  }
}

public enum IosTarGzExtractor {
  public static let defaultMaxUncompressedBytes: Int64 = 1200 * 1024 * 1024
  public static let defaultMaxEntries: Int = 100_000
  public static let defaultMaxSingleFileBytes: Int64 = 512 * 1024 * 1024
  public static let defaultMaxTrailingDrainBytes: Int64 = 1024 * 1024
  public static let defaultMaxBackupUncompressedBytes: Int = 128 * 1024 * 1024
  private static let maxMetadataPayloadBytes: Int64 = 1024 * 1024
  internal static let maxDeferredHardlinks: Int = 4096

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
    var idx = bytes.startIndex
    let end = bytes.endIndex
    while idx < end && bytes[idx] == 0x20 { // leading spaces
      bytes.formIndex(after: &idx)
    }
    if idx < end && bytes[idx] == 0 {
      return 0
    }

    var val: UInt64 = 0
    while idx < end {
      let b = bytes[idx]
      if b >= 0x30 && b <= 0x37 { // '0'...'7'
        let digit = UInt64(b - 0x30)
        if val > (UInt64(Int64.max) - digit) / 8 {
          throw IosArchiveError.decompressionFailed("八进制 tar 头字段数值溢出")
        }
        val = (val << 3) | digit
        bytes.formIndex(after: &idx)
      } else {
        break
      }
    }

    while idx < end {
      let b = bytes[idx]
      if b == 0 { break }
      if b == 0x20 {
        bytes.formIndex(after: &idx)
        continue
      }
      throw IosArchiveError.decompressionFailed(
        String(format: "非法八进制 tar 头字段字符 (0x%02x)", b)
      )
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
    maxUncompressedBytes: Int64 = defaultMaxUncompressedBytes,
    maxEntries: Int = defaultMaxEntries,
    maxSingleFileBytes: Int64 = defaultMaxSingleFileBytes,
    maxTrailingDrainBytes: Int64 = defaultMaxTrailingDrainBytes,
    onProgress: ((Int64) -> Void)? = nil
  ) throws {
    guard maxUncompressedBytes >= 0,
          maxEntries >= 0,
          maxSingleFileBytes >= 0,
          maxTrailingDrainBytes >= 0 else {
      throw IosArchiveError.decompressionFailed("归档安全配额参数不能为负数")
    }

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

    func readSymlinkTarget(_ path: String) throws -> String {
      var bufSize = Int(PATH_MAX)
      while bufSize <= 64 * 1024 {
        var buf = [CChar](repeating: 0, count: bufSize)
        let len = Darwin.readlink(path, &buf, bufSize - 1)
        if len < 0 {
          throw IosArchiveError.unsafeArchivePath(path)
        }
        if len < bufSize - 1 {
          buf[len] = 0
          return String(cString: buf)
        }
        bufSize *= 2
      }
      throw IosArchiveError.unsafeArchivePath(path)
    }

    /// Resolves any symlink (including dangling symlinks that Darwin's `resolvingSymlinksInPath` leaves unresolved)
    /// component-by-component under `canonicalDestDir` so escaping symlink chains are always detected.
    func resolveSymlinksContained(_ url: URL, rawName: String, depth: Int = 0) throws -> URL {
      guard depth <= 40 else {
        throw IosArchiveError.unsafeArchivePath(rawName)
      }
      let stdURL = url.standardizedFileURL
      let rawPath = stdURL.path
      if rawPath == canonicalDestDir {
        return canonicalDestURL
      }
      guard rawPath.hasPrefix(destPrefix) else {
        return stdURL
      }
      let relPath = String(rawPath.dropFirst(destPrefix.count))
      let segments = relPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
      var currentURL = canonicalDestURL
      for (index, seg) in segments.enumerated() {
        currentURL = currentURL.appendingPathComponent(seg)
        var st = stat()
        if Darwin.lstat(currentURL.path, &st) != 0 {
          if errno == ENOENT {
            for rest in segments[(index + 1)...] {
              currentURL = currentURL.appendingPathComponent(rest)
            }
            return currentURL.standardizedFileURL
          }
          throw IosArchiveError.unsafeArchivePath(rawName)
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
          let linkTarget = try readSymlinkTarget(currentURL.path)
          var nextURL: URL
          if linkTarget.hasPrefix("/") {
            nextURL = URL(fileURLWithPath: linkTarget)
          } else {
            nextURL = URL(fileURLWithPath: linkTarget, relativeTo: currentURL.deletingLastPathComponent())
          }
          for rest in segments[(index + 1)...] {
            nextURL = nextURL.appendingPathComponent(rest)
          }
          return try resolveSymlinksContained(nextURL.standardizedFileURL, rawName: rawName, depth: depth + 1)
        }
      }
      return currentURL.standardizedFileURL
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
          var errnum: Int32 = Z_OK
          let errMsg = gzerror(gz, &errnum).map { String(cString: $0) } ?? ""
          throw IosArchiveError.decompressionFailed(
            "gzip 读取损坏 (zlib=\(errnum)\(errMsg.isEmpty ? "" : ": \(errMsg)"))"
          )
        }
        if got == 0 {
          var errnum: Int32 = Z_OK
          let errMsg = gzerror(gz, &errnum).map { String(cString: $0) } ?? ""
          if errnum != Z_OK && errnum != Z_STREAM_END {
            throw IosArchiveError.decompressionFailed(
              "gzip 尾部校验失败 (zlib=\(errnum)\(errMsg.isEmpty ? "" : ": \(errMsg)"))"
            )
          }
          if gzeof(gz) == 0 {
            throw IosArchiveError.decompressionFailed("gzip 流异常中断（未到达合法 EOF）")
          }
          return offset == 0 ? nil : buf.prefix(offset)
        }
        offset += Int(got)
      }
      return buf
    }

    func readExactRequired(_ count: Int, context: String = "归档数据") throws -> Data {
      guard count >= 0 else {
        throw IosArchiveError.decompressionFailed("\(context)长度非法：\(count)")
      }
      if count == 0 { return Data() }
      guard let data = try readExact(count), data.count == count else {
        throw IosArchiveError.decompressionFailed("\(context)截断或流提前结束（需要 \(count) 字节）")
      }
      return data
    }

    func skipExactRequired(_ count: Int64, context: String = "归档跳过块") throws {
      guard count >= 0 else {
        throw IosArchiveError.decompressionFailed("\(context)长度非法：\(count)")
      }
      var remaining = count
      let chunkCap: Int64 = 64 * 1024
      while remaining > 0 {
        let want = Int(min(remaining, chunkCap))
        _ = try readExactRequired(want, context: context)
        remaining -= Int64(want)
      }
    }

    struct DeferredHardlink {
      let srcURL: URL
      let targetURL: URL
      let rawName: String
      let rawLink: String
    }

    var totalExtracted: Int64 = 0
    var entryCount: Int = 0
    var metaHeaderCount: Int64 = 0
    let maxMetaHeaders: Int64 = max(Int64(maxEntries) * 4, 16)
    var consecutiveZeroBlocks: Int = 0
    var interspersedZeroBytes: Int64 = 0
    var nextLongName: String?
    var nextLongLink: String?
    var nextPax: [String: String] = [:]
    var globalPax: [String: String] = [:]
    var createdDirs = Set<String>([canonicalDestDir])
    var deferredHardlinks: [DeferredHardlink] = []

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

    /// Walks every relative path component from `canonicalDestURL` down to `dirURL` using `Darwin.lstat`,
    /// rejecting any existing `S_IFLNK` (including dangling symlinks) or non-`S_IFDIR` ancestor, and
    /// creating missing directories step-by-step via `Darwin.mkdir` followed by `lstat` re-verification.
    func ensureContainedDirectory(_ dirURL: URL, rawName: String, createIfNeeded: Bool) throws -> URL {
      let stdDirURL = dirURL.standardizedFileURL
      let dirRawPath = stdDirURL.path
      if dirRawPath == canonicalDestDir {
        return canonicalDestURL
      }
      guard dirRawPath.hasPrefix(destPrefix) else {
        throw IosArchiveError.unsafeArchivePath(rawName)
      }

      let relPath = String(dirRawPath.dropFirst(destPrefix.count))
      let segments = relPath.split(separator: "/", omittingEmptySubsequences: true)
      var currentURL = canonicalDestURL
      for segSub in segments {
        let seg = String(segSub)
        if seg == "." || seg == ".." || seg.contains("\0") {
          throw IosArchiveError.unsafeArchivePath(rawName)
        }
        currentURL = currentURL.appendingPathComponent(seg, isDirectory: true)
        let currentPath = currentURL.path

        var st = stat()
        if Darwin.lstat(currentPath, &st) == 0 {
          let fileType = st.st_mode & S_IFMT
          if fileType == S_IFLNK || fileType != S_IFDIR {
            invalidateCachedDirs(for: currentPath, canonicalSymlinkPath: nil)
            throw IosArchiveError.unsafeArchivePath(rawName)
          }
          if !createdDirs.contains(currentPath) {
            let canonPath = currentURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard isWithinCanonicalDest(canonPath) else {
              throw IosArchiveError.unsafeArchivePath(rawName)
            }
            if canonPath == currentPath {
              createdDirs.insert(currentPath)
            }
          }
        } else {
          let err = errno
          guard err == ENOENT else {
            throw IosArchiveError.unsafeArchivePath(rawName)
          }
          if !createIfNeeded {
            // All existing ancestors up to this point are verified real directories inside canonicalDestDir.
            return URL(fileURLWithPath: dirRawPath, isDirectory: true)
          }
          if Darwin.mkdir(currentPath, 0o755) != 0 {
            let mkdirErr = errno
            if mkdirErr != EEXIST {
              throw IosArchiveError.decompressionFailed("无法创建目标目录 \(seg) (errno=\(mkdirErr))")
            }
          }
          var postStat = stat()
          guard Darwin.lstat(currentPath, &postStat) == 0,
                (postStat.st_mode & S_IFMT) == S_IFDIR else {
            throw IosArchiveError.unsafeArchivePath(rawName)
          }
          let postCanonPath = currentURL.resolvingSymlinksInPath().standardizedFileURL.path
          guard isWithinCanonicalDest(postCanonPath) else {
            throw IosArchiveError.unsafeArchivePath(rawName)
          }
          if postCanonPath == currentPath {
            createdDirs.insert(currentPath)
          }
        }
      }
      return URL(fileURLWithPath: currentURL.path, isDirectory: true)
    }

    func verifyParentContained(_ fileURL: URL, rawName: String, createIfNeeded: Bool) throws -> URL {
      let parentURL = fileURL.deletingLastPathComponent().standardizedFileURL
      return try ensureContainedDirectory(parentURL, rawName: rawName, createIfNeeded: createIfNeeded)
    }

    func resolveHardlink(
      srcURL: URL,
      targetURL: URL,
      rawName: String,
      rawLink: String,
      deferIfMissing: Bool
    ) throws {
      let srcParentCanon = try verifyParentContained(srcURL, rawName: rawLink, createIfNeeded: false)
      var srcStat = stat()
      if Darwin.lstat(srcURL.path, &srcStat) != 0 {
        let err = errno
        guard err == ENOENT else {
          throw IosArchiveError.unsafeArchivePath(rawLink)
        }
        let srcCanon = srcParentCanon.appendingPathComponent(srcURL.lastPathComponent).standardizedFileURL.path
        guard isWithinCanonicalDest(srcCanon) else {
          throw IosArchiveError.unsafeArchivePath(rawLink)
        }
        if deferIfMissing {
          guard deferredHardlinks.count < maxDeferredHardlinks else {
            throw IosArchiveError.decompressionFailed(
              "归档延迟硬链接数量超过安全上限（\(maxDeferredHardlinks)）"
            )
          }
          deferredHardlinks.append(
            DeferredHardlink(srcURL: srcURL, targetURL: targetURL, rawName: rawName, rawLink: rawLink)
          )
        }
        return
      }

      guard (srcStat.st_mode & S_IFMT) == S_IFREG else {
        throw IosArchiveError.unsafeArchivePath(rawLink)
      }
      let srcCanon = srcURL.resolvingSymlinksInPath().standardizedFileURL.path
      guard isWithinCanonicalDest(srcParentCanon.path), isWithinCanonicalDest(srcCanon) else {
        throw IosArchiveError.unsafeArchivePath(rawLink)
      }

      let targetParentCanon = try verifyParentContained(targetURL, rawName: rawName, createIfNeeded: true)
      guard isWithinCanonicalDest(targetParentCanon.path) else {
        throw IosArchiveError.unsafeArchivePath(rawName)
      }
      let canonicalTargetPath = targetParentCanon.appendingPathComponent(targetURL.lastPathComponent).standardizedFileURL.path
      guard isWithinCanonicalDest(canonicalTargetPath) else {
        throw IosArchiveError.unsafeArchivePath(rawName)
      }
      if srcCanon == canonicalTargetPath {
        return
      }
      var existingTargetStat = stat()
      if Darwin.lstat(targetURL.path, &existingTargetStat) == 0 && (existingTargetStat.st_mode & S_IFMT) == S_IFDIR {
        invalidateCachedDirs(for: targetURL.path, canonicalSymlinkPath: canonicalTargetPath)
      }
      deleteTreeNoFollow(targetURL)
      let preTargetCanon = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
      guard isWithinCanonicalDest(preTargetCanon) else {
        throw IosArchiveError.unsafeArchivePath(rawName)
      }
      guard Darwin.linkat(AT_FDCWD, srcURL.path, AT_FDCWD, targetURL.path, 0) == 0 else {
        let linkErr = errno
        throw IosArchiveError.decompressionFailed(
          "无法创建硬链接 \(rawName) -> \(rawLink) (errno=\(linkErr))"
        )
      }
    }

    while let headerData = try readExact(512) {
      if headerData.count < 512 {
        throw IosArchiveError.decompressionFailed("归档 TAR 头截断（仅读取 \(headerData.count)/512 字节）")
      }
      let bytes = [UInt8](headerData)
      if bytes.allSatisfy({ $0 == 0 }) {
        consecutiveZeroBlocks += 1
        if consecutiveZeroBlocks >= 2 {
          // Standard TAR EOF: two consecutive 512-byte zero blocks terminate archive parsing.
          break
        }
        continue
      }
      if consecutiveZeroBlocks > 0 {
        interspersedZeroBytes += Int64(consecutiveZeroBlocks) * 512
        consecutiveZeroBlocks = 0
        if interspersedZeroBytes > maxTrailingDrainBytes {
          throw IosArchiveError.decompressionFailed(
            "归档零块数量超过安全上限（\(maxTrailingDrainBytes) 字节）"
          )
        }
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
        metaHeaderCount += 1
        guard metaHeaderCount <= maxMetaHeaders else {
          throw IosArchiveError.decompressionFailed("归档元数据头数量超过安全上限（\(maxMetaHeaders)）")
        }
        guard rawSize <= maxMetadataPayloadBytes else {
          throw IosArchiveError.decompressionFailed("归档元数据头超过安全上限：\(rawSize)")
        }
        let metaPadded = Int(((rawSize + 511) / 512) * 512)
        let payload = try readExactRequired(metaPadded, context: "归档元数据载荷")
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
        continue
      }

      defer {
        nextLongName = nil
        nextLongLink = nil
        nextPax.removeAll(keepingCapacity: true)
      }

      entryCount += 1
      guard entryCount <= maxEntries else {
        throw IosArchiveError.decompressionFailed("归档条目数量超过安全上限（\(maxEntries)）")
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

      if size < 0 || size > Int64.max - 511 || size > maxUncompressedBytes || totalExtracted > maxUncompressedBytes - size {
        throw IosArchiveError.decompressionFailed("解压体积超过安全上限（\(maxUncompressedBytes) 字节）")
      }
      let paddedSize: Int64 = ((size + 511) / 512) * 512

      let combinedUstarName = prefix.isEmpty ? rawName : "\(prefix)/\(rawName)"
      let effectiveName = nextPax["path"] ?? nextLongName ?? globalPax["path"] ?? combinedUstarName
      let effectiveLink = nextPax["linkpath"] ?? nextLongLink ?? globalPax["linkpath"] ?? rawLink

      guard let cleanRel = try sanitizeRelativePath(effectiveName) else {
        totalExtracted += size
        if paddedSize > 0 { try skipExactRequired(paddedSize, context: "跳过条目载荷") }
        continue
      }

      let targetURL = canonicalDestURL.appendingPathComponent(cleanRel).standardizedFileURL
      let isDir = (typeFlag == UInt8(ascii: "5")) || effectiveName.hasSuffix("/")
      let isSymlink = (typeFlag == UInt8(ascii: "2"))
      let isHardlink = (typeFlag == UInt8(ascii: "1"))
      let isRegular = (typeFlag == 0 || typeFlag == UInt8(ascii: "0") || typeFlag == UInt8(ascii: "7"))

      if isDir {
        totalExtracted += size
        let parentCanonURL = try verifyParentContained(targetURL, rawName: effectiveName, createIfNeeded: true)
        var existingStat = stat()
        if Darwin.lstat(targetURL.path, &existingStat) == 0 && (existingStat.st_mode & S_IFMT) != S_IFDIR {
          deleteTreeNoFollow(targetURL)
          let canonicalTargetPath = parentCanonURL.appendingPathComponent(targetURL.lastPathComponent).standardizedFileURL.path
          invalidateCachedDirs(for: targetURL.path, canonicalSymlinkPath: canonicalTargetPath)
        }
        _ = try ensureContainedDirectory(targetURL, rawName: effectiveName, createIfNeeded: true)
        if paddedSize > 0 { try skipExactRequired(paddedSize, context: "目录条目载荷") }
      } else if isSymlink {
        totalExtracted += size
        if paddedSize > 0 { try skipExactRequired(paddedSize, context: "符号链接条目载荷") }
        if effectiveLink.isEmpty { continue }
        if effectiveLink.hasPrefix("/") || effectiveLink.contains("\0") || effectiveLink.contains("\\") {
          throw IosArchiveError.unsafeArchivePath(effectiveLink)
        }
        let parentCanonURL = try verifyParentContained(targetURL, rawName: effectiveName, createIfNeeded: true)
        let lexicalLinkURL = URL(fileURLWithPath: effectiveLink, relativeTo: parentCanonURL).standardizedFileURL
        let resolvedLinkURL = try resolveSymlinksContained(lexicalLinkURL, rawName: effectiveLink)
        let systemResolvedLinkURL = lexicalLinkURL.resolvingSymlinksInPath().standardizedFileURL
        guard isWithinCanonicalDest(lexicalLinkURL.path),
              isWithinCanonicalDest(resolvedLinkURL.path),
              isWithinCanonicalDest(systemResolvedLinkURL.path) else {
          throw IosArchiveError.unsafeArchivePath(effectiveLink)
        }
        deleteTreeNoFollow(targetURL)
        try fm.createSymbolicLink(atPath: targetURL.path, withDestinationPath: effectiveLink)
        let canonicalSymPath = parentCanonURL.appendingPathComponent(targetURL.lastPathComponent).standardizedFileURL.path
        invalidateCachedDirs(for: targetURL.path, canonicalSymlinkPath: canonicalSymPath)
      } else if isHardlink {
        totalExtracted += size
        if paddedSize > 0 { try skipExactRequired(paddedSize, context: "硬链接条目载荷") }
        if effectiveLink.isEmpty { continue }
        if effectiveLink.hasPrefix("/") || effectiveLink.contains("\0") || effectiveLink.contains("\\") {
          throw IosArchiveError.unsafeArchivePath(effectiveLink)
        }
        guard let cleanTarget = try sanitizeRelativePath(effectiveLink) else {
          continue
        }
        let srcURL = canonicalDestURL.appendingPathComponent(cleanTarget).standardizedFileURL
        _ = try verifyParentContained(targetURL, rawName: effectiveName, createIfNeeded: true)
        try resolveHardlink(
          srcURL: srcURL,
          targetURL: targetURL,
          rawName: effectiveName,
          rawLink: effectiveLink,
          deferIfMissing: true
        )
      } else if isRegular {
        guard size <= maxSingleFileBytes else {
          throw IosArchiveError.decompressionFailed(
            "归档单文件体积超过安全上限（\(cleanRel): \(size) > \(maxSingleFileBytes) 字节）"
          )
        }
        let parentCanonURL = try verifyParentContained(targetURL, rawName: effectiveName, createIfNeeded: true)
        var existingStat = stat()
        if Darwin.lstat(targetURL.path, &existingStat) == 0 {
          if (existingStat.st_mode & S_IFMT) == S_IFDIR {
            let canonicalTargetPath = parentCanonURL.appendingPathComponent(targetURL.lastPathComponent).standardizedFileURL.path
            invalidateCachedDirs(for: targetURL.path, canonicalSymlinkPath: canonicalTargetPath)
          }
          deleteTreeNoFollow(targetURL)
        }
        let preTargetCanon = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard isWithinCanonicalDest(preTargetCanon) else {
          throw IosArchiveError.unsafeArchivePath(effectiveName)
        }
        let fd = Darwin.open(targetURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644)
        guard fd >= 0 else {
          let openErr = errno
          if openErr == ELOOP {
            throw IosArchiveError.unsafeArchivePath(effectiveName)
          }
          throw IosArchiveError.decompressionFailed("无法安全创建目标文件：\(cleanRel) (errno=\(openErr))")
        }
        var fdStat = stat()
        guard Darwin.fstat(fd, &fdStat) == 0, (fdStat.st_mode & S_IFMT) == S_IFREG else {
          Darwin.close(fd)
          deleteTreeNoFollow(targetURL)
          throw IosArchiveError.unsafeArchivePath(effectiveName)
        }
        let outHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var remaining: Int64 = size
        var writtenForFile: Int64 = 0
        let chunkCap: Int64 = 128 * 1024
        var writeBuf = Data(count: Int(chunkCap))
        do {
          while remaining > 0 {
            let want = Int(min(remaining, chunkCap))
            let got: Int32 = writeBuf.withUnsafeMutableBytes { rawPtr in
              guard let base = rawPtr.baseAddress else { return -1 }
              return gzread(gz, base, UInt32(want))
            }
            if got <= 0 {
              throw IosArchiveError.decompressionFailed("文件流提前结束：\(cleanRel)")
            }
            let gotBytes = Int64(got)
            writtenForFile += gotBytes
            if writtenForFile > maxSingleFileBytes {
              throw IosArchiveError.decompressionFailed(
                "归档单文件体积超过安全上限（\(cleanRel): \(writtenForFile) > \(maxSingleFileBytes) 字节）"
              )
            }
            if gotBytes > maxUncompressedBytes - totalExtracted {
              throw IosArchiveError.decompressionFailed("解压体积超过安全上限（\(maxUncompressedBytes) 字节）")
            }
            totalExtracted += gotBytes
            try outHandle.write(contentsOf: writeBuf.prefix(Int(got)))
            remaining -= gotBytes
          }
          let posixPerm = (mode & 0o111) != 0 ? 0o755 : 0o644
          _ = Darwin.fchmod(fd, mode_t(posixPerm))
          try outHandle.close()
        } catch {
          try? outHandle.close()
          deleteTreeNoFollow(targetURL)
          throw error
        }
        let padBytes = paddedSize - size
        if padBytes > 0 {
          _ = try readExactRequired(Int(padBytes), context: "文件填充块(\(cleanRel))")
        }
        onProgress?(totalExtracted)
      } else {
        totalExtracted += size
        if paddedSize > 0 { try skipExactRequired(paddedSize, context: "未知条目载荷") }
      }
    }

    // Drain any trailing bytes after TAR double-zero-block EOF with a strict cap so gzip CRC32/ISIZE
    // trailers are always verified while blocking over-compressed all-zero / trailing gzip bombs.
    do {
      var trailingDrained: Int64 = 0
      let drainChunkCap: Int64 = 64 * 1024
      var drainBuf = [UInt8](repeating: 0, count: Int(drainChunkCap))
      while true {
        let remainingCap = maxTrailingDrainBytes - trailingDrained
        let want: Int = remainingCap >= drainChunkCap ? Int(drainChunkCap) : Int(remainingCap + 1)
        let got: Int32 = drainBuf.withUnsafeMutableBytes { rawPtr in
          guard let base = rawPtr.baseAddress else { return -1 }
          return gzread(gz, base, UInt32(want))
        }
        if got < 0 {
          var errnum: Int32 = Z_OK
          let errMsg = gzerror(gz, &errnum).map { String(cString: $0) } ?? ""
          throw IosArchiveError.decompressionFailed(
            "gzip 尾部校验失败 (zlib=\(errnum)\(errMsg.isEmpty ? "" : ": \(errMsg)"))"
          )
        }
        if got == 0 {
          var errnum: Int32 = Z_OK
          let errMsg = gzerror(gz, &errnum).map { String(cString: $0) } ?? ""
          if errnum != Z_OK && errnum != Z_STREAM_END {
            throw IosArchiveError.decompressionFailed(
              "gzip 尾部校验失败 (zlib=\(errnum)\(errMsg.isEmpty ? "" : ": \(errMsg)"))"
            )
          }
          if gzeof(gz) == 0 {
            throw IosArchiveError.decompressionFailed("gzip 流异常中断（未到达合法 EOF）")
          }
          break
        }
        trailingDrained += Int64(got)
        if trailingDrained > maxTrailingDrainBytes {
          throw IosArchiveError.decompressionFailed(
            "归档尾部零块/多余数据流超过安全上限（\(maxTrailingDrainBytes) 字节）"
          )
        }
      }
    }

    for pending in deferredHardlinks {
      try resolveHardlink(
        srcURL: pending.srcURL,
        targetURL: pending.targetURL,
        rawName: pending.rawName,
        rawLink: pending.rawLink,
        deferIfMissing: false
      )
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

  /// Streaming bounded raw-DEFLATE decompression (`zlib` `inflateInit2_` with `-MAX_WBITS`,
  /// matching Apple `NSData.compressed(using: .zlib)`) with a strict output byte cap to prevent OOM bombs.
  internal static func decompressZlibBounded(
    _ compressed: Data,
    maxUncompressedBytes: Int = defaultMaxBackupUncompressedBytes
  ) throws -> Data {
    guard maxUncompressedBytes >= 0 else {
      throw IosArchiveError.decompressionFailed("非法备份解压体积上限：\(maxUncompressedBytes)")
    }
    guard !compressed.isEmpty else {
      throw IosArchiveError.decompressionFailed("压缩备份流为空或截断")
    }

    var stream = z_stream()
    let initRc = inflateInit2_(
      &stream,
      -MAX_WBITS,
      ZLIB_VERSION,
      Int32(MemoryLayout<z_stream>.size)
    )
    guard initRc == Z_OK else {
      throw IosArchiveError.decompressionFailed("无法初始化 zlib 解压器 (zlib=\(initRc))")
    }
    defer { inflateEnd(&stream) }

    var output = Data()
    let chunkCap = 64 * 1024
    var outBuf = [UInt8](repeating: 0, count: chunkCap)
    var reachedStreamEnd = false

    try compressed.withUnsafeBytes { rawIn in
      guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else {
        throw IosArchiveError.decompressionFailed("无法读取压缩备份缓冲区")
      }
      let totalIn = compressed.count
      var inOffset = 0

      while !reachedStreamEnd {
        if stream.avail_in == 0 && inOffset < totalIn {
          let feedLen = min(totalIn - inOffset, 64 * 1024)
          stream.next_in = UnsafeMutablePointer(mutating: inBase.advanced(by: inOffset))
          stream.avail_in = uInt(feedLen)
          inOffset += feedLen
        }

        let remainingAllowed = maxUncompressedBytes - output.count
        let outWindow = remainingAllowed >= chunkCap ? chunkCap : (remainingAllowed + 1)
        var rc: Int32 = Z_OK
        var produced = 0
        let availInBefore = stream.avail_in

        outBuf.withUnsafeMutableBytes { rawOut in
          guard let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress else {
            rc = Z_STREAM_ERROR
            return
          }
          stream.next_out = outBase
          stream.avail_out = uInt(outWindow)
          rc = inflate(&stream, Z_NO_FLUSH)
          produced = outWindow - Int(stream.avail_out)
        }

        if produced > remainingAllowed {
          throw IosArchiveError.decompressionFailed(
            "备份解压体积超过安全上限（\(maxUncompressedBytes) 字节）"
          )
        }
        if produced > 0 {
          output.append(outBuf, count: produced)
        }

        if rc == Z_STREAM_END {
          reachedStreamEnd = true
          break
        }
        if rc == Z_OK {
          if produced == 0 && stream.avail_in == availInBefore && inOffset >= totalIn {
            throw IosArchiveError.decompressionFailed("压缩备份流截断（未到达合法结束标记）")
          }
          continue
        }
        if rc == Z_BUF_ERROR {
          if inOffset < totalIn && stream.avail_in == 0 {
            continue
          }
          throw IosArchiveError.decompressionFailed("压缩备份流截断或缓冲区不足 (zlib=\(rc))")
        }
        throw IosArchiveError.decompressionFailed("压缩备份流损坏 (zlib=\(rc))")
      }
    }

    guard reachedStreamEnd else {
      throw IosArchiveError.decompressionFailed("压缩备份流截断（未到达合法结束标记）")
    }
    return output
  }

  public static func decryptBackupBundle(
    encryptedData: Data,
    passphrase: String,
    maxUncompressedBytes: Int = defaultMaxBackupUncompressedBytes
  ) throws -> Data {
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
    return try decompressZlibBounded(compressed, maxUncompressedBytes: maxUncompressedBytes)
  }
}
