import Darwin
import Foundation

public final class IosHttpStreamWriter {
  private let fd: Int32
  private let lock = NSLock()
  private var closed = false
  private var fdClosed = false
  private let onBeforeCloseFd: ((Int32) -> Void)?

  init(fd: Int32, onBeforeCloseFd: ((Int32) -> Void)? = nil) {
    self.fd = fd
    self.onBeforeCloseFd = onBeforeCloseFd
  }

  deinit {
    lock.lock()
    closed = true
    let shouldClose = !fdClosed
    fdClosed = true
    lock.unlock()
    if shouldClose {
      closeSocket()
    }
  }

  internal func markClosed() {
    lock.lock()
    closed = true
    lock.unlock()
  }

  internal func disownFd() {
    lock.lock()
    closed = true
    fdClosed = true
    lock.unlock()
  }

  private func closeSocket() {
    onBeforeCloseFd?(fd)
    Darwin.close(fd)
  }

  public var isClosed: Bool {
    lock.lock()
    defer { lock.unlock() }
    return closed
  }

  public func writeNdjson(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    var line = data
    line.append(0x0A)
    writeChunk(line)
  }

  public func writeChunk(_ data: Data) {
    if data.isEmpty { return }
    var shouldClose = false
    lock.lock()
    if !closed {
      let header = Data(String(format: "%x\r\n", data.count).utf8)
      let footer = Data("\r\n".utf8)
      if !sendAll(header) || !sendAll(data) || !sendAll(footer) {
        closed = true
      }
    }
    if closed && !fdClosed {
      fdClosed = true
      shouldClose = true
    }
    lock.unlock()
    if shouldClose {
      closeSocket()
    }
  }

  public func finish() {
    var shouldClose = false
    lock.lock()
    if !closed {
      _ = sendAll(Data("0\r\n\r\n".utf8))
      closed = true
    }
    if !fdClosed {
      fdClosed = true
      shouldClose = true
    }
    lock.unlock()
    if shouldClose {
      closeSocket()
    }
  }

  private func sendAll(_ data: Data) -> Bool {
    return data.withUnsafeBytes { rawPtr in
      guard let base = rawPtr.baseAddress else { return true }
      var sent = 0
      while sent < data.count {
        let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
        if n > 0 {
          sent += n
        } else if n < 0 && errno == EINTR {
          continue
        } else {
          return false
        }
      }
      return true
    }
  }
}

public struct IosLocalHttpRequest {
  public let method: String
  public let path: String
  public let query: [String: String]
  public let headers: [String: String]
  public let body: Data
}

public enum IosLocalHttpResponse {
  case immediate(status: Int, contentType: String, body: Data)
  case stream((IosHttpStreamWriter) -> Void)

  public static func json(_ status: Int = 200, _ dict: [String: Any]) -> IosLocalHttpResponse {
    let body = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
    return .immediate(status: status, contentType: "application/json; charset=utf-8", body: body)
  }

  public static func text(_ status: Int = 200, _ string: String) -> IosLocalHttpResponse {
    return .immediate(status: status, contentType: "text/plain; charset=utf-8", body: Data(string.utf8))
  }
}

/// Strictly loopback-bound (`127.0.0.1`) HTTP/1.1 RPC server for internal NodeMobile <-> Swift <-> iSH communication.
public final class IosLocalHttpServer {
  public typealias Handler = (IosLocalHttpRequest) -> IosLocalHttpResponse

  private static let defaultSocketTimeoutSec = 15
  private static let streamSendTimeoutSec = 30
  public static let defaultMaxConcurrentConnections = 64

  private final class WeakStreamWriter {
    weak var value: IosHttpStreamWriter?
    init(_ value: IosHttpStreamWriter) {
      self.value = value
    }
  }

  private let stateLock = NSLock()
  private var listenFd: Int32 = -1
  private var _port: UInt16 = 0
  private var running = false
  private var activeClientFds: Set<Int32> = []
  private var activeStreamWriters: [Int32: WeakStreamWriter] = [:]
  private let token: String
  private let handler: Handler
  private let acceptQueue = DispatchQueue(label: "dev.grassbag.ios.local-rpc-accept", qos: .userInitiated)
  private let connQueue = DispatchQueue(label: "dev.grassbag.ios.local-rpc-conn", qos: .userInitiated, attributes: .concurrent)
  private let connectionSemaphore: DispatchSemaphore

  /// Constant-time UTF-8 byte comparison to avoid timing side-channels when validating Bearer tokens.
  public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
    let a = Array(lhs.utf8)
    let b = Array(rhs.utf8)
    var diff: UInt = UInt(bitPattern: a.count ^ b.count)
    let maxLen = max(a.count, b.count)
    for i in 0..<maxLen {
      let ba: UInt8 = i < a.count ? a[i] : 0
      let bb: UInt8 = i < b.count ? b[i] : 0
      diff |= UInt(ba ^ bb)
    }
    return diff == 0
  }

  public var port: UInt16 {
    stateLock.lock()
    defer { stateLock.unlock() }
    return _port
  }

  public init(
    token: String,
    maxConcurrentConnections: Int = IosLocalHttpServer.defaultMaxConcurrentConnections,
    handler: @escaping Handler
  ) {
    self.token = token
    self.handler = handler
    self.connectionSemaphore = DispatchSemaphore(value: max(1, maxConcurrentConnections))
  }

  deinit {
    stop()
  }

  private static func setSocketTimeouts(fd: Int32, recvSec: Int, sendSec: Int) {
    var rcv = timeval(tv_sec: recvSec, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcv, socklen_t(MemoryLayout<timeval>.size))
    var snd = timeval(tv_sec: sendSec, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &snd, socklen_t(MemoryLayout<timeval>.size))
  }

  private func isServerRunning(expectedFd: Int32) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return running && listenFd == expectedFd
  }

  private func trackClientFd(_ fd: Int32) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard running else { return false }
    activeClientFds.insert(fd)
    return true
  }

  private func isClientFdActive(_ fd: Int32) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return running && activeClientFds.contains(fd)
  }

  private func registerStreamWriter(_ writer: IosHttpStreamWriter, for fd: Int32) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard running, activeClientFds.contains(fd) else { return false }
    activeStreamWriters[fd] = WeakStreamWriter(writer)
    return true
  }

  private func untrackClientFd(_ fd: Int32) {
    stateLock.lock()
    activeStreamWriters.removeValue(forKey: fd)
    activeClientFds.remove(fd)
    stateLock.unlock()
  }

  private func releaseClientFd(_ fd: Int32) {
    untrackClientFd(fd)
    Darwin.close(fd)
  }

  public func start() -> Bool {
    stateLock.lock()
    if running && _port > 0 {
      stateLock.unlock()
      return true
    }

    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 {
      stateLock.unlock()
      return false
    }

    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let bindOk = withUnsafePointer(to: &addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
      }
    }
    if !bindOk || Darwin.listen(fd, 64) != 0 {
      Darwin.close(fd)
      stateLock.unlock()
      return false
    }

    var boundAddr = sockaddr_in()
    var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameOk = withUnsafeMutablePointer(to: &boundAddr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        Darwin.getsockname(fd, sa, &addrLen) == 0
      }
    }
    if !nameOk {
      Darwin.close(fd)
      stateLock.unlock()
      return false
    }

    self.listenFd = fd
    self._port = UInt16(bigEndian: boundAddr.sin_port)
    self.running = true
    stateLock.unlock()

    acceptQueue.async { [weak self] in
      self?.acceptLoop(serverFd: fd)
    }
    return true
  }

  public func stop() {
    stateLock.lock()
    running = false
    let fd = listenFd
    listenFd = -1
    _port = 0
    // Single-ownership POSIX FD model: only shutdown() in-flight client FDs while still tracked
    // so blocked recv/send calls wake immediately without closing FDs owned by worker threads.
    for cfd in activeClientFds {
      Darwin.shutdown(cfd, SHUT_RDWR)
    }
    let streamWriters = activeStreamWriters.values.compactMap { $0.value }
    activeClientFds.removeAll()
    activeStreamWriters.removeAll()
    stateLock.unlock()
    if fd >= 0 {
      Darwin.shutdown(fd, SHUT_RDWR)
      Darwin.close(fd)
    }
    for writer in streamWriters {
      writer.markClosed()
    }
  }

  private func acceptLoop(serverFd: Int32) {
    while isServerRunning(expectedFd: serverFd) {
      var clientAddr = sockaddr_in()
      var len = socklen_t(MemoryLayout<sockaddr_in>.size)
      let clientFd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
          Darwin.accept(serverFd, sa, &len)
        }
      }
      if clientFd < 0 {
        if errno == EINTR { continue }
        break
      }
      if !trackClientFd(clientFd) {
        Darwin.shutdown(clientFd, SHUT_RDWR)
        Darwin.close(clientFd)
        break
      }
      var yes: Int32 = 1
      setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
      Self.setSocketTimeouts(
        fd: clientFd,
        recvSec: Self.defaultSocketTimeoutSec,
        sendSec: Self.defaultSocketTimeoutSec
      )

      if connectionSemaphore.wait(timeout: .now()) == .timedOut {
        Self.setSocketTimeouts(fd: clientFd, recvSec: 1, sendSec: 1)
        sendImmediate(
          fd: clientFd,
          status: 503,
          contentType: "application/json",
          body: Data("{\"ok\":false,\"error\":\"server_busy\"}".utf8)
        )
        releaseClientFd(clientFd)
        continue
      }

      let sem = self.connectionSemaphore
      connQueue.async { [weak self] in
        defer { sem.signal() }
        guard let self else {
          // Single-ownership FD model: deinit -> stop() only shuts down client FDs,
          // so this closure still owns clientFd and must close it once.
          Darwin.close(clientFd)
          return
        }
        self.handleConnection(clientFd)
      }
    }
  }

  private func handleConnection(_ fd: Int32) {
    var handedOffToStream = false
    defer {
      if !handedOffToStream {
        releaseClientFd(fd)
      }
    }
    guard isClientFdActive(fd) else { return }

    var raw = Data()
    var buf = [UInt8](repeating: 0, count: 16384)
    var headerEndIndex: Int?
    var expectedContentLength = 0

    while headerEndIndex == nil {
      let n = Darwin.recv(fd, &buf, buf.count, 0)
      if n <= 0 {
        if n < 0 && errno == EINTR { continue }
        return
      }
      raw.append(buf, count: n)
      if raw.count > 65536 {
        return
      }
      if let range = raw.range(of: Data("\r\n\r\n".utf8)) {
        headerEndIndex = range.upperBound
      }
    }

    guard let bodyStart = headerEndIndex,
          let headerText = String(data: raw.prefix(bodyStart - 4), encoding: .utf8) else {
      return
    }

    let lines = headerText.components(separatedBy: "\r\n")
    guard let reqLine = lines.first else {
      return
    }
    let parts = reqLine.split(separator: " ")
    guard parts.count >= 2 else {
      return
    }
    let method = String(parts[0]).uppercased()
    let rawTarget = String(parts[1])

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      headers[k] = v
    }

    // Strictly authenticate every call with per-boot Bearer token before allocating/reading the body (constant-time comparison)
    let auth = headers["authorization"] ?? ""
    let expectedAuth = "Bearer \(token)"
    if token.isEmpty || !Self.constantTimeEqual(auth, expectedAuth) {
      sendImmediate(fd: fd, status: 401, contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"unauthorized\"}".utf8))
      return
    }

    if let clStr = headers["content-length"] {
      guard let cl = Int(clStr), cl >= 0, cl <= 32 * 1024 * 1024 else {
        sendImmediate(fd: fd, status: 400, contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"invalid_content_length\"}".utf8))
        return
      }
      expectedContentLength = cl
    }

    let initialBodyEnd = min(raw.count, bodyStart + expectedContentLength)
    var body = raw.subdata(in: bodyStart..<initialBodyEnd)
    while body.count < expectedContentLength {
      let n = Darwin.recv(fd, &buf, min(buf.count, expectedContentLength - body.count), 0)
      if n <= 0 {
        if n < 0 && errno == EINTR { continue }
        return
      }
      body.append(buf, count: n)
    }

    var pathOnly = rawTarget
    var queryMap: [String: String] = [:]
    if let qIdx = rawTarget.firstIndex(of: "?") {
      pathOnly = String(rawTarget[..<qIdx])
      let qStr = String(rawTarget[rawTarget.index(after: qIdx)...])
      if let comps = URLComponents(string: "http://127.0.0.1?\(qStr)"), let items = comps.queryItems {
        for item in items {
          queryMap[item.name] = item.value ?? ""
        }
      }
    }

    let req = IosLocalHttpRequest(method: method, path: pathOnly, query: queryMap, headers: headers, body: body)
    let resp: IosLocalHttpResponse
    if let pythonResp = Self.handlePythonRoute(req, clientFd: fd) {
      resp = pythonResp
    } else {
      resp = handler(req)
    }

    switch resp {
    case let .immediate(status, contentType, outBody):
      sendImmediate(fd: fd, status: status, contentType: contentType, body: outBody)

    case let .stream(streamCallback):
      // Long-lived NDJSON / SSE streams must not be aborted by the short request-read timeout.
      Self.setSocketTimeouts(fd: fd, recvSec: 0, sendSec: Self.streamSendTimeoutSec)
      let head = "HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson; charset=utf-8\r\nTransfer-Encoding: chunked\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
      let headData = Data(head.utf8)
      let ok = headData.withUnsafeBytes { rawPtr -> Bool in
        guard let base = rawPtr.baseAddress else { return false }
        var sent = 0
        while sent < headData.count {
          let n = Darwin.send(fd, base.advanced(by: sent), headData.count - sent, 0)
          if n > 0 { sent += n }
          else if n < 0 && errno == EINTR { continue }
          else { return false }
        }
        return true
      }
      if !ok {
        return
      }
      let writer = IosHttpStreamWriter(fd: fd) { [weak self] closedFd in
        self?.untrackClientFd(closedFd)
      }
      guard registerStreamWriter(writer, for: fd) else {
        writer.disownFd()
        return
      }
      handedOffToStream = true
      streamCallback(writer)
    }
  }

  private func sendImmediate(fd: Int32, status: Int, contentType: String, body: Data) {
    let reason: String
    switch status {
    case 200: reason = "OK"
    case 400: reason = "Bad Request"
    case 401: reason = "Unauthorized"
    case 404: reason = "Not Found"
    case 503: reason = "Service Unavailable"
    default: reason = "Internal Server Error"
    }
    let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
    var packet = Data(header.utf8)
    packet.append(body)
    _ = packet.withUnsafeBytes { rawPtr -> Bool in
      guard let base = rawPtr.baseAddress else { return true }
      var sent = 0
      while sent < packet.count {
        let n = Darwin.send(fd, base.advanced(by: sent), packet.count - sent, 0)
        if n > 0 { sent += n }
        else if n < 0 && errno == EINTR { continue }
        else { return false }
      }
      return true
    }
  }

  /// Dynamic Obj-C runtime proxy for `GbPythonBridge` so `IosLocalHttpServer` can serve
  /// `/v1/python/status` and `/v1/python/exec` without requiring eager linker coupling.
  @objc private protocol GbPythonBridgeRuntimeProxy: NSObjectProtocol {
    @objc static func shared() -> AnyObject
    @objc func statusDictionary() -> NSDictionary
    @objc func executeRequest(_ request: NSDictionary) -> NSDictionary
  }

  private static func resolvePythonBridge() -> AnyObject? {
    guard let cls = NSClassFromString("GbPythonBridge") as? NSObject.Type else {
      return nil
    }
    let sharedSel = NSSelectorFromString("shared")
    guard cls.responds(to: sharedSel),
          let unmanaged = cls.perform(sharedSel) else {
      return nil
    }
    return unmanaged.takeUnretainedValue()
  }

  private static func handlePythonRoute(_ req: IosLocalHttpRequest, clientFd: Int32) -> IosLocalHttpResponse? {
    switch (req.method, req.path) {
    case ("GET", "/v1/python/status"), ("POST", "/v1/python/status"):
      guard let bridge = resolvePythonBridge() else {
        return .json(200, [
          "ok": true,
          "available": false,
          "initialized": false,
          "version": "",
          "frameworkPath": "",
          "stdlibPath": "",
          "reason": "当前安装包未内嵌原生 Python 3 运行时（Python.xcframework），如需使用 python3 请开启构建内嵌或连接远程主机。"
        ])
      }
      let statusSel = NSSelectorFromString("statusDictionary")
      if bridge.responds(to: statusSel),
         let unmanaged = bridge.perform(statusSel),
         let dict = unmanaged.takeUnretainedValue() as? [String: Any] {
        return .json(200, dict)
      }
      return .json(500, ["ok": false, "available": false, "error": "python_bridge_status_failed"])

    case ("POST", "/v1/python/exec"):
      let parsedObj: Any
      if req.body.isEmpty {
        parsedObj = [String: Any]()
      } else if let obj = try? JSONSerialization.jsonObject(with: req.body, options: []) {
        parsedObj = obj
      } else {
        return .json(400, ["ok": false, "error": "invalid_json_body"])
      }
      guard let payload = parsedObj as? [String: Any] else {
        return .json(400, ["ok": false, "error": "json_body_must_be_object"])
      }

      if let timeoutMs = payload["timeoutMs"] as? NSNumber {
        let clampedSec = max(Self.defaultSocketTimeoutSec, min(130, Int(ceil(timeoutMs.doubleValue / 1000.0)) + 10))
        Self.setSocketTimeouts(fd: clientFd, recvSec: Self.defaultSocketTimeoutSec, sendSec: clampedSec)
      } else {
        Self.setSocketTimeouts(fd: clientFd, recvSec: Self.defaultSocketTimeoutSec, sendSec: 40)
      }

      guard let bridge = resolvePythonBridge() else {
        return .json(200, [
          "ok": false,
          "available": false,
          "exitCode": 127,
          "stdout": "",
          "stderr": "当前安装包未内嵌原生 Python 3 运行时（Python.xcframework），如需使用 python3 请开启构建内嵌或连接远程主机。\n",
          "timedOut": false,
          "durationMs": 0
        ])
      }
      let execSel = NSSelectorFromString("executeRequest:")
      if bridge.responds(to: execSel),
         let unmanaged = bridge.perform(execSel, with: payload as NSDictionary),
         let dict = unmanaged.takeUnretainedValue() as? [String: Any] {
        return .json(200, dict)
      }
      return .json(500, [
        "ok": false,
        "available": false,
        "exitCode": 1,
        "stdout": "",
        "stderr": "python3: 原生桥接调用失败\n",
        "timedOut": false,
        "durationMs": 0
      ])

    default:
      return nil
    }
  }
}
