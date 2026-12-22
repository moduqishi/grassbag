import Darwin
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UIKit)
import CryptoKit
import Network
import UIKit
import UniformTypeIdentifiers

public protocol IosNativeOffloadDelegate: AnyObject {
  func offloadDeviceInfo() -> [String: Any]
  func offloadReadClipboard() -> String
  func offloadWriteClipboard(_ text: String)
  func offloadNotify(title: String, body: String)
  func offloadSpeakTts(_ text: String)
  func offloadOpenUrl(_ urlString: String) -> Bool
  func offloadShareText(_ text: String)
  func offloadVibrate()
  func offloadCurrentLocation() -> [String: Any]
}

public final class IosRuntimeController {
  public static let shared = IosRuntimeController()

  public var onEmitEvent: ((String, [String: Any]) -> Void)?
  public weak var offloadDelegate: IosNativeOffloadDelegate?

  private let stateLock = NSLock()
  private let engineLifecycleLock = NSRecursiveLock()
  private let workerQueue = DispatchQueue(label: "dev.grassbag.ios.runtime-worker", qos: .userInitiated, attributes: .concurrent)

  private let fm = FileManager.default
  private let runtimeRoot: URL
  private let cacheRoot: URL
  private let backupsDir: URL
  public let homeDir: URL
  public let workspaceDir: URL
  public let dshHomeDir: URL
  public let sharedDocumentsDir: URL
  public let sharedTmpDir: URL
  private let alpineRootfsDir: URL
  private let slotsDir: URL
  private let shimsDir: URL
  private let gbridgeDir: URL
  private let dnsResolvFile: URL
  private let rpcEnvFile: URL
  private let stateJsonFile: URL
  private let bootSentinelFile: URL

  private var rpcServer: IosLocalHttpServer?
  private let nativeRpcToken: String
  private var supervisorPort: UInt16 = 0
  private let supervisorToken: String

  private var pathMonitor: NWPathMonitor?
  private var isMeteredNetwork = false
  private var lastNetworkPathFingerprint: String? = nil
  private var lastWorkerNetworkNotifyAt: Date = .distantPast

  private var engineState: String = "stopped"
  private var engineRunning: Bool = false
  private var engineError: String?
  private var bootCrashGuardTripped: Bool = false
  private var postBootSentinelClearWorkItem: DispatchWorkItem?
  private var activeSlot: String = "slot-a"
  private var lkgSlot: String = "slot-a"
  private var canRollback: Bool = false
  private var dshPrevVersion: String = ""
  private var bridgePort: Int = 13180
  private var bridgeHttpUrl: String = "http://127.0.0.1:13180"
  private var dshWebUrl: String = ""
  private var localWebUiEnabled: Bool = false
  private var bridgeToken: String
  private var bridgeReady: Bool = false
  private var useSystemProxy: Bool = false
  private var customMirrorUrl: String = ""
  private var currentRebuildToken: String = ""
  private var installedToolkits: [String] = []
  private var toolkitInventoryComplete: Bool = false

  private var bootstrapActive: Bool = false
  private var bootstrapCancelled: Bool = false
  private var upgradeInstallActive: Bool = false
  private var activeDownloadTask: URLSessionDataTask?
  private var thermalReliefLevel: Int = 0
  private var lastGcRequestAt: Date = .distantPast
  private let ishBootLock = NSLock()
  private let createdAtUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
  private let homeSizeQueue = DispatchQueue(label: "dev.grassbag.ios.home-size", qos: .utility)
  private var homeSizeRefreshing: Bool = false
  private var cachedHomeSizeKb: Int?
  private var cachedHomeSizeAt: Date?
  private var bundledManifestLoaded: Bool = false
  private var cachedBundledManifest: [String: Any]?
  private var verifiedContainerExtracted: Bool = false
  private var verifiedExtractedSlots: Set<String> = []
  private var cachedSlotDshVersions: [String: String] = [:]
  private var cachedBridgeInfo: (version: String, sha256: String, state: String)?
  private var verifiedOverlayStampKey: String?
  private var lastWrittenRpcEnvText: String?
  private let supervisorReadyCondition = NSCondition()
  private var supervisorReadySignaled: Bool = false
  private let gbridgeReadyCondition = NSCondition()
  private var gbridgeReadySignalSeq: Int = 0
  private let loopbackSessionDelegate = LoopbackNoRedirectDelegate()
  private let loopbackSession: URLSession
  private static let homeSizeCacheTtlSeconds: TimeInterval = 30.0
  private static let semverStrictRegex = try! NSRegularExpression(
    pattern: "^(0|[1-9]\\d*)\\.(0|[1-9]\\d*)\\.(0|[1-9]\\d*)(?:-((?:0|[1-9]\\d*|\\d*[A-Za-z-][0-9A-Za-z-]*)(?:\\.(?:0|[1-9]\\d*|\\d*[A-Za-z-][0-9A-Za-z-]*))*))?$"
  )

  private final class BackgroundTaskBox {
    private let lock = NSLock()
    private var taskId: UIBackgroundTaskIdentifier = .invalid
    private var ended = false

    func assign(_ id: UIBackgroundTaskIdentifier) {
      var immediateEnd: UIBackgroundTaskIdentifier = .invalid
      lock.lock()
      if ended {
        immediateEnd = id
      } else {
        taskId = id
      }
      lock.unlock()
      if immediateEnd != .invalid {
        Self.endOnMain(immediateEnd)
      }
    }

    @discardableResult
    func takeForEnd() -> UIBackgroundTaskIdentifier {
      lock.lock()
      defer { lock.unlock() }
      guard !ended else { return .invalid }
      ended = true
      let id = taskId
      taskId = .invalid
      return id
    }

    func endOnce() {
      let id = takeForEnd()
      guard id != .invalid else { return }
      Self.endOnMain(id)
    }

    static func runOnMainSync<T>(_ block: () -> T) -> T {
      if Thread.isMainThread {
        return block()
      }
      return DispatchQueue.main.sync(execute: block)
    }

    private static func endOnMain(_ id: UIBackgroundTaskIdentifier) {
      if Thread.isMainThread {
        UIApplication.shared.endBackgroundTask(id)
      } else {
        DispatchQueue.main.async {
          UIApplication.shared.endBackgroundTask(id)
        }
      }
    }
  }

  private let backgroundGraceLock = NSLock()
  private var backgroundKeepAliveBox: BackgroundTaskBox?
  private var backgroundKeepAliveTimer: DispatchWorkItem?
  private static let backgroundGraceWindowSeconds: TimeInterval = 20.0
  private static let backupMaxEntryCount = 8192
  private static let backupMaxSingleFileBytes = 16 * 1024 * 1024
  private static let backupMaxTotalUncompressedBytes = 64 * 1024 * 1024
  private static let backupMaxEncryptedArchiveBytes = 96 * 1024 * 1024
  private static let allowedPersistedSlots: Set<String> = ["slot-a", "slot-b"]

  private var engineLogs: [String] = []
  private let maxLogLines = 320

  private struct IshJobEntry {
    var pid: Int32?
    var exited: Bool = false
    var pendingSignal: String?
  }

  private static let allowedRemoteUpgradeHosts: Set<String> = [
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
  ]

  // Active iSH job ID -> guest job entry for `/v1/ish/exec-stream` & `/v1/ish/kill`
  private let jobLock = NSLock()
  private var activeIshJobs: [String: IshJobEntry] = [:]

  private init() {
    let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
    let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!

    self.runtimeRoot = appSupport.appendingPathComponent("grassbag-runtime", isDirectory: true)
    self.cacheRoot = caches.appendingPathComponent("grassbag-ios-runtime-dl", isDirectory: true)
    self.backupsDir = docs.appendingPathComponent("GrassBagBackups", isDirectory: true)
    self.homeDir = runtimeRoot.appendingPathComponent("home", isDirectory: true)
    self.workspaceDir = homeDir.appendingPathComponent("workspace", isDirectory: true)
    self.dshHomeDir = homeDir.appendingPathComponent(".dsh", isDirectory: true)
    self.sharedDocumentsDir = docs.appendingPathComponent("workspace", isDirectory: true)
    self.sharedTmpDir = runtimeRoot.appendingPathComponent("tmp", isDirectory: true)
    self.alpineRootfsDir = runtimeRoot.appendingPathComponent("alpine-rootfs", isDirectory: true)
    self.slotsDir = runtimeRoot.appendingPathComponent("slots", isDirectory: true)
    self.shimsDir = runtimeRoot.appendingPathComponent("shims", isDirectory: true)
    self.gbridgeDir = runtimeRoot.appendingPathComponent("gbridge-current", isDirectory: true)
    self.dnsResolvFile = runtimeRoot.appendingPathComponent("resolv.conf", isDirectory: false)
    self.rpcEnvFile = runtimeRoot.appendingPathComponent("grassbag-rpc.env", isDirectory: false)
    self.stateJsonFile = runtimeRoot.appendingPathComponent("runtime-state.json", isDirectory: false)
    self.bootSentinelFile = runtimeRoot.appendingPathComponent(".engine-boot-sentinel.json", isDirectory: false)

    self.nativeRpcToken = Self.randomHexToken()
    self.supervisorToken = Self.randomHexToken()
    self.bridgeToken = Self.randomHexToken()

    let loopbackCfg = URLSessionConfiguration.ephemeral
    loopbackCfg.timeoutIntervalForRequest = 12.0
    loopbackCfg.timeoutIntervalForResource = 15.0
    loopbackCfg.httpMaximumConnectionsPerHost = 6
    loopbackCfg.connectionProxyDictionary = [:]
    self.loopbackSession = URLSession(
      configuration: loopbackCfg,
      delegate: loopbackSessionDelegate,
      delegateQueue: nil
    )

    for dir in [runtimeRoot, cacheRoot, backupsDir, homeDir, workspaceDir, dshHomeDir, sharedDocumentsDir, sharedTmpDir, slotsDir] {
      try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    var rv = URLResourceValues()
    rv.isExcludedFromBackup = true
    var mutableRuntimeRoot = runtimeRoot
    try? mutableRuntimeRoot.setResourceValues(rv)

    loadPersistedState()
    checkPreviousBootCrashSentinel()
    startNetworkMonitor()
    startNativeRpcServer()

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onAppWillEnterForeground),
      name: UIApplication.willEnterForegroundNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onAppDidEnterBackground),
      name: UIApplication.didEnterBackgroundNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onMemoryWarningNotification),
      name: UIApplication.didReceiveMemoryWarningNotification,
      object: nil
    )
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    endBackgroundKeepAliveWindow()
  }

  private static func randomHexToken(byteCount: Int = 24) -> String {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
    if status != errSecSuccess {
      var rng = SystemRandomNumberGenerator()
      for i in 0..<byteCount {
        bytes[i] = UInt8.random(in: 0...UInt8.max, using: &rng)
      }
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  private static func isValidSha256Hex(_ value: String) -> Bool {
    guard value.count == 64 else { return false }
    for u in value.unicodeScalars {
      let isDigit = (u.value >= 48 && u.value <= 57) // 0-9
      let isLowerHex = (u.value >= 97 && u.value <= 102) // a-f
      if !isDigit && !isLowerHex { return false }
    }
    return true
  }

  private static func isValidSemver(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 128,
          !value.contains(".."), !value.contains("/"), !value.contains("\\") else {
      return false
    }
    let range = NSRange(value.startIndex..<value.endIndex, in: value)
    return semverStrictRegex.firstMatch(in: value, options: [], range: range) != nil
  }

  private static func isValidApkPackageName(_ name: String) -> Bool {
    guard !name.isEmpty, name.count <= 128 else { return false }
    let scalars = Array(name.unicodeScalars)
    guard let first = scalars.first else { return false }
    let isFirstValid =
      (first.value >= 48 && first.value <= 57) || // 0-9
      (first.value >= 65 && first.value <= 90) || // A-Z
      (first.value >= 97 && first.value <= 122)   // a-z
    if !isFirstValid { return false }
    for u in scalars.dropFirst() {
      let ok =
        (u.value >= 48 && u.value <= 57) ||
        (u.value >= 65 && u.value <= 90) ||
        (u.value >= 97 && u.value <= 122) ||
        u == "." || u == "_" || u == "+" || u == "-"
      if !ok { return false }
    }
    return true
  }

  /// Directory-boundary-aware path prefix stripping.
  /// Returns `""` on exact match, relative suffix when `path` is strictly under `prefixDir/`, or `nil`.
  private static func stripPathPrefix(_ path: String, prefixDir: String) -> String? {
    return IosOffloadAndProxyHardening.stripPathPrefix(path, prefixDir: prefixDir)
  }

  internal static func resolveAllowedGuestPath(
    _ rawPath: String,
    homeDir: URL,
    sharedDocumentsDir: URL
  ) -> URL? {
    return IosOffloadAndProxyHardening.resolveAllowedGuestPath(
      rawPath,
      homeDir: homeDir,
      sharedDocumentsDir: sharedDocumentsDir
    )
  }

  internal static func mapPlainOffloadNodeArgs(
    _ args: [String],
    hostCwd: URL,
    homeDir: URL,
    sharedDocumentsDir: URL
  ) -> Result<[String], IosOffloadAndProxyHardening.PathAccessError> {
    return IosOffloadAndProxyHardening.mapPlainOffloadNodeArgs(
      args,
      hostCwd: hostCwd,
      homeDir: homeDir,
      sharedDocumentsDir: sharedDocumentsDir
    )
  }

  private func isAllowedRemoteUpgradeURL(_ url: URL, manifest: [String: Any]?) -> Bool {
    guard url.scheme?.lowercased() == "https",
          let host = url.host?.lowercased(),
          Self.allowedRemoteUpgradeHosts.contains(host) else {
      return false
    }
    if host == "github.com" {
      let repo = ((manifest?["githubRepo"] as? String) ?? "moduqishi/grassbag")
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        .lowercased()
      guard !repo.isEmpty else { return false }
      return url.path.lowercased().hasPrefix("/\(repo)/")
    }
    return true
  }

  private func replaceDirectoryAtomically(from stagedURL: URL, to destinationURL: URL) throws {
    let parent = destinationURL.deletingLastPathComponent()
    let backupURL = parent.appendingPathComponent(".\(destinationURL.lastPathComponent).bak.\(UUID().uuidString)")
    let hadOriginal = fm.fileExists(atPath: destinationURL.path)
    if hadOriginal {
      try fm.moveItem(at: destinationURL, to: backupURL)
    }
    do {
      try fm.moveItem(at: stagedURL, to: destinationURL)
    } catch {
      if hadOriginal && fm.fileExists(atPath: backupURL.path) {
        try? fm.moveItem(at: backupURL, to: destinationURL)
      }
      throw error
    }
    if hadOriginal {
      try? fm.removeItem(at: backupURL)
    }
    invalidateRuntimeInspectionCaches()
  }

  private func activeRpcPort() -> UInt16 {
    stateLock.lock()
    let srv = rpcServer
    stateLock.unlock()
    return srv?.port ?? 0
  }

  private func currentSupervisorPort() -> UInt16 {
    stateLock.lock()
    defer { stateLock.unlock() }
    return supervisorPort
  }

  private static func allocateFreeLoopbackPort() -> UInt16 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 { return 19481 }
    defer { Darwin.close(fd) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let ok = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
      }
    }
    if !ok { return 19481 }
    var bound = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let got = withUnsafeMutablePointer(to: &bound) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.getsockname(fd, sa, &len) == 0
      }
    }
    return got ? UInt16(bigEndian: bound.sin_port) : 19481
  }

  // MARK: - Persistence & Resource Bundle Discovery

  private static let bootCrashGuardMessage =
    "检测到上次本机引擎启动或初始化期间异常退出，已自动开启安全保护模式并跳过自动拉起。您可安全使用远程主机，或在「本机引擎」设置中手动重试启动。"

  private func checkPreviousBootCrashSentinel() {
    guard fm.fileExists(atPath: bootSentinelFile.path) else { return }
    try? fm.removeItem(at: bootSentinelFile)
    stateLock.lock()
    bootCrashGuardTripped = true
    engineState = "error"
    engineRunning = false
    bridgeReady = false
    engineError = Self.bootCrashGuardMessage
    stateLock.unlock()
    appendLog("[grassbag-ios] Boot Crash-Loop Guard 已熔断：上次本机引擎在就绪稳定前异常退出，本次跳过自动拉起以保护应用启动")
  }

  private func writeBootSentinel(slot: String, phase: String) {
    let payload: [String: Any] = [
      "phase": phase,
      "slot": slot,
      "startedAt": Date().timeIntervalSince1970,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
      try? data.write(to: bootSentinelFile, options: .atomic)
    }
  }

  private func clearBootSentinel() {
    stateLock.lock()
    let pending = postBootSentinelClearWorkItem
    postBootSentinelClearWorkItem = nil
    stateLock.unlock()
    pending?.cancel()
    if fm.fileExists(atPath: bootSentinelFile.path) {
      try? fm.removeItem(at: bootSentinelFile)
    }
  }

  private func schedulePostReadyBootSentinelClear(slot: String, delaySeconds: TimeInterval = 10.0) {
    writeBootSentinel(slot: slot, phase: "post_ready_stabilizing")
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.stateLock.lock()
      let stillRunning = self.engineRunning
      self.postBootSentinelClearWorkItem = nil
      self.stateLock.unlock()
      if stillRunning, self.fm.fileExists(atPath: self.bootSentinelFile.path) {
        try? self.fm.removeItem(at: self.bootSentinelFile)
      }
    }
    stateLock.lock()
    let prev = postBootSentinelClearWorkItem
    postBootSentinelClearWorkItem = item
    stateLock.unlock()
    prev?.cancel()
    workerQueue.asyncAfter(deadline: .now() + delaySeconds, execute: item)
  }

  private static func sanitizePersistedSlot(_ raw: String?, fallback: String = "slot-a") -> String {
    let safeFallback = allowedPersistedSlots.contains(fallback) ? fallback : "slot-a"
    guard let candidate = raw, allowedPersistedSlots.contains(candidate) else {
      return safeFallback
    }
    return candidate
  }

  private static func sanitizePersistedCustomMirrorUrl(_ raw: String?) -> String {
    guard let raw = raw else { return "" }
    switch IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl(raw) {
    case let .success(normalized):
      return normalized
    case .failure:
      return ""
    }
  }

  private func loadPersistedState() {
    guard let data = try? Data(contentsOf: stateJsonFile),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
      return
    }
    let sanitizedActiveSlot = Self.sanitizePersistedSlot(obj["activeSlot"] as? String, fallback: "slot-a")
    activeSlot = sanitizedActiveSlot
    lkgSlot = Self.sanitizePersistedSlot(obj["lkgSlot"] as? String, fallback: sanitizedActiveSlot)
    canRollback = (obj["canRollback"] as? Bool) ?? false
    dshPrevVersion = (obj["dshPrevVersion"] as? String) ?? ""
    customMirrorUrl = Self.sanitizePersistedCustomMirrorUrl(obj["customMirrorUrl"] as? String)
    useSystemProxy = (obj["useSystemProxy"] as? Bool) ?? false
    if let savedToken = obj["bridgeToken"] as? String, savedToken.count >= 24 {
      bridgeToken = savedToken
    }
    if let tk = obj["installedToolkits"] as? [String] {
      installedToolkits = tk
      toolkitInventoryComplete = true
    }
  }

  private func savePersistedState() {
    let payload: [String: Any] = [
      "activeSlot": activeSlot,
      "lkgSlot": lkgSlot,
      "canRollback": canRollback,
      "dshPrevVersion": dshPrevVersion,
      "customMirrorUrl": customMirrorUrl,
      "useSystemProxy": useSystemProxy,
      "bridgeToken": bridgeToken,
      "installedToolkits": installedToolkits,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
      try? data.write(to: stateJsonFile, options: .atomic)
    }
  }

  private func runtimeResourceBundle() -> Bundle? {
    let podBundle = Bundle(for: IosRuntimeController.self)
    if let url = podBundle.url(forResource: "GrassBagIosRuntime", withExtension: "bundle"),
       let b = Bundle(url: url) {
      return b
    }
    if let url = Bundle.main.url(forResource: "GrassBagIosRuntime", withExtension: "bundle"),
       let b = Bundle(url: url) {
      return b
    }
    if let fwDir = Bundle.main.privateFrameworksPath {
      let candidate = URL(fileURLWithPath: fwDir)
        .appendingPathComponent("GrassBagIosContainer.framework/GrassBagIosRuntime.bundle")
      if let b = Bundle(url: candidate) { return b }
    }
    return podBundle
  }

  private func bundledAssetURL(_ filename: String) -> URL? {
    if let bundle = runtimeResourceBundle() {
      let direct = bundle.bundleURL.appendingPathComponent(filename)
      if fm.fileExists(atPath: direct.path) { return direct }
      let nested = bundle.bundleURL.appendingPathComponent("runtime/\(filename)")
      if fm.fileExists(atPath: nested.path) { return nested }
    }
    let mainNested = Bundle.main.bundleURL.appendingPathComponent("GrassBagIosRuntime.bundle/\(filename)")
    if fm.fileExists(atPath: mainNested.path) { return mainNested }
    let mainRuntimeNested = Bundle.main.bundleURL.appendingPathComponent("GrassBagIosRuntime.bundle/runtime/\(filename)")
    if fm.fileExists(atPath: mainRuntimeNested.path) { return mainRuntimeNested }
    return nil
  }

  private func loadBundledManifest() -> [String: Any]? {
    stateLock.lock()
    if bundledManifestLoaded {
      let cached = cachedBundledManifest
      stateLock.unlock()
      return cached
    }
    stateLock.unlock()
    let loaded: [String: Any]?
    if let url = bundledAssetURL("runtime-manifest.json"),
       let data = try? Data(contentsOf: url),
       let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      loaded = json
    } else {
      loaded = nil
    }
    stateLock.lock()
    bundledManifestLoaded = true
    cachedBundledManifest = loaded
    stateLock.unlock()
    return loaded
  }

  private static func adaptiveProbeBackoffSeconds(attempt: Int) -> TimeInterval {
    switch attempt {
    case ...0: return 0.025
    case 1: return 0.050
    case 2: return 0.075
    case 3: return 0.100
    case 4: return 0.150
    case 5: return 0.200
    case 6: return 0.275
    default: return 0.350
    }
  }

  private func logBootTiming(stage: String, stageStart: TimeInterval, bootStart: TimeInterval, extra: String = "") {
    let now = ProcessInfo.processInfo.systemUptime
    let stageMs = max(0, Int(((now - stageStart) * 1000.0).rounded()))
    let totalMs = max(0, Int(((now - bootStart) * 1000.0).rounded()))
    let suffix = extra.isEmpty ? "" : " \(extra)"
    appendLog("[boot-timing] stage=\(stage) ms=\(stageMs) total_ms=\(totalMs)\(suffix)")
  }

  private static let ishDisabledMessage = "当前版本为轻量化模式（已默认关闭 iSH），如需终端命令请连接远程主机"

  private var isIshAvailable: Bool {
    GbIshBridge.shared.isAvailable
  }

  private var currentExecutorMode: String {
    isIshAvailable ? "ish+nodemobile" : "nodemobile-only"
  }

  private func hasBundledHeavyPayloads(manifest: [String: Any]?) -> Bool {
    guard let arts = manifest?["artifacts"] as? [String: Any],
          let engObj = arts["engineInit"] as? [String: Any] else {
      return false
    }
    let engFile = (engObj["filename"] as? String) ?? "ios-engine-init.gbag"
    guard bundledAssetURL(engFile) != nil else { return false }
    guard isIshAvailable else { return true }
    guard let baseObj = arts["baseRootfs"] as? [String: Any] else {
      return false
    }
    let baseFile = (baseObj["filename"] as? String) ?? "ios-alpine-arm64.gbag"
    return bundledAssetURL(baseFile) != nil
  }

  // MARK: - Network Monitor & Foreground Health

  private func startNetworkMonitor() {
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      guard let self else { return }
      let metered = path.isExpensive || path.isConstrained
      let ifaceSummary = [
        path.usesInterfaceType(.wifi) ? "wifi" : "",
        path.usesInterfaceType(.cellular) ? "cell" : "",
        path.usesInterfaceType(.wiredEthernet) ? "wired" : "",
        path.usesInterfaceType(.other) ? "other" : "",
      ].filter { !$0.isEmpty }.joined(separator: ",")
      let proxyInfo = self.currentEffectiveProxyInfo()
      let fingerprint = "\(path.status)|\(ifaceSummary)|m=\(metered)|v4=\(path.supportsIPv4)|v6=\(path.supportsIPv6)|p=\(proxyInfo.proxyUrl)"

      self.stateLock.lock()
      let meteredChanged = (metered != self.isMeteredNetwork)
      self.isMeteredNetwork = metered
      let prevFingerprint = self.lastNetworkPathFingerprint
      self.lastNetworkPathFingerprint = fingerprint
      let pathChanged = (prevFingerprint != nil && prevFingerprint != fingerprint)
      self.stateLock.unlock()

      if GbIshBridge.shared.isBooted {
        GbIshBridge.shared.refreshSystemDns()
      }
      if pathChanged {
        self.notifyWorkerNetworkChanged(reason: "network_path_changed")
      }
      if meteredChanged || pathChanged {
        self.emit("network_changed", [:])
      }
    }
    monitor.start(queue: DispatchQueue(label: "dev.grassbag.ios.net-monitor", qos: .utility))
    self.pathMonitor = monitor
  }

  private func currentEffectiveProxyInfo() -> (proxyUrl: String, noProxy: String) {
    stateLock.lock()
    let proxyEnabled = useSystemProxy
    stateLock.unlock()
    if !proxyEnabled {
      return ("", Self.buildNoProxyList(nil))
    }
    return resolveSystemProxyInfo()
  }

  private func notifyWorkerNetworkChanged(reason: String, force: Bool = false) {
    stateLock.lock()
    let running = engineRunning
    let now = Date()
    let withinDebounce = !force && now.timeIntervalSince(lastWorkerNetworkNotifyAt) < 0.4
    if running && !withinDebounce {
      lastWorkerNetworkNotifyAt = now
    }
    stateLock.unlock()
    guard running, !withinDebounce, GbNodeMobileBridge.shared.isStarted, currentSupervisorPort() > 0 else {
      return
    }
    let proxyInfo = currentEffectiveProxyInfo()
    workerQueue.async { [weak self] in
      guard let self else { return }
      _ = self.callSupervisor(
        method: "POST",
        path: "/v1/worker/network-changed",
        body: [
          "reason": reason,
          "proxyUrl": proxyInfo.proxyUrl,
          "noProxy": proxyInfo.noProxy,
        ],
        timeoutSec: 3.0
      )
    }
  }

  private func endBackgroundKeepAliveWindow(onlyIfMatching expectedBox: BackgroundTaskBox? = nil) {
    let boxToEnd: BackgroundTaskBox?
    let timerToCancel: DispatchWorkItem?
    backgroundGraceLock.lock()
    if let expectedBox, backgroundKeepAliveBox !== expectedBox {
      backgroundGraceLock.unlock()
      return
    }
    boxToEnd = backgroundKeepAliveBox
    backgroundKeepAliveBox = nil
    timerToCancel = backgroundKeepAliveTimer
    backgroundKeepAliveTimer = nil
    backgroundGraceLock.unlock()
    timerToCancel?.cancel()
    boxToEnd?.endOnce()
  }

  @objc private func onAppDidEnterBackground() {
    stateLock.lock()
    let isEngineHealthyRunning = engineRunning
    let hasActiveRuntimeWork = engineRunning || bootstrapActive || upgradeInstallActive || activeDownloadTask != nil
    stateLock.unlock()
    if isEngineHealthyRunning {
      clearBootSentinel()
    }
    jobLock.lock()
    let hasActiveJobs = !activeIshJobs.isEmpty
    jobLock.unlock()

    guard hasActiveRuntimeWork || hasActiveJobs else {
      endBackgroundKeepAliveWindow()
      return
    }

    let box = BackgroundTaskBox()
    let timer = DispatchWorkItem { [weak self, weak box] in
      guard let box else { return }
      box.endOnce()
      self?.endBackgroundKeepAliveWindow(onlyIfMatching: box)
    }

    let oldBox: BackgroundTaskBox?
    let oldTimer: DispatchWorkItem?
    backgroundGraceLock.lock()
    oldBox = backgroundKeepAliveBox
    oldTimer = backgroundKeepAliveTimer
    backgroundKeepAliveBox = box
    backgroundKeepAliveTimer = timer
    backgroundGraceLock.unlock()
    oldTimer?.cancel()
    oldBox?.endOnce()

    BackgroundTaskBox.runOnMainSync {
      let id = UIApplication.shared.beginBackgroundTask(withName: "GrassBagIosBackgroundGraceWindow") { [weak self] in
        box.endOnce()
        self?.endBackgroundKeepAliveWindow(onlyIfMatching: box)
      }
      box.assign(id)
    }
    workerQueue.asyncAfter(deadline: .now() + Self.backgroundGraceWindowSeconds, execute: timer)
  }

  @objc private func onAppWillEnterForeground() {
    endBackgroundKeepAliveWindow()
    if GbIshBridge.shared.isBooted {
      GbIshBridge.shared.refreshSystemDns()
    }
    stateLock.lock()
    let wasRunning = engineRunning
    stateLock.unlock()
    if wasRunning {
      workerQueue.async { [weak self] in
        guard let self else { return }
        _ = self.ensureLocalEngineHealthy(trigger: "foreground", allowRestart: true)
        // iOS silently reclaims background TCP/TLS sockets (NECP) without triggering NWPathMonitor;
        // purge idle Undici / http(s).globalAgent sockets immediately on foreground resume.
        self.notifyWorkerNetworkChanged(reason: "foreground_resume", force: true)
      }
    }
  }

  @objc private func onMemoryWarningNotification() {
    handleMemoryPressure()
  }

  public func handleMemoryPressure() {
    let shouldNotify: Bool
    stateLock.lock()
    let now = Date()
    if now.timeIntervalSince(lastGcRequestAt) >= 2.0 {
      lastGcRequestAt = now
      shouldNotify = true
    } else {
      shouldNotify = false
    }
    stateLock.unlock()

    guard shouldNotify else { return }
    appendLog("[grassbag-ios] 收到系统内存压力警告，正在请求 NodeMobile Supervisor 执行 GC 回收")
    workerQueue.async { [weak self] in
      guard let self else { return }
      guard GbNodeMobileBridge.shared.isStarted && self.currentSupervisorPort() > 0 else { return }
      _ = self.callSupervisor(
        method: "POST",
        path: "/v1/worker/gc",
        body: ["reason": "memory_pressure"],
        timeoutSec: 4.0
      )
    }
  }

  public func setThermalReliefLevel(_ level: Int) {
    let clamped = max(0, min(3, level))
    stateLock.lock()
    let prev = thermalReliefLevel
    thermalReliefLevel = clamped
    stateLock.unlock()
    if prev != clamped {
      appendLog("[grassbag-ios] 温控降载等级已切换：\(prev) -> \(clamped)")
      workerQueue.async { [weak self] in
        guard let self else { return }
        guard GbNodeMobileBridge.shared.isStarted && self.currentSupervisorPort() > 0 else { return }
        _ = self.callSupervisor(
          method: "POST",
          path: "/v1/worker/thermal",
          body: ["level": clamped],
          timeoutSec: 3.0
        )
      }
    }
    if clamped >= 2 {
      handleMemoryPressure()
    }
  }

  private func emit(_ type: String, _ data: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      self?.onEmitEvent?(type, data)
    }
  }

  private func appendLog(_ line: String) {
    let trimmed = line.trimmingCharacters(in: .newlines)
    if trimmed.isEmpty { return }
    stateLock.lock()
    engineLogs.append(trimmed)
    if engineLogs.count > maxLogLines {
      engineLogs.removeFirst(engineLogs.count - maxLogLines)
    }
    stateLock.unlock()
    emit("engine_log", ["line": trimmed])
  }

  // MARK: - Status Inspection

  private func isContainerExtracted() -> Bool {
    if !isIshAvailable {
      return true
    }
    stateLock.lock()
    let cachedOk = verifiedContainerExtracted
    stateLock.unlock()
    if cachedOk {
      return true
    }
    let dataDir = alpineRootfsDir.appendingPathComponent("data")
    let metaDb = alpineRootfsDir.appendingPathComponent("meta.db")
    let ok = fm.fileExists(atPath: dataDir.path) && fm.fileExists(atPath: metaDb.path)
    if ok {
      stateLock.lock()
      verifiedContainerExtracted = true
      stateLock.unlock()
    }
    return ok
  }

  private func slotDirectory(_ slot: String) -> URL {
    slotsDir.appendingPathComponent(slot, isDirectory: true)
  }

  private func isSlotExtracted(_ slot: String) -> Bool {
    stateLock.lock()
    let cachedOk = verifiedExtractedSlots.contains(slot)
    stateLock.unlock()
    if cachedOk {
      return true
    }
    let binJs = slotDirectory(slot).appendingPathComponent("node_modules/@deepseek-ai/dsh/lib/bin.js")
    let ok = fm.fileExists(atPath: binJs.path)
    if ok {
      stateLock.lock()
      verifiedExtractedSlots.insert(slot)
      stateLock.unlock()
    }
    return ok
  }

  private func readInstalledDshPackageInfo(at slotRoot: URL) -> (name: String, version: String, hasBin: Bool)? {
    let dshDir = slotRoot.appendingPathComponent("node_modules/@deepseek-ai/dsh", isDirectory: true)
    let pkg = dshDir.appendingPathComponent("package.json")
    guard let data = try? Data(contentsOf: pkg),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let name = obj["name"] as? String, !name.isEmpty,
          let ver = obj["version"] as? String, !ver.isEmpty else {
      return nil
    }
    let binJs = dshDir.appendingPathComponent("lib/bin.js")
    var isDir: ObjCBool = false
    let hasBin = fm.fileExists(atPath: binJs.path, isDirectory: &isDir) && !isDir.boolValue
    return (name: name, version: ver, hasBin: hasBin)
  }

  private func readInstalledDshVersion(at slotRoot: URL) -> String? {
    return readInstalledDshPackageInfo(at: slotRoot)?.version
  }

  private func readInstalledDshVersion(slot: String) -> String? {
    stateLock.lock()
    if let cached = cachedSlotDshVersions[slot] {
      stateLock.unlock()
      return cached
    }
    stateLock.unlock()
    let ver = readInstalledDshVersion(at: slotDirectory(slot))
    if let ver {
      stateLock.lock()
      cachedSlotDshVersions[slot] = ver
      stateLock.unlock()
    }
    return ver
  }

  private func readInstalledBridgeInfo() -> (version: String, sha256: String, state: String) {
    stateLock.lock()
    if let cached = cachedBridgeInfo {
      stateLock.unlock()
      return cached
    }
    stateLock.unlock()
    let pkg = gbridgeDir.appendingPathComponent("package.json")
    let stamp = gbridgeDir.appendingPathComponent(".gbridge-sha256")
    let manifest = loadBundledManifest()
    let bundledSha = ((manifest?["artifacts"] as? [String: Any])?["gbridge"] as? [String: Any])?["sha256"] as? String ?? ""
    guard let data = try? Data(contentsOf: pkg),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let ver = obj["version"] as? String, !ver.isEmpty else {
      return ("", "", "missing")
    }
    let installedSha = ((try? String(contentsOf: stamp, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let state: String
    if installedSha.isEmpty || bundledSha.isEmpty {
      state = "unknown"
    } else if installedSha == bundledSha {
      state = "bundled"
    } else {
      state = "different"
    }
    let info = (ver, installedSha, state)
    stateLock.lock()
    cachedBridgeInfo = info
    stateLock.unlock()
    return info
  }

  private func invalidateRuntimeInspectionCaches() {
    stateLock.lock()
    verifiedContainerExtracted = false
    verifiedExtractedSlots.removeAll()
    cachedSlotDshVersions.removeAll()
    cachedBridgeInfo = nil
    verifiedOverlayStampKey = nil
    stateLock.unlock()
  }

  private func invalidateHomeSizeCache() {
    stateLock.lock()
    cachedHomeSizeKb = nil
    cachedHomeSizeAt = nil
    stateLock.unlock()
    invalidateRuntimeInspectionCaches()
  }

  private func isColdBootWindow() -> Bool {
    (ProcessInfo.processInfo.systemUptime - createdAtUptime) < 8.0
  }

  private func refreshHomeSizeAsyncIfStale() {
    let now = Date()
    stateLock.lock()
    let isFresh = cachedHomeSizeKb != nil &&
      cachedHomeSizeAt != nil &&
      now.timeIntervalSince(cachedHomeSizeAt!) < Self.homeSizeCacheTtlSeconds
    if isFresh || homeSizeRefreshing {
      stateLock.unlock()
      return
    }
    homeSizeRefreshing = true
    stateLock.unlock()

    let delay: TimeInterval = isColdBootWindow() ? 5.0 : 0.0
    homeSizeQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self else { return }
      defer {
        self.stateLock.lock()
        self.homeSizeRefreshing = false
        self.stateLock.unlock()
      }
      guard let enumerator = self.fm.enumerator(
        at: self.homeDir,
        includingPropertiesForKeys: [.fileSizeKey],
        options: [.skipsHiddenFiles]
      ) else {
        return
      }
      var bytes: Int64 = 0
      var count = 0
      for case let fileURL as URL in enumerator {
        count += 1
        if count > 4000 { break }
        if let sz = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
          bytes += Int64(sz)
        }
      }
      let kb = Int(bytes / 1024)
      self.stateLock.lock()
      self.cachedHomeSizeKb = kb
      self.cachedHomeSizeAt = Date()
      self.stateLock.unlock()
    }
  }

  private func calculateHomeSizeKb(forceRefresh: Bool = false) -> Int {
    if !forceRefresh {
      stateLock.lock()
      let cached = cachedHomeSizeKb
      stateLock.unlock()
      // Never block cold boot / `getStatus()` / `emitRuntimeState()` on a 4,000-file directory walk!
      refreshHomeSizeAsyncIfStale()
      return cached ?? 0
    }
    guard let enumerator = fm.enumerator(at: homeDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
      return 0
    }
    var bytes: Int64 = 0
    var count = 0
    for case let fileURL as URL in enumerator {
      count += 1
      if count > 4000 { break }
      if let sz = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
        bytes += Int64(sz)
      }
    }
    let kb = Int(bytes / 1024)
    stateLock.lock()
    cachedHomeSizeKb = kb
    cachedHomeSizeAt = Date()
    stateLock.unlock()
    return kb
  }

  private func computeDownloadEstimate(manifest: [String: Any]?, slotOk: Bool = false) -> (total: Int64, remaining: Int64, hasPartial: Bool) {
    guard let arts = manifest?["artifacts"] as? [String: Any] else {
      return (0, 0, false)
    }
    var total: Int64 = 0
    var remaining: Int64 = 0
    var hasPartial = false

    let keys: [String]
    if isIshAvailable {
      keys = slotOk ? ["baseRootfs"] : ["baseRootfs", "engineInit"]
    } else {
      keys = slotOk ? [] : ["engineInit"]
    }
    for key in keys {
      guard let item = arts[key] as? [String: Any] else { continue }
      let filename = (item["filename"] as? String) ?? ""
      let expectedBytes = (item["bytes"] as? NSNumber)?.int64Value ?? 0
      if expectedBytes <= 0 || filename.isEmpty { continue }
      total += expectedBytes

      let finalCache = cacheRoot.appendingPathComponent(filename)
      let partCache = cacheRoot.appendingPathComponent("\(filename).part")
      if fm.fileExists(atPath: finalCache.path),
         let sz = (try? fm.attributesOfItem(atPath: finalCache.path)[.size] as? NSNumber)?.int64Value,
         sz == expectedBytes {
        hasPartial = true
      } else if fm.fileExists(atPath: partCache.path),
                let sz = (try? fm.attributesOfItem(atPath: partCache.path)[.size] as? NSNumber)?.int64Value,
                sz > 0 {
        hasPartial = true
        remaining += max(0, expectedBytes - sz)
      } else {
        remaining += expectedBytes
      }
    }
    return (total, remaining, hasPartial && remaining < total)
  }

  public func getStatus(forRebuild: Bool = false) -> [String: Any] {
    let manifest = loadBundledManifest()
    let hasBundled = manifest != nil
    let hasPayloads = hasBundledHeavyPayloads(manifest: manifest)
    let containerOk = isContainerExtracted()
    stateLock.lock()
    let curSlot = activeSlot
    if forRebuild && currentRebuildToken.isEmpty {
      currentRebuildToken = Self.randomHexToken(byteCount: 32)
    }
    let rebuildTok = forRebuild ? currentRebuildToken : ""
    let st = engineState
    let running = engineRunning
    let err = engineError
    let lkg = lkgSlot
    let rollback = canRollback && isSlotExtracted(lkgSlot) && lkgSlot != activeSlot
    let prevVer = dshPrevVersion
    let mirror = customMirrorUrl
    let bootBusy = bootstrapActive
    let metered = isMeteredNetwork
    let httpUrl = bridgeHttpUrl
    let webUrl = dshWebUrl
    let bTok = bridgeToken
    let bReady = bridgeReady
    let proxyOn = useSystemProxy
    let toolkits = installedToolkits
    let tkComplete = toolkitInventoryComplete
    let thermalLevel = thermalReliefLevel
    let webUiEnabled = localWebUiEnabled
    let crashGuardTripped = bootCrashGuardTripped
    stateLock.unlock()

    let slotOk = isSlotExtracted(curSlot)
    let initDone = containerOk && slotOk
    let bootstrapDshVer = (manifest?["dshVersion"] as? String) ?? "0.3.0-rc.2"
    let installedDshVer = readInstalledDshVersion(slot: curSlot) ?? bootstrapDshVer
    let bundledBridgeVer = (manifest?["bridgeVersion"] as? String) ?? "0.2.2"
    let bridgeInfo = readInstalledBridgeInfo()
    let containerVer = isIshAvailable
      ? ((manifest?["containerVersion"] as? String) ?? "Alpine 3.21 aarch64 (iSH) · NodeMobile 24")
      : "NodeMobile 24 (轻量模式)"
    let releaseTag = (manifest?["runtimeTag"] as? String) ?? "ios-runtime-arm64-r2"

    let dl = hasPayloads ? (Int64(0), Int64(0), false) : computeDownloadEstimate(manifest: manifest, slotOk: forRebuild ? false : slotOk)
    let effectiveTotal = (!initDone || forRebuild) ? dl.0 : 0
    let effectiveRemaining = (!initDone || forRebuild) ? dl.1 : 0
    let effectiveBundledOnly = hasPayloads || effectiveTotal == 0
    let effectiveDelivery: String
    if effectiveBundledOnly {
      effectiveDelivery = "bundled"
    } else if effectiveRemaining == 0 {
      effectiveDelivery = "verified-cache"
    } else {
      effectiveDelivery = "remote"
    }
    let effectiveMetered = (effectiveDelivery == "remote") ? metered : false
    let osMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    // Report eligibility in the existing status snapshot, independent of
    // process health. An installed slot may still start without a manifest;
    // the manifest is required for a fresh install or an explicit rebuild.
    let runtimeHost = GbNodeMobileBridge.shared
    let setupState = runtimeHost.unsupportedCode
      ?? (manifest == nil && (!initDone || forRebuild) ? "manifest_missing" : "available")

    var map: [String: Any] = [
      "localSetupState": setupState,
      "minimumLocalOsMajor": runtimeHost.minimumOSMajor,
      "initialized": initDone,
      "containerExtracted": containerOk,
      "slotExtracted": slotOk,
      "engineState": st,
      "engineRunning": running,
      "activeSlot": curSlot,
      "lkgSlot": lkg,
      "canRollback": rollback,
      "dshVersion": installedDshVer,
      "dshBootstrapVersion": bootstrapDshVer,
      "dshPrevVersion": prevVer,
      "bridgeVersion": bundledBridgeVer,
      "localBridgeState": bridgeInfo.state,
      "localBridgeInstalledVersion": bridgeInfo.version,
      "localBridgeArchiveSha256": bridgeInfo.sha256,
      "containerVersion": containerVer,
      "executorMode": currentExecutorMode,
      "configuredExecutorMode": currentExecutorMode,
      "ishAvailable": isIshAvailable,
      "hasTawcroot": false,
      "hasProot": false,
      "hasBundledAssets": hasBundled,
      "hasBundledRuntimePayloads": forRebuild ? effectiveBundledOnly : hasPayloads,
      "runtimeDelivery": effectiveDelivery,
      "runtimeReleaseTag": releaseTag,
      "rebuildToken": rebuildTok,
      "runtimeTotalBytes": effectiveTotal,
      "runtimeDownloadBytes": effectiveRemaining,
      "hasPartialDownload": effectiveRemaining < effectiveTotal,
      "isMeteredNetwork": effectiveMetered,
      "customRuntimeMirrorUrl": mirror,
      "bootstrapActive": bootBusy,
      "homePath": homeDir.path,
      "homeSizeKb": calculateHomeSizeKb(),
      "bridgeSocketPath": "",
      "bridgeHttpUrl": httpUrl,
      "dshWebUrl": webUrl,
      "bridgeToken": bTok,
      "phoneSocketPath": "",
      "droidSocketPath": "",
      "udsReady": false,
      "bridgeReady": bReady,
      "sdcardMounted": false,
      "useSystemProxy": proxyOn,
      "installedToolkits": toolkits,
      "toolkitInventoryComplete": tkComplete,
      "deviceAbi": "arm64",
      "sdkInt": osMajor,
      "thermalReliefLevel": thermalLevel,
      "localWebUiEnabled": webUiEnabled,
      "bootCrashGuardTripped": crashGuardTripped,
    ]
    if let e = err, !e.isEmpty {
      map["engineError"] = e
    }
    return map
  }

  private func emitRuntimeState() {
    let snap = getStatus()
    emit("runtime.state", snap)
  }

  // MARK: - Bootstrap, Resumable Download & SHA-256 Verification

  private func withBackgroundTask<T>(name: String, _ work: () throws -> T) rethrows -> T {
    let box = BackgroundTaskBox()
    BackgroundTaskBox.runOnMainSync {
      let id = UIApplication.shared.beginBackgroundTask(withName: name) {
        box.endOnce()
      }
      box.assign(id)
    }
    defer {
      box.endOnce()
    }
    return try work()
  }

  private func syncBundledOverlaysIfNeeded(manifest: [String: Any]?) throws {
    engineLifecycleLock.lock()
    defer { engineLifecycleLock.unlock() }
    let arts = manifest?["artifacts"] as? [String: Any]
    let shimsExpectedSha = (((arts?["shims"] as? [String: Any])?["sha256"] as? String) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let bridgeExpectedSha = (((arts?["gbridge"] as? [String: Any])?["sha256"] as? String) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let combinedStampKey = "\(shimsExpectedSha)|\(bridgeExpectedSha)"

    // Fast-path: if this process already verified matching overlay stamps and key entrypoints exist,
    // skip redundant `.shims-sha256` / `.gbridge-sha256` reads and bundle lookups.
    stateLock.lock()
    let alreadyVerifiedKey = verifiedOverlayStampKey
    stateLock.unlock()
    if alreadyVerifiedKey == combinedStampKey,
       fm.fileExists(atPath: shimsDir.appendingPathComponent("ios-node-supervisor.mjs").path),
       fm.fileExists(atPath: gbridgeDir.appendingPathComponent("lib/index.js").path) {
      return
    }

    if let shimsUrl = bundledAssetURL("ios-shims.gbag") {
      let expectedSha = shimsExpectedSha
      let stampUrl = shimsDir.appendingPathComponent(".shims-sha256")
      let curSha = ((try? String(contentsOf: stampUrl, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !fm.fileExists(atPath: shimsDir.appendingPathComponent("ios-node-supervisor.mjs").path) ||
         (!expectedSha.isEmpty && curSha != expectedSha) {
        let stage = runtimeRoot.appendingPathComponent("shims.stage.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: stage) }
        try IosTarGzExtractor.extractTarGz(from: shimsUrl, to: stage, expectedSha256: expectedSha.isEmpty ? nil : expectedSha)
        if !expectedSha.isEmpty {
          try expectedSha.write(to: stage.appendingPathComponent(".shims-sha256"), atomically: true, encoding: .utf8)
        }
        try replaceDirectoryAtomically(from: stage, to: shimsDir)
      }
    }

    if let bridgeUrl = bundledAssetURL("gbridge.gbag") {
      let expectedSha = bridgeExpectedSha
      let stampUrl = gbridgeDir.appendingPathComponent(".gbridge-sha256")
      let curSha = ((try? String(contentsOf: stampUrl, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !fm.fileExists(atPath: gbridgeDir.appendingPathComponent("lib/index.js").path) ||
         (!expectedSha.isEmpty && curSha != expectedSha) {
        let stage = runtimeRoot.appendingPathComponent("gbridge.stage.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: stage) }
        try IosTarGzExtractor.extractTarGz(from: bridgeUrl, to: stage, expectedSha256: expectedSha.isEmpty ? nil : expectedSha)
        if !expectedSha.isEmpty {
          try expectedSha.write(to: stage.appendingPathComponent(".gbridge-sha256"), atomically: true, encoding: .utf8)
        }
        try replaceDirectoryAtomically(from: stage, to: gbridgeDir)
      }
    }

    stateLock.lock()
    verifiedOverlayStampKey = combinedStampKey
    stateLock.unlock()
  }

  private func availableDiskBytes(for url: URL) -> Int64? {
    if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
       let cap = vals.volumeAvailableCapacityForImportantUsage,
       cap > 0 {
      return cap
    }
    if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
       let cap = vals.volumeAvailableCapacity,
       cap > 0 {
      return Int64(cap)
    }
    return nil
  }

  private func candidateUrlsForArtifact(item: [String: Any], manifest: [String: Any]) -> [URL] {
    stateLock.lock()
    let custom = customMirrorUrl
    stateLock.unlock()
    return IosRuntimeDownloadPolicy.candidateUrlsForArtifact(
      item: item,
      manifest: manifest,
      customMirrorUrl: custom
    )
  }

  private func acquireArtifactArchive(
    key: String,
    label: String,
    manifest: [String: Any],
    pctStart: Int,
    pctEnd: Int
  ) throws -> URL {
    guard let arts = manifest["artifacts"] as? [String: Any],
          let item = arts[key] as? [String: Any],
          let filename = item["filename"] as? String, !filename.isEmpty else {
      throw IosArchiveError.fileNotFound(key)
    }
    let releaseTag = ((manifest["runtimeTag"] as? String) ?? "ios-runtime-arm64-r2")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let expectedSha = ((item["sha256"] as? String) ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let expectedBytes = (item["bytes"] as? NSNumber)?.int64Value ?? 0

    if let bundled = bundledAssetURL(filename) {
      emit("runtime_progress", [
        "percent": pctStart,
        "message": "正在校验内置 \(label)…",
        "stage": "verify_\(key)",
        "canCancel": false,
      ])
      if !expectedSha.isEmpty {
        guard Self.isValidSha256Hex(expectedSha) else {
          throw IosArchiveError.decompressionFailed("运行时清单中 \(label) 的 SHA-256 格式无效")
        }
        let got = try IosTarGzExtractor.sha256Hex(of: bundled)
        if got != expectedSha {
          throw IosArchiveError.sha256Mismatch(expected: expectedSha, actual: got)
        }
      }
      return bundled
    }

    guard Self.isValidSha256Hex(expectedSha) else {
      throw IosArchiveError.decompressionFailed("运行时清单缺少有效的 \(label) SHA-256 校验值，已拒绝远程下载")
    }

    try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
    let destFile = cacheRoot.appendingPathComponent(filename)
    let partFile = cacheRoot.appendingPathComponent("\(filename).part")

    if fm.fileExists(atPath: destFile.path) {
      let cachedSize = (try? fm.attributesOfItem(atPath: destFile.path)[.size] as? NSNumber)?.int64Value ?? 0
      if (expectedBytes <= 0 || cachedSize == expectedBytes),
         (try? IosTarGzExtractor.sha256Hex(of: destFile)) == expectedSha {
        try? fm.removeItem(at: partFile)
        return destFile
      }
      try? fm.removeItem(at: destFile)
    }

    if expectedBytes > 0 {
      let existingPartBytes: Int64
      if fm.fileExists(atPath: partFile.path),
         let sz = (try? fm.attributesOfItem(atPath: partFile.path)[.size] as? NSNumber)?.int64Value,
         sz > 0 && sz <= expectedBytes {
        existingPartBytes = sz
      } else {
        existingPartBytes = 0
      }
      let headroomBytes: Int64 = 32 * 1024 * 1024
      let neededBytes = max(0, expectedBytes - existingPartBytes) + headroomBytes
      if let availableBytes = availableDiskBytes(for: cacheRoot), availableBytes < neededBytes {
        let reqMB = max(1, (neededBytes + 1024 * 1024 - 1) / (1024 * 1024))
        let availMB = max(0, availableBytes / (1024 * 1024))
        throw IosDownloadError.insufficientDiskSpace(requiredMB: reqMB, availableMB: availMB)
      }
    }

    let urls = candidateUrlsForArtifact(item: item, manifest: manifest)
    guard !urls.isEmpty else {
      throw IosDownloadError.noAvailableSource(filename: filename)
    }

    var failures: [(host: String, error: Error)] = []
    for (idx, candidateURL) in urls.enumerated() {
      stateLock.lock()
      let cancelled = bootstrapCancelled
      stateLock.unlock()
      if cancelled {
        throw IosDownloadError.cancelled
      }

      let sourceLabel = IosRuntimeDownloadPolicy.shortSourceLabel(for: candidateURL)
      let hostLabel = candidateURL.host ?? sourceLabel
      var retriedResumedFromZero = false

      while true {
        let hadPartialBeforeAttempt = fm.fileExists(atPath: partFile.path)
          && (((try? fm.attributesOfItem(atPath: partFile.path)[.size] as? NSNumber)?.int64Value ?? 0) > 0)

        emit("runtime_progress", [
          "percent": max(1, pctStart),
          "message": hadPartialBeforeAttempt
            ? "正在连接 \(sourceLabel) 续传 \(label)…"
            : "正在连接 \(sourceLabel) 下载 \(label)…",
          "stage": "download",
          "canCancel": true,
          "currentMirror": sourceLabel,
        ])
        appendLog("[grassbag-ios] 开始从 \(sourceLabel) (\(hostLabel)) 下载 \(filename)…")

        do {
          try downloadWithResume(
            from: candidateURL,
            partFile: partFile,
            filename: filename,
            releaseTag: releaseTag,
            sourceLabel: sourceLabel,
            expectedTotalBytes: expectedBytes,
            label: label,
            pctStart: pctStart,
            pctEnd: pctEnd - 2
          )
          emit("runtime_progress", [
            "percent": pctEnd - 1,
            "message": "正在校验 \(label) SHA-256…",
            "stage": "verify_\(key)",
            "canCancel": false,
          ])
          if !expectedSha.isEmpty {
            let actualSha = try IosTarGzExtractor.sha256Hex(of: partFile)
            if actualSha != expectedSha {
              try? fm.removeItem(at: partFile)
              if hadPartialBeforeAttempt && !retriedResumedFromZero {
                retriedResumedFromZero = true
                appendLog("[grassbag-ios] \(sourceLabel) 断点续传校验异常，自动从零重新下载 \(filename)…")
                continue
              }
              throw IosArchiveError.sha256Mismatch(expected: expectedSha, actual: actualSha)
            }
          }
          try? fm.removeItem(at: destFile)
          try fm.moveItem(at: partFile, to: destFile)
          appendLog("[grassbag-ios] 已通过 \(sourceLabel) 校验完成 \(filename)")
          return destFile
        } catch {
          stateLock.lock()
          let wasCancelled = bootstrapCancelled
          stateLock.unlock()
          if wasCancelled {
            throw IosDownloadError.cancelled
          }
          if let dlErr = error as? IosDownloadError, dlErr == .cancelled {
            throw dlErr
          }
          let classified: Error
          if error is IosDownloadError || error is IosArchiveError {
            classified = error
          } else {
            classified = IosRuntimeDownloadPolicy.classifyTransportError(error, host: hostLabel)
          }
          if let dlErr = classified as? IosDownloadError, dlErr.isDiskSpaceError {
            throw dlErr
          }
          failures.append((host: hostLabel, error: classified))
          appendLog("[grassbag-ios] 下载源 \(hostLabel) 失败：\(classified.localizedDescription)")
          if idx < urls.count - 1 {
            emit("runtime_progress", [
              "percent": max(1, pctStart),
              "message": "\(sourceLabel) 不可用，正在自动切换下一镜像源…",
              "stage": "download",
              "canCancel": true,
            ])
          }
          break
        }
      }
    }

    throw IosRuntimeDownloadPolicy.summarizeMirrorFailures(failures, label: label, releaseTag: releaseTag)
  }

  private func downloadWithResume(
    from url: URL,
    partFile: URL,
    filename: String,
    releaseTag: String,
    sourceLabel: String,
    expectedTotalBytes: Int64,
    label: String,
    pctStart: Int,
    pctEnd: Int
  ) throws {
    let restartFile = partFile
      .deletingLastPathComponent()
      .appendingPathComponent("\(partFile.lastPathComponent).restart")
    try? fm.removeItem(at: restartFile)

    let host = url.host ?? sourceLabel
    let expectGzip = IosRuntimeDownloadPolicy.expectsGzipMagic(for: filename)
    var forceFreshAttempt = false

    for attempt in 0..<2 {
      if case let .failure(err) = IosRuntimeDownloadPolicy.validateDownloadTarget(
        url: url,
        initialURL: url,
        isRedirect: false
      ) {
        throw err
      }

      let existingOffset: Int64
      if !forceFreshAttempt,
         fm.fileExists(atPath: partFile.path),
         let sz = (try? fm.attributesOfItem(atPath: partFile.path)[.size] as? NSNumber)?.int64Value,
         sz > 0 {
        if expectedTotalBytes > 0 && sz == expectedTotalBytes {
          return
        }
        if expectedTotalBytes > 0 && sz > expectedTotalBytes {
          try? fm.removeItem(at: partFile)
          existingOffset = 0
        } else {
          existingOffset = sz
        }
      } else {
        existingOffset = 0
      }

      let useRestartStaging = fm.fileExists(atPath: partFile.path)
        && (((try? fm.attributesOfItem(atPath: partFile.path)[.size] as? NSNumber)?.int64Value ?? 0) > 0)

      var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
      req.setValue("GrassBag-iOS/1.0", forHTTPHeaderField: "User-Agent")
      req.setValue("application/octet-stream, */*", forHTTPHeaderField: "Accept")
      req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      if existingOffset > 0 {
        req.setValue("bytes=\(existingOffset)-", forHTTPHeaderField: "Range")
      }

      let sem = DispatchSemaphore(value: 0)
      var streamError: Error?
      var retryFromZeroOn416 = false
      var wroteToRestartFile = false

      final class StreamDelegate: NSObject, URLSessionDataDelegate {
        let initialURL: URL
        let partFile: URL
        let restartFile: URL
        let useRestartStaging: Bool
        let initialOffset: Int64
        let expectedTotal: Int64
        let host: String
        let filename: String
        let releaseTag: String
        let expectGzip: Bool
        let onProgress: (Int64, Int64) -> Void
        let onFinish: (Error?, Bool, Bool) -> Void

        var handle: FileHandle?
        var activeWriteFile: URL?
        var wroteToRestart = false
        var written: Int64 = 0
        var resumeOffset: Int64 = 0
        var totalBytes: Int64 = 0
        var redirectHops = 0
        var magicBytes: [UInt8] = []
        var failed: Error?
        var received416 = false

        init(
          initialURL: URL,
          partFile: URL,
          restartFile: URL,
          useRestartStaging: Bool,
          initialOffset: Int64,
          expectedTotal: Int64,
          host: String,
          filename: String,
          releaseTag: String,
          expectGzip: Bool,
          onProgress: @escaping (Int64, Int64) -> Void,
          onFinish: @escaping (Error?, Bool, Bool) -> Void
        ) {
          self.initialURL = initialURL
          self.partFile = partFile
          self.restartFile = restartFile
          self.useRestartStaging = useRestartStaging
          self.initialOffset = initialOffset
          self.expectedTotal = expectedTotal
          self.host = host
          self.filename = filename
          self.releaseTag = releaseTag
          self.expectGzip = expectGzip
          self.onProgress = onProgress
          self.onFinish = onFinish
        }

        func urlSession(
          _ session: URLSession,
          task: URLSessionTask,
          willPerformHTTPRedirection response: HTTPURLResponse,
          newRequest request: URLRequest,
          completionHandler: @escaping (URLRequest?) -> Void
        ) {
          redirectHops += 1
          if redirectHops > IosRuntimeDownloadPolicy.maxRedirectHops {
            failed = IosDownloadError.invalidResponse(host: host, reason: "下载重定向次数过多")
            completionHandler(nil)
            return
          }
          guard let currentURL = response.url ?? task.currentRequest?.url,
                let nextURL = request.url,
                IosRuntimeDownloadPolicy.isSafeRedirect(
                  from: currentURL,
                  to: nextURL,
                  initialURL: initialURL
                ) else {
            failed = IosDownloadError.invalidResponse(
              host: host,
              reason: "拒绝不安全的重定向目标（禁止协议降级、凭据注入、云元数据或公网跳私网）"
            )
            completionHandler(nil)
            return
          }
          if case let .failure(err) = IosRuntimeDownloadPolicy.validateDownloadTarget(
            url: nextURL,
            initialURL: initialURL,
            isRedirect: true
          ) {
            failed = err
            completionHandler(nil)
            return
          }
          var forwarded = IosRuntimeDownloadPolicy.sanitizedRedirectRequest(
            request,
            from: currentURL,
            to: nextURL,
            initialURL: initialURL
          )
          forwarded.setValue("GrassBag-iOS/1.0", forHTTPHeaderField: "User-Agent")
          forwarded.setValue("application/octet-stream, */*", forHTTPHeaderField: "Accept")
          forwarded.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
          if initialOffset > 0 {
            forwarded.setValue("bytes=\(initialOffset)-", forHTTPHeaderField: "Range")
          }
          completionHandler(forwarded)
        }

        func urlSession(
          _ session: URLSession,
          dataTask: URLSessionDataTask,
          didReceive response: URLResponse,
          completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
          guard let http = response as? HTTPURLResponse else {
            failed = IosDownloadError.invalidResponse(host: host, reason: "未收到有效 HTTP 响应")
            completionHandler(.cancel)
            return
          }
          if http.statusCode == 416 && initialOffset > 0 {
            received416 = true
            completionHandler(.cancel)
            return
          }
          guard http.statusCode == 200 || http.statusCode == 206 else {
            failed = IosRuntimeDownloadPolicy.classifyHttpStatus(
              http.statusCode,
              host: host,
              releaseTag: releaseTag,
              artifactName: filename
            )
            completionHandler(.cancel)
            return
          }
          if IosRuntimeDownloadPolicy.isHtmlContentType(http.value(forHTTPHeaderField: "Content-Type")) {
            failed = IosDownloadError.invalidResponse(host: host, reason: "返回了 HTML 错误页")
            completionHandler(.cancel)
            return
          }

          let fm = FileManager.default
          do {
            if http.statusCode == 206 {
              guard initialOffset > 0 else {
                failed = IosDownloadError.invalidResponse(host: host, reason: "非续传请求意外收到 HTTP 206")
                completionHandler(.cancel)
                return
              }
              let cr = http.value(forHTTPHeaderField: "Content-Range")
              guard IosRuntimeDownloadPolicy.validateContentRange(
                cr,
                expectedOffset: initialOffset,
                expectedTotal: expectedTotal
              ) else {
                failed = IosDownloadError.invalidResponse(host: host, reason: "HTTP 206 Content-Range 校验不匹配")
                completionHandler(.cancel)
                return
              }
              if expectedTotal > 0 && response.expectedContentLength > 0
                  && (initialOffset + response.expectedContentLength) != expectedTotal {
                failed = IosDownloadError.invalidResponse(
                  host: host,
                  reason: "分片体积异常（\(initialOffset + response.expectedContentLength) / \(expectedTotal) 字节）"
                )
                completionHandler(.cancel)
                return
              }
              handle = try FileHandle(forWritingTo: partFile)
              try handle?.seekToEnd()
              activeWriteFile = partFile
              wroteToRestart = false
              resumeOffset = initialOffset
              written = initialOffset
              totalBytes = expectedTotal > 0 ? expectedTotal : (initialOffset + max(0, response.expectedContentLength))
            } else {
              if expectedTotal > 0 && response.expectedContentLength > 0
                  && response.expectedContentLength != expectedTotal {
                failed = IosDownloadError.invalidResponse(
                  host: host,
                  reason: "返回文件大小异常（\(response.expectedContentLength) / \(expectedTotal) 字节）"
                )
                completionHandler(.cancel)
                return
              }
              let target = useRestartStaging ? restartFile : partFile
              try? fm.removeItem(at: target)
              fm.createFile(atPath: target.path, contents: nil)
              handle = try FileHandle(forWritingTo: target)
              activeWriteFile = target
              wroteToRestart = (target == restartFile)
              resumeOffset = 0
              written = 0
              totalBytes = expectedTotal > 0 ? expectedTotal : max(0, response.expectedContentLength)
            }
            completionHandler(.allow)
          } catch {
            failed = IosRuntimeDownloadPolicy.classifyTransportError(error, host: host)
            completionHandler(.cancel)
          }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
          guard failed == nil else { return }
          let hardMax = expectedTotal > 0 ? expectedTotal : IosRuntimeDownloadPolicy.maxArchiveBytes
          if written + Int64(data.count) > hardMax {
            failed = IosDownloadError.invalidResponse(host: host, reason: "下载数据超出预期安全上限")
            dataTask.cancel()
            return
          }
          if expectGzip && resumeOffset == 0 && magicBytes.count < 2 {
            let needed = 2 - magicBytes.count
            magicBytes.append(contentsOf: data.prefix(needed))
            if magicBytes.count == 2 && !IosRuntimeDownloadPolicy.hasValidGzipMagic(magicBytes) {
              try? handle?.close()
              handle = nil
              if let wf = activeWriteFile {
                try? FileManager.default.removeItem(at: wf)
              }
              failed = IosDownloadError.invalidResponse(host: host, reason: "返回了非 gzip 数据（可能为镜像拦截页）")
              dataTask.cancel()
              return
            }
          }
          do {
            try handle?.write(contentsOf: data)
            written += Int64(data.count)
            onProgress(written, totalBytes)
          } catch {
            failed = IosRuntimeDownloadPolicy.classifyTransportError(error, host: host)
            dataTask.cancel()
          }
        }

        func urlSession(
          _ session: URLSession,
          task: URLSessionTask,
          didFinishCollecting metrics: URLSessionTaskMetrics
        ) {
          for tx in metrics.transactionMetrics {
            if tx.resourceFetchType == .localCache {
              continue
            }
            guard let remoteAddr = tx.remoteAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !remoteAddr.isEmpty else {
              continue
            }
            let txURL = tx.request.url ?? task.currentRequest?.url ?? initialURL
            if case let .failure(err) = IosRuntimeDownloadPolicy.validateRemoteAddress(
              remoteAddr,
              for: txURL,
              initialURL: initialURL,
              isProxyConnection: tx.isProxyConnection
            ) {
              try? handle?.close()
              handle = nil
              if let wf = activeWriteFile {
                try? FileManager.default.removeItem(at: wf)
              }
              try? FileManager.default.removeItem(at: partFile)
              try? FileManager.default.removeItem(at: restartFile)
              failed = err
              task.cancel()
              return
            }
          }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
          try? handle?.close()
          handle = nil
          if let f = failed {
            onFinish(f, false, wroteToRestart)
            return
          }
          if received416 {
            onFinish(nil, true, false)
            return
          }
          if let err = error {
            onFinish(IosRuntimeDownloadPolicy.classifyTransportError(err, host: host), false, wroteToRestart)
            return
          }
          if expectedTotal > 0 && written != expectedTotal {
            if wroteToRestart, let wf = activeWriteFile {
              try? FileManager.default.removeItem(at: wf)
            }
            onFinish(
              IosDownloadError.invalidResponse(host: host, reason: "下载不完整（\(written) / \(expectedTotal) 字节）"),
              false,
              false
            )
            return
          }
          onFinish(nil, false, wroteToRestart)
        }
      }

      var lastReportTime = Date.distantPast
      let delegate = StreamDelegate(
        initialURL: url,
        partFile: partFile,
        restartFile: restartFile,
        useRestartStaging: useRestartStaging,
        initialOffset: existingOffset,
        expectedTotal: expectedTotalBytes,
        host: host,
        filename: filename,
        releaseTag: releaseTag,
        expectGzip: expectGzip,
        onProgress: { [weak self] cur, tot in
          guard let self else { return }
          let now = Date()
          if now.timeIntervalSince(lastReportTime) < 0.18 && cur < tot { return }
          lastReportTime = now
          let ratio = tot > 0 ? min(1.0, Double(cur) / Double(tot)) : 0.5
          let pct = pctStart + Int(Double(max(1, pctEnd - pctStart)) * ratio)
          let curMb = String(format: "%.1f", Double(cur) / (1024.0 * 1024.0))
          let totMb = tot > 0 ? String(format: "%.1f", Double(tot) / (1024.0 * 1024.0)) : "?"
          self.emit("runtime_progress", [
            "percent": min(99, max(1, pct)),
            "message": "正在从 \(sourceLabel) 下载 \(label)（\(curMb) / \(totMb) MB）…",
            "stage": "download",
            "canCancel": true,
            "currentMirror": sourceLabel,
          ])
        },
        onFinish: { err, is416, usedRestart in
          streamError = err
          retryFromZeroOn416 = is416
          wroteToRestartFile = usedRestart
          sem.signal()
        }
      )

      let cfg = URLSessionConfiguration.ephemeral
      cfg.timeoutIntervalForRequest = 25
      cfg.timeoutIntervalForResource = 900
      let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
      defer { session.finishTasksAndInvalidate() }

      let task = session.dataTask(with: req)
      stateLock.lock()
      activeDownloadTask = task
      stateLock.unlock()
      task.resume()
      sem.wait()

      stateLock.lock()
      if activeDownloadTask === task { activeDownloadTask = nil }
      stateLock.unlock()

      if retryFromZeroOn416 && attempt == 0 {
        try? fm.removeItem(at: restartFile)
        forceFreshAttempt = true
        appendLog("[grassbag-ios] \(sourceLabel) 返回 HTTP 416，正在保留原断点并尝试从零下载 \(filename)…")
        continue
      }

      if let err = streamError {
        if wroteToRestartFile {
          try? fm.removeItem(at: restartFile)
        }
        throw err
      }

      if wroteToRestartFile && fm.fileExists(atPath: restartFile.path) {
        try? fm.removeItem(at: partFile)
        try fm.moveItem(at: restartFile, to: partFile)
      }
      return
    }
  }

  public func bootstrapRuntime(completion: @escaping ([String: Any]) -> Void) {
    workerQueue.async {
      let res = self.withBackgroundTask(name: "GrassBagIosBootstrap") {
        self.performBootstrapSync(forceExtractContainer: false, forceExtractSlot: false)
      }
      completion(res)
    }
  }

  public func cancelBootstrap() -> [String: Any] {
    stateLock.lock()
    let wasUpgrade = upgradeInstallActive
    let wasActive = bootstrapActive || upgradeInstallActive || activeDownloadTask != nil
    if wasActive {
      bootstrapCancelled = true
    }
    let task = activeDownloadTask
    activeDownloadTask = nil
    stateLock.unlock()
    task?.cancel()
    if wasUpgrade && GbNodeMobileBridge.shared.isStarted && currentSupervisorPort() > 0 {
      workerQueue.async { [weak self] in
        _ = self?.callSupervisor(method: "POST", path: "/v1/worker/install-dsh/cancel", body: [:], timeoutSec: 3.0)
      }
    }
    if wasActive {
      emit(
        "runtime_progress",
        [
          "percent": 0,
          "message": wasUpgrade ? "正在取消 DSH 核心更新…" : "正在暂停下载，将保留断点进度…",
          "stage": "",
          "canCancel": false,
        ]
      )
      emitRuntimeState()
    }
    return IosRuntimeDownloadPolicy.buildCancelBootstrapResult(wasActive: wasActive)
  }

  public func setRuntimeMirrorUrl(_ url: String) -> [String: Any] {
    switch IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl(url) {
    case let .failure(err):
      stateLock.lock()
      let current = customMirrorUrl
      stateLock.unlock()
      return IosRuntimeDownloadPolicy.buildSetMirrorResult(
        ok: false,
        normalizedUrl: current,
        error: err.localizedDescription,
        status: getStatus()
      )
    case let .success(normalized):
      stateLock.lock()
      customMirrorUrl = normalized
      savePersistedState()
      stateLock.unlock()
      emitRuntimeState()
      return IosRuntimeDownloadPolicy.buildSetMirrorResult(
        ok: true,
        normalizedUrl: normalized,
        error: nil,
        status: getStatus()
      )
    }
  }

  private func performBootstrapSync(forceExtractContainer: Bool, forceExtractSlot: Bool) -> [String: Any] {
    engineLifecycleLock.lock()
    defer { engineLifecycleLock.unlock() }

    if let unsupported = GbNodeMobileBridge.shared.unsupportedReason {
      stateLock.lock()
      engineError = unsupported
      stateLock.unlock()
      emitRuntimeState()
      return ["ok": false, "error": unsupported]
    }

    guard let manifest = loadBundledManifest() else {
      let msg = "未找到 iOS 运行时清单文件（runtime-manifest.json）"
      return ["ok": false, "error": msg]
    }

    stateLock.lock()
    if bootstrapActive {
      stateLock.unlock()
      return ["ok": false, "error": "本机运行时正在部署中，请稍候"]
    }
    bootstrapActive = true
    bootstrapCancelled = false
    engineError = nil
    let targetSlot = activeSlot
    stateLock.unlock()
    emitRuntimeState()

    defer {
      stateLock.lock()
      bootstrapActive = false
      activeDownloadTask = nil
      stateLock.unlock()
      emitRuntimeState()
    }

    do {
      emit("runtime_progress", ["percent": 3, "message": "正在同步本机兼容垫片与连接桥…", "stage": "shims", "canCancel": false])
      try syncBundledOverlaysIfNeeded(manifest: manifest)

      if isIshAvailable && (forceExtractContainer || !isContainerExtracted()) {
        let alpineTar = try acquireArtifactArchive(
          key: "baseRootfs",
          label: "Alpine Linux ARM64 容器镜像",
          manifest: manifest,
          pctStart: 6,
          pctEnd: 32
        )
        emit("runtime_progress", ["percent": 35, "message": "正在部署 Alpine Linux 3.21 容器文件系统…", "stage": "extract_base", "canCancel": false])
        let stage = runtimeRoot.appendingPathComponent("alpine.stage.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: stage) }
        try IosTarGzExtractor.extractTarGz(from: alpineTar, to: stage)
        try replaceDirectoryAtomically(from: stage, to: alpineRootfsDir)
        appendLog("[grassbag-ios] Alpine Linux ARM64 容器（fakefs）部署完成")
      }

      if forceExtractSlot || !isSlotExtracted(targetSlot) {
        let engineTar = try acquireArtifactArchive(
          key: "engineInit",
          label: "DeepSeek Harness 核心引擎包",
          manifest: manifest,
          pctStart: 38,
          pctEnd: 82
        )
        emit("runtime_progress", ["percent": 85, "message": "正在解包 DSH 核心引擎与依赖（\(targetSlot)）…", "stage": "extract_engine", "canCancel": false])
        let stage = slotsDir.appendingPathComponent("\(targetSlot).stage.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: stage) }
        try IosTarGzExtractor.extractTarGz(from: engineTar, to: stage)
        let destSlot = slotDirectory(targetSlot)
        try replaceDirectoryAtomically(from: stage, to: destSlot)
        appendLog("[grassbag-ios] DSH 核心槽位 \(targetSlot) 解包完成")
      }

      let startMsg = isIshAvailable ? "正在启动本机 DSH 引擎与 Alpine 容器…" : "正在启动本机 DSH 引擎…"
      emit("runtime_progress", ["percent": 92, "message": startMsg, "stage": "start_engine", "canCancel": false])
      let startRes = startEngineSync()
      if (startRes["ok"] as? Bool) != true {
        let errStr = (startRes["error"] as? String) ?? "启动本机 DSH 引擎失败"
        emit("runtime_progress", ["percent": 0, "message": errStr, "stage": "", "canCancel": false])
        return ["ok": false, "error": errStr, "status": getStatus()]
      }
      let doneMsg = isIshAvailable ? "本机容器与 DSH 引擎准备就绪" : "本机 DSH 引擎准备就绪（轻量化模式）"
      emit("runtime_progress", ["percent": 100, "message": doneMsg, "stage": "done", "canCancel": false])
      invalidateHomeSizeCache()
      return ["ok": true, "status": getStatus()]
    } catch {
      let msg = error.localizedDescription
      stateLock.lock()
      let cancelled = bootstrapCancelled
      engineError = cancelled ? nil : msg
      stateLock.unlock()
      if cancelled {
        emit("runtime_progress", ["percent": 0, "message": "已暂停下载", "stage": "", "canCancel": false])
        return ["ok": false, "cancelled": true]
      }
      emit("runtime_progress", ["percent": 0, "message": msg, "stage": "", "canCancel": false])
      appendLog("[grassbag-ios] 部署失败：\(msg)")
      return ["ok": false, "error": msg]
    }
  }

  // MARK: - Engine Start / Stop / Restart / Health Check

  public func startEngine(completion: @escaping ([String: Any]) -> Void) {
    workerQueue.async {
      let res = self.withBackgroundTask(name: "GrassBagIosEngineStart") {
        self.startEngineSync()
      }
      completion(res)
    }
  }

  public func stopEngine() -> [String: Any] {
    _ = stopEngineSync()
    return ["ok": true, "status": getStatus()]
  }

  public func restartEngine(completion: @escaping ([String: Any]) -> Void) {
    workerQueue.async {
      _ = self.stopEngineSync()
      let res = self.withBackgroundTask(name: "GrassBagIosEngineRestart") {
        self.startEngineSync()
      }
      completion(res)
    }
  }

  public func ensureLocalEngineHealthy(trigger: String, allowRestart: Bool) -> [String: Any] {
    stateLock.lock()
    let running = engineRunning
    let url = bridgeHttpUrl
    let tok = bridgeToken
    stateLock.unlock()

    if running && probeGbridgeCapabilities(baseUrl: url, token: tok) {
      return ["ok": true, "address": url, "token": tok, "healthy": true]
    }
    if !allowRestart {
      return ["ok": false, "healthy": false, "error": "本机 DSH 引擎未就绪"]
    }
    appendLog("[grassbag-ios] 触发健康自愈检查（trigger=\(trigger)）…")
    return startEngineSync()
  }

  public func enableLocalWebUi(completion: @escaping ([String: Any]) -> Void) {
    workerQueue.async {
      self.engineLifecycleLock.lock()
      self.stateLock.lock()
      let wasEnabled = self.localWebUiEnabled
      self.localWebUiEnabled = true
      let wasRunning = self.engineRunning
      self.stateLock.unlock()

      let res: [String: Any]
      if !wasEnabled && wasRunning {
        self.appendLog("[grassbag-ios] 正在从 Slim 模式切换至完整本地 WebUI 模式并重启 DSH 引擎…")
        _ = self.stopEngineSync()
        res = self.withBackgroundTask(name: "GrassBagIosEnableLocalWebUi") {
          self.startEngineSync()
        }
      } else {
        res = self.ensureLocalEngineHealthy(trigger: "local_webui", allowRestart: true)
      }
      self.engineLifecycleLock.unlock()

      self.stateLock.lock()
      let webUrl = self.dshWebUrl
      self.stateLock.unlock()
      var out = res
      out["dshWebUrl"] = webUrl
      completion(out)
    }
  }

  private func ensureSupervisorRunning() throws {
    if let manifest = loadBundledManifest(),
       !fm.fileExists(atPath: shimsDir.appendingPathComponent("ios-node-supervisor.mjs").path) {
      try syncBundledOverlaysIfNeeded(manifest: manifest)
    }

    // 1. Ensure local Native RPC server is active & write `/etc/grassbag-rpc.env` only when changed
    startNativeRpcServer()
    let rpcPort = activeRpcPort()
    let envText = "export IOS_NATIVE_RPC_PORT=\"\(rpcPort)\"\nexport IOS_NATIVE_RPC_TOKEN=\"\(nativeRpcToken)\"\n"
    stateLock.lock()
    let needWriteRpcEnv = (lastWrittenRpcEnvText != envText) || !fm.fileExists(atPath: rpcEnvFile.path)
    stateLock.unlock()
    if needWriteRpcEnv {
      if (try? envText.write(to: rpcEnvFile, atomically: true, encoding: .utf8)) != nil {
        stateLock.lock()
        lastWrittenRpcEnvText = envText
        stateLock.unlock()
      }
    }

    // 2. Boot NodeMobile 24 Supervisor thread once per process
    stateLock.lock()
    if supervisorPort == 0 {
      supervisorPort = Self.allocateFreeLoopbackPort()
    }
    let supPort = supervisorPort
    stateLock.unlock()

    Darwin.setenv("GRASSBAG_IOS_ISH_AVAILABLE", isIshAvailable ? "1" : "0", 1)
    Darwin.setenv("GRASSBAG_IOS_EXECUTOR_MODE", currentExecutorMode, 1)

    let supScript = shimsDir.appendingPathComponent("ios-node-supervisor.mjs").path
    try GbNodeMobileBridge.shared.startSupervisor(
      withScriptPath: supScript,
      homeDir: homeDir.path,
      tmpDir: sharedTmpDir.path,
      supervisorPort: supPort,
      supervisorToken: supervisorToken,
      nativeRpcPort: rpcPort,
      nativeRpcToken: nativeRpcToken
    )

    if !waitForSupervisorHealth(timeoutSec: 8.0) {
      throw NSError(
        domain: "GrassBagIosContainer",
        code: 2102,
        userInfo: [NSLocalizedDescriptionKey: "NodeMobile 24 宿主守护线程响应超时"]
      )
    }
  }

  /// Lazily boots the embedded iSH-ARM64 Alpine Linux kernel ONLY when a caller actually
  /// executes a guest command (`/v1/ish/exec-stream`), opens an interactive terminal (`startLocalShell`),
  /// or installs Alpine packages (`installToolkit`). Normal chat/login never boots iSH.
  private func ensureIshBooted() throws {
    guard isIshAvailable else {
      throw NSError(
        domain: "GrassBagIosContainer",
        code: 2000,
        userInfo: [NSLocalizedDescriptionKey: Self.ishDisabledMessage]
      )
    }
    if GbIshBridge.shared.isBooted {
      return
    }
    ishBootLock.lock()
    defer { ishBootLock.unlock() }
    if GbIshBridge.shared.isBooted {
      return
    }
    guard isContainerExtracted() else {
      throw NSError(
        domain: "GrassBagIosContainer",
        code: 2101,
        userInfo: [NSLocalizedDescriptionKey: "请先初始化并启动本机 DSH 容器"]
      )
    }
    startNativeRpcServer()
    let rpcPort = activeRpcPort()
    let envText = "export IOS_NATIVE_RPC_PORT=\"\(rpcPort)\"\nexport IOS_NATIVE_RPC_TOKEN=\"\(nativeRpcToken)\"\n"
    try? envText.write(to: rpcEnvFile, atomically: true, encoding: .utf8)

    try GbIshBridge.shared.boot(
      withRootPath: alpineRootfsDir.path,
      hostHomePath: homeDir.path,
      hostDocumentsPath: sharedDocumentsDir.path,
      hostSharedTmpPath: sharedTmpDir.path,
      dnsResolvConfPath: dnsResolvFile.path,
      rpcEnvFilePath: rpcEnvFile.path
    )
    GbIshBridge.shared.reassertSignalHandlers()
    appendLog("[grassbag-ios] iSH-ARM64 Alpine 容器已按需懒启动")
  }

  private func startEngineSync() -> [String: Any] {
    engineLifecycleLock.lock()
    defer { engineLifecycleLock.unlock() }

    if let unsupported = GbNodeMobileBridge.shared.unsupportedReason {
      stateLock.lock()
      engineState = "error"
      engineRunning = false
      engineError = unsupported
      stateLock.unlock()
      emitRuntimeState()
      return ["ok": false, "error": unsupported]
    }

    let bootStart = ProcessInfo.processInfo.systemUptime

    stateLock.lock()
    let initialSlot = activeSlot
    stateLock.unlock()

    let overlayStart = ProcessInfo.processInfo.systemUptime
    if !isContainerExtracted() || !isSlotExtracted(initialSlot) {
      let boot = performBootstrapSync(forceExtractContainer: false, forceExtractSlot: false)
      if (boot["ok"] as? Bool) != true {
        return boot
      }
    } else if let manifest = loadBundledManifest() {
      try? syncBundledOverlaysIfNeeded(manifest: manifest)
    }
    logBootTiming(stage: "overlay_sync", stageStart: overlayStart, bootStart: bootStart)

    stateLock.lock()
    let alreadyRunning = engineRunning
    let existingUrl = bridgeHttpUrl
    let existingWeb = dshWebUrl
    let existingTok = bridgeToken
    stateLock.unlock()

    if (alreadyRunning && !existingUrl.isEmpty && probeGbridgeCapabilities(baseUrl: existingUrl, token: existingTok)) {
      return ["ok": true, "address": existingUrl, "dshWebUrl": existingWeb, "token": existingTok]
    }

    stateLock.lock()
    bootCrashGuardTripped = false
    engineState = "starting"
    engineError = nil
    let curSlot = activeSlot
    let tok = bridgeToken
    let proxyEnabled = useSystemProxy
    let thermalLevel = thermalReliefLevel
    let fullWebUi = localWebUiEnabled
    stateLock.unlock()
    emitRuntimeState()

    // Write boot sentinel BEFORE dlopen / node_start so any native crash during boot
    // or immediate post-boot hydration trips the Boot Crash-Loop Guard on next launch.
    writeBootSentinel(slot: curSlot, phase: "starting")

    // 1-2. Ensure Native RPC server & NodeMobile 24 Supervisor thread are running.
    //      iSH-ARM64 Alpine Linux is intentionally NOT booted here (strictly lazy-booted on demand).
    let supStart = ProcessInfo.processInfo.systemUptime
    do {
      try ensureSupervisorRunning()
    } catch {
      let msg = error.localizedDescription.isEmpty ? "启动 NodeMobile 24 引擎失败" : error.localizedDescription
      failEngineStart(msg)
      return ["ok": false, "error": msg]
    }
    logBootTiming(stage: "supervisor_ready", stageStart: supStart, bootStart: bootStart)

    // 3. Ask supervisor to launch `@deepseek-ai/dsh` + `dsh-gbridge` Worker
    let workerRpcStart = ProcessInfo.processInfo.systemUptime
    let proxyInfo: (proxyUrl: String, noProxy: String) = proxyEnabled
      ? resolveSystemProxyInfo()
      : (proxyUrl: "", noProxy: Self.buildNoProxyList(nil))
    let startBody: [String: Any] = [
      "engineDir": slotDirectory(curSlot).path,
      "gbridgeDir": gbridgeDir.path,
      "dshHome": dshHomeDir.path,
      "homeDir": homeDir.path,
      "workspaceDir": workspaceDir.path,
      "documentsDir": sharedDocumentsDir.path,
      "sharedTmpDir": sharedTmpDir.path,
      "webPort": 13080,
      "bridgePort": 13180,
      "bridgeSocketPath": "",
      "bridgeToken": tok,
      "proxyUrl": proxyInfo.proxyUrl,
      "noProxy": proxyInfo.noProxy,
      "thermalReliefLevel": thermalLevel,
      "fullWebUi": fullWebUi,
    ]
    let startResp = callSupervisor(method: "POST", path: "/v1/worker/start", body: startBody, timeoutSec: 12.0)
    if (startResp?["ok"] as? Bool) != true {
      let msg = (startResp?["error"] as? String) ?? "启动 DSH Worker 失败"
      failEngineStart(msg)
      return ["ok": false, "error": msg]
    }
    logBootTiming(stage: "worker_start_rpc", stageStart: workerRpcStart, bootStart: bootStart)

    let chosenPort = (startResp?["port"] as? NSNumber)?.intValue ?? 13180
    let candidateBaseUrl = "http://127.0.0.1:\(chosenPort)"
    let runtimeDescriptorUrl = dshHomeDir.appendingPathComponent("gbridge-runtime.json")
    try? fm.removeItem(at: runtimeDescriptorUrl)

    // 5. Event-driven + adaptive millisecond backoff poll of `/gbridge/v1/capabilities`
    //    (up to 65 seconds on `--jitless` cold boot, waking immediately on `worker_booting` event!)
    let gbridgeWaitStart = ProcessInfo.processInfo.systemUptime
    let deadline = Date().addingTimeInterval(65.0)
    var ready = false
    var pollAttempt = 0
    while Date() < deadline {
      gbridgeReadyCondition.lock()
      let seqBeforeProbe = gbridgeReadySignalSeq
      gbridgeReadyCondition.unlock()

      if let rtData = try? Data(contentsOf: runtimeDescriptorUrl),
         let rtObj = (try? JSONSerialization.jsonObject(with: rtData)) as? [String: Any],
         let rtPort = (rtObj["port"] as? NSNumber)?.intValue,
         rtPort > 0 {
        stateLock.lock()
        bridgePort = rtPort
        bridgeHttpUrl = "http://127.0.0.1:\(rtPort)"
        stateLock.unlock()
      }
      stateLock.lock()
      let liveBase = bridgePort != chosenPort && bridgePort > 0 ? "http://127.0.0.1:\(bridgePort)" : candidateBaseUrl
      stateLock.unlock()
      if probeGbridgeCapabilities(baseUrl: liveBase, token: tok) {
        stateLock.lock()
        bridgeHttpUrl = liveBase
        if dshWebUrl.isEmpty {
          dshWebUrl = "\(liveBase)/?token=\(tok)"
        }
        stateLock.unlock()
        ready = true
        break
      }
      let sleepSec = Self.adaptiveProbeBackoffSeconds(attempt: pollAttempt)
      pollAttempt += 1
      gbridgeReadyCondition.lock()
      if gbridgeReadySignalSeq == seqBeforeProbe {
        _ = gbridgeReadyCondition.wait(until: Date().addingTimeInterval(sleepSec))
      }
      gbridgeReadyCondition.unlock()
    }

    if !ready {
      let msg = "等待本机 DSH 连接桥（gbridge）就绪超时，请查看引擎日志"
      failEngineStart(msg)
      return ["ok": false, "error": msg]
    }
    logBootTiming(stage: "gbridge_ready", stageStart: gbridgeWaitStart, bootStart: bootStart, extra: "polls=\(pollAttempt)")

    let installedVer = readInstalledDshVersion(slot: curSlot) ?? "0.3.0-rc.2"
    stateLock.lock()
    bootCrashGuardTripped = false
    engineState = "running"
    engineRunning = true
    bridgeReady = true
    engineError = nil
    let finalHttp = bridgeHttpUrl
    let finalWeb = dshWebUrl
    stateLock.unlock()

    schedulePostReadyBootSentinelClear(slot: curSlot, delaySeconds: 10.0)

    let readyNote = isIshAvailable ? "iSH 容器按需懒启动" : "轻量化模式，已默认关闭 iSH"
    appendLog("[grassbag-ios] 本机 DSH v\(installedVer) 已就绪（\(readyNote)）(\(finalHttp))")
    emit("engine_ready", [
      "bridgeSocketPath": "",
      "bridgeHttpUrl": finalHttp,
      "dshWebUrl": finalWeb,
      "bridgeToken": tok,
      "dshVersion": installedVer,
      "executorMode": currentExecutorMode,
      "ishAvailable": isIshAvailable,
      "udsReady": false,
    ])
    emitRuntimeState()
    return [
      "ok": true,
      "address": finalHttp,
      "dshWebUrl": finalWeb,
      "token": tok,
      "dshVersion": installedVer,
    ]
  }

  private func failEngineStart(_ message: String) {
    clearBootSentinel()
    stateLock.lock()
    engineState = "error"
    engineRunning = false
    bridgeReady = false
    engineError = message
    stateLock.unlock()
    appendLog("[grassbag-ios] 启动失败：\(message)")
    emitRuntimeState()
  }

  private func stopEngineSync() -> Bool {
    engineLifecycleLock.lock()
    defer { engineLifecycleLock.unlock() }

    clearBootSentinel()

    if GbNodeMobileBridge.shared.isStarted && currentSupervisorPort() > 0 {
      _ = callSupervisor(method: "POST", path: "/v1/worker/stop", body: [:], timeoutSec: 5.0)
    }
    stateLock.lock()
    engineState = "stopped"
    engineRunning = false
    bridgeReady = false
    dshWebUrl = ""
    bridgePort = 13180
    bridgeHttpUrl = "http://127.0.0.1:13180"
    stateLock.unlock()
    appendLog("[grassbag-ios] 本机 DSH 引擎已停止")
    emitRuntimeState()
    return true
  }

  internal static func normalizeSystemProxyUrl(rawHost: String?, port: Int) -> String? {
    return IosOffloadAndProxyHardening.normalizeSystemProxyUrl(rawHost: rawHost, port: port)
  }

  internal static func buildNoProxyList(_ exceptions: [String]?) -> String {
    var result: [String] = []
    var seen = Set<String>()
    func add(_ entry: String) {
      let clean = entry.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else { return }
      let key = clean.lowercased()
      if seen.insert(key).inserted {
        result.append(clean)
      }
    }
    add("127.0.0.1")
    add("localhost")
    add("::1")
    exceptions?.forEach { add($0) }
    return result.joined(separator: ",")
  }

  private func resolveSystemProxyInfo() -> (proxyUrl: String, noProxy: String) {
    guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
      return ("", Self.buildNoProxyList(nil))
    }
    let exceptions = settings["ExceptionsList"] as? [String]
    let noProxy = Self.buildNoProxyList(exceptions)
    if (settings[kCFNetworkProxiesHTTPEnable as String] as? NSNumber)?.boolValue == true,
       let host = settings[kCFNetworkProxiesHTTPProxy as String] as? String,
       let port = settings[kCFNetworkProxiesHTTPPort as String] as? NSNumber {
      if let url = Self.normalizeSystemProxyUrl(rawHost: host, port: port.intValue) {
        return (url, noProxy)
      }
    }
    if (settings["HTTPSEnable"] as? NSNumber)?.boolValue == true,
       let host = settings["HTTPSProxy"] as? String,
       let port = settings["HTTPSPort"] as? NSNumber {
      if let url = Self.normalizeSystemProxyUrl(rawHost: host, port: port.intValue) {
        return (url, noProxy)
      }
    }
    return ("", noProxy)
  }

  private func resolveSystemHttpProxyUrl() -> String {
    return resolveSystemProxyInfo().proxyUrl
  }

  private func waitForSupervisorHealth(timeoutSec: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSec)
    var attempt = 0
    while Date() < deadline {
      if let res = callSupervisor(method: "GET", path: "/v1/health", body: nil, timeoutSec: 1.0),
         (res["ok"] as? Bool) == true {
        return true
      }
      let sleepSec = Self.adaptiveProbeBackoffSeconds(attempt: attempt)
      attempt += 1
      supervisorReadyCondition.lock()
      if !supervisorReadySignaled {
        _ = supervisorReadyCondition.wait(until: Date().addingTimeInterval(sleepSec))
      }
      let wasSignaled = supervisorReadySignaled
      if wasSignaled {
        // Consume signal edge so we immediately re-probe `/v1/health` on wakeup.
        supervisorReadySignaled = false
      }
      supervisorReadyCondition.unlock()
    }
    return false
  }

  private final class LoopbackNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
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

  private final class OneShotResultBox<Value> {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var settled = false
    private var value: Value

    init(defaultValue: Value) {
      self.value = defaultValue
    }

    @discardableResult
    func resolve(_ newValue: Value) -> Bool {
      lock.lock()
      if settled {
        lock.unlock()
        return false
      }
      settled = true
      value = newValue
      lock.unlock()
      sem.signal()
      return true
    }

    func wait(timeout: DispatchTime, onTimeout: () -> Void) -> (value: Value, timedOut: Bool) {
      if sem.wait(timeout: timeout) == .success {
        lock.lock()
        let result = value
        lock.unlock()
        return (result, false)
      }
      lock.lock()
      if settled {
        let result = value
        lock.unlock()
        return (result, false)
      }
      settled = true
      let fallback = value
      lock.unlock()
      onTimeout()
      return (fallback, true)
    }
  }

  private func callSupervisor(method: String, path: String, body: [String: Any]?, timeoutSec: TimeInterval) -> [String: Any]? {
    let supPort = currentSupervisorPort()
    guard supPort > 0, let url = URL(string: "http://127.0.0.1:\(supPort)\(path)") else {
      return nil
    }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSec)
    req.httpMethod = method
    req.setValue("Bearer \(supervisorToken)", forHTTPHeaderField: "Authorization")
    if let body {
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    }
    let session = loopbackSession
    let box = OneShotResultBox<[String: Any]?>(defaultValue: nil)
    let task = session.dataTask(with: req) { data, resp, _ in
      var parsed: [String: Any]?
      if let http = resp as? HTTPURLResponse,
         !(300...399).contains(http.statusCode),
         let data,
         let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
        parsed = obj
      }
      _ = box.resolve(parsed)
    }
    task.resume()

    let outcome = box.wait(timeout: .now() + timeoutSec + 0.5) {
      task.cancel()
    }
    return outcome.value
  }

  private func probeGbridgeCapabilitiesInfo(baseUrl: String, token: String) -> (ok: Bool, dshVersion: String?) {
    guard let url = URL(string: "\(baseUrl)/gbridge/v1/capabilities") else { return (false, nil) }
    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.2)
    if !token.isEmpty {
      req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    let session = loopbackSession

    let box = OneShotResultBox<(ok: Bool, dshVersion: String?)>(defaultValue: (false, nil))
    let task = session.dataTask(with: req) { data, resp, _ in
      var ok = false
      var detectedVersion: String?
      if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
        ok = true
        if let data,
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let ver = obj["dshVersion"] as? String {
          let trimmed = ver.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty {
            detectedVersion = trimmed
          }
        }
      }
      _ = box.resolve((ok, detectedVersion))
    }
    task.resume()

    let outcome = box.wait(timeout: .now() + 1.4) {
      task.cancel()
    }
    return outcome.value
  }

  private func probeGbridgeCapabilities(baseUrl: String, token: String) -> Bool {
    return probeGbridgeCapabilitiesInfo(baseUrl: baseUrl, token: token).ok
  }

  // MARK: - Maintenance, A/B Upgrade, Rollback, Toolkits & Backups

  public func getEngineLogs() -> [String] {
    stateLock.lock()
    defer { stateLock.unlock() }
    return engineLogs
  }

  private func directoryBytes(_ dir: URL) -> Int64 {
    guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
    var total: Int64 = 0
    for case let u as URL in enumerator {
      if let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
        total += Int64(sz)
      }
    }
    return total
  }

  public func cleanCache() -> [String: Any] {
    var freedBytes: Int64 = 0
    stateLock.lock()
    let isBootstrapping = bootstrapActive
    stateLock.unlock()
    if !isBootstrapping {
      freedBytes += directoryBytes(cacheRoot)
      try? fm.removeItem(at: cacheRoot)
      try? fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
    }
    let v8Cache = homeDir.appendingPathComponent(".cache/v8-compile-cache")
    freedBytes += directoryBytes(v8Cache)
    try? fm.removeItem(at: v8Cache)
    invalidateHomeSizeCache()
    emitRuntimeState()
    return ["ok": true, "freedKb": freedBytes / 1024, "status": getStatus()]
  }

  public func rebuildContainerPreserveHome(rebuildToken: String?, completion: @escaping ([String: Any]) -> Void) {
    workerQueue.async {
      self.stateLock.lock()
      let expected = self.currentRebuildToken
      self.currentRebuildToken = ""
      self.stateLock.unlock()

      guard let supplied = rebuildToken, !supplied.isEmpty, !expected.isEmpty, supplied == expected else {
        completion(["ok": false, "error": "重建确认凭证已失效，请重新打开确认弹窗"])
        return
      }

      _ = self.stopEngineSync()
      let canReplaceRootfs = self.isIshAvailable && !GbIshBridge.shared.isBooted
      let res = self.withBackgroundTask(name: "GrassBagIosRebuild") {
        self.performBootstrapSync(forceExtractContainer: canReplaceRootfs, forceExtractSlot: true)
      }
      if (res["ok"] as? Bool) == true {
        completion(self.startEngineSync())
      } else {
        completion(res)
      }
    }
  }

  public func performAbUpgrade(
    version: String,
    remoteUrl: String?,
    expectedSha256: String? = nil,
    completion: @escaping ([String: Any]) -> Void
  ) {
    workerQueue.async {
      let res = self.withBackgroundTask(name: "GrassBagIosUpgrade") { () -> [String: Any] in
        self.engineLifecycleLock.lock()
        defer { self.engineLifecycleLock.unlock() }

        let manifest = self.loadBundledManifest()

        // Fast bridge-only hot update if remoteUrl points to dsh-gbridge.tgz
        if let urlStr = remoteUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !urlStr.isEmpty {
          guard let u = URL(string: urlStr), self.isAllowedRemoteUpgradeURL(u, manifest: manifest) else {
            return ["ok": false, "error": "仅允许从受信任的 HTTPS 官方发布源更新连接桥或引擎包"]
          }

          let suppliedSha = expectedSha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
          let manifestBridgeSha = (((manifest?["artifacts"] as? [String: Any])?["gbridge"] as? [String: Any])?["sha256"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
          let requiredSha: String
          if !suppliedSha.isEmpty {
            guard Self.isValidSha256Hex(suppliedSha) else {
              return ["ok": false, "error": "传入的预期 SHA-256 校验值格式无效"]
            }
            requiredSha = suppliedSha
          } else if Self.isValidSha256Hex(manifestBridgeSha) {
            requiredSha = manifestBridgeSha
          } else {
            return ["ok": false, "error": "远程更新缺少有效的预期 SHA-256 校验值，已拒绝安装"]
          }

          do {
            self.emit("runtime_progress", ["percent": 20, "message": "正在下载更新包…", "stage": "upgrade_download", "canCancel": false])
            let tmpArchive = self.cacheRoot.appendingPathComponent("upgrade-\(UUID().uuidString).tgz")
            defer { try? self.fm.removeItem(at: tmpArchive) }
            try self.downloadWithResume(
              from: u,
              partFile: tmpArchive,
              filename: tmpArchive.lastPathComponent,
              releaseTag: (manifest?["runtimeTag"] as? String) ?? "",
              sourceLabel: IosRuntimeDownloadPolicy.shortSourceLabel(for: u),
              expectedTotalBytes: 0,
              label: "更新包",
              pctStart: 20,
              pctEnd: 70
            )
            let sha = try IosTarGzExtractor.sha256Hex(of: tmpArchive)
            guard sha == requiredSha else {
              throw IosArchiveError.sha256Mismatch(expected: requiredSha, actual: sha)
            }
            let stage = self.runtimeRoot.appendingPathComponent("gbridge.upgrade.\(UUID().uuidString)")
            defer { try? self.fm.removeItem(at: stage) }
            try IosTarGzExtractor.extractTarGz(from: tmpArchive, to: stage, expectedSha256: requiredSha)
            let pkgRoot = self.fm.fileExists(atPath: stage.appendingPathComponent("package/package.json").path)
              ? stage.appendingPathComponent("package")
              : stage
            guard self.fm.fileExists(atPath: pkgRoot.appendingPathComponent("lib/index.js").path) else {
              return ["ok": false, "error": "归档内未找到有效的 dsh-gbridge 插件结构"]
            }
            try sha.write(to: pkgRoot.appendingPathComponent(".gbridge-sha256"), atomically: true, encoding: .utf8)
            try self.replaceDirectoryAtomically(from: pkgRoot, to: self.gbridgeDir)
            self.invalidateHomeSizeCache()
            self.emit("runtime_progress", ["percent": 100, "message": "连接桥热更新完成", "stage": "", "canCancel": false])
            self.stateLock.lock()
            let wasRunning = self.engineRunning
            self.stateLock.unlock()
            if wasRunning {
              _ = self.stopEngineSync()
              return self.startEngineSync()
            }
            self.emitRuntimeState()
            return ["ok": true, "status": self.getStatus()]
          } catch {
            self.emit("runtime_progress", ["percent": 0, "message": "", "stage": "", "canCancel": false])
            return ["ok": false, "error": error.localizedDescription]
          }
        }

        // Real A/B DSH core upgrade via native ARM64 NodeMobile installer (0% iSH dependency).
        // NEVER re-extract bundled `engineInit` archive to fake an upgrade!
        let targetVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidSemver(targetVersion) else {
          return ["ok": false, "error": "目标 DSH 版本号格式无效：\(targetVersion)"]
        }

        if let unsupported = GbNodeMobileBridge.shared.unsupportedReason {
          return ["ok": false, "error": unsupported]
        }

        self.stateLock.lock()
        if self.bootstrapActive || self.upgradeInstallActive {
          self.stateLock.unlock()
          return ["ok": false, "error": "本机运行时正在部署或更新中，请稍候"]
        }
        let curSlot = self.activeSlot
        let nextSlot = (curSlot == "slot-a") ? "slot-b" : "slot-a"
        let oldLkgSlot = self.lkgSlot
        let oldCanRollback = self.canRollback
        let oldPrevVer = self.dshPrevVersion
        self.stateLock.unlock()

        let curInfo = self.readInstalledDshPackageInfo(at: self.slotDirectory(curSlot))
        let curVer = curInfo?.version ?? ""
        if curInfo?.name == "@deepseek-ai/dsh",
           curVer == targetVersion,
           curInfo?.hasBin == true {
          return [
            "ok": true,
            "alreadyInstalled": true,
            "dshVersion": curVer,
            "message": "当前已是 DSH v\(curVer)，无需重复更新",
            "status": self.getStatus(),
          ]
        }

        let minUpgradeBytes: Int64 = 128 * 1024 * 1024
        if let avail = self.availableDiskBytes(for: self.slotsDir), avail < minUpgradeBytes {
          let availMB = max(0, avail / (1024 * 1024))
          return ["ok": false, "error": "可用存储空间不足（升级 DSH v\(targetVersion) 至少需要 128 MB，当前约 \(availMB) MB）"]
        }

        self.stateLock.lock()
        self.bootstrapActive = true
        self.upgradeInstallActive = true
        self.bootstrapCancelled = false
        self.stateLock.unlock()
        self.emitRuntimeState()

        let clearUpgradeFlags = {
          self.stateLock.lock()
          self.bootstrapActive = false
          self.upgradeInstallActive = false
          self.bootstrapCancelled = false
          self.stateLock.unlock()
        }

        let stage = self.slotsDir.appendingPathComponent("\(nextSlot).stage.\(UUID().uuidString)")
        defer {
          try? self.fm.removeItem(at: stage)
          clearUpgradeFlags()
        }

        do {
          if let manifest {
            try self.syncBundledOverlaysIfNeeded(manifest: manifest)
          }
          try self.ensureSupervisorRunning()
        } catch {
          clearUpgradeFlags()
          self.emit("runtime_progress", ["percent": 0, "message": "", "stage": "", "canCancel": false])
          self.emitRuntimeState()
          let msg = error.localizedDescription.isEmpty ? "无法启动 NodeMobile 宿主守护线程" : error.localizedDescription
          return ["ok": false, "error": msg]
        }

        self.emit("runtime_progress", [
          "percent": 6,
          "message": "正在通过原生 NodeMobile 安装 DSH v\(targetVersion)…",
          "stage": "upgrade_download",
          "canCancel": true,
        ])
        self.appendLog("[grassbag-ios] 开始 A/B 核心升级：v\(curVer.isEmpty ? "unknown" : curVer) -> v\(targetVersion) (targetSlot=\(nextSlot))")

        let installResp = self.callSupervisor(
          method: "POST",
          path: "/v1/worker/install-dsh",
          body: [
            "version": targetVersion,
            "stageDir": stage.path,
          ],
          timeoutSec: 300.0
        )

        self.stateLock.lock()
        let wasCancelled = self.bootstrapCancelled
        self.stateLock.unlock()
        if wasCancelled || (installResp?["cancelled"] as? Bool) == true {
          try? self.fm.removeItem(at: stage)
          clearUpgradeFlags()
          self.emit("runtime_progress", ["percent": 0, "message": "已取消 DSH 更新", "stage": "", "canCancel": false])
          self.emitRuntimeState()
          return ["ok": false, "cancelled": true, "error": "已取消 DSH 更新"]
        }

        guard let installResp, (installResp["ok"] as? Bool) == true else {
          try? self.fm.removeItem(at: stage)
          clearUpgradeFlags()
          let errMsg = (installResp?["error"] as? String) ?? "通过原生 NodeMobile 下载安装 DSH v\(targetVersion) 失败"
          self.appendLog("[grassbag-ios] DSH v\(targetVersion) 安装失败：\(errMsg)")
          self.emit("runtime_progress", ["percent": 0, "message": "", "stage": "", "canCancel": false])
          self.emitRuntimeState()
          return ["ok": false, "error": errMsg]
        }

        // Independent Swift-side verification of staged slot before touching active slot
        self.emit("runtime_progress", [
          "percent": 82,
          "message": "正在独立校验 DSH v\(targetVersion) 槽位完整性…",
          "stage": "upgrade_verify",
          "canCancel": false,
        ])
        guard let stagedInfo = self.readInstalledDshPackageInfo(at: stage),
              stagedInfo.name == "@deepseek-ai/dsh",
              stagedInfo.version == targetVersion,
              stagedInfo.hasBin else {
          let actualDesc = self.readInstalledDshVersion(at: stage) ?? "缺失或缺少 lib/bin.js"
          try? self.fm.removeItem(at: stage)
          clearUpgradeFlags()
          let errMsg = "DSH v\(targetVersion) 槽位独立校验失败（检测到：\(actualDesc)），已取消切换"
          self.appendLog("[grassbag-ios] \(errMsg)")
          self.emit("runtime_progress", ["percent": 0, "message": "", "stage": "", "canCancel": false])
          self.emitRuntimeState()
          return ["ok": false, "error": errMsg]
        }

        let dest = self.slotDirectory(nextSlot)
        let rollbackToPreviousSlot: (String) -> [String: Any] = { reason in
          self.appendLog("[grassbag-ios] 升级至 DSH v\(targetVersion) 校验失败（\(reason)），正在自动回滚至 \(curSlot) (v\(curVer))…")
          self.emit("runtime_progress", [
            "percent": 0,
            "message": "升级验证失败，正在自动回滚至原版本…",
            "stage": "upgrade_rollback",
            "canCancel": false,
          ])
          self.stateLock.lock()
          self.activeSlot = curSlot
          self.lkgSlot = oldLkgSlot
          self.canRollback = oldCanRollback
          self.dshPrevVersion = oldPrevVer
          self.savePersistedState()
          self.stateLock.unlock()

          _ = self.stopEngineSync()
          try? self.fm.removeItem(at: stage)
          if oldLkgSlot != nextSlot {
            try? self.fm.removeItem(at: dest)
          }
          self.invalidateHomeSizeCache()
          _ = self.startEngineSync()
          clearUpgradeFlags()
          self.emit("runtime_progress", ["percent": 0, "message": "", "stage": "", "canCancel": false])
          self.emitRuntimeState()
          let prevDisplay = curVer.isEmpty ? curSlot : "v\(curVer)"
          return [
            "ok": false,
            "rolledBack": true,
            "error": "升级至 DSH v\(targetVersion) 验证失败（\(reason)），已自动回滚至 \(prevDisplay)",
            "status": self.getStatus(),
          ]
        }

        do {
          self.emit("runtime_progress", [
            "percent": 88,
            "message": "正在原子切换至备用槽位 \(nextSlot)…",
            "stage": "upgrade_switch",
            "canCancel": false,
          ])
          try self.replaceDirectoryAtomically(from: stage, to: dest)
        } catch {
          try? self.fm.removeItem(at: stage)
          clearUpgradeFlags()
          self.emit("runtime_progress", ["percent": 0, "message": "", "stage": "", "canCancel": false])
          self.emitRuntimeState()
          return ["ok": false, "error": "原子替换备用槽位失败：\(error.localizedDescription)"]
        }

        self.stateLock.lock()
        self.lkgSlot = curSlot
        self.activeSlot = nextSlot
        self.canRollback = true
        self.dshPrevVersion = curVer
        self.savePersistedState()
        self.stateLock.unlock()
        self.invalidateHomeSizeCache()

        // Restart Worker on new slot and verify `/gbridge/v1/capabilities` reports `dshVersion == targetVersion`
        self.emit("runtime_progress", [
          "percent": 92,
          "message": "正在重启本机引擎并验证 DSH v\(targetVersion)…",
          "stage": "upgrade_restart",
          "canCancel": false,
        ])
        _ = self.stopEngineSync()
        let startRes = self.startEngineSync()
        guard (startRes["ok"] as? Bool) == true else {
          let errReason = (startRes["error"] as? String) ?? "新槽位 Worker 启动失败"
          return rollbackToPreviousSlot(errReason)
        }

        self.stateLock.lock()
        let liveUrl = self.bridgeHttpUrl
        let liveTok = self.bridgeToken
        self.stateLock.unlock()

        let cap = self.probeGbridgeCapabilitiesInfo(baseUrl: liveUrl, token: liveTok)
        guard cap.ok else {
          return rollbackToPreviousSlot("新槽位连接桥探活失败")
        }
        guard cap.dshVersion == targetVersion else {
          return rollbackToPreviousSlot("探活版本不匹配（期望 v\(targetVersion)，实际 \(cap.dshVersion ?? "unknown")）")
        }

        self.invalidateHomeSizeCache()
        clearUpgradeFlags()
        self.appendLog("[grassbag-ios] A/B 核心升级完成：v\(curVer.isEmpty ? "unknown" : curVer) -> v\(targetVersion) (slot=\(nextSlot))")
        self.emit("runtime_progress", [
          "percent": 100,
          "message": "已切换至 DSH v\(targetVersion)（\(nextSlot)）",
          "stage": "",
          "canCancel": false,
        ])
        self.emitRuntimeState()
        return [
          "ok": true,
          "dshVersion": targetVersion,
          "previousVersion": curVer,
          "activeSlot": nextSlot,
          "status": self.getStatus(),
        ]
      }
      completion(res)
    }
  }

  public func rollbackLkg(completion: @escaping ([String: Any]) -> Void) {
    workerQueue.async {
      self.stateLock.lock()
      let lkg = self.lkgSlot
      let cur = self.activeSlot
      guard self.canRollback && lkg != cur && self.isSlotExtracted(lkg) else {
        self.stateLock.unlock()
        completion(["ok": false, "error": "当前没有可回退的备用槽位"])
        return
      }
      self.activeSlot = lkg
      self.canRollback = false
      self.savePersistedState()
      let wasRunning = self.engineRunning
      self.stateLock.unlock()
      self.invalidateHomeSizeCache()

      if wasRunning {
        _ = self.stopEngineSync()
        completion(self.startEngineSync())
      } else {
        self.emitRuntimeState()
        completion(["ok": true, "status": self.getStatus()])
      }
    }
  }

  public func setExecutorMode(_ mode: String) -> [String: Any] {
    return getStatus()
  }

  public func setSystemProxy(_ enabled: Bool) -> [String: Any] {
    stateLock.lock()
    useSystemProxy = enabled
    savePersistedState()
    stateLock.unlock()
    emitRuntimeState()
    notifyWorkerNetworkChanged(reason: "proxy_toggle", force: true)
    return ["ok": true, "status": getStatus()]
  }

  public func installToolkit(id: String, packages: [String], completion: @escaping ([String: Any]) -> Void) {
    workerQueue.async {
      guard self.isIshAvailable else {
        completion(["ok": false, "error": Self.ishDisabledMessage])
        return
      }
      if !self.isContainerExtracted() {
        let bootRes = self.performBootstrapSync(forceExtractContainer: false, forceExtractSlot: false)
        if (bootRes["ok"] as? Bool) != true {
          completion(bootRes)
          return
        }
      }
      do {
        try self.ensureIshBooted()
      } catch {
        let msg = error.localizedDescription.isEmpty ? "启动 iSH-ARM64 Alpine 容器失败" : error.localizedDescription
        completion(["ok": false, "error": msg])
        return
      }

      // Map Debian/Ubuntu package names to Alpine `apk` equivalents where needed
      let apkMap: [String: String] = [
        "python3-pip": "py3-pip",
        "python3-venv": "python3",
        "fd-find": "fd",
        "openssh-client": "openssh-client",
        "sqlite3": "sqlite",
        "build-essential": "build-base",
      ]
      var apkPkgs: [String] = []
      for p in packages {
        let clean = p.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { continue }
        guard Self.isValidApkPackageName(clean) else {
          completion(["ok": false, "error": "非法工具包名称：\(clean)"])
          return
        }
        let mapped = apkMap[clean] ?? clean
        guard Self.isValidApkPackageName(mapped) else {
          completion(["ok": false, "error": "非法工具包名称：\(mapped)"])
          return
        }
        apkPkgs.append(mapped)
      }
      if apkPkgs.isEmpty {
        apkPkgs = ["git", "curl", "jq", "ripgrep", "bash", "python3"]
      }

      self.emit("runtime_progress", [
        "percent": 25,
        "message": "正在通过 Alpine apk 安装工具包（\(apkPkgs.joined(separator: ", "))）…",
        "stage": "toolkit_\(id)",
        "canCancel": false,
      ])

      var argv = ["apk", "add", "--no-cache", "--"]
      argv.append(contentsOf: apkPkgs)

      let sem = DispatchSemaphore(value: 0)
      let outputLock = NSLock()
      var exitStatus: Int32 = -1
      var errText = ""

      let pid = GbIshBridge.shared.executeArgv(
        argv,
        cwd: "/root",
        environment: nil,
        stdinData: nil,
        onStdout: { [weak self = self] data in
          if let s = String(data: data, encoding: .utf8) {
            self?.appendLog("[apk] \(s)")
          }
        },
        onStderr: { [weak self = self] data in
          if let s = String(data: data, encoding: .utf8) {
            outputLock.lock()
            if errText.utf8.count < 64 * 1024 {
              errText += s
            }
            outputLock.unlock()
            self?.appendLog("[apk] \(s)")
          }
        },
        onExit: { code in
          outputLock.lock()
          exitStatus = code
          outputLock.unlock()
          sem.signal()
        }
      )

      if pid < 0 {
        self.emit("runtime_progress", ["percent": 0, "message": "", "stage": "", "canCancel": false])
        completion(["ok": false, "error": "无法在 Alpine 容器内启动 apk"])
        return
      }

      let waitOutcome = sem.wait(timeout: .now() + 300)
      if waitOutcome == .timedOut {
        self.appendLog("[apk] 安装超时（300 秒），正在终止进程组 pid=\(pid)")
        _ = GbIshBridge.shared.signalProcessGroup(pid, signalName: "SIGTERM")
        if sem.wait(timeout: .now() + 3) == .timedOut {
          _ = GbIshBridge.shared.signalProcessGroup(pid, signalName: "SIGKILL")
          _ = sem.wait(timeout: .now() + 2)
        }
        self.emit("runtime_progress", ["percent": 0, "message": "工具包安装超时", "stage": "", "canCancel": false])
        completion(["ok": false, "error": "apk 安装超时（超过 300 秒），已强制终止"])
        return
      }

      self.emit("runtime_progress", ["percent": 100, "message": "工具包安装结束", "stage": "", "canCancel": false])

      outputLock.lock()
      let finalExitStatus = exitStatus
      let finalErrText = errText
      outputLock.unlock()

      if finalExitStatus == 0 {
        self.stateLock.lock()
        if !id.isEmpty && !self.installedToolkits.contains(id) {
          self.installedToolkits.append(id)
        }
        self.toolkitInventoryComplete = true
        self.savePersistedState()
        let toolkitsSnapshot = self.installedToolkits
        self.stateLock.unlock()
        self.emitRuntimeState()
        completion(["ok": true, "installedToolkits": toolkitsSnapshot, "status": self.getStatus()])
      } else {
        completion(["ok": false, "error": finalErrText.isEmpty ? "apk 安装失败 (exit=\(finalExitStatus))" : finalErrText])
      }
    }
  }

  // MARK: - Encrypted Backup Export / List / Preview / Restore

  private enum BackupFileValidationError: LocalizedError {
    case invalidPath
    case notRegularFile
    case tooLarge(maxMB: Int)
    case unreadable

    var errorDescription: String? {
      switch self {
      case .invalidPath:
        return "备份路径不在允许的备份目录内"
      case .notRegularFile:
        return "备份目标不是有效的普通文件"
      case .tooLarge(let maxMB):
        return "备份文件超过 \(maxMB) MB 上限"
      case .unreadable:
        return "无法读取备份文件"
      }
    }
  }

  private enum BackupRestoreValidationError: LocalizedError {
    case tooManyEntries(count: Int, maxCount: Int)
    case invalidEntryPath(String)
    case duplicateNormalizedPath(String)
    case invalidBase64(String)
    case singleFileTooLarge(path: String, maxMB: Int)
    case totalSizeTooLarge(maxMB: Int)
    case symlinkNotAllowed(String)
    case pathEscapesHome(String)

    var errorDescription: String? {
      switch self {
      case let .tooManyEntries(count, maxCount):
        return "备份包含 \(count) 个条目，超过上限 \(maxCount)"
      case let .invalidEntryPath(path):
        return "备份包含非法路径条目：\(path)"
      case let .duplicateNormalizedPath(path):
        return "备份包含重复的规范化路径条目：\(path)"
      case let .invalidBase64(path):
        return "备份条目内容编码无效：\(path)"
      case let .singleFileTooLarge(path, maxMB):
        return "备份条目 \(path) 超过单文件 \(maxMB) MB 上限"
      case let .totalSizeTooLarge(maxMB):
        return "备份解压总大小超过 \(maxMB) MB 上限"
      case let .symlinkNotAllowed(path):
        return "备份恢复目标路径包含符号链接，已拒绝：\(path)"
      case let .pathEscapesHome(path):
        return "备份恢复目标路径越界，已拒绝：\(path)"
      }
    }
  }

  private struct ValidatedBackupRestoreEntry {
    let cleanRel: String
    let data: Data
  }

  private static func normalizeBackupEntryRelativePath(_ raw: String) -> String? {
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

  private static func validateBackupRestoreEntries(
    _ files: [String: String],
    maxEntryCount: Int = backupMaxEntryCount,
    maxSingleFileBytes: Int = backupMaxSingleFileBytes,
    maxTotalUncompressedBytes: Int = backupMaxTotalUncompressedBytes
  ) throws -> [ValidatedBackupRestoreEntry] {
    guard files.count <= maxEntryCount else {
      throw BackupRestoreValidationError.tooManyEntries(count: files.count, maxCount: maxEntryCount)
    }
    let maxBase64Chars = ((maxSingleFileBytes + 2) / 3) * 4
    let singleLimitMB = max(1, maxSingleFileBytes / (1024 * 1024))
    let totalLimitMB = max(1, maxTotalUncompressedBytes / (1024 * 1024))
    var totalUncompressedBytes = 0
    var seenCleanPaths = Set<String>()
    var validated: [ValidatedBackupRestoreEntry] = []
    validated.reserveCapacity(files.count)

    for rel in files.keys.sorted() {
      guard let b64 = files[rel] else { continue }
      guard let cleanRel = normalizeBackupEntryRelativePath(rel) else {
        throw BackupRestoreValidationError.invalidEntryPath(rel)
      }
      guard seenCleanPaths.insert(cleanRel).inserted else {
        throw BackupRestoreValidationError.duplicateNormalizedPath(cleanRel)
      }
      if b64.utf8.count > maxBase64Chars {
        throw BackupRestoreValidationError.singleFileTooLarge(path: cleanRel, maxMB: singleLimitMB)
      }
      guard let fileBytes = Data(base64Encoded: b64) else {
        throw BackupRestoreValidationError.invalidBase64(cleanRel)
      }
      guard fileBytes.count <= maxSingleFileBytes else {
        throw BackupRestoreValidationError.singleFileTooLarge(path: cleanRel, maxMB: singleLimitMB)
      }
      let (nextTotal, overflow) = totalUncompressedBytes.addingReportingOverflow(fileBytes.count)
      guard !overflow, nextTotal <= maxTotalUncompressedBytes else {
        throw BackupRestoreValidationError.totalSizeTooLarge(maxMB: totalLimitMB)
      }
      totalUncompressedBytes = nextTotal
      validated.append(ValidatedBackupRestoreEntry(cleanRel: cleanRel, data: fileBytes))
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
        throw BackupRestoreValidationError.invalidEntryPath(entry.cleanRel)
      }
    }
    return validated
  }

  private static func validateBackupRestoreTargetPath(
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
          throw BackupRestoreValidationError.symlinkNotAllowed(cleanRel)
        }
        if idx < components.count - 1 {
          if mode != S_IFDIR {
            throw BackupRestoreValidationError.invalidEntryPath(cleanRel)
          }
        } else if mode == S_IFDIR {
          throw BackupRestoreValidationError.invalidEntryPath(cleanRel)
        }
      }
    }

    let target = canonicalHomeURL.appendingPathComponent(cleanRel).standardizedFileURL
    let parent = target.deletingLastPathComponent()
    let preParentCanon = parent.resolvingSymlinksInPath().standardizedFileURL.path
    guard stripPathPrefix(preParentCanon, prefixDir: canonicalHomeDir) != nil else {
      throw BackupRestoreValidationError.pathEscapesHome(cleanRel)
    }
    let targetCanon = target.resolvingSymlinksInPath().standardizedFileURL.path
    guard let relAfterResolve = stripPathPrefix(targetCanon, prefixDir: canonicalHomeDir),
          !relAfterResolve.isEmpty else {
      throw BackupRestoreValidationError.pathEscapesHome(cleanRel)
    }
    return (target, parent)
  }

  private static func makeEncryptedBackupFilename(now: Date = Date(), randomSuffix: String? = nil) -> String {
    let stampMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
    let suffix = randomSuffix ?? randomHexToken(byteCount: 4)
    return "GrassBag-iOS-Backup-\(stampMs)-\(suffix).gbag.enc"
  }

  private static func readBoundedRegularFileData(at url: URL, maxBytes: Int, rejectSymlink: Bool = true) -> Data? {
    return IosOffloadAndProxyHardening.readBoundedRegularFileData(
      at: url,
      maxBytes: maxBytes,
      rejectSymlink: rejectSymlink
    )
  }

  private func readValidatedBackupArchiveData(atPath path: String) throws -> Data {
    guard !path.isEmpty, !path.contains("\0") else {
      throw BackupFileValidationError.invalidPath
    }
    let candidateURL = URL(fileURLWithPath: path)
    let rawVals = try? candidateURL.resourceValues(forKeys: [.isSymbolicLinkKey])
    if rawVals?.isSymbolicLink == true {
      throw BackupFileValidationError.invalidPath
    }
    var lst = stat()
    if lstat(candidateURL.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
      throw BackupFileValidationError.invalidPath
    }

    let canonicalBackupsDir = backupsDir.resolvingSymlinksInPath().standardizedFileURL.path
    let canonicalCandidateURL = candidateURL.resolvingSymlinksInPath().standardizedFileURL
    guard let rel = Self.stripPathPrefix(canonicalCandidateURL.path, prefixDir: canonicalBackupsDir),
          !rel.isEmpty else {
      throw BackupFileValidationError.invalidPath
    }

    guard let vals = try? canonicalCandidateURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else {
      throw BackupFileValidationError.unreadable
    }
    guard vals.isSymbolicLink != true, vals.isRegularFile == true else {
      throw BackupFileValidationError.notRegularFile
    }
    if let fileSize = vals.fileSize, fileSize > Self.backupMaxEncryptedArchiveBytes {
      throw BackupFileValidationError.tooLarge(maxMB: Self.backupMaxEncryptedArchiveBytes / (1024 * 1024))
    }

    guard let data = Self.readBoundedRegularFileData(
      at: canonicalCandidateURL,
      maxBytes: Self.backupMaxEncryptedArchiveBytes,
      rejectSymlink: true
    ) else {
      var st = stat()
      if lstat(canonicalCandidateURL.path, &st) == 0 && Int64(st.st_size) > Int64(Self.backupMaxEncryptedArchiveBytes) {
        throw BackupFileValidationError.tooLarge(maxMB: Self.backupMaxEncryptedArchiveBytes / (1024 * 1024))
      }
      throw BackupFileValidationError.unreadable
    }
    return data
  }

  public func exportEncryptedBackup(passphrase: String) -> [String: Any] {
    guard passphrase.count >= 4 else {
      return ["ok": false, "error": "备份口令至少需要 4 个字符"]
    }
    do {
      var filesDict: [String: String] = [:]
      var count = 0
      var totalUncompressedBytes = 0
      let canonicalHomeDir = homeDir.resolvingSymlinksInPath().standardizedFileURL.path
      if let enumerator = fm.enumerator(
        at: homeDir,
        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]
      ) {
        for case let fileURL as URL in enumerator {
          if count >= Self.backupMaxEntryCount {
            break
          }
          autoreleasepool {
            var lst = stat()
            if lstat(fileURL.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
              enumerator.skipDescendants()
              return
            }
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]) else {
              return
            }
            if vals.isSymbolicLink == true {
              enumerator.skipDescendants()
              return
            }

            let fileCanonPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard let rel = Self.stripPathPrefix(fileCanonPath, prefixDir: canonicalHomeDir),
                  !rel.isEmpty else {
              if vals.isDirectory == true {
                enumerator.skipDescendants()
              }
              return
            }
            if rel == ".cache" || rel.hasPrefix(".cache/") || rel == "node_modules" || rel.hasPrefix("node_modules/") || rel.contains("/node_modules/") {
              if vals.isDirectory == true {
                enumerator.skipDescendants()
              }
              return
            }
            guard vals.isRegularFile == true else {
              return
            }

            let remainingTotalBytes = Self.backupMaxTotalUncompressedBytes - totalUncompressedBytes
            guard remainingTotalBytes >= 0 else { return }
            if let fileSize = vals.fileSize {
              if fileSize < 0 || fileSize > Self.backupMaxSingleFileBytes || fileSize > remainingTotalBytes {
                return
              }
            }

            let maxAllowedForFile = min(Self.backupMaxSingleFileBytes, remainingTotalBytes)
            guard let data = Self.readBoundedRegularFileData(
              at: fileURL,
              maxBytes: maxAllowedForFile,
              rejectSymlink: true
            ) else {
              return
            }
            guard data.count <= Self.backupMaxSingleFileBytes,
                  totalUncompressedBytes + data.count <= Self.backupMaxTotalUncompressedBytes else {
              return
            }
            totalUncompressedBytes += data.count
            filesDict[rel] = data.base64EncodedString()
            count += 1
          }
        }
      }
      stateLock.lock()
      let curSlot = activeSlot
      stateLock.unlock()
      let formatter = ISO8601DateFormatter()
      let payload: [String: Any] = [
        "format": "grassbag-ios-backup-v1",
        "createdAt": formatter.string(from: Date()),
        "fileCount": count,
        "dshVersion": readInstalledDshVersion(slot: curSlot) ?? "0.3.0-rc.2",
        "files": filesDict,
      ]
      let plain = try JSONSerialization.data(withJSONObject: payload)
      let encrypted = try IosTarGzExtractor.encryptBackupBundle(plainJsonData: plain, passphrase: passphrase)
      let outFile = backupsDir.appendingPathComponent(Self.makeEncryptedBackupFilename())
      try encrypted.write(to: outFile, options: .atomic)
      return [
        "ok": true,
        "path": outFile.path,
        "filename": outFile.lastPathComponent,
        "bytes": encrypted.count,
        "fileCount": count,
      ]
    } catch {
      return ["ok": false, "error": error.localizedDescription]
    }
  }

  public func listEncryptedBackups() -> [String: Any] {
    let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
    let urls = (try? fm.contentsOfDirectory(at: backupsDir, includingPropertiesForKeys: keys)) ?? []
    let canonicalBackupsDir = backupsDir.resolvingSymlinksInPath().standardizedFileURL.path
    var items: [[String: Any]] = []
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
      guard let rel = Self.stripPathPrefix(canonicalPath, prefixDir: canonicalBackupsDir),
            !rel.isEmpty else {
        continue
      }
      items.append([
        "path": u.path,
        "filename": u.lastPathComponent,
        "bytes": vals.fileSize ?? Int(lst.st_size),
        "modifiedMs": Int64((vals.contentModificationDate ?? Date()).timeIntervalSince1970 * 1000),
      ])
    }
    items.sort { (($0["modifiedMs"] as? Int64) ?? 0) > (($1["modifiedMs"] as? Int64) ?? 0) }
    return ["ok": true, "backups": items]
  }

  public func previewEncryptedBackup(path: String, passphrase: String) -> [String: Any] {
    do {
      let data = try readValidatedBackupArchiveData(atPath: path)
      let plain = try IosTarGzExtractor.decryptBackupBundle(encryptedData: data, passphrase: passphrase)
      guard let obj = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any] else {
        return ["ok": false, "error": "备份元数据解析失败"]
      }
      return [
        "ok": true,
        "createdAt": obj["createdAt"] ?? "",
        "fileCount": obj["fileCount"] ?? 0,
        "dshVersion": obj["dshVersion"] ?? "",
      ]
    } catch let err as BackupFileValidationError {
      return ["ok": false, "error": err.localizedDescription]
    } catch {
      return ["ok": false, "error": "口令不正确或备份文件已损坏"]
    }
  }

  public func restoreEncryptedBackup(path: String, passphrase: String, completion: @escaping ([String: Any]) -> Void) {
    workerQueue.async {
      self.engineLifecycleLock.lock()
      defer { self.engineLifecycleLock.unlock() }
      var engineStoppedForRestore = false
      var wroteAnyFile = false
      let restoreEngineAndCacheIfNeeded = {
        if wroteAnyFile {
          self.invalidateHomeSizeCache()
          wroteAnyFile = false
        }
        if engineStoppedForRestore {
          engineStoppedForRestore = false
          _ = self.startEngineSync()
        }
      }
      defer { restoreEngineAndCacheIfNeeded() }
      do {
        let data = try self.readValidatedBackupArchiveData(atPath: path)
        let plain = try IosTarGzExtractor.decryptBackupBundle(encryptedData: data, passphrase: passphrase)
        guard let obj = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
              let files = obj["files"] as? [String: String] else {
          completion(["ok": false, "error": "备份内容无效"])
          return
        }

        // Pre-validate all backup entries and target paths BEFORE stopping the running engine.
        let validatedEntries = try Self.validateBackupRestoreEntries(files)
        let canonicalHomeURL = self.homeDir.resolvingSymlinksInPath().standardizedFileURL
        let canonicalHomeDir = canonicalHomeURL.path
        var plannedWrites: [(entry: ValidatedBackupRestoreEntry, target: URL, parent: URL)] = []
        plannedWrites.reserveCapacity(validatedEntries.count)
        for entry in validatedEntries {
          let resolved = try Self.validateBackupRestoreTargetPath(
            cleanRel: entry.cleanRel,
            canonicalHomeURL: canonicalHomeURL
          )
          plannedWrites.append((entry: entry, target: resolved.target, parent: resolved.parent))
        }

        self.stateLock.lock()
        let wasRunning = self.engineRunning
        self.stateLock.unlock()
        if wasRunning {
          _ = self.stopEngineSync()
          engineStoppedForRestore = true
        }

        var restored = 0
        for item in plannedWrites {
          try autoreleasepool {
            _ = try Self.validateBackupRestoreTargetPath(
              cleanRel: item.entry.cleanRel,
              canonicalHomeURL: canonicalHomeURL
            )
            try self.fm.createDirectory(at: item.parent, withIntermediateDirectories: true)
            let postParentCanon = item.parent.resolvingSymlinksInPath().standardizedFileURL.path
            guard Self.stripPathPrefix(postParentCanon, prefixDir: canonicalHomeDir) != nil else {
              throw BackupRestoreValidationError.pathEscapesHome(item.entry.cleanRel)
            }
            var st = stat()
            if lstat(item.target.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
              throw BackupRestoreValidationError.symlinkNotAllowed(item.entry.cleanRel)
            }
            let targetCanon = item.target.resolvingSymlinksInPath().standardizedFileURL.path
            guard let relAfterResolve = Self.stripPathPrefix(targetCanon, prefixDir: canonicalHomeDir),
                  !relAfterResolve.isEmpty else {
              throw BackupRestoreValidationError.pathEscapesHome(item.entry.cleanRel)
            }
            try item.entry.data.write(to: item.target, options: .atomic)
            wroteAnyFile = true
            restored += 1
          }
        }
        restoreEngineAndCacheIfNeeded()
        completion(["ok": true, "restoredFiles": restored])
      } catch {
        restoreEngineAndCacheIfNeeded()
        completion(["ok": false, "error": "恢复失败：\(error.localizedDescription)"])
      }
    }
  }

  // MARK: - Interactive Multi-Tab POSIX PTY (`term.*` for Flutter xterm)

  public func startLocalShell(tabId: String, cwd: String?, cols: Int, rows: Int) -> [String: Any] {
    do {
      try ensureIshBooted()
    } catch {
      return ["ok": false, "error": error.localizedDescription.isEmpty ? "Alpine 容器启动失败" : error.localizedDescription]
    }

    let guestCwd: String
    if let rawCwd = cwd, !rawCwd.isEmpty {
      if let rel = Self.stripPathPrefix(rawCwd, prefixDir: homeDir.path) {
        guestCwd = rel.isEmpty ? "/root" : "/root/\(rel)"
      } else if rawCwd.hasPrefix("/") {
        guestCwd = rawCwd
      } else {
        guestCwd = "/root/workspace"
      }
    } else {
      guestCwd = "/root/workspace"
    }

    let ok = GbIshBridge.shared.openPtyTab(
      tabId,
      cwd: guestCwd,
      cols: Int32(cols),
      rows: Int32(rows),
      environment: [
        "IOS_NATIVE_RPC_PORT": "\(activeRpcPort())",
        "IOS_NATIVE_RPC_TOKEN": nativeRpcToken,
      ],
      onOutput: { [weak self] chunk in
        let str = String(decoding: chunk, as: UTF8.self)
        self?.emit("local_term_data", ["tabId": tabId, "data": str])
      },
      onExit: { [weak self] code in
        self?.emit("local_term_exit", ["tabId": tabId, "exitCode": Int(code)])
      }
    )

    if ok {
      emit("local_term_mode", ["tabId": tabId, "isPty": true])
      return ["ok": true, "tabId": tabId, "isPty": true, "mode": "pty", "cwd": guestCwd]
    }
    return ["ok": false, "error": "无法在 Alpine 容器中分配 PTY 终端"]
  }

  public func writeLocalShell(tabId: String, data: String) -> Bool {
    guard let utf8 = data.data(using: .utf8) else { return false }
    return GbIshBridge.shared.writePtyTab(tabId, data: utf8)
  }

  public func resizeLocalShell(tabId: String, cols: Int, rows: Int) -> Bool {
    return GbIshBridge.shared.resizePtyTab(tabId, cols: Int32(cols), rows: Int32(rows))
  }

  public func signalLocalShell(tabId: String, signal: String) -> Bool {
    return GbIshBridge.shared.signalPtyTab(tabId, signalName: signal)
  }

  public func closeLocalShell(tabId: String) {
    GbIshBridge.shared.closePtyTab(tabId)
  }

  // MARK: - Internal Native RPC Server (iSH Streaming, Sharp ImageIO & Native Offloads)

  private func startNativeRpcServer() {
    stateLock.lock()
    if let srv = rpcServer, srv.port > 0 {
      stateLock.unlock()
      return
    }
    let srv = IosLocalHttpServer(token: nativeRpcToken) { [weak self] req in
      guard let self else { return .json(500, ["ok": false, "error": "disposed"]) }
      return self.handleRpcRequest(req)
    }
    _ = srv.start()
    self.rpcServer = srv
    stateLock.unlock()
  }

  private func handleRpcRequest(_ req: IosLocalHttpRequest) -> IosLocalHttpResponse {
    switch (req.method, req.path) {
    case ("POST", "/v1/host/event"):
      guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
            let type = obj["type"] as? String else {
        return .json(400, ["ok": false])
      }
      let data = (obj["data"] as? [String: Any]) ?? [:]
      handleSupervisorEvent(type: type, data: data)
      return .json(200, ["ok": true])

    case ("POST", "/v1/ish/exec-stream"):
      guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
            let argv = obj["argv"] as? [String], !argv.isEmpty else {
        return .json(400, ["ok": false, "error": "invalid argv"])
      }
      let jobId = (obj["jobId"] as? String) ?? UUID().uuidString
      let cwd = (obj["cwd"] as? String) ?? "/root/workspace"
      let env = obj["env"] as? [String: String]
      let stdinB64 = (obj["stdinBase64"] as? String) ?? ""
      let stdinData = stdinB64.isEmpty ? nil : Data(base64Encoded: stdinB64)

      return .stream { [weak self] writer in
        guard let self else {
          writer.finish()
          return
        }
        do {
          try self.ensureIshBooted()
        } catch {
          let errMsg = error.localizedDescription.isEmpty ? "Failed to lazily boot iSH-ARM64 Alpine container" : error.localizedDescription
          writer.writeNdjson(["type": "error", "error": errMsg, "exitCode": 127])
          writer.writeNdjson(["type": "exit", "exitCode": 127])
          writer.finish()
          return
        }
        self.jobLock.lock()
        self.activeIshJobs[jobId] = IshJobEntry()
        self.jobLock.unlock()

        let pid = GbIshBridge.shared.executeArgv(
          argv,
          cwd: cwd,
          environment: env,
          stdinData: stdinData,
          onStdout: { chunk in
            writer.writeNdjson(["type": "stdout", "dataBase64": chunk.base64EncodedString()])
          },
          onStderr: { chunk in
            writer.writeNdjson(["type": "stderr", "dataBase64": chunk.base64EncodedString()])
          },
          onExit: { [weak self] code in
            if let self {
              self.jobLock.lock()
              if var entry = self.activeIshJobs[jobId] {
                if entry.pid != nil {
                  self.activeIshJobs.removeValue(forKey: jobId)
                } else {
                  entry.exited = true
                  self.activeIshJobs[jobId] = entry
                }
              }
              self.jobLock.unlock()
            }
            writer.writeNdjson(["type": "exit", "exitCode": Int(code)])
            writer.finish()
          }
        )
        if pid < 0 {
          self.jobLock.lock()
          self.activeIshJobs.removeValue(forKey: jobId)
          self.jobLock.unlock()
          writer.writeNdjson(["type": "error", "error": "Failed to spawn process in iSH-ARM64 Alpine container", "exitCode": 127])
          writer.finish()
        } else {
          var pendingSig: String?
          self.jobLock.lock()
          if var entry = self.activeIshJobs[jobId] {
            if entry.exited {
              self.activeIshJobs.removeValue(forKey: jobId)
            } else {
              entry.pid = pid
              pendingSig = entry.pendingSignal
              entry.pendingSignal = nil
              self.activeIshJobs[jobId] = entry
            }
          }
          self.jobLock.unlock()
          if let sig = pendingSig, pid > 1 {
            _ = GbIshBridge.shared.signalProcessGroup(pid, signalName: sig)
          }
        }
      }

    case ("POST", "/v1/ish/kill"):
      guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
            let jobId = obj["jobId"] as? String else {
        return .json(400, ["ok": false])
      }
      let sig = (obj["signal"] as? String) ?? "SIGTERM"
      var targetPid: Int32 = -1
      var queuedPending = false
      jobLock.lock()
      if var entry = activeIshJobs[jobId], !entry.exited {
        if let pid = entry.pid {
          targetPid = pid
        } else {
          entry.pendingSignal = sig
          activeIshJobs[jobId] = entry
          queuedPending = true
        }
      }
      jobLock.unlock()
      let ok = queuedPending || (targetPid > 1 ? GbIshBridge.shared.signalProcessGroup(targetPid, signalName: sig) : false)
      return .json(200, ["ok": ok])

    case ("POST", "/v1/ish/pty-stream"):
      guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
            let tabId = obj["tabId"] as? String else {
        return .json(400, ["ok": false])
      }
      let cwd = (obj["cwd"] as? String) ?? "/root/workspace"
      let cols = (obj["cols"] as? NSNumber)?.int32Value ?? 80
      let rows = (obj["rows"] as? NSNumber)?.int32Value ?? 24
      let env = obj["env"] as? [String: String]
      return .stream { [weak self] writer in
        guard let self else {
          writer.finish()
          return
        }
        do {
          try self.ensureIshBooted()
        } catch {
          let errMsg = error.localizedDescription.isEmpty ? Self.ishDisabledMessage : error.localizedDescription
          writer.writeNdjson(["type": "error", "error": errMsg, "exitCode": 127])
          writer.writeNdjson(["type": "exit", "exitCode": 127])
          writer.finish()
          return
        }
        let opened = GbIshBridge.shared.openPtyTab(
          tabId,
          cwd: cwd,
          cols: cols,
          rows: rows,
          environment: env,
          onOutput: { chunk in
            writer.writeNdjson(["type": "data", "dataBase64": chunk.base64EncodedString()])
          },
          onExit: { code in
            writer.writeNdjson(["type": "exit", "exitCode": Int(code)])
            writer.finish()
          }
        )
        if !opened {
          writer.writeNdjson(["type": "exit", "exitCode": 1])
          writer.finish()
        }
      }

    case ("POST", "/v1/ish/pty-write"):
      guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
            let tabId = obj["tabId"] as? String,
            let b64 = obj["dataBase64"] as? String,
            let data = Data(base64Encoded: b64) else {
        return .json(400, ["ok": false])
      }
      return .json(200, ["ok": GbIshBridge.shared.writePtyTab(tabId, data: data)])

    case ("POST", "/v1/ish/pty-resize"):
      guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
            let tabId = obj["tabId"] as? String else {
        return .json(400, ["ok": false])
      }
      let cols = (obj["cols"] as? NSNumber)?.int32Value ?? 80
      let rows = (obj["rows"] as? NSNumber)?.int32Value ?? 24
      return .json(200, ["ok": GbIshBridge.shared.resizePtyTab(tabId, cols: cols, rows: rows)])

    case ("POST", "/v1/ish/pty-signal"):
      guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
            let tabId = obj["tabId"] as? String else {
        return .json(400, ["ok": false])
      }
      let sig = (obj["signal"] as? String) ?? "SIGINT"
      return .json(200, ["ok": GbIshBridge.shared.signalPtyTab(tabId, signalName: sig)])

    case ("POST", "/v1/ish/pty-close"):
      if let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
         let tabId = obj["tabId"] as? String {
        GbIshBridge.shared.closePtyTab(tabId)
      }
      return .json(200, ["ok": true])

    case ("POST", "/v1/image/transform"):
      return handleImageTransform(req)

    case ("POST", "/v1/droid-plain"):
      return handlePlainOffload(req)

    case ("POST", "/v1/phone-control"):
      return handlePhoneControlRpc(req)

    default:
      return .json(404, ["ok": false, "error": "not_found"])
    }
  }

  private func handlePhoneControlRpc(_ req: IosLocalHttpRequest) -> IosLocalHttpResponse {
    guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any],
          let action = obj["action"] as? String, !action.isEmpty else {
      return .json(400, ["ok": false, "errorCode": "invalid_request", "error": "missing action"])
    }
    let params = (obj["params"] as? [String: Any]) ?? [:]
    let result = GbIosPhoneControlBridge.shared.handleRpcAction(action: action, params: params)
    return .json(result.status, result.body)
  }

  private func handleSupervisorEvent(type: String, data: [String: Any]) {
    switch type {
    case "supervisor_ready":
      supervisorReadyCondition.lock()
      supervisorReadySignaled = true
      supervisorReadyCondition.broadcast()
      supervisorReadyCondition.unlock()
    case "engine_log":
      if let line = data["line"] as? String {
        appendLog(line)
      }
    case "worker_booting":
      if let port = (data["port"] as? NSNumber)?.intValue, port > 0 {
        stateLock.lock()
        bridgePort = port
        bridgeHttpUrl = "http://127.0.0.1:\(port)"
        stateLock.unlock()
      }
      gbridgeReadyCondition.lock()
      gbridgeReadySignalSeq += 1
      gbridgeReadyCondition.broadcast()
      gbridgeReadyCondition.unlock()
    case "engine_web_url":
      if let url = data["dshWebUrl"] as? String, !url.isEmpty {
        stateLock.lock()
        dshWebUrl = url
        stateLock.unlock()
        emit("engine_web_url", ["dshWebUrl": url])
      }
    case "upgrade_progress":
      stateLock.lock()
      let isUpgrading = upgradeInstallActive && !bootstrapCancelled
      stateLock.unlock()
      guard isUpgrading else { return }
      let rawPct = (data["percent"] as? NSNumber)?.intValue ?? 0
      let mappedPct = max(8, min(78, 8 + Int(Double(max(0, min(100, rawPct))) * 0.70)))
      let msg = (data["message"] as? String) ?? "正在下载并安装 DSH 核心…"
      emit("runtime_progress", [
        "percent": mappedPct,
        "message": msg,
        "stage": "upgrade_download",
        "canCancel": true,
      ])
    case "worker_exited":
      let code = (data["exitCode"] as? NSNumber)?.intValue ?? 0
      stateLock.lock()
      let wasRunning = engineRunning
      engineRunning = false
      bridgeReady = false
      if wasRunning {
        engineState = "stopped"
      }
      stateLock.unlock()
      appendLog("[grassbag-ios] DSH Worker 已退出 (code=\(code))")
      emitRuntimeState()
    default:
      break
    }
  }

  private func handleImageTransform(_ req: IosLocalHttpRequest) -> IosLocalHttpResponse {
    let options: IosImageTransformBounds.QueryOptions
    switch IosImageTransformBounds.parseQueryOptions(req.query) {
    case .success(let parsed):
      options = parsed
    case .failure(let err):
      return .json(err.httpStatus, ["ok": false, "error": err.errorCode])
    }

    return autoreleasepool {
      guard let inspected = IosImageTransformBounds.inspectImageHeader(data: req.body) else {
        return .json(400, ["ok": false, "error": "invalid_image"])
      }

      let targetSize: IosImageTransformBounds.TargetSize
      switch IosImageTransformBounds.computeSafeImageTransformSize(
        sourceWidth: inspected.metadata.pixelWidth,
        sourceHeight: inspected.metadata.pixelHeight,
        exifOrientation: inspected.metadata.exifOrientation,
        requestedWidth: options.requestedWidth,
        requestedHeight: options.requestedHeight,
        withoutEnlargement: options.withoutEnlargement
      ) {
      case .success(let size):
        targetSize = size
      case .failure(let err):
        return .json(err.httpStatus, ["ok": false, "error": err.errorCode])
      }

      guard let thumbnailCgImage = IosImageTransformBounds.decodeBoundedThumbnail(
        from: inspected.source,
        targetSize: targetSize
      ) else {
        return .json(400, ["ok": false, "error": "invalid_image"])
      }

      let cgSize = CGSize(width: targetSize.width, height: targetSize.height)
      let rendererFmt = UIGraphicsImageRendererFormat()
      rendererFmt.scale = 1.0
      rendererFmt.opaque = (options.format != .png)
      rendererFmt.preferredRange = .standard
      let renderer = UIGraphicsImageRenderer(size: cgSize, format: rendererFmt)
      let sourceImage = UIImage(cgImage: thumbnailCgImage)
      let rendered = renderer.image { ctx in
        if options.format != .png {
          UIColor.white.setFill()
          ctx.fill(CGRect(origin: .zero, size: cgSize))
        }
        sourceImage.draw(in: CGRect(origin: .zero, size: cgSize))
      }

      if options.format == .png {
        if let png = rendered.pngData() {
          return .immediate(status: 200, contentType: options.format.contentType, body: png)
        }
        return .json(500, ["ok": false, "error": "encode_failed"])
      }
      if let jpg = rendered.jpegData(compressionQuality: CGFloat(options.quality) / 100.0) {
        return .immediate(status: 200, contentType: options.format.contentType, body: jpg)
      }
      return .json(500, ["ok": false, "error": "encode_failed"])
    }
  }

  private func handlePlainOffload(_ req: IosLocalHttpRequest) -> IosLocalHttpResponse {
    let bodyStr = String(decoding: req.body, as: UTF8.self)
    var form: [String: String] = [:]
    for pair in bodyStr.split(separator: "&") {
      if let eq = pair.firstIndex(of: "=") {
        form[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
      }
    }
    let action = form["action"] ?? "info"
    let guestCwd = decodeBase64Utf8(form["cwd"]) ?? "/root/workspace"
    let stdinText = decodeBase64Utf8(form["stdin"]) ?? ""
    var args: [String] = []
    if let rawArgs = form["args"], !rawArgs.isEmpty {
      for part in rawArgs.split(separator: ",") {
        if let s = decodeBase64Utf8(String(part)) {
          args.append(s)
        }
      }
    }

    switch action {
    case "node":
      // Delegate `node` inside Alpine directly to native ARM64 NodeMobile 24 Worker.
      // Strictly validate working directory and path arguments against allowed container roots.
      guard let hostCwdURL = Self.resolveAllowedGuestPath(
        guestCwd,
        homeDir: homeDir,
        sharedDocumentsDir: sharedDocumentsDir
      ) else {
        return .text(403, "Access denied: working directory outside allowed container paths: \(guestCwd)\n")
      }
      let mappedArgs: [String]
      switch Self.mapPlainOffloadNodeArgs(
        args,
        hostCwd: hostCwdURL,
        homeDir: homeDir,
        sharedDocumentsDir: sharedDocumentsDir
      ) {
      case let .success(resolvedArgs):
        mappedArgs = resolvedArgs
      case let .failure(.rejectedPath(badPath)):
        return .text(403, "Access denied: path outside allowed container paths: \(badPath)\n")
      }
      if let res = callSupervisor(
        method: "POST",
        path: "/v1/worker/exec-node",
        body: ["argv": mappedArgs, "cwd": hostCwdURL.path, "stdinText": stdinText],
        timeoutSec: 120.0
      ) {
        let out = (res["stdout"] as? String) ?? ""
        let err = (res["stderr"] as? String) ?? ""
        let code = (res["exitCode"] as? NSNumber)?.intValue ?? 0
        return .text(code == 0 ? 200 : 500, out + err)
      }
      return .text(500, "NodeMobile worker execution unavailable\n")

    case "rg":
      guard let hostCwdURL = Self.resolveAllowedGuestPath(
        guestCwd,
        homeDir: homeDir,
        sharedDocumentsDir: sharedDocumentsDir
      ) else {
        return .text(403, "Access denied: working directory outside allowed container paths: \(guestCwd)\n")
      }
      switch runFallbackSearch(args: args, cwd: hostCwdURL.path) {
      case let .success(output):
        return .text(200, output)
      case let .failure(.rejectedPath(badPath)):
        return .text(403, "Access denied: search path outside allowed container paths: \(badPath)\n")
      }

    case "info":
      let info = offloadDelegate?.offloadDeviceInfo() ?? ["platform": "iOS", "arch": "arm64"]
      let json = (try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted])) ?? Data("{}".utf8)
      return .immediate(status: 200, contentType: "application/json", body: json)

    case "clip":
      let textToWrite = !args.isEmpty ? args.joined(separator: " ") : stdinText
      if textToWrite.isEmpty {
        return .text(200, (offloadDelegate?.offloadReadClipboard() ?? "") + "\n")
      } else {
        offloadDelegate?.offloadWriteClipboard(textToWrite)
        return .text(200, "ok\n")
      }

    case "notify":
      let title = args.first ?? "GrassBag"
      let body = args.count > 1 ? args.dropFirst().joined(separator: " ") : stdinText
      offloadDelegate?.offloadNotify(title: title, body: body)
      return .text(200, "ok\n")

    case "tts":
      let text = !args.isEmpty ? args.joined(separator: " ") : stdinText
      offloadDelegate?.offloadSpeakTts(text)
      return .text(200, "ok\n")

    case "open":
      if let target = args.first, offloadDelegate?.offloadOpenUrl(target) == true {
        return .text(200, "opened \(target)\n")
      }
      return .text(400, "missing or invalid URL\n")

    case "share":
      let text = !args.isEmpty ? args.joined(separator: " ") : stdinText
      offloadDelegate?.offloadShareText(text)
      return .text(200, "ok\n")

    case "vibrate":
      offloadDelegate?.offloadVibrate()
      return .text(200, "ok\n")

    case "location":
      let loc = offloadDelegate?.offloadCurrentLocation() ?? ["available": false]
      let json = (try? JSONSerialization.data(withJSONObject: loc, options: [.prettyPrinted])) ?? Data("{}".utf8)
      return .immediate(status: 200, contentType: "application/json", body: json)

    default:
      return .text(400, "unknown action: \(action)\n")
    }
  }

  private func decodeBase64Utf8(_ b64: String?) -> String? {
    guard let b64, !b64.isEmpty, let d = Data(base64Encoded: b64) else { return nil }
    return String(data: d, encoding: .utf8)
  }

  private func runFallbackSearch(
    args: [String],
    cwd: String
  ) -> Result<String, IosOffloadAndProxyHardening.PathAccessError> {
    return IosOffloadAndProxyHardening.runFallbackSearch(
      args: args,
      cwd: cwd,
      homeDir: homeDir,
      sharedDocumentsDir: sharedDocumentsDir,
      fm: fm
    )
  }
}
#endif

// MARK: - Platform-Independent Offload Path, Fallback Search & Proxy URL Hardening (iOS + macOS testable)

internal enum IosOffloadAndProxyHardening {
  internal enum PathAccessError: Error, Equatable {
    case rejectedPath(String)
  }

  internal static let fallbackSearchMaxSingleFileBytes = 2 * 1024 * 1024
  internal static let fallbackSearchMaxTotalReadBytes = 16 * 1024 * 1024
  internal static let fallbackSearchMaxLines = 500

  /// Directory-boundary-aware path prefix stripping.
  /// Returns `""` on exact match, relative suffix when `path` is strictly under `prefixDir/`, or `nil`.
  internal static func stripPathPrefix(_ path: String, prefixDir: String) -> String? {
    let cleanPrefix = prefixDir.count > 1 && prefixDir.hasSuffix("/")
      ? String(prefixDir.dropLast())
      : prefixDir
    if path == cleanPrefix { return "" }
    let prefixWithSlash = cleanPrefix.hasSuffix("/") ? cleanPrefix : (cleanPrefix + "/")
    guard path.hasPrefix(prefixWithSlash) else { return nil }
    return String(path.dropFirst(prefixWithSlash.count))
  }

  internal static func readBoundedRegularFileData(
    at url: URL,
    maxBytes: Int,
    rejectSymlink: Bool = true
  ) -> Data? {
    guard maxBytes >= 0 else { return nil }
    if rejectSymlink {
      var lst = stat()
      guard lstat(url.path, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFREG else {
        return nil
      }
      if Int64(lst.st_size) > Int64(maxBytes) {
        return nil
      }
    } else {
      var st = stat()
      guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
        return nil
      }
      if Int64(st.st_size) > Int64(maxBytes) {
        return nil
      }
    }

    let flags = O_RDONLY | (rejectSymlink ? O_NOFOLLOW : 0)
    let fd = open(url.path, flags)
    guard fd >= 0 else { return nil }
    var fst = stat()
    if fstat(fd, &fst) != 0 || (fst.st_mode & S_IFMT) != S_IFREG || Int64(fst.st_size) > Int64(maxBytes) {
      Darwin.close(fd)
      return nil
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }

    var buffer = Data()
    let chunkSize = 256 * 1024
    do {
      while true {
        let remaining = (maxBytes + 1) - buffer.count
        guard remaining > 0 else { break }
        let toRead = min(chunkSize, remaining)
        guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
          break
        }
        buffer.append(chunk)
        if buffer.count > maxBytes {
          return nil
        }
      }
      return buffer
    } catch {
      return nil
    }
  }

  /// Resolves a root directory URL to its canonical real path (handling `/var` -> `/private/var`
  /// consistently even when the leaf directory has not yet been created).
  internal static func canonicalizeDirectoryRoot(_ url: URL) -> URL {
    let standardized = url.standardizedFileURL
    var cur = standardized
    var trailing: [String] = []
    let fm = FileManager.default
    while !fm.fileExists(atPath: cur.path) {
      let parent = cur.deletingLastPathComponent()
      if parent.path == cur.path {
        break
      }
      trailing.append(cur.lastPathComponent)
      cur = parent
    }
    var resolved = cur.resolvingSymlinksInPath().standardizedFileURL
    for comp in trailing.reversed() {
      resolved = resolved.appendingPathComponent(comp)
    }
    return resolved.standardizedFileURL
  }

  /// Lexically normalizes an absolute POSIX path (collapsing redundant slashes, `.` and `..`).
  internal static func normalizePosixAbsolutePath(_ rawPath: String) -> String? {
    guard !rawPath.isEmpty, rawPath.hasPrefix("/"), !rawPath.contains("\0") else {
      return nil
    }
    var stack: [String] = []
    for part in rawPath.split(separator: "/", omittingEmptySubsequences: true) {
      if part == "." {
        continue
      }
      if part == ".." {
        if !stack.isEmpty {
          stack.removeLast()
        }
        continue
      }
      stack.append(String(part))
    }
    return "/" + stack.joined(separator: "/")
  }

  private static func isWithinAnyCanonicalRoot(_ path: String, roots: [URL]) -> Bool {
    for root in roots {
      if stripPathPrefix(path, prefixDir: root.path) != nil {
        return true
      }
    }
    return false
  }

  /// Walks every path component from a canonical allowed root, rejecting dangling symlinks,
  /// symlink loops, and any symlink whose resolved target escapes the allowed canonical roots.
  private static func verifyContainedTarget(
    canonicalRoot: URL,
    relComponents: [String],
    allowedCanonicalRoots: [URL]
  ) -> URL? {
    var cursor = canonicalRoot
    for (idx, comp) in relComponents.enumerated() {
      cursor = cursor.appendingPathComponent(comp)
      var lst = stat()
      if lstat(cursor.path, &lst) == 0 {
        if (lst.st_mode & S_IFMT) == S_IFLNK {
          // Reject dangling symlinks and symlink loops (stat fails with ENOENT / ELOOP).
          var st = stat()
          guard stat(cursor.path, &st) == 0 else {
            return nil
          }
          let resolvedStep = cursor.resolvingSymlinksInPath().standardizedFileURL
          guard isWithinAnyCanonicalRoot(resolvedStep.path, roots: allowedCanonicalRoots) else {
            return nil
          }
          cursor = resolvedStep
        }
      } else {
        let err = errno
        guard err == ENOENT else {
          return nil
        }
        // Remaining components do not exist yet; append lexically normalized tail and verify root containment.
        if idx + 1 < relComponents.count {
          for rest in relComponents[(idx + 1)...] {
            cursor = cursor.appendingPathComponent(rest)
          }
        }
        let nonExistentResolved = cursor.standardizedFileURL
        guard isWithinAnyCanonicalRoot(nonExistentResolved.path, roots: allowedCanonicalRoots) else {
          return nil
        }
        return nonExistentResolved
      }
    }

    let finalResolved = cursor.resolvingSymlinksInPath().standardizedFileURL
    guard isWithinAnyCanonicalRoot(finalResolved.path, roots: allowedCanonicalRoots) else {
      return nil
    }
    return finalResolved
  }

  /// Strictly maps a container guest path (`/root` or `/var/grassbag/documents`) to a canonical
  /// host URL inside `homeDir` or `sharedDocumentsDir`. Rejects `..` escapes, unknown absolute
  /// paths, escaping symlinks, and dangling symlinks by returning `nil`.
  internal static func resolveAllowedGuestPath(
    _ rawPath: String,
    homeDir: URL,
    sharedDocumentsDir: URL
  ) -> URL? {
    guard let normalizedGuest = normalizePosixAbsolutePath(rawPath) else {
      return nil
    }
    let canonHome = canonicalizeDirectoryRoot(homeDir)
    let canonDocs = canonicalizeDirectoryRoot(sharedDocumentsDir)
    let allowedRoots = [canonHome, canonDocs]

    let matchedRoot: URL
    let rel: String
    if let r = stripPathPrefix(normalizedGuest, prefixDir: "/root") {
      matchedRoot = canonHome
      rel = r
    } else if let r = stripPathPrefix(normalizedGuest, prefixDir: "/var/grassbag/documents") {
      matchedRoot = canonDocs
      rel = r
    } else {
      return nil
    }

    let relComponents = rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    return verifyContainedTarget(
      canonicalRoot: matchedRoot,
      relComponents: relComponents,
      allowedCanonicalRoots: allowedRoots
    )
  }

  /// Validates a host path (or guest container path) as strictly contained inside `homeDir`
  /// or `sharedDocumentsDir`.
  internal static func resolveAllowedHostOrGuestPath(
    _ rawPath: String,
    homeDir: URL,
    sharedDocumentsDir: URL
  ) -> URL? {
    guard let normalized = normalizePosixAbsolutePath(rawPath) else {
      return nil
    }
    let canonHome = canonicalizeDirectoryRoot(homeDir)
    let canonDocs = canonicalizeDirectoryRoot(sharedDocumentsDir)
    let allowedRoots = [canonHome, canonDocs]

    let rawHome = homeDir.standardizedFileURL.path
    let rawDocs = sharedDocumentsDir.standardizedFileURL.path

    if let r = stripPathPrefix(normalized, prefixDir: canonHome.path)
      ?? stripPathPrefix(normalized, prefixDir: rawHome) {
      let comps = r.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
      return verifyContainedTarget(canonicalRoot: canonHome, relComponents: comps, allowedCanonicalRoots: allowedRoots)
    }
    if let r = stripPathPrefix(normalized, prefixDir: canonDocs.path)
      ?? stripPathPrefix(normalized, prefixDir: rawDocs) {
      let comps = r.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
      return verifyContainedTarget(canonicalRoot: canonDocs, relComponents: comps, allowedCanonicalRoots: allowedRoots)
    }
    return resolveAllowedGuestPath(normalized, homeDir: homeDir, sharedDocumentsDir: sharedDocumentsDir)
  }

  /// Resolves a relative path against a validated `baseHostDir` while ensuring the result cannot
  /// traverse or symlink outside `homeDir` / `sharedDocumentsDir`.
  internal static func resolveAllowedRelativePath(
    _ rawRelativePath: String,
    baseHostDir: URL,
    homeDir: URL,
    sharedDocumentsDir: URL
  ) -> URL? {
    guard !rawRelativePath.isEmpty,
          !rawRelativePath.hasPrefix("/"),
          !rawRelativePath.contains("\0") else {
      return nil
    }
    guard let canonBase = resolveAllowedHostOrGuestPath(
      baseHostDir.path,
      homeDir: homeDir,
      sharedDocumentsDir: sharedDocumentsDir
    ) else {
      return nil
    }
    let canonHome = canonicalizeDirectoryRoot(homeDir)
    let canonDocs = canonicalizeDirectoryRoot(sharedDocumentsDir)
    let allowedRoots = [canonHome, canonDocs]

    let matchedRoot: URL
    let baseRel: String
    if let r = stripPathPrefix(canonBase.path, prefixDir: canonHome.path) {
      matchedRoot = canonHome
      baseRel = r
    } else if let r = stripPathPrefix(canonBase.path, prefixDir: canonDocs.path) {
      matchedRoot = canonDocs
      baseRel = r
    } else {
      return nil
    }

    var stack = baseRel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    for part in rawRelativePath.split(separator: "/", omittingEmptySubsequences: true) {
      if part == "." {
        continue
      }
      if part == ".." {
        guard !stack.isEmpty else {
          return nil
        }
        stack.removeLast()
        continue
      }
      stack.append(String(part))
    }

    return verifyContainedTarget(
      canonicalRoot: matchedRoot,
      relComponents: stack,
      allowedCanonicalRoots: allowedRoots
    )
  }

  private static func containsDotDotSegment(_ path: String) -> Bool {
    return path.split(separator: "/", omittingEmptySubsequences: true).contains("..")
  }

  /// Safely maps arguments passed to `handlePlainOffload` (`action == "node"`), converting allowed
  /// container paths to canonical host paths and rejecting any out-of-sandbox or escaping paths.
  internal static func mapPlainOffloadNodeArgs(
    _ args: [String],
    hostCwd: URL,
    homeDir: URL,
    sharedDocumentsDir: URL
  ) -> Result<[String], PathAccessError> {
    guard let validatedCwd = resolveAllowedHostOrGuestPath(
      hostCwd.path,
      homeDir: homeDir,
      sharedDocumentsDir: sharedDocumentsDir
    ) else {
      return .failure(.rejectedPath(hostCwd.path))
    }

    let codeOptionFlags: Set<String> = ["-e", "--eval", "-p", "--print"]
    let pathOptionPrefixes = [
      "--require=",
      "--import=",
      "--env-file=",
      "--env-file-if-exists=",
      "--loader=",
      "--experimental-loader=",
    ]

    var mapped: [String] = []
    mapped.reserveCapacity(args.count)
    var nextArgIsInlineCode = false
    var afterDoubleDash = false

    for arg in args {
      if arg.contains("\0") {
        return .failure(.rejectedPath(arg))
      }
      if nextArgIsInlineCode {
        nextArgIsInlineCode = false
        mapped.append(arg)
        continue
      }
      if !afterDoubleDash {
        if arg == "--" {
          afterDoubleDash = true
          mapped.append(arg)
          continue
        }
        if codeOptionFlags.contains(arg) {
          nextArgIsInlineCode = true
          mapped.append(arg)
          continue
        }
        if arg.hasPrefix("--eval=") || arg.hasPrefix("--print=") || arg.hasPrefix("-e=") || arg.hasPrefix("-p=") {
          mapped.append(arg)
          continue
        }
        if arg.hasPrefix("--"), let eqIdx = arg.firstIndex(of: "=") {
          let flagPrefix = String(arg[...eqIdx])
          let value = String(arg[arg.index(after: eqIdx)...])
          let isExplicitPathFlag = pathOptionPrefixes.contains(flagPrefix)
          if value.hasPrefix("/") {
            guard let resolved = resolveAllowedGuestPath(
              value,
              homeDir: homeDir,
              sharedDocumentsDir: sharedDocumentsDir
            ) else {
              return .failure(.rejectedPath(value))
            }
            mapped.append(flagPrefix + resolved.path)
            continue
          }
          if isExplicitPathFlag || value.hasPrefix("./") || containsDotDotSegment(value) {
            guard let resolved = resolveAllowedRelativePath(
              value,
              baseHostDir: validatedCwd,
              homeDir: homeDir,
              sharedDocumentsDir: sharedDocumentsDir
            ) else {
              return .failure(.rejectedPath(value))
            }
            mapped.append(flagPrefix + resolved.path)
            continue
          }
          mapped.append(arg)
          continue
        }
        if arg.hasPrefix("-") && arg != "-" {
          mapped.append(arg)
          continue
        }
      }

      if arg.hasPrefix("/") {
        guard let resolved = resolveAllowedGuestPath(
          arg,
          homeDir: homeDir,
          sharedDocumentsDir: sharedDocumentsDir
        ) else {
          return .failure(.rejectedPath(arg))
        }
        mapped.append(resolved.path)
        continue
      }

      if arg.hasPrefix("./") || containsDotDotSegment(arg) {
        guard let resolved = resolveAllowedRelativePath(
          arg,
          baseHostDir: validatedCwd,
          homeDir: homeDir,
          sharedDocumentsDir: sharedDocumentsDir
        ) else {
          return .failure(.rejectedPath(arg))
        }
        mapped.append(resolved.path)
        continue
      }

      // If a plain relative argument references an existing entry in `validatedCwd` (including
      // a symlink or dangling symlink), verify it does not escape allowed roots.
      if let firstComp = arg.split(separator: "/", omittingEmptySubsequences: true).first {
        let probePath = validatedCwd.appendingPathComponent(String(firstComp)).path
        var lst = stat()
        if lstat(probePath, &lst) == 0 {
          guard resolveAllowedRelativePath(
            arg,
            baseHostDir: validatedCwd,
            homeDir: homeDir,
            sharedDocumentsDir: sharedDocumentsDir
          ) != nil else {
            return .failure(.rejectedPath(arg))
          }
        }
      }
      mapped.append(arg)
    }

    return .success(mapped)
  }

  /// Hardened native recursive regex search fallback (`action == "rg"`):
  /// - Restricts `cwd` and all search targets to `homeDir` / `sharedDocumentsDir`
  /// - Skips symlinks (including symlinked directories) and non-regular files
  /// - Verifies every file's canonical real path remains within allowed roots
  /// - Enforces per-file and cumulative read byte budgets via `readBoundedRegularFileData`
  internal static func runFallbackSearch(
    args: [String],
    cwd: String,
    homeDir: URL,
    sharedDocumentsDir: URL,
    maxSingleFileBytes: Int = fallbackSearchMaxSingleFileBytes,
    maxTotalReadBytes: Int = fallbackSearchMaxTotalReadBytes,
    maxLines: Int = fallbackSearchMaxLines,
    fm: FileManager = .default
  ) -> Result<String, PathAccessError> {
    guard let validatedCwd = resolveAllowedHostOrGuestPath(
      cwd,
      homeDir: homeDir,
      sharedDocumentsDir: sharedDocumentsDir
    ) else {
      return .failure(.rejectedPath(cwd))
    }

    var patternStr: String?
    var searchRoots: [URL] = []
    var filesOnly = false
    var caseInsensitive = false
    var skipNext = false
    var nextIsPattern = false
    var afterDoubleDash = false

    for (i, a) in args.enumerated() {
      if skipNext { skipNext = false; continue }
      if nextIsPattern {
        nextIsPattern = false
        if patternStr == nil { patternStr = a }
        continue
      }
      if !afterDoubleDash {
        if a == "--" { afterDoubleDash = true; continue }
        if a == "--files" { filesOnly = true; continue }
        if a == "-i" || a == "--ignore-case" { caseInsensitive = true; continue }
        if a == "-e" || a == "--regexp" {
          nextIsPattern = (i + 1 < args.count)
          continue
        }
        if ["-g", "--glob", "-t", "--type", "-m", "--max-count", "-A", "-B", "-C"].contains(a) {
          skipNext = (i + 1 < args.count)
          continue
        }
        if a.hasPrefix("-") { continue }
      }
      if !filesOnly && patternStr == nil {
        patternStr = a
      } else {
        let resolvedTarget: URL?
        if a.hasPrefix("/") {
          resolvedTarget = resolveAllowedGuestPath(
            a,
            homeDir: homeDir,
            sharedDocumentsDir: sharedDocumentsDir
          )
        } else {
          resolvedTarget = resolveAllowedRelativePath(
            a,
            baseHostDir: validatedCwd,
            homeDir: homeDir,
            sharedDocumentsDir: sharedDocumentsDir
          )
        }
        guard let mapped = resolvedTarget else {
          return .failure(.rejectedPath(a))
        }
        searchRoots.append(mapped)
      }
    }
    if searchRoots.isEmpty { searchRoots = [validatedCwd] }

    let canonHome = canonicalizeDirectoryRoot(homeDir)
    let canonDocs = canonicalizeDirectoryRoot(sharedDocumentsDir)
    let effectiveSingleMax = max(0, maxSingleFileBytes)
    let effectiveTotalMax = max(0, maxTotalReadBytes)
    let effectiveMaxLines = max(0, maxLines)

    var lines: [String] = []
    var totalReadBytes = 0
    let regexOpts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
    let regex = patternStr.flatMap { try? NSRegularExpression(pattern: $0, options: regexOpts) }

    func displayPathForCanonical(_ canonPath: String) -> String? {
      if let rel = stripPathPrefix(canonPath, prefixDir: canonHome.path) {
        return rel.isEmpty ? "/root" : "/root/\(rel)"
      }
      if let rel = stripPathPrefix(canonPath, prefixDir: canonDocs.path) {
        return rel.isEmpty ? "/var/grassbag/documents" : "/var/grassbag/documents/\(rel)"
      }
      return nil
    }

    func processRegularFile(_ fileURL: URL, knownFileSize: Int?) {
      if lines.count >= effectiveMaxLines { return }
      var lst = stat()
      guard lstat(fileURL.path, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFREG else {
        return
      }
      let fileCanonPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
      guard let displayPath = displayPathForCanonical(fileCanonPath) else {
        return
      }
      if filesOnly {
        lines.append(displayPath)
        return
      }
      guard let regex else { return }
      let remainingBudget = effectiveTotalMax - totalReadBytes
      guard remainingBudget > 0 else { return }
      if let size = knownFileSize {
        if size < 0 || size > effectiveSingleMax || size > remainingBudget {
          return
        }
      }
      if Int64(lst.st_size) > Int64(effectiveSingleMax) || Int64(lst.st_size) > Int64(remainingBudget) {
        return
      }
      let maxAllowedForFile = min(effectiveSingleMax, remainingBudget)
      guard let data = readBoundedRegularFileData(
        at: fileURL,
        maxBytes: maxAllowedForFile,
        rejectSymlink: true
      ) else {
        return
      }
      totalReadBytes += data.count
      guard let content = String(data: data, encoding: .utf8) else { return }
      for (idx, line) in content.components(separatedBy: .newlines).enumerated() {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        if regex.firstMatch(in: line, options: [], range: range) != nil {
          lines.append("\(displayPath):\(idx + 1):\(line)")
          if lines.count >= effectiveMaxLines { break }
        }
      }
    }

    let enumKeys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]
    let enumKeySet = Set(enumKeys)

    for rootURL in searchRoots {
      if lines.count >= effectiveMaxLines || (!filesOnly && totalReadBytes >= effectiveTotalMax) {
        break
      }
      var rootLst = stat()
      guard lstat(rootURL.path, &rootLst) == 0 else { continue }
      let rootMode = rootLst.st_mode & S_IFMT
      if rootMode == S_IFLNK { continue }
      if rootMode == S_IFREG {
        let vals = try? rootURL.resourceValues(forKeys: enumKeySet)
        if vals?.isSymbolicLink != true, vals?.isRegularFile == true {
          processRegularFile(rootURL, knownFileSize: vals?.fileSize)
        }
        continue
      }
      guard rootMode == S_IFDIR else { continue }
      guard let enumerator = fm.enumerator(
        at: rootURL,
        includingPropertiesForKeys: enumKeys,
        options: [.skipsHiddenFiles]
      ) else {
        continue
      }
      for case let fileURL as URL in enumerator {
        if lines.count >= effectiveMaxLines || (!filesOnly && totalReadBytes >= effectiveTotalMax) {
          break
        }
        autoreleasepool {
          var lst = stat()
          if lstat(fileURL.path, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
            enumerator.skipDescendants()
            return
          }
          guard let vals = try? fileURL.resourceValues(forKeys: enumKeySet) else {
            return
          }
          if vals.isSymbolicLink == true {
            enumerator.skipDescendants()
            return
          }
          let fileCanonPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
          guard displayPathForCanonical(fileCanonPath) != nil else {
            if vals.isDirectory == true {
              enumerator.skipDescendants()
            }
            return
          }
          if vals.isDirectory == true {
            let name = fileURL.lastPathComponent
            if name == "node_modules" || name == ".git" {
              enumerator.skipDescendants()
            }
            return
          }
          if fileCanonPath.contains("/node_modules/") || fileCanonPath.contains("/.git/") {
            return
          }
          guard vals.isRegularFile == true else { return }
          processRegularFile(fileURL, knownFileSize: vals.fileSize)
        }
      }
    }

    return .success(lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n"))
  }

  private static func isValidPortNumberString(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 5 else { return false }
    for u in value.unicodeScalars {
      if u.value < 48 || u.value > 57 { return false }
    }
    guard let parsed = Int(value) else { return false }
    return (1...65535).contains(parsed)
  }

  private static func isValidIpv6Literal(_ value: String) -> Bool {
    guard !value.isEmpty, value.contains(":") else { return false }
    var addr = in6_addr()
    return value.withCString { cstr in
      inet_pton(AF_INET6, cstr, &addr) == 1
    }
  }

  private static func isValidHostnameOrIpv4(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 253 else { return false }
    if value.hasPrefix(".") || value.hasSuffix(".") || value.contains("..") {
      return false
    }
    let labels = value.split(separator: ".", omittingEmptySubsequences: false)
    guard !labels.isEmpty else { return false }
    for label in labels {
      guard !label.isEmpty, label.count <= 63 else { return false }
      if label.hasPrefix("-") || label.hasSuffix("-") { return false }
      for u in label.unicodeScalars {
        let ok =
          (u.value >= 48 && u.value <= 57) || // 0-9
          (u.value >= 65 && u.value <= 90) || // A-Z
          (u.value >= 97 && u.value <= 122) || // a-z
          u == "-"
        if !ok { return false }
      }
    }
    return true
  }

  /// Strictly parses and normalizes a system proxy host + port into `http://<host>:<port>`.
  /// Rejects control chars, whitespace, query/fragment/userinfo/path injection, malformed brackets,
  /// and invalid ports by returning `nil`.
  internal static func normalizeSystemProxyUrl(rawHost: String?, port: Int) -> String? {
    guard (1...65535).contains(port) else { return nil }
    guard let rawHost else { return nil }

    // Trim horizontal ASCII spaces only so embedded or trailing CR/LF/NUL control chars are rejected.
    var host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: " "))
    guard !host.isEmpty else { return nil }

    for u in host.unicodeScalars {
      if u.value < 0x20 || u.value == 0x7F || CharacterSet.controlCharacters.contains(u) {
        return nil
      }
      if u.properties.isWhitespace || CharacterSet.whitespacesAndNewlines.contains(u) {
        return nil
      }
    }

    if let range = host.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) {
      host.removeSubrange(range)
    }
    while host.hasSuffix("/") {
      host.removeLast()
    }
    guard !host.isEmpty else { return nil }

    if host.contains("/") || host.contains("\\") || host.contains("?") || host.contains("#") || host.contains("@") {
      return nil
    }

    let formattedHost: String
    if host.contains("[") || host.contains("]") {
      guard host.hasPrefix("[") else { return nil }
      let openCount = host.filter { $0 == "[" }.count
      let closeCount = host.filter { $0 == "]" }.count
      guard openCount == 1, closeCount == 1, let closeIdx = host.firstIndex(of: "]") else {
        return nil
      }
      let inside = String(host[host.index(after: host.startIndex)..<closeIdx])
      let suffix = String(host[host.index(after: closeIdx)...])
      guard isValidIpv6Literal(inside) else { return nil }
      if !suffix.isEmpty {
        guard suffix.hasPrefix(":"), isValidPortNumberString(String(suffix.dropFirst())) else {
          return nil
        }
      }
      formattedHost = "[\(inside)]"
    } else {
      let colonCount = host.filter { $0 == ":" }.count
      if colonCount == 0 {
        guard isValidHostnameOrIpv4(host) else { return nil }
        formattedHost = host
      } else if colonCount == 1 {
        guard let colonIdx = host.firstIndex(of: ":") else { return nil }
        let baseHost = String(host[..<colonIdx])
        let existingPort = String(host[host.index(after: colonIdx)...])
        guard isValidHostnameOrIpv4(baseHost), isValidPortNumberString(existingPort) else {
          return nil
        }
        formattedHost = baseHost
      } else {
        guard isValidIpv6Literal(host) else { return nil }
        formattedHost = "[\(host)]"
      }
    }

    let normalized = "http://\(formattedHost):\(port)"
    guard URL(string: normalized) != nil else { return nil }
    return normalized
  }
}

// MARK: - Platform-Independent Image Transform Validation & OOM Bounds (iOS + macOS testable)

internal enum IosImageTransformBounds {
  internal static let maxSourceDimension: Int = 16_384
  internal static let maxSourcePixels: Int64 = 64_000_000
  internal static let maxOutputDimension: Int = 4_096
  internal static let maxOutputPixels: Int64 = 16_000_000
  internal static let defaultQuality: Int = 84
  internal static let minQuality: Int = 10
  internal static let maxQuality: Int = 100

  internal enum OutputFormat: String, Equatable {
    case jpeg
    case png

    internal var contentType: String {
      switch self {
      case .jpeg: return "image/jpeg"
      case .png: return "image/png"
      }
    }
  }

  internal struct QueryOptions: Equatable {
    internal let format: OutputFormat
    internal let quality: Int
    internal let requestedWidth: Int?
    internal let requestedHeight: Int?
    internal let withoutEnlargement: Bool
  }

  internal struct TargetSize: Equatable {
    internal let width: Int
    internal let height: Int

    internal var pixelCount: Int64 {
      return Int64(width) * Int64(height)
    }

    internal var maxPixelSize: Int {
      return max(width, height)
    }
  }

  internal struct ImageHeaderMetadata: Equatable {
    internal let pixelWidth: Double
    internal let pixelHeight: Double
    internal let exifOrientation: Int
  }

  internal enum QueryValidationError: Error, Equatable {
    case unsupportedFormat(String)
    case invalidDimensions(parameter: String, value: String)

    internal var httpStatus: Int { 400 }

    internal var errorCode: String {
      switch self {
      case .unsupportedFormat:
        return "unsupported_format"
      case .invalidDimensions:
        return "invalid_dimensions"
      }
    }
  }

  internal enum SizeValidationError: Error, Equatable {
    case invalidSourceDimensions
    case sourceDimensionsTooLarge

    internal var httpStatus: Int {
      switch self {
      case .invalidSourceDimensions:
        return 400
      case .sourceDimensionsTooLarge:
        return 413
      }
    }

    internal var errorCode: String {
      switch self {
      case .invalidSourceDimensions:
        return "invalid_image"
      case .sourceDimensionsTooLarge:
        return "image_dimensions_too_large"
      }
    }
  }

  internal static func validateOutputFormat(
    _ rawFormat: String?
  ) -> Result<OutputFormat, QueryValidationError> {
    guard let raw = rawFormat else {
      return .success(.jpeg)
    }
    switch raw.lowercased() {
    case "jpeg", "jpg":
      return .success(.jpeg)
    case "png":
      return .success(.png)
    default:
      return .failure(.unsupportedFormat(raw))
    }
  }

  internal static func parseDimensionQueryParam(
    _ rawValue: String?,
    name: String
  ) -> Result<Int?, QueryValidationError> {
    guard let raw = rawValue else {
      return .success(nil)
    }
    guard !raw.isEmpty,
          raw.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
          let parsed = Int(raw),
          parsed >= 0 else {
      return .failure(.invalidDimensions(parameter: name, value: raw))
    }
    return .success(parsed > 0 ? parsed : nil)
  }

  internal static func parseQueryOptions(
    _ query: [String: String]
  ) -> Result<QueryOptions, QueryValidationError> {
    let format: OutputFormat
    switch validateOutputFormat(query["format"]) {
    case .success(let f):
      format = f
    case .failure(let err):
      return .failure(err)
    }

    let requestedWidth: Int?
    switch parseDimensionQueryParam(query["width"], name: "width") {
    case .success(let w):
      requestedWidth = w
    case .failure(let err):
      return .failure(err)
    }

    let requestedHeight: Int?
    switch parseDimensionQueryParam(query["height"], name: "height") {
    case .success(let h):
      requestedHeight = h
    case .failure(let err):
      return .failure(err)
    }

    let quality = max(
      minQuality,
      min(maxQuality, Int(query["quality"] ?? "\(defaultQuality)") ?? defaultQuality)
    )
    let withoutEnlargement = (query["withoutEnlargement"] ?? "1") != "0"

    return .success(QueryOptions(
      format: format,
      quality: quality,
      requestedWidth: requestedWidth,
      requestedHeight: requestedHeight,
      withoutEnlargement: withoutEnlargement
    ))
  }

  internal static func orientedSourceDimensions(
    pixelWidth: Double,
    pixelHeight: Double,
    exifOrientation: Int = 1
  ) -> (width: Double, height: Double) {
    if (5...8).contains(exifOrientation) {
      return (pixelHeight, pixelWidth)
    }
    return (pixelWidth, pixelHeight)
  }

  /// Validates source image dimensions against decompression-bomb limits and computes
  /// aspect-preserving integer target dimensions clamped within safe iOS Jetsam OOM bounds.
  internal static func computeSafeImageTransformSize(
    sourceWidth: Double,
    sourceHeight: Double,
    exifOrientation: Int = 1,
    requestedWidth: Int? = nil,
    requestedHeight: Int? = nil,
    withoutEnlargement: Bool = true,
    maxSourceDimension: Int = maxSourceDimension,
    maxSourcePixels: Int64 = maxSourcePixels,
    maxOutputDimension: Int = maxOutputDimension,
    maxOutputPixels: Int64 = maxOutputPixels
  ) -> Result<TargetSize, SizeValidationError> {
    guard sourceWidth.isFinite, sourceHeight.isFinite, sourceWidth > 0, sourceHeight > 0 else {
      return .failure(.invalidSourceDimensions)
    }

    let oriented = orientedSourceDimensions(
      pixelWidth: sourceWidth,
      pixelHeight: sourceHeight,
      exifOrientation: exifOrientation
    )
    let srcW = oriented.width
    let srcH = oriented.height

    let effectiveMaxSrcDim = Double(max(1, maxSourceDimension))
    let effectiveMaxSrcPixels = Double(max(Int64(1), maxSourcePixels))
    if srcW > effectiveMaxSrcDim || srcH > effectiveMaxSrcDim {
      return .failure(.sourceDimensionsTooLarge)
    }
    let srcArea = srcW * srcH
    if !srcArea.isFinite || srcArea > effectiveMaxSrcPixels {
      return .failure(.sourceDimensionsTooLarge)
    }

    var w = srcW
    var h = srcH
    let reqW = requestedWidth ?? 0
    let reqH = requestedHeight ?? 0
    if reqW > 0 || reqH > 0 {
      let sx = reqW > 0 ? Double(reqW) / srcW : Double.greatestFiniteMagnitude
      let sy = reqH > 0 ? Double(reqH) / srcH : Double.greatestFiniteMagnitude
      let scale = min(sx, sy)
      if scale.isFinite && scale > 0 && (!withoutEnlargement || scale < 1.0) {
        w = srcW * scale
        h = srcH * scale
      }
    }

    let clampedDimInt = max(1, maxOutputDimension)
    let clampedPixelsInt = max(Int64(1), maxOutputPixels)
    let maxOutDim = Double(clampedDimInt)
    let maxOutPixels = Double(clampedPixelsInt)

    let longest = max(w, h)
    if longest > maxOutDim {
      let scale = maxOutDim / longest
      w *= scale
      h *= scale
    }

    let area = w * h
    if area > maxOutPixels {
      let scale = sqrt(maxOutPixels / area)
      w *= scale
      h *= scale
    }

    var targetW = max(1, min(clampedDimInt, Int(w.rounded())))
    var targetH = max(1, min(clampedDimInt, Int(h.rounded())))
    while Int64(targetW) * Int64(targetH) > clampedPixelsInt {
      if targetW >= targetH && targetW > 1 {
        targetW -= 1
      } else if targetH > 1 {
        targetH -= 1
      } else {
        break
      }
    }

    return .success(TargetSize(width: targetW, height: targetH))
  }

  #if canImport(ImageIO)
  internal static func inspectImageHeader(
    data: Data
  ) -> (source: CGImageSource, metadata: ImageHeaderMetadata)? {
    guard !data.isEmpty else { return nil }
    let sourceOptions: [CFString: Any] = [
      kCGImageSourceShouldCache: false,
    ]
    guard let imageSource = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
          CGImageSourceGetCount(imageSource) > 0,
          let props = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
          let widthNum = props[kCGImagePropertyPixelWidth] as? NSNumber,
          let heightNum = props[kCGImagePropertyPixelHeight] as? NSNumber else {
      return nil
    }
    let orientation: Int = {
      if let top = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
         (1...8).contains(top) {
        return top
      }
      if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
         let tiffOrientation = (tiff[kCGImagePropertyTIFFOrientation] as? NSNumber)?.intValue,
         (1...8).contains(tiffOrientation) {
        return tiffOrientation
      }
      return 1
    }()
    return (
      source: imageSource,
      metadata: ImageHeaderMetadata(
        pixelWidth: widthNum.doubleValue,
        pixelHeight: heightNum.doubleValue,
        exifOrientation: orientation
      )
    )
  }

  internal static func decodeBoundedThumbnail(
    from imageSource: CGImageSource,
    targetSize: TargetSize
  ) -> CGImage? {
    let maxPixelSize = max(1, targetSize.maxPixelSize)
    let thumbnailOptions: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    return CGImageSourceCreateThumbnailAtIndex(imageSource, 0, thumbnailOptions as CFDictionary)
  }
  #endif
}
