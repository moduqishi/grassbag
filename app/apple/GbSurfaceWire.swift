import Foundation

// Foundation-only wire model shared by iOS, iPadOS and macOS. No scripting
// source, object handles or method names are evaluated by the Apple runner.
enum GBKind: String, CaseIterable {
  case page, column, row, section, grid, hero, metric, text, label, symbol
  case button, toggle, slider, stepper, field, secureField, search, progress
  case spacer, divider, item, picker, code
}

typealias GBProps = [String: Any]

struct GBNode: Identifiable {
  let id: String
  let kind: GBKind
  let events: Set<String>
  var props: GBProps
  var children: [GBNode]

  init?(_ source: GBProps, depth: Int, ids: inout Set<String>) {
    guard depth <= 32, ids.count < 512,
          let id = source["id"] as? String, !id.isEmpty, id.utf16.count <= 768,
          ids.insert(id).inserted,
          let name = source["kind"] as? String, let kind = GBKind(rawValue: name),
          let events = source["events"] as? [String],
          Set(events).isSubset(of: ["change", "press", "submit", "refresh"]),
          !events.contains("refresh") || kind == .page,
          let props = source["props"] as? GBProps,
          let nodes = source["children"] as? [GBProps] else { return nil }
    self.id = id
    self.kind = kind
    self.events = Set(events)
    self.props = props
    self.children = []
    guard isValid else { return nil }
    for source in nodes {
      guard let child = GBNode(source, depth: depth + 1, ids: &ids) else { return nil }
      children.append(child)
    }
  }

  func text(_ key: String) -> String { props[key] as? String ?? "" }
  func flag(_ key: String) -> Bool { props[key] as? Bool ?? false }
  func number(_ key: String, _ otherwise: Double = 0) -> Double {
    guard let num = props[key] as? NSNumber,
          CFGetTypeID(num) != CFBooleanGetTypeID(),
          num.doubleValue.isFinite else { return otherwise }
    return num.doubleValue
  }
  func clampedProgress(_ key: String = "value") -> Double? {
    guard let num = props[key] as? NSNumber,
          CFGetTypeID(num) != CFBooleanGetTypeID(),
          num.doubleValue.isFinite else { return nil }
    return min(max(num.doubleValue, 0.0), 1.0)
  }

  private var isValid: Bool {
    switch kind {
    case .slider, .stepper:
      let lo = number("min", .nan), hi = number("max", .nan)
      let v = number("value", .nan), step = number("step", .nan)
      return lo < hi && (hi - lo).isFinite && lo <= v && v <= hi &&
        ((kind == .slider && props["step"] == nil) ||
          (step > 0 && step <= hi - lo && (hi - lo) / step <= 1_000_000))
    case .picker:
      guard let choices = props["options"] as? [String], let value = props["value"] as? Int else { return false }
      return choices.count <= 128 && choices.indices.contains(value)
    case .grid:
      guard let columns = props["columns"] as? Int else { return false }
      return (1...6).contains(columns)
    default:
      return true
    }
  }

  mutating func apply(_ updates: inout [String: GBProps]) -> Bool {
    if let change = updates.removeValue(forKey: id) {
      props = change
      if !isValid { return false }
    }
    if updates.isEmpty { return true }
    for i in children.indices {
      if !children[i].apply(&updates) { return false }
      if updates.isEmpty { break }
    }
    return true
  }
}

struct GBFrame {
  static let version = 1
  let token: Int
  let revision: Int
  let ack: Int
  let style: GBProps
  let tree: GBNode

  /// Patches are adjacent, snapshots may coalesce multiple revisions.
  /// A failed frame never mutates the last good tree.
  init?(_ message: Any?, previous: GBFrame?) {
    guard let wire = message as? GBProps,
          wire["version"] as? Int == Self.version,
          let token = wire["token"] as? Int,
          let revision = wire["revision"] as? Int,
          let ack = wire["ack"] as? Int, ack >= 0,
          let style = wire["style"] as? GBProps,
          revision > (previous?.revision ?? 0) else { return nil }
    if let before = previous {
      guard before.token == token, ack >= before.ack else { return nil }
    }
    self.token = token
    self.revision = revision
    self.ack = ack
    self.style = style
    if let data = wire["tree"] as? GBProps {
      var ids = Set<String>()
      guard let root = GBNode(data, depth: 0, ids: &ids) else { return nil }
      tree = root
    } else {
      guard let previous = previous, revision == previous.revision + 1,
            var updates = wire["props"] as? [String: GBProps] else { return nil }
      var root = previous.tree
      guard root.apply(&updates), updates.isEmpty else { return nil }
      tree = root
    }
  }
}
