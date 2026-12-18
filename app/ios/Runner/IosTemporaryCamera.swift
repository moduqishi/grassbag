import AVFoundation
import Flutter
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

// The startup lease is separate from the capture session. UIKit may decline a
// presentation without calling viewDidAppear; no hardware work may begin
// after an expired or retired lease. Used only on the main queue.
final class IosTemporaryCameraStartup {
  enum Scene: Equatable { case active, awaitingForeground, unavailable }
  enum Stop: Equatable { case cancelled, unavailable, permissionDenied }
  typealias Cancellation = () -> Void
  struct ScheduledAction { let run: () -> Void }
  typealias Schedule = (TimeInterval, ScheduledAction) -> Cancellation

  private enum Phase: Equatable { case permission, foreground, appearance, running, retired }
  private final class Deadline {}

  private let scene: () -> Scene
  private let present: () -> Bool
  private let onStop: (Stop) -> Void
  private let schedule: Schedule
  private var phase: Phase = .permission
  private var deadline: Deadline?
  private var cancelScheduled: Cancellation?

  init(scene: @escaping () -> Scene, present: @escaping () -> Bool,
       onStop: @escaping (Stop) -> Void,
       schedule: @escaping Schedule = IosTemporaryCameraStartup.scheduleOnMain) {
    self.scene = scene
    self.present = present
    self.onStop = onStop
    self.schedule = schedule
  }

  static func scheduleOnMain(_ after: TimeInterval, _ action: ScheduledAction) -> Cancellation {
    let work = DispatchWorkItem(block: action.run)
    DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: work)
    return { work.cancel() }
  }

  func authorizationCompleted(granted: Bool) {
    guard phase == .permission else { return }
    guard granted else { stop(.permissionDenied); return }
    advance()
  }

  func sceneDidActivate() {
    if phase == .foreground { advance() }
  }

  func sceneWillDeactivate() {
    // The system camera-permission prompt can briefly deactivate this scene.
    if phase == .appearance || phase == .running { stop(.cancelled) }
  }

  func sceneDidLeave() { stop(.cancelled) }

  func cameraDidAppear(inOriginalScene: Bool) -> Bool {
    guard phase == .appearance else { return false }
    // Once a full-screen modal appears, UIKit can remove its presenter's
    // view from the window. The actual camera window is checked by the owner.
    guard inOriginalScene else {
      stop(.cancelled)
      return false
    }
    phase = .running
    clearDeadline()
    return true
  }

  func retire() {
    phase = .retired
    clearDeadline()
  }

  private func advance() {
    switch scene() {
    case .active:
      phase = .appearance
      arm(4, during: .appearance, then: .unavailable)
      if phase == .appearance, !present() { stop(.unavailable) }
    case .awaitingForeground:
      if phase != .foreground {
        phase = .foreground
        arm(5, during: .foreground, then: .cancelled)
      }
    case .unavailable:
      stop(.cancelled)
    }
  }

  private func clearDeadline() {
    deadline = nil
    let cancel = cancelScheduled
    cancelScheduled = nil
    cancel?()
  }

  private func arm(_ after: TimeInterval, during expected: Phase, then reason: Stop) {
    clearDeadline()
    let token = Deadline()
    deadline = token
    let action = ScheduledAction { [weak self, weak token] in
      guard let self = self, let token = token, self.deadline === token,
            self.phase == expected else { return }
      self.stop(reason)
    }
    let cancel = schedule(after, action)
    if deadline === token { cancelScheduled = cancel } else { cancel() }
  }

  private func stop(_ reason: Stop) {
    guard phase != .retired else { return }
    retire()
    onStop(reason)
  }
}

// Main-queue settlement never retains bytes in a delayed UIKit closure.
// The coordinator may revoke a queued image before teardown finishes.
final class IosTemporaryCameraReply {
  private let ticket: String
  private var callback: FlutterResult?
  private var staged = false
  private var queued: Data?

  init(ticket: String, result: @escaping FlutterResult) {
    self.ticket = ticket
    callback = result
  }

  func stage(_ outcome: IosTemporaryCamera.Outcome) {
    guard !staged, callback != nil else { return }
    staged = true
    switch outcome {
    case .cancelled:
      revoke()
    case .failure(let reason):
      finish(["error": reason])
    case .photo(let jpeg):
      queued = jpeg
    }
  }

  func revoke() {
    queued = nil
    finish(nil)
  }

  func confirm(inOriginalScene: Bool) {
    let jpeg = queued
    queued = nil
    guard inOriginalScene, let jpeg = jpeg else { finish(nil); return }
    finish(["ticket": ticket, "bytes": FlutterStandardTypedData(bytes: jpeg)])
  }

  private func finish(_ value: Any?) {
    let reply = callback
    callback = nil
    reply?(value)
  }
}

// Native stop acknowledgement and visible modal dismissal are independent.
// Only both together can release the lease or confirm a queued JPEG.
final class IosTemporaryCameraTeardown {
  typealias Acknowledgement = IosTemporaryCameraStartup.ScheduledAction
  enum Dismissal: Equatable { case gone, wait, dismissSelf }

  private let onReleased: () -> Void
  private var started = false
  private var captureStopped = false
  private var modalGone = false
  private var released = false

  init(onReleased: @escaping () -> Void) {
    self.onReleased = onReleased
  }

  func begin(retireCapture: (Acknowledgement) -> Void,
             dismissModal: (Acknowledgement) -> Void) {
    guard !started else { return }
    started = true
    // Retire the old view and queue native stop, but never wait on its reply
    // before asking UIKit to remove this controller.
    retireCapture(Acknowledgement { [weak self] in self?.acknowledgeCapture() })
    dismissModal(Acknowledgement { [weak self] in self?.acknowledgeModal() })
  }

  private func acknowledgeCapture() {
    captureStopped = true
    releaseIfComplete()
  }

  private func acknowledgeModal() {
    modalGone = true
    releaseIfComplete()
  }

  private func releaseIfComplete() {
    guard captureStopped, modalGone, !released else { return }
    released = true
    onReleased()
  }

  static func dismissal(hasPresenter: Bool, hasWindow: Bool, isExactChild: Bool,
                        hasPresentedChild: Bool, isDismissing: Bool) -> Dismissal {
    if !hasPresenter && !hasWindow { return .gone }
    guard hasPresenter, isExactChild, !hasPresentedChild, !isDismissing else { return .wait }
    return .dismissSelf
  }
}

// The temporary camera neither shares the ordinary picker callback nor hands
// out camera URLs. A request owns its specific scene, controller and reply.
final class IosTemporaryCamera {
  enum Outcome {
    case cancelled
    case failure(String)
    case photo(Data)
  }

  private final class Request {
    let ticket: String
    let completion: IosTemporaryCameraReply
    weak var presenter: UIViewController?
    weak var scene: UIWindowScene?
    weak var window: UIWindow?
    var observers: [NSObjectProtocol] = []
    var controller: IosTemporaryCameraController?
    var startup: IosTemporaryCameraStartup?
    var teardownDeadline: IosTemporaryCameraStartup.Cancellation?
    var teardown: IosTemporaryCameraTeardown?
    var closing = false

    init(ticket: String, presenter: UIViewController, scene: UIWindowScene, window: UIWindow,
         reply: @escaping FlutterResult) {
      self.ticket = ticket
      self.presenter = presenter
      self.scene = scene
      self.window = window
      completion = IosTemporaryCameraReply(ticket: ticket, result: reply)
    }
  }

  private var active: Request?

  func open(ticket: String, from presenter: UIViewController, result: @escaping FlutterResult) {
    // This bridge uses Flutter's default main-thread method channel.
    guard active == nil, !(presenter is IosTemporaryCameraController),
      ticket.utf8.count == 24, ticket.utf8.allSatisfy({
      (48...57).contains($0) || (65...90).contains($0) ||
        (97...122).contains($0) || $0 == 45 || $0 == 95
    }), let window = presenter.viewIfLoaded?.window, window.isKeyWindow,
      let scene = window.windowScene, scene.activationState == .foregroundActive,
      UIApplication.shared.connectedScenes.filter({ $0.activationState == .foregroundActive }).count == 1,
      presenter.presentedViewController == nil, !presenter.isBeingDismissed else {
      result(["error": "unavailable"])
      return
    }

    let request = Request(ticket: ticket, presenter: presenter, scene: scene, window: window,
                          reply: result)
    active = request
    let startup = IosTemporaryCameraStartup(
      scene: { [weak self, weak request] in
        guard let self = self, let request = request else { return .unavailable }
        return self.visibility(of: request)
      },
      present: { [weak self, weak request] in
        guard let self = self, let request = request else { return false }
        return self.present(request)
      },
      onStop: { [weak self, weak request] reason in
        guard let self = self, let request = request else { return }
        switch reason {
        case .cancelled: self.finish(request, .cancelled)
        case .unavailable: self.finish(request, .failure("unavailable"))
        case .permissionDenied: self.finish(request, .failure("permission_denied"))
        }
      }
    )
    request.startup = startup
    for name in [UIScene.didEnterBackgroundNotification, UIScene.didDisconnectNotification] {
      observe(name, request: request) { [weak self] in
        if $0.closing {
          // An encoded photo can still be awaiting dismissal. Revoke it too.
          self?.finish($0, .cancelled)
        } else {
          $0.startup?.sceneDidLeave()
        }
      }
    }
    observe(UIScene.willDeactivateNotification, request: request) { [weak self] in
      if $0.closing {
        if $0.controller != nil { self?.finish($0, .cancelled) }
      } else {
        $0.startup?.sceneWillDeactivate()
      }
    }
    observe(UIScene.didActivateNotification, request: request) {
      $0.startup?.sceneDidActivate()
    }

    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      startup.authorizationCompleted(granted: true)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { [weak self, weak request] allowed in
        DispatchQueue.main.async {
          guard let self = self, let request = request,
                self.active === request, !request.closing else { return }
          request.startup?.authorizationCompleted(granted: allowed)
        }
      }
    default:
      startup.authorizationCompleted(granted: false)
    }
  }

  @discardableResult
  func cancel(ticket: String?) -> Bool {
    guard let current = active, current.ticket == ticket else { return false }
    finish(current, .cancelled)
    return true
  }

  private func observe(
    _ name: Notification.Name, request: Request, perform: @escaping (Request) -> Void
  ) {
    guard let scene = request.scene else { return }
    request.observers.append(NotificationCenter.default.addObserver(
      forName: name, object: scene, queue: .main
    ) { [weak request] _ in
      if let request = request { perform(request) }
    })
  }

  private func visibility(of request: Request) -> IosTemporaryCameraStartup.Scene {
    guard active === request, !request.closing, let scene = request.scene,
          let window = request.window, window.windowScene === scene else { return .unavailable }
    if scene.activationState == .foregroundInactive { return .awaitingForeground }
    return scene.activationState == .foregroundActive && window.isKeyWindow &&
      request.presenter?.viewIfLoaded?.window === window ? .active : .unavailable
  }

  private func present(_ request: Request) -> Bool {
    guard visibility(of: request) == .active, let presenter = request.presenter,
          presenter.presentedViewController == nil, !presenter.isBeingDismissed else {
      return false
    }
    let camera = IosTemporaryCameraController()
    request.controller = camera
    camera.mayStart = { [weak self, weak request, weak camera] in
      guard let self = self, let request = request, let camera = camera,
            self.active === request, !request.closing else { return false }
      let ownerScene = request.scene
      let window = request.window
      return request.startup?.cameraDidAppear(
        inOriginalScene: ownerScene?.activationState == .foregroundActive && window?.isKeyWindow == true &&
          camera.viewIfLoaded?.window === window
      ) == true
    }
    camera.onEnd = { [weak self, weak request] outcome in
      if let request = request { self?.finish(request, outcome) }
    }
    camera.modalPresentationStyle = .fullScreen
    presenter.present(camera, animated: false)
    // UIKit's present call has no failure callback. Only the camera's actual
    // appearance can acknowledge it and disarm the startup deadline.
    return true
  }

  private func finish(_ request: Request, _ outcome: Outcome) {
    guard active === request else { return }
    if request.closing {
      if case .cancelled = outcome {
        // Drop a queued JPEG even when the native shutdown has not returned.
        request.completion.revoke()
      }
      return
    }
    request.closing = true
    request.startup?.retire()
    request.startup = nil
    request.completion.stage(outcome)

    guard let camera = request.controller else {
      resolve(request)
      return
    }
    let teardown = IosTemporaryCameraTeardown { [weak self, weak request] in
      if let request = request { self?.resolve(request) }
    }
    request.teardown = teardown
    let teardownWatch = IosTemporaryCameraStartup.ScheduledAction {
      [weak self, weak request, weak camera] in
      guard let self = self, let request = request, self.active === request else { return }
      // UIKit or AVFoundation can fail to acknowledge. Revoke bytes and allow
      // another attempt to dismiss this UI, never a time-based hardware release.
      self.finish(request, .cancelled)
      camera?.dismissRetiredModalIfOwned()
    }
    request.teardownDeadline = IosTemporaryCameraStartup.scheduleOnMain(4, teardownWatch)
    teardown.begin(
      retireCapture: { camera.shutdown(done: $0.run) },
      dismissModal: { camera.dismissAfterRetirement(done: $0.run) }
    )
  }

  private func resolve(_ request: Request) {
    guard active === request else { return }
    request.teardownDeadline?()
    request.teardownDeadline = nil
    request.observers.forEach { NotificationCenter.default.removeObserver($0) }
    request.observers.removeAll()
    request.controller?.clearDismissalAcknowledgement()
    request.controller = nil
    request.teardown = nil
    active = nil
    request.completion.confirm(
      inOriginalScene: request.scene?.activationState == .foregroundActive &&
        request.window?.windowScene === request.scene
    )
  }
}

enum IosTemporaryCameraJPEG {
  // Source EXIF is consulted for physical orientation only. Encode pixels into
  // a fresh baseline JPEG. Dart additionally drops all APP/comment segments.
  static func encode(_ input: Data) -> Data? {
    guard input.count <= 32 * 1024 * 1024,
          let source = CGImageSourceCreateWithData(input as CFData, [
            kCGImageSourceShouldCache: false,
          ] as CFDictionary),
          let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
          ] as CFDictionary) else { return nil }
    let bytes = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
      bytes as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
    ) else { return nil }
    CGImageDestinationAddImage(destination, pixels, [
      kCGImageDestinationLossyCompressionQuality: 0.86,
      kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: false],
    ] as CFDictionary)
    guard CGImageDestinationFinalize(destination), bytes.length > 0,
          bytes.length <= 4 * 1024 * 1024 else { return nil }
    return bytes as Data
  }
}

final class IosTemporaryCameraShot: NSObject, AVCapturePhotoCaptureDelegate {
  private let lock = NSLock()
  private var terminal = false
  private var jpeg: Data?
  private var completion: ((IosTemporaryCamera.Outcome) -> Void)?

  init(completion: @escaping (IosTemporaryCamera.Outcome) -> Void) {
    self.completion = completion
  }

  var isPending: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !terminal && completion != nil
  }

  func cancel() {
    lock.lock()
    completion = nil
    jpeg = nil
    terminal = true
    lock.unlock()
  }

  func photoOutput(
    _ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?
  ) {
    guard error == nil, isPending else { return }
    let encoded = autoreleasepool { () -> Data? in
      guard let captured = photo.fileDataRepresentation() else { return nil }
      return IosTemporaryCameraJPEG.encode(captured)
    }
    receiveJPEG(encoded)
  }

  func receiveJPEG(_ encoded: Data?) {
    lock.lock()
    if !terminal && completion != nil { jpeg = encoded }
    lock.unlock()
  }

  func photoOutput(
    _ output: AVCapturePhotoOutput,
    didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
    error: Error?
  ) {
    finish(success: error == nil)
  }

  func finish(success: Bool) {
    lock.lock()
    guard !terminal, completion != nil else { lock.unlock(); return }
    terminal = true
    if !success { jpeg = nil }
    lock.unlock()
    DispatchQueue.main.async { [weak self] in self?.deliver() }
  }

  private func deliver() {
    lock.lock()
    let reply = completion
    let bytes = jpeg
    completion = nil
    jpeg = nil
    lock.unlock()
    if let bytes = bytes { reply?(.photo(bytes)) } else { reply?(.failure("unavailable")) }
  }
}

private final class IosTemporaryCameraController: UIViewController {
  var mayStart: (() -> Bool)?
  private var onOwnDismissal: (() -> Void)?
  var onEnd: ((IosTemporaryCamera.Outcome) -> Void)?
  private let capture = IosTemporaryCameraBackend()
  private lazy var preview = AVCaptureVideoPreviewLayer(session: capture.session)
  private let shutter = UIButton(type: .system)
  private let close = UIButton(type: .system)
  private let status = UILabel()
  private var observers: [NSObjectProtocol] = []
  private var timer: DispatchWorkItem?
  private var shot: IosTemporaryCameraShot?
  private var closing = false
  private var didStart = false

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    if !closing {
      preview.videoGravity = .resizeAspectFill
      view.layer.addSublayer(preview)
    }
    let safe = view.safeAreaLayoutGuide
    close.setImage(UIImage(systemName: "xmark"), for: .normal)
    close.tintColor = .white
    close.backgroundColor = UIColor.black.withAlphaComponent(0.66)
    close.layer.cornerRadius = 24
    close.accessibilityLabel = "关闭相机"
    close.addTarget(self, action: #selector(closeCamera), for: .touchUpInside)
    shutter.backgroundColor = .white
    shutter.layer.cornerRadius = 32
    shutter.layer.borderWidth = 3
    shutter.layer.borderColor = UIColor.darkGray.cgColor
    shutter.accessibilityLabel = "拍照"
    shutter.isEnabled = false
    shutter.alpha = 0.5
    shutter.addTarget(self, action: #selector(takePhoto), for: .touchUpInside)
    status.text = "打开相机…"
    status.textColor = .white
    status.font = .preferredFont(forTextStyle: .subheadline)
    status.adjustsFontForContentSizeCategory = true
    status.textAlignment = .center
    status.numberOfLines = 0
    status.isHidden = closing
    status.backgroundColor = UIColor.black.withAlphaComponent(0.7)
    for item in [close, shutter, status] as [UIView] {
      item.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(item)
    }
    NSLayoutConstraint.activate([
      close.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 12),
      close.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
      close.widthAnchor.constraint(equalToConstant: 48),
      close.heightAnchor.constraint(equalTo: close.widthAnchor),
      shutter.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
      shutter.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -14),
      shutter.widthAnchor.constraint(equalToConstant: 64),
      shutter.heightAnchor.constraint(equalTo: shutter.widthAnchor),
      status.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
      status.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
      status.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 20),
      status.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -20),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if closing {
      // A UIKit presentation can arrive after its deadline. This controller
      // is already retired; dismiss only itself and never start a session.
      dismissRetiredModalIfOwned()
      return
    }
    guard !didStart, mayStart?() == true else { return }
    mayStart = nil
    didStart = true
    for name in [AVCaptureSession.wasInterruptedNotification, AVCaptureSession.runtimeErrorNotification] {
      observers.append(NotificationCenter.default.addObserver(
        forName: name, object: capture.session, queue: .main
      ) { [weak self] _ in self?.onEnd?(.failure("unavailable")) })
    }
    armTimeout()
    capture.start { [weak self] failure in
      guard let self = self, !self.closing else { return }
      self.timer?.cancel()
      if let failure = failure { self.onEnd?(.failure(failure)); return }
      self.view.setNeedsLayout()
      self.status.isHidden = true
      self.shutter.alpha = 1
      self.shutter.isEnabled = true
    }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if closing, isBeingDismissed || presentingViewController == nil {
      acknowledgeDismissal()
    } else {
      onEnd?(.cancelled)
    }
  }

  private var captureOrientation: AVCaptureVideoOrientation {
    switch view.window?.windowScene?.interfaceOrientation {
    case .landscapeLeft?: return .landscapeLeft
    case .landscapeRight?: return .landscapeRight
    case .portraitUpsideDown?: return .portraitUpsideDown
    default: return .portrait
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    guard !closing else { return }
    preview.frame = view.bounds
    if let connection = preview.connection, connection.isVideoOrientationSupported {
      connection.videoOrientation = captureOrientation
    }
  }

  private func armTimeout() {
    timer?.cancel()
    let timeout = DispatchWorkItem { [weak self] in self?.onEnd?(.failure("unavailable")) }
    timer = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timeout)
  }

  @objc private func closeCamera() {
    if closing {
      dismissRetiredModalIfOwned()
    } else {
      onEnd?(.cancelled)
    }
  }

  func dismissAfterRetirement(done: @escaping () -> Void) {
    onOwnDismissal = done
    dismissRetiredModalIfOwned()
  }

  func dismissRetiredModalIfOwned() {
    guard closing else { return }
    let presenter = presentingViewController
    switch IosTemporaryCameraTeardown.dismissal(
      hasPresenter: presenter != nil,
      hasWindow: viewIfLoaded?.window != nil,
      isExactChild: presenter?.presentedViewController === self,
      hasPresentedChild: presentedViewController != nil,
      isDismissing: isBeingDismissed
    ) {
    case .gone:
      acknowledgeDismissal()
    case .wait:
      break
    case .dismissSelf:
      // Dismissing a lower controller can remove newer UIKit overlays as
      // well. Never dismiss via the presenter or through a presented child.
      dismiss(animated: false) { [weak self] in self?.acknowledgeDismissal() }
    }
  }

  func clearDismissalAcknowledgement() { onOwnDismissal = nil }

  private func acknowledgeDismissal() {
    let done = onOwnDismissal
    clearDismissalAcknowledgement()
    done?()
  }

  @objc private func takePhoto() {
    guard !closing, shot == nil, shutter.isEnabled else { return }
    shutter.isEnabled = false
    shutter.alpha = 0.5
    status.isHidden = false
    status.text = "处理照片…"
    armTimeout()
    let shot = IosTemporaryCameraShot { [weak self] outcome in self?.onEnd?(outcome) }
    self.shot = shot
    capture.shoot(shot, orientation: captureOrientation)
  }

  func shutdown(done: @escaping () -> Void) {
    closing = true
    mayStart = nil
    onEnd = nil
    timer?.cancel()
    shot?.cancel()
    if isViewLoaded {
      status.isHidden = true
      shutter.isEnabled = false
      preview.isHidden = true
      preview.removeFromSuperlayer()
    }
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()
    capture.stop(done: done)
  }
}

// Session configuration, running state and shutter calls are serialized away
// from UIKit. Revocation happens first, even when startRunning is in flight.
private final class IosTemporaryCameraBackend {
  let session = AVCaptureSession()
  private let output = AVCapturePhotoOutput()
  private let sessionQueue = DispatchQueue(label: "dev.grassbag.temporary-camera")
  private let activityLock = NSLock()
  private var retired = false

  private var isRetired: Bool {
    activityLock.lock()
    defer { activityLock.unlock() }
    return retired
  }

  func start(ready: @escaping (String?) -> Void) {
    sessionQueue.async {
      guard !self.isRetired else { return }
      let failure = self.configure()
      if failure == nil && !self.isRetired { self.session.startRunning() }
      if self.isRetired {
        if self.session.isRunning { self.session.stopRunning() }
        return
      }
      let status: String? = failure ?? (self.session.isRunning ? nil : "unavailable")
      DispatchQueue.main.async { ready(status) }
    }
  }

  private func configure() -> String? {
    guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
      return "no_camera"
    }
    session.beginConfiguration()
    defer { session.commitConfiguration() }
    if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
    guard let input = try? AVCaptureDeviceInput(device: device),
          session.canAddInput(input) else { return "unavailable" }
    session.addInput(input)
    guard session.canAddOutput(output) else { return "unavailable" }
    session.addOutput(output)
    return nil
  }

  func shoot(_ shot: IosTemporaryCameraShot, orientation: AVCaptureVideoOrientation) {
    sessionQueue.async { [weak self] in
      guard let self = self, !self.isRetired, shot.isPending else { return }
      guard self.session.isRunning, let connection = self.output.connection(with: .video),
            connection.isActive, self.output.availablePhotoCodecTypes.contains(.jpeg) else {
        shot.finish(success: false)
        return
      }
      if connection.isVideoOrientationSupported { connection.videoOrientation = orientation }
      self.output.capturePhoto(
        with: AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg]),
        delegate: shot
      )
    }
  }

  func stop(done: @escaping () -> Void) {
    activityLock.lock()
    retired = true
    activityLock.unlock()
    sessionQueue.async {
      if self.session.isRunning { self.session.stopRunning() }
      DispatchQueue.main.async(execute: done)
    }
  }
}
