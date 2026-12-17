import Darwin
import Foundation

public final class IosHttpStreamWriter {
  private let fd: Int32
  private let lock = NSLock()
  private var closed = false

  init(fd: Int32) {
    self.fd = fd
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

  private var listenFd: Int32 = -1
  public private(set) var port: UInt16 = 0
  private let token: String
  private let handler: Handler
  private var running = false
  private let acceptQueue = DispatchQueue(label: "dev.grassbag.ios.local-rpc-accept", qos: .userInitiated)
  private let connQueue = DispatchQueue(label: "dev.grassbag.ios.local-rpc-conn", qos: .userInitiated, attributes: .concurrent)

  public init(token: String, handler: @escaping Handler) {
    self.token = token
    self.handler = handler
  }

  deinit {
    stop()
  }

  public func start() -> Bool {
    if running && port > 0 { return true }
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 { return false }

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
      return false
    }

    self.listenFd = fd
    self.port = UInt16(bigEndian: boundAddr.sin_port)
    self.running = true

    acceptQueue.async { [weak self] in
      self?.acceptLoop(serverFd: fd)
    }
    return true
  }

  public func stop() {
    running = false
    if listenFd >= 0 {
      Darwin.close(listenFd)
      listenFd = -1
    }
  }

  private func acceptLoop(serverFd: Int32) {
    while running {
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
      connQueue.async { [weak self] in
        self?.handleConnection(clientFd)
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

    if let clStr = headers["content-length"], let cl = Int(clStr), cl > 0 {
      if cl > 32 * 1024 * 1024 {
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
