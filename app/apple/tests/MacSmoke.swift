import AppKit
import FlutterMacOS
import Foundation

// Exercise the real codec, factory and SwiftUI host without starting GrassBag,
// opening a window, talking to a model or reading an account.
private final class TestMessenger: NSObject, FlutterBinaryMessenger {
  var handlers: [String: FlutterBinaryMessageHandler] = [:]
  private var connection: FlutterBinaryMessengerConnection = 0
  private var connections: [String: FlutterBinaryMessengerConnection] = [:]
  private let codec = FlutterStandardMethodCodec.sharedInstance()

  var events: [GBProps] = []
  func send(onChannel channel: String, message: Data?) {
    guard channel.hasPrefix(GBComposerFactory.name), let message else { return }
    let call = codec.decodeMethodCall(message)
    if let event = call.arguments as? GBProps { events.append(event) }
  }
  func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply?) {
    send(onChannel: channel, message: message)
    callback?(codec.encodeSuccessEnvelope(true))
  }
  func setMessageHandlerOnChannel(_ channel: String,
      binaryMessageHandler handler: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection {
    handlers[channel] = handler
    connection += 1
    connections[channel] = connection
    return connection
  }
  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {
    guard let channel = connections.first(where: { $0.value == connection })?.key else { return }
    connections.removeValue(forKey: channel)
    handlers.removeValue(forKey: channel)
  }
  func call(_ channel: String, _ method: String, _ payload: GBProps = [:]) -> Any? {
    let call = FlutterMethodCall(methodName: method, arguments: payload)
    var response: Any?
    handlers[channel]?(codec.encode(call)) { result in
      if let result = result { response = self.codec.decodeEnvelope(result) }
    }
    return response
  }
}

@main
private enum GBSurfaceSmoke {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let messenger = TestMessenger()
    let factory = GBSurfaceFactory(messenger: messenger)
    let name = GBSurfaceFactory.name
    let caps = messenger.call(name, "capabilities") as? GBProps
    precondition(caps?["version"] as? Int == GBFrame.version)
    let channel = name + "/42"
    let view = factory.create(withViewIdentifier: 42, arguments: nil)
    view.frame = NSRect(x: 0, y: 0, width: 390, height: 844)
    func node(_ kind: String, _ props: GBProps) -> GBProps {
      ["id": kind, "kind": kind, "events": ["change"], "children": [], "props": props]
    }
    let controls = [
      node("search", ["value": "", "placeholder": "搜索"]),
      node("toggle", ["value": true, "title": "高性能"]),
      node("slider", ["value": 0.4, "min": 0.0, "max": 1.0, "title": "强度"]),
      node("stepper", ["value": 2, "min": 0, "max": 10, "step": 1, "title": "计数"]),
      node("picker", ["title": "生成中发送方式", "subtitle": "排队发送", "value": 1,
                        "options": ["排队", "插话"], "pickerStyle": "segmented"]),
      node("field", ["value": "中文", "title": "名称", "subtitle": "仅本机编辑"]),
      node("text", ["title": "保存配置", "tone": "warn", "font": "mono"]),
    ]
    let page: GBProps = ["id": "root", "kind": "page", "events": ["refresh"],
                         "props": ["navigationTitle": "GrassBag"], "children": controls]
    let frame: GBProps = ["version": 1, "token": 4, "revision": 1, "ack": 0, "tree": page,
                          "style": ["material": "liquid", "dark": false]]
    precondition(messenger.call(channel, "apply", frame) as? Bool == true)
    view.layoutSubtreeIfNeeded()
    let patch: GBProps = ["version": 1, "token": 4, "revision": 2, "ack": 1,
                          "props": ["toggle": ["value": false, "title": "节能"]],
                          "style": ["material": "solid", "dark": true]]
    precondition(messenger.call(channel, "apply", patch) as? Bool == true)
    precondition(messenger.call(channel, "apply", patch) as? Bool == false)
    view.layoutSubtreeIfNeeded()
    precondition(view.fittingSize.width.isFinite && view.fittingSize.height.isFinite)
    _ = messenger.call(channel, "dispose")
    precondition(messenger.handlers[channel] == nil)
    print("AppKit SwiftUI host: codec + mount + 7 elements + patch + stale rejection + disposal passed")

    precondition(caps?["seedVersion"] as? Int == 1)
    let seeded = factory.create(withViewIdentifier: 84, arguments: frame)
    let seededChannel = name + "/84"
    seeded.frame = NSRect(x: 0, y: 0, width: 390, height: 844)
    seeded.layoutSubtreeIfNeeded()
    precondition(messenger.call(seededChannel, "confirm", ["token": 4, "revision": 1]) as? Bool == true)
    precondition(messenger.call(seededChannel, "confirm", ["token": 5, "revision": 1]) as? Bool == false)
    precondition(messenger.call(seededChannel, "apply", patch) as? Bool == true)
    precondition(messenger.call(seededChannel, "confirm", ["token": 4, "revision": 1]) as? Bool == false)
    _ = messenger.call(seededChannel, "dispose")
    precondition(messenger.handlers[seededChannel] == nil)
    print("AppKit seeded mount: initial frame + stamp + incremental update + disposal passed")

    precondition(caps?["editorVersion"] as? Int == 1)
    let editorFactory = GBComposerFactory(messenger: messenger)
    let editorChannel = GBComposerFactory.name + "/43"
    let scroll = editorFactory.create(withViewIdentifier: 43, arguments: nil) as! NSScrollView
    scroll.frame = NSRect(x: 0, y: 0, width: 330, height: 40)
    let text = scroll.documentView as! NSTextView
    let style: GBProps = [
      "placeholder": "发消息", "lines": 6, "private": true, "send": true,
      "hardwareSend": true, "dark": false, "active": true, "font": 15.0,
      "textColor": 0xff101010, "accent": 0xff0044ff, "hintColor": 0xff3a4f61,
    ]
    var compose: GBProps = ["version": 1, "token": 11, "epoch": 1, "style": style,
                            "text": "你🍰", "start": 3, "end": 3, "focus": false]
    precondition(messenger.call(editorChannel, "apply", compose) as? Bool == true)
    scroll.layoutSubtreeIfNeeded()
    precondition(text.string == "你🍰" && text.selectedRange().location == 3)
    precondition(!text.isRichText && !text.isAutomaticTextReplacementEnabled)
    let hint = text.subviews.compactMap { $0 as? NSTextField }.first
    let red = hint?.textColor?.usingColorSpace(.sRGB)?.redComponent ?? 0
    precondition(abs(red - CGFloat(0x3a) / 255) < 0.002)
    precondition(messenger.events.contains { $0["kind"] as? String == "height" })
    text.setMarkedText("hao", selectedRange: NSRange(location: 3, length: 0),
                       replacementRange: NSRange(location: 3, length: 0))
    precondition(text.hasMarkedText() && text.markedRange().location == 3)
    precondition(messenger.events.contains { $0["mark"] as? Int == 3 && $0["limit"] as? Int == 6 })
    let update: GBProps = ["version": 1, "token": 11, "epoch": 1, "style": style]
    precondition(messenger.call(editorChannel, "apply", update) as? Bool == true)
    precondition(text.hasMarkedText())
    text.insertText("好", replacementRange: text.markedRange())
    precondition(text.string == "你🍰好")
    compose["epoch"] = 2
    compose["start"] = 2
    precondition(messenger.call(editorChannel, "apply", compose) as? Bool == false)
    compose["text"] = ""
    compose["start"] = 0
    compose["end"] = 0
    precondition(messenger.call(editorChannel, "apply", compose) as? Bool == true)
    precondition(text.string.isEmpty && !text.hasMarkedText())
    precondition(messenger.call(editorChannel, "apply", update) as? Bool == false)
    text.string = "临时草稿"
    _ = messenger.call(editorChannel, "dispose")
    precondition(text.string.isEmpty && !text.isEditable && text.undoManager?.canUndo != true)
    precondition(messenger.handlers[editorChannel] == nil)
    print("AppKit editor: actual NSTextView + UTF16 + marked edit + commit + reset + cleanup passed")
  }
}
