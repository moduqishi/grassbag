import SwiftUI
#if os(iOS)
import Flutter
import UIKit
#elseif os(macOS)
import FlutterMacOS
import AppKit
#endif

/// Main-thread-safe method channel teardown so deinit on a background queue
/// never trips Flutter's main-thread channel assertion.
func gbClearMethodChannelOnMain(_ channel: FlutterMethodChannel) {
  if Thread.isMainThread {
    channel.setMethodCallHandler(nil)
  } else {
    DispatchQueue.main.async {
      channel.setMethodCallHandler(nil)
    }
  }
}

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
      result(["version": GBFrame.version, "editorVersion": 1, "seedVersion": 1,
              "chromeVersion": 1, "kinds": GBKind.allCases.map { $0.rawValue }])
    }
  }

  deinit {
    gbClearMethodChannelOnMain(probe)
  }

  #if os(iOS)
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let store = GBSurfaceStore(messenger: messenger, id: viewId, initial: args)
    return GBSurfacePlatformView(frame: frame, store: store)
  }
  #elseif os(macOS)
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let store = GBSurfaceStore(messenger: messenger, id: viewId, initial: args)
    let hostingView = NSHostingView(rootView: GBSurfaceRoot(store: store))
    let applyAppearance: (Bool?) -> Void = { [weak hostingView] isDark in
      let update = {
        guard let hostingView else { return }
        if let isDark {
          hostingView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        } else {
          hostingView.appearance = nil
        }
      }
      if Thread.isMainThread {
        update()
      } else {
        DispatchQueue.main.async(execute: update)
      }
    }
    applyAppearance(store.isDarkAppearance)
    store.onAppearanceChange = applyAppearance
    return hostingView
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
  private let store: GBSurfaceStore

  init(frame: CGRect, store: GBSurfaceStore) {
    self.store = store
    host = UIHostingController(rootView: GBSurfaceRoot(store: store))
    super.init(frame: frame)
    backgroundColor = .clear
    isOpaque = false
    host.view.backgroundColor = .clear
    host.view.isOpaque = false
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    clipsToBounds = true
    applyAppearance(store.isDarkAppearance)
    store.onAppearanceChange = { [weak self] isDark in
      self?.applyAppearance(isDark)
    }
  }
  required init?(coder: NSCoder) { nil }

  private func applyAppearance(_ isDark: Bool?) {
    let update = { [weak self] in
      guard let self else { return }
      let style: UIUserInterfaceStyle
      if let isDark {
        style = isDark ? .dark : .light
      } else {
        style = .unspecified
      }
      self.overrideUserInterfaceStyle = style
      self.host.overrideUserInterfaceStyle = style
      self.host.view.overrideUserInterfaceStyle = style
    }
    if Thread.isMainThread {
      update()
    } else {
      DispatchQueue.main.async(execute: update)
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if host.view.superview === self && host.view.frame != bounds {
      host.view.frame = bounds
    }
  }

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
      applyAppearance(store.isDarkAppearance)
    }
  }
}
#endif

private final class GBSurfaceStore: ObservableObject {
  @Published private(set) var frame: GBFrame? {
    didSet {
      onAppearanceChange?(isDarkAppearance)
    }
  }
  var onAppearanceChange: ((Bool?) -> Void)?
  var isDarkAppearance: Bool? {
    guard let frame else { return nil }
    return (frame.style["dark"] as? Bool) == true
  }

  private let channel: FlutterMethodChannel
  private var nextSequence = 0
  private var closed = false

  init(messenger: FlutterBinaryMessenger, id: Int64, initial: Any?) {
    // Validate before the SwiftUI host is constructed, not on a later turn.
    frame = GBFrame(initial, previous: nil)
    channel = FlutterMethodChannel(name: "\(GBSurfaceFactory.name)/\(id)", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self, !self.closed else { result(false); return }
      switch call.method {
      case "confirm":
        guard let seed = self.frame, let stamp = call.arguments as? GBProps else {
          result(false)
          return
        }
        result(stamp["token"] as? Int == seed.token && stamp["revision"] as? Int == seed.revision)
      case "apply":
        guard let incoming = GBFrame(call.arguments, previous: self.frame) else { result(false); return }
        self.frame = incoming
        result(true)
      case "dispose":
        self.closed = true
        self.frame = nil
        gbClearMethodChannelOnMain(self.channel)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit { gbClearMethodChannelOnMain(channel) }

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

private func gbColor(_ value: Any?, fallback: Color) -> Color {
  guard let value = (value as? NSNumber)?.uint32Value else { return fallback }
  return Color(.sRGB,
    red: Double((value >> 16) & 255) / 255,
    green: Double((value >> 8) & 255) / 255,
    blue: Double(value & 255) / 255,
    opacity: Double(value >> 24) / 255)
}

// Keep system defaults for old clients; never derive tint by sampling a
// Flutter texture behind the independently composited UIKit/AppKit view.
private struct GBPalette {
  let ink, secondary, accent, warning, surface, solid: Color
  init(_ style: GBProps = [:], highContrast: Bool = false) {
    ink = highContrast ? .primary : gbColor(style["ink"], fallback: .primary)
    secondary = highContrast ? .primary : gbColor(style["secondary"], fallback: .secondary)
    accent = gbColor(style["accent"], fallback: .accentColor)
    warning = highContrast ? .primary : gbColor(style["warning"], fallback: .orange)
    let paper = style["dark"] as? Bool == true ? Color(white: 0.14) : Color.white
    solid = gbColor(style["solidSurface"], fallback: paper)
    surface = gbColor(style["surface"], fallback: solid)
  }
}

private struct GBPaletteKey: EnvironmentKey {
  static let defaultValue = GBPalette()
}
private extension EnvironmentValues {
  var gbPalette: GBPalette {
    get { self[GBPaletteKey.self] }
    set { self[GBPaletteKey.self] = newValue }
  }
}

#if os(iOS)
private struct GBCompactTitleKey: PreferenceKey {
  static let defaultValue = false
  static func reduce(value: inout Bool, nextValue: () -> Bool) {
    value = value || nextValue()
  }
}

private struct GBChrome: ViewModifier {
  let material: String
  let interactive: Bool
  @Environment(\.gbPalette) private var palette
  @ViewBuilder func body(content: Content) -> some View {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *), material == "liquid" {
      content.glassEffect(.regular.interactive(interactive), in: .capsule)
    } else {
      classic(content)
    }
    #else
    classic(content)
    #endif
  }
  @ViewBuilder private func classic(_ content: Content) -> some View {
    if material == "solid" {
      content.background(palette.solid, in: Capsule())
    } else {
      content.background(.regularMaterial, in: Capsule())
    }
  }
}

// Native scroll content and floating controls share one compositor and
// backdrop. Nothing crosses the channel when the compact title is revealed.
private struct GBPageBar: ViewModifier {
  let root: GBNode
  let store: GBSurfaceStore
  let material: String
  @Environment(\.gbPalette) private var palette
  @State private var compact = false
  @ViewBuilder func body(content: Content) -> some View {
    if root.kind == .page && root.flag("nativeBack") && root.events.contains("press") {
      let title = root.text("barTitle").isEmpty ? (compact ? root.text("navigationTitle") : "") : root.text("barTitle")
      content
        .coordinateSpace(name: "gbNativeScroll")
        .onPreferenceChange(GBCompactTitleKey.self) { compact = $0 }
        .overlay(alignment: .top) {
          ZStack(alignment: .center) {
            if !title.isEmpty {
              Text(title).font(.headline).lineLimit(1).foregroundColor(palette.ink)
                .padding(.horizontal, 18).frame(minHeight: 44)
                .modifier(GBChrome(material: material, interactive: false))
                .padding(.horizontal, 56)
                .accessibilityAddTraits(.isHeader)
            }
            HStack {
              Button { store.send(root, "press") } label: {
                Image(systemName: "chevron.backward")
                  .font(.system(size: 17, weight: .semibold))
                  .foregroundColor(palette.ink)
                  .frame(width: 44, height: 44)
                  .modifier(GBChrome(material: material, interactive: true))
                  .contentShape(Circle())
              }
              .buttonStyle(.plain)
              .accessibilityLabel(Text("返回"))
              .accessibilitySortPriority(1)
              Spacer()
            }
          }
          .padding(.horizontal, 12)
          .padding(.top, CGFloat(max(0, root.number("barTop"))))
        }
    } else { content }
  }
}
#endif

private struct GBSurfaceRoot: View {
  @ObservedObject var store: GBSurfaceStore
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast

  private func inset(_ style: GBProps, _ key: String) -> CGFloat {
    CGFloat((style[key] as? NSNumber)?.doubleValue ?? 0)
  }

  @ViewBuilder var body: some View {
    if let frame = store.frame {
      let style = frame.style
      let highContrast = contrast == .increased || style["solid"] as? Bool == true
      let palette = GBPalette(style, highContrast: highContrast)
      let solid = reduceTransparency || highContrast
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
      #if os(iOS)
      .modifier(GBPageBar(root: frame.tree, store: store, material: material))
      #endif
      .ignoresSafeArea(.container)
      .environment(\.gbPalette, palette)
      .environment(\.colorScheme, isDark ? .dark : .light)
      .tint(palette.accent)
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
  @Environment(\.gbPalette) private var palette
  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: 21, style: .continuous)
    return content.padding(14).frame(maxWidth: .infinity, alignment: .leading)
      .background(material == "solid" ? palette.solid : palette.surface, in: shape)
      .overlay(shape.stroke(palette.ink.opacity(material == "solid" ? 0.17 : 0.05), lineWidth: 0.6)
        .allowsHitTesting(false))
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
  var inSection: Bool = false
  @Environment(\.sizeCategory) private var sizeCategory
  @Environment(\.gbPalette) private var palette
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
    case "warn": return palette.warning
    case "error": return .red
    case "neutral": return palette.ink
    case "muted": return palette.secondary
    default: return palette.accent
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
          Text(node.text("navigationTitle")).font(.largeTitle.bold())
            .foregroundColor(palette.ink).accessibilityAddTraits(.isHeader)
            #if os(iOS)
            .background {
              if node.flag("nativeBack") {
                GeometryReader { geo in
                  Color.clear.preference(key: GBCompactTitleKey.self,
                    value: geo.frame(in: .named("gbNativeScroll")).maxY < CGFloat(node.number("barTop")) + 44)
                }
              }
            }
            #endif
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
      let rows = !node.children.isEmpty && node.children.allSatisfy { $0.kind == .item }
      VStack(alignment: .leading, spacing: 8) {
        if !node.text("header").isEmpty {
          Text(node.text("header")).font(.subheadline.weight(.medium))
            .padding(.leading, 10).foregroundColor(palette.secondary).accessibilityAddTraits(.isHeader)
        }
        VStack(alignment: .leading, spacing: rows ? 8 : 12) {
          ForEach(node.children) { child in
            if rows && child.id != node.children.first?.id { Divider().padding(.leading, 46) }
            GBNodeView(node: child, store: store, material: material, inSection: true)
          }
        }.modifier(GBCard(material: material))
        if !node.text("footer").isEmpty {
          Text(node.text("footer")).font(.footnote).foregroundColor(.secondary)
        }
      }
    case .grid:
      let count = sizeCategory.isAccessibilityCategory ? 1 : (node.props["columns"] as? Int ?? 2)
      let hasOddTrailing = count == 2 && node.children.count > 1 && node.children.count % 2 == 1
      let gridItems = hasOddTrailing ? Array(node.children.dropLast()) : node.children
      VStack(alignment: .leading, spacing: spacing) {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: count), spacing: spacing) {
          ForEach(gridItems) { child in
            GBNodeView(node: child, store: store, material: material)
              .frame(maxWidth: .infinity)
          }
        }
        if hasOddTrailing, let last = node.children.last {
          GBNodeView(node: last, store: store, material: material, inSection: false)
            .frame(maxWidth: .infinity)
        }
      }
    default:
      EmptyView()
    }
  }

  @ViewBuilder private var caption: some View {
    VStack(alignment: .leading, spacing: 3) {
      if !title.isEmpty {
        Text(title).font(node.flag("tile") ? .subheadline.weight(.semibold) : .body)
          .foregroundColor(palette.ink)
          .lineLimit(node.flag("preview") && !sizeCategory.isAccessibilityCategory ? 2 : nil)
      }
      if !subtitle.isEmpty {
        Text(subtitle).font(node.flag("tile") ? .caption : .footnote)
          .foregroundColor(!node.flag("tile") && node.flag("warn") ? palette.warning : palette.secondary)
          .lineLimit(node.flag("preview") && !sizeCategory.isAccessibilityCategory ? 1 : nil)
      }
    }
  }

  private var glyph: some View {
    let tint = gbColor(node.props["iconTint"], fallback: palette.accent)
    let side: CGFloat = node.flag("tile") ? 36 : 34
    return Image(systemName: icon).font(.system(size: 16, weight: .medium))
      .foregroundColor(tint).frame(width: side, height: side)
      .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
      .accessibilityHidden(true)
  }

  @ViewBuilder private var action: some View {
    if node.kind == .item && node.flag("tile") {
      Button {
        store.send(node, "press")
      } label: {
        VStack(alignment: .leading, spacing: 6) {
          HStack(alignment: .top, spacing: 5) {
            if !icon.isEmpty { glyph }
            Spacer(minLength: 0)
            if !node.text("badge").isEmpty {
              let tint = gbColor(node.props["badgeTint"], fallback: node.flag("warn") ? palette.warning : palette.secondary)
              Text(node.text("badge")).font(.caption2.weight(.semibold))
                .foregroundColor(tint)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(gbColor(node.props["badgeFill"], fallback: tint.opacity(0.12)), in: Capsule())
            }
          }
          Spacer(minLength: 0)
          caption
        }.frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
         .modifier(GBCard(material: material))
         .contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(!node.events.contains("press"))
    } else if node.kind == .item {
      let rowButton = Button {
        store.send(node, "press")
      } label: {
        HStack(spacing: 12) {
          if !icon.isEmpty { glyph }
          caption
          Spacer(minLength: 4)
          Image(systemName: node.flag("selected") ? "checkmark" : "chevron.forward")
            .font(.caption.bold()).foregroundColor(node.flag("selected") ? palette.accent : palette.secondary)
            .accessibilityHidden(true)
        }.frame(minHeight: 44).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(node.flag("selected") ? .isSelected : [])
      .disabled(!node.events.contains("press"))
      if inSection {
        rowButton
      } else {
        rowButton.modifier(GBCard(material: material))
      }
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
      #if os(iOS)
      .controlSize(.large)
      #endif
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
              .textFieldStyle(.roundedBorder)
          } else if node.kind == .search {
            HStack {
              Image(systemName: "magnifyingglass").foregroundColor(.secondary)
              TextField(placeholder, text: input, prompt: Text(placeholder).foregroundColor(palette.secondary))
                .textFieldStyle(.plain).submitLabel(.search)
              if !input.wrappedValue.isEmpty {
                Button { change("") } label: { Image(systemName: "xmark.circle.fill") }
                  .buttonStyle(.plain).accessibilityLabel(Text("清除搜索"))
              }
            }.modifier(GBCard(material: material))
          } else {
            TextField(placeholder, text: input)
              .textFieldStyle(.roundedBorder)
          }
        }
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
      if node.flag("groupTitle") {
        Text(title).font(.subheadline.weight(.semibold)).foregroundColor(palette.secondary)
          .padding(.leading, 10).padding(.top, 4).accessibilityAddTraits(.isHeader)
      } else {
        Text(title).font(node.flag("bold") ? font.bold() : font)
          .foregroundColor(node.text("foregroundStyle") == "secondary" ? palette.secondary :
            (node.text("tone").isEmpty ? palette.ink : tone))
      }
    case .progress:
      if let progress = node.clampedProgress() {
        ProgressView(title, value: progress, total: 1.0).tint(tone)
      } else {
        ProgressView(title).tint(tone)
      }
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
