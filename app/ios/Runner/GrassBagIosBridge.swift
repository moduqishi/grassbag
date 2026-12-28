import AVFoundation
import AudioToolbox
import Contacts
import CoreGraphics
import CoreLocation
import Darwin
import EventKit
import Flutter
import Foundation
import GrassBagIosContainer
import LocalAuthentication
import Network
import PDFKit
import Photos
import PhotosUI
import SafariServices
import Security
import Speech
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import Vision
import WebKit

// MARK: - Helper Utilities

private func gbUiColorFromArgb(_ argb: Int?) -> UIColor? {
  guard let raw = argb else { return nil }
  let u = UInt32(truncatingIfNeeded: raw)
  let a = CGFloat((u >> 24) & 0xFF) / 255.0
  let r = CGFloat((u >> 16) & 0xFF) / 255.0
  let g = CGFloat((u >> 8) & 0xFF) / 255.0
  let b = CGFloat(u & 0xFF) / 255.0
  return UIColor(red: r, green: g, blue: b, alpha: a)
}

private func gbInterfaceStyle(isDark: Bool?) -> UIUserInterfaceStyle {
  guard let isDark = isDark else { return .unspecified }
  return isDark ? .dark : .light
}

private func gbActiveWindow() -> UIWindow? {
  let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
  for scene in scenes where scene.activationState == .foregroundActive {
    if let key = scene.windows.first(where: { $0.isKeyWindow }) { return key }
    if let first = scene.windows.first { return first }
  }
  return scenes.first?.windows.first
}

private func gbTopViewController(base: UIViewController? = gbActiveWindow()?.rootViewController) -> UIViewController? {
  if let nav = base as? UINavigationController {
    return gbTopViewController(base: nav.visibleViewController)
  }
  if let tab = base as? UITabBarController, let selected = tab.selectedViewController {
    return gbTopViewController(base: selected)
  }
  if let presented = base?.presentedViewController, !presented.isBeingDismissed {
    return gbTopViewController(base: presented)
  }
  return base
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

private func runOnMainSync<T>(_ block: () -> T) -> T {
  if Thread.isMainThread {
    return block()
  }
  return DispatchQueue.main.sync(execute: block)
}

private let gbMaxAttachmentBytes = 32 * 1024 * 1024
private let gbMaxIncomingScriptBytes = 24 * 1024 * 1024
private let gbMaxShareFileBytes = 64 * 1024 * 1024
private let gbPdfMaxDocs = 8
private let gbPdfMaxDimension = 4096
private let gbPdfMaxPixels = 16_000_000
private let gbSpeechRmsMinIntervalNs: UInt64 = 60_000_000 // ~16Hz

private enum BoundedFileReadResult {
  case ok(Data)
  case tooLarge(size: Int64, maxBytes: Int)
  case notRegularFile
  case unreadable(Error?)
}

internal let gbIosPdfFallbackPageBox = CGRect(x: 0, y: 0, width: 612, height: 792)
internal let gbIosPdfMaxPageBoxDimension: CGFloat = 1_000_000

internal func gbSanitizeIosPdfPageBox(_ bounds: CGRect) -> CGRect {
  guard !bounds.isNull,
        !bounds.isInfinite,
        !bounds.isEmpty,
        bounds.origin.x.isFinite,
        bounds.origin.y.isFinite,
        abs(bounds.origin.x) <= gbIosPdfMaxPageBoxDimension,
        abs(bounds.origin.y) <= gbIosPdfMaxPageBoxDimension,
        bounds.size.width.isFinite,
        bounds.size.height.isFinite,
        bounds.size.width > 0,
        bounds.size.height > 0,
        bounds.size.width <= gbIosPdfMaxPageBoxDimension,
        bounds.size.height <= gbIosPdfMaxPageBoxDimension else {
    return gbIosPdfFallbackPageBox
  }
  let standardized = bounds.standardized
  guard !standardized.isNull,
        !standardized.isInfinite,
        !standardized.isEmpty,
        standardized.origin.x.isFinite,
        standardized.origin.y.isFinite,
        abs(standardized.origin.x) <= gbIosPdfMaxPageBoxDimension,
        abs(standardized.origin.y) <= gbIosPdfMaxPageBoxDimension,
        standardized.minX.isFinite,
        standardized.minY.isFinite,
        standardized.maxX.isFinite,
        standardized.maxY.isFinite,
        standardized.size.width.isFinite,
        standardized.size.height.isFinite,
        standardized.size.width > 0,
        standardized.size.height > 0,
        standardized.size.width <= gbIosPdfMaxPageBoxDimension,
        standardized.size.height <= gbIosPdfMaxPageBoxDimension else {
    return gbIosPdfFallbackPageBox
  }
  return standardized
}

internal func gbComputePdfRenderSize(
  boxWidth: CGFloat,
  boxHeight: CGFloat,
  requestedWidth: Int,
  maxDimension: Int = gbPdfMaxDimension,
  maxPixels: Int = gbPdfMaxPixels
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

private func gbSanitizeShareFilename(_ rawName: String?) -> String {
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

func gbIsPathStrictlyInsideDirectory(candidateURL: URL, rootDirectoryURL: URL) -> Bool {
  let rootPath = rootDirectoryURL.standardizedFileURL.resolvingSymlinksInPath().path
  let candPath = candidateURL.standardizedFileURL.resolvingSymlinksInPath().path
  guard !rootPath.isEmpty, !candPath.isEmpty, candPath != rootPath else { return false }
  let rootPrefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
  return candPath.hasPrefix(rootPrefix)
}

enum GbOpenUrlValidationResult: Equatable {
  case allowed(URL)
  case rejected(reason: String)
}

func gbValidateExternalOpenUrl(_ raw: String?) -> GbOpenUrlValidationResult {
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

enum GbAudioSourceValidationResult: Equatable {
  case allowed(URL)
  case rejected(reason: String)
}

func gbDefaultPlayAudioAllowedLocalRoots() -> [URL] {
  let tempDir = FileManager.default.temporaryDirectory
  let miniAppSandboxDir = tempDir.appendingPathComponent("grassbag_miniapps", isDirectory: true)
  return [tempDir, miniAppSandboxDir]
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

private func gbNormalizeAudioHostLiteral(_ rawHost: String, stripTrailingDots: Bool = true) -> String {
  var h = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  if h.hasPrefix("[") && h.hasSuffix("]") && h.count >= 2 {
    h = String(h.dropFirst().dropLast())
  }
  if let pctIdx = h.firstIndex(of: "%") {
    h = String(h[..<pctIdx])
  }
  if stripTrailingDots {
    while h.hasSuffix(".") {
      h.removeLast()
    }
  }
  return h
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

private func gbTryParseAudioLegacyIpv4(_ normalizedHost: String) -> [UInt8]? {
  guard !normalizedHost.isEmpty else { return nil }
  let parts = normalizedHost.split(separator: ".", omittingEmptySubsequences: false)
  guard !parts.isEmpty && parts.count <= 4 else { return nil }
  var values: [UInt64] = []
  values.reserveCapacity(parts.count)
  for part in parts {
    guard !part.isEmpty else { return nil }
    let parsed: UInt64?
    if part.hasPrefix("0x") {
      let hex = part.dropFirst(2)
      guard !hex.isEmpty, hex.unicodeScalars.allSatisfy(gbIsAsciiHexDigit) else { return nil }
      parsed = UInt64(hex, radix: 16)
    } else if part.count > 1 && part.hasPrefix("0") {
      guard part.unicodeScalars.allSatisfy(gbIsAsciiOctalDigit) else { return nil }
      parsed = UInt64(part, radix: 8)
    } else {
      guard part.unicodeScalars.allSatisfy(gbIsAsciiDecimalDigit) else { return nil }
      parsed = UInt64(part, radix: 10)
    }
    guard let value = parsed else { return nil }
    values.append(value)
  }

  for i in 0..<(values.count - 1) {
    if values[i] > 255 { return nil }
  }

  switch values.count {
  case 1:
    let v = values[0]
    guard v <= 0xFFFF_FFFF else { return nil }
    return [
      UInt8((v >> 24) & 0xFF),
      UInt8((v >> 16) & 0xFF),
      UInt8((v >> 8) & 0xFF),
      UInt8(v & 0xFF),
    ]
  case 2:
    let last = values[1]
    guard last <= 0xFF_FFFF else { return nil }
    return [
      UInt8(values[0]),
      UInt8((last >> 16) & 0xFF),
      UInt8((last >> 8) & 0xFF),
      UInt8(last & 0xFF),
    ]
  case 3:
    let last = values[2]
    guard last <= 0xFFFF else { return nil }
    return [
      UInt8(values[0]),
      UInt8(values[1]),
      UInt8((last >> 8) & 0xFF),
      UInt8(last & 0xFF),
    ]
  case 4:
    let last = values[3]
    guard last <= 0xFF else { return nil }
    return [
      UInt8(values[0]),
      UInt8(values[1]),
      UInt8(values[2]),
      UInt8(last),
    ]
  default:
    return nil
  }
}

private func gbIsMalformedNumericAudioHost(_ normalizedHost: String) -> Bool {
  guard !normalizedHost.isEmpty else { return true }
  let parts = normalizedHost.split(separator: ".", omittingEmptySubsequences: false)
  guard let last = parts.last, !last.isEmpty else { return true }
  if parts.contains(where: { $0.isEmpty }) {
    return true
  }
  if last.unicodeScalars.allSatisfy(gbIsAsciiDecimalDigit) {
    return true
  }
  if last.hasPrefix("0x") {
    let hex = last.dropFirst(2)
    if hex.isEmpty || hex.unicodeScalars.allSatisfy(gbIsAsciiHexDigit) {
      return true
    }
  }
  return false
}

private func gbParseAudioIpv6Bytes(_ normalizedHost: String) -> [UInt8]? {
  guard !normalizedHost.isEmpty else { return nil }
  var addr6 = in6_addr()
  guard normalizedHost.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 else {
    return nil
  }
  let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
  return bytes.count == 16 ? bytes : nil
}

private func gbExtractAudioEmbeddedIpv4FromIpv6(_ raw: [UInt8]) -> [UInt8]? {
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
  // NAT64 well-known prefix (RFC 6052): 64:ff9b::/96
  if raw[0] == 0x00 && raw[1] == 0x64 && raw[2] == 0xFF && raw[3] == 0x9B
      && raw[4..<12].allSatisfy({ $0 == 0 }) {
    return Array(raw[12..<16])
  }
  // NAT64 local-use prefix (RFC 8215): 64:ff9b:1::/48
  if raw[0] == 0x00 && raw[1] == 0x64 && raw[2] == 0xFF && raw[3] == 0x9B
      && raw[4] == 0x00 && raw[5] == 0x01 {
    return Array(raw[12..<16])
  }
  // 6to4 (RFC 3056): 2002::/16 (bytes 2..5)
  if raw[0] == 0x20 && raw[1] == 0x02 {
    return Array(raw[2..<6])
  }
  // Teredo (RFC 4380): 2001:0000::/32 (bytes 12..15 bitwise-inverted)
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

private func gbIsRestrictedAudioIpv4Bytes(_ v4: [UInt8]) -> Bool {
  guard v4.count == 4 else { return true }
  // 0.0.0.0/8 (unspecified)
  if v4[0] == 0 { return true }
  // 10.0.0.0/8 (RFC 1918 private)
  if v4[0] == 10 { return true }
  // 100.64.0.0/10 (RFC 6598 CGNAT, includes Alibaba Cloud IMDS 100.100.100.200)
  if v4[0] == 100 && (64...127).contains(v4[1]) { return true }
  // 127.0.0.0/8 (loopback)
  if v4[0] == 127 { return true }
  // 169.254.0.0/16 (link-local & AWS/GCP/Azure IMDS 169.254.169.254)
  if v4[0] == 169 && v4[1] == 254 { return true }
  // 172.16.0.0/12 (RFC 1918 private)
  if v4[0] == 172 && (16...31).contains(v4[1]) { return true }
  // 192.0.0.0/24 (IETF protocol assignments) & 192.0.2.0/24 (TEST-NET-1)
  if v4[0] == 192 && v4[1] == 0 && (v4[2] == 0 || v4[2] == 2) { return true }
  // 192.88.99.0/24 (6to4 relay anycast)
  if v4[0] == 192 && v4[1] == 88 && v4[2] == 99 { return true }
  // 192.168.0.0/16 (RFC 1918 private)
  if v4[0] == 192 && v4[1] == 168 { return true }
  // 198.18.0.0/15 (benchmarking)
  if v4[0] == 198 && (v4[1] == 18 || v4[1] == 19) { return true }
  // 198.51.100.0/24 (TEST-NET-2)
  if v4[0] == 198 && v4[1] == 51 && v4[2] == 100 { return true }
  // 203.0.113.0/24 (TEST-NET-3)
  if v4[0] == 203 && v4[1] == 0 && v4[2] == 113 { return true }
  // 224.0.0.0/4 (multicast) & 240.0.0.0/4 (reserved / broadcast)
  if v4[0] >= 224 { return true }
  return false
}

private func gbIsRestrictedAudioIpv6Bytes(_ v6: [UInt8]) -> Bool {
  guard v6.count == 16 else { return true }
  // :: (unspecified)
  if v6.allSatisfy({ $0 == 0 }) { return true }
  // ::1 (loopback)
  if v6[0..<15].allSatisfy({ $0 == 0 }) && v6[15] == 1 { return true }
  // fc00::/7 (ULA, includes AWS IPv6 IMDS fd00:ec2::254)
  if (v6[0] & 0xFE) == 0xFC { return true }
  // fe80::/10 (link-local) & fec0::/10 (deprecated site-local, RFC 3879)
  if v6[0] == 0xFE && ((v6[1] & 0xC0) == 0x80 || (v6[1] & 0xC0) == 0xC0) { return true }
  // ff00::/8 (multicast)
  if v6[0] == 0xFF { return true }
  // 100::/64 (discard-only, RFC 6666)
  if v6[0] == 0x01 && v6[1] == 0x00 && v6[2..<8].allSatisfy({ $0 == 0 }) { return true }
  // 2001:db8::/32 (documentation, RFC 3849)
  if v6[0] == 0x20 && v6[1] == 0x01 && v6[2] == 0x0D && v6[3] == 0xB8 { return true }
  // 2001:2::/48 (benchmarking, RFC 5180)
  if v6[0] == 0x20 && v6[1] == 0x01 && v6[2] == 0x00 && v6[3] == 0x02
      && v6[4] == 0x00 && v6[5] == 0x00 {
    return true
  }
  // 2001:10::/28 & 2001:20::/28 (ORCHID / ORCHIDv2)
  if v6[0] == 0x20 && v6[1] == 0x01 && v6[2] == 0x00
      && ((v6[3] & 0xF0) == 0x10 || (v6[3] & 0xF0) == 0x20) {
    return true
  }
  // Fail closed on NAT64 local-use (64:ff9b:1::/48), 6to4 (2002::/16), and Teredo (2001:0000::/32).
  if (v6[0] == 0x00 && v6[1] == 0x64 && v6[2] == 0xFF && v6[3] == 0x9B && v6[4] == 0x00 && v6[5] == 0x01)
      || (v6[0] == 0x20 && v6[1] == 0x02)
      || (v6[0] == 0x20 && v6[1] == 0x01 && v6[2] == 0x00 && v6[3] == 0x00) {
    return true
  }
  if let embeddedV4 = gbExtractAudioEmbeddedIpv4FromIpv6(v6) {
    return gbIsRestrictedAudioIpv4Bytes(embeddedV4)
  }
  return false
}

func gbIsRestrictedAudioRemoteHost(_ rawHost: String) -> Bool {
  let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty else { return true }

  let hasBrackets = trimmed.contains("[") || trimmed.contains("]")
  if hasBrackets {
    guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 2 else {
      return true
    }
    let inner = trimmed.dropFirst().dropLast()
    if inner.contains("[") || inner.contains("]") {
      return true
    }
  }

  let isIpv6Candidate = hasBrackets || trimmed.contains(":")
  let h = gbNormalizeAudioHostLiteral(trimmed, stripTrailingDots: !isIpv6Candidate)
  guard !h.isEmpty else { return true }

  if h.contains("/") || h.contains("\\") || h.contains("@")
      || h.unicodeScalars.contains(where: {
        $0.value < 0x20 || $0.value == 0x7F
          || CharacterSet.controlCharacters.contains($0)
          || CharacterSet.whitespacesAndNewlines.contains($0)
      }) {
    return true
  }

  if isIpv6Candidate {
    guard let v6 = gbParseAudioIpv6Bytes(h) else {
      return true
    }
    return gbIsRestrictedAudioIpv6Bytes(v6)
  }

  if h == "localhost"
      || h == "ip6-localhost"
      || h == "ip6-loopback"
      || h == "local"
      || (h.hasSuffix(".localhost") && h.count > ".localhost".count)
      || (h.hasSuffix(".local") && h.count > ".local".count) {
    return true
  }

  let metadataDomains = [
    "metadata.google.internal",
    "metadata.goog",
    "metadata.azure.internal",
    "instance-data",
    "instance-data.ec2.internal",
    "metadata.tencentyun.com",
  ]
  for domain in metadataDomains {
    if h == domain || h.hasSuffix(".\(domain)") {
      return true
    }
  }

  if let v4 = gbTryParseAudioLegacyIpv4(h) {
    return gbIsRestrictedAudioIpv4Bytes(v4)
  }

  if gbIsMalformedNumericAudioHost(h) {
    return true
  }

  return false
}

private func gbHasAuthorityUserInfo(_ rawUrl: String) -> Bool {
  guard let schemeRange = rawUrl.range(of: "://") else { return false }
  let authStart = schemeRange.upperBound
  var authEnd = rawUrl.endIndex
  var idx = authStart
  while idx < rawUrl.endIndex {
    let ch = rawUrl[idx]
    if ch == "/" || ch == "?" || ch == "#" {
      authEnd = idx
      break
    }
    idx = rawUrl.index(after: idx)
  }
  return rawUrl[authStart..<authEnd].contains("@")
}

private func gbExtractRawAuthorityHost(_ rawUrl: String) -> String? {
  guard let schemeRange = rawUrl.range(of: "://") else { return nil }
  let authStart = schemeRange.upperBound
  var authEnd = rawUrl.endIndex
  var idx = authStart
  while idx < rawUrl.endIndex {
    let ch = rawUrl[idx]
    if ch == "/" || ch == "?" || ch == "#" {
      authEnd = idx
      break
    }
    idx = rawUrl.index(after: idx)
  }
  let authority = String(rawUrl[authStart..<authEnd])
  guard !authority.isEmpty, !authority.contains("@") else { return nil }
  if authority.hasPrefix("[") {
    guard let closeIdx = authority.firstIndex(of: "]") else {
      return authority
    }
    let afterClose = authority.index(after: closeIdx)
    if afterClose < authority.endIndex, authority[afterClose] != ":" {
      return authority
    }
    return String(authority[...closeIdx])
  }
  if let colonIdx = authority.firstIndex(of: ":") {
    if authority[authority.index(after: colonIdx)...].contains(":") {
      return authority
    }
    return String(authority[..<colonIdx])
  }
  return authority
}

func gbValidatePlayAudioSource(
  _ rawInput: String?,
  allowedLocalRoots: [URL] = gbDefaultPlayAudioAllowedLocalRoots()
) -> GbAudioSourceValidationResult {
  guard let raw = rawInput else {
    return .rejected(reason: "音频路径或 URL 为空")
  }
  for scalar in raw.unicodeScalars {
    if scalar.value < 0x20 || scalar.value == 0x7F || CharacterSet.controlCharacters.contains(scalar) {
      return .rejected(reason: "音频路径或 URL 包含非法控制字符")
    }
  }
  let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " "))
  guard !trimmed.isEmpty else {
    return .rejected(reason: "音频路径或 URL 为空")
  }

  let validateLocalFile: (URL) -> GbAudioSourceValidationResult = { candidate in
    let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
    guard allowedLocalRoots.contains(where: {
      gbIsPathStrictlyInsideDirectory(candidateURL: resolved, rootDirectoryURL: $0)
    }) else {
      return .rejected(reason: "本地音频路径超出允许的沙盒目录")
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
      if trimmed.contains("\\")
          || trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
        return .rejected(reason: "远程音频 URL 包含非法空白或反斜杠")
      }
      guard trimmed.range(of: "://") != nil else {
        return .rejected(reason: "远程音频 URL 格式无效")
      }
      if gbHasAuthorityUserInfo(trimmed) {
        return .rejected(reason: "远程音频 URL 禁止包含内嵌账号密码或 @ 凭据")
      }
      switch gbValidateExternalOpenUrl(trimmed) {
      case .allowed(let url):
        guard let validatedScheme = url.scheme?.lowercased(),
              validatedScheme == "http" || validatedScheme == "https" else {
          return .rejected(reason: "不支持的音频协议: \(scheme)")
        }
        guard let comps = URLComponents(string: trimmed),
              comps.user == nil,
              comps.password == nil,
              url.user == nil,
              url.password == nil else {
          return .rejected(reason: "远程音频 URL 禁止包含内嵌账号密码或 @ 凭据")
        }
        guard let compHost = comps.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !compHost.isEmpty,
              let urlHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !urlHost.isEmpty,
              let rawHost = gbExtractRawAuthorityHost(trimmed),
              !rawHost.isEmpty else {
          return .rejected(reason: "远程音频 URL 主机为空或无效")
        }
        if gbIsRestrictedAudioRemoteHost(rawHost)
            || gbIsRestrictedAudioRemoteHost(compHost)
            || gbIsRestrictedAudioRemoteHost(urlHost) {
          return .rejected(reason: "远程音频 URL 主机受 SSRF 策略限制")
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
      if fileUrl.user != nil || fileUrl.password != nil {
        return .rejected(reason: "不支持包含凭据的 file URL")
      }
      if let host = fileUrl.host, !host.isEmpty, host.lowercased() != "localhost" {
        return .rejected(reason: "不支持包含远程主机的 file URL")
      }
      return validateLocalFile(fileUrl)
    }
    return .rejected(reason: "不支持的音频协议: \(scheme)")
  }

  guard trimmed.hasPrefix("/") else {
    return .rejected(reason: "本地音频路径必须为绝对路径")
  }
  return validateLocalFile(URL(fileURLWithPath: trimmed))
}

// MARK: - Protected Atomic File I/O (R51-A1)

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
#if os(iOS)
    // Apply iOS Data Protection Class C (completeUntilFirstUserAuthentication) directly on the open fd.
    // Best-effort because iOS Simulator host APFS volumes without content protection return ENOTSUP.
    _ = Darwin.fcntl(fd, F_SETPROTECTIONCLASS, Int32(3))
#endif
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

// MARK: - Atomic Keychain Upsert (R56-A2)

internal typealias GbKeychainUpdateHandler = (_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus
internal typealias GbKeychainAddHandler = (_ attributes: CFDictionary) -> OSStatus

internal func gbKeychainUpsertGenericPassword(
  service: String,
  account: String,
  data: Data,
  accessible: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
  updateItem: GbKeychainUpdateHandler = { SecItemUpdate($0, $1) },
  addItem: GbKeychainAddHandler = { SecItemAdd($0, nil) }
) -> OSStatus {
  let matchQuery: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: account,
  ]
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

// MARK: - Remote Audio DNS Validation & Anti-Redirect SSRF Prefetch (R51-A1)

internal let gbIosAudioMaxRedirects = 5
internal let gbIosAudioMaxDownloadBytes = 25 * 1024 * 1024
internal let gbIosAudioRequestTimeoutSeconds: TimeInterval = 15.0
internal let gbIosAudioResourceTimeoutSeconds: TimeInterval = 45.0

internal enum GbIosAudioDnsValidationResult: Equatable {
  case allowed(resolvedAddresses: [String])
  case rejected(reason: String)
}

internal enum GbIosAudioDownloadResult: Equatable {
  case downloaded(fileURL: URL, finalURL: URL, bytes: Int)
  case rejected(reason: String)
  case cancelled
}

internal typealias GbIosAudioDnsResolver = (_ host: String) -> Result<[String], Error>

internal func gbDefaultIosAudioTempDirectory() -> URL {
  return FileManager.default.temporaryDirectory.appendingPathComponent("grassbag_audio_cache", isDirectory: true)
}

internal func gbDefaultIosEphemeralBaseDirectory() -> URL {
  return FileManager.default.temporaryDirectory.appendingPathComponent("grassbag_ephemeral", isDirectory: true)
}

@discardableResult
internal func gbCleanupIosAudioTempDirectory(
  audioTempDirectory: URL = gbDefaultIosAudioTempDirectory(),
  activeAudioFileURL: URL? = nil
) -> Int {
  let activeStdPath = activeAudioFileURL?.standardizedFileURL.path
  let activeResolvedParentChildPath = activeAudioFileURL.map { url -> String in
    url.deletingLastPathComponent()
      .standardizedFileURL
      .resolvingSymlinksInPath()
      .appendingPathComponent(url.lastPathComponent)
      .standardizedFileURL
      .path
  }
  return gbCleanupIosAudioTempDirectoryRecursive(
    directoryURL: audioTempDirectory,
    activeStandardizedPath: activeStdPath,
    activeResolvedParentChildPath: activeResolvedParentChildPath,
    depth: 0,
    maxDepth: 8
  )
}

private func gbCleanupIosAudioTempDirectoryRecursive(
  directoryURL: URL,
  activeStandardizedPath: String?,
  activeResolvedParentChildPath: String?,
  depth: Int,
  maxDepth: Int
) -> Int {
  guard depth <= maxDepth, directoryURL.isFileURL else { return 0 }
  let dirPath = gbStripTrailingSlashes(directoryURL.path)
  guard !dirPath.isEmpty else { return 0 }

  var dirSt = stat()
  guard Darwin.lstat(dirPath, &dirSt) == 0,
        (dirSt.st_mode & S_IFMT) == S_IFDIR else {
    return 0
  }

  let resolvedDirURL = directoryURL.standardizedFileURL.resolvingSymlinksInPath()
  guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else {
    return 0
  }

  var removedCount = 0
  for entry in entries {
    guard !entry.isEmpty, entry != ".", entry != ".." else { continue }
    let itemURL = directoryURL.appendingPathComponent(entry)
    let itemPath = gbStripTrailingSlashes(itemURL.path)
    let itemStdPath = itemURL.standardizedFileURL.path
    let itemResolvedParentChildPath = resolvedDirURL
      .appendingPathComponent(entry)
      .standardizedFileURL
      .path

    if (activeStandardizedPath != nil && itemStdPath == activeStandardizedPath)
      || (activeResolvedParentChildPath != nil && itemResolvedParentChildPath == activeResolvedParentChildPath)
    {
      continue
    }

    var itemSt = stat()
    guard Darwin.lstat(itemPath, &itemSt) == 0 else { continue }
    let itemType = itemSt.st_mode & S_IFMT
    if itemType == S_IFDIR {
      removedCount += gbCleanupIosAudioTempDirectoryRecursive(
        directoryURL: itemURL,
        activeStandardizedPath: activeStandardizedPath,
        activeResolvedParentChildPath: activeResolvedParentChildPath,
        depth: depth + 1,
        maxDepth: maxDepth
      )
      if Darwin.rmdir(itemPath) == 0 {
        removedCount += 1
      }
    } else {
      // Unlink regular files and symlinks (including dangling symlinks) directly without following links.
      if Darwin.unlink(itemPath) == 0 {
        removedCount += 1
      }
    }
  }
  return removedCount
}

internal func gbWriteProtectedShareFile(
  data: Data,
  rawFilename: String?,
  baseDirectory: URL = gbDefaultIosEphemeralBaseDirectory(),
  shareDirectoryName: String = UUID().uuidString
) throws -> (shareDir: URL, fileURL: URL) {
  guard data.count <= gbMaxShareFileBytes else {
    throw GbProtectedFileError.ioFailed(EFBIG)
  }
  let safeDirName = gbSanitizeShareFilename(shareDirectoryName)
  guard safeDirName == shareDirectoryName,
        !safeDirName.isEmpty,
        safeDirName != ".",
        safeDirName != ".." else {
    throw GbProtectedFileError.invalidPath
  }
  let safeName = gbSanitizeShareFilename(rawFilename)

  try gbEnsureProtectedDirectory(baseDirectory)
  let shareDir = baseDirectory.appendingPathComponent(safeDirName, isDirectory: true)
  var shareDirSt = stat()
  if Darwin.lstat(gbStripTrailingSlashes(shareDir.path), &shareDirSt) == 0,
     (shareDirSt.st_mode & S_IFMT) == S_IFLNK {
    throw GbProtectedFileError.symlinkNotAllowed
  }
  guard gbIsPathStrictlyInsideDirectory(candidateURL: shareDir, rootDirectoryURL: baseDirectory) else {
    throw GbProtectedFileError.invalidPath
  }
  try gbEnsureProtectedDirectory(shareDir)

  let fileURL = shareDir.appendingPathComponent(safeName)
  var fileSt = stat()
  if Darwin.lstat(gbStripTrailingSlashes(fileURL.path), &fileSt) == 0,
     (fileSt.st_mode & S_IFMT) == S_IFLNK {
    throw GbProtectedFileError.symlinkNotAllowed
  }
  guard gbIsPathStrictlyInsideDirectory(candidateURL: fileURL, rootDirectoryURL: shareDir) else {
    throw GbProtectedFileError.invalidPath
  }
  try gbWriteProtectedFileAtomic(data: data, to: fileURL)
  return (shareDir: shareDir, fileURL: fileURL)
}

internal func gbIsAllowedIosAudioPublicIpLiteral(_ rawIp: String) -> Bool {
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
    return !gbIsRestrictedAudioIpv4Bytes(bytes)
  }

  var addr6 = in6_addr()
  if ip.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
    let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
    return !gbIsRestrictedAudioIpv6Bytes(bytes)
  }

  return false
}

internal func gbResolveIosAudioHostAddresses(_ rawHost: String) -> Result<[String], Error> {
  var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
  if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
    host = String(host.dropFirst().dropLast())
  }
  guard !host.isEmpty else {
    return .failure(NSError(domain: "GbIosAudioDns", code: Int(EAI_NONAME), userInfo: [NSLocalizedDescriptionKey: "Empty host"]))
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
    return .failure(NSError(domain: "GbIosAudioDns", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg]))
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

internal func gbValidateIosAudioResolvedHost(
  _ rawHost: String,
  dnsResolver: GbIosAudioDnsResolver = gbResolveIosAudioHostAddresses
) -> GbIosAudioDnsValidationResult {
  if gbIsRestrictedAudioRemoteHost(rawHost) {
    return .rejected(reason: "远程音频 URL 目标主机受限，禁止访问回环、内网或元数据地址")
  }
  let normalized = gbNormalizeAudioHostLiteral(rawHost)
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
      if !gbIsAllowedIosAudioPublicIpLiteral(ip) {
        return .rejected(reason: "远程音频 URL 主机解析到受限回环、内网或元数据 IP 地址")
      }
    }
    return .allowed(resolvedAddresses: addresses)
  }
}

internal func gbSanitizeIosAudioTempExtension(url: URL, mimeType: String?) -> String {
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

internal func gbExtractIosHttpRedirectLocation(from response: HTTPURLResponse) -> String? {
  if let val = response.value(forHTTPHeaderField: "Location") {
    return val
  }
  for (key, value) in response.allHeaderFields {
    if let k = key as? String, k.caseInsensitiveCompare("Location") == .orderedSame {
      if let v = value as? String { return v }
      return String(describing: value)
    }
  }
  return nil
}

internal final class GbIosNoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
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

internal func gbMakeDirectNoRedirectIosURLSession(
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
  cfg.httpCookieStorage = nil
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
  return URLSession(configuration: cfg, delegate: delegate ?? GbIosNoRedirectSessionDelegate(), delegateQueue: nil)
}

private enum GbSingleHopIosAudioDownloadOutcome {
  case downloaded(fileURL: URL, finalURL: URL, bytes: Int)
  case redirect(HTTPURLResponse)
  case rejected(reason: String)
  case cancelled
}

private final class GbSafeRemoteIosAudioDownloadDelegate: NSObject, URLSessionDataDelegate {
  private let requestURL: URL
  private let maxBytes: Int
  private let tempDirectory: URL
  private let enforceRemoteAddressPolicy: Bool
  private let isCancelled: () -> Bool

  private let lock = NSLock()
  private var completed = false
  private var onComplete: ((GbSingleHopIosAudioDownloadOutcome) -> Void)?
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
    onComplete: @escaping (GbSingleHopIosAudioDownloadOutcome) -> Void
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

  private func finish(_ outcome: GbSingleHopIosAudioDownloadOutcome) {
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
      let ext = gbSanitizeIosAudioTempExtension(url: httpResp.url ?? requestURL, mimeType: httpResp.mimeType)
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
    for tx in metrics.transactionMetrics {
      if let remoteAddr = tx.remoteAddress, !remoteAddr.isEmpty {
        if !gbIsAllowedIosAudioPublicIpLiteral(remoteAddr) {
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
    tempFileURL = nil
    lock.unlock()
    finish(.downloaded(fileURL: fileURL, finalURL: finalURL, bytes: outBytes))
  }
}

internal func gbDownloadSafeRemoteIosAudio(
  url: URL,
  maxRedirects: Int = gbIosAudioMaxRedirects,
  maxBytes: Int = gbIosAudioMaxDownloadBytes,
  requestTimeout: TimeInterval = gbIosAudioRequestTimeoutSeconds,
  resourceTimeout: TimeInterval = gbIosAudioResourceTimeoutSeconds,
  tempDirectory: URL = gbDefaultIosAudioTempDirectory(),
  protocolClasses: [AnyClass]? = nil,
  dnsResolver: @escaping GbIosAudioDnsResolver = gbResolveIosAudioHostAddresses,
  urlValidator: @escaping (String) -> GbAudioSourceValidationResult = { gbValidatePlayAudioSource($0, allowedLocalRoots: []) },
  validateInitialHop: Bool = true,
  enforceConnectedRemoteAddressPolicy: Bool = true,
  workQueue: DispatchQueue = DispatchQueue.global(qos: .userInitiated),
  isCancelled: @escaping () -> Bool = { false },
  onActiveTask: ((URLSessionTask?) -> Void)? = nil,
  completion: @escaping (GbIosAudioDownloadResult) -> Void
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
          switch gbValidateIosAudioResolvedHost(host, dnsResolver: dnsResolver) {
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
      let delegate = GbSafeRemoteIosAudioDownloadDelegate(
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
          guard let rawLocation = gbExtractIosHttpRedirectLocation(from: redirectResp) else {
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

      let session = gbMakeDirectNoRedirectIosURLSession(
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

// MARK: - Incoming URL Confused-Deputy & Domain Bypass Hardening (R51-A1)

internal func gbDefaultDocumentsInboxDirectory() -> URL? {
  guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
    return nil
  }
  return docs.appendingPathComponent("Inbox", isDirectory: true)
}

internal func gbDefaultIncomingFileForbiddenPrivateRoots() -> [URL] {
  var roots: [URL] = []
  roots.append(contentsOf: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask))
  roots.append(Bundle.main.bundleURL)
  roots.append(FileManager.default.temporaryDirectory)
  return roots
}

internal func gbDefaultAppContainerRoot() -> URL {
  return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
}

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

internal func gbIsTrustedScriptingImportDeepLink(_ url: URL) -> Bool {
  let raw = url.absoluteString
  guard !raw.isEmpty,
        !gbContainsControlCharacters(raw),
        !gbContainsPercentEncodedControlCharacters(raw),
        !gbContainsControlCharacters(url.path) else {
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
    return true
  }

  guard scheme == "http" || scheme == "https" else {
    return false
  }
  if raw.contains("\\")
      || raw.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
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
  return comps.path.contains("import_scripts") && url.standardized.path.contains("import_scripts")
}

internal func gbIsSafeIncomingImportFileURL(
  _ url: URL,
  hasSecurityScopeAccess: Bool,
  documentsInboxDirectory: URL? = gbDefaultDocumentsInboxDirectory(),
  forbiddenPrivateRoots: [URL] = gbDefaultIncomingFileForbiddenPrivateRoots(),
  appContainerRoot: URL? = gbDefaultAppContainerRoot()
) -> Bool {
  guard url.isFileURL else { return false }
  let raw = url.absoluteString
  guard !raw.isEmpty,
        !gbContainsControlCharacters(raw),
        !gbContainsPercentEncodedControlCharacters(raw) else { return false }
  if url.user != nil || url.password != nil { return false }
  if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" { return false }

  let standardizedPath = gbStripTrailingSlashes(url.standardizedFileURL.path)
  guard !standardizedPath.isEmpty, standardizedPath != "/", !gbContainsControlCharacters(standardizedPath) else {
    return false
  }

  // Reject leaf symlinks, directories, FIFOs, devices, and missing files before following symlinks.
  var rawSt = stat()
  guard Darwin.lstat(standardizedPath, &rawSt) == 0 else {
    return false
  }
  guard (rawSt.st_mode & S_IFMT) == S_IFREG else {
    return false
  }

  let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
  let resolvedPath = gbStripTrailingSlashes(resolvedURL.path)
  guard !resolvedPath.isEmpty, resolvedPath != "/" else {
    return false
  }

  var resolvedSt = stat()
  guard stat(resolvedPath, &resolvedSt) == 0,
        (resolvedSt.st_mode & S_IFMT) == S_IFREG else {
    return false
  }
  guard let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]),
        values.isRegularFile == true,
        values.isDirectory != true else {
    return false
  }

  for forbiddenRoot in forbiddenPrivateRoots {
    let canonicalRoot = gbStripTrailingSlashes(forbiddenRoot.standardizedFileURL.resolvingSymlinksInPath().path)
    if resolvedPath == canonicalRoot
        || gbIsPathStrictlyInsideDirectory(candidateURL: resolvedURL, rootDirectoryURL: forbiddenRoot) {
      return false
    }
  }

  if let inboxDir = documentsInboxDirectory,
     gbIsPathStrictlyInsideDirectory(candidateURL: resolvedURL, rootDirectoryURL: inboxDir) {
    return true
  }

  if let containerRoot = appContainerRoot {
    let canonicalContainer = gbStripTrailingSlashes(containerRoot.standardizedFileURL.resolvingSymlinksInPath().path)
    if resolvedPath == canonicalContainer
        || gbIsPathStrictlyInsideDirectory(candidateURL: resolvedURL, rootDirectoryURL: containerRoot) {
      return false
    }
  }

  return hasSecurityScopeAccess
}

private func gbSanitizeStoreKey(_ raw: String) -> String {
  var safe = raw.replacingOccurrences(of: "[^A-Za-z0-9_.-]", with: "_", options: .regularExpression)
  while safe.contains("..") {
    safe = safe.replacingOccurrences(of: "..", with: "_")
  }
  while safe.hasPrefix(".") {
    safe.removeFirst()
  }
  return safe.isEmpty ? "default" : safe
}

private func gbCookieMatches(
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

struct GbWebViewCookiePair: Equatable {
  let name: String
  let value: String
}

struct GbValidatedWebViewCookieRequest: Equatable {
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

func gbValidateWebViewCookieUrl(_ rawUrl: String?) -> URL? {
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
        !compHost.contains("/"),
        !compHost.contains("\\") else {
    return nil
  }
  return url
}

func gbParseWebViewCookieHeader(_ rawHeader: String?) -> [GbWebViewCookiePair] {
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

func gbValidateWebViewCookieSetRequest(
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

private final class LanScanCancelToken {
  private let lock = NSLock()
  private var cancelled = false
  private var handlers: [() -> Void] = []

  var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  func addCancelHandler(_ handler: @escaping () -> Void) {
    let runImmediately: Bool
    lock.lock()
    if cancelled {
      runImmediately = true
    } else {
      handlers.append(handler)
      runImmediately = false
    }
    lock.unlock()
    if runImmediately {
      handler()
    }
  }

  func cancel() {
    let toRun: [() -> Void]
    lock.lock()
    if cancelled {
      lock.unlock()
      return
    }
    cancelled = true
    toRun = handlers
    handlers.removeAll()
    lock.unlock()
    for handler in toRun {
      handler()
    }
  }
}

// MARK: - Native UIKit PlatformViews (Apple Native Controls & iOS 26 Liquid Glass)

private final class IosNativeGlassPlatformView: NSObject, FlutterPlatformView {
  private let container: UIView
  private let effectView: UIVisualEffectView
  private let channel: FlutterMethodChannel

  init(frame: CGRect, viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.container = UIView(frame: frame)
    self.container.backgroundColor = .clear
    self.container.isUserInteractionEnabled = false
    self.effectView = UIVisualEffectView(frame: container.bounds)
    self.effectView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    self.effectView.isUserInteractionEnabled = false
    self.effectView.layer.cornerCurve = .continuous
    self.effectView.clipsToBounds = true
    self.container.addSubview(self.effectView)
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_glass_\(viewId)",
      binaryMessenger: messenger
    )
    super.init()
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

  deinit {
    gbClearMethodChannel(channel)
  }

  func view() -> UIView { container }

  private func applyParams(_ dict: [String: Any]) {
    let elevated = (dict["elevated"] as? Bool) ?? false
    let isDark = dict["isDark"] as? Bool
    let radius = CGFloat((dict["borderRadius"] as? NSNumber)?.doubleValue ?? 22.0)
    let tintArgb = (dict["tintArgb"] as? NSNumber)?.intValue

    container.overrideUserInterfaceStyle = gbInterfaceStyle(isDark: isDark)
    effectView.layer.cornerRadius = radius

    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      let interactive = (dict["interactive"] as? Bool) ?? false
      let glass = UIGlassEffect(style: elevated ? .regular : .clear)
      glass.isInteractive = interactive
      if let tint = gbUiColorFromArgb(tintArgb) {
        glass.tintColor = tint
      }
      effectView.effect = glass
      return
    }
    #endif
    effectView.effect = UIBlurEffect(style: elevated ? .systemChromeMaterial : .systemThinMaterial)
    effectView.contentView.backgroundColor = gbUiColorFromArgb(tintArgb)
  }
}

final class GrassBagIosNativeGlassFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    return IosNativeGlassPlatformView(
      frame: frame,
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

private final class IosNativeSwitchPlatformView: NSObject, FlutterPlatformView {
  private let container: UIView
  private let toggle = UISwitch()
  private let channel: FlutterMethodChannel
  private var suppressCallback = false

  init(frame: CGRect, viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.container = UIView(frame: frame)
    self.container.backgroundColor = .clear
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_switch_\(viewId)",
      binaryMessenger: messenger
    )
    super.init()
    toggle.translatesAutoresizingMaskIntoConstraints = false
    toggle.addTarget(self, action: #selector(onSwitchChanged(_:)), for: .valueChanged)
    container.addSubview(toggle)
    NSLayoutConstraint.activate([
      toggle.centerXAnchor.constraint(equalTo: container.centerXAnchor),
      toggle.centerYAnchor.constraint(equalTo: container.centerYAnchor),
    ])
    applyParams(args, animated: false)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      if call.method == "update", let dict = call.arguments as? [String: Any] {
        self.applyParams(dict, animated: true)
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit {
    gbClearMethodChannel(channel)
  }

  func view() -> UIView { container }

  private func applyParams(_ dict: [String: Any], animated: Bool) {
    suppressCallback = true
    defer { suppressCallback = false }
    container.overrideUserInterfaceStyle = gbInterfaceStyle(isDark: dict["isDark"] as? Bool)
    let val = (dict["value"] as? Bool) ?? false
    if toggle.isOn != val {
      toggle.setOn(val, animated: animated)
    }
    toggle.isEnabled = (dict["enabled"] as? Bool) ?? true
    if let tint = gbUiColorFromArgb((dict["activeArgb"] as? NSNumber)?.intValue) {
      toggle.onTintColor = tint
    }
  }

  @objc private func onSwitchChanged(_ sender: UISwitch) {
    guard !suppressCallback else { return }
    channel.invokeMethod("changed", arguments: ["value": sender.isOn])
  }
}

final class GrassBagIosNativeSwitchFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    return IosNativeSwitchPlatformView(
      frame: frame,
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

private final class IosNativeSliderPlatformView: NSObject, FlutterPlatformView {
  private let container: UIView
  private let slider = UISlider()
  private let channel: FlutterMethodChannel
  private let feedback = UISelectionFeedbackGenerator()
  private var divisions: Int?
  private var lastStepIndex: Int?
  private var suppressCallback = false

  init(frame: CGRect, viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.container = UIView(frame: frame)
    self.container.backgroundColor = .clear
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_slider_\(viewId)",
      binaryMessenger: messenger
    )
    super.init()
    slider.isContinuous = true
    slider.translatesAutoresizingMaskIntoConstraints = false
    slider.addTarget(self, action: #selector(onValueChanged(_:)), for: .valueChanged)
    slider.addTarget(self, action: #selector(onTouchEnded(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel])
    container.addSubview(slider)
    NSLayoutConstraint.activate([
      slider.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
      slider.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
      slider.centerYAnchor.constraint(equalTo: container.centerYAnchor),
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

  deinit {
    gbClearMethodChannel(channel)
  }

  func view() -> UIView { container }

  private func snappedValue(_ raw: Float) -> (Double, Int?) {
    let minV = Double(slider.minimumValue)
    let maxV = Double(slider.maximumValue)
    guard maxV > minV else { return (minV, nil) }
    let clamped = min(max(Double(raw), minV), maxV)
    guard let div = divisions, div > 0 else { return (clamped, nil) }
    let step = (maxV - minV) / Double(div)
    let idx = Int(((clamped - minV) / step).rounded())
    return (min(max(minV + Double(idx) * step, minV), maxV), idx)
  }

  private func applyParams(_ dict: [String: Any]) {
    suppressCallback = true
    defer { suppressCallback = false }
    container.overrideUserInterfaceStyle = gbInterfaceStyle(isDark: dict["isDark"] as? Bool)
    let minV = Float((dict["min"] as? NSNumber)?.doubleValue ?? 0.0)
    let maxRaw = Float((dict["max"] as? NSNumber)?.doubleValue ?? 1.0)
    let maxV = maxRaw > minV ? maxRaw : (minV + 1.0)
    let val = Float((dict["value"] as? NSNumber)?.doubleValue ?? Double(minV))
    divisions = (dict["divisions"] as? NSNumber)?.intValue
    slider.minimumValue = minV
    slider.maximumValue = maxV
    if !slider.isTracking {
      slider.value = min(max(val, minV), maxV)
    }
    slider.isEnabled = (dict["enabled"] as? Bool) ?? true
    if let tint = gbUiColorFromArgb((dict["activeArgb"] as? NSNumber)?.intValue) {
      slider.minimumTrackTintColor = tint
    }
  }

  @objc private func onValueChanged(_ sender: UISlider) {
    guard !suppressCallback else { return }
    let (v, stepIdx) = snappedValue(sender.value)
    if let stepIdx = stepIdx {
      sender.value = Float(v)
      if lastStepIndex != nil && lastStepIndex != stepIdx {
        feedback.selectionChanged()
      }
      lastStepIndex = stepIdx
    }
    channel.invokeMethod("changed", arguments: ["value": v])
  }

  @objc private func onTouchEnded(_ sender: UISlider) {
    guard !suppressCallback else { return }
    let (v, _) = snappedValue(sender.value)
    sender.value = Float(v)
    lastStepIndex = nil
    channel.invokeMethod("changeEnd", arguments: ["value": v])
  }
}

final class GrassBagIosNativeSliderFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    return IosNativeSliderPlatformView(
      frame: frame,
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

private final class IosNativeSegmentedPlatformView: NSObject, FlutterPlatformView {
  private let container: UIView
  private let control = UISegmentedControl()
  private let channel: FlutterMethodChannel
  private var currentLabels: [String] = []
  private var suppressCallback = false

  init(frame: CGRect, viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.container = UIView(frame: frame)
    self.container.backgroundColor = .clear
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_segmented_\(viewId)",
      binaryMessenger: messenger
    )
    super.init()
    control.translatesAutoresizingMaskIntoConstraints = false
    control.addTarget(self, action: #selector(onSegmentChanged(_:)), for: .valueChanged)
    container.addSubview(control)
    NSLayoutConstraint.activate([
      control.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      control.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      control.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
      control.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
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

  deinit {
    gbClearMethodChannel(channel)
  }

  func view() -> UIView { container }

  private func applyParams(_ dict: [String: Any]) {
    suppressCallback = true
    defer { suppressCallback = false }
    container.overrideUserInterfaceStyle = gbInterfaceStyle(isDark: dict["isDark"] as? Bool)
    let labels = (dict["labels"] as? [String]) ?? []
    if labels != currentLabels {
      currentLabels = labels
      control.removeAllSegments()
      for (i, label) in labels.enumerated() {
        control.insertSegment(withTitle: label, at: i, animated: false)
      }
    }
    if !labels.isEmpty {
      let idx = min(max((dict["selectedIndex"] as? NSNumber)?.intValue ?? 0, 0), labels.count - 1)
      if control.selectedSegmentIndex != idx {
        control.selectedSegmentIndex = idx
      }
    }
  }

  @objc private func onSegmentChanged(_ sender: UISegmentedControl) {
    guard !suppressCallback, sender.selectedSegmentIndex >= 0 else { return }
    channel.invokeMethod("selected", arguments: ["index": sender.selectedSegmentIndex])
  }
}

final class GrassBagIosNativeSegmentedFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    return IosNativeSegmentedPlatformView(
      frame: frame,
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

// MARK: - Invisible UIMenu Anchor Button (Public UIKit API)

private final class IosAnchorMenuButton: UIButton {
  var onMenuDismissed: (() -> Void)?

  deinit {
    if let cb = onMenuDismissed {
      onMenuDismissed = nil
      if Thread.isMainThread {
        cb()
      } else {
        DispatchQueue.main.async { cb() }
      }
    }
  }

  override func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction,
    willEndFor configuration: UIContextMenuConfiguration,
    animator: (any UIContextMenuInteractionAnimating)?
  ) {
    super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
    if let animator = animator {
      animator.addCompletion { [weak self] in
        guard let self = self, let cb = self.onMenuDismissed else { return }
        self.onMenuDismissed = nil
        cb()
      }
    } else {
      let cb = onMenuDismissed
      onMenuDismissed = nil
      cb?()
    }
  }
}

// MARK: - Main iOS / iPadOS Native Bridge Plugin

final class GrassBagIosBridge: NSObject,
  FlutterPlugin,
  FlutterStreamHandler,
  UIDocumentPickerDelegate,
  PHPickerViewControllerDelegate,
  UIImagePickerControllerDelegate,
  UINavigationControllerDelegate,
  AVSpeechSynthesizerDelegate,
  UNUserNotificationCenterDelegate,
  CLLocationManagerDelegate,
  SFSafariViewControllerDelegate
{
  static let shared = GrassBagIosBridge()

  private var methodChannel: FlutterMethodChannel?
  private var eventChannel: FlutterEventChannel?
  private var eventSink: FlutterEventSink?

  private var pendingPairingLink: String?
  private var pendingNotificationPayload: [String: String]?
  private var pendingScriptingImports: [[String: Any]] = []
  private var pendingPickerResult: FlutterResult?
  private weak var activeAuthSafariVc: SFSafariViewController?
  private var suppressingAuthSafariDismissEvent: Bool = false
  private weak var activeMenuAnchor: IosAnchorMenuButton?
  private var pendingContextMenuResolve: ((String?) -> Void)?
  private var activeMenuToken: UUID?
  private var notificationObservers: [NSObjectProtocol] = []

  // Native Audio Player & CoreLocation
  private let audioStateLock = NSLock()
  private let audioDownloadQueue = DispatchQueue(label: "dev.grassbag.ios.audio-download", qos: .userInitiated)
  internal var mediaPlayer: AVPlayer?
  private var mediaPlayerEndObserver: NSObjectProtocol?
  private var activeAudioDownloadTask: URLSessionTask?
  private var pendingAudioPlayCancel: (() -> Void)?
  internal var audioGeneration: UInt64 = 0
  internal var activeRemoteAudioTempURL: URL?
  private var locationManager: CLLocationManager?
  private var pendingLocationResults: [FlutterResult] = []
  private var locationTimeoutWork: DispatchWorkItem?

  // PDFKit cache (accessed exclusively on pdfQueue)
  private let pdfQueue = DispatchQueue(label: "dev.grassbag.ios.pdf", qos: .userInitiated)
  private var pdfDocs: [String: PDFDocument] = [:]
  private var pdfDocOrder: [String] = []

  // Serialized off-main-thread JSON store queue
  private let jsonStoreQueue = DispatchQueue(label: "dev.grassbag.ios.json-store", qos: .userInitiated)

  // Phase 3-A: EventKit serial queue & shared store
  private let eventKitQueue = DispatchQueue(label: "dev.grassbag.ios.eventkit", qos: .userInitiated)
  private lazy var eventStore = EKEventStore()

  // LAN scan cancellation
  private let lanScanLock = NSLock()
  private var activeLanScanToken: LanScanCancelToken?

  // Speech, WAV recording & TTS
  internal var audioRecorder: AVAudioRecorder?
  internal var wavRecordURL: URL?
  internal var wavGeneration: UInt64 = 0
  private var audioEngine: AVAudioEngine?
  private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
  private var speechTask: SFSpeechRecognitionTask?
  private var speechGeneration: UInt64 = 0
  private let ttsSynth = AVSpeechSynthesizer()
  private var activeUtteranceId: String?
  private var activeTtsUtterance: AVSpeechUtterance?

  private override init() {
    super.init()
    ttsSynth.delegate = self
    IosRuntimeController.shared.offloadDelegate = self
    IosRuntimeController.shared.onEmitEvent = { [weak self] type, data in
      self?.emitEvent(type, data: data)
    }
  }

  deinit {
    _ = resetAudioPlaybackState(bumpGeneration: true, deactivateSession: false)
    for token in notificationObservers {
      NotificationCenter.default.removeObserver(token)
    }
    notificationObservers.removeAll()
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    shared.attach(with: registrar)
  }

  func attach(with registrar: FlutterPluginRegistrar) {
    for token in notificationObservers {
      NotificationCenter.default.removeObserver(token)
    }
    notificationObservers.removeAll()

    let messenger = registrar.messenger()
    let mChannel = FlutterMethodChannel(name: "dev.grassbag/native", binaryMessenger: messenger)
    registrar.addMethodCallDelegate(self, channel: mChannel)
    self.methodChannel = mChannel

    let eChannel = FlutterEventChannel(name: "dev.grassbag/native_events", binaryMessenger: messenger)
    eChannel.setStreamHandler(self)
    self.eventChannel = eChannel

    // Register Apple Native Component PlatformView Factories
    registrar.register(GBSurfaceFactory(messenger: messenger), withId: GBSurfaceFactory.name)
    registrar.register(GBComposerFactory(messenger: messenger), withId: GBComposerFactory.name)
    registrar.register(GrassBagIosNativeGlassFactory(messenger: messenger), withId: "dev.grassbag/native_glass")
    registrar.register(GrassBagIosNativeSwitchFactory(messenger: messenger), withId: "dev.grassbag/native_switch")
    registrar.register(GrassBagIosNativeSliderFactory(messenger: messenger), withId: "dev.grassbag/native_slider")
    registrar.register(GrassBagIosNativeSegmentedFactory(messenger: messenger), withId: "dev.grassbag/native_segmented")

    UNUserNotificationCenter.current().delegate = self
    let center = NotificationCenter.default
    notificationObservers.append(
      center.addObserver(
        forName: ProcessInfo.thermalStateDidChangeNotification,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        guard let self = self else { return }
        let snapshot = self.syncAndSnapshotPowerThermal()
        self.emitEvent("device.power_thermal", data: snapshot)
      }
    )
    notificationObservers.append(
      center.addObserver(
        forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        guard let self = self else { return }
        let snapshot = self.syncAndSnapshotPowerThermal()
        self.emitEvent("device.power_thermal", data: snapshot)
      }
    )
    notificationObservers.append(
      center.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        self?.handleSystemMemoryWarning()
      }
    )
    _ = syncAndSnapshotPowerThermal()
  }

  func handleIncomingURL(_ url: URL) {
    let raw = url.absoluteString
    guard !raw.isEmpty, !gbContainsControlCharacters(raw) else { return }
    if gbIsTrustedScriptingImportDeepLink(url) {
      enqueueScriptingImport(["kind": "url", "uri": raw])
      return
    }
    if url.isFileURL {
      let ext = url.pathExtension.lowercased()
      if ["scripting", "zip", "tsx", "ts", "jsx", "js"].contains(ext) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
          autoreleasepool {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
              if accessed { url.stopAccessingSecurityScopedResource() }
            }
            guard gbIsSafeIncomingImportFileURL(url, hasSecurityScopeAccess: accessed) else {
              return
            }
            let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
            guard case .ok(let data) = Self.readBoundedFileData(
              at: resolvedURL,
              maxBytes: gbMaxIncomingScriptBytes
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
    guard let scheme = url.scheme?.lowercased(),
          scheme == "grassbag",
          raw.lowercased().hasPrefix("grassbag://") else {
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
    let snapshot = syncAndSnapshotPowerThermal()
    emitEvent("device.power_thermal", data: snapshot)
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

  // MARK: - MethodChannel Dispatcher

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = (call.arguments as? [String: Any]) ?? [:]

    switch call.method {
    // 1. Native UIKit UIMenu, UIAlertController & SF Symbols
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
      let style: UIUserInterfaceStyle = followSystem ? .unspecified : (isDark ? .dark : .light)
      for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
        for win in scene.windows {
          win.overrideUserInterfaceStyle = style
          if let bg = (args["bgSolid"] as? NSNumber)?.intValue, let color = gbUiColorFromArgb(bg) {
            win.backgroundColor = color
          }
        }
      }
      result(true)
    case "app.syncActiveHost":
      result(true)

    // 3. Hardware Keychain Vault
    case "vault.put":
      guard let key = args["key"] as? String, let val = args["value"] as? String else {
        result(false)
        return
      }
      result(vaultPut(key: key, value: val))
    case "vault.get":
      guard let key = args["key"] as? String else { result(nil); return }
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

    // 5. Pickers, Camera, Share (iPad Popover Safe!), Save Image, Clipboard, QR Vision & PDFKit
    case "picker.pickFile":
      pickFileIos(mime: (args["mime"] as? String) ?? "*/*", result: result)
    case "picker.takePhoto":
      takePhotoIos(result: result)
    case "device.openUrl":
      switch gbValidateExternalOpenUrl(args["url"] as? String) {
      case .allowed(let url):
        UIApplication.shared.open(url, options: [:]) { ok in
          result(ok)
        }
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
        DispatchQueue.main.async { [weak self] in
          guard let self = self, let presenter = gbTopViewController() else {
            result(false)
            return
          }
          let config = SFSafariViewController.Configuration()
          config.entersReaderIfAvailable = false
          config.barCollapsingEnabled = false
          let safari = SFSafariViewController(url: url, configuration: config)
          safari.delegate = self
          safari.dismissButtonStyle = .cancel
          safari.modalPresentationStyle = .pageSheet
          self.suppressingAuthSafariDismissEvent = false
          self.activeAuthSafariVc = safari
          presenter.present(safari, animated: true) {
            result(true)
          }
        }
      case .rejected(let reason):
        result(FlutterError(code: "URL_SCHEME_BLOCKED", message: reason, details: nil))
      }
    case "auth.dismissWebBrowser":
      DispatchQueue.main.async { [weak self] in
        guard let self = self else {
          result(false)
          return
        }
        if let safari = self.activeAuthSafariVc, !safari.isBeingDismissed {
          self.suppressingAuthSafariDismissEvent = true
          self.activeAuthSafariVc = nil
          safari.dismiss(animated: true) {
            self.suppressingAuthSafariDismissEvent = false
            result(true)
          }
        } else {
          self.activeAuthSafariVc = nil
          self.suppressingAuthSafariDismissEvent = false
          result(false)
        }
      }
    case "device.shareText":
      let text = (args["text"] as? String) ?? ""
      presentShareSheet(items: [text], args: args, result: result)
    case "device.shareFile", "device.saveFile":
      shareFileIos(args: args, result: result)
    case "device.saveImage":
      saveImageToPhotos(args: args, result: result)
    case "clipboard.readItem":
      readClipboardBinaryIos(result: result)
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
      openPdf(typed.data, result: result)
    case "pdf.renderPage":
      renderPdfPage(args: args, result: result)
    case "pdf.close":
      let docId = args["docId"] as? String
      closePdf(docId: docId, result: result)

    // 6. LAN Discovery & Local IPs
    case "device.localIps":
      result(getLocalIPv4Addresses())
    case "lan.scan":
      let port = (args["port"] as? NSNumber)?.intValue ?? 3080
      scanLanHosts(port: port, result: result)

    // 7. WKWebView Cookie Store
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
      WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeCookies], modifiedSince: .distantPast) {
        result(true)
      }

    // 8. Speech Recognition, WAV Recording & TTS
    case "speech.isAvailable":
      result(SFSpeechRecognizer()?.isAvailable ?? false)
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
      stopTts()
      result(true)
    case "audio.play":
      playAudioIos(args: args, result: result)
    case "audio.pause":
      audioStateLock.lock()
      let pausePlayer = mediaPlayer
      audioStateLock.unlock()
      pausePlayer?.pause()
      result(true)
    case "audio.resume":
      audioStateLock.lock()
      let resumePlayer = mediaPlayer
      audioStateLock.unlock()
      resumePlayer?.play()
      result(resumePlayer != nil)
    case "audio.stop":
      stopAudioPlayerIos()
      result(true)
    case "audio.setVolume":
      let vol = Float((args["volume"] as? NSNumber)?.doubleValue ?? 1.0)
      audioStateLock.lock()
      let volPlayer = mediaPlayer
      audioStateLock.unlock()
      volPlayer?.volume = max(0.0, min(1.0, vol))
      result(true)
    case "device.getLocation":
      requestCurrentLocationIos(result: result)
    case "scripting.takePending":
      let items = pendingScriptingImports
      pendingScriptingImports.removeAll()
      result(items)

    // 9. Notifications, Deep Links, Power/Thermal & Permissions
    case "service.notify":
      postLocalNotification(args: args, result: result)
    case "service.cancelNotify":
      if let tag = args["tag"] as? String {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [tag])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [tag])
      }
      result(true)
    case "service.takePendingNotification":
      let p = pendingNotificationPayload
      pendingNotificationPayload = nil
      result(p)
    case "service.takePendingNotificationActions":
      result([])
    case "pairing.takePendingLink":
      let link = pendingPairingLink
      pendingPairingLink = nil
      result(link)
    case "share.takePending":
      result([])
    case "device.powerThermalStatus":
      result(syncAndSnapshotPowerThermal())
    case "permissions.status":
      getPermissionsStatus(result: result)
    case "permissions.requestRuntime":
      requestRuntimePermission(target: (args["target"] as? String) ?? "", result: result)
    case "permissions.openSettings":
      if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
      }
      result(true)

    // 10. iOS Dual-Layer Local DSH Container (`NodeMobile 24` + `iSH-ARM64` Alpine) & PTY Terminal
    case "runtime.status":
      let forRebuild = (args["forRebuild"] as? Bool) == true
      DispatchQueue.global(qos: .userInitiated).async {
        let status = IosRuntimeController.shared.getStatus(forRebuild: forRebuild)
        DispatchQueue.main.async { result(status) }
      }
    case "runtime.bootstrap":
      IosRuntimeController.shared.bootstrapRuntime { res in
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.cancelBootstrap":
      result(IosRuntimeController.shared.cancelBootstrap())
    case "runtime.setRuntimeMirror":
      let url = (args["url"] as? String) ?? ""
      result(IosRuntimeController.shared.setRuntimeMirrorUrl(url))
    case "runtime.startEngine":
      IosRuntimeController.shared.startEngine { res in
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.stopEngine":
      DispatchQueue.global(qos: .userInitiated).async {
        let res = IosRuntimeController.shared.stopEngine()
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.restartEngine":
      IosRuntimeController.shared.restartEngine { res in
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.ensureHealthy":
      let trigger = (args["trigger"] as? String) ?? "flutter"
      let allowRestart = (args["allowRestart"] as? Bool) ?? true
      DispatchQueue.global(qos: .userInitiated).async {
        let res = IosRuntimeController.shared.ensureLocalEngineHealthy(trigger: trigger, allowRestart: allowRestart)
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.enableLocalWebUi":
      IosRuntimeController.shared.enableLocalWebUi { res in
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.cleanCache":
      DispatchQueue.global(qos: .userInitiated).async {
        let res = IosRuntimeController.shared.cleanCache()
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.rebuildContainer":
      let token = args["rebuildToken"] as? String
      IosRuntimeController.shared.rebuildContainerPreserveHome(rebuildToken: token) { res in
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.engineLogs":
      result(IosRuntimeController.shared.getEngineLogs())
    case "runtime.upgradeAb":
      let version = (args["version"] as? String) ?? "0.3.0-rc.2"
      let remoteUrl = args["remoteUrl"] as? String
      let expectedSha256 = args["expectedSha256"] as? String
      IosRuntimeController.shared.performAbUpgrade(
        version: version,
        remoteUrl: remoteUrl,
        expectedSha256: expectedSha256
      ) { res in
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.rollback":
      IosRuntimeController.shared.rollbackLkg { res in
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.setExecutor":
      let mode = (args["mode"] as? String) ?? "ish+nodemobile"
      result(IosRuntimeController.shared.setExecutorMode(mode))
    case "runtime.setSdcardMounted":
      result(["ok": true, "status": IosRuntimeController.shared.getStatus()])
    case "runtime.setSystemProxy":
      let enabled = (args["enabled"] as? Bool) ?? false
      result(IosRuntimeController.shared.setSystemProxy(enabled))
    case "runtime.installToolkit":
      let id = (args["id"] as? String) ?? ""
      let packages = (args["packages"] as? [String]) ?? []
      IosRuntimeController.shared.installToolkit(id: id, packages: packages) { res in
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.exportBackup":
      let pass = (args["passphrase"] as? String) ?? ""
      DispatchQueue.global(qos: .userInitiated).async {
        let res = IosRuntimeController.shared.exportEncryptedBackup(passphrase: pass)
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.listBackups":
      DispatchQueue.global(qos: .userInitiated).async {
        let res = IosRuntimeController.shared.listEncryptedBackups()
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.previewBackup":
      let path = (args["path"] as? String) ?? ""
      let pass = (args["passphrase"] as? String) ?? ""
      DispatchQueue.global(qos: .userInitiated).async {
        let res = IosRuntimeController.shared.previewEncryptedBackup(path: path, passphrase: pass)
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.restoreBackup":
      let path = (args["path"] as? String) ?? ""
      let pass = (args["passphrase"] as? String) ?? ""
      IosRuntimeController.shared.restoreEncryptedBackup(path: path, passphrase: pass) { res in
        DispatchQueue.main.async { result(res) }
      }
    case "runtime.shareBackupFile":
      let path = ((args["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let filename = gbSanitizeShareFilename((args["filename"] as? String) ?? "GrassBag-iOS-Backup.gbag.enc")
      guard !path.isEmpty,
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
        result(false)
        return
      }
      let backupsRoot = docs.appendingPathComponent("GrassBagBackups", isDirectory: true)
      let rawUrl = URL(fileURLWithPath: path)
      guard gbIsPathStrictlyInsideDirectory(candidateURL: rawUrl, rootDirectoryURL: backupsRoot) else {
        result(false)
        return
      }
      let resolvedUrl = rawUrl.standardizedFileURL.resolvingSymlinksInPath()
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: resolvedUrl.path, isDirectory: &isDir), !isDir.boolValue else {
        result(false)
        return
      }
      presentShareSheet(items: [resolvedUrl], args: ["subject": filename], result: result)

    case "term.start":
      let tabId = (args["tabId"] as? String) ?? "local-1"
      let cwd = args["cwd"] as? String
      let cols = (args["cols"] as? NSNumber)?.intValue ?? 80
      let rows = (args["rows"] as? NSNumber)?.intValue ?? 24
      DispatchQueue.global(qos: .userInitiated).async {
        let res = IosRuntimeController.shared.startLocalShell(tabId: tabId, cwd: cwd, cols: cols, rows: rows)
        DispatchQueue.main.async { result(res) }
      }
    case "term.write":
      let tabId = (args["tabId"] as? String) ?? "local-1"
      let data = (args["data"] as? String) ?? ""
      DispatchQueue.global(qos: .userInitiated).async {
        let ok = IosRuntimeController.shared.writeLocalShell(tabId: tabId, data: data)
        DispatchQueue.main.async { result(ok) }
      }
    case "term.resize":
      let tabId = (args["tabId"] as? String) ?? "local-1"
      let cols = (args["cols"] as? NSNumber)?.intValue ?? 80
      let rows = (args["rows"] as? NSNumber)?.intValue ?? 24
      DispatchQueue.global(qos: .userInitiated).async {
        let ok = IosRuntimeController.shared.resizeLocalShell(tabId: tabId, cols: cols, rows: rows)
        DispatchQueue.main.async { result(ok) }
      }
    case "term.signal":
      let tabId = (args["tabId"] as? String) ?? "local-1"
      let sig = (args["signal"] as? String) ?? "SIGINT"
      DispatchQueue.global(qos: .userInitiated).async {
        let ok = IosRuntimeController.shared.signalLocalShell(tabId: tabId, signal: sig)
        DispatchQueue.main.async { result(ok) }
      }
    case "term.close":
      let tabId = (args["tabId"] as? String) ?? "local-1"
      DispatchQueue.global(qos: .userInitiated).async {
        IosRuntimeController.shared.closeLocalShell(tabId: tabId)
        DispatchQueue.main.async { result(true) }
      }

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

  // MARK: - Native UIKit UIMenu & UIAlertController

  private func showNativeContextMenu(args: [String: Any], result: @escaping FlutterResult) {
    if let prevResolve = pendingContextMenuResolve {
      pendingContextMenuResolve = nil
      activeMenuToken = nil
      prevResolve(nil)
    }
    activeMenuAnchor?.onMenuDismissed = nil
    activeMenuAnchor?.removeFromSuperview()
    activeMenuAnchor = nil

    guard let topVC = gbTopViewController(), let hostView = topVC.view else {
      result(nil)
      return
    }

    var didResolve = false
    var selectedId: String?
    let menuToken = UUID()
    activeMenuToken = menuToken
    let resolveOnce: (String?) -> Void = { [weak self] value in
      guard !didResolve else { return }
      didResolve = true
      if self?.activeMenuToken == menuToken {
        self?.pendingContextMenuResolve = nil
        self?.activeMenuToken = nil
      }
      result(value)
    }
    pendingContextMenuResolve = resolveOnce

    let rawTitle = (args["headerTitle"] as? String) ?? ""
    let rawSubtitle = (args["headerSubtitle"] as? String) ?? ""
    let menuTitle = (!rawTitle.isEmpty && !rawSubtitle.isEmpty) ? "\(rawTitle) · \(rawSubtitle)" : rawTitle

    var rootChildren: [UIMenuElement] = []

    if let quickActions = args["quickActions"] as? [[String: Any]], !quickActions.isEmpty {
      var qaElements: [UIMenuElement] = []
      for qa in quickActions {
        guard let id = qa["id"] as? String, let label = qa["label"] as? String else { continue }
        let sym = qa["sfSymbol"] as? String
        let img = (sym != nil && !sym!.isEmpty) ? UIImage(systemName: sym!) : nil
        let attrs: UIMenuElement.Attributes = ((qa["isDestructive"] as? Bool) == true) ? [.destructive] : []
        let act = UIAction(title: label, image: img, attributes: attrs) { _ in
          selectedId = id
        }
        qaElements.append(act)
      }
      if !qaElements.isEmpty {
        let inlineMenu: UIMenu
        if #available(iOS 16.0, *) {
          inlineMenu = UIMenu(title: "", options: [.displayInline], preferredElementSize: qaElements.count <= 4 ? .medium : .large, children: qaElements)
        } else {
          inlineMenu = UIMenu(title: "", options: [.displayInline], children: qaElements)
        }
        rootChildren.append(inlineMenu)
      }
    }

    if let items = args["items"] as? [[String: Any]], !items.isEmpty {
      var currentGroup: [UIMenuElement] = []
      func flushGroup() {
        guard !currentGroup.isEmpty else { return }
        rootChildren.append(UIMenu(title: "", options: [.displayInline], children: currentGroup))
        currentGroup = []
      }
      for entry in items {
        guard let id = entry["id"] as? String, let label = entry["label"] as? String else { continue }
        if (entry["showDividerBefore"] as? Bool) == true {
          flushGroup()
        }
        let sym = entry["sfSymbol"] as? String
        let img = (sym != nil && !sym!.isEmpty) ? UIImage(systemName: sym!) : nil
        var attrs: UIMenuElement.Attributes = []
        if (entry["isDestructive"] as? Bool) == true { attrs.insert(.destructive) }
        if ((entry["enabled"] as? Bool) ?? true) == false { attrs.insert(.disabled) }
        let state: UIMenuElement.State = ((entry["isSelected"] as? Bool) == true) ? .on : .off
        let act = UIAction(title: label, image: img, attributes: attrs, state: state) { _ in
          selectedId = id
        }
        if let sub = entry["subtitle"] as? String, !sub.isEmpty {
          if #available(iOS 16.0, *) {
            act.subtitle = sub
          } else {
            act.discoverabilityTitle = sub
          }
        }
        currentGroup.append(act)
      }
      flushGroup()
    }

    let anchorX = CGFloat((args["targetX"] as? NSNumber)?.doubleValue ?? (args["anchorX"] as? NSNumber)?.doubleValue ?? Double(hostView.bounds.midX))
    let anchorY = CGFloat((args["targetY"] as? NSNumber)?.doubleValue ?? (args["anchorY"] as? NSNumber)?.doubleValue ?? Double(hostView.bounds.midY))
    let anchorW = max(2.0, CGFloat((args["targetW"] as? NSNumber)?.doubleValue ?? 24.0))
    let anchorH = max(2.0, CGFloat((args["targetH"] as? NSNumber)?.doubleValue ?? 24.0))
    let targetRect = CGRect(
      x: max(2, min(anchorX, hostView.bounds.width - 4)),
      y: max(2, min(anchorY, hostView.bounds.height - 4)),
      width: min(anchorW, hostView.bounds.width),
      height: min(anchorH, hostView.bounds.height)
    )

    if #available(iOS 17.4, *), !rootChildren.isEmpty {
      let menu = UIMenu(title: menuTitle, children: rootChildren)
      let btn = IosAnchorMenuButton(type: .system)
      btn.frame = targetRect
      btn.backgroundColor = .clear
      btn.tintColor = .clear
      btn.menu = menu
      btn.showsMenuAsPrimaryAction = true
      btn.onMenuDismissed = { [weak self, weak btn] in
        if let btn = btn {
          btn.removeFromSuperview()
          if self?.activeMenuAnchor === btn {
            self?.activeMenuAnchor = nil
          }
        }
        resolveOnce(selectedId)
      }
      hostView.addSubview(btn)
      activeMenuAnchor = btn
      DispatchQueue.main.async {
        btn.performPrimaryAction()
      }
      return
    }

    // Fallback for iOS 15.0 - 17.3: Native UIAlertController(.actionSheet) with iPad popover anchor
    let sheet = UIAlertController(
      title: rawTitle.isEmpty ? nil : rawTitle,
      message: rawSubtitle.isEmpty ? nil : rawSubtitle,
      preferredStyle: .actionSheet
    )
    if let quickActions = args["quickActions"] as? [[String: Any]] {
      for qa in quickActions {
        guard let id = qa["id"] as? String, let label = qa["label"] as? String else { continue }
        let style: UIAlertAction.Style = ((qa["isDestructive"] as? Bool) == true) ? .destructive : .default
        sheet.addAction(UIAlertAction(title: label, style: style) { _ in resolveOnce(id) })
      }
    }
    if let items = args["items"] as? [[String: Any]] {
      for entry in items {
        guard let id = entry["id"] as? String, let label = entry["label"] as? String else { continue }
        let style: UIAlertAction.Style = ((entry["isDestructive"] as? Bool) == true) ? .destructive : .default
        let action = UIAlertAction(title: label, style: style) { _ in resolveOnce(id) }
        action.isEnabled = (entry["enabled"] as? Bool) ?? true
        sheet.addAction(action)
      }
    }
    sheet.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in resolveOnce(nil) })
    if let pop = sheet.popoverPresentationController {
      pop.sourceView = hostView
      pop.sourceRect = targetRect
    }
    topVC.present(sheet, animated: true)
  }

  private func showNativeConfirmDialog(args: [String: Any], result: @escaping FlutterResult) {
    guard let topVC = gbTopViewController() else {
      result(false)
      return
    }
    let title = (args["title"] as? String) ?? ""
    let message = (args["message"] as? String) ?? ""
    let cancelLabel = (args["cancelLabel"] as? String) ?? "取消"
    let confirmLabel = (args["confirmLabel"] as? String) ?? "确定"
    let isDestructive = (args["isDestructive"] as? Bool) ?? false

    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    let cancelAction = UIAlertAction(title: cancelLabel, style: .cancel) { _ in
      result(false)
    }
    let confirmAction = UIAlertAction(
      title: confirmLabel,
      style: isDestructive ? .destructive : .default
    ) { _ in
      result(true)
    }
    alert.addAction(cancelAction)
    alert.addAction(confirmAction)
    if !isDestructive {
      alert.preferredAction = confirmAction
    }
    topVC.present(alert, animated: true)
  }

  // MARK: - Keychain Vault

  private let vaultService = "dev.grassbag.grassbag.vault"
  private let vaultLock = NSLock()

  private func vaultPut(key: String, value: String) -> Bool {
    guard let data = value.data(using: .utf8) else { return false }
    vaultLock.lock()
    defer { vaultLock.unlock() }
    return vaultPutLocked(key: key, data: data)
  }

  private func vaultPutLocked(key: String, data: Data) -> Bool {
    let status = gbKeychainUpsertGenericPassword(
      service: vaultService,
      account: key,
      data: data
    )
    return status == errSecSuccess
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
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data else {
      return nil
    }
    return String(data: data, encoding: .utf8)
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
    ]
    SecItemDelete(query as CFDictionary)
    return true
  }

  // MARK: - JSON Store

  private static func sanitizeStoreKey(_ raw: String) -> String {
    return gbSanitizeStoreKey(raw)
  }

  private func jsonStoreURL(name: String) -> URL? {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    let dir = base.appendingPathComponent("json_store", isDirectory: true).standardizedFileURL
    do {
      try gbEnsureProtectedDirectory(dir)
    } catch {
      return nil
    }
    let safe = Self.sanitizeStoreKey(name)
    let candidate = dir.appendingPathComponent("\(safe).json").standardizedFileURL
    if gbIsPathStrictlyInsideDirectory(candidateURL: candidate, rootDirectoryURL: dir) {
      return candidate
    }
    return dir.appendingPathComponent("default.json")
  }

  private func readJsonStore(name: String) -> String? {
    guard let url = jsonStoreURL(name: name) else { return nil }
    guard let data = try? gbReadProtectedFile(at: url) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private func writeJsonStore(name: String, data: String) -> Bool {
    guard let url = jsonStoreURL(name: name),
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

  private func deleteJsonStore(name: String) {
    guard let url = jsonStoreURL(name: name) else { return }
    var st = stat()
    if Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
      _ = Darwin.unlink(url.path)
    }
  }

  // MARK: - Pickers, Camera, Share (iPad Popover Safe!), Save Image, Clipboard, QR & PDFKit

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

  private func pickFileIos(mime: String, result: @escaping FlutterResult) {
    guard let topVC = gbTopViewController() else {
      result(nil)
      return
    }
    pendingPickerResult?(nil)
    pendingPickerResult = result

    if mime.hasPrefix("image/") {
      var cfg = PHPickerConfiguration()
      cfg.selectionLimit = 1
      cfg.filter = .images
      let picker = PHPickerViewController(configuration: cfg)
      picker.delegate = self
      topVC.present(picker, animated: true)
      return
    }

    let docPicker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
    docPicker.allowsMultipleSelection = false
    docPicker.delegate = self
    topVC.present(docPicker, animated: true)
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let cb = pendingPickerResult else { return }
    pendingPickerResult = nil
    guard let first = results.first else {
      cb(nil)
      return
    }
    let provider = first.itemProvider
    let suggested = provider.suggestedName ?? "photo-\(Int(Date().timeIntervalSince1970))"
    if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
      provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] url, err in
        guard let self = self else {
          DispatchQueue.main.async { cb(nil) }
          return
        }
        var shouldFallbackToUIImage = true
        autoreleasepool {
          guard let url = url else { return }
          switch Self.readBoundedFileData(at: url, maxBytes: gbMaxAttachmentBytes) {
          case .ok(let data):
            shouldFallbackToUIImage = false
            let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
            let name = suggested.hasSuffix(".\(ext)") ? suggested : "\(suggested).\(ext)"
            let mime = self.mimeForURL(url)
            DispatchQueue.main.async {
              cb([
                "name": name,
                "mimeType": mime.hasPrefix("image/") ? mime : "image/jpeg",
                "size": data.count,
                "bytes": FlutterStandardTypedData(bytes: data),
              ])
            }
          case .tooLarge:
            shouldFallbackToUIImage = false
            DispatchQueue.main.async {
              cb(["error": "所选图片超过 32 MB 限制，请压缩后再试"])
            }
          case .notRegularFile, .unreadable:
            shouldFallbackToUIImage = true
          }
        }
        guard shouldFallbackToUIImage else { return }
        provider.loadObject(ofClass: UIImage.self) { obj, _ in
          autoreleasepool {
            guard let img = obj as? UIImage else {
              DispatchQueue.main.async {
                cb(["error": err?.localizedDescription ?? "无法读取所选相册图片"])
              }
              return
            }
            let encoded: Data?
            if let jpg = img.jpegData(compressionQuality: 0.90), jpg.count <= gbMaxAttachmentBytes {
              encoded = jpg
            } else if let fallback = img.jpegData(compressionQuality: 0.72), fallback.count <= gbMaxAttachmentBytes {
              encoded = fallback
            } else {
              encoded = nil
            }
            guard let jpg = encoded else {
              DispatchQueue.main.async {
                cb(["error": "所选图片超过 32 MB 限制，请压缩后再试"])
              }
              return
            }
            DispatchQueue.main.async {
              cb([
                "name": "\(suggested).jpg",
                "mimeType": "image/jpeg",
                "size": jpg.count,
                "bytes": FlutterStandardTypedData(bytes: jpg),
              ])
            }
          }
        }
      }
    } else {
      cb(nil)
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let cb = pendingPickerResult
    pendingPickerResult = nil
    cb?(nil)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let cb = pendingPickerResult
    pendingPickerResult = nil
    guard let url = urls.first else {
      cb?(nil)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      autoreleasepool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        switch Self.readBoundedFileData(at: url, maxBytes: gbMaxAttachmentBytes) {
        case .ok(let data):
          let mime = self?.mimeForURL(url) ?? "application/octet-stream"
          let name = url.lastPathComponent
          DispatchQueue.main.async {
            cb?([
              "name": name,
              "mimeType": mime,
              "size": data.count,
              "bytes": FlutterStandardTypedData(bytes: data),
            ])
          }
        case .tooLarge:
          DispatchQueue.main.async {
            cb?(["error": "所选文件超过 32 MB 限制，请压缩后再试"])
          }
        case .notRegularFile:
          DispatchQueue.main.async {
            cb?(["error": "所选目标不是有效的普通文件"])
          }
        case .unreadable(let error):
          DispatchQueue.main.async {
            cb?(["error": "读取文件失败：\(error?.localizedDescription ?? "无法读取")"])
          }
        }
      }
    }
  }

  private func takePhotoIos(result: @escaping FlutterResult) {
    guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
      result(["error": "当前设备没有可用摄像头"])
      return
    }
    guard let topVC = gbTopViewController() else {
      result(nil)
      return
    }
    pendingPickerResult?(nil)
    pendingPickerResult = result
    let cam = UIImagePickerController()
    cam.sourceType = .camera
    cam.delegate = self
    topVC.present(cam, animated: true)
  }

  func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
    picker.dismiss(animated: true)
    let cb = pendingPickerResult
    pendingPickerResult = nil
    cb?(nil)
  }

  func imagePickerController(
    _ picker: UIImagePickerController,
    didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
  ) {
    picker.dismiss(animated: true)
    let cb = pendingPickerResult
    pendingPickerResult = nil
    guard let img = (info[.editedImage] ?? info[.originalImage]) as? UIImage else {
      cb?(["error": "无法编码拍摄照片"])
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let encoded: Data? = autoreleasepool {
        if let jpg = img.jpegData(compressionQuality: 0.88), jpg.count <= gbMaxAttachmentBytes {
          return jpg
        }
        if let fallback = img.jpegData(compressionQuality: 0.72), fallback.count <= gbMaxAttachmentBytes {
          return fallback
        }
        return nil
      }
      DispatchQueue.main.async {
        guard let jpg = encoded else {
          cb?(["error": "无法编码拍摄照片或图片体积超过限制"])
          return
        }
        cb?([
          "name": "photo-\(Int(Date().timeIntervalSince1970)).jpg",
          "mimeType": "image/jpeg",
          "size": jpg.count,
          "bytes": FlutterStandardTypedData(bytes: jpg),
        ])
      }
    }
  }

  private func presentShareSheet(
    items: [Any],
    args: [String: Any],
    cleanupURL: URL? = nil,
    result: @escaping FlutterResult
  ) {
    func removeTempIfNeeded() {
      guard let cleanupURL = cleanupURL else { return }
      DispatchQueue.global(qos: .utility).async {
        try? FileManager.default.removeItem(at: cleanupURL)
      }
    }
    guard let topVC = gbTopViewController(), let hostView = topVC.view else {
      removeTempIfNeeded()
      result(false)
      return
    }
    let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
    if let cleanupURL = cleanupURL {
      var didCleanup = false
      activityVC.completionWithItemsHandler = { _, _, _, _ in
        guard !didCleanup else { return }
        didCleanup = true
        DispatchQueue.global(qos: .utility).async {
          try? FileManager.default.removeItem(at: cleanupURL)
        }
      }
    }
    if let pop = activityVC.popoverPresentationController {
      pop.sourceView = hostView
      if let ox = (args["originX"] as? NSNumber)?.doubleValue,
         let oy = (args["originY"] as? NSNumber)?.doubleValue {
        let ow = max(2.0, (args["originW"] as? NSNumber)?.doubleValue ?? 32.0)
        let oh = max(2.0, (args["originH"] as? NSNumber)?.doubleValue ?? 32.0)
        pop.sourceRect = CGRect(x: ox, y: oy, width: ow, height: oh)
      } else {
        pop.sourceRect = CGRect(x: hostView.bounds.midX - 1, y: hostView.bounds.midY - 1, width: 2, height: 2)
        pop.permittedArrowDirections = []
      }
    }
    topVC.present(activityVC, animated: true) {
      result(true)
    }
  }

  internal func clearTempFiles(
    ephemeralDirectory: URL = gbDefaultIosEphemeralBaseDirectory(),
    audioTempDirectory: URL = gbDefaultIosAudioTempDirectory()
  ) {
    let ephemeralPath = gbStripTrailingSlashes(ephemeralDirectory.path)
    var st = stat()
    if Darwin.lstat(ephemeralPath, &st) == 0 {
      if (st.st_mode & S_IFMT) == S_IFLNK {
        _ = Darwin.unlink(ephemeralPath)
      } else {
        try? FileManager.default.removeItem(at: ephemeralDirectory)
      }
    }

    audioStateLock.lock()
    let activeAudioURL = activeRemoteAudioTempURL
    audioStateLock.unlock()

    _ = gbCleanupIosAudioTempDirectory(
      audioTempDirectory: audioTempDirectory,
      activeAudioFileURL: activeAudioURL
    )
  }

  private func shareFileIos(args: [String: Any], result: @escaping FlutterResult) {
    let rawFilename = args["filename"] as? String
    let payloadData: Data
    if let typed = args["bytes"] as? FlutterStandardTypedData {
      payloadData = typed.data
    } else if let text = args["text"] as? String, let d = text.data(using: .utf8) {
      payloadData = d
    } else {
      result(false)
      return
    }
    guard payloadData.count <= gbMaxShareFileBytes else {
      result(false)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let baseDir = gbDefaultIosEphemeralBaseDirectory()
      let shareDirName = UUID().uuidString
      let shareDir = baseDir.appendingPathComponent(shareDirName, isDirectory: true)
      do {
        let written = try gbWriteProtectedShareFile(
          data: payloadData,
          rawFilename: rawFilename,
          baseDirectory: baseDir,
          shareDirectoryName: shareDirName
        )
        DispatchQueue.main.async {
          guard let self = self else {
            DispatchQueue.global(qos: .utility).async {
              try? FileManager.default.removeItem(at: written.shareDir)
            }
            result(false)
            return
          }
          self.presentShareSheet(items: [written.fileURL], args: args, cleanupURL: written.shareDir, result: result)
        }
      } catch {
        var st = stat()
        if Darwin.lstat(gbStripTrailingSlashes(shareDir.path), &st) == 0,
           (st.st_mode & S_IFMT) == S_IFDIR {
          try? FileManager.default.removeItem(at: shareDir)
        }
        DispatchQueue.main.async { result(false) }
      }
    }
  }

  private func saveImageToPhotos(args: [String: Any], result: @escaping FlutterResult) {
    guard let typed = args["bytes"] as? FlutterStandardTypedData,
          let image = UIImage(data: typed.data) else {
      result(["ok": false, "error": "无法解析图片数据"])
      return
    }
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      guard status == .authorized || status == .limited else {
        DispatchQueue.main.async {
          result(["ok": false, "error": "未授予保存到系统相册权限"])
        }
        return
      }
      PHPhotoLibrary.shared().performChanges({
        PHAssetChangeRequest.creationRequestForAsset(from: image)
      }) { ok, err in
        DispatchQueue.main.async {
          if ok {
            result(["ok": true, "location": "Photos"])
          } else {
            result(["ok": false, "error": err?.localizedDescription ?? "保存失败"])
          }
        }
      }
    }
  }

  private func readClipboardBinaryIos(result: @escaping FlutterResult) {
    let pb = UIPasteboard.general
    guard pb.hasImages, let img = pb.image else {
      result(nil)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let encoded: (data: Data, ext: String, mime: String)? = autoreleasepool {
        if let png = img.pngData(), png.count <= gbMaxAttachmentBytes {
          return (png, "png", "image/png")
        }
        if let jpg = img.jpegData(compressionQuality: 0.88), jpg.count <= gbMaxAttachmentBytes {
          return (jpg, "jpg", "image/jpeg")
        }
        return nil
      }
      DispatchQueue.main.async {
        guard let item = encoded else {
          result(nil)
          return
        }
        result([
          "name": "clipboard-\(Int(Date().timeIntervalSince1970)).\(item.ext)",
          "mimeType": item.mime,
          "size": item.data.count,
          "bytes": FlutterStandardTypedData(bytes: item.data),
        ])
      }
    }
  }

  private func decodeQrFromBytes(_ data: Data, result: @escaping FlutterResult) {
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

  private func evictAllPdfDocs() {
    pdfQueue.async { [weak self] in
      self?.pdfDocs.removeAll()
      self?.pdfDocOrder.removeAll()
    }
  }

  private func closePdf(docId: String?, result: @escaping FlutterResult) {
    guard let docId = docId, !docId.isEmpty else {
      result(true)
      return
    }
    pdfQueue.async { [weak self] in
      self?.pdfDocs.removeValue(forKey: docId)
      self?.pdfDocOrder.removeAll { $0 == docId }
      DispatchQueue.main.async { result(true) }
    }
  }

  private func openPdf(_ data: Data, result: @escaping FlutterResult) {
    pdfQueue.async { [weak self] in
      let response: [String: Any] = autoreleasepool {
        guard let self = self else {
          return ["ok": false, "error": "桥接实例已释放"]
        }
        guard !data.isEmpty, let doc = PDFDocument(data: data), doc.pageCount > 0 else {
          return ["ok": false, "error": "无法解析 PDF 文档"]
        }
        let docId = UUID().uuidString
        self.pdfDocs[docId] = doc
        self.pdfDocOrder.removeAll { $0 == docId }
        self.pdfDocOrder.append(docId)
        while self.pdfDocOrder.count > gbPdfMaxDocs {
          let evicted = self.pdfDocOrder.removeFirst()
          self.pdfDocs.removeValue(forKey: evicted)
        }
        var pages: [[String: Int]] = []
        pages.reserveCapacity(doc.pageCount)
        for i in 0..<doc.pageCount {
          let rawBounds = doc.page(at: i)?.bounds(for: .mediaBox) ?? gbIosPdfFallbackPageBox
          let box = gbSanitizeIosPdfPageBox(rawBounds)
          pages.append([
            "width": max(1, Int(box.width.rounded())),
            "height": max(1, Int(box.height.rounded())),
          ])
        }
        return [
          "ok": true,
          "docId": docId,
          "pageCount": doc.pageCount,
          "pages": pages,
        ]
      }
      DispatchQueue.main.async { result(response) }
    }
  }

  private func renderPdfPage(args: [String: Any], result: @escaping FlutterResult) {
    guard let docId = args["docId"] as? String,
          let pageIdx = (args["pageIndex"] as? NSNumber)?.intValue else {
      result(nil)
      return
    }
    let requestedW = (args["widthPx"] as? NSNumber)?.intValue ?? 1200
    pdfQueue.async { [weak self] in
      let typed: FlutterStandardTypedData? = autoreleasepool {
        guard let self = self,
              let doc = self.pdfDocs[docId],
              pageIdx >= 0, pageIdx < doc.pageCount,
              let page = doc.page(at: pageIdx) else {
          return nil
        }
        // Touch LRU order
        self.pdfDocOrder.removeAll { $0 == docId }
        self.pdfDocOrder.append(docId)

        let box = gbSanitizeIosPdfPageBox(page.bounds(for: .mediaBox))
        let (targetW, targetH) = gbComputePdfRenderSize(
          boxWidth: box.width,
          boxHeight: box.height,
          requestedWidth: requestedW
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetW, height: targetH), format: format)
        let img = renderer.image { ctx in
          let cg = ctx.cgContext
          cg.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
          cg.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
          cg.translateBy(x: 0, y: CGFloat(targetH))
          cg.scaleBy(x: 1.0, y: -1.0)
          let scaleX = CGFloat(targetW) / max(1.0, box.width)
          let scaleY = CGFloat(targetH) / max(1.0, box.height)
          let scale = min(scaleX, scaleY)
          cg.scaleBy(x: scale, y: scale)
          cg.translateBy(x: -box.minX, y: -box.minY)
          page.draw(with: .mediaBox, to: cg)
        }
        guard let png = img.pngData() else { return nil }
        return FlutterStandardTypedData(bytes: png)
      }
      DispatchQueue.main.async { result(typed) }
    }
  }

  // MARK: - LAN Discovery, Bonjour (_grassbag._tcp) & Local IPs

  private func discoverBonjourServicesAsync(
    timeoutSec: TimeInterval = 0.70,
    cancelToken: LanScanCancelToken,
    completion: @escaping ([(host: String, port: Int, name: String)]) -> Void
  ) {
    final class Collector: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
      var resolving: [NetService] = []
      var results: [(host: String, port: Int, name: String)] = []

      func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolving.append(service)
        service.delegate = self
        service.resolve(withTimeout: 0.55)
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
                  if !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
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
        if !results.contains(where: { $0.host == targetHost && $0.port == port }) {
          results.append((host: targetHost, port: port, name: sender.name))
        }
      }
    }

    DispatchQueue.main.async {
      if cancelToken.isCancelled {
        completion([])
        return
      }
      let collector = Collector()
      let browser = NetServiceBrowser()
      browser.delegate = collector
      var finished = false
      var timeoutWork: DispatchWorkItem?

      let finishOnce: () -> Void = {
        guard !finished else { return }
        finished = true
        timeoutWork?.cancel()
        timeoutWork = nil
        browser.stop()
        browser.delegate = nil
        for s in collector.resolving {
          s.stop()
          s.delegate = nil
        }
        collector.resolving.removeAll()
        completion(collector.results)
      }

      cancelToken.addCancelHandler {
        DispatchQueue.main.async { finishOnce() }
      }

      let work = DispatchWorkItem { finishOnce() }
      timeoutWork = work
      browser.searchForServices(ofType: "_grassbag._tcp.", inDomain: "local.")
      DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec, execute: work)
    }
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

  private func sanitizeDshVer(_ raw: String?) -> String {
    guard let v = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return "" }
    let low = v.lowercased()
    if low == "desktop" || low == "unknown" || low == "web" || low == "gbridge" || low == "lan-bridge" {
      return ""
    }
    return v.rangeOfCharacter(from: .decimalDigits) != nil ? v : ""
  }

  private func tcpPrecheckAsync(
    host: String,
    port: Int,
    queue: DispatchQueue,
    timeoutSec: TimeInterval = 0.35,
    cancelToken: LanScanCancelToken,
    completion: @escaping (Bool) -> Void
  ) {
    guard !cancelToken.isCancelled,
          let rawPort = UInt16(exactly: port),
          let nwPort = NWEndpoint.Port(rawValue: rawPort) else {
      queue.async { completion(false) }
      return
    }
    let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
    var completed = false
    var timeoutWork: DispatchWorkItem?

    let finish: (Bool) -> Void = { reachable in
      guard !completed else { return }
      completed = true
      timeoutWork?.cancel()
      timeoutWork = nil
      conn.stateUpdateHandler = nil
      conn.cancel()
      completion(reachable)
    }

    let work = DispatchWorkItem { finish(false) }
    timeoutWork = work

    conn.stateUpdateHandler = { state in
      switch state {
      case .ready:
        finish(true)
      case .failed, .cancelled:
        finish(false)
      default:
        break
      }
    }

    cancelToken.addCancelHandler {
      queue.async { finish(false) }
    }

    conn.start(queue: queue)
    queue.asyncAfter(deadline: .now() + timeoutSec, execute: work)
  }

  private func probeEndpointAsync(
    host: String,
    port: Int,
    session: URLSession,
    queue: DispatchQueue,
    cancelToken: LanScanCancelToken,
    completion: @escaping ([String: Any]?) -> Void
  ) {
    func probeHealth() {
      guard !cancelToken.isCancelled,
            let healthURL = URL(string: "http://\(host):\(port)/api/health") else {
        queue.async { completion(nil) }
        return
      }
      var hReq = URLRequest(url: healthURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.50)
      hReq.httpMethod = "GET"
      let start2 = DispatchTime.now()
      let task = session.dataTask(with: hReq) { _, resp, _ in
        var hit: [String: Any]?
        if !cancelToken.isCancelled,
           let http = resp as? HTTPURLResponse,
           http.statusCode == 200 || http.statusCode == 401 || http.statusCode == 403 {
          let ms = Int((DispatchTime.now().uptimeNanoseconds - start2.uptimeNanoseconds) / 1_000_000)
          hit = [
            "name": "dsh web (\(host):\(port))",
            "address": "http://\(host):\(port)",
            "latencyMs": max(1, ms),
            "isDsh": true,
            "hasGbridge": false,
            "requiresAuth": http.statusCode == 401 || http.statusCode == 403,
            "surface": "vanilla",
          ]
        }
        queue.async { completion(hit) }
      }
      cancelToken.addCancelHandler { task.cancel() }
      task.resume()
    }

    func probeCapabilities() {
      guard !cancelToken.isCancelled,
            let gbridgeURL = URL(string: "http://\(host):\(port)/gbridge/v1/capabilities") else {
        queue.async { completion(nil) }
        return
      }
      var req = URLRequest(url: gbridgeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.55)
      req.httpMethod = "GET"
      let start = DispatchTime.now()
      let task = session.dataTask(with: req) { [weak self] data, resp, _ in
        guard let self = self, !cancelToken.isCancelled else {
          queue.async { completion(nil) }
          return
        }
        if let http = resp as? HTTPURLResponse,
           http.statusCode == 200 || http.statusCode == 401 || http.statusCode == 403 {
          let ms = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
          var dshVer = ""
          if let data = data,
             let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            dshVer = self.sanitizeDshVer(json["dshVersion"] as? String)
          }
          let found: [String: Any] = [
            "name": "DSH (\(host):\(port))",
            "address": "http://\(host):\(port)",
            "latencyMs": max(1, ms),
            "isDsh": true,
            "hasGbridge": true,
            "requiresAuth": http.statusCode == 401 || http.statusCode == 403,
            "surface": port == 3081 ? "lan-bridge" : "gbridge",
            "dshVersion": dshVer,
          ]
          queue.async { completion(found) }
          return
        }
        probeHealth()
      }
      cancelToken.addCancelHandler { task.cancel() }
      task.resume()
    }

    guard !cancelToken.isCancelled else {
      queue.async { completion(nil) }
      return
    }
    guard let probeURL = URL(string: "http://\(host):\(port)/plugins/events?probe=1") else {
      probeCapabilities()
      return
    }
    var pReq = URLRequest(url: probeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.45)
    pReq.httpMethod = "GET"
    let start0 = DispatchTime.now()
    let task = session.dataTask(with: pReq) { [weak self] data, resp, _ in
      guard let self = self, !cancelToken.isCancelled else {
        queue.async { completion(nil) }
        return
      }
      if let http = resp as? HTTPURLResponse,
         http.statusCode == 200,
         let meta = self.parseSseProbeJson(data) {
        let latencyMs = max(1, Int((DispatchTime.now().uptimeNanoseconds - start0.uptimeNanoseconds) / 1_000_000))
        let hasGbridge = (meta["hasGbridge"] as? Bool) ?? false
        let surfaceRaw = (meta["surface"] as? String) ?? (hasGbridge ? "lan-bridge" : "vanilla")
        let hostNameRaw = (meta["hostName"] as? String) ?? ""
        let cleanHost = hostNameRaw.replacingOccurrences(of: ".local", with: "")
        var dshVer = ""
        if let graph = meta["graph"] as? [String: Any],
           let release = graph["release"] as? [String: Any],
           let ver = release["version"] as? String {
          dshVer = self.sanitizeDshVer(ver)
        }
        let hit: [String: Any] = [
          "name": cleanHost.isEmpty ? "DSH (\(host):\(port))" : "\(cleanHost) (:\(port))",
          "address": "http://\(host):\(port)",
          "latencyMs": latencyMs,
          "isDsh": true,
          "hasGbridge": hasGbridge,
          "requiresAuth": (meta["requiresAuth"] as? Bool) ?? true,
          "surface": surfaceRaw == "desktop" ? "lan-bridge" : surfaceRaw,
          "dshVersion": dshVer,
        ]
        queue.async { completion(hit) }
        return
      }
      probeCapabilities()
    }
    cancelToken.addCancelHandler { task.cancel() }
    task.resume()
  }

  private final class LanProbeNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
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

  private func scanLanHosts(port: Int, result: @escaping FlutterResult) {
    let token = LanScanCancelToken()
    lanScanLock.lock()
    let previous = activeLanScanToken
    activeLanScanToken = token
    lanScanLock.unlock()
    previous?.cancel()

    let scanQueue = DispatchQueue(label: "dev.grassbag.ios.lanscan", qos: .userInitiated)
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 0.55
    cfg.timeoutIntervalForResource = 0.65
    cfg.httpMaximumConnectionsPerHost = 4
    cfg.connectionProxyDictionary = [:]
    let noRedirectDelegate = LanProbeNoRedirectDelegate()
    let session = URLSession(configuration: cfg, delegate: noRedirectDelegate, delegateQueue: nil)
    token.addCancelHandler { session.invalidateAndCancel() }

    let overallBudget = DispatchWorkItem { [weak token] in
      token?.cancel()
    }
    scanQueue.asyncAfter(deadline: .now() + 12.0, execute: overallBudget)

    discoverBonjourServicesAsync(timeoutSec: 0.70, cancelToken: token) { [weak self] bonjourHits in
      scanQueue.async {
        guard let self = self else {
          overallBudget.cancel()
          session.invalidateAndCancel()
          DispatchQueue.main.async { result([]) }
          return
        }
        let validPorts = Array(Set([port, 3081, 3080].filter { $0 > 0 && $0 <= 65535 })).sorted()
        var targets: [(String, Int)] = []
        var seenTargets = Set<String>()
        for b in bonjourHits where b.port > 0 && b.port <= 65535 {
          let key = "\(b.host):\(b.port)"
          if seenTargets.insert(key).inserted {
            targets.append((b.host, b.port))
          }
        }
        let localIps = self.getLocalIPv4Addresses()
        let localIpSet = Set(localIps)
        for ip in localIps.prefix(2) {
          let parts = ip.split(separator: ".")
          guard parts.count == 4, parts[0] == "192" || parts[0] == "10" || parts[0] == "172" else { continue }
          let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
          for hostOctet in 1...254 {
            let candidate = "\(prefix).\(hostOctet)"
            if localIpSet.contains(candidate) { continue }
            for p in validPorts {
              let key = "\(candidate):\(p)"
              if seenTargets.insert(key).inserted {
                targets.append((candidate, p))
              }
            }
          }
        }

        let maxConcurrent = 16
        var nextIndex = 0
        var inFlight = 0
        var finished = false
        var discovered: [[String: Any]] = []
        var seenAddresses = Set<String>()

        func finishScanIfDone() {
          guard !finished, inFlight == 0, (nextIndex >= targets.count || token.isCancelled) else { return }
          finished = true
          overallBudget.cancel()
          self.lanScanLock.lock()
          if self.activeLanScanToken === token {
            self.activeLanScanToken = nil
          }
          self.lanScanLock.unlock()
          if token.isCancelled {
            session.invalidateAndCancel()
          } else {
            session.finishTasksAndInvalidate()
          }
          discovered.sort { (($0["latencyMs"] as? Int) ?? 999) < (($1["latencyMs"] as? Int) ?? 999) }
          DispatchQueue.main.async { result(discovered) }
        }

        func pump() {
          while inFlight < maxConcurrent && nextIndex < targets.count && !token.isCancelled {
            let (h, p) = targets[nextIndex]
            nextIndex += 1
            inFlight += 1
            self.tcpPrecheckAsync(host: h, port: p, queue: scanQueue, timeoutSec: 0.35, cancelToken: token) { [weak self] open in
              guard let self = self, open, !token.isCancelled else {
                inFlight -= 1
                pump()
                finishScanIfDone()
                return
              }
              self.probeEndpointAsync(host: h, port: p, session: session, queue: scanQueue, cancelToken: token) { hit in
                if let hit = hit, let addr = hit["address"] as? String, seenAddresses.insert(addr).inserted {
                  discovered.append(hit)
                }
                inFlight -= 1
                pump()
                finishScanIfDone()
              }
            }
          }
          finishScanIfDone()
        }

        pump()
      }
    }
  }

  // MARK: - WKWebView Cookies

  private func getWebViewCookies(for url: URL, result: @escaping FlutterResult) {
    let reqHost = url.host ?? ""
    let reqPath = url.path.isEmpty ? "/" : url.path
    let reqScheme = url.scheme ?? ""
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
          result(matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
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

  // MARK: - Speech, WAV Recording & TTS

  private func startSpeechListening(localeId: String?, result: @escaping FlutterResult) {
    stopSpeechListening(cancel: true)
    let requestGen = speechGeneration
    SFSpeechRecognizer.requestAuthorization { [weak self] auth in
      guard auth == .authorized else {
        DispatchQueue.main.async {
          result(["ok": false, "error": "未授予系统语音识别权限"])
        }
        return
      }
      AVAudioSession.sharedInstance().requestRecordPermission { [weak self] micGranted in
        guard micGranted else {
          DispatchQueue.main.async {
            result(["ok": false, "error": "未授予麦克风权限"])
          }
          return
        }
        DispatchQueue.main.async {
          guard let self = self, self.speechGeneration == requestGen else {
            result(["ok": false, "error": "语音识别请求已取消"])
            return
          }
          self.beginSpeechEngine(localeId: localeId, result: result)
        }
      }
    }
  }

  private func beginSpeechEngine(localeId: String?, result: @escaping FlutterResult) {
    let locale = (localeId != nil && !localeId!.isEmpty) ? Locale(identifier: localeId!) : Locale.current
    guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(),
          recognizer.isAvailable else {
      result(["ok": false, "error": "当前语言环境暂不支持系统语音识别"])
      return
    }
    speechGeneration &+= 1
    let sessionGen = speechGeneration

    var createdEngine: AVAudioEngine?
    var createdReq: SFSpeechAudioBufferRecognitionRequest?
    var tapInstalled = false
    var audioSessionActivated = false

    func cleanupFailedStart() {
      if let engine = createdEngine {
        engine.stop()
        if tapInstalled {
          engine.inputNode.removeTap(onBus: 0)
        }
      }
      createdReq?.endAudio()
      if audioSessionActivated {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      }
    }

    do {
      let audioSession = AVAudioSession.sharedInstance()
      try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
      try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
      audioSessionActivated = true

      let engine = AVAudioEngine()
      createdEngine = engine
      let req = SFSpeechAudioBufferRecognitionRequest()
      req.shouldReportPartialResults = true
      createdReq = req

      let inputNode = engine.inputNode
      let format = inputNode.outputFormat(forBus: 0)
      guard format.sampleRate > 0 && format.channelCount > 0 else {
        cleanupFailedStart()
        result(["ok": false, "error": "当前设备音频输入通道不可用"])
        return
      }
      inputNode.removeTap(onBus: 0)
      var lastRmsEmitNs: UInt64 = 0
      inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
        req.append(buffer)
        let nowNs = DispatchTime.now().uptimeNanoseconds
        guard nowNs &- lastRmsEmitNs >= gbSpeechRmsMinIntervalNs else { return }
        if let ch = buffer.floatChannelData?[0] {
          let len = Int(buffer.frameLength)
          if len > 0 {
            lastRmsEmitNs = nowNs
            var sum: Float = 0
            for i in 0..<len { sum += ch[i] * ch[i] }
            let rms = sqrt(sum / Float(len))
            let db = 20.0 * log10(max(rms, 0.00001))
            DispatchQueue.main.async { [weak self] in
              guard let self = self, self.speechGeneration == sessionGen else { return }
              self.eventSink?(["type": "speech.rms", "data": ["rms": Double(rms), "rmsDb": Double(db)]])
            }
          }
        }
      }
      tapInstalled = true
      engine.prepare()
      try engine.start()

      self.audioEngine = engine
      self.speechRequest = req
      emitEvent("speech.state", data: ["state": "listening"])
      self.speechTask = recognizer.recognitionTask(with: req) { [weak self] res, err in
        DispatchQueue.main.async {
          guard let self = self, self.speechGeneration == sessionGen else { return }
          if let res = res {
            let text = res.bestTranscription.formattedString
            if res.isFinal {
              self.eventSink?(["type": "speech.final", "data": ["text": text]])
            } else {
              self.eventSink?(["type": "speech.partial", "data": ["text": text]])
            }
          }
          if let err = err {
            self.eventSink?(["type": "speech.error", "data": ["code": "speech_error", "message": err.localizedDescription]])
            self.stopSpeechListening(cancel: false)
          }
        }
      }
      result(["ok": true, "started": true])
    } catch {
      cleanupFailedStart()
      result(["ok": false, "error": error.localizedDescription])
    }
  }

  private func stopSpeechListening(cancel: Bool) {
    speechGeneration &+= 1
    if let engine = audioEngine {
      engine.stop()
      engine.inputNode.removeTap(onBus: 0)
    }
    speechRequest?.endAudio()
    if cancel {
      speechTask?.cancel()
    } else {
      speechTask?.finish()
    }
    audioEngine = nil
    speechRequest = nil
    speechTask = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  internal func startWavRecording(
    result: @escaping FlutterResult,
    requestPermission: (@escaping (Bool) -> Void) -> Void = { completion in
      AVAudioSession.sharedInstance().requestRecordPermission(completion)
    }
  ) {
    if audioRecorder?.isRecording == true {
      result(["ok": true, "alreadyRecording": true])
      return
    }
    wavGeneration &+= 1
    let requestGen = wavGeneration
    requestPermission { [weak self] granted in
      DispatchQueue.main.async {
        guard let self = self, self.wavGeneration == requestGen else {
          result(["ok": false, "error": "录音请求已取消"])
          return
        }
        guard granted else {
          result(["ok": false, "error": "未授予麦克风权限"])
          return
        }
        if let existingRecorder = self.audioRecorder {
          existingRecorder.stop()
          self.audioRecorder = nil
        }
        if let existingURL = self.wavRecordURL {
          self.wavRecordURL = nil
          try? FileManager.default.removeItem(at: existingURL)
        }
        let tmpURL = FileManager.default.temporaryDirectory
          .appendingPathComponent("grassbag_voice_\(UUID().uuidString).wav")
        func cleanupFailedStart() {
          try? FileManager.default.removeItem(at: tmpURL)
          try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        do {
          let sess = AVAudioSession.sharedInstance()
          try sess.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
          try sess.setActive(true)
          let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
          ]
          let rec = try AVAudioRecorder(url: tmpURL, settings: settings)
          rec.isMeteringEnabled = true
          guard rec.record() else {
            rec.stop()
            cleanupFailedStart()
            result(["ok": false, "error": "无法启动麦克风录音"])
            return
          }
          self.wavRecordURL = tmpURL
          self.audioRecorder = rec
          self.emitEvent("speech.state", data: ["state": "listening"])
          result(["ok": true])
        } catch {
          cleanupFailedStart()
          result(["ok": false, "error": error.localizedDescription])
        }
      }
    }
  }

  internal func stopWavRecording(result: @escaping FlutterResult) {
    wavGeneration &+= 1
    guard let rec = audioRecorder, let url = wavRecordURL else {
      if let staleRec = audioRecorder {
        staleRec.stop()
        audioRecorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    DispatchQueue.global(qos: .userInitiated).async {
      autoreleasepool {
        defer { try? FileManager.default.removeItem(at: url) }
        guard case .ok(let data) = Self.readBoundedFileData(at: url, maxBytes: gbMaxAttachmentBytes),
              !data.isEmpty else {
          DispatchQueue.main.async { result(nil) }
          return
        }
        let typed = FlutterStandardTypedData(bytes: data)
        DispatchQueue.main.async { result(typed) }
      }
    }
  }

  private func deactivateTtsAudioSession() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func stopTts() {
    activeTtsUtterance = nil
    activeUtteranceId = nil
    ttsSynth.stopSpeaking(at: .immediate)
    deactivateTtsAudioSession()
  }

  private func speakTts(text: String, utteranceId: String) {
    guard !text.isEmpty else { return }
    let utt = AVSpeechUtterance(string: text)
    utt.rate = AVSpeechUtteranceDefaultSpeechRate
    activeTtsUtterance = utt
    activeUtteranceId = utteranceId
    ttsSynth.stopSpeaking(at: .immediate)
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    try? AVAudioSession.sharedInstance().setActive(true)
    ttsSynth.speak(utt)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    emitEvent("tts.state", data: ["state": "speaking", "utteranceId": activeUtteranceId ?? ""])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    emitEvent("tts.state", data: ["state": "done", "utteranceId": activeUtteranceId ?? ""])
    if activeTtsUtterance === utterance || !synthesizer.isSpeaking {
      if activeTtsUtterance === utterance {
        activeTtsUtterance = nil
      }
      deactivateTtsAudioSession()
    }
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    emitEvent("tts.state", data: ["state": "stopped", "utteranceId": activeUtteranceId ?? ""])
    if activeTtsUtterance === utterance || !synthesizer.isSpeaking {
      if activeTtsUtterance === utterance {
        activeTtsUtterance = nil
      }
      deactivateTtsAudioSession()
    }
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

  static func mapThermalState(
    _ state: ProcessInfo.ThermalState
  ) -> (thermalStatus: Int, thermalReliefLevel: Int) {
    switch state {
    case .nominal:
      return (0, 0)
    case .fair:
      return (1, 1)
    case .serious:
      return (2, 2)
    case .critical:
      return (3, 3)
    @unknown default:
      return (0, 0)
    }
  }

  private func handleSystemMemoryWarning() {
    evictAllPdfDocs()
    emitEvent("device.memory_pressure", data: [
      "severe": true,
      "level": "critical",
      "platform": "ios",
    ])
    IosRuntimeController.shared.handleMemoryPressure()
  }

  @discardableResult
  private func syncAndSnapshotPowerThermal() -> [String: Any] {
    let snapshot = currentPowerThermalMap()
    if let reliefLevel = snapshot["thermalReliefLevel"] as? Int {
      IosRuntimeController.shared.setThermalReliefLevel(reliefLevel)
    }
    return snapshot
  }

  private func currentPowerThermalMap() -> [String: Any] {
    let mapped = Self.mapThermalState(ProcessInfo.processInfo.thermalState)
    let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    let reliefLevel = max(mapped.thermalReliefLevel, lowPower ? 1 : 0)
    return [
      "powerSaveMode": lowPower,
      "thermalStatus": mapped.thermalStatus,
      "thermalReliefLevel": reliefLevel,
      "shouldThrottleGlass": lowPower || mapped.thermalStatus >= 2,
      "platform": "ios",
    ]
  }

  private func getPermissionsStatus(result: @escaping FlutterResult) {
    let mic = AVAudioSession.sharedInstance().recordPermission == .granted
    let cam = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    let speech = SFSpeechRecognizer.authorizationStatus() == .authorized
    let photos = PHPhotoLibrary.authorizationStatus(for: .addOnly)
    let photosOk = photos == .authorized || photos == .limited
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let notif = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
      DispatchQueue.main.async {
        let idiom = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "ios"
        result([
          "accessibility": false,
          "overlay": false,
          "notifications": notif,
          "microphone": mic,
          "camera": cam,
          "speech": speech,
          "storage": photosOk,
          "manageExternalStorage": true,
          "ignoringBatteryOptimizations": true,
          "notificationListener": false,
          "manufacturer": "Apple",
          "brand": "Apple",
          "oemFamily": idiom,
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
      AVAudioSession.sharedInstance().requestRecordPermission { granted in
        DispatchQueue.main.async {
          result([
            "granted": granted,
            "permanentlyDenied": !granted && AVAudioSession.sharedInstance().recordPermission == .denied,
          ])
        }
      }
    case "camera":
      AVCaptureDevice.requestAccess(for: .video) { granted in
        DispatchQueue.main.async {
          result([
            "granted": granted,
            "permanentlyDenied": !granted && AVCaptureDevice.authorizationStatus(for: .video) == .denied,
          ])
        }
      }
    case "speech":
      SFSpeechRecognizer.requestAuthorization { status in
        DispatchQueue.main.async {
          result([
            "granted": status == .authorized,
            "permanentlyDenied": status == .denied || status == .restricted,
          ])
        }
      }
    case "storage", "photos":
      PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
        DispatchQueue.main.async {
          let ok = status == .authorized || status == .limited
          result(["granted": ok, "permanentlyDenied": status == .denied || status == .restricted])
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
      if st == .authorizedWhenInUse || st == .authorizedAlways {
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

  // MARK: - Native Audio Player & CoreLocation (iOS / iPadOS)

  private func currentAudioGeneration() -> UInt64 {
    audioStateLock.lock()
    defer { audioStateLock.unlock() }
    return audioGeneration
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

  @discardableResult
  private func resetAudioPlaybackState(bumpGeneration: Bool = true, deactivateSession: Bool = false) -> UInt64 {
    audioStateLock.lock()
    if bumpGeneration {
      audioGeneration &+= 1
    }
    let gen = audioGeneration
    let task = activeAudioDownloadTask
    activeAudioDownloadTask = nil
    let pendingCancel = pendingAudioPlayCancel
    pendingAudioPlayCancel = nil
    let tempFile = activeRemoteAudioTempURL
    activeRemoteAudioTempURL = nil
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
    if deactivateSession {
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    pendingCancel?()
    return gen
  }

  internal func stopAudioPlayerIos() {
    _ = resetAudioPlaybackState(bumpGeneration: true, deactivateSession: true)
  }

  private func startAudioPlaybackWithValidatedLocalURL(
    _ localURL: URL,
    volume: Float?,
    expectedGen: UInt64,
    isManagedRemoteTempFile: Bool,
    playerStarter: ((URL, Float?, UInt64, Bool) -> Void)?
  ) {
    if let starter = playerStarter {
      audioStateLock.lock()
      guard audioGeneration == expectedGen else {
        audioStateLock.unlock()
        if isManagedRemoteTempFile {
          _ = Darwin.unlink(localURL.path)
        }
        return
      }
      activeRemoteAudioTempURL = isManagedRemoteTempFile ? localURL : nil
      audioStateLock.unlock()
      starter(localURL, volume, expectedGen, isManagedRemoteTempFile)
      return
    }

    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
    try? AVAudioSession.sharedInstance().setActive(true)

    let player = AVPlayer(url: localURL)
    if let vol = volume {
      player.volume = max(0.0, min(1.0, vol))
    }

    var observer: NSObjectProtocol?
    if isManagedRemoteTempFile, let item = player.currentItem {
      observer = NotificationCenter.default.addObserver(
        forName: AVPlayerItem.didPlayToEndTimeNotification,
        object: item,
        queue: .main
      ) { [weak self] _ in
        guard let self = self else { return }
        self.audioStateLock.lock()
        guard self.audioGeneration == expectedGen else {
          self.audioStateLock.unlock()
          return
        }
        let obs = self.mediaPlayerEndObserver
        self.mediaPlayerEndObserver = nil
        let finishedPlayer = self.mediaPlayer
        self.mediaPlayer = nil
        let finishedTemp = self.activeRemoteAudioTempURL
        self.activeRemoteAudioTempURL = nil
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
    guard audioGeneration == expectedGen else {
      audioStateLock.unlock()
      if let observer = observer {
        NotificationCenter.default.removeObserver(observer)
      }
      player.pause()
      player.replaceCurrentItem(with: nil)
      if isManagedRemoteTempFile {
        _ = Darwin.unlink(localURL.path)
      }
      return
    }
    mediaPlayer = player
    mediaPlayerEndObserver = observer
    activeRemoteAudioTempURL = isManagedRemoteTempFile ? localURL : nil
    audioStateLock.unlock()

    player.play()
  }

  internal func playAudioIos(
    args: [String: Any],
    allowedLocalRoots: [URL] = gbDefaultPlayAudioAllowedLocalRoots(),
    remoteAudioFetcher: ((URL, @escaping () -> Bool, @escaping (URLSessionTask?) -> Void, @escaping (GbIosAudioDownloadResult) -> Void) -> Void)? = nil,
    playerStarter: ((URL, Float?, UInt64, Bool) -> Void)? = nil,
    result: @escaping FlutterResult
  ) {
    let raw = (args["source"] as? String) ?? (args["url"] as? String)
    let url: URL
    switch gbValidatePlayAudioSource(raw, allowedLocalRoots: allowedLocalRoots) {
    case .allowed(let validUrl):
      url = validUrl
    case .rejected(let reason):
      result(["ok": false, "error": reason])
      return
    }

    let volume = (args["volume"] as? NSNumber)?.floatValue
    let gen = resetAudioPlaybackState(bumpGeneration: true, deactivateSession: false)

    if url.isFileURL {
      startAudioPlaybackWithValidatedLocalURL(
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
      return self.currentAudioGeneration() != gen
    }

    let setActiveTask: (URLSessionTask?) -> Void = { [weak self] task in
      guard let self = self else {
        task?.cancel()
        return
      }
      self.audioStateLock.lock()
      let stale = (self.audioGeneration != gen)
      if !stale {
        self.activeAudioDownloadTask = task
      }
      self.audioStateLock.unlock()
      if stale {
        task?.cancel()
      }
    }

    let handleDownloadResult: (GbIosAudioDownloadResult) -> Void = { [weak self] downloadResult in
      DispatchQueue.main.async { [weak self] in
        guard let self = self else {
          if case .downloaded(let tempFileURL, _, _) = downloadResult {
            _ = Darwin.unlink(tempFileURL.path)
          }
          settleResult(["ok": false, "error": "音频播放已取消"])
          return
        }

        self.audioStateLock.lock()
        let isCurrent = (self.audioGeneration == gen)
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
          self.startAudioPlaybackWithValidatedLocalURL(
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
      gbDownloadSafeRemoteIosAudio(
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

  private func requestCurrentLocationIos(result: @escaping FlutterResult) {
    let mgr = ensureLocationManager()
    let st = mgr.authorizationStatus
    if st == .denied || st == .restricted {
      result([
        "available": false,
        "permissionDenied": true,
        "latitude": 0.0,
        "longitude": 0.0,
        "accuracy": 0.0,
        "message": "iOS 定位权限未开启，请在系统设置中允许 GrassBag 使用位置信息",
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
          "message": "定位请求超时，请检查定位服务与网络连接",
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
    if st == .authorizedWhenInUse || st == .authorizedAlways {
      manager.requestLocation()
    } else if st == .denied || st == .restricted {
      resolvePendingLocations([
        "available": false,
        "permissionDenied": true,
        "latitude": 0.0,
        "longitude": 0.0,
        "accuracy": 0.0,
        "message": "用户拒绝了 iOS 定位权限",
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
}

extension GrassBagIosBridge: IosNativeOffloadDelegate {
  func offloadDeviceInfo() -> [String: Any] {
    var out = currentPowerThermalMap()
    let deviceFields: [String: Any] = runOnMainSync {
      UIDevice.current.isBatteryMonitoringEnabled = true
      return [
        "deviceModel": UIDevice.current.model,
        "systemName": UIDevice.current.systemName,
        "systemVersion": UIDevice.current.systemVersion,
        "idiom": UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone",
        "batteryLevel": UIDevice.current.batteryLevel,
      ]
    }
    for (k, v) in deviceFields {
      out[k] = v
    }
    return out
  }

  func offloadReadClipboard() -> String {
    return runOnMainSync {
      UIPasteboard.general.string ?? ""
    }
  }

  func offloadWriteClipboard(_ text: String) {
    DispatchQueue.main.async {
      UIPasteboard.general.string = text
    }
  }

  func offloadNotify(title: String, body: String) {
    postLocalNotification(args: ["title": title, "text": body], result: { _ in })
  }

  func offloadSpeakTts(_ text: String) {
    DispatchQueue.main.async { [weak self] in
      self?.speakTts(text: text, utteranceId: UUID().uuidString)
    }
  }

  func offloadOpenUrl(_ urlString: String) -> Bool {
    guard case .allowed(let url) = gbValidateExternalOpenUrl(urlString) else {
      return false
    }
    DispatchQueue.main.async {
      UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
    return true
  }

  func offloadShareText(_ text: String) {
    DispatchQueue.main.async { [weak self] in
      self?.presentShareSheet(items: [text], args: [:], result: { _ in })
    }
  }

  func offloadVibrate() {
    DispatchQueue.main.async {
      AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
    }
  }

  func offloadCurrentLocation() -> [String: Any] {
    if Thread.isMainThread {
      return ["available": false, "message": "主线程不可同步阻塞等待定位结果"]
    }
    let sem = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var payload: [String: Any] = ["available": false]
    DispatchQueue.main.async { [weak self] in
      guard let self else { sem.signal(); return }
      self.requestCurrentLocationIos { res in
        if let dict = res as? [String: Any] {
          lock.lock()
          payload = dict
          lock.unlock()
        }
        sem.signal()
      }
    }
    _ = sem.wait(timeout: .now() + 9.0)
    lock.lock()
    let snapshot = payload
    lock.unlock()
    return snapshot
  }

  // MARK: - Native SF Symbols Renderer (iOS / iPadOS 6,000+ Full Coverage)

  private static func parseSfSymbolColor(_ raw: Any) -> UIColor? {
    if let num = raw as? NSNumber {
      return gbUiColorFromArgb(num.intValue)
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
    return UIColor(red: r, green: g, blue: b, alpha: a)
  }

  private static func parseSfSymbolWeight(_ raw: String?) -> UIImage.SymbolWeight {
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

  private static func parseSfSymbolScale(_ raw: String?) -> UIImage.SymbolScale {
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
    let rawDpr = (args["devicePixelRatio"] as? NSNumber)?.doubleValue ?? Double(UIScreen.main.scale)
    let dpr = CGFloat(max(1.0, min(4.0, rawDpr.isFinite ? rawDpr : Double(UIScreen.main.scale))))
    let variableValue: Double? = {
      guard let n = args["variableValue"] as? NSNumber else { return nil }
      let v = n.doubleValue
      return v.isFinite ? max(0.0, min(1.0, v)) : nil
    }()
    let parsedColors: [UIColor] = {
      guard let rawColors = args["colors"] as? [Any] else { return [] }
      return rawColors.compactMap { Self.parseSfSymbolColor($0) }
    }()

    var config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight, scale: scale)
    switch renderingMode {
    case "hierarchical":
      if let primary = parsedColors.first {
        config = config.applying(UIImage.SymbolConfiguration(hierarchicalColor: primary))
      }
    case "palette":
      if !parsedColors.isEmpty {
        config = config.applying(UIImage.SymbolConfiguration(paletteColors: parsedColors))
      }
    case "multicolor":
      config = config.applying(UIImage.SymbolConfiguration.preferringMulticolor())
    default:
      if #available(iOS 16.0, *) {
        config = config.applying(UIImage.SymbolConfiguration.preferringMonochrome())
      }
    }

    let baseImage: UIImage?
    if #available(iOS 16.0, *), let varVal = variableValue {
      baseImage = UIImage(systemName: name, variableValue: varVal, configuration: config)
    } else {
      baseImage = UIImage(systemName: name, withConfiguration: config)
    }

    guard let symbolImage = baseImage else {
      result(nil)
      return
    }

    var finalImage = symbolImage
    if renderingMode == "monochrome" || (renderingMode == "multicolor" && !parsedColors.isEmpty) {
      if let primary = parsedColors.first {
        finalImage = symbolImage.withTintColor(primary, renderingMode: .alwaysOriginal)
      }
    }

    let rawSize = finalImage.size
    guard rawSize.width > 0, rawSize.height > 0, rawSize.width.isFinite, rawSize.height.isFinite else {
      result(nil)
      return
    }

    let maxPt = 1024.0 / dpr
    let clampRatio = min(1.0, maxPt / max(rawSize.width, rawSize.height))
    let canvasSize = CGSize(
      width: max(1.0, (rawSize.width * clampRatio).rounded(.up)),
      height: max(1.0, (rawSize.height * clampRatio).rounded(.up))
    )

    let format = UIGraphicsImageRendererFormat()
    format.scale = dpr
    format.opaque = false
    let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)
    let pngData = renderer.pngData { _ in
      let drawRect = CGRect(
        x: (canvasSize.width - rawSize.width * clampRatio) * 0.5,
        y: (canvasSize.height - rawSize.height * clampRatio) * 0.5,
        width: rawSize.width * clampRatio,
        height: rawSize.height * clampRatio
      )
      finalImage.draw(in: drawRect)
    }

    guard !pngData.isEmpty else {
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
      if #available(iOS 17.0, *), type == .opticID {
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
      // Values > 1e10 are treated as epoch milliseconds; otherwise epoch seconds.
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
    guard let cgColor = cgColor else { return nil }
    let color = UIColor(cgColor: cgColor)
    var r: CGFloat = 0
    var g: CGFloat = 0
    var b: CGFloat = 0
    var a: CGFloat = 0
    guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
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
    if #available(iOS 17.0, *) {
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
    if #available(iOS 18.0, *), status == .limited {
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
    if let typed = args["bytes"] as? FlutterStandardTypedData {
      guard !typed.data.isEmpty, typed.data.count <= gbMaxAttachmentBytes else {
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
      let maxBase64Bytes = (gbMaxAttachmentBytes * 4 / 3) + 16
      guard !payload.isEmpty, payload.utf8.count <= maxBase64Bytes else {
        return (nil, "Base64 图片数据为空或超过 32MB 限制")
      }
      guard let decoded = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
            !decoded.isEmpty,
            decoded.count <= gbMaxAttachmentBytes else {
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
      let allowedRoots = gbDefaultPlayAudioAllowedLocalRoots()
      guard allowedRoots.contains(where: {
        gbIsPathStrictlyInsideDirectory(candidateURL: resolvedUrl, rootDirectoryURL: $0)
      }) else {
        return (nil, "图片路径超出允许的沙盒目录")
      }
      switch Self.readBoundedFileData(at: resolvedUrl, maxBytes: gbMaxAttachmentBytes) {
      case .ok(let data):
        guard !data.isEmpty, data.count <= gbMaxAttachmentBytes else {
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
      if #available(iOS 16.0, *) {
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

  private func handleDeviceGetStatus(result: @escaping FlutterResult) {
    let snapshot: [String: Any] = runOnMainSync {
      let device = UIDevice.current
      if !device.isBatteryMonitoringEnabled {
        device.isBatteryMonitoringEnabled = true
      }
      let rawBattery = device.batteryLevel
      let batteryLevel: Double = rawBattery >= 0 ? Double(max(0.0, min(1.0, rawBattery))) : -1.0
      let batteryState: String
      switch device.batteryState {
      case .charging: batteryState = "charging"
      case .unplugged: batteryState = "unplugged"
      case .full: batteryState = "full"
      case .unknown: batteryState = "unknown"
      @unknown default: batteryState = "unknown"
      }

      let activeScene = gbActiveWindow()?.windowScene
      let screen = activeScene?.screen ?? UIScreen.main
      let brightness = Double(max(0.0, min(1.0, screen.brightness)))

      let orientation: String
      if let interfaceOrientation = activeScene?.interfaceOrientation {
        switch interfaceOrientation {
        case .portrait: orientation = "portrait"
        case .portraitUpsideDown: orientation = "portraitUpsideDown"
        case .landscapeLeft: orientation = "landscapeLeft"
        case .landscapeRight: orientation = "landscapeRight"
        default: orientation = "unknown"
        }
      } else {
        switch device.orientation {
        case .portrait: orientation = "portrait"
        case .portraitUpsideDown: orientation = "portraitUpsideDown"
        case .landscapeLeft: orientation = "landscapeLeft"
        case .landscapeRight: orientation = "landscapeRight"
        default: orientation = "unknown"
        }
      }

      return [
        "ok": true,
        "batteryLevel": batteryLevel,
        "batteryState": batteryState,
        "isLowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
        "brightness": brightness,
        "orientation": orientation,
        "platform": "ios",
      ]
    }
    result(snapshot)
  }

  private func handleDeviceSetBrightness(args: [String: Any], result: @escaping FlutterResult) {
    guard let raw = (args["brightness"] as? NSNumber)?.doubleValue, raw.isFinite else {
      result(["ok": false, "error": "缺少有效的 brightness 参数（0.0..1.0）"])
      return
    }
    let clamped = max(0.0, min(1.0, raw))
    runOnMainSync {
      let screen = gbActiveWindow()?.windowScene?.screen ?? UIScreen.main
      screen.brightness = CGFloat(clamped)
    }
    result(["ok": true, "brightness": clamped])
  }

  // MARK: - SFSafariViewControllerDelegate

  func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
    let wasSuppressed = suppressingAuthSafariDismissEvent
    if activeAuthSafariVc === controller {
      activeAuthSafariVc = nil
    }
    suppressingAuthSafariDismissEvent = false
    if !wasSuppressed {
      emitEvent("auth.browser_dismissed", data: ["reason": "user_cancelled"])
    }
  }
}
