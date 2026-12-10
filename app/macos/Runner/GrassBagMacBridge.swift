import AppKit
import AVFoundation
import CoreGraphics
import CryptoKit
import Darwin
import FlutterMacOS
import Foundation
import PDFKit
import Photos
import Security
import Speech
import UniformTypeIdentifiers
import UserNotifications
import Vision
import WebKit

// MARK: - Helper Utilities

private func gbColorFromArgb(_ argb: Int?) -> NSColor? {
  guard let raw = argb else { return nil }
  let u = UInt32(truncatingIfNeeded: raw)
  let a = CGFloat((u >> 24) & 0xFF) / 255.0
  let r = CGFloat((u >> 16) & 0xFF) / 255.0
  let g = CGFloat((u >> 8) & 0xFF) / 255.0
  let b = CGFloat(u & 0xFF) / 255.0
  return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
}

private func gbAppearance(isDark: Bool?) -> NSAppearance? {
  guard let isDark = isDark else { return nil }
  return NSAppearance(named: isDark ? .darkAqua : .aqua)
}

// MARK: - Native AppKit PlatformViews (Apple Native Controls & Liquid Glass)

private final class PassiveGlassContainerView: NSView {
  override func hitTest(_ point: NSPoint) -> NSView? {
    return nil
  }
}

final class GrassBagMacNativeGlassFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    return FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let container = PassiveGlassContainerView(frame: .zero)
    container.wantsLayer = true
    let channel = FlutterMethodChannel(
      name: "dev.grassbag/native_glass_\(viewId)",
      binaryMessenger: messenger
    )
    var currentView: NSView?

    func applyParams(_ dict: [String: Any]) {
      let elevated = (dict["elevated"] as? Bool) ?? false
      let isDark = dict["isDark"] as? Bool
      let radius = CGFloat((dict["borderRadius"] as? NSNumber)?.doubleValue ?? 22.0)
      let tintArgb = (dict["tintArgb"] as? NSNumber)?.intValue

      container.appearance = gbAppearance(isDark: isDark)

      #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        let glassView: NSGlassEffectView
        if let existing = currentView as? NSGlassEffectView {
          glassView = existing
        } else {
          currentView?.removeFromSuperview()
          let created = NSGlassEffectView(frame: container.bounds)
          created.autoresizingMask = [.width, .height]
          container.addSubview(created)
          currentView = created
          glassView = created
        }
        glassView.style = elevated ? .regular : .clear
        glassView.cornerRadius = radius
        glassView.tintColor = gbColorFromArgb(tintArgb)
        return
      }
      #endif
      let fxView: NSVisualEffectView
      if let existing = currentView as? NSVisualEffectView {
        fxView = existing
      } else {
        currentView?.removeFromSuperview()
        let created = NSVisualEffectView(frame: container.bounds)
        created.autoresizingMask = [.width, .height]
        created.wantsLayer = true
        container.addSubview(created)
        currentView = created
        fxView = created
      }
      fxView.material = elevated ? .headerView : .hudWindow
      fxView.blendingMode = .withinWindow
      fxView.state = .active
      fxView.layer?.cornerRadius = radius
      fxView.layer?.cornerCurve = .continuous
      fxView.layer?.masksToBounds = true
    }

    applyParams((args as? [String: Any]) ?? [:])
    channel.setMethodCallHandler { call, result in
      if call.method == "update", let dict = call.arguments as? [String: Any] {
        applyParams(dict)
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    return container
  }
}

private final class MacSwitchContainerView: NSView {
  let toggle = NSSwitch()
  let channel: FlutterMethodChannel
  private var suppressCallback = false

  init(viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_switch_\(viewId)",
      binaryMessenger: messenger
    )
    super.init(frame: .zero)
    toggle.target = self
    toggle.action = #selector(onToggled(_:))
    toggle.translatesAutoresizingMaskIntoConstraints = false
    addSubview(toggle)
    NSLayoutConstraint.activate([
      toggle.centerXAnchor.constraint(equalTo: centerXAnchor),
      toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    applyParams(args)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let dict = call.arguments as? [String: Any] {
        self?.applyParams(dict)
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func applyParams(_ dict: [String: Any]) {
    suppressCallback = true
    defer { suppressCallback = false }
    if let isDark = dict["isDark"] as? Bool {
      appearance = gbAppearance(isDark: isDark)
    }
    let val = (dict["value"] as? Bool) ?? false
    let targetState: NSControl.StateValue = val ? .on : .off
    if toggle.state != targetState {
      toggle.state = targetState
    }
    toggle.isEnabled = (dict["enabled"] as? Bool) ?? true
  }

  @objc private func onToggled(_ sender: NSSwitch) {
    guard !suppressCallback else { return }
    channel.invokeMethod("changed", arguments: ["value": sender.state == .on])
  }
}

final class GrassBagMacNativeSwitchFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    return MacSwitchContainerView(
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

private final class TrackingNSSlider: NSSlider {
  var onDragEnded: (() -> Void)?
  override func mouseDown(with event: NSEvent) {
    super.mouseDown(with: event)
    // AppKit NSSlider runs a modal mouse-tracking loop inside super.mouseDown and returns on mouseUp!
    onDragEnded?()
  }
}

private final class MacSliderContainerView: NSView {
  let slider = TrackingNSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
  let channel: FlutterMethodChannel
  private var divisions: Int?
  private var suppressCallback = false

  init(viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_slider_\(viewId)",
      binaryMessenger: messenger
    )
    super.init(frame: .zero)
    slider.isContinuous = true
    slider.target = self
    slider.action = #selector(onSliderChanged(_:))
    slider.onDragEnded = { [weak self] in
      guard let self = self, !self.suppressCallback else { return }
      let v = self.snappedValue(self.slider.doubleValue)
      self.slider.doubleValue = v
      self.channel.invokeMethod("changeEnd", arguments: ["value": v])
    }
    slider.translatesAutoresizingMaskIntoConstraints = false
    addSubview(slider)
    NSLayoutConstraint.activate([
      slider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      slider.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    applyParams(args)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let dict = call.arguments as? [String: Any] {
        self?.applyParams(dict)
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private func snappedValue(_ raw: Double) -> Double {
    let minV = slider.minValue
    let maxV = slider.maxValue
    guard maxV > minV else { return minV }
    let clamped = min(max(raw, minV), maxV)
    guard let div = divisions, div > 0 else { return clamped }
    let step = (maxV - minV) / Double(div)
    let idx = ((clamped - minV) / step).rounded()
    return min(max(minV + idx * step, minV), maxV)
  }

  func applyParams(_ dict: [String: Any]) {
    suppressCallback = true
    defer { suppressCallback = false }
    if let isDark = dict["isDark"] as? Bool {
      appearance = gbAppearance(isDark: isDark)
    }
    let minV = (dict["min"] as? NSNumber)?.doubleValue ?? 0.0
    let maxV = (dict["max"] as? NSNumber)?.doubleValue ?? 1.0
    let val = (dict["value"] as? NSNumber)?.doubleValue ?? minV
    divisions = (dict["divisions"] as? NSNumber)?.intValue
    slider.minValue = minV
    slider.maxValue = maxV > minV ? maxV : minV + 1.0
    slider.doubleValue = min(max(val, slider.minValue), slider.maxValue)
    slider.isEnabled = (dict["enabled"] as? Bool) ?? true
    if let activeColor = gbColorFromArgb((dict["activeArgb"] as? NSNumber)?.intValue) {
      slider.trackFillColor = activeColor
    }
  }

  @objc private func onSliderChanged(_ sender: NSSlider) {
    guard !suppressCallback else { return }
    let v = snappedValue(sender.doubleValue)
    if divisions != nil && abs(sender.doubleValue - v) > 0.00001 {
      sender.doubleValue = v
    }
    channel.invokeMethod("changed", arguments: ["value": v])
  }
}

final class GrassBagMacNativeSliderFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    return MacSliderContainerView(
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

private final class MacSegmentedContainerView: NSView {
  let control = NSSegmentedControl()
  let channel: FlutterMethodChannel
  private var currentLabels: [String] = []
  private var suppressCallback = false

  init(viewId: Int64, messenger: FlutterBinaryMessenger, args: [String: Any]) {
    self.channel = FlutterMethodChannel(
      name: "dev.grassbag/native_segmented_\(viewId)",
      binaryMessenger: messenger
    )
    super.init(frame: .zero)
    control.trackingMode = .selectOne
    control.segmentStyle = .rounded
    control.segmentDistribution = .fillEqually
    control.target = self
    control.action = #selector(onSegmentChanged(_:))
    control.translatesAutoresizingMaskIntoConstraints = false
    addSubview(control)
    NSLayoutConstraint.activate([
      control.leadingAnchor.constraint(equalTo: leadingAnchor),
      control.trailingAnchor.constraint(equalTo: trailingAnchor),
      control.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    applyParams(args)
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "update", let dict = call.arguments as? [String: Any] {
        self?.applyParams(dict)
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func applyParams(_ dict: [String: Any]) {
    suppressCallback = true
    defer { suppressCallback = false }
    if let isDark = dict["isDark"] as? Bool {
      appearance = gbAppearance(isDark: isDark)
    }
    let labels = (dict["labels"] as? [String]) ?? []
    if labels != currentLabels {
      currentLabels = labels
      control.segmentCount = labels.count
      for (i, label) in labels.enumerated() {
        control.setLabel(label, forSegment: i)
      }
    }
    if !labels.isEmpty {
      let idx = min(max((dict["selectedIndex"] as? NSNumber)?.intValue ?? 0, 0), labels.count - 1)
      control.selectedSegment = idx
    }
  }

  @objc private func onSegmentChanged(_ sender: NSSegmentedControl) {
    guard !suppressCallback, sender.selectedSegment >= 0 else { return }
    channel.invokeMethod("selected", arguments: ["index": sender.selectedSegment])
  }
}

final class GrassBagMacNativeSegmentedFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    return FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    return MacSegmentedContainerView(
      viewId: viewId,
      messenger: messenger,
      args: (args as? [String: Any]) ?? [:]
    )
  }
}

// MARK: - Menu Action Target

private final class MacMenuActionTarget: NSObject {
  var selectedId: String?
  @objc func handleSelect(_ sender: NSMenuItem) {
    selectedId = sender.representedObject as? String
  }
}

// MARK: - Local PTY Session (macOS)

private final class MacLocalPtySession {
  let tabId: String
  let masterFd: Int32
  let process: Process
  let readSource: DispatchSourceRead

  init(
    tabId: String,
    cwd: String?,
    cols: Int,
    rows: Int,
    onData: @escaping (String) -> Void,
    onExit: @escaping (Int32) -> Void
  ) throws {
    self.tabId = tabId
    var master: Int32 = -1
    var slave: Int32 = -1
    var win = winsize(
      ws_row: UInt16(clamping: max(10, rows)),
      ws_col: UInt16(clamping: max(20, cols)),
      ws_xpixel: 0,
      ws_ypixel: 0
    )
    guard openpty(&master, &slave, nil, nil, &win) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    self.masterFd = master

    let proc = Process()
    let defaultShell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    proc.executableURL = URL(fileURLWithPath: FileManager.default.isExecutableFile(atPath: defaultShell) ? defaultShell : "/bin/zsh")
    proc.arguments = ["-l"]
    if let cwd = cwd, !cwd.isEmpty, FileManager.default.fileExists(atPath: cwd) {
      proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
    } else {
      proc.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
    }
    var env = ProcessInfo.processInfo.environment
    env["TERM"] = "xterm-256color"
    env["COLORTERM"] = "truecolor"
    env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
    proc.environment = env

    let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
    proc.standardInput = slaveHandle
    proc.standardOutput = slaveHandle
    proc.standardError = slaveHandle
    self.process = proc

    let flags = fcntl(master, F_GETFL)
    _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)

    let src = DispatchSource.makeReadSource(fileDescriptor: master, queue: .global(qos: .userInitiated))
    src.setEventHandler {
      var buf = [UInt8](repeating: 0, count: 8192)
      let n = Darwin.read(master, &buf, buf.count)
      if n > 0 {
        let text = String(decoding: buf[0..<n], as: UTF8.self)
        DispatchQueue.main.async { onData(text) }
      }
    }
    src.setCancelHandler {
      Darwin.close(master)
    }
    self.readSource = src

    proc.terminationHandler = { p in
      DispatchQueue.main.async {
        onExit(p.terminationStatus)
      }
    }

    do {
      try proc.run()
      Darwin.close(slave)
      src.resume()
    } catch {
      Darwin.close(slave)
      Darwin.close(master)
      throw error
    }
  }

  func write(_ text: String) {
    guard let data = text.data(using: .utf8) else { return }
    data.withUnsafeBytes { rawBuf in
      guard let base = rawBuf.baseAddress else { return }
      _ = Darwin.write(masterFd, base, rawBuf.count)
    }
  }

  func resize(cols: Int, rows: Int) {
    var win = winsize(
      ws_row: UInt16(clamping: max(2, rows)),
      ws_col: UInt16(clamping: max(10, cols)),
      ws_xpixel: 0,
      ws_ypixel: 0
    )
    _ = ioctl(masterFd, TIOCSWINSZ, &win)
  }

  func signal(_ name: String) {
    guard process.isRunning else { return }
    let sig: Int32 = (name == "SIGINT") ? SIGINT : SIGTERM
    kill(process.processIdentifier, sig)
  }

  func close() {
    readSource.cancel()
    if process.isRunning {
      process.terminate()
    }
  }
}

// MARK: - Main macOS Native Bridge Plugin

final class GrassBagMacBridge: NSObject, FlutterStreamHandler, AVSpeechSynthesizerDelegate, UNUserNotificationCenterDelegate {
  static let shared = GrassBagMacBridge()

  private weak var mainWindow: NSWindow?
  private weak var flutterVC: FlutterViewController?
  private var methodChannel: FlutterMethodChannel?
  private var eventChannel: FlutterEventChannel?
  private var eventSink: FlutterEventSink?

  private var pendingPairingLink: String?
  private var pendingNotificationPayload: [String: String]?

  // PDFKit cache
  private var pdfDocs: [String: PDFDocument] = [:]

  // Speech & WAV recording & TTS
  private var audioRecorder: AVAudioRecorder?
  private var wavRecordURL: URL?
  private var audioEngine: AVAudioEngine?
  private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
  private var speechTask: SFSpeechRecognitionTask?
  private let ttsSynth = AVSpeechSynthesizer()
  private var activeUtteranceId: String?

  // Local PTY sessions
  private var ptySessions: [String: MacLocalPtySession] = [:]

  private override init() {
    super.init()
    ttsSynth.delegate = self
  }

  func attach(to controller: FlutterViewController, window: NSWindow) {
    self.flutterVC = controller
    self.mainWindow = window
    let messenger = controller.engine.binaryMessenger

    let mChannel = FlutterMethodChannel(name: "dev.grassbag/native", binaryMessenger: messenger)
    mChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
    self.methodChannel = mChannel

    let eChannel = FlutterEventChannel(name: "dev.grassbag/native_events", binaryMessenger: messenger)
    eChannel.setStreamHandler(self)
    self.eventChannel = eChannel

    // Register Apple Native Component PlatformView Factories
    let registrar = controller.registrar(forPlugin: "GrassBagMacNativeViews")
    registrar.register(GrassBagMacNativeGlassFactory(messenger: messenger), withId: "dev.grassbag/native_glass")
    registrar.register(GrassBagMacNativeSwitchFactory(messenger: messenger), withId: "dev.grassbag/native_switch")
    registrar.register(GrassBagMacNativeSliderFactory(messenger: messenger), withId: "dev.grassbag/native_slider")
    registrar.register(GrassBagMacNativeSegmentedFactory(messenger: messenger), withId: "dev.grassbag/native_segmented")

    UNUserNotificationCenter.current().delegate = self

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onWindowFullScreenChanged(_:)),
      name: NSWindow.didEnterFullScreenNotification,
      object: window
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onWindowFullScreenChanged(_:)),
      name: NSWindow.didExitFullScreenNotification,
      object: window
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onThermalChanged(_:)),
      name: ProcessInfo.thermalStateDidChangeNotification,
      object: nil
    )
  }

  func handleIncomingURL(_ url: URL) {
    let raw = url.absoluteString
    guard !raw.isEmpty else { return }
    if eventSink != nil {
      emitEvent("pairing.deeplink", data: ["uri": raw])
    } else {
      pendingPairingLink = raw
    }
  }

  // MARK: - FlutterStreamHandler

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    self.eventSink = events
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

  @objc private func onWindowFullScreenChanged(_ note: Notification) {
    guard let win = mainWindow else { return }
    let full = win.styleMask.contains(.fullScreen)
    emitEvent("window.fullscreen", data: ["isFullScreen": full])
  }

  @objc private func onThermalChanged(_ note: Notification) {
    emitEvent("device.power_thermal", data: currentPowerThermalMap())
  }

  // MARK: - MethodChannel Dispatcher

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = (call.arguments as? [String: Any]) ?? [:]

    switch call.method {
    // 1. Window Chrome & Native Apple Menus / Alerts
    case "window.startDrag":
      if let win = mainWindow, let ev = NSApp.currentEvent {
        win.performDrag(with: ev)
        result(true)
      } else {
        result(false)
      }
    case "window.zoom":
      mainWindow?.performZoom(nil)
      result(true)
    case "window.status":
      let full = mainWindow?.styleMask.contains(.fullScreen) ?? false
      result(["isFullScreen": full, "trafficLightsWidth": full ? 0.0 : 76.0])
    case "ui.showContextMenu":
      showNativeContextMenu(args: args, result: result)
    case "ui.showConfirmDialog":
      showNativeConfirmDialog(args: args, result: result)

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
      if followSystem {
        NSApp.appearance = nil
        mainWindow?.appearance = nil
      } else {
        let app = NSAppearance(named: isDark ? .darkAqua : .aqua)
        NSApp.appearance = app
        mainWindow?.appearance = app
      }
      if let bgSolid = (args["bgSolid"] as? NSNumber)?.intValue, let color = gbColorFromArgb(bgSolid) {
        mainWindow?.backgroundColor = color
      }
      result(true)
    case "app.syncActiveHost":
      result(true)

    // 3. Vault (Keychain + Protected AppSupport Fallback for Ad-Hoc Signed Dev Builds)
    case "vault.put":
      guard let key = args["key"] as? String, let val = args["value"] as? String else {
        result(false)
        return
      }
      result(vaultPut(key: key, value: val))
    case "vault.get":
      guard let key = args["key"] as? String else {
        result(nil)
        return
      }
      result(vaultGet(key: key))
    case "vault.getBatch":
      let keys = (args["keys"] as? [String]) ?? []
      var out: [String: String] = [:]
      for k in keys {
        if let v = vaultGet(key: k) { out[k] = v }
      }
      result(out)
    case "vault.delete":
      if let key = args["key"] as? String {
        _ = vaultDelete(key: key)
      }
      result(true)

    // 4. Off-NSUserDefaults JSON File Store
    case "storage.readJson":
      guard let name = args["name"] as? String else { result(nil); return }
      result(readJsonStore(name: name))
    case "storage.writeJson":
      guard let name = args["name"] as? String, let data = args["data"] as? String else {
        result(false)
        return
      }
      result(writeJsonStore(name: name, data: data))
    case "storage.deleteJson":
      if let name = args["name"] as? String {
        deleteJsonStore(name: name)
      }
      result(true)

    // 5. Pickers, Save, Share, External URL, Clipboard, QR Vision & PDFKit
    case "picker.pickFile":
      pickFileMac(mime: (args["mime"] as? String) ?? "*/*", result: result)
    case "picker.takePhoto":
      result(["error": "macOS 请直接选择图片文件或粘贴截图（⌘V）"])
    case "device.openUrl":
      guard let raw = args["url"] as? String, let url = URL(string: raw) else {
        result(false)
        return
      }
      result(NSWorkspace.shared.open(url))
    case "device.shareText":
      let text = (args["text"] as? String) ?? ""
      shareItemsMac([text], args: args, result: result)
    case "device.shareFile":
      saveOrShareFileMac(args: args, forceSavePanel: false, result: result)
    case "device.saveFile":
      saveOrShareFileMac(args: args, forceSavePanel: true, result: result)
    case "device.saveImage":
      saveImageMac(args: args, result: result)
    case "clipboard.readItem":
      result(readClipboardBinaryMac())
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
      result(openPdf(typed.data))
    case "pdf.renderPage":
      result(renderPdfPage(args: args))
    case "pdf.close":
      if let docId = args["docId"] as? String {
        pdfDocs.removeValue(forKey: docId)
      }
      result(true)

    // 6. LAN Discovery, Local Mac DSH Auto-Discovery & Local IPs
    case "device.localIps":
      result(getLocalIPv4Addresses())
    case "lan.scan":
      let port = (args["port"] as? NSNumber)?.intValue ?? 3080
      scanLanHosts(port: port, result: result)
    case "mac.discoverLocalDsh":
      discoverLocalMacDsh(result: result)

    // 7. Local Mac PTY Shell
    case "term.start":
      startLocalPty(args: args, result: result)
    case "term.write":
      guard let tabId = args["tabId"] as? String, let data = args["data"] as? String,
            let sess = ptySessions[tabId] else {
        result(false)
        return
      }
      sess.write(data)
      result(true)
    case "term.resize":
      guard let tabId = args["tabId"] as? String,
            let cols = (args["cols"] as? NSNumber)?.intValue,
            let rows = (args["rows"] as? NSNumber)?.intValue,
            let sess = ptySessions[tabId] else {
        result(false)
        return
      }
      sess.resize(cols: cols, rows: rows)
      result(true)
    case "term.signal":
      guard let tabId = args["tabId"] as? String,
            let sig = args["signal"] as? String,
            let sess = ptySessions[tabId] else {
        result(false)
        return
      }
      sess.signal(sig)
      result(true)
    case "term.close":
      if let tabId = args["tabId"] as? String {
        ptySessions.removeValue(forKey: tabId)?.close()
      }
      result(true)

    // 8. WKWebView Cookie Store
    case "webview.getCookies":
      guard let urlStr = args["url"] as? String, let url = URL(string: urlStr) else {
        result(nil)
        return
      }
      getWebViewCookies(for: url, result: result)
    case "webview.setCookies":
      guard let urlStr = args["url"] as? String,
            let url = URL(string: urlStr),
            let header = args["cookieHeader"] as? String else {
        result(false)
        return
      }
      setWebViewCookies(for: url, cookieHeader: header, result: result)
    case "webview.clearCookies":
      clearWebViewCookies(result: result)

    // 9. Speech Recognition, WAV Recording & TTS
    case "speech.isAvailable":
      let rec = SFSpeechRecognizer()
      result(rec?.isAvailable ?? false)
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
      ttsSynth.stopSpeaking(at: .immediate)
      result(true)

    // 10. Notifications, Deep Links, Power/Thermal & Permissions
    case "service.notify":
      postLocalNotification(args: args, result: result)
    case "service.cancelNotify":
      if let tag = args["tag"] as? String {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [tag])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [tag])
      }
      result(true)
    case "service.takePendingNotification":
      let payload = pendingNotificationPayload
      pendingNotificationPayload = nil
      result(payload)
    case "service.takePendingNotificationActions":
      result([])
    case "pairing.takePendingLink":
      let link = pendingPairingLink
      pendingPairingLink = nil
      result(link)
    case "share.takePending":
      result([])
    case "device.powerThermalStatus":
      result(currentPowerThermalMap())
    case "permissions.status":
      getPermissionsStatus(result: result)
    case "permissions.requestRuntime":
      requestRuntimePermission(target: (args["target"] as? String) ?? "", result: result)
    case "permissions.openSettings":
      openSystemPrivacySettings(target: (args["target"] as? String) ?? "")
      result(true)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Native AppKit NSMenu & NSAlert

  private func showNativeContextMenu(args: [String: Any], result: @escaping FlutterResult) {
    guard let view = flutterVC?.view else {
      result(nil)
      return
    }
    let menu = NSMenu(title: (args["headerTitle"] as? String) ?? "")
    menu.autoenablesItems = false
    let target = MacMenuActionTarget()

    if let title = args["headerTitle"] as? String, !title.isEmpty {
      let headerText: String
      if let sub = args["headerSubtitle"] as? String, !sub.isEmpty {
        headerText = "\(title) · \(sub)"
      } else {
        headerText = title
      }
      if #available(macOS 14.0, *) {
        menu.addItem(NSMenuItem.sectionHeader(title: headerText))
      } else {
        let headerItem = NSMenuItem(title: headerText, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
      }
    }

    if let quickActions = args["quickActions"] as? [[String: Any]], !quickActions.isEmpty {
      for qa in quickActions {
        guard let id = qa["id"] as? String, let label = qa["label"] as? String else { continue }
        let item = NSMenuItem(title: label, action: #selector(MacMenuActionTarget.handleSelect(_:)), keyEquivalent: "")
        item.target = target
        item.representedObject = id
        if let sym = qa["sfSymbol"] as? String, !sym.isEmpty,
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: label) {
          item.image = img
        }
        if (qa["isDestructive"] as? Bool) == true {
          item.attributedTitle = NSAttributedString(
            string: label,
            attributes: [.foregroundColor: NSColor.systemRed]
          )
        }
        menu.addItem(item)
      }
      menu.addItem(.separator())
    }

    if let items = args["items"] as? [[String: Any]] {
      for entry in items {
        guard let id = entry["id"] as? String, let label = entry["label"] as? String else { continue }
        if (entry["showDividerBefore"] as? Bool) == true && !menu.items.isEmpty && !menu.items.last!.isSeparatorItem {
          menu.addItem(.separator())
        }
        let sub = (entry["subtitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fullTitle = sub.isEmpty ? label : "\(label)  (\(sub))"
        let enabled = (entry["enabled"] as? Bool) ?? true
        let item = NSMenuItem(
          title: fullTitle,
          action: enabled ? #selector(MacMenuActionTarget.handleSelect(_:)) : nil,
          keyEquivalent: ""
        )
        item.target = enabled ? target : nil
        item.isEnabled = enabled
        item.representedObject = id
        if (entry["isSelected"] as? Bool) == true {
          item.state = .on
        }
        if let sym = entry["sfSymbol"] as? String, !sym.isEmpty,
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: label) {
          item.image = img
        }
        if (entry["isDestructive"] as? Bool) == true && enabled {
          item.attributedTitle = NSAttributedString(
            string: fullTitle,
            attributes: [.foregroundColor: NSColor.systemRed]
          )
        }
        menu.addItem(item)
      }
    }

    let anchorX = CGFloat((args["anchorX"] as? NSNumber)?.doubleValue ?? (args["targetX"] as? NSNumber)?.doubleValue ?? 24.0)
    let flutterY: CGFloat
    if let ty = (args["targetY"] as? NSNumber)?.doubleValue,
       let th = (args["targetH"] as? NSNumber)?.doubleValue {
      let preferAbove = (args["preferAbove"] as? Bool) ?? false
      flutterY = CGFloat(preferAbove ? ty : (ty + th + 4.0))
    } else {
      flutterY = CGFloat((args["anchorY"] as? NSNumber)?.doubleValue ?? 24.0)
    }

    let nsY = view.isFlipped ? flutterY : (view.bounds.height - flutterY)
    let pt = NSPoint(x: max(4, min(anchorX, view.bounds.width - 16)), y: max(4, min(nsY, view.bounds.height - 4)))

    DispatchQueue.main.async {
      _ = menu.popUp(positioning: nil, at: pt, in: view)
      result(target.selectedId)
    }
  }

  private func showNativeConfirmDialog(args: [String: Any], result: @escaping FlutterResult) {
    let title = (args["title"] as? String) ?? ""
    let message = (args["message"] as? String) ?? ""
    let cancelLabel = (args["cancelLabel"] as? String) ?? "取消"
    let confirmLabel = (args["confirmLabel"] as? String) ?? "确定"
    let isDestructive = (args["isDestructive"] as? Bool) ?? false

    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.alertStyle = isDestructive ? .warning : .informational
    if let sym = args["sfSymbol"] as? String, !sym.isEmpty,
       let img = NSImage(systemSymbolName: sym, accessibilityDescription: title) {
      let cfg = NSImage.SymbolConfiguration(pointSize: 32, weight: .medium)
      alert.icon = img.withSymbolConfiguration(cfg) ?? img
    }
    let confirmBtn = alert.addButton(withTitle: confirmLabel)
    if #available(macOS 11.0, *) {
      confirmBtn.hasDestructiveAction = isDestructive
    }
    if isDestructive {
      confirmBtn.keyEquivalent = ""
    }
    let cancelBtn = alert.addButton(withTitle: cancelLabel)
    cancelBtn.keyEquivalent = "\u{1b}" // Escape

    if let win = mainWindow {
      alert.beginSheetModal(for: win) { resp in
        result(resp == .alertFirstButtonReturn)
      }
    } else {
      let resp = alert.runModal()
      result(resp == .alertFirstButtonReturn)
    }
  }

  // MARK: - Keychain + Protected AES-GCM Vault

  private let vaultService = "dev.grassbag.grassbag.vault"

  private func appSupportDir() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let dir = base.appendingPathComponent("dev.grassbag.grassbag", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func fallbackVaultFile() -> URL {
    return appSupportDir().appendingPathComponent(".vault_store.enc")
  }

  private func fallbackVaultKey() -> SymmetricKey {
    let keyURL = appSupportDir().appendingPathComponent(".vault_key.bin")
    if let data = try? Data(contentsOf: keyURL), data.count == 32 {
      return SymmetricKey(data: data)
    }
    let key = SymmetricKey(size: .bits256)
    let raw = key.withUnsafeBytes { Data($0) }
    try? raw.write(to: keyURL, options: [.atomic])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
    return key
  }

  private func readFallbackVaultMap() -> [String: String] {
    guard let sealedData = try? Data(contentsOf: fallbackVaultFile()),
          let box = try? AES.GCM.SealedBox(combined: sealedData),
          let clear = try? AES.GCM.open(box, using: fallbackVaultKey()),
          let dict = try? JSONSerialization.jsonObject(with: clear) as? [String: String] else {
      return [:]
    }
    return dict
  }

  private func writeFallbackVaultMap(_ map: [String: String]) -> Bool {
    guard let clear = try? JSONSerialization.data(withJSONObject: map),
          let box = try? AES.GCM.seal(clear, using: fallbackVaultKey()),
          let combined = box.combined else {
      return false
    }
    do {
      try combined.write(to: fallbackVaultFile(), options: [.atomic])
      try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackVaultFile().path)
      return true
    } catch {
      return false
    }
  }

  private func vaultPut(key: String, value: String) -> Bool {
    guard let data = value.data(using: .utf8) else { return false }
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: vaultService,
      kSecAttrAccount as String: key,
      kSecUseDataProtectionKeychain as String: true,
    ]
    SecItemDelete(query as CFDictionary)
    query[kSecValueData as String] = data
    query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(query as CFDictionary, nil)
    if status == errSecSuccess {
      return true
    }
    // Ad-hoc unsigned macOS builds lack keychain-access-groups entitlement for DataProtectionKeychain;
    // use AES-256-GCM 0600 file in Application Support rather than triggering legacy keychain password modals.
    var map = readFallbackVaultMap()
    map[key] = value
    return writeFallbackVaultMap(map)
  }

  private func vaultGet(key: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: vaultService,
      kSecAttrAccount as String: key,
      kSecUseDataProtectionKeychain as String: true,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecSuccess, let data = item as? Data, let str = String(data: data, encoding: .utf8) {
      return str
    }
    return readFallbackVaultMap()[key]
  }

  private func vaultDelete(key: String) -> Bool {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: vaultService,
      kSecAttrAccount as String: key,
      kSecUseDataProtectionKeychain as String: true,
    ]
    SecItemDelete(query as CFDictionary)
    var map = readFallbackVaultMap()
    if map.removeValue(forKey: key) != nil {
      _ = writeFallbackVaultMap(map)
    }
    return true
  }

  // MARK: - JSON Store

  private func jsonStoreURL(name: String) -> URL {
    let safe = name.replacingOccurrences(of: "[^A-Za-z0-9_.-]", with: "_", options: .regularExpression)
    let dir = appSupportDir().appendingPathComponent("json_store", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("\(safe).json")
  }

  private func readJsonStore(name: String) -> String? {
    let url = jsonStoreURL(name: name)
    return try? String(contentsOf: url, encoding: .utf8)
  }

  private func writeJsonStore(name: String, data: String) -> Bool {
    let url = jsonStoreURL(name: name)
    do {
      try data.write(to: url, atomically: true, encoding: .utf8)
      return true
    } catch {
      return false
    }
  }

  private func deleteJsonStore(name: String) {
    try? FileManager.default.removeItem(at: jsonStoreURL(name: name))
  }

  // MARK: - File Picker, Save, Share, Clipboard, QR & PDFKit

  private func mimeForURL(_ url: URL) -> String {
    if let ut = UTType(filenameExtension: url.pathExtension), let mime = ut.preferredMIMEType {
      return mime
    }
    return "application/octet-stream"
  }

  private func pickFileMac(mime: String, result: @escaping FlutterResult) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    if mime.hasPrefix("image/") {
      panel.allowedContentTypes = [.image]
    }
    let handler: (NSApplication.ModalResponse) -> Void = { resp in
      guard resp == .OK, let url = panel.url else {
        result(nil)
        return
      }
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      do {
        let data = try Data(contentsOf: url)
        result([
          "name": url.lastPathComponent,
          "mimeType": self.mimeForURL(url),
          "size": data.count,
          "bytes": FlutterStandardTypedData(bytes: data),
        ])
      } catch {
        result(["error": "读取文件失败：\(error.localizedDescription)"])
      }
    }
    if let win = mainWindow {
      panel.beginSheetModal(for: win, completionHandler: handler)
    } else {
      handler(panel.runModal())
    }
  }

  private func shareItemsMac(_ items: [Any], args: [String: Any], result: @escaping FlutterResult) {
    guard let view = flutterVC?.view else {
      result(false)
      return
    }
    let picker = NSSharingServicePicker(items: items)
    let x = CGFloat((args["originX"] as? NSNumber)?.doubleValue ?? Double(view.bounds.midX))
    let y = CGFloat((args["originY"] as? NSNumber)?.doubleValue ?? Double(view.bounds.midY))
    let w = max(1.0, CGFloat((args["originW"] as? NSNumber)?.doubleValue ?? 24.0))
    let h = max(1.0, CGFloat((args["originH"] as? NSNumber)?.doubleValue ?? 24.0))
    let nsY = view.isFlipped ? y : (view.bounds.height - y - h)
    picker.show(relativeTo: NSRect(x: x, y: nsY, width: w, height: h), of: view, preferredEdge: .minY)
    result(true)
  }

  private func saveOrShareFileMac(args: [String: Any], forceSavePanel: Bool, result: @escaping FlutterResult) {
    let filename = ((args["filename"] as? String)?.isEmpty == false)
      ? (args["filename"] as? String)!
      : "export.bin"
    let payloadData: Data
    if let typed = args["bytes"] as? FlutterStandardTypedData {
      payloadData = typed.data
    } else if let text = args["text"] as? String, let d = text.data(using: .utf8) {
      payloadData = d
    } else {
      result(false)
      return
    }

    let panel = NSSavePanel()
    panel.nameFieldStringValue = (filename as NSString).lastPathComponent
    panel.canCreateDirectories = true
    let handler: (NSApplication.ModalResponse) -> Void = { resp in
      guard resp == .OK, let url = panel.url else {
        result(false)
        return
      }
      do {
        try payloadData.write(to: url, options: [.atomic])
        result(true)
      } catch {
        result(false)
      }
    }
    if let win = mainWindow {
      panel.beginSheetModal(for: win, completionHandler: handler)
    } else {
      handler(panel.runModal())
    }
  }

  private func saveImageMac(args: [String: Any], result: @escaping FlutterResult) {
    guard let typed = args["bytes"] as? FlutterStandardTypedData else {
      result(["ok": false, "error": "missing_bytes"])
      return
    }
    let filename = (args["filename"] as? String) ?? "grassbag-image.png"
    let panel = NSSavePanel()
    panel.nameFieldStringValue = (filename as NSString).lastPathComponent
    panel.canCreateDirectories = true
    panel.allowedContentTypes = [.png, .jpeg, .webP, .gif]
    let handler: (NSApplication.ModalResponse) -> Void = { resp in
      guard resp == .OK, let url = panel.url else {
        result(["ok": false, "error": "cancelled"])
        return
      }
      do {
        try typed.data.write(to: url, options: [.atomic])
        result(["ok": true, "location": url.path])
      } catch {
        result(["ok": false, "error": error.localizedDescription])
      }
    }
    if let win = mainWindow {
      panel.beginSheetModal(for: win, completionHandler: handler)
    } else {
      handler(panel.runModal())
    }
  }

  private func readClipboardBinaryMac() -> [String: Any]? {
    let pb = NSPasteboard.general
    if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
       let first = urls.first,
       let data = try? Data(contentsOf: first),
       data.count <= 32 * 1024 * 1024 {
      return [
        "name": first.lastPathComponent,
        "mimeType": mimeForURL(first),
        "size": data.count,
        "bytes": FlutterStandardTypedData(bytes: data),
      ]
    }
    if let png = pb.data(forType: .png) {
      return [
        "name": "clipboard-\(Int(Date().timeIntervalSince1970)).png",
        "mimeType": "image/png",
        "size": png.count,
        "bytes": FlutterStandardTypedData(bytes: png),
      ]
    }
    if let tiff = pb.data(forType: .tiff),
       let rep = NSBitmapImageRep(data: tiff),
       let png = rep.representation(using: .png, properties: [:]) {
      return [
        "name": "clipboard-\(Int(Date().timeIntervalSince1970)).png",
        "mimeType": "image/png",
        "size": png.count,
        "bytes": FlutterStandardTypedData(bytes: png),
      ]
    }
    return nil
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

  private func clearTempFiles() {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("grassbag_ephemeral")
    try? FileManager.default.removeItem(at: tmp)
  }

  private func openPdf(_ data: Data) -> [String: Any] {
    guard let doc = PDFDocument(data: data), doc.pageCount > 0 else {
      return ["ok": false, "error": "无法解析 PDF 文档"]
    }
    let docId = UUID().uuidString
    pdfDocs[docId] = doc
    var pages: [[String: Int]] = []
    for i in 0..<doc.pageCount {
      let bounds = doc.page(at: i)?.bounds(for: .mediaBox) ?? CGRect(x: 0, y: 0, width: 612, height: 792)
      pages.append([
        "width": max(1, Int(bounds.width.rounded())),
        "height": max(1, Int(bounds.height.rounded())),
      ])
    }
    return [
      "ok": true,
      "docId": docId,
      "pageCount": doc.pageCount,
      "pages": pages,
    ]
  }

  private func renderPdfPage(args: [String: Any]) -> FlutterStandardTypedData? {
    guard let docId = args["docId"] as? String,
          let pageIdx = (args["pageIndex"] as? NSNumber)?.intValue,
          let doc = pdfDocs[docId],
          let page = doc.page(at: pageIdx) else {
      return nil
    }
    let targetW = max(120, min(4096, (args["widthPx"] as? NSNumber)?.intValue ?? 1200))
    let box = page.bounds(for: .mediaBox)
    let aspect = box.width > 1 ? (box.height / box.width) : 1.414
    let targetH = max(120, Int((CGFloat(targetW) * aspect).rounded()))
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: targetW,
      pixelsHigh: targetH,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    ), let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
      return nil
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext
    cg.setFillColor(NSColor.white.cgColor)
    cg.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
    let scale = CGFloat(targetW) / max(1.0, box.width)
    cg.scaleBy(x: scale, y: scale)
    cg.translateBy(x: -box.minX, y: -box.minY)
    page.draw(with: .mediaBox, to: cg)
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
    return FlutterStandardTypedData(bytes: png)
  }

  // MARK: - LAN Scan & Local Mac DSH Discovery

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

  private func probeEndpointSync(host: String, port: Int, session: URLSession) -> [String: Any]? {
    let sem = DispatchSemaphore(value: 0)
    var found: [String: Any]?
    let start = DispatchTime.now()

    guard let gbridgeURL = URL(string: "http://\(host):\(port)/gbridge/v1/ping") else { return nil }
    var req = URLRequest(url: gbridgeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.55)
    req.httpMethod = "GET"
    session.dataTask(with: req) { data, resp, _ in
      defer { sem.signal() }
      guard let http = resp as? HTTPURLResponse else { return }
      let ms = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
      if http.statusCode == 200 || http.statusCode == 401 || http.statusCode == 403 {
        var dshVer: String?
        if let data = data,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
          dshVer = json["dshVersion"] as? String
        }
        found = [
          "name": host == "127.0.0.1" ? "本机 Mac (DSH)" : "DSH (\(host):\(port))",
          "address": "http://\(host):\(port)",
          "latencyMs": max(1, ms),
          "isDsh": true,
          "hasGbridge": true,
          "requiresAuth": http.statusCode == 401 || http.statusCode == 403,
          "surface": port == 3081 ? "lan-bridge" : "gbridge",
          "dshVersion": dshVer ?? "",
        ]
      }
    }.resume()
    _ = sem.wait(timeout: .now() + 0.65)
    if found != nil { return found }

    guard let healthURL = URL(string: "http://\(host):\(port)/api/health") else { return nil }
    var hReq = URLRequest(url: healthURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.50)
    hReq.httpMethod = "GET"
    let sem2 = DispatchSemaphore(value: 0)
    let start2 = DispatchTime.now()
    session.dataTask(with: hReq) { _, resp, _ in
      defer { sem2.signal() }
      guard let http = resp as? HTTPURLResponse else { return }
      if http.statusCode == 200 || http.statusCode == 401 || http.statusCode == 403 {
        let ms = Int((DispatchTime.now().uptimeNanoseconds - start2.uptimeNanoseconds) / 1_000_000)
        found = [
          "name": host == "127.0.0.1" ? "本机 Mac (dsh web)" : "dsh web (\(host):\(port))",
          "address": "http://\(host):\(port)",
          "latencyMs": max(1, ms),
          "isDsh": true,
          "hasGbridge": false,
          "requiresAuth": http.statusCode == 401 || http.statusCode == 403,
          "surface": "vanilla",
        ]
      }
    }.resume()
    _ = sem2.wait(timeout: .now() + 0.60)
    return found
  }

  private func scanLanHosts(port: Int, result: @escaping FlutterResult) {
    DispatchQueue.global(qos: .userInitiated).async {
      let cfg = URLSessionConfiguration.ephemeral
      cfg.timeoutIntervalForRequest = 0.55
      cfg.timeoutIntervalForResource = 0.65
      cfg.httpMaximumConnectionsPerHost = 4
      let session = URLSession(configuration: cfg)
      defer { session.finishTasksAndInvalidate() }

      let ports = Array(Set([port, 3081, 3080])).sorted()
      var targets: [(String, Int)] = ports.map { ("127.0.0.1", $0) }
      let localIps = self.getLocalIPv4Addresses()
      for ip in localIps.prefix(2) {
        let parts = ip.split(separator: ".")
        guard parts.count == 4, parts[0] == "192" || parts[0] == "10" || parts[0] == "172" else { continue }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
        for hostOctet in 1...254 {
          let candidate = "\(prefix).\(hostOctet)"
          if localIps.contains(candidate) { continue }
          for p in ports {
            targets.append((candidate, p))
          }
        }
      }

      let lock = NSLock()
      var discovered: [[String: Any]] = []
      let queue = OperationQueue()
      queue.maxConcurrentOperationCount = 48
      for (h, p) in targets {
        queue.addOperation {
          if let hit = self.probeEndpointSync(host: h, port: p, session: session) {
            lock.lock()
            discovered.append(hit)
            lock.unlock()
          }
        }
      }
      queue.waitUntilAllOperationsAreFinished()
      discovered.sort { (($0["latencyMs"] as? Int) ?? 999) < (($1["latencyMs"] as? Int) ?? 999) }
      DispatchQueue.main.async { result(discovered) }
    }
  }

  private func discoverLocalMacDsh(result: @escaping FlutterResult) {
    DispatchQueue.global(qos: .userInitiated).async {
      let cfg = URLSessionConfiguration.ephemeral
      cfg.timeoutIntervalForRequest = 0.50
      let session = URLSession(configuration: cfg)
      defer { session.finishTasksAndInvalidate() }

      for port in [3081, 3080, 3082, 3083] {
        if let hit = self.probeEndpointSync(host: "127.0.0.1", port: port, session: session) {
          DispatchQueue.main.async {
            result([
              "found": true,
              "address": hit["address"] ?? "http://127.0.0.1:\(port)",
              "hasGbridge": hit["hasGbridge"] ?? false,
              "requiresAuth": hit["requiresAuth"] ?? true,
              "surface": hit["surface"] ?? "gbridge",
              "dshVersion": hit["dshVersion"] ?? "",
            ])
          }
          return
        }
      }
      DispatchQueue.main.async {
        result(["found": false])
      }
    }
  }

  // MARK: - Local Mac PTY

  private func startLocalPty(args: [String: Any], result: @escaping FlutterResult) {
    let tabId = (args["tabId"] as? String) ?? UUID().uuidString
    let rawCwd = args["cwd"] as? String
    let cols = (args["cols"] as? NSNumber)?.intValue ?? 80
    let rows = (args["rows"] as? NSNumber)?.intValue ?? 24
    ptySessions.removeValue(forKey: tabId)?.close()
    do {
      let sess = try MacLocalPtySession(
        tabId: tabId,
        cwd: rawCwd,
        cols: cols,
        rows: rows,
        onData: { [weak self] chunk in
          self?.emitEvent("local_term_data", data: ["tabId": tabId, "data": chunk])
        },
        onExit: { [weak self] code in
          self?.ptySessions.removeValue(forKey: tabId)
          self?.emitEvent("local_term_exit", data: ["tabId": tabId, "exitCode": Int(code)])
        }
      )
      ptySessions[tabId] = sess
      emitEvent("local_term_mode", data: ["tabId": tabId, "isPty": true, "mode": "pty"])
      result([
        "ok": true,
        "tabId": tabId,
        "isPty": true,
        "supportsResize": true,
        "mode": "pty",
        "cwd": sess.process.currentDirectoryURL?.path ?? FileManager.default.homeDirectoryForCurrentUser.path,
      ])
    } catch {
      result([
        "ok": false,
        "error": "本机沙盒终端不可用，请先连接本地或远程 DSH 服务（\(error.localizedDescription)）",
      ])
    }
  }

  // MARK: - WKWebView Cookies

  private func getWebViewCookies(for url: URL, result: @escaping FlutterResult) {
    let host = url.host?.lowercased() ?? ""
    WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
      let matched = cookies.filter { c in
        let dom = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == dom || host.hasSuffix(".\(dom)")
      }
      if matched.isEmpty {
        result(nil)
      } else {
        let header = matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        result(header)
      }
    }
  }

  private func setWebViewCookies(for url: URL, cookieHeader: String, result: @escaping FlutterResult) {
    guard let host = url.host else { result(false); return }
    let store = WKWebsiteDataStore.default().httpCookieStore
    let pairs = cookieHeader.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
    let group = DispatchGroup()
    var count = 0
    for pair in pairs {
      guard let eq = pair.firstIndex(of: "=") else { continue }
      let name = String(pair[..<eq]).trimmingCharacters(in: .whitespaces)
      let val = String(pair[pair.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
      var props: [HTTPCookiePropertyKey: Any] = [
        .domain: host,
        .path: "/",
        .name: name,
        .value: val,
      ]
      if url.scheme == "https" { props[.secure] = "TRUE" }
      if let cookie = HTTPCookie(properties: props) {
        count += 1
        group.enter()
        store.setCookie(cookie) { group.leave() }
      }
    }
    group.notify(queue: .main) { result(count > 0) }
  }

  private func clearWebViewCookies(result: @escaping FlutterResult) {
    let types: Set<String> = [WKWebsiteDataTypeCookies]
    WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
      result(true)
    }
  }

  // MARK: - Speech, WAV Recording & TTS

  private func startSpeechListening(localeId: String?, result: @escaping FlutterResult) {
    stopSpeechListening(cancel: true)
    SFSpeechRecognizer.requestAuthorization { auth in
      guard auth == .authorized else {
        DispatchQueue.main.async {
          result(["ok": false, "error": "未授予系统语音识别权限"])
        }
        return
      }
      AVCaptureDevice.requestAccess(for: .audio) { micGranted in
        guard micGranted else {
          DispatchQueue.main.async {
            result(["ok": false, "error": "未授予麦克风权限"])
          }
          return
        }
        DispatchQueue.main.async {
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

    let engine = AVAudioEngine()
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.shouldReportPartialResults = true
    let inputNode = engine.inputNode
    let format = inputNode.outputFormat(forBus: 0)
    inputNode.removeTap(onBus: 0)
    inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
      req.append(buffer)
      if let ch = buffer.floatChannelData?[0] {
        let len = Int(buffer.frameLength)
        if len > 0 {
          var sum: Float = 0
          for i in 0..<len { sum += ch[i] * ch[i] }
          let rms = sqrt(sum / Float(len))
          let db = 20.0 * log10(max(rms, 0.00001))
          self?.emitEvent("speech.rms", data: ["rms": Double(rms), "rmsDb": Double(db)])
        }
      }
    }

    do {
      engine.prepare()
      try engine.start()
      self.audioEngine = engine
      self.speechRequest = req
      emitEvent("speech.state", data: ["state": "listening"])
      self.speechTask = recognizer.recognitionTask(with: req) { [weak self] res, err in
        if let res = res {
          let text = res.bestTranscription.formattedString
          if res.isFinal {
            self?.emitEvent("speech.final", data: ["text": text])
          } else {
            self?.emitEvent("speech.partial", data: ["text": text])
          }
        }
        if let err = err {
          self?.emitEvent("speech.error", data: ["code": "speech_error", "message": err.localizedDescription])
          self?.stopSpeechListening(cancel: false)
        }
      }
      result(["ok": true, "started": true])
    } catch {
      result(["ok": false, "error": error.localizedDescription])
    }
  }

  private func stopSpeechListening(cancel: Bool) {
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
  }

  private func startWavRecording(result: @escaping FlutterResult) {
    if audioRecorder?.isRecording == true {
      result(["ok": true, "alreadyRecording": true])
      return
    }
    AVCaptureDevice.requestAccess(for: .audio) { granted in
      DispatchQueue.main.async {
        guard granted else {
          result(["ok": false, "error": "未授予麦克风权限"])
          return
        }
        let tmpURL = FileManager.default.temporaryDirectory
          .appendingPathComponent("grassbag_voice_\(UUID().uuidString).wav")
        let settings: [String: Any] = [
          AVFormatIDKey: Int(kAudioFormatLinearPCM),
          AVSampleRateKey: 16000.0,
          AVNumberOfChannelsKey: 1,
          AVLinearPCMBitDepthKey: 16,
          AVLinearPCMIsBigEndianKey: false,
          AVLinearPCMIsFloatKey: false,
        ]
        do {
          let rec = try AVAudioRecorder(url: tmpURL, settings: settings)
          rec.isMeteringEnabled = true
          guard rec.record() else {
            result(["ok": false, "error": "无法启动麦克风录音"])
            return
          }
          self.wavRecordURL = tmpURL
          self.audioRecorder = rec
          self.emitEvent("speech.state", data: ["state": "listening"])
          result(["ok": true])
        } catch {
          result(["ok": false, "error": error.localizedDescription])
        }
      }
    }
  }

  private func stopWavRecording(result: @escaping FlutterResult) {
    guard let rec = audioRecorder, let url = wavRecordURL else {
      result(nil)
      return
    }
    rec.stop()
    audioRecorder = nil
    wavRecordURL = nil
    defer { try? FileManager.default.removeItem(at: url) }
    if let data = try? Data(contentsOf: url), !data.isEmpty {
      result(FlutterStandardTypedData(bytes: data))
    } else {
      result(nil)
    }
  }

  private func speakTts(text: String, utteranceId: String) {
    guard !text.isEmpty else { return }
    ttsSynth.stopSpeaking(at: .immediate)
    activeUtteranceId = utteranceId
    let utt = AVSpeechUtterance(string: text)
    utt.rate = AVSpeechUtteranceDefaultSpeechRate
    ttsSynth.speak(utt)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    emitEvent("tts.state", data: ["state": "speaking", "utteranceId": activeUtteranceId ?? ""])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    emitEvent("tts.state", data: ["state": "done", "utteranceId": activeUtteranceId ?? ""])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    emitEvent("tts.state", data: ["state": "stopped", "utteranceId": activeUtteranceId ?? ""])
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

  private func currentPowerThermalMap() -> [String: Any] {
    let state = ProcessInfo.processInfo.thermalState
    let level: Int
    switch state {
    case .nominal: level = 0
    case .fair: level = 1
    case .serious: level = 2
    case .critical: level = 3
    @unknown default: level = 0
    }
    var lowPower = false
    if #available(macOS 12.0, *) {
      lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    }
    return [
      "powerSaveMode": lowPower,
      "thermalStatus": level,
      "shouldThrottleGlass": lowPower || level >= 2,
    ]
  }

  private func getPermissionsStatus(result: @escaping FlutterResult) {
    let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    let cam = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    let speech = SFSpeechRecognizer.authorizationStatus() == .authorized
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let notif = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
      DispatchQueue.main.async {
        result([
          "accessibility": false,
          "overlay": false,
          "notifications": notif,
          "microphone": mic,
          "camera": cam,
          "speech": speech,
          "storage": true,
          "manageExternalStorage": true,
          "ignoringBatteryOptimizations": true,
          "notificationListener": false,
          "manufacturer": "Apple",
          "brand": "Apple",
          "oemFamily": "macos",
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
      AVCaptureDevice.requestAccess(for: .audio) { granted in
        DispatchQueue.main.async {
          result(["granted": granted, "permanentlyDenied": !granted && AVCaptureDevice.authorizationStatus(for: .audio) == .denied])
        }
      }
    case "camera":
      AVCaptureDevice.requestAccess(for: .video) { granted in
        DispatchQueue.main.async {
          result(["granted": granted, "permanentlyDenied": !granted && AVCaptureDevice.authorizationStatus(for: .video) == .denied])
        }
      }
    case "speech":
      SFSpeechRecognizer.requestAuthorization { status in
        DispatchQueue.main.async {
          result(["granted": status == .authorized, "permanentlyDenied": status == .denied || status == .restricted])
        }
      }
    case "notifications":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
        DispatchQueue.main.async {
          result(["granted": granted, "permanentlyDenied": !granted])
        }
      }
    default:
      result(["granted": true, "permanentlyDenied": false])
    }
  }

  private func openSystemPrivacySettings(target: String) {
    let pane: String
    switch target {
    case "microphone": pane = "Privacy_Microphone"
    case "camera": pane = "Privacy_Camera"
    case "speech": pane = "Privacy_SpeechRecognition"
    case "notifications":
      if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
        NSWorkspace.shared.open(url)
        return
      }
      pane = "Privacy"
    default: pane = "Privacy_AllFiles"
    }
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
      NSWorkspace.shared.open(url)
    }
  }
}
