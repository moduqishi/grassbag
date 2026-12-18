import AVFoundation
import AudioToolbox
import CoreGraphics
import CoreLocation
import Darwin
import Flutter
import Foundation
import GrassBagIosContainer
import PDFKit
import Photos
import PhotosUI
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
  override func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction,
    willEndFor configuration: UIContextMenuConfiguration,
    animator: (any UIContextMenuInteractionAnimating)?
  ) {
    super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
    if let animator = animator {
      animator.addCompletion { [weak self] in
        self?.onMenuDismissed?()
      }
    } else {
      onMenuDismissed?()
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
  CLLocationManagerDelegate
{
  static let shared = GrassBagIosBridge()

  private var methodChannel: FlutterMethodChannel?
  private var eventChannel: FlutterEventChannel?
  private var eventSink: FlutterEventSink?

  private var pendingPairingLink: String?
  private var pendingNotificationPayload: [String: String]?
  private var pendingScriptingImports: [[String: Any]] = []
  private var pendingPickerResult: FlutterResult?
  private weak var activeMenuAnchor: IosAnchorMenuButton?

  // Native Audio Player & CoreLocation
  private var mediaPlayer: AVPlayer?
  private var locationManager: CLLocationManager?
  private var pendingLocationResults: [FlutterResult] = []
  private var locationTimeoutWork: DispatchWorkItem?

  // PDFKit cache
  private var pdfDocs: [String: PDFDocument] = [:]

  // Speech, WAV recording & TTS
  private var audioRecorder: AVAudioRecorder?
  private var wavRecordURL: URL?
  private var audioEngine: AVAudioEngine?
  private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
  private var speechTask: SFSpeechRecognitionTask?
  private let ttsSynth = AVSpeechSynthesizer()
  private var activeUtteranceId: String?

  private override init() {
    super.init()
    ttsSynth.delegate = self
    IosRuntimeController.shared.offloadDelegate = self
    IosRuntimeController.shared.onEmitEvent = { [weak self] type, data in
      self?.emitEvent(type, data: data)
    }
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    shared.attach(with: registrar)
  }

  func attach(with registrar: FlutterPluginRegistrar) {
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
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onPowerOrThermalChanged(_:)),
      name: ProcessInfo.thermalStateDidChangeNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(onPowerOrThermalChanged(_:)),
      name: NSNotification.Name.NSProcessInfoPowerStateDidChange,
      object: nil
    )
  }

  func handleIncomingURL(_ url: URL) {
    let raw = url.absoluteString
    guard !raw.isEmpty else { return }
    let scheme = url.scheme?.lowercased() ?? ""
    if scheme == "scripting" ||
        (url.host?.lowercased().contains("scripting.fun") == true && url.path.contains("import_scripts")) {
      enqueueScriptingImport(["kind": "url", "uri": raw])
      return
    }
    if url.isFileURL {
      let ext = url.pathExtension.lowercased()
      if ["scripting", "zip", "tsx", "ts", "jsx", "js"].contains(ext) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
          let accessed = url.startAccessingSecurityScopedResource()
          defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
          }
          guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= 24 * 1024 * 1024 else {
            return
          }
          let payload: [String: Any] = [
            "kind": "file",
            "name": url.lastPathComponent,
            "uri": raw,
            "bytes": FlutterStandardTypedData(bytes: data),
          ]
          DispatchQueue.main.async {
            self?.enqueueScriptingImport(payload)
          }
        }
        return
      }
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

  @objc private func onPowerOrThermalChanged(_ note: Notification) {
    emitEvent("device.power_thermal", data: currentPowerThermalMap())
  }

  // MARK: - MethodChannel Dispatcher

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = (call.arguments as? [String: Any]) ?? [:]

    switch call.method {
    // 1. Native UIKit UIMenu & UIAlertController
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

    // 5. Pickers, Camera, Share (iPad Popover Safe!), Save Image, Clipboard, QR Vision & PDFKit
    case "picker.pickFile":
      pickFileIos(mime: (args["mime"] as? String) ?? "*/*", result: result)
    case "picker.takePhoto":
      takePhotoIos(result: result)
    case "device.openUrl":
      guard let raw = args["url"] as? String, let url = URL(string: raw) else {
        result(false)
        return
      }
      UIApplication.shared.open(url, options: [:]) { ok in
        result(ok)
      }
    case "device.shareText":
      let text = (args["text"] as? String) ?? ""
      presentShareSheet(items: [text], args: args, result: result)
    case "device.shareFile", "device.saveFile":
      shareFileIos(args: args, result: result)
    case "device.saveImage":
      saveImageToPhotos(args: args, result: result)
    case "clipboard.readItem":
      result(readClipboardBinaryIos())
    case "qr.decodeImage":
      guard let typed = args["bytes"] as? FlutterStandardTypedData else {
        result(nil)
        return
      }
      decodeQrFromBytes(typed.data, result: result)
    case "ephemeral.clearTempFiles":
      let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("grassbag_ephemeral")
      try? FileManager.default.removeItem(at: tmp)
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

    // 6. LAN Discovery & Local IPs
    case "device.localIps":
      result(getLocalIPv4Addresses())
    case "lan.scan":
      let port = (args["port"] as? NSNumber)?.intValue ?? 3080
      scanLanHosts(port: port, result: result)

    // 7. WKWebView Cookie Store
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
      ttsSynth.stopSpeaking(at: .immediate)
      result(true)
    case "audio.play":
      playAudioIos(args: args, result: result)
    case "audio.pause":
      mediaPlayer?.pause()
      result(true)
    case "audio.resume":
      mediaPlayer?.play()
      result(mediaPlayer != nil)
    case "audio.stop":
      mediaPlayer?.pause()
      mediaPlayer = nil
      result(true)
    case "audio.setVolume":
      let vol = Float((args["volume"] as? NSNumber)?.doubleValue ?? 1.0)
      mediaPlayer?.volume = max(0.0, min(1.0, vol))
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
      result(currentPowerThermalMap())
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
      IosRuntimeController.shared.performAbUpgrade(version: version, remoteUrl: remoteUrl) { res in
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
      let path = (args["path"] as? String) ?? ""
      let filename = (args["filename"] as? String) ?? "GrassBag-iOS-Backup.gbag.enc"
      let fileUrl = URL(fileURLWithPath: path)
      guard FileManager.default.fileExists(atPath: fileUrl.path) else {
        result(false)
        return
      }
      presentShareSheet(items: [fileUrl], args: ["subject": filename], result: result)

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

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Native UIKit UIMenu & UIAlertController

  private func showNativeContextMenu(args: [String: Any], result: @escaping FlutterResult) {
    guard let topVC = gbTopViewController(), let hostView = topVC.view else {
      result(nil)
      return
    }
    activeMenuAnchor?.removeFromSuperview()

    var didResolve = false
    var selectedId: String?
    func resolveOnce(_ value: String?) {
      guard !didResolve else { return }
      didResolve = true
      result(value)
    }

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
      btn.onMenuDismissed = { [weak btn] in
        btn?.removeFromSuperview()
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

  private func vaultPut(key: String, value: String) -> Bool {
    guard let data = value.data(using: .utf8) else { return false }
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: vaultService,
      kSecAttrAccount as String: key,
    ]
    SecItemDelete(query as CFDictionary)
    query[kSecValueData as String] = data
    query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
  }

  private func vaultGet(key: String) -> String? {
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

  private func vaultDelete(key: String) -> Bool {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: vaultService,
      kSecAttrAccount as String: key,
    ]
    SecItemDelete(query as CFDictionary)
    return true
  }

  // MARK: - JSON Store

  private func jsonStoreURL(name: String) -> URL {
    let safe = name.replacingOccurrences(of: "[^A-Za-z0-9_.-]", with: "_", options: .regularExpression)
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    let dir = base.appendingPathComponent("json_store", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("\(safe).json")
  }

  private func readJsonStore(name: String) -> String? {
    return try? String(contentsOf: jsonStoreURL(name: name), encoding: .utf8)
  }

  private func writeJsonStore(name: String, data: String) -> Bool {
    do {
      try data.write(to: jsonStoreURL(name: name), atomically: true, encoding: .utf8)
      return true
    } catch {
      return false
    }
  }

  private func deleteJsonStore(name: String) {
    try? FileManager.default.removeItem(at: jsonStoreURL(name: name))
  }

  // MARK: - Pickers, Camera, Share (iPad Popover Safe!), Save Image, Clipboard, QR & PDFKit

  private func mimeForURL(_ url: URL) -> String {
    if let ut = UTType(filenameExtension: url.pathExtension), let mime = ut.preferredMIMEType {
      return mime
    }
    return "application/octet-stream"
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
      provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, err in
        if let url = url, let data = try? Data(contentsOf: url) {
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
          return
        }
        provider.loadObject(ofClass: UIImage.self) { obj, _ in
          guard let img = obj as? UIImage, let jpg = img.jpegData(compressionQuality: 0.90) else {
            DispatchQueue.main.async {
              cb(["error": err?.localizedDescription ?? "无法读取所选相册图片"])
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
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    do {
      let data = try Data(contentsOf: url)
      cb?([
        "name": url.lastPathComponent,
        "mimeType": mimeForURL(url),
        "size": data.count,
        "bytes": FlutterStandardTypedData(bytes: data),
      ])
    } catch {
      cb?(["error": "读取文件失败：\(error.localizedDescription)"])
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
    guard let img = (info[.editedImage] ?? info[.originalImage]) as? UIImage,
          let jpg = img.jpegData(compressionQuality: 0.88) else {
      cb?(["error": "无法编码拍摄照片"])
      return
    }
    cb?([
      "name": "photo-\(Int(Date().timeIntervalSince1970)).jpg",
      "mimeType": "image/jpeg",
      "size": jpg.count,
      "bytes": FlutterStandardTypedData(bytes: jpg),
    ])
  }

  private func presentShareSheet(items: [Any], args: [String: Any], result: @escaping FlutterResult) {
    guard let topVC = gbTopViewController(), let hostView = topVC.view else {
      result(false)
      return
    }
    let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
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

  private func shareFileIos(args: [String: Any], result: @escaping FlutterResult) {
    let rawName = ((args["filename"] as? String)?.isEmpty == false)
      ? (args["filename"] as? String)!
      : "export.bin"
    let safeName = (rawName as NSString).lastPathComponent
    let payloadData: Data
    if let typed = args["bytes"] as? FlutterStandardTypedData {
      payloadData = typed.data
    } else if let text = args["text"] as? String, let d = text.data(using: .utf8) {
      payloadData = d
    } else {
      result(false)
      return
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("grassbag_ephemeral", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let fileURL = dir.appendingPathComponent(safeName)
    do {
      try payloadData.write(to: fileURL, options: [.atomic])
      presentShareSheet(items: [fileURL], args: args, result: result)
    } catch {
      result(false)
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

  private func readClipboardBinaryIos() -> [String: Any]? {
    let pb = UIPasteboard.general
    if let img = pb.image, let png = img.pngData() {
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
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1.0
    format.opaque = true
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetW, height: targetH), format: format)
    let img = renderer.image { ctx in
      UIColor.white.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
      let cg = ctx.cgContext
      cg.translateBy(x: 0, y: CGFloat(targetH))
      cg.scaleBy(x: 1.0, y: -1.0)
      let scale = CGFloat(targetW) / max(1.0, box.width)
      cg.scaleBy(x: scale, y: scale)
      cg.translateBy(x: -box.minX, y: -box.minY)
      page.draw(with: .mediaBox, to: cg)
    }
    guard let png = img.pngData() else { return nil }
    return FlutterStandardTypedData(bytes: png)
  }

  // MARK: - LAN Discovery, Bonjour (_grassbag._tcp) & Local IPs

  private func discoverBonjourServicesSync(timeoutSec: TimeInterval = 0.70) -> [(host: String, port: Int, name: String)] {
    final class Collector: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
      let lock = NSLock()
      var resolving: [NetService] = []
      var results: [(host: String, port: Int, name: String)] = []

      func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        lock.lock()
        resolving.append(service)
        lock.unlock()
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
        lock.lock()
        if !results.contains(where: { $0.host == targetHost && $0.port == port }) {
          results.append((host: targetHost, port: port, name: sender.name))
        }
        lock.unlock()
      }
    }

    let collector = Collector()
    let doneSem = DispatchSemaphore(value: 0)
    DispatchQueue.main.async {
      let browser = NetServiceBrowser()
      browser.delegate = collector
      browser.searchForServices(ofType: "_grassbag._tcp.", inDomain: "local.")
      DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSec) {
        browser.stop()
        collector.lock.lock()
        for s in collector.resolving { s.stop() }
        collector.resolving.removeAll()
        collector.lock.unlock()
        doneSem.signal()
      }
    }
    _ = doneSem.wait(timeout: .now() + timeoutSec + 0.35)
    collector.lock.lock()
    let out = collector.results
    collector.lock.unlock()
    return out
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

  private func probeEndpointSync(host: String, port: Int, session: URLSession) -> [String: Any]? {
    var probeMeta: [String: Any]?
    var latencyMs = 1

    if let probeURL = URL(string: "http://\(host):\(port)/plugins/events?probe=1") {
      let sem0 = DispatchSemaphore(value: 0)
      let start0 = DispatchTime.now()
      var pReq = URLRequest(url: probeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.45)
      pReq.httpMethod = "GET"
      session.dataTask(with: pReq) { data, resp, _ in
        defer { sem0.signal() }
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
        if let parsed = self.parseSseProbeJson(data) {
          probeMeta = parsed
          latencyMs = max(1, Int((DispatchTime.now().uptimeNanoseconds - start0.uptimeNanoseconds) / 1_000_000))
        }
      }.resume()
      _ = sem0.wait(timeout: .now() + 0.55)
    }

    func sanitizeDshVer(_ raw: String?) -> String {
      guard let v = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return "" }
      let low = v.lowercased()
      if low == "desktop" || low == "unknown" || low == "web" || low == "gbridge" || low == "lan-bridge" {
        return ""
      }
      return v.rangeOfCharacter(from: .decimalDigits) != nil ? v : ""
    }

    if let meta = probeMeta {
      let hasGbridge = (meta["hasGbridge"] as? Bool) ?? false
      let surfaceRaw = (meta["surface"] as? String) ?? (hasGbridge ? "lan-bridge" : "vanilla")
      let hostNameRaw = (meta["hostName"] as? String) ?? ""
      let cleanHost = hostNameRaw.replacingOccurrences(of: ".local", with: "")
      var dshVer = ""
      if let graph = meta["graph"] as? [String: Any],
         let release = graph["release"] as? [String: Any],
         let ver = release["version"] as? String {
        dshVer = sanitizeDshVer(ver)
      }
      return [
        "name": cleanHost.isEmpty ? "DSH (\(host):\(port))" : "\(cleanHost) (:\(port))",
        "address": "http://\(host):\(port)",
        "latencyMs": latencyMs,
        "isDsh": true,
        "hasGbridge": hasGbridge,
        "requiresAuth": (meta["requiresAuth"] as? Bool) ?? true,
        "surface": surfaceRaw == "desktop" ? "lan-bridge" : surfaceRaw,
        "dshVersion": dshVer,
      ]
    }

    let sem = DispatchSemaphore(value: 0)
    var found: [String: Any]?
    let start = DispatchTime.now()

    guard let gbridgeURL = URL(string: "http://\(host):\(port)/gbridge/v1/capabilities") else { return nil }
    var req = URLRequest(url: gbridgeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.55)
    req.httpMethod = "GET"
    session.dataTask(with: req) { data, resp, _ in
      defer { sem.signal() }
      guard let http = resp as? HTTPURLResponse else { return }
      let ms = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
      if http.statusCode == 200 || http.statusCode == 401 || http.statusCode == 403 {
        var dshVer = ""
        if let data = data,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
          dshVer = sanitizeDshVer(json["dshVersion"] as? String)
        }
        found = [
          "name": "DSH (\(host):\(port))",
          "address": "http://\(host):\(port)",
          "latencyMs": max(1, ms),
          "isDsh": true,
          "hasGbridge": true,
          "requiresAuth": http.statusCode == 401 || http.statusCode == 403,
          "surface": port == 3081 ? "lan-bridge" : "gbridge",
          "dshVersion": dshVer,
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
          "name": "dsh web (\(host):\(port))",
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

      let bonjourHits = self.discoverBonjourServicesSync(timeoutSec: 0.70)
      let ports = Array(Set([port, 3081, 3080])).sorted()
      var targets: [(String, Int)] = []
      for b in bonjourHits {
        if !targets.contains(where: { $0.0 == b.host && $0.1 == b.port }) {
          targets.append((b.host, b.port))
        }
      }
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
      var seenAddresses = Set<String>()
      let queue = OperationQueue()
      queue.maxConcurrentOperationCount = 48
      for (h, p) in targets {
        queue.addOperation {
          if let hit = self.probeEndpointSync(host: h, port: p, session: session),
             let addr = hit["address"] as? String {
            lock.lock()
            if seenAddresses.insert(addr).inserted {
              discovered.append(hit)
            }
            lock.unlock()
          }
        }
      }
      queue.waitUntilAllOperationsAreFinished()
      discovered.sort { (($0["latencyMs"] as? Int) ?? 999) < (($1["latencyMs"] as? Int) ?? 999) }
      DispatchQueue.main.async { result(discovered) }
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
        result(matched.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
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
      AVAudioSession.sharedInstance().requestRecordPermission { micGranted in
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
    do {
      let audioSession = AVAudioSession.sharedInstance()
      try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
      try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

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
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func startWavRecording(result: @escaping FlutterResult) {
    if audioRecorder?.isRecording == true {
      result(["ok": true, "alreadyRecording": true])
      return
    }
    AVAudioSession.sharedInstance().requestRecordPermission { granted in
      DispatchQueue.main.async {
        guard granted else {
          result(["ok": false, "error": "未授予麦克风权限"])
          return
        }
        do {
          let sess = AVAudioSession.sharedInstance()
          try sess.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
          try sess.setActive(true)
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
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    try? AVAudioSession.sharedInstance().setActive(true)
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
    let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    return [
      "powerSaveMode": lowPower,
      "thermalStatus": level,
      "shouldThrottleGlass": lowPower || level >= 2,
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

  private func playAudioIos(args: [String: Any], result: @escaping FlutterResult) {
    let raw = ((args["source"] as? String) ?? (args["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else {
      result(["ok": false, "error": "音频路径或 URL 为空"])
      return
    }
    let resolvedUrl: URL?
    if raw.hasPrefix("http://") || raw.hasPrefix("https://") || raw.hasPrefix("file://") {
      resolvedUrl = URL(string: raw)
    } else {
      resolvedUrl = URL(fileURLWithPath: raw)
    }
    guard let url = resolvedUrl else {
      result(["ok": false, "error": "无效的音频地址"])
      return
    }
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
    try? AVAudioSession.sharedInstance().setActive(true)
    mediaPlayer?.pause()
    let player = AVPlayer(url: url)
    if let vol = (args["volume"] as? NSNumber)?.floatValue {
      player.volume = max(0.0, min(1.0, vol))
    }
    player.play()
    mediaPlayer = player
    result(["ok": true, "source": url.absoluteString])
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
    DispatchQueue.main.sync {
      UIDevice.current.isBatteryMonitoringEnabled = true
      out["deviceModel"] = UIDevice.current.model
      out["systemName"] = UIDevice.current.systemName
      out["systemVersion"] = UIDevice.current.systemVersion
      out["idiom"] = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
      out["batteryLevel"] = UIDevice.current.batteryLevel
    }
    return out
  }

  func offloadReadClipboard() -> String {
    var text = ""
    DispatchQueue.main.sync {
      text = UIPasteboard.general.string ?? ""
    }
    return text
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
    guard let url = URL(string: urlString) else { return false }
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
    let sem = DispatchSemaphore(value: 0)
    var payload: [String: Any] = ["available": false]
    DispatchQueue.main.async { [weak self] in
      guard let self else { sem.signal(); return }
      self.requestCurrentLocationIos { res in
        if let dict = res as? [String: Any] {
          payload = dict
        }
        sem.signal()
      }
    }
    _ = sem.wait(timeout: .now() + 9.0)
    return payload
  }
}
