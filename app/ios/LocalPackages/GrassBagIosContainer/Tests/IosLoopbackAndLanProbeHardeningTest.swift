import Darwin
import Foundation

// Standalone offline verification harness for iOS loopback RPC & LAN probe hardening.
// Compile & run on macOS with:
//   xcrun swiftc -parse-as-library \
//     app/ios/LocalPackages/GrassBagIosContainer/Tests/IosLoopbackAndLanProbeHardeningTest.swift \
//     -o /tmp/ios_loopback_lan_probe_test && /tmp/ios_loopback_lan_probe_test

private final class TestNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
  private let lock = NSLock()
  private var _redirectAttempts = 0

  var redirectAttempts: Int {
    lock.lock()
    defer { lock.unlock() }
    return _redirectAttempts
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    lock.lock()
    _redirectAttempts += 1
    lock.unlock()
    completionHandler(nil)
  }
}

private final class TestOneShotResultBox<Value> {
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

private struct RecordedHttpRequest {
  let method: String
  let path: String
  let headers: [String: String]
}

private struct MockHttpResponse {
  let statusLine: String
  let headers: [String: String]
  let body: String
  let delaySec: TimeInterval
}

private final class LoopbackTestHttpServer {
  private let listenFd: Int32
  let port: UInt16
  private let handler: (RecordedHttpRequest) -> MockHttpResponse
  private let lock = NSLock()
  private var stopped = false
  private var _requests: [RecordedHttpRequest] = []
  private let acceptQueue = DispatchQueue(label: "dev.grassbag.test.loopback.accept", attributes: .concurrent)

  var requests: [RecordedHttpRequest] {
    lock.lock()
    defer { lock.unlock() }
    return _requests
  }

  init(handler: @escaping (RecordedHttpRequest) -> MockHttpResponse) throws {
    self.handler = handler
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
      throw NSError(domain: "LoopbackTestHttpServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
    }
    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindRes = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindRes == 0 else {
      close(fd)
      throw NSError(domain: "LoopbackTestHttpServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "bind() failed"])
    }

    var boundAddr = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(fd, $0, &boundLen)
      }
    }
    guard nameRes == 0 else {
      close(fd)
      throw NSError(domain: "LoopbackTestHttpServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "getsockname() failed"])
    }

    guard listen(fd, 16) == 0 else {
      close(fd)
      throw NSError(domain: "LoopbackTestHttpServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "listen() failed"])
    }

    self.listenFd = fd
    self.port = UInt16(bigEndian: boundAddr.sin_port)

    acceptQueue.async { [weak self] in
      self?.acceptLoop()
    }
  }

  private func isStopped() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return stopped
  }

  func stop() {
    lock.lock()
    if stopped {
      lock.unlock()
      return
    }
    stopped = true
    lock.unlock()
    shutdown(listenFd, SHUT_RDWR)
    close(listenFd)
  }

  private func acceptLoop() {
    while !isStopped() {
      var clientAddr = sockaddr_in()
      var len = socklen_t(MemoryLayout<sockaddr_in>.size)
      let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          accept(listenFd, $0, &len)
        }
      }
      if clientFd < 0 {
        if isStopped() { break }
        continue
      }
      acceptQueue.async { [weak self] in
        self?.handleClient(clientFd)
      }
    }
  }

  private func handleClient(_ clientFd: Int32) {
    defer { close(clientFd) }
    var noSigPipe: Int32 = 1
    _ = setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    var raw = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while raw.count < 65536 {
      let n = read(clientFd, &buf, buf.count)
      if n <= 0 { break }
      raw.append(contentsOf: buf[0..<n])
      if let str = String(data: raw, encoding: .utf8), str.contains("\r\n\r\n") {
        break
      }
    }

    guard let text = String(data: raw, encoding: .utf8),
          let headerEnd = text.range(of: "\r\n\r\n") else {
      return
    }
    let headerBlock = String(text[..<headerEnd.lowerBound])
    let lines = headerBlock.components(separatedBy: "\r\n")
    guard let requestLine = lines.first else { return }
    let parts = requestLine.split(separator: " ")
    let method = parts.count > 0 ? String(parts[0]) : "GET"
    let path = parts.count > 1 ? String(parts[1]) : "/"

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      if let colon = line.firstIndex(of: ":") {
        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        headers[key] = val
      }
    }

    let req = RecordedHttpRequest(method: method, path: path, headers: headers)
    lock.lock()
    _requests.append(req)
    lock.unlock()

    let resp = handler(req)
    if resp.delaySec > 0 {
      let deadline = Date().addingTimeInterval(resp.delaySec)
      while Date() < deadline && !isStopped() {
        Thread.sleep(forTimeInterval: 0.01)
      }
    }
    if isStopped() { return }

    let bodyData = Data(resp.body.utf8)
    var wire = "HTTP/1.1 \(resp.statusLine)\r\n"
    for (k, v) in resp.headers {
      wire += "\(k): \(v)\r\n"
    }
    wire += "Content-Length: \(bodyData.count)\r\n"
    wire += "Connection: close\r\n\r\n"
    wire += resp.body

    let bytes = Array(wire.utf8)
    var sent = 0
    while sent < bytes.count {
      let w = bytes.withUnsafeBytes { ptr -> Int in
        guard let base = ptr.baseAddress else { return -1 }
        return write(clientFd, base.advanced(by: sent), bytes.count - sent)
      }
      if w <= 0 { break }
      sent += w
    }
  }
}

private func makeDirectNoRedirectConfig(timeoutSec: TimeInterval, resourceTimeoutSec: TimeInterval) -> URLSessionConfiguration {
  let cfg = URLSessionConfiguration.ephemeral
  cfg.timeoutIntervalForRequest = timeoutSec
  cfg.timeoutIntervalForResource = resourceTimeoutSec
  cfg.connectionProxyDictionary = [:]
  return cfg
}

private func performSupervisorRpc(
  url: URL,
  bearerToken: String,
  timeoutSec: TimeInterval,
  waitTimeoutSec: TimeInterval? = nil
) -> (json: [String: Any]?, statusCode: Int?, timedOut: Bool, redirectAttempts: Int) {
  var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSec)
  req.httpMethod = "GET"
  req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")

  let cfg = makeDirectNoRedirectConfig(timeoutSec: timeoutSec, resourceTimeoutSec: timeoutSec + 0.5)
  let delegate = TestNoRedirectDelegate()
  let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

  let box = TestOneShotResultBox<(json: [String: Any]?, statusCode: Int?)>(defaultValue: (nil, nil))
  let task = session.dataTask(with: req) { data, resp, _ in
    let statusCode = (resp as? HTTPURLResponse)?.statusCode
    var parsed: [String: Any]?
    if let http = resp as? HTTPURLResponse,
       !(300...399).contains(http.statusCode),
       let data,
       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      parsed = obj
    }
    _ = box.resolve((parsed, statusCode))
  }
  task.resume()

  let effectiveWait = waitTimeoutSec ?? (timeoutSec + 0.5)
  let outcome = box.wait(timeout: .now() + effectiveWait) {
    task.cancel()
    session.invalidateAndCancel()
  }
  if !outcome.timedOut {
    session.finishTasksAndInvalidate()
  }
  return (outcome.value.json, outcome.value.statusCode, outcome.timedOut, delegate.redirectAttempts)
}

private func performGbridgeCapabilitiesProbe(
  baseUrl: String,
  token: String,
  timeoutSec: TimeInterval = 1.6
) -> (ok: Bool, dshVersion: String?, timedOut: Bool, redirectAttempts: Int) {
  guard let url = URL(string: "\(baseUrl)/gbridge/v1/capabilities") else {
    return (false, nil, false, 0)
  }
  var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSec)
  if !token.isEmpty {
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
  }
  let cfg = makeDirectNoRedirectConfig(timeoutSec: timeoutSec, resourceTimeoutSec: timeoutSec + 0.2)
  let delegate = TestNoRedirectDelegate()
  let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

  let box = TestOneShotResultBox<(ok: Bool, dshVersion: String?)>(defaultValue: (false, nil))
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

  let outcome = box.wait(timeout: .now() + timeoutSec + 0.2) {
    task.cancel()
    session.invalidateAndCancel()
  }
  if !outcome.timedOut {
    session.finishTasksAndInvalidate()
  }
  return (outcome.value.ok, outcome.value.dshVersion, outcome.timedOut, delegate.redirectAttempts)
}

@main
struct IosLoopbackAndLanProbeHardeningTests {
  static var passed = 0

  static func check(_ condition: Bool, _ message: String) {
    if !condition {
      fputs("FAIL: \(message)\n", stderr)
      exit(1)
    }
  }

  static func run(_ name: String, _ block: () throws -> Void) {
    do {
      try block()
      passed += 1
      print("PASS: \(name)")
    } catch {
      fputs("FAIL: \(name) -> \(error)\n", stderr)
      exit(1)
    }
  }

  static func main() {
    signal(SIGPIPE, SIG_IGN)

    run("302 redirect is not followed and Bearer token never leaks to redirect target") {
      let sinkServer = try LoopbackTestHttpServer { _ in
        MockHttpResponse(
          statusLine: "200 OK",
          headers: ["Content-Type": "application/json"],
          body: #"{"ok":true,"dshVersion":"9.9.9"}"#,
          delaySec: 0
        )
      }
      defer { sinkServer.stop() }

      let originServer = try LoopbackTestHttpServer { _ in
        MockHttpResponse(
          statusLine: "302 Found",
          headers: [
            "Location": "http://127.0.0.1:\(sinkServer.port)/steal-token",
            "Content-Type": "application/json",
          ],
          body: #"{"ok":true,"dshVersion":"spoofed"}"#,
          delaySec: 0
        )
      }
      defer { originServer.stop() }

      let secretToken = "gb-loopback-secret-token-r21-a2"
      let rpcUrl = URL(string: "http://127.0.0.1:\(originServer.port)/v1/health")!
      let rpcRes = performSupervisorRpc(url: rpcUrl, bearerToken: secretToken, timeoutSec: 1.5)
      check(!rpcRes.timedOut, "supervisor RPC should not time out on 302")
      check(rpcRes.statusCode == 302, "supervisor RPC should receive 302 directly without following")
      check(rpcRes.json == nil, "supervisor RPC must reject 3xx JSON body")
      check(rpcRes.redirectAttempts == 1, "delegate must intercept the 302 redirect once")

      let capRes = performGbridgeCapabilitiesProbe(
        baseUrl: "http://127.0.0.1:\(originServer.port)",
        token: secretToken
      )
      check(!capRes.timedOut, "gbridge probe should not time out on 302")
      check(!capRes.ok && capRes.dshVersion == nil, "gbridge probe must fail-closed on 302")
      check(capRes.redirectAttempts == 1, "gbridge probe delegate must intercept 302 once")

      check(sinkServer.requests.isEmpty, "redirect sink server must receive zero requests (no Bearer token leak)")
      check(originServer.requests.count == 2, "origin server should have seen both initial requests")
      check(
        originServer.requests.allSatisfy { $0.headers["authorization"] == "Bearer \(secretToken)" },
        "origin requests should carry expected Bearer header"
      )
    }

    run("LAN probe blocks 302 captive-portal redirects without following to 200 landing page") {
      let portalServer = try LoopbackTestHttpServer { _ in
        MockHttpResponse(
          statusLine: "200 OK",
          headers: ["Content-Type": "application/json"],
          body: #"{"dshVersion":"fake-portal"}"#,
          delaySec: 0
        )
      }
      defer { portalServer.stop() }

      let lanHost = try LoopbackTestHttpServer { _ in
        MockHttpResponse(
          statusLine: "302 Found",
          headers: ["Location": "http://127.0.0.1:\(portalServer.port)/captive-login"],
          body: "",
          delaySec: 0
        )
      }
      defer { lanHost.stop() }

      let cfg = makeDirectNoRedirectConfig(timeoutSec: 0.55, resourceTimeoutSec: 0.65)
      cfg.httpMaximumConnectionsPerHost = 4
      let delegate = TestNoRedirectDelegate()
      let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
      defer { session.finishTasksAndInvalidate() }

      let sem = DispatchSemaphore(value: 0)
      var statusCode: Int?
      let url = URL(string: "http://127.0.0.1:\(lanHost.port)/api/health")!
      let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.50)
      session.dataTask(with: req) { _, resp, _ in
        statusCode = (resp as? HTTPURLResponse)?.statusCode
        sem.signal()
      }.resume()

      check(sem.wait(timeout: .now() + 2.0) == .success, "LAN probe request should complete promptly")
      check(statusCode == 302, "LAN probe must observe 302 instead of following to 200")
      check(delegate.redirectAttempts == 1, "LAN probe delegate must block redirect")
      check(portalServer.requests.isEmpty, "captive portal target must not be contacted")
    }

    run("Timeout cancels in-flight task and OneShotResultBox prevents late-callback data races") {
      let slowServer = try LoopbackTestHttpServer { _ in
        MockHttpResponse(
          statusLine: "200 OK",
          headers: ["Content-Type": "application/json"],
          body: #"{"ok":true}"#,
          delaySec: 0.45
        )
      }
      defer { slowServer.stop() }

      let start = Date()
      let slowUrl = URL(string: "http://127.0.0.1:\(slowServer.port)/v1/slow")!
      let res = performSupervisorRpc(url: slowUrl, bearerToken: "tok", timeoutSec: 2.0, waitTimeoutSec: 0.08)
      let elapsed = Date().timeIntervalSince(start)

      check(res.timedOut, "slow loopback RPC must time out")
      check(res.json == nil, "timed-out RPC must return nil")
      check(elapsed < 0.35, "timeout must cancel promptly without waiting for slow server (elapsed=\(elapsed)s)")

      // Wait briefly to ensure any late socket teardown/callback does not crash or corrupt state.
      Thread.sleep(forTimeInterval: 0.1)

      // Concurrent stress test at timeout boundary
      let group = DispatchGroup()
      for i in 0..<100 {
        let box = TestOneShotResultBox<Int>(defaultValue: -1)
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
          _ = box.resolve(i)
          group.leave()
        }
        let outcome = box.wait(timeout: .now() + 0.0001) {}
        if outcome.timedOut {
          check(outcome.value == -1, "timed-out box must return defaultValue")
        } else {
          check(outcome.value == i, "resolved box must return exact resolved value")
        }
      }
      check(group.wait(timeout: .now() + 2.0) == .success, "all concurrent race tasks finished cleanly")
    }

    run("connectionProxyDictionary empty dict disables system proxy and direct loopback RPC succeeds") {
      let cfg = makeDirectNoRedirectConfig(timeoutSec: 1.5, resourceTimeoutSec: 2.0)
      check(cfg.connectionProxyDictionary != nil, "connectionProxyDictionary must be explicitly set")
      check(cfg.connectionProxyDictionary?.isEmpty == true, "connectionProxyDictionary must be empty [:] to bypass system proxy")

      let server = try LoopbackTestHttpServer { req in
        if req.path == "/v1/health" {
          return MockHttpResponse(
            statusLine: "200 OK",
            headers: ["Content-Type": "application/json"],
            body: #"{"ok":true,"mode":"direct"}"#,
            delaySec: 0
          )
        }
        if req.path == "/gbridge/v1/capabilities" {
          return MockHttpResponse(
            statusLine: "200 OK",
            headers: ["Content-Type": "application/json"],
            body: #"{"dshVersion":" 2.4.1 "}"#,
            delaySec: 0
          )
        }
        return MockHttpResponse(statusLine: "404 Not Found", headers: [:], body: "", delaySec: 0)
      }
      defer { server.stop() }

      let healthUrl = URL(string: "http://127.0.0.1:\(server.port)/v1/health")!
      let rpc = performSupervisorRpc(url: healthUrl, bearerToken: "direct-tok", timeoutSec: 1.5)
      check(!rpc.timedOut, "direct loopback RPC should succeed without timeout")
      check(rpc.statusCode == 200, "direct loopback RPC should return 200")
      check((rpc.json?["ok"] as? Bool) == true, "direct loopback RPC JSON ok should be true")
      check((rpc.json?["mode"] as? String) == "direct", "direct loopback RPC payload preserved")

      let cap = performGbridgeCapabilitiesProbe(
        baseUrl: "http://127.0.0.1:\(server.port)",
        token: "direct-tok"
      )
      check(!cap.timedOut && cap.ok, "direct gbridge capabilities probe should succeed")
      check(cap.dshVersion == "2.4.1", "dshVersion should be trimmed cleanly")
    }

    print("ALL \(passed) IosLoopbackAndLanProbeHardening standalone tests passed!")
  }
}
