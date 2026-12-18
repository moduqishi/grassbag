import Darwin
import Foundation

public final class IosHttpStreamWriter {
  private let fd: Int32
  private let lock = NSLock()
  private var closed = false

  init(fd: Int32) {
    self.fd = fd
  }

  deinit {
    lock.lock()
    let shouldClose = !closed
    closed = true
    lock.unlock()
    if shouldClose {
      Darwin.close(fd)
    }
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
    lock.lock()
    defer { lock.unlock() }
    if closed { return }
    let header = Data(String(format: "%x\r\n", data.count).utf8)
    let footer = Data("\r\n".utf8)
    if !sendAll(header) || !sendAll(data) || !sendAll(footer) {
      closed = true
      Darwin.close(fd)
    }
  }

  public func finish() {
    lock.lock()
    defer { lock.unlock() }
    if closed { return }
    _ = sendAll(Data("0\r\n\r\n".utf8))
    closed = true
    Darwin.close(fd)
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

  private let stateLock = NSLock()
  private var listenFd: Int32 = -1
  private var _port: UInt16 = 0
  private var running = false
  private let token: String
  private let handler: Handler
  private let acceptQueue = DispatchQueue(label: "dev.grassbag.ios.local-rpc-accept", qos: .userInitiated)
  private let connQueue = DispatchQueue(label: "dev.grassbag.ios.local-rpc-conn", qos: .userInitiated, attributes: .concurrent)
  private let connectionSemaphore: DispatchSemaphore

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
    stateLock.unlock()
    if fd >= 0 {
      Darwin.shutdown(fd, SHUT_RDWR)
      Darwin.close(fd)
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
        Darwin.close(clientFd)
        continue
      }

      let sem = self.connectionSemaphore
      connQueue.async { [weak self] in
        defer { sem.signal() }
        guard let self else {
          Darwin.close(clientFd)
          return
        }
        self.handleConnection(clientFd)
      }
    }
  }

  private func handleConnection(_ fd: Int32) {
    var raw = Data()
    var buf = [UInt8](repeating: 0, count: 16384)
    var headerEndIndex: Int?
    var expectedContentLength = 0

    while headerEndIndex == nil {
      let n = Darwin.recv(fd, &buf, buf.count, 0)
      if n <= 0 {
        if n < 0 && errno == EINTR { continue }
        Darwin.close(fd)
        return
      }
      raw.append(buf, count: n)
      if raw.count > 65536 {
        Darwin.close(fd)
        return
      }
      if let range = raw.range(of: Data("\r\n\r\n".utf8)) {
        headerEndIndex = range.upperBound
      }
    }

    guard let bodyStart = headerEndIndex,
          let headerText = String(data: raw.prefix(bodyStart - 4), encoding: .utf8) else {
      Darwin.close(fd)
      return
    }

    let lines = headerText.components(separatedBy: "\r\n")
    guard let reqLine = lines.first else {
      Darwin.close(fd)
      return
    }
    let parts = reqLine.split(separator: " ")
    guard parts.count >= 2 else {
      Darwin.close(fd)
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

    if let clStr = headers["content-length"] {
      guard let cl = Int(clStr), cl >= 0, cl <= 32 * 1024 * 1024 else {
        sendImmediate(fd: fd, status: 400, contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"invalid_content_length\"}".utf8))
        Darwin.close(fd)
        return
      }
      expectedContentLength = cl
    }

    var body = raw.subdata(in: bodyStart..<raw.count)
    while body.count < expectedContentLength {
      let n = Darwin.recv(fd, &buf, min(buf.count, expectedContentLength - body.count), 0)
      if n <= 0 {
        if n < 0 && errno == EINTR { continue }
        Darwin.close(fd)
        return
      }
      body.append(buf, count: n)
    }

    // Strictly authenticate every call with per-boot Bearer token
    let auth = headers["authorization"] ?? ""
    if auth != "Bearer \(token)" {
      sendImmediate(fd: fd, status: 401, contentType: "application/json", body: Data("{\"ok\":false,\"error\":\"unauthorized\"}".utf8))
      Darwin.close(fd)
      return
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
    let resp = handler(req)

    switch resp {
    case let .immediate(status, contentType, outBody):
      sendImmediate(fd: fd, status: status, contentType: contentType, body: outBody)
      Darwin.close(fd)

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
        Darwin.close(fd)
        return
      }
      let writer = IosHttpStreamWriter(fd: fd)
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
}
