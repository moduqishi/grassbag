import Darwin
import Foundation

// Standalone offline verification harness for iOS container offload path traversal,
// bounded fallback search, and system proxy URL normalization hardening (R48-A2 / #680).
// Compiles directly against production `IosOffloadAndProxyHardening` in `IosRuntimeController.swift`.
// Compile & run on macOS with:
//   xcrun swiftc -parse-as-library \
//     app/ios/LocalPackages/GrassBagIosContainer/Sources/IosRuntimeController.swift \
//     app/ios/LocalPackages/GrassBagIosContainer/Tests/IosOffloadAndProxyHardeningR48Test.swift \
//     -o /tmp/ios_offload_proxy_hardening_r48_test && /tmp/ios_offload_proxy_hardening_r48_test

@main
struct IosOffloadAndProxyHardeningR48Tests {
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

  static func makeTempSandbox(_ prefix: String) throws -> (
    root: URL,
    runtimeRoot: URL,
    homeDir: URL,
    workspaceDir: URL,
    docsDir: URL,
    backupsDir: URL,
    stateFile: URL,
    outsideDir: URL,
    outsideSecret: URL
  ) {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    let runtimeRoot = root.appendingPathComponent("grassbag-runtime", isDirectory: true)
    let homeDir = runtimeRoot.appendingPathComponent("home", isDirectory: true)
    let workspaceDir = homeDir.appendingPathComponent("workspace", isDirectory: true)
    let docsParent = root.appendingPathComponent("Documents", isDirectory: true)
    let docsDir = docsParent.appendingPathComponent("workspace", isDirectory: true)
    let backupsDir = docsParent.appendingPathComponent("GrassBagBackups", isDirectory: true)
    let outsideDir = root.appendingPathComponent("outside-secret-dir", isDirectory: true)

    for dir in [workspaceDir, docsDir, backupsDir, outsideDir] {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    let stateFile = runtimeRoot.appendingPathComponent("runtime-state.json")
    try "SENSITIVE_RUNTIME_STATE_TOKEN=secret-state-token".write(to: stateFile, atomically: true, encoding: .utf8)

    let backupFile = backupsDir.appendingPathComponent("GrassBag-iOS-Backup.gbag.enc")
    try "SENSITIVE_BACKUP_PAYLOAD=secret-backup".write(to: backupFile, atomically: true, encoding: .utf8)

    let outsideSecret = outsideDir.appendingPathComponent("token.txt")
    try "SENSITIVE_OUTSIDE_SECRET=must-never-leak".write(to: outsideSecret, atomically: true, encoding: .utf8)

    return (root, runtimeRoot, homeDir, workspaceDir, docsDir, backupsDir, stateFile, outsideDir, outsideSecret)
  }

  static func main() {
    run("resolveAllowedGuestPath allows canonical /root and /var/grassbag/documents paths with /var -> /private/var consistency") {
      let sb = try makeTempSandbox("r48-guest-valid")
      defer { try? FileManager.default.removeItem(at: sb.root) }

      let helloFile = sb.workspaceDir.appendingPathComponent("hello.txt")
      try "hello".write(to: helloFile, atomically: true, encoding: .utf8)
      let docFile = sb.docsDir.appendingPathComponent("note.md")
      try "doc".write(to: docFile, atomically: true, encoding: .utf8)

      let canonHome = sb.homeDir.resolvingSymlinksInPath().standardizedFileURL.path
      let canonDocs = sb.docsDir.resolvingSymlinksInPath().standardizedFileURL.path

      let rootRes = IosOffloadAndProxyHardening.resolveAllowedGuestPath(
        "/root",
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      check(rootRes?.path == canonHome, "expected /root -> \(canonHome), got \(String(describing: rootRes?.path))")

      let normalizedRes = IosOffloadAndProxyHardening.resolveAllowedGuestPath(
        "//root///workspace/./sub/../hello.txt",
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      check(
        normalizedRes?.path == "\(canonHome)/workspace/hello.txt",
        "redundant slashes and dot segments should normalize cleanly: \(String(describing: normalizedRes?.path))"
      )

      let docRes = IosOffloadAndProxyHardening.resolveAllowedGuestPath(
        "/var/grassbag/documents/note.md",
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      check(docRes?.path == "\(canonDocs)/note.md", "expected documents path inside \(canonDocs)")

      let futureFile = IosOffloadAndProxyHardening.resolveAllowedGuestPath(
        "/root/workspace/new-output.json",
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      check(futureFile?.path == "\(canonHome)/workspace/new-output.json", "non-existent file in valid dir should resolve")

      // Verify `/var/...` vs `/private/var/...` root consistency explicitly on Darwin.
      if sb.homeDir.path.hasPrefix("/var/") {
        let privateHome = URL(fileURLWithPath: "/private" + sb.homeDir.path, isDirectory: true)
        let r1 = IosOffloadAndProxyHardening.resolveAllowedGuestPath(
          "/root/workspace/hello.txt",
          homeDir: sb.homeDir,
          sharedDocumentsDir: sb.docsDir
        )
        let r2 = IosOffloadAndProxyHardening.resolveAllowedGuestPath(
          "/root/workspace/hello.txt",
          homeDir: privateHome,
          sharedDocumentsDir: sb.docsDir
        )
        check(r1 == r2 && r1 != nil, "/var and /private/var root URLs must canonicalize identically")
      }
    }

    run("resolveAllowedGuestPath blocks .. traversal, prefix confusion, and unknown host/guest absolute paths") {
      let sb = try makeTempSandbox("r48-guest-escape")
      defer { try? FileManager.default.removeItem(at: sb.root) }

      let blockedPaths = [
        "/root/../runtime-state.json",
        "/root/../../runtime-state.json",
        "/root/workspace/../../runtime-state.json",
        "/root/..",
        "/root/../../../etc/passwd",
        "/var/grassbag/documents/../GrassBagBackups/GrassBag-iOS-Backup.gbag.enc",
        "/var/grassbag/documents/..",
        "/root2/workspace",
        "/root-evil/file",
        "/var/grassbag/documents2/note.md",
        "/etc/passwd",
        "/private/var/mobile/Containers/Data/runtime-state.json",
        sb.stateFile.path,
        sb.homeDir.path,
        "/",
        "",
        "relative/path",
        "/root/workspace/bad\0name",
      ]

      for bad in blockedPaths {
        let resolved = IosOffloadAndProxyHardening.resolveAllowedGuestPath(
          bad,
          homeDir: sb.homeDir,
          sharedDocumentsDir: sb.docsDir
        )
        check(resolved == nil, "must reject escaping/unknown path: \(bad), got \(String(describing: resolved?.path))")
      }
    }

    run("resolveAllowedGuestPath blocks escaping symlinks, symlink dirs, dangling symlinks, and symlink loops") {
      let fm = FileManager.default
      let sb = try makeTempSandbox("r48-guest-symlink")
      defer { try? fm.removeItem(at: sb.root) }

      let fileEscapeLink = sb.workspaceDir.appendingPathComponent("escape_state.json")
      try fm.createSymbolicLink(at: fileEscapeLink, withDestinationURL: sb.stateFile)

      let dirEscapeLink = sb.workspaceDir.appendingPathComponent("escape_dir")
      try fm.createSymbolicLink(at: dirEscapeLink, withDestinationURL: sb.outsideDir)

      let rootDirEscapeLink = sb.workspaceDir.appendingPathComponent("escape_fs_root")
      try fm.createSymbolicLink(at: rootDirEscapeLink, withDestinationURL: URL(fileURLWithPath: "/"))

      let danglingOutsideLink = sb.workspaceDir.appendingPathComponent("dangling_outside")
      try fm.createSymbolicLink(atPath: danglingOutsideLink.path, withDestinationPath: "/etc/nonexistent-grassbag-r48")

      let danglingRelativeEscape = sb.workspaceDir.appendingPathComponent("dangling_rel_escape")
      try fm.createSymbolicLink(atPath: danglingRelativeEscape.path, withDestinationPath: "../../nonexistent-secret")

      let danglingInsideLink = sb.workspaceDir.appendingPathComponent("dangling_inside")
      try fm.createSymbolicLink(atPath: danglingInsideLink.path, withDestinationPath: "./does-not-exist")

      let loopA = sb.workspaceDir.appendingPathComponent("loop_a")
      let loopB = sb.workspaceDir.appendingPathComponent("loop_b")
      try fm.createSymbolicLink(atPath: loopA.path, withDestinationPath: "loop_b")
      try fm.createSymbolicLink(atPath: loopB.path, withDestinationPath: "loop_a")

      // Symlink pointing safely inside homeDir should still resolve inside canonical homeDir.
      let realInside = sb.workspaceDir.appendingPathComponent("real_inside.txt")
      try "safe".write(to: realInside, atomically: true, encoding: .utf8)
      let safeInsideLink = sb.workspaceDir.appendingPathComponent("safe_inside_link.txt")
      try fm.createSymbolicLink(at: safeInsideLink, withDestinationURL: realInside)

      let blocked = [
        "/root/workspace/escape_state.json",
        "/root/workspace/escape_dir",
        "/root/workspace/escape_dir/token.txt",
        "/root/workspace/escape_dir/new_file.txt",
        "/root/workspace/escape_fs_root\(sb.homeDir.path)/workspace/real_inside.txt",
        "/root/workspace/dangling_outside",
        "/root/workspace/dangling_rel_escape",
        "/root/workspace/dangling_inside",
        "/root/workspace/loop_a",
      ]
      for bad in blocked {
        let res = IosOffloadAndProxyHardening.resolveAllowedGuestPath(
          bad,
          homeDir: sb.homeDir,
          sharedDocumentsDir: sb.docsDir
        )
        check(res == nil, "must reject escaping/dangling/loop symlink path: \(bad), got \(String(describing: res?.path))")
      }

      let safeRes = IosOffloadAndProxyHardening.resolveAllowedGuestPath(
        "/root/workspace/safe_inside_link.txt",
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      check(
        safeRes?.path == realInside.resolvingSymlinksInPath().standardizedFileURL.path,
        "in-root non-dangling symlink should resolve to canonical inside target"
      )
    }

    run("mapPlainOffloadNodeArgs maps safe paths, preserves flags/inline code, and rejects traversal/symlinks") {
      let fm = FileManager.default
      let sb = try makeTempSandbox("r48-node-args")
      defer { try? fm.removeItem(at: sb.root) }

      let scriptFile = sb.workspaceDir.appendingPathComponent("app.js")
      try "console.log('ok')".write(to: scriptFile, atomically: true, encoding: .utf8)
      let docScript = sb.docsDir.appendingPathComponent("doc.js")
      try "console.log('doc')".write(to: docScript, atomically: true, encoding: .utf8)

      let escapeLink = sb.workspaceDir.appendingPathComponent("evil.js")
      try fm.createSymbolicLink(at: escapeLink, withDestinationURL: sb.stateFile)
      let danglingLink = sb.workspaceDir.appendingPathComponent("dangling.js")
      try fm.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: "../../missing.js")

      let canonHome = sb.homeDir.resolvingSymlinksInPath().standardizedFileURL.path
      let canonDocs = sb.docsDir.resolvingSymlinksInPath().standardizedFileURL.path

      let ok1 = IosOffloadAndProxyHardening.mapPlainOffloadNodeArgs(
        ["-e", "console.log('/etc/passwd')", "--no-warnings"],
        hostCwd: sb.workspaceDir,
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      check(ok1 == .success(["-e", "console.log('/etc/passwd')", "--no-warnings"]), "inline -e code should pass untouched")

      let ok2 = IosOffloadAndProxyHardening.mapPlainOffloadNodeArgs(
        ["--require=/root/workspace/app.js", "/var/grassbag/documents/doc.js", "plain-arg"],
        hostCwd: sb.workspaceDir,
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      check(
        ok2 == .success(["--require=\(canonHome)/workspace/app.js", "\(canonDocs)/doc.js", "plain-arg"]),
        "valid /root and /var/grassbag/documents node args should map cleanly: \(ok2)"
      )

      let badCases: [[String]] = [
        ["/root/../../runtime-state.json"],
        ["/etc/passwd"],
        ["/private/var/mobile/secret.js"],
        ["../../runtime-state.json"],
        ["./../../runtime-state.json"],
        ["--require=/root/../runtime-state.json", "/root/workspace/app.js"],
        ["--env-file=../../runtime-state.json", "/root/workspace/app.js"],
        ["evil.js"],
        ["dangling.js"],
        ["--", "-e", "/root/../../runtime-state.json"],
        ["/root/workspace/app.js\0bad"],
      ]
      for args in badCases {
        let res = IosOffloadAndProxyHardening.mapPlainOffloadNodeArgs(
          args,
          hostCwd: sb.workspaceDir,
          homeDir: sb.homeDir,
          sharedDocumentsDir: sb.docsDir
        )
        if case .success(let mapped) = res {
          check(false, "expected node args \(args) to be rejected, but got \(mapped)")
        }
      }
    }

    run("runFallbackSearch finds valid matches, skips symlinks/FIFOs, and rejects out-of-bounds targets") {
      let fm = FileManager.default
      let sb = try makeTempSandbox("r48-rg-basic")
      defer { try? fm.removeItem(at: sb.root) }

      let hitFile = sb.workspaceDir.appendingPathComponent("alpha.txt")
      try "line1\nNEEDLE_TOKEN_42 found here\nline3\n".write(to: hitFile, atomically: true, encoding: .utf8)

      let docHit = sb.docsDir.appendingPathComponent("shared.txt")
      try "NEEDLE_TOKEN_42 in documents\n".write(to: docHit, atomically: true, encoding: .utf8)

      // Create symlinks inside workspace pointing to outside secret file, outside dir, inside file, and dangling target.
      let symOutsideFile = sb.workspaceDir.appendingPathComponent("sym_outside.txt")
      try fm.createSymbolicLink(at: symOutsideFile, withDestinationURL: sb.outsideSecret)
      try "NEEDLE_TOKEN_42 LEAKED_FROM_OUTSIDE\n".write(to: sb.outsideSecret, atomically: true, encoding: .utf8)

      let symOutsideDir = sb.workspaceDir.appendingPathComponent("sym_outside_dir")
      try fm.createSymbolicLink(at: symOutsideDir, withDestinationURL: sb.outsideDir)

      let symInsideFile = sb.workspaceDir.appendingPathComponent("sym_inside.txt")
      try fm.createSymbolicLink(at: symInsideFile, withDestinationURL: hitFile)

      let symDangling = sb.workspaceDir.appendingPathComponent("sym_dangling.txt")
      try fm.createSymbolicLink(atPath: symDangling.path, withDestinationPath: "/etc/nonexistent-r48")

      // Non-regular file (FIFO): must be skipped without blocking.
      let fifoPath = sb.workspaceDir.appendingPathComponent("pipe.txt").path
      check(mkfifo(fifoPath, 0o600) == 0, "mkfifo should succeed in temp dir")

      // 1. Valid directory search in workspace: matches regular file only, skips all symlinks & FIFO.
      let res1 = IosOffloadAndProxyHardening.runFallbackSearch(
        args: ["NEEDLE_TOKEN_42"],
        cwd: sb.workspaceDir.path,
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      guard case .success(let out1) = res1 else {
        check(false, "expected valid workspace search to succeed, got \(res1)")
        return
      }
      check(out1.contains("/root/workspace/alpha.txt:2:NEEDLE_TOKEN_42 found here"), "expected alpha.txt match, got:\n\(out1)")
      check(!out1.contains("LEAKED_FROM_OUTSIDE"), "must never read outside symlink file or dir, got:\n\(out1)")
      check(!out1.contains("sym_inside.txt"), "must skip even internal symlinks during enumeration, got:\n\(out1)")
      check(!out1.contains("pipe.txt"), "must skip FIFO non-regular files, got:\n\(out1)")

      // 2. Valid search in /var/grassbag/documents
      let resDocs = IosOffloadAndProxyHardening.runFallbackSearch(
        args: ["NEEDLE_TOKEN_42", "/var/grassbag/documents"],
        cwd: sb.workspaceDir.path,
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      guard case .success(let outDocs) = resDocs else {
        check(false, "expected /var/grassbag/documents search to succeed, got \(resDocs)")
        return
      }
      check(outDocs.contains("/var/grassbag/documents/shared.txt:1:NEEDLE_TOKEN_42 in documents"), "expected documents match, got:\n\(outDocs)")

      // 3. Reject out-of-bounds target paths & cwd
      let rejectedArgs: [[String]] = [
        ["SENSITIVE", "/root/../../runtime-state.json"],
        ["SENSITIVE", "/etc/passwd"],
        ["SENSITIVE", "/private/var/mobile/secret.txt"],
        ["SENSITIVE", "../../runtime-state.json"],
        ["SENSITIVE", "/root/workspace/sym_outside.txt"],
        ["SENSITIVE", "/root/workspace/sym_outside_dir"],
        ["SENSITIVE", "/root/workspace/sym_dangling.txt"],
        ["--files", "/root/../../runtime-state.json"],
      ]
      for args in rejectedArgs {
        let r = IosOffloadAndProxyHardening.runFallbackSearch(
          args: args,
          cwd: sb.workspaceDir.path,
          homeDir: sb.homeDir,
          sharedDocumentsDir: sb.docsDir
        )
        if case .success(let out) = r {
          check(false, "expected runFallbackSearch(\(args)) to reject out-of-bounds path, got output: \(out)")
        }
      }

      let badCwdRes = IosOffloadAndProxyHardening.runFallbackSearch(
        args: ["SENSITIVE"],
        cwd: sb.runtimeRoot.path,
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      if case .success(let out) = badCwdRes {
        check(false, "expected out-of-bounds cwd to be rejected, got: \(out)")
      }
    }

    run("runFallbackSearch enforces single-file and cumulative read byte budgets to prevent OOM") {
      let fm = FileManager.default
      let sb = try makeTempSandbox("r48-rg-oom")
      defer { try? fm.removeItem(at: sb.root) }

      check(
        IosOffloadAndProxyHardening.fallbackSearchMaxSingleFileBytes == 2 * 1024 * 1024,
        "default single-file cap must be 2 MiB"
      )
      check(
        IosOffloadAndProxyHardening.fallbackSearchMaxTotalReadBytes == 16 * 1024 * 1024,
        "default total read cap must be 16 MiB"
      )

      // Part A: single file > 2 MiB default cap must be skipped, while small file is still matched.
      let smallFile = sb.workspaceDir.appendingPathComponent("small.txt")
      try "OOM_GUARD_MARKER small\n".write(to: smallFile, atomically: true, encoding: .utf8)

      let bigFile = sb.workspaceDir.appendingPathComponent("huge.txt")
      var bigData = Data("OOM_GUARD_MARKER huge\n".utf8)
      let padSize = (2 * 1024 * 1024) + 1024 - bigData.count
      bigData.append(Data(repeating: 0x61, count: padSize)) // 'a'
      try bigData.write(to: bigFile)

      let resSingle = IosOffloadAndProxyHardening.runFallbackSearch(
        args: ["OOM_GUARD_MARKER"],
        cwd: sb.workspaceDir.path,
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir
      )
      guard case .success(let outSingle) = resSingle else {
        check(false, "bounded search should succeed even when skipping oversized file: \(resSingle)")
        return
      }
      check(outSingle.contains("/root/workspace/small.txt:1:OOM_GUARD_MARKER small"), "small file should match, got:\n\(outSingle)")
      check(!outSingle.contains("huge.txt"), "file exceeding 2 MiB single-file limit must be skipped, got:\n\(outSingle)")

      // Part B: cumulative total read budget stops reading once total cap is exhausted.
      let batchDir = sb.workspaceDir.appendingPathComponent("batch", isDirectory: true)
      try fm.createDirectory(at: batchDir, withIntermediateDirectories: true)
      let chunkBody = "BATCH_MARKER\n" + String(repeating: "x", count: 1000)
      for i in 0..<6 {
        let f = batchDir.appendingPathComponent("chunk_\(i).txt")
        try chunkBody.write(to: f, atomically: true, encoding: .utf8)
      }

      // Each file is ~1013 bytes; cap total read at 2500 bytes -> at most 2 files can be read.
      let resTotal = IosOffloadAndProxyHardening.runFallbackSearch(
        args: ["BATCH_MARKER", "/root/workspace/batch"],
        cwd: sb.workspaceDir.path,
        homeDir: sb.homeDir,
        sharedDocumentsDir: sb.docsDir,
        maxSingleFileBytes: 2048,
        maxTotalReadBytes: 2500
      )
      guard case .success(let outTotal) = resTotal else {
        check(false, "cumulative bounded search should succeed: \(resTotal)")
        return
      }
      let matchedLines = outTotal.split(separator: "\n")
      check(
        matchedLines.count == 2,
        "expected exactly 2 files read within 2500-byte total cap, got \(matchedLines.count):\n\(outTotal)"
      )
    }

    run("normalizeSystemProxyUrl handles IPv4, domains, embedded ports, schemes, and IPv6 cleanly") {
      let validCases: [(String?, Int, String)] = [
        ("127.0.0.1", 7890, "http://127.0.0.1:7890"),
        ("  127.0.0.1  ", 7890, "http://127.0.0.1:7890"),
        ("127.0.0.1:7890", 7890, "http://127.0.0.1:7890"),
        ("127.0.0.1:8080", 7890, "http://127.0.0.1:7890"),
        ("http://127.0.0.1:7890/", 7890, "http://127.0.0.1:7890"),
        ("https://127.0.0.1/", 7890, "http://127.0.0.1:7890"),
        ("HTTP://PROXY.LOCAL:3128///", 7890, "http://PROXY.LOCAL:7890"),
        ("localhost", 1, "http://localhost:1"),
        ("my-proxy.corp.example", 65535, "http://my-proxy.corp.example:65535"),
        ("::1", 7890, "http://[::1]:7890"),
        ("[::1]", 7890, "http://[::1]:7890"),
        ("[::1]:7890", 7890, "http://[::1]:7890"),
        ("[::1]:8080", 7890, "http://[::1]:7890"),
        ("http://[::1]:7890", 7890, "http://[::1]:7890"),
        ("https://[::1]:7890/", 7890, "http://[::1]:7890"),
        ("2001:db8::1", 7890, "http://[2001:db8::1]:7890"),
        ("[::ffff:127.0.0.1]:3128", 7890, "http://[::ffff:127.0.0.1]:7890"),
      ]
      for (rawHost, port, expected) in validCases {
        let actual = IosOffloadAndProxyHardening.normalizeSystemProxyUrl(rawHost: rawHost, port: port)
        check(
          actual == expected,
          "normalizeSystemProxyUrl(\(String(describing: rawHost)), \(port)) expected \(expected), got \(String(describing: actual))"
        )
      }
    }

    run("normalizeSystemProxyUrl rejects injection chars, control chars, broken brackets, and invalid ports") {
      let invalidCases: [(String?, Int)] = [
        (nil, 7890),
        ("", 7890),
        ("   ", 7890),
        ("http://", 7890),
        ("https:///", 7890),
        ("127.0.0.1", 0),
        ("127.0.0.1", -1),
        ("127.0.0.1", 65536),
        ("127.0.0.1?token=1", 7890),
        ("127.0.0.1#frag", 7890),
        ("user@127.0.0.1", 7890),
        ("user:pass@127.0.0.1", 7890),
        ("127.0.0.1/evil", 7890),
        ("http://127.0.0.1/path", 7890),
        ("127.0.0.1\\evil", 7890),
        ("socks5://127.0.0.1", 7890),
        ("http://http://127.0.0.1", 7890),
        ("127.0.0.1\r\n", 7890),
        ("127.0.0.1\r\nX-Injected: 1", 7890),
        ("127.0.0.1\n", 7890),
        ("\n127.0.0.1", 7890),
        ("127.0.0.1\0", 7890),
        ("127.0.0.1\t", 7890),
        ("127.0.0.1 8080", 7890),
        ("[::1", 7890),
        ("::1]", 7890),
        ("[[::1]]", 7890),
        ("[::1][::2]", 7890),
        ("foo[::1]", 7890),
        ("[127.0.0.1]", 7890),
        ("[not-ipv6]", 7890),
        ("[::1]extra", 7890),
        ("[::1]:", 7890),
        ("[::1]:0", 7890),
        ("[::1]:65536", 7890),
        ("[::1]:abc", 7890),
        ("[::1]:7890:8080", 7890),
        (":::", 7890),
        ("127.0.0.1:", 7890),
        (":7890", 7890),
        ("127.0.0.1:0", 7890),
        ("127.0.0.1:65536", 7890),
        ("127.0.0.1:abc", 7890),
        ("127.0.0.1:7890:8080", 7890),
        ("127.0.0.1:-80", 7890),
        (".example.com", 7890),
        ("a..b.com", 7890),
        ("-bad.com", 7890),
        ("bad-.com", 7890),
        ("bad!host", 7890),
      ]
      for (rawHost, port) in invalidCases {
        let actual = IosOffloadAndProxyHardening.normalizeSystemProxyUrl(rawHost: rawHost, port: port)
        check(
          actual == nil,
          "normalizeSystemProxyUrl(\(String(describing: rawHost)), \(port)) must return nil, got \(String(describing: actual))"
        )
      }
    }

    print("ALL \(passed) IosOffloadAndProxyHardeningR48 standalone tests passed!")
  }
}
