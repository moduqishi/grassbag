import Foundation

#if canImport(UIKit)
import UIKit
#endif

#if canImport(EventKit)
import EventKit
#endif

#if canImport(UserNotifications)
import UserNotifications
#endif

// MARK: - Platform-Independent Core (macOS + iOS testable)

public enum GbIosShortcutUrlError: Error, Equatable, CustomStringConvertible {
  case emptyName
  case nameTooLong(max: Int)
  case controlCharactersInName
  case schemePrefixInName
  case inputTooLong(max: Int)
  case controlCharactersInInput
  case encodingFailed

  public var description: String {
    switch self {
    case .emptyName:
      return "快捷指令名称不能为空"
    case .nameTooLong(let max):
      return "快捷指令名称长度不能超过 \(max) 个字符"
    case .controlCharactersInName:
      return "快捷指令名称包含非法控制字符"
    case .schemePrefixInName:
      return "快捷指令名称不允许包含 URL 协议前缀"
    case .inputTooLong(let max):
      return "快捷指令输入文本长度不能超过 \(max) 个字符"
    case .controlCharactersInInput:
      return "快捷指令输入包含非法控制字符"
    case .encodingFailed:
      return "构造快捷指令 URL 编码失败"
    }
  }
}

public enum GbIosShortcutUrlBuilder {
  public static let maxNameLength = 200
  public static let maxInputLength = 8192

  /// Strict RFC-3986 unreserved set for query values (prevents `&`, `=`, `#`, `?`, `%`, `/` injection).
  private static let queryValueAllowed: CharacterSet = {
    var set = CharacterSet()
    set.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return set
  }()

  public static func percentEncodeQueryValue(_ value: String) -> String? {
    value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed)
  }

  public static func build(name: String, input: String? = nil) throws -> URL {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw GbIosShortcutUrlError.emptyName }
    guard trimmed.count <= maxNameLength else {
      throw GbIosShortcutUrlError.nameTooLong(max: maxNameLength)
    }
    if containsAnyControlChar(trimmed) {
      throw GbIosShortcutUrlError.controlCharactersInName
    }
    if trimmed.contains("://") {
      throw GbIosShortcutUrlError.schemePrefixInName
    }
    guard let encodedName = percentEncodeQueryValue(trimmed) else {
      throw GbIosShortcutUrlError.encodingFailed
    }

    let urlString: String
    if let payload = input, !payload.isEmpty {
      guard payload.count <= maxInputLength else {
        throw GbIosShortcutUrlError.inputTooLong(max: maxInputLength)
      }
      if containsDisallowedPayloadControlChar(payload) {
        throw GbIosShortcutUrlError.controlCharactersInInput
      }
      guard let encodedInput = percentEncodeQueryValue(payload) else {
        throw GbIosShortcutUrlError.encodingFailed
      }
      urlString = "shortcuts://run-shortcut?name=\(encodedName)&input=text&text=\(encodedInput)"
    } else {
      urlString = "shortcuts://run-shortcut?name=\(encodedName)"
    }

    guard let url = URL(string: urlString) else {
      throw GbIosShortcutUrlError.encodingFailed
    }
    return url
  }

  private static func containsAnyControlChar(_ s: String) -> Bool {
    for scalar in s.unicodeScalars {
      if scalar.value <= 0x1F || scalar.value == 0x7F {
        return true
      }
    }
    return false
  }

  private static func containsDisallowedPayloadControlChar(_ s: String) -> Bool {
    for scalar in s.unicodeScalars {
      let v = scalar.value
      // Permit \t (0x09), \n (0x0A), \r (0x0D) in text payloads; reject NUL and other C0/DEL.
      if v == 0x09 || v == 0x0A || v == 0x0D { continue }
      if v <= 0x1F || v == 0x7F { return true }
    }
    return false
  }
}

public enum GbIosDeepLinkValidationResult: Equatable {
  case allowed(URL)
  case blocked(code: String, reason: String)
}

public enum GbIosDeepLinkValidator {
  public static let dangerousSchemes: Set<String> = [
    "javascript", "file", "data", "vbscript", "blob", "about",
    "itms-services", "ftp", "sftp", "ssh", "telnet", "ldap", "jar",
    "chrome", "edge",
  ]

  public static let defaultAllowedSchemes: Set<String> = [
    "https", "http", "shortcuts", "maps", "calshow",
    "mobilenotes", "x-apple-reminderkit",
    "weixin", "mqq", "bilibili", "zhihu", "amapuri", "iosamap", "baidumap",
  ]

  public static func validate(
    _ rawUrl: String,
    allowedSchemes: Set<String> = defaultAllowedSchemes
  ) -> GbIosDeepLinkValidationResult {
    let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return .blocked(code: "empty_url", reason: "URL 不能为空")
    }
    for scalar in trimmed.unicodeScalars {
      if scalar.value <= 0x1F || scalar.value == 0x7F {
        return .blocked(code: "url_control_chars", reason: "URL 包含非法控制字符，已拦截")
      }
    }
    guard let url = URL(string: trimmed), let rawScheme = url.scheme?.lowercased(), !rawScheme.isEmpty else {
      return .blocked(code: "invalid_url_scheme", reason: "URL 缺少合法协议头，已拦截")
    }
    if dangerousSchemes.contains(rawScheme) {
      return .blocked(code: "dangerous_url_scheme", reason: "安全护栏已拦截危险协议：\(rawScheme):")
    }
    let normalizedAllowed = Set(allowedSchemes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    guard normalizedAllowed.contains(rawScheme) else {
      return .blocked(code: "unlisted_url_scheme", reason: "未在安全白名单中的 URL 协议：\(rawScheme):")
    }
    if rawScheme == "http" || rawScheme == "https" {
      guard let host = url.host, !host.isEmpty else {
        return .blocked(code: "missing_http_host", reason: "HTTP(S) 链接缺少主机名，已拦截")
      }
    }
    if rawScheme == "shortcuts" {
      let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
      let name = comps?.queryItems?.first(where: { $0.name == "name" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard url.host?.lowercased() == "run-shortcut", !name.isEmpty else {
        return .blocked(code: "invalid_shortcut_url", reason: "仅允许标准 shortcuts://run-shortcut?name=... 格式")
      }
    }
    return .allowed(url)
  }
}

public struct GbIosDisplayMetrics: Equatable {
  public let logicalWidth: Double
  public let logicalHeight: Double
  public let scale: Double
  public let orientation: String

  public init(logicalWidth: Double, logicalHeight: Double, scale: Double, orientation: String = "portrait") {
    self.logicalWidth = logicalWidth > 0 && logicalWidth.isFinite ? logicalWidth : 390.0
    self.logicalHeight = logicalHeight > 0 && logicalHeight.isFinite ? logicalHeight : 844.0
    self.scale = scale > 0 && scale.isFinite ? scale : 1.0
    self.orientation = orientation
  }

  public var isLandscape: Bool {
    let o = orientation.lowercased()
    return o == "landscapeleft" || o == "landscape_left" || o == "landscaperight" || o == "landscape_right"
  }

  public var effectiveLogicalWidth: Double {
    if isLandscape && logicalWidth < logicalHeight { return logicalHeight }
    if !isLandscape && orientation.lowercased() != "unknown" && logicalWidth > logicalHeight { return logicalHeight }
    return logicalWidth
  }

  public var effectiveLogicalHeight: Double {
    if isLandscape && logicalWidth < logicalHeight { return logicalWidth }
    if !isLandscape && orientation.lowercased() != "unknown" && logicalWidth > logicalHeight { return logicalWidth }
    return logicalHeight
  }

  public var physicalWidth: Double { effectiveLogicalWidth * scale }
  public var physicalHeight: Double { effectiveLogicalHeight * scale }

  public func normalizedToLogical(nx: Double, ny: Double) -> (x: Double, y: Double) {
    let cx = nx.isFinite ? min(1.0, max(0.0, nx)) : 0.0
    let cy = ny.isFinite ? min(1.0, max(0.0, ny)) : 0.0
    let x = ((cx * effectiveLogicalWidth) * 10.0).rounded() / 10.0
    let y = ((cy * effectiveLogicalHeight) * 10.0).rounded() / 10.0
    return (x, y)
  }
}

/// Platform-independent EventKit calendar authorization state.
///
/// Splits read vs write permissions so iOS 17+ `.writeOnly` grants `canWrite`
/// without falsely granting `canRead`, while preserving backward-compatible `authorized`.
public struct GbIosCalendarAuthorizationState: Equatable {
  public let statusName: String
  public let canRead: Bool
  public let canWrite: Bool

  /// Backward-compatible summary flag (`true` when read or write access is granted).
  public var authorized: Bool { canRead || canWrite }

  public init(statusName: String, canRead: Bool, canWrite: Bool) {
    self.statusName = statusName
    self.canRead = canRead
    self.canWrite = canWrite
  }

  public static func fromStatusName(_ statusName: String) -> GbIosCalendarAuthorizationState {
    switch statusName {
    case "fullAccess", "authorized":
      return GbIosCalendarAuthorizationState(statusName: statusName, canRead: true, canWrite: true)
    case "writeOnly":
      return GbIosCalendarAuthorizationState(statusName: "writeOnly", canRead: false, canWrite: true)
    case "denied":
      return GbIosCalendarAuthorizationState(statusName: "denied", canRead: false, canWrite: false)
    case "restricted":
      return GbIosCalendarAuthorizationState(statusName: "restricted", canRead: false, canWrite: false)
    case "notDetermined":
      return GbIosCalendarAuthorizationState(statusName: "notDetermined", canRead: false, canWrite: false)
    default:
      return GbIosCalendarAuthorizationState(statusName: "unknown", canRead: false, canWrite: false)
    }
  }

  public var guidance: String {
    if canRead && canWrite {
      return "日历权限已就绪"
    }
    if canWrite && !canRead {
      return "当前仅授予日历「仅添加事件」只写权限，无法读取日程；请在 iOS「设置 -> 隐私与安全性 -> 日历」中切换为「完全访问」。"
    }
    return "尚未授予日历访问权限，请在 iOS「设置 -> 隐私与安全性 -> 日历」中允许访问。"
  }

  public var readDeniedError: String {
    if canWrite && !canRead {
      return "当前仅获得日历只写权限，未获得日历读取权限"
    }
    return "未获得日历读取权限"
  }

  public func toStatusDictionary() -> [String: Any] {
    [
      "ok": true,
      "authorized": authorized,
      "canRead": canRead,
      "canWrite": canWrite,
      "status": statusName,
      "guidance": guidance,
    ]
  }
}

/// Outcome of an asynchronous open operation awaited synchronously with a timeout.
public enum GbIosAsyncOpenOutcome: Equatable {
  case completed(opened: Bool, errorMessage: String?)
  case timedOut
}

/// Thread-safe, one-shot result box protected by `NSLock` to eliminate data races
/// when a late main-thread completion callback arrives after `DispatchSemaphore.wait(timeout:)` expires.
public final class GbIosThreadSafeOpenResultBox: @unchecked Sendable {
  private let lock = NSLock()
  private let semaphore = DispatchSemaphore(value: 0)
  private var settled = false
  private var outcome: GbIosAsyncOpenOutcome?

  public init() {}

  /// Records the completion result if not already settled (e.g. by timeout).
  /// Returns `true` if this call settled the box, or `false` if it was already settled.
  @discardableResult
  public func complete(opened: Bool, errorMessage: String?) -> Bool {
    lock.lock()
    if settled {
      lock.unlock()
      return false
    }
    settled = true
    outcome = .completed(opened: opened, errorMessage: errorMessage)
    lock.unlock()
    semaphore.signal()
    return true
  }

  /// Waits up to `timeoutSeconds` for completion, then atomically reads or settles as `.timedOut`.
  public func wait(timeoutSeconds: TimeInterval) -> GbIosAsyncOpenOutcome {
    let clamped = max(0.0, timeoutSeconds)
    _ = semaphore.wait(timeout: .now() + clamped)
    lock.lock()
    defer { lock.unlock() }
    if let existing = outcome {
      return existing
    }
    settled = true
    outcome = .timedOut
    return .timedOut
  }
}

// MARK: - iOS Runtime Native Bridge (Zero-Config Direct Bridges + Shortcuts)

#if canImport(UIKit)
public final class GbIosPhoneControlBridge {
  public static let shared = GbIosPhoneControlBridge()

  private init() {}

  private static func runOnMainSync<T>(_ block: () -> T) -> T {
    if Thread.isMainThread {
      return block()
    }
    return DispatchQueue.main.sync(execute: block)
  }

  /// Opens a user-defined iOS Shortcut via `shortcuts://run-shortcut`.
  public func runShortcut(
    name: String,
    input: String? = nil,
    completion: ((Bool, String?) -> Void)? = nil
  ) {
    let url: URL
    do {
      url = try GbIosShortcutUrlBuilder.build(name: name, input: input)
    } catch {
      completion?(false, "\(error)")
      return
    }
    openValidatedUrl(url, completion: completion)
  }

  /// Validates and opens a Deep Link / URL Scheme on the main thread.
  public func openDeepLink(
    url rawUrl: String,
    allowedSchemes: Set<String> = GbIosDeepLinkValidator.defaultAllowedSchemes,
    completion: ((Bool, String?) -> Void)? = nil
  ) {
    switch GbIosDeepLinkValidator.validate(rawUrl, allowedSchemes: allowedSchemes) {
    case .blocked(_, let reason):
      completion?(false, reason)
    case .allowed(let url):
      openValidatedUrl(url, completion: completion)
    }
  }

  private func openValidatedUrl(_ url: URL, completion: ((Bool, String?) -> Void)?) {
    DispatchQueue.main.async {
      UIApplication.shared.open(url, options: [:]) { success in
        completion?(success, success ? nil : "系统无法打开该链接，请确认目标应用或快捷指令已安装")
      }
    }
  }

  private func openUrlSynchronously(_ url: URL, timeoutSeconds: TimeInterval = 5.0) -> GbIosAsyncOpenOutcome {
    let box = GbIosThreadSafeOpenResultBox()
    openValidatedUrl(url) { ok, msg in
      box.complete(opened: ok, errorMessage: msg)
    }
    return box.wait(timeoutSeconds: timeoutSeconds)
  }

  /// Reads current plain-text string from `UIPasteboard.general`.
  public func clipboardRead() -> String {
    Self.runOnMainSync {
      UIPasteboard.general.string ?? ""
    }
  }

  /// Writes plain-text string to `UIPasteboard.general`.
  public func clipboardWrite(_ text: String) {
    Self.runOnMainSync {
      UIPasteboard.general.string = text
    }
  }

  /// Returns screen logical/physical dimensions, orientation, battery, and low-power state
  /// for OpenMinis iCTRL coordinate normalization.
  public func deviceInfo() -> [String: Any] {
    Self.runOnMainSync {
      let device = UIDevice.current
      let prevBatteryMonitoring = device.isBatteryMonitoringEnabled
      if !prevBatteryMonitoring {
        device.isBatteryMonitoringEnabled = true
      }
      let batteryLevel = device.batteryLevel >= 0 ? Double(device.batteryLevel) : -1.0
      let batteryState: String
      switch device.batteryState {
      case .unplugged: batteryState = "unplugged"
      case .charging: batteryState = "charging"
      case .full: batteryState = "full"
      default: batteryState = "unknown"
      }

      let activeScene = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .first(where: { $0.activationState == .foregroundActive })
        ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

      let screen = activeScene?.screen ?? UIScreen.main
      let bounds = screen.bounds
      let nativeBounds = screen.nativeBounds
      let scale = Double(screen.scale)

      let orientation: String
      switch activeScene?.interfaceOrientation {
      case .portrait: orientation = "portrait"
      case .portraitUpsideDown: orientation = "portraitUpsideDown"
      case .landscapeLeft: orientation = "landscapeLeft"
      case .landscapeRight: orientation = "landscapeRight"
      default: orientation = "unknown"
      }

      let idiom: String
      switch device.userInterfaceIdiom {
      case .phone: idiom = "phone"
      case .pad: idiom = "pad"
      case .mac: idiom = "mac"
      default: idiom = "unspecified"
      }

      return [
        "platform": "iOS",
        "model": device.model,
        "systemVersion": device.systemVersion,
        "idiom": idiom,
        "logicalWidth": Double(bounds.width),
        "logicalHeight": Double(bounds.height),
        "physicalWidth": Double(nativeBounds.width),
        "physicalHeight": Double(nativeBounds.height),
        "scale": scale,
        "orientation": orientation,
        "batteryLevel": batteryLevel,
        "batteryState": batteryState,
        "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
      ]
    }
  }

  #if canImport(EventKit)
  private func calendarAuthorizationState() -> GbIosCalendarAuthorizationState {
    let status = EKEventStore.authorizationStatus(for: .event)
    let statusName: String
    if #available(iOS 17.0, *) {
      switch status {
      case .fullAccess:
        statusName = "fullAccess"
      case .writeOnly:
        statusName = "writeOnly"
      case .authorized:
        statusName = "authorized"
      case .denied:
        statusName = "denied"
      case .restricted:
        statusName = "restricted"
      case .notDetermined:
        statusName = "notDetermined"
      @unknown default:
        statusName = "unknown"
      }
    } else {
      switch status {
      case .authorized:
        statusName = "authorized"
      case .denied:
        statusName = "denied"
      case .restricted:
        statusName = "restricted"
      case .notDetermined:
        statusName = "notDetermined"
      default:
        statusName = "unknown"
      }
    }
    return GbIosCalendarAuthorizationState.fromStatusName(statusName)
  }

  /// Checks EventKit Calendar authorization status without crashing or blocking.
  public func calendarStatus() -> [String: Any] {
    calendarAuthorizationState().toStatusDictionary()
  }

  /// Lists upcoming calendar events within [daysAhead] days; gracefully returns unauthorized guidance if denied or write-only.
  public func listCalendarEvents(daysAhead: Int = 7) -> [String: Any] {
    let state = calendarAuthorizationState()
    guard state.canRead else {
      return [
        "ok": false,
        "authorized": state.authorized,
        "canRead": false,
        "canWrite": state.canWrite,
        "status": state.statusName,
        "errorCode": "calendar_unauthorized",
        "error": state.readDeniedError,
        "guidance": state.guidance,
      ]
    }
    let store = EKEventStore()
    let clampedDays = max(1, min(90, daysAhead))
    let start = Date()
    let end = Calendar.current.date(byAdding: .day, value: clampedDays, to: start) ?? start.addingTimeInterval(Double(clampedDays) * 86400)
    let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
    let iso = ISO8601DateFormatter()
    let events = store.events(matching: predicate).prefix(50).map { ev -> [String: Any] in
      [
        "id": ev.eventIdentifier ?? "",
        "title": ev.title ?? "",
        "startDate": iso.string(from: ev.startDate),
        "endDate": iso.string(from: ev.endDate),
        "isAllDay": ev.isAllDay,
        "location": ev.location ?? "",
      ]
    }
    return [
      "ok": true,
      "authorized": true,
      "canRead": true,
      "canWrite": state.canWrite,
      "events": events,
    ]
  }

  /// Creates a calendar event if EventKit write access is already authorized.
  public func createCalendarEvent(
    title: String,
    startIso: String,
    endIso: String? = nil,
    notes: String? = nil
  ) -> [String: Any] {
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedTitle.isEmpty else {
      return ["ok": false, "errorCode": "invalid_title", "error": "日历事件标题不能为空"]
    }
    let state = calendarAuthorizationState()
    guard state.canWrite else {
      return [
        "ok": false,
        "authorized": state.authorized,
        "canRead": state.canRead,
        "canWrite": false,
        "status": state.statusName,
        "errorCode": "calendar_unauthorized",
        "error": "未获得日历写入权限",
        "guidance": state.guidance,
      ]
    }
    let iso = ISO8601DateFormatter()
    guard let startDate = iso.date(from: startIso) else {
      return ["ok": false, "errorCode": "invalid_date", "error": "开始时间必须为合法的 ISO-8601 格式"]
    }
    let endDate = endIso.flatMap { iso.date(from: $0) } ?? startDate.addingTimeInterval(3600)
    let store = EKEventStore()
    let event = EKEvent(eventStore: store)
    event.title = trimmedTitle
    event.startDate = startDate
    event.endDate = max(startDate.addingTimeInterval(60), endDate)
    event.notes = notes
    event.calendar = store.defaultCalendarForNewEvents
    do {
      try store.save(event, span: .thisEvent)
      return ["ok": true, "eventId": event.eventIdentifier ?? ""]
    } catch {
      return ["ok": false, "errorCode": "calendar_save_failed", "error": error.localizedDescription]
    }
  }

  /// Checks EventKit Reminders authorization status gracefully.
  public func remindersStatus() -> [String: Any] {
    let status = EKEventStore.authorizationStatus(for: .reminder)
    let authorized: Bool
    if #available(iOS 17.0, *) {
      authorized = (status == .fullAccess || status == .writeOnly || status == .authorized)
    } else {
      authorized = (status == .authorized)
    }
    return [
      "ok": true,
      "authorized": authorized,
      "guidance": authorized ? "提醒事项权限已就绪" : "尚未授予提醒事项权限，请在 iOS「设置 -> 隐私与安全性 -> 提醒事项」中允许访问。",
    ]
  }

  /// Creates a reminder if EventKit reminders access is already authorized.
  public func createReminder(title: String, notes: String? = nil) -> [String: Any] {
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedTitle.isEmpty else {
      return ["ok": false, "errorCode": "invalid_title", "error": "提醒标题不能为空"]
    }
    let st = remindersStatus()
    guard (st["authorized"] as? Bool) == true else {
      return [
        "ok": false,
        "authorized": false,
        "errorCode": "reminders_unauthorized",
        "error": "未获得提醒事项写入权限",
        "guidance": st["guidance"] ?? "",
      ]
    }
    let store = EKEventStore()
    let reminder = EKReminder(eventStore: store)
    reminder.title = trimmedTitle
    reminder.notes = notes
    reminder.calendar = store.defaultCalendarForNewReminders()
    do {
      try store.save(reminder, commit: true)
      return ["ok": true, "reminderId": reminder.calendarItemIdentifier]
    } catch {
      return ["ok": false, "errorCode": "reminder_save_failed", "error": error.localizedDescription]
    }
  }
  #endif

  #if canImport(UserNotifications)
  /// Posts a local notification on a best-effort basis without blocking.
  public func postLocalNotification(title: String, body: String) {
    let content = UNMutableNotificationContent()
    content.title = title.isEmpty ? "GrassBag" : title
    content.body = body
    let req = UNNotificationRequest(
      identifier: "gb-phone-\(UUID().uuidString)",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
  }
  #endif

  /// Unified synchronous RPC handler for `IosRuntimeController` `/v1/phone-control`.
  public func handleRpcAction(action: String, params: [String: Any]) -> (status: Int, body: [String: Any]) {
    switch action {
    case "device_info":
      return (200, ["ok": true, "deviceInfo": deviceInfo()])

    case "clipboard_read":
      return (200, ["ok": true, "text": clipboardRead()])

    case "clipboard_write":
      let text = (params["text"] as? String) ?? ""
      clipboardWrite(text)
      return (200, ["ok": true])

    case "run_shortcut":
      let name = (params["name"] as? String) ?? ""
      let input = params["input"] as? String
      do {
        let url = try GbIosShortcutUrlBuilder.build(name: name, input: input)
        switch openUrlSynchronously(url, timeoutSeconds: 5.0) {
        case .completed(opened: true, _):
          return (200, ["ok": true, "url": url.absoluteString])
        case .completed(opened: false, let errMsg):
          return (400, ["ok": false, "errorCode": "shortcut_open_failed", "error": errMsg ?? "无法唤起快捷指令"])
        case .timedOut:
          return (504, ["ok": false, "errorCode": "shortcut_open_timeout", "error": "唤起快捷指令超时，请确认系统未弹窗阻塞后重试"])
        }
      } catch {
        return (400, ["ok": false, "errorCode": "invalid_shortcut_params", "error": "\(error)"])
      }

    case "open_deep_link":
      let rawUrl = (params["url"] as? String) ?? ""
      switch GbIosDeepLinkValidator.validate(rawUrl) {
      case .blocked(let code, let reason):
        return (403, ["ok": false, "errorCode": code, "error": reason])
      case .allowed(let url):
        switch openUrlSynchronously(url, timeoutSeconds: 5.0) {
        case .completed(opened: true, _):
          return (200, ["ok": true, "url": url.absoluteString])
        case .completed(opened: false, let errMsg):
          return (400, ["ok": false, "errorCode": "deep_link_open_failed", "error": errMsg ?? "无法打开链接"])
        case .timedOut:
          return (504, ["ok": false, "errorCode": "deep_link_open_timeout", "error": "打开链接超时，请确认目标应用响应正常后重试"])
        }
      }

    case "calendar_status":
      #if canImport(EventKit)
      return (200, calendarStatus())
      #else
      return (200, ["ok": false, "authorized": false, "canRead": false, "canWrite": false, "errorCode": "eventkit_unavailable"])
      #endif

    case "calendar_list":
      #if canImport(EventKit)
      let days = (params["days"] as? NSNumber)?.intValue ?? 7
      let res = listCalendarEvents(daysAhead: days)
      return ((res["ok"] as? Bool) == true ? 200 : 403, res)
      #else
      return (400, ["ok": false, "errorCode": "eventkit_unavailable"])
      #endif

    case "calendar_create":
      #if canImport(EventKit)
      let title = (params["title"] as? String) ?? ""
      let startIso = (params["startIso"] as? String) ?? ""
      let endIso = params["endIso"] as? String
      let notes = params["notes"] as? String
      let res = createCalendarEvent(title: title, startIso: startIso, endIso: endIso, notes: notes)
      return ((res["ok"] as? Bool) == true ? 200 : 400, res)
      #else
      return (400, ["ok": false, "errorCode": "eventkit_unavailable"])
      #endif

    case "reminders_status":
      #if canImport(EventKit)
      return (200, remindersStatus())
      #else
      return (200, ["ok": false, "authorized": false, "errorCode": "eventkit_unavailable"])
      #endif

    case "reminders_create":
      #if canImport(EventKit)
      let title = (params["title"] as? String) ?? ""
      let notes = params["notes"] as? String
      let res = createReminder(title: title, notes: notes)
      return ((res["ok"] as? Bool) == true ? 200 : 400, res)
      #else
      return (400, ["ok": false, "errorCode": "eventkit_unavailable"])
      #endif

    case "notify":
      #if canImport(UserNotifications)
      let title = (params["title"] as? String) ?? "GrassBag"
      let body = (params["body"] as? String) ?? ""
      postLocalNotification(title: title, body: body)
      return (200, ["ok": true])
      #else
      return (400, ["ok": false, "errorCode": "notifications_unavailable"])
      #endif

    default:
      return (400, ["ok": false, "errorCode": "unknown_action", "error": "未知的 iOS 原生操作：\(action)"])
    }
  }
}
#endif
