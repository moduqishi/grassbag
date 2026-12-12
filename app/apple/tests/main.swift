// Run without a simulator: xcrun swiftc apple/GbSurfaceWire.swift
// apple/tests/main.swift -o /tmp/gb-surface && /tmp/gb-surface
import Foundation

let props: GBProps = ["value": 3, "step": 1, "min": 0, "max": 99]
let stepper: GBProps = [
  "kind": "stepper", "id": "value", "events": ["change"], "props": props, "children": [],
]
let page: GBProps = [
  "kind": "page", "id": "root", "events": [], "props": GBProps(), "children": [stepper],
]
let packet: GBProps = [
  "version": 1, "token": 17, "revision": 1, "style": ["dark": true], "ack": 0, "tree": page,
]
let encoded = try JSONSerialization.data(withJSONObject: packet)
let wire = try JSONSerialization.jsonObject(with: encoded)
guard let first = GBFrame(wire, previous: nil) else { fatalError("snapshot rejected") }
var delta: GBProps = [
  "version": 1, "token": 17, "revision": 2, "style": ["dark": false], "ack": 1,
  "props": ["value": ["value": 4, "step": 1, "min": 0, "max": 99]],
]
guard let second = GBFrame(delta, previous: first) else { fatalError("adjacent patch rejected") }
precondition(first.tree.children[0].number("value") == 3)
precondition(second.tree.children[0].number("value") == 4)
precondition(GBFrame(delta, previous: second) == nil)
for bad in [
  ["version": 2], ["token": 2], ["revision": 5], ["ack": -1],
  ["props": ["missing": props]],
  ["props": ["value": ["value": 6, "step": 0, "min": 0, "max": 4]]],
  ["tree": page.merging(["children": [stepper, stepper]]) { _, new in new }],
  ["tree": stepper.merging(["kind": "Unsupported"]) { _, new in new }],
] as [GBProps] {
  let changed = delta.merging(bad) { _, new in new }
  precondition(GBFrame(changed, previous: first) == nil)
}
print("Swift wire: version, identity, ordering, bounds and atomic patches passed")
