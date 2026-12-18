import Foundation
#if os(iOS)
import UIKit
import Flutter
#elseif os(macOS)
import AppKit
import FlutterMacOS
#endif

/// One responder for the complete document. No platform view for a toolbar
/// button, token or chat bubble. The app alone owns policy and submission.
final class GBComposerFactory: NSObject, FlutterPlatformViewFactory {
  static let name = GBSurfaceFactory.name + "/editor"
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  #if os(iOS)
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    GBMobileEditorView(frame: frame, wire: GBEditorWire(messenger: messenger, id: viewId))
  }
  #elseif os(macOS)
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    GBDesktopEditor(wire: GBEditorWire(messenger: messenger, id: viewId))
  }
  #endif
}

private struct GBEditorStyle {
  let placeholder: String
  let lines: Int
  let temporary, send, hardwareSend, dark, active: Bool
  let fontSize: CGFloat
  let foreground, accent: Int
  let hint: Int?

  init?(_ raw: GBProps) {
    guard let title = raw["placeholder"] as? String, title.utf16.count <= 1024,
          let lines = raw["lines"] as? Int, (1...16).contains(lines),
          let temporary = raw["private"] as? Bool,
          let send = raw["send"] as? Bool, let hardwareSend = raw["hardwareSend"] as? Bool,
          let active = raw["active"] as? Bool, let dark = raw["dark"] as? Bool,
          let font = raw["font"] as? Double, (8.0...96.0).contains(font),
          let foreground = raw["textColor"] as? Int, let accent = raw["accent"] as? Int
    else { return nil }
    self.placeholder = title
    self.lines = lines
    self.temporary = temporary
    self.send = send
    self.hardwareSend = hardwareSend
    self.active = active
    self.dark = dark
    self.fontSize = CGFloat(font)
    self.foreground = foreground
    self.hint = raw["hintColor"] as? Int
    self.accent = accent
  }

  var lineHeight: CGFloat { ceil(1.4 * fontSize) }
  func height(_ content: CGFloat) -> CGFloat {
    max(lineHeight + 8, min(ceil(content), lineHeight * CGFloat(lines) + 8))
  }
}

#if os(iOS)
private typealias GBInk = UIColor
#else
private typealias GBInk = NSColor
#endif

private func gbInk(_ value: Int) -> GBInk {
  func channel(_ shift: Int) -> CGFloat { CGFloat((value >> shift) & 255) / 255.0 }
  return GBInk(red: channel(16), green: channel(8), blue: channel(0), alpha: channel(24))
}

func gbShouldRoutePasteToBinaryAttachment(
  hasFileAttachment: Bool,
  hasImageAttachment: Bool,
  hasString: Bool,
  hasURL: Bool,
  stringPreview: () -> String?
) -> Bool {
  if !hasString {
    return hasFileAttachment || hasImageAttachment
  }
  if hasFileAttachment {
    return true
  }
  guard hasImageAttachment else {
    return false
  }
  if hasURL {
    return true
  }
  guard let raw = stringPreview() else {
    return true
  }
  let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  if trimmed.isEmpty {
    return true
  }
  return !trimmed.contains("\n") && !trimmed.contains("\r") && !trimmed.contains("\t")
}

struct GBSelection: Equatable {
  let value: String
  let range: NSRange
  let mark: NSRange?
  static func valid(_ index: Int, in value: String) -> Bool {
    let units = value.utf16
    guard index >= 0 && index <= units.count else { return false }
    if index == units.count { return true }
    let unit = units[units.index(units.startIndex, offsetBy: index)]
    return unit & 0xfc00 != 0xdc00
  }

  init?(_ value: String, _ selection: NSRange, _ marked: NSRange? = nil) {
    guard selection.location != NSNotFound,
          selection.length >= 0,
          Self.valid(selection.location, in: value),
          selection.length <= value.utf16.count - selection.location,
          Self.valid(NSMaxRange(selection), in: value) else { return nil }
    self.value = value
    self.range = selection
    if let marked {
      guard marked.length >= 0 else { return nil }
      if marked.location != NSNotFound && marked.length > 0 {
        guard Self.valid(marked.location, in: value),
              marked.length <= value.utf16.count - marked.location,
              Self.valid(NSMaxRange(marked), in: value) else { return nil }
        mark = marked
      } else {
        mark = nil
      }
    } else {
      mark = nil
    }
  }

  // Swift String equality normalizes composed characters. Selection offsets
  // do not: keep byte-different IME edits even if they look identical.
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.range == rhs.range && lhs.mark == rhs.mark &&
      lhs.value.utf8.elementsEqual(rhs.value.utf8)
  }
}

private protocol GBEditorEndpoint: AnyObject {
  func configure(_ style: GBEditorStyle, reset: GBSelection?, focus: Bool?)
  func erase()
}

private final class GBEditorWire {
  weak var endpoint: GBEditorEndpoint?
  private let channel: FlutterMethodChannel
  private var token: Int?
  private var epoch = 0, sequence = 0
  private var closed = false, applying = false
  private var lastEdit: GBSelection?
  private var lastHeight: CGFloat?
  private var commitAt: TimeInterval = -.infinity
  private(set) var style: GBEditorStyle?

  init(messenger: FlutterBinaryMessenger, id: Int64) {
    channel = FlutterMethodChannel(name: "\(GBComposerFactory.name)/\(id)", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(false); return }
      switch call.method {
      case "apply": result(self.apply(call.arguments as? GBProps))
      case "dispose": self.close(); result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  private func apply(_ raw: GBProps?) -> Bool {
    guard !closed, let raw, let endpoint, raw["version"] as? Int == 1,
          let token = raw["token"] as? Int, token > 0, self.token == nil || self.token == token,
          let epoch = raw["epoch"] as? Int, epoch >= self.epoch, epoch > 0,
          let props = raw["style"] as? GBProps,
          let next = GBEditorStyle(props),
          style == nil || style?.temporary == next.temporary else { return false }
    var reset: GBSelection?
    if epoch > self.epoch {
      guard let text = raw["text"] as? String, text.utf16.count <= 65536,
            let start = raw["start"] as? Int, let end = raw["end"] as? Int,
            start >= 0, end >= start,
            let selection = GBSelection(text, NSRange(location: start, length: end - start))
      else { return false }
      reset = selection
      lastEdit = selection
      commitAt = -.infinity
    } else if raw["text"] != nil {
      return false
    }
    applying = true
    self.token = token
    self.epoch = epoch
    style = next
    endpoint.configure(next, reset: reset, focus: raw["focus"] as? Bool)
    applying = false
    return true
  }

  func edit(_ state: GBSelection?) {
    guard !closed, !applying, style?.active == true, let state, state != lastEdit else { return }
    if lastEdit?.mark != nil && state.mark == nil { commitAt = ProcessInfo.processInfo.systemUptime }
    lastEdit = state
    emit("edit", ["text": state.value, "start": state.range.location, "end": NSMaxRange(state.range),
                  "mark": state.mark?.location ?? -1, "limit": state.mark.map { NSMaxRange($0) } ?? -1])
  }

  func command(_ command: String) {
    guard !applying, style?.active == true, lastEdit?.mark == nil else { return }
    if (command == "send" || command == "steer") &&
        ProcessInfo.processInfo.systemUptime - commitAt < 0.110 { return }
    emit("command", ["command": command])
  }

  func focus(_ active: Bool) {
    if !applying && style?.active == true { emit("focus", ["focused": active]) }
  }

  func measure(_ h: CGFloat) {
    guard !closed, h.isFinite, h > 0, token != nil, lastHeight != h else { return }
    lastHeight = h
    emit("height", ["height": Double(h)])
  }

  private func emit(_ kind: String, _ fields: GBProps) {
    guard !closed, let token else { return }
    sequence += 1
    var event = fields
    event["kind"] = kind
    event["token"] = token
    event["epoch"] = epoch
    event["seq"] = sequence
    channel.invokeMethod("event", arguments: event)
  }

  func close() {
    guard !closed else { return }
    closed = true
    gbClearMethodChannelOnMain(channel)
    endpoint?.erase()
    lastEdit = nil
    style = nil
    endpoint = nil
  }

  deinit { gbClearMethodChannelOnMain(channel) }
}

#if os(iOS)
private final class GBMobileEditorView: NSObject, FlutterPlatformView {
  private let editor: GBMobileEditor
  init(frame: CGRect, wire: GBEditorWire) {
    editor = GBMobileEditor(frame: frame, wire: wire)
    super.init()
  }
  func view() -> UIView { editor }
}

private final class GBMobileEditor: UITextView, UITextViewDelegate, GBEditorEndpoint {
  private let wire: GBEditorWire
  private let hint = UILabel()
  private let history = UndoManager()
  private var pendingFocus = false
  private var insertingLiteral = false
  private var selectionScheduled = false
  private var lastWidth: CGFloat = 0
  override var undoManager: UndoManager? { history }

  init(frame: CGRect, wire: GBEditorWire) {
    self.wire = wire
    super.init(frame: frame, textContainer: nil)
    wire.endpoint = self
    backgroundColor = .clear
    isOpaque = false
    delegate = self
    isEditable = false
    isSelectable = true
    allowsEditingTextAttributes = false
    keyboardDismissMode = .interactive
    alwaysBounceVertical = true
    textContainer.lineFragmentPadding = 0
    contentInsetAdjustmentBehavior = .never
    hint.isAccessibilityElement = false
    hint.isUserInteractionEnabled = false
    hint.textColor = .placeholderText
    hint.lineBreakMode = .byTruncatingTail
    addSubview(hint)
  }
  required init?(coder: NSCoder) { nil }

  func configure(_ style: GBEditorStyle, reset: GBSelection?, focus: Bool?) {
    if isEditable != style.active { isEditable = style.active }
    overrideUserInterfaceStyle = style.dark ? .dark : .light
    // Flutter's MediaQuery.textScaler already reflects Dynamic Type and the
    // in-app scale. Applying UIFontMetrics again would scale the font twice.
    if font?.pointSize != style.fontSize {
      let f = UIFont.systemFont(ofSize: style.fontSize)
      font = f
      hint.font = f
      let v = max(4, (style.lineHeight + 8 - f.lineHeight) / 2)
      textContainerInset = UIEdgeInsets(top: v, left: 0, bottom: v, right: 0)
    }
    textColor = gbInk(style.foreground)
    tintColor = gbInk(style.accent)
    hint.textColor = style.hint.map(gbInk) ?? .placeholderText
    hint.text = style.placeholder
    accessibilityLabel = style.temporary ? "临时消息输入框" : "消息输入框"
    accessibilityHint = style.placeholder
    let returnType: UIReturnKeyType = style.send ? .send : .default
    if style.temporary {
      autocorrectionType = .no
      spellCheckingType = .no
      smartInsertDeleteType = .no
      if #available(iOS 17.0, *) { inlinePredictionType = .no }
      if #available(iOS 18.0, *) { writingToolsBehavior = .none }
    }
    if returnKeyType != returnType {
      returnKeyType = returnType
      if isFirstResponder && markedTextRange == nil { reloadInputViews() }
    }
    if let reset {
      unmarkText()
      if !text.utf8.elementsEqual(reset.value.utf8) {
        text = reset.value
        history.removeAllActions()
      }
      selectedRange = reset.range
      if reset.value.isEmpty { setContentOffset(.zero, animated: false) }
      else { scrollRangeToVisible(reset.range) }
    }
    if let focus {
      pendingFocus = focus
      if !focus && isFirstResponder { resignFirstResponder() }
      requestIfMounted()
    }
    updateSize()
    setNeedsLayout()
  }

  private func requestIfMounted() {
    if pendingFocus && window != nil && isEditable {
      pendingFocus = false
      if !isFirstResponder { _ = becomeFirstResponder() }
    }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    requestIfMounted()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    hint.frame = CGRect(x: 0, y: textContainerInset.top, width: bounds.width, height: ceil(hint.font.lineHeight))
    if lastWidth != bounds.width { updateSize() }
  }

  private func updateSize() {
    hint.isHidden = !text.isEmpty
    guard bounds.width > 0, let style = wire.style else { return }
    lastWidth = bounds.width
    let size = sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
    wire.measure(style.height(size.height))
  }

  private func publish() {
    let marked = markedTextRange.map { range in
      NSRange(location: offset(from: beginningOfDocument, to: range.start),
              length: offset(from: range.start, to: range.end))
    }
    wire.edit(GBSelection(text, selectedRange, marked))
  }

  func textViewDidBeginEditing(_ textView: UITextView) { wire.focus(true) }
  func textViewDidEndEditing(_ textView: UITextView) { publish(); wire.focus(false) }
  func textViewDidChange(_ textView: UITextView) { publish(); updateSize() }
  func textViewDidChangeSelection(_ textView: UITextView) {
    // Selection notifications can precede the matching marked range change.
    guard !selectionScheduled else { return }
    selectionScheduled = true
    DispatchQueue.main.async { [weak self] in
      self?.selectionScheduled = false
      self?.publish()
    }
  }

  override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
    super.setMarkedText(markedText, selectedRange: selectedRange)
    publish()
  }

  override func unmarkText() {
    super.unmarkText()
    publish()
  }

  func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange,
                replacementText replacement: String) -> Bool {
    if replacement == "\n", !insertingLiteral, markedTextRange == nil, wire.style?.send == true {
      publish()
      wire.command("send")
      return false
    }
    return true
  }

  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    guard markedTextRange == nil, let key = presses.first?.key else {
      super.pressesBegan(presses, with: event)
      return
    }
    let mods = key.modifierFlags
    let submit = mods.contains(.command) || mods.contains(.control)
    let shifted = mods.contains(.shift)
    switch key.keyCode {
    case .keyboardReturnOrEnter, .keypadEnter:
      publish()
      if submit && shifted { wire.command("steer") }
      else if !shifted && !mods.contains(.alternate) && (submit || wire.style?.hardwareSend == true) {
        wire.command("send")
      } else {
        insertingLiteral = true
        insertText("\n")
        insertingLiteral = false
      }
    case .keyboardUpArrow where text.isEmpty:
      wire.command("up")
    case .keyboardEscape:
      wire.command("escape")
    default: super.pressesBegan(presses, with: event)
    }
  }

  override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    if action == #selector(paste(_:)), isEditable, UIPasteboard.general.hasImages { return true }
    return super.canPerformAction(action, withSender: sender)
  }

  override func paste(_ sender: Any?) {
    let pb = UIPasteboard.general
    if gbShouldRoutePasteToBinaryAttachment(
      hasFileAttachment: false,
      hasImageAttachment: pb.hasImages,
      hasString: pb.hasStrings,
      hasURL: pb.hasURLs,
      stringPreview: { pb.string }
    ) {
      wire.command("paste")
      return
    }
    insertingLiteral = true
    super.paste(sender)
    insertingLiteral = false
  }

  func erase() {
    pendingFocus = false
    delegate = nil
    if isFirstResponder { resignFirstResponder() }
    unmarkText()
    text = ""
    history.removeAllActions()
    isEditable = false
  }
}

#elseif os(macOS)
private final class GBHint: NSTextField {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class GBTextView: NSTextView {
  weak var wire: GBEditorWire?
  var didEdit: (() -> Void)?
  let history = UndoManager()
  override var undoManager: UndoManager? { history }

  override func becomeFirstResponder() -> Bool {
    let accepted = super.becomeFirstResponder()
    if accepted { wire?.focus(true) }
    return accepted
  }
  override func resignFirstResponder() -> Bool {
    let accepted = super.resignFirstResponder()
    if accepted { didEdit?(); wire?.focus(false) }
    return accepted
  }
  override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    didEdit?()
  }
  override func unmarkText() {
    super.unmarkText()
    didEdit?()
  }

  override func keyDown(with event: NSEvent) {
    guard !hasMarkedText() else { super.keyDown(with: event); return }
    let mods = event.modifierFlags
    switch event.keyCode {
    case 36, 76: // Return and keypad Enter
      didEdit?()
      let submit = mods.contains(.command) || mods.contains(.control)
      if submit && mods.contains(.shift) { wire?.command("steer") }
      else if !mods.contains(.shift) && !mods.contains(.option) &&
                (submit || wire?.style?.hardwareSend == true) { wire?.command("send") }
      else { insertNewlineIgnoringFieldEditor(self) }
    case 126 where string.isEmpty: wire?.command("up")
    case 53: wire?.command("escape")
    default: super.keyDown(with: event)
    }
  }

  override func paste(_ sender: Any?) {
    let pb = NSPasteboard.general
    let hasString = pb.availableType(from: [.string]) != nil
    let hasFile = pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    let hasImage = pb.availableType(from: [.png, .tiff]) != nil
    let hasURL = pb.availableType(from: [.URL]) != nil
    if !hasString || gbShouldRoutePasteToBinaryAttachment(
      hasFileAttachment: hasFile,
      hasImageAttachment: hasImage,
      hasString: hasString,
      hasURL: hasURL,
      stringPreview: { pb.string(forType: .string) }
    ) {
      wire?.command("paste")
    } else {
      super.pasteAsPlainText(sender)
    }
  }
}

private final class GBDesktopEditor: NSScrollView, NSTextViewDelegate, GBEditorEndpoint {
  private let wire: GBEditorWire
  private let editor = GBTextView(frame: .zero)
  private let hint = GBHint(labelWithString: "")
  private var pendingFocus = false
  private var lastWidth: CGFloat = 0
  private var selectionScheduled = false
  private var measureScheduled = false

  init(wire: GBEditorWire) {
    self.wire = wire
    super.init(frame: .zero)
    wire.endpoint = self
    drawsBackground = false
    borderType = .noBorder
    hasVerticalScroller = true
    hasHorizontalScroller = false
    autohidesScrollers = true
    scrollerStyle = .overlay
    editor.isEditable = false
    editor.isSelectable = true
    editor.isRichText = false
    editor.importsGraphics = false
    editor.drawsBackground = false
    editor.allowsUndo = true
    editor.isVerticallyResizable = true
    editor.isHorizontallyResizable = false
    editor.autoresizingMask = .width
    editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    editor.textContainer?.widthTracksTextView = true
    editor.textContainer?.lineFragmentPadding = 0
    editor.delegate = self
    editor.wire = wire
    editor.didEdit = { [weak self] in self?.publish(); self?.updateSize() }
    documentView = editor
    hint.textColor = .placeholderTextColor
    hint.setAccessibilityElement(false)
    hint.lineBreakMode = .byTruncatingTail
    hint.maximumNumberOfLines = 1
    editor.addSubview(hint)
  }
  required init?(coder: NSCoder) { nil }

  func configure(_ style: GBEditorStyle, reset: GBSelection?, focus: Bool?) {
    if editor.isEditable != style.active { editor.isEditable = style.active }
    appearance = NSAppearance(named: style.dark ? .darkAqua : .aqua)
    if editor.font?.pointSize != style.fontSize {
      let f = NSFont.systemFont(ofSize: style.fontSize)
      editor.font = f
      hint.font = f
      let line = editor.layoutManager?.defaultLineHeight(for: f) ?? style.lineHeight
      editor.textContainerInset = NSSize(width: 0, height: max(4, (style.lineHeight + 8 - line) / 2))
    }
    editor.textColor = gbInk(style.foreground)
    editor.insertionPointColor = gbInk(style.accent)
    hint.textColor = style.hint.map(gbInk) ?? .placeholderTextColor
    hint.stringValue = style.placeholder
    editor.setAccessibilityLabel(style.temporary ? "临时消息输入框" : "消息输入框")
    editor.setAccessibilityHelp(style.placeholder)
    if style.temporary {
      editor.isContinuousSpellCheckingEnabled = false
      editor.isAutomaticSpellingCorrectionEnabled = false
      editor.isAutomaticTextReplacementEnabled = false
      editor.isAutomaticTextCompletionEnabled = false
      if #available(macOS 15.0, *) { editor.writingToolsBehavior = .none }
    }
    if let reset {
      editor.unmarkText()
      if !editor.string.utf8.elementsEqual(reset.value.utf8) {
        editor.string = reset.value
        editor.history.removeAllActions()
      }
      editor.setSelectedRange(reset.range)
      editor.scrollRangeToVisible(reset.range)
    }
    if let focus {
      pendingFocus = focus
      if !focus, window?.firstResponder === editor { window?.makeFirstResponder(nil) }
      requestIfMounted()
    }
    updateSize()
    needsLayout = true
  }

  private func requestIfMounted() {
    if pendingFocus, let window, editor.isEditable {
      pendingFocus = false
      if window.firstResponder !== editor { window.makeFirstResponder(editor) }
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    requestIfMounted()
  }

  override func layout() {
    super.layout()
    if lastWidth != contentSize.width {
      scheduleMeasure()
    }
  }

  private func scheduleMeasure() {
    guard !measureScheduled else { return }
    measureScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.measureScheduled = false
      self.updateSize()
    }
  }

  private func updateSize() {
    hint.isHidden = !editor.string.isEmpty
    guard let style = wire.style, contentSize.width > 0,
          let container = editor.textContainer, let layout = editor.layoutManager else { return }
    lastWidth = contentSize.width
    if editor.frame.width != lastWidth {
      editor.setFrameSize(NSSize(width: lastWidth, height: max(editor.frame.height, style.lineHeight + 8)))
    }
    layout.ensureLayout(for: container)
    let used = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
    let inset = editor.textContainerInset.height
    let height = style.height(used + inset * 2)
    hint.frame = NSRect(x: 0, y: inset, width: lastWidth, height: style.lineHeight)
    wire.measure(height)
  }

  private func publish() {
    wire.edit(GBSelection(editor.string, editor.selectedRange(), editor.markedRange()))
  }
  func textDidChange(_ notification: Notification) { publish(); updateSize() }
  func textViewDidChangeSelection(_ notification: Notification) {
    guard !selectionScheduled else { return }
    selectionScheduled = true
    DispatchQueue.main.async { [weak self] in
      self?.selectionScheduled = false
      self?.publish()
    }
  }
  func erase() {
    pendingFocus = false
    measureScheduled = false
    editor.delegate = nil
    editor.didEdit = nil
    if window?.firstResponder === editor { window?.makeFirstResponder(nil) }
    editor.unmarkText()
    editor.string = ""
    editor.history.removeAllActions()
    editor.isEditable = false
    editor.wire = nil
  }
}
#endif
