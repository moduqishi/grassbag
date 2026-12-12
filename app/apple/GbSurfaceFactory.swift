import SwiftUI
#if os(iOS)
import Flutter
import UIKit
#elseif os(macOS)
import FlutterMacOS
import AppKit
#endif

/// One shared SwiftUI hierarchy, hosted by UIKit or AppKit. Controls, focus,
/// scrolling, selection, accessibility and animations stay on the Apple side.
final class GBSurfaceFactory: NSObject, FlutterPlatformViewFactory {
  static let name = "dev.grassbag/surfaces/v1"
  private let messenger: FlutterBinaryMessenger
  private let probe: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    self.probe = FlutterMethodChannel(name: Self.name, binaryMessenger: messenger)
    super.init()
    probe.setMethodCallHandler { call, result in
      guard call.method == "capabilities" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(["version": GBFrame.version, "editorVersion": 1, "kinds": GBKind.allCases.map { $0.rawValue }])
    }
  }

  #if os(iOS)
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let store = GBSurfaceStore(messenger: messenger, id: viewId)
    return GBSurfacePlatformView(frame: frame, store: store)
  }
  #elseif os(macOS)
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let store = GBSurfaceStore(messenger: messenger, id: viewId)
    return NSHostingView(rootView: GBSurfaceRoot(store: store))
  }
  #endif
}

#if os(iOS)
private final class GBSurfacePlatformView: NSObject, FlutterPlatformView {
  private let container: GBSurfaceContainer
  init(frame: CGRect, store: GBSurfaceStore) {
    self.container = GBSurfaceContainer(frame: frame, store: store)
    super.init()
  }
  func view() -> UIView { container }
}

private final class GBSurfaceContainer: UIView {
  private let host: UIHostingController<GBSurfaceRoot>
  init(frame: CGRect, store: GBSurfaceStore) {
    host = UIHostingController(rootView: GBSurfaceRoot(store: store))
    super.init(frame: frame)
    host.view.backgroundColor = .clear
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    clipsToBounds = true
  }
  required init?(coder: NSCoder) { nil }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    var current: UIResponder? = self
    while let responder = current, !(responder is UIViewController) { current = responder.next }
    let parent = window == nil ? nil : current as? UIViewController
    guard host.parent !== parent || (window != nil && host.view.superview == nil) else { return }
    if host.parent != nil {
      host.willMove(toParent: nil)
      host.view.removeFromSuperview()
      host.removeFromParent()
    }
    if window != nil {
      parent?.addChild(host)
      host.view.frame = bounds
      addSubview(host.view)
      if let parent = parent { host.didMove(toParent: parent) }
    }
  }
}
#endif

private final class GBSurfaceStore: ObservableObject {
  @Published private(set) var frame: GBFrame?
  private let channel: FlutterMethodChannel
  private var nextSequence = 0
  private var closed = false

  init(messenger: FlutterBinaryMessenger, id: Int64) {
    channel = FlutterMethodChannel(name: "\(GBSurfaceFactory.name)/\(id)", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self, !self.closed else { result(false); return }
      switch call.method {
      case "apply":
        guard let incoming = GBFrame(call.arguments, previous: self.frame) else { result(false); return }
        self.frame = incoming
        result(true)
      case "dispose":
        self.closed = true
        self.frame = nil
        self.channel.setMethodCallHandler(nil)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit { channel.setMethodCallHandler(nil) }

  @discardableResult
  func send(_ node: GBNode, _ event: String, value: Any? = nil,
            completion: ((Int, Bool) -> Void)? = nil) -> Int {
    guard !closed, let frame = frame, node.events.contains(event), !node.flag("disabled") else { return 0 }
    nextSequence += 1
    let sequence = nextSequence
    let payload: GBProps = [
      "version": GBFrame.version, "token": frame.token, "revision": frame.revision,
      "seq": sequence, "id": node.id, "event": event, "value": value ?? NSNull(),
    ]
    channel.invokeMethod("event", arguments: payload) { result in
      completion?(sequence, (result as? Bool) == true)
    }
    return sequence
  }
}

private struct GBSurfaceRoot: View {
  @ObservedObject var store: GBSurfaceStore
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast

  private func inset(_ style: GBProps, _ key: String) -> CGFloat {
    CGFloat((style[key] as? NSNumber)?.doubleValue ?? 0)
  }

  private func tint(_ style: GBProps) -> Color {
    let value = (style["accent"] as? NSNumber)?.uint32Value ?? 0xff007aff
    return Color(.sRGB,
      red: Double((value >> 16) & 255) / 255,
      green: Double((value >> 8) & 255) / 255,
      blue: Double(value & 255) / 255)
  }

  @ViewBuilder var body: some View {
    if let frame = store.frame {
      let style = frame.style
      let solid = reduceTransparency || contrast == .increased || style["solid"] as? Bool == true
      let material = solid ? "solid" : (style["material"] as? String ?? "frosted")
      let isDark = style["dark"] as? Bool == true
      let padding = EdgeInsets(top: inset(style, "top"), leading: inset(style, "left"),
                               bottom: inset(style, "bottom"), trailing: inset(style, "right"))
      ScrollView {
        GBNodeView(node: frame.tree, store: store, material: material)
          .frame(maxWidth: 760, alignment: .leading)
          .frame(maxWidth: .infinity)
          .padding(padding)
      }
      .modifier(GBScrollBehavior())
      .modifier(GBRefreshBehavior(store: store, root: frame.tree))
      .ignoresSafeArea(.container)
      .environment(\.colorScheme, isDark ? .dark : .light)
      .tint(tint(style))
    }
  }
}

// Native refresh is optional; the existing header button is available on
// every supported OS. The page's real loading state drives the busy message.
private struct GBRefreshBehavior: ViewModifier {
  let store: GBSurfaceStore
  let root: GBNode
  @ViewBuilder func body(content: Content) -> some View {
    if root.events.contains("refresh") {
      content.refreshable {
        await MainActor.run { _ = store.send(root, "refresh") }
      }
    } else {
      content
    }
  }
}

private struct GBScrollBehavior: ViewModifier {
  @ViewBuilder func body(content: Content) -> some View {
    #if os(iOS)
    if #available(iOS 16.0, *) {
      content.scrollDismissesKeyboard(.interactively)
    } else {
      content
    }
    #else
    content
    #endif
  }
}

/// Content cards stay on the content layer. Liquid Glass is reserved for
/// interactive controls; do not stack translucent chrome on every row.
private struct GBCard: ViewModifier {
  let material: String
  @Environment(\.colorScheme) private var scheme
  @ViewBuilder func body(content: Content) -> some View {
    let surface = content.padding(14).frame(maxWidth: .infinity, alignment: .leading)
    let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
    if material == "solid" {
      surface.background(scheme == .dark ? Color(white: 0.14) : Color.white, in: shape)
    } else {
      surface.background(.regularMaterial, in: shape)
    }
  }
}

private struct GBActionStyle: ViewModifier {
  let prominent: Bool
  let material: String
  @ViewBuilder func body(content: Content) -> some View {
    #if compiler(>=6.2)
    if #available(iOS 26.0, macOS 26.0, *), material == "liquid" {
      if prominent {
        content.buttonStyle(.glassProminent)
      } else {
        content.buttonStyle(.glass)
      }
    } else {
      classic(content)
    }
    #else
    classic(content)
    #endif
  }
  @ViewBuilder private func classic(_ content: Content) -> some View {
    if prominent {
      content.buttonStyle(.borderedProminent)
    } else {
      content.buttonStyle(.bordered)
    }
  }
}

private struct GBNodeView: View {
  let node: GBNode
  let store: GBSurfaceStore
  let material: String
  @Environment(\.sizeCategory) private var sizeCategory
  // Keep immediate native control feedback and IME editing state while Dart
  // is evaluating hooks. Stable ForEach IDs preserve the focused field.
  @State private var local: Any?
  @State private var localSequence = 0

  private var title: String { node.text("title") }
  private var subtitle: String { node.text("subtitle") }
  private var icon: String { node.text("icon") }
  private var tone: Color {
    switch node.text("tone") {
    case "ok": return .green
    case "warn": return .orange
    case "error": return .red
    case "neutral": return .primary
    case "muted": return .secondary
    default: return .accentColor
    }
  }

  private var current: Any? {
    if localSequence > (store.frame?.ack ?? 0), let value = local { return value }
    return node.props["value"]
  }
  private func change(_ value: Any) {
    local = value
    localSequence = store.send(node, "change", value: value) { seq, accepted in
      if seq == localSequence && !accepted { local = nil }
    }
  }
  private var number: Binding<Double> {
    Binding(get: { (current as? NSNumber)?.doubleValue ?? 0 }, set: { change($0) })
  }
  private var input: Binding<String> {
    Binding(get: { current as? String ?? "" }, set: { change($0) })
  }
  private var choice: Binding<Int> {
    Binding(get: { (current as? NSNumber)?.intValue ?? 0 }, set: { change($0) })
  }
  private var toggle: Binding<Bool> {
    Binding(get: { current as? Bool ?? false }, set: { change($0) })
  }

  @ViewBuilder var body: some View {
    let element = content.disabled(node.flag("disabled"))
    if !node.text("accessibilityLabel").isEmpty {
      element.accessibilityLabel(Text(node.text("accessibilityLabel")))
    } else {
      element
    }
  }

  @ViewBuilder private var content: some View {
    switch node.kind {
    case .page, .column, .row, .section, .grid:
      layout
    case .item, .button:
      action
    case .field, .secureField, .search, .slider, .stepper, .toggle, .picker:
      control.disabled(!node.events.contains("change"))
        .onChange(of: store.frame?.ack ?? 0) { ack in
          if local != nil && ack >= localSequence { local = nil }
        }
    default:
      readout
    }
  }

  private var children: some View {
    ForEach(node.children) { child in
      GBNodeView(node: child, store: store, material: material)
        .frame(maxWidth: child.number("flex") > 0 ? .infinity : nil)
    }
  }

  @ViewBuilder private var layout: some View {
    let spacing = CGFloat(node.number("spacing", 12))
    let alignment = node.text("alignment")
    let horizontal: HorizontalAlignment = alignment == "center" ? .center : alignment == "trailing" ? .trailing : .leading
    switch node.kind {
    case .page, .column:
      VStack(alignment: horizontal, spacing: spacing) {
        if !node.text("navigationTitle").isEmpty {
          Text(node.text("navigationTitle")).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
        }
        children
      }.frame(maxWidth: .infinity, alignment: horizontal == .center ? .center : horizontal == .trailing ? .trailing : .leading)
    case .row:
      if sizeCategory.isAccessibilityCategory {
        VStack(alignment: .leading, spacing: spacing) { children }
      } else {
        HStack(alignment: alignment == "top" ? .top : alignment == "bottom" ? .bottom : .center,
               spacing: spacing) { children }
      }
    case .section:
      VStack(alignment: .leading, spacing: 8) {
        if !node.text("header").isEmpty {
          Text(node.text("header")).font(.subheadline.weight(.medium))
            .foregroundColor(.secondary).accessibilityAddTraits(.isHeader)
        }
        VStack(alignment: .leading, spacing: 10) {
          ForEach(node.children) { child in
            if child.id != node.children.first?.id { Divider() }
            GBNodeView(node: child, store: store, material: material)
          }
        }.modifier(GBCard(material: material))
        if !node.text("footer").isEmpty {
          Text(node.text("footer")).font(.footnote).foregroundColor(.secondary)
        }
      }
    case .grid:
      let count = sizeCategory.isAccessibilityCategory ? 1 : (node.props["columns"] as? Int ?? 2)
      LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: count), spacing: spacing) { children }
    default:
      EmptyView()
    }
  }

  @ViewBuilder private var caption: some View {
    VStack(alignment: .leading, spacing: 3) {
      if !title.isEmpty {
        Text(title).font(.body).lineLimit(node.flag("preview") && !sizeCategory.isAccessibilityCategory ? 2 : nil)
      }
      if !subtitle.isEmpty {
        Text(subtitle).font(.caption).foregroundColor(node.flag("warn") ? .orange : .secondary)
          .lineLimit(node.flag("preview") && !sizeCategory.isAccessibilityCategory ? 1 : nil)
      }
    }
  }

  @ViewBuilder private var action: some View {
    if node.kind == .item && node.flag("tile") {
      Button {
        store.send(node, "press")
      } label: {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Image(systemName: icon).font(.title3).foregroundColor(.accentColor)
            Spacer()
            if !node.text("badge").isEmpty {
              Text(node.text("badge")).font(.caption.weight(.medium))
                .foregroundColor(node.flag("warn") ? .orange : .secondary)
            }
          }
          caption
        }.frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
         .modifier(GBCard(material: material))
         .contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(!node.events.contains("press"))
    } else if node.kind == .item {
      Button {
        store.send(node, "press")
      } label: {
        HStack(spacing: 12) {
          if !icon.isEmpty { Image(systemName: icon).frame(width: 24).foregroundColor(.accentColor) }
          caption
          Spacer(minLength: 4)
          Image(systemName: node.flag("selected") ? "checkmark" : "chevron.right")
            .font(.caption.bold()).foregroundColor(node.flag("selected") ? .accentColor : .secondary)
        }.frame(minHeight: 32).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(node.flag("selected") ? .isSelected : [])
      .disabled(!node.events.contains("press"))
    } else {
      let prominent = node.text("buttonStyle") == "borderedProminent" || node.text("buttonStyle") == "primary"
      let role: ButtonRole? = node.text("role") == "destructive" ? .destructive : nil
      Button(role: role) {
        store.send(node, "press")
      } label: {
        Group {
          if !icon.isEmpty { Label(title, systemImage: icon) } else { Text(title) }
        }.frame(maxWidth: node.flag("fullWidth") ? .infinity : nil)
      }
      .modifier(GBActionStyle(prominent: prominent, material: material))
      .disabled(!node.events.contains("press"))
    }
  }

  @ViewBuilder private var control: some View {
    switch node.kind {
    case .toggle:
      Toggle(isOn: toggle) { caption }.toggleStyle(.switch)
    case .stepper, .slider:
      let limits = node.number("min")...node.number("max")
      let stride = node.number("step", 1)
      let value = number.wrappedValue
      let label = "\(title)  \(value.formatted())\(node.text("unit"))"
      if node.kind == .stepper {
        Stepper(label, value: number, in: limits, step: stride)
      } else {
        VStack(alignment: .leading) {
          if !title.isEmpty { Text(label).font(.subheadline).monospacedDigit() }
          if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundColor(.secondary) }
          if node.props["step"] != nil {
            Slider(value: number, in: limits, step: stride) { Text(title) }.labelsHidden()
          } else {
            Slider(value: number, in: limits) { Text(title) }.labelsHidden()
          }
        }
      }
    case .picker:
      let options = node.props["options"] as? [String] ?? []
      let picker = Picker(title, selection: choice) {
        ForEach(options.indices, id: \.self) { i in Text(options[i]).tag(i) }
      }
      VStack(alignment: .leading, spacing: 6) {
        if !title.isEmpty || !subtitle.isEmpty { caption }
        if node.text("pickerStyle") == "segmented" && !sizeCategory.isAccessibilityCategory {
          picker.pickerStyle(.segmented).labelsHidden()
        } else {
          picker.pickerStyle(.menu).labelsHidden()
        }
      }
    case .field, .secureField, .search:
      VStack(alignment: .leading, spacing: 4) {
        if !title.isEmpty || !subtitle.isEmpty { caption }
        let placeholder = node.text("placeholder").isEmpty ? title : node.text("placeholder")
        Group {
          if node.kind == .secureField {
            SecureField(placeholder, text: input)
          } else if node.kind == .search {
            HStack {
              Image(systemName: "magnifyingglass").foregroundColor(.secondary)
              TextField(placeholder, text: input).textFieldStyle(.plain)
              if !input.wrappedValue.isEmpty {
                Button { change("") } label: { Image(systemName: "xmark.circle.fill") }
                  .buttonStyle(.plain).accessibilityLabel(Text("清除搜索"))
              }
            }.modifier(GBCard(material: material))
          } else {
            TextField(placeholder, text: input)
          }
        }.textFieldStyle(.roundedBorder)
         .onSubmit { store.send(node, "submit", value: input.wrappedValue) }
      }
    default:
      EmptyView()
    }
  }

  private var font: Font {
    switch node.text("font") {
    case "largeTitle": return .largeTitle
    case "title": return .title
    case "title2": return .title2
    case "title3": return .title3
    case "headline": return .headline
    case "subheadline": return .subheadline
    case "caption": return .caption
    case "caption2": return .caption2
    case "footnote": return .footnote
    case "callout": return .callout
    case "mono": return .system(.callout, design: .monospaced)
    default: return .body
    }
  }

  @ViewBuilder private var readout: some View {
    switch node.kind {
    case .hero, .metric:
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          if !icon.isEmpty { Image(systemName: icon).foregroundColor(tone) }
          Text(title).font(node.kind == .hero ? .headline : .subheadline)
          if !node.text("badge").isEmpty {
            Spacer()
            Text(node.text("badge")).font(.caption.bold()).foregroundColor(tone)
          }
        }
        if !subtitle.isEmpty { Text(subtitle).font(.subheadline).foregroundColor(.secondary) }
        if !node.text("value").isEmpty { Text(node.text("value")).font(.title2.bold()).foregroundColor(tone) }
        if !node.text("delta").isEmpty { Text(node.text("delta")).font(.caption).foregroundColor(.secondary) }
      }.modifier(GBCard(material: material))
    case .symbol:
      Image(systemName: icon)
    case .label:
      Label(title, systemImage: icon)
    case .text:
      Text(title).font(node.flag("bold") ? font.bold() : font)
        .foregroundColor(node.text("foregroundStyle") == "secondary" ? .secondary : (node.text("tone").isEmpty ? .primary : tone))
    case .progress:
      if node.props["value"] != nil { ProgressView(title, value: node.number("value")).tint(tone) }
      else { ProgressView(title).tint(tone) }
    case .spacer:
      Spacer(minLength: 0)
    case .divider:
      Divider()
    case .code:
      VStack(alignment: .leading) {
        if !node.text("language").isEmpty { Text(node.text("language")).font(.caption).foregroundColor(.secondary) }
        ScrollView(.horizontal) {
          Text(verbatim: node.text("code")).font(.system(.body, design: .monospaced)).textSelection(.enabled)
        }
      }.modifier(GBCard(material: material))
    default:
      EmptyView()
    }
  }
}
