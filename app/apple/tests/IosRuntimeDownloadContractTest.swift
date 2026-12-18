import Foundation

// Standalone offline verification harness for iOS / iPadOS runtime download error
// classification, mirror URL validation, candidate URL resolution, redirect/range/gzip
// safety checks, and MethodChannel return contracts (`setRuntimeMirrorUrl` / `cancelBootstrap`).
//
// Compile & run on macOS without a simulator:
//   xcrun swiftc -parse-as-library \
//     app/ios/LocalPackages/GrassBagIosContainer/Sources/IosTarGzExtractor.swift \
//     app/apple/tests/IosRuntimeDownloadContractTest.swift \
//     -lz -o /tmp/ios_runtime_download_contract_test && /tmp/ios_runtime_download_contract_test

@main
struct IosRuntimeDownloadContractTests {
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
    // 1. HTTP 404 is classified as IosDownloadError (never IosArchiveError.decompressionFailed)
    run("HTTP 404 and all-mirror 404 summary produce clear release-not-ready diagnosis") {
      let err404 = IosRuntimeDownloadPolicy.classifyHttpStatus(
        404,
        host: "github.com",
        releaseTag: "ios-runtime-arm64-r1",
        artifactName: "ios-alpine-arm64.gbag"
      )
      check(err404.isNotFound, "404 must set isNotFound=true")
      let desc = err404.localizedDescription
      check(desc.contains("HTTP 404"), "404 description must mention HTTP 404")
      check(desc.contains("ios-runtime-arm64-r1"), "404 description must include releaseTag")
      check(!desc.contains("归档解压失败"), "404 must NEVER be misreported as archive decompression failure")

      let all404 = IosRuntimeDownloadPolicy.summarizeMirrorFailures(
        [
          (host: "gh-proxy.com", error: IosRuntimeDownloadPolicy.classifyHttpStatus(404, host: "gh-proxy.com", releaseTag: "ios-runtime-arm64-r1", artifactName: "ios-alpine-arm64.gbag")),
          (host: "gh-proxy.org", error: IosRuntimeDownloadPolicy.classifyHttpStatus(404, host: "gh-proxy.org", releaseTag: "ios-runtime-arm64-r1", artifactName: "ios-alpine-arm64.gbag")),
          (host: "github.com", error: err404),
        ],
        label: "Alpine Linux ARM64 容器镜像",
        releaseTag: "ios-runtime-arm64-r1"
      )
      check(all404.isNotFound, "all-404 summary must mark isNotFound=true")
      let allDesc = all404.localizedDescription
      check(allDesc.contains("全部下载源均返回 HTTP 404"), "all-404 summary must clearly report all mirrors returned 404")
      check(allDesc.contains("ios-runtime-arm64-r1"), "all-404 summary must include releaseTag")
      check(!allDesc.contains("归档解压失败"), "all-404 summary must not mention decompression failure")
    }

    // 2. Network/TLS & disk-space transport error classification
    run("TLS, timeout, offline and disk-full transport errors are distinctly classified") {
      let tlsErr = IosRuntimeDownloadPolicy.classifyTransportError(
        NSError(domain: NSURLErrorDomain, code: NSURLErrorSecureConnectionFailed),
        host: "ghfast.top"
      )
      check(tlsErr.localizedDescription.contains("TLS/SSL"), "TLS error classified clearly")

      let timeoutErr = IosRuntimeDownloadPolicy.classifyTransportError(
        NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut),
        host: "gh-proxy.com"
      )
      check(timeoutErr.localizedDescription.contains("超时"), "timeout error classified clearly")

      let diskErr = IosRuntimeDownloadPolicy.classifyTransportError(
        NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError),
        host: "gh-proxy.com"
      )
      check(diskErr.isDiskSpaceError, "out-of-space error flagged as disk space error")
      check(diskErr.localizedDescription.contains("磁盘空间不足"), "disk space error readable")

      let mixed = IosRuntimeDownloadPolicy.summarizeMirrorFailures(
        [
          (host: "gh-proxy.com", error: timeoutErr),
          (host: "github.com", error: diskErr),
        ],
        label: "DSH 引擎包",
        releaseTag: "ios-runtime-arm64-r2"
      )
      check(mixed.isDiskSpaceError, "disk-full error must surface directly without masking behind mirror summary")
    }

    // 3. setRuntimeMirrorUrl validation & dual-key return contract
    run("setRuntimeMirrorUrl validates schemes/hosts and returns both customRuntimeMirrorUrl and url") {
      // Valid empty (reset to auto)
      if case let .success(empty) = IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl("   ") {
        check(empty.isEmpty, "blank resets to empty string")
      } else {
        check(false, "blank mirror must succeed")
      }

      // Valid HTTPS with trailing slashes stripped
      if case let .success(httpsNorm) = IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl(" https://gh-proxy.org/// ") {
        check(httpsNorm == "https://gh-proxy.org", "trailing slashes normalized")
      } else {
        check(false, "valid https mirror must succeed")
      }

      // Valid loopback & RFC1918 LAN HTTP mirrors
      for okUrl in [
        "http://127.0.0.1:8080/",
        "http://localhost:9000/runtime",
        "http://[::1]:8080",
        "http://192.168.1.50:8080/mirror/",
        "http://10.0.0.8:8080",
        "http://172.16.4.2:8000",
        "http://macbook.local:8080",
      ] {
        if case .failure(let e) = IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl(okUrl) {
          check(false, "expected \(okUrl) to be allowed, got: \(e.localizedDescription)")
        }
      }

      // Invalid public HTTP, non-HTTP schemes, embedded credentials, query/fragment, whitespace
      for badUrl in [
        "http://example.com/mirror",
        "http://8.8.8.8:8080",
        "http://172.32.0.1:8080",
        "ftp://mirror.example.com",
        "file:///tmp/runtime",
        "gh-proxy.com",
        "https://user:pass@mirror.example.com",
        "https://mirror.example.com?foo=bar",
        "https://mirror.example.com#frag",
        "https://mirror.example.com/with space",
      ] {
        if case .success(let val) = IosRuntimeDownloadPolicy.validateAndNormalizeCustomMirrorUrl(badUrl) {
          check(false, "expected \(badUrl) to be rejected, but got \(val)")
        }
      }

      // Dual-key return payload contract (fixes app_state.dart#L8580 reading customRuntimeMirrorUrl)
      let okPayload = IosRuntimeDownloadPolicy.buildSetMirrorResult(
        ok: true,
        normalizedUrl: "https://gh-proxy.org",
        error: nil,
        status: ["customRuntimeMirrorUrl": "https://gh-proxy.org"]
      )
      check((okPayload["ok"] as? Bool) == true, "ok == true")
      check((okPayload["customRuntimeMirrorUrl"] as? String) == "https://gh-proxy.org", "customRuntimeMirrorUrl key present")
      check((okPayload["url"] as? String) == "https://gh-proxy.org", "legacy url key preserved")
      check(okPayload["error"] == nil, "no error key on success")

      let failPayload = IosRuntimeDownloadPolicy.buildSetMirrorResult(
        ok: false,
        normalizedUrl: "",
        error: "公网镜像必须使用 https:// 加密协议",
        status: [:]
      )
      check((failPayload["ok"] as? Bool) == false, "ok == false on validation error")
      check((failPayload["error"] as? String)?.contains("https://") == true, "error message present")
    }

    // 4. candidateUrlsForArtifact excludes retired ghfast.top, includes gh-proxy.org + direct github.com, and formats custom mirrors
    run("candidateUrlsForArtifact drops ghfast.top, supports direct/LAN custom mirrors, and guarantees GitHub fallback") {
      let manifest: [String: Any] = [
        "githubRepo": "moduqishi/grassbag",
        "runtimeTag": "ios-runtime-arm64-r1",
      ]
      let itemWithLegacyDeadMirror: [String: Any] = [
        "filename": "ios-alpine-arm64.gbag",
        "urls": [
          "https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/ios-runtime-arm64-r1/ios-alpine-arm64.gbag",
          "https://ghfast.top/https://github.com/moduqishi/grassbag/releases/download/ios-runtime-arm64-r1/ios-alpine-arm64.gbag",
        ],
      ]

      let autoUrls = IosRuntimeDownloadPolicy.candidateUrlsForArtifact(
        item: itemWithLegacyDeadMirror,
        manifest: manifest,
        customMirrorUrl: ""
      ).map(\.absoluteString)

      check(!autoUrls.contains(where: { $0.contains("ghfast.top") }), "dead ghfast.top must be filtered out")
      check(autoUrls.first == "https://gh-proxy.com/https://github.com/moduqishi/grassbag/releases/download/ios-runtime-arm64-r1/ios-alpine-arm64.gbag", "gh-proxy.com first")
      check(autoUrls.contains("https://gh-proxy.org/https://github.com/moduqishi/grassbag/releases/download/ios-runtime-arm64-r1/ios-alpine-arm64.gbag"), "gh-proxy.org included")
      check(autoUrls.last == "https://github.com/moduqishi/grassbag/releases/download/ios-runtime-arm64-r1/ios-alpine-arm64.gbag", "direct github.com guaranteed as final fallback")

      // Non-proxy custom HTTPS directory tries clean/filename first AND clean/directUrl
      let customCdn = IosRuntimeDownloadPolicy.candidateUrlsForArtifact(
        item: itemWithLegacyDeadMirror,
        manifest: manifest,
        customMirrorUrl: "https://mirror.example.com/grassbag"
      ).map(\.absoluteString)
      check(customCdn[0] == "https://mirror.example.com/grassbag/ios-alpine-arm64.gbag", "non-proxy custom mirror tries clean/filename first")
      check(customCdn[1] == "https://mirror.example.com/grassbag/https://github.com/moduqishi/grassbag/releases/download/ios-runtime-arm64-r1/ios-alpine-arm64.gbag", "non-proxy custom mirror also tries clean/directUrl")

      // Private LAN HTTP custom mirror is NOT silently dropped
      let lanUrls = IosRuntimeDownloadPolicy.candidateUrlsForArtifact(
        item: itemWithLegacyDeadMirror,
        manifest: manifest,
        customMirrorUrl: "http://192.168.1.20:8080/rt"
      ).map(\.absoluteString)
      check(lanUrls[0] == "http://192.168.1.20:8080/rt/ios-alpine-arm64.gbag", "LAN HTTP custom mirror preserved")

      // Public HTTP custom mirror is ignored
      let unsafeCustom = IosRuntimeDownloadPolicy.candidateUrlsForArtifact(
        item: itemWithLegacyDeadMirror,
        manifest: manifest,
        customMirrorUrl: "http://evil.example.com/rt"
      ).map(\.absoluteString)
      check(!unsafeCustom.contains(where: { $0.contains("evil.example.com") }), "public HTTP custom mirror rejected")
    }

    // 5. Redirect safety, HTML detection, gzip magic, and HTTP 206 Content-Range validation
    run("Redirect downgrade protection, HTML/gzip guards, and Content-Range checks work accurately") {
      let httpsStart = URL(string: "https://github.com/moduqishi/grassbag/releases/download/r2/a.gbag")!
      let httpsNext = URL(string: "https://release-assets.githubusercontent.com/file")!
      let httpDowngrade = URL(string: "http://release-assets.githubusercontent.com/file")!
      let lanStart = URL(string: "http://192.168.1.10:8080/a.gbag")!
      let lanNext = URL(string: "http://192.168.1.10:8080/files/a.gbag")!

      check(IosRuntimeDownloadPolicy.isSafeRedirect(from: httpsStart, to: httpsNext), "HTTPS -> HTTPS redirect allowed")
      check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: httpsStart, to: httpDowngrade), "HTTPS -> HTTP downgrade rejected")
      check(IosRuntimeDownloadPolicy.isSafeRedirect(from: lanStart, to: lanNext), "LAN HTTP -> LAN HTTP redirect allowed")
      check(!IosRuntimeDownloadPolicy.isSafeRedirect(from: lanStart, to: httpDowngrade), "LAN HTTP -> public HTTP redirect rejected")

      check(IosRuntimeDownloadPolicy.isHtmlContentType("text/html; charset=utf-8"), "HTML error page detected")
      check(!IosRuntimeDownloadPolicy.isHtmlContentType("application/octet-stream"), "binary content-type accepted")

      check(IosRuntimeDownloadPolicy.expectsGzipMagic(for: "ios-alpine-arm64.gbag"), ".gbag expects gzip magic")
      check(IosRuntimeDownloadPolicy.hasValidGzipMagic([0x1F, 0x8B]), "valid gzip magic accepted")
      check(!IosRuntimeDownloadPolicy.hasValidGzipMagic([0x3C, 0x21]), "HTML <!DOCTYPE rejected as non-gzip")

      check(IosRuntimeDownloadPolicy.validateContentRange("bytes 1024-2047/2048", expectedOffset: 1024, expectedTotal: 2048), "valid 206 Content-Range accepted")
      check(!IosRuntimeDownloadPolicy.validateContentRange("bytes 0-2047/2048", expectedOffset: 1024, expectedTotal: 2048), "misaligned offset rejected")
      check(!IosRuntimeDownloadPolicy.validateContentRange("bytes 1024-2047/9999", expectedOffset: 1024, expectedTotal: 2048), "mismatched total rejected")
      check(!IosRuntimeDownloadPolicy.validateContentRange(nil, expectedOffset: 1024, expectedTotal: 2048), "missing Content-Range rejected")
    }

    // 6. cancelBootstrap return contract matches app_state.dart#L8564
    run("cancelBootstrap returns cancelling, kind, and cancelled fields matching Dart contract") {
      let activeRes = IosRuntimeDownloadPolicy.buildCancelBootstrapResult(wasActive: true)
      check((activeRes["ok"] as? Bool) == true, "active cancel ok == true")
      check((activeRes["cancelling"] as? Bool) == true, "active cancel cancelling == true")
      check((activeRes["kind"] as? String) == "bootstrap", "active cancel kind == bootstrap")
      check((activeRes["cancelled"] as? Bool) == true, "active cancel cancelled == true")

      let idleRes = IosRuntimeDownloadPolicy.buildCancelBootstrapResult(wasActive: false)
      check((idleRes["ok"] as? Bool) == true, "idle cancel ok == true")
      check((idleRes["cancelling"] as? Bool) == false, "idle cancel cancelling == false")
      check((idleRes["kind"] as? String) == "bootstrap", "idle cancel kind == bootstrap")
      check((idleRes["cancelled"] as? Bool) == false, "idle cancel cancelled == false")
    }

    print("ALL \(passed) iOS runtime download contract tests passed!")
  }
}
