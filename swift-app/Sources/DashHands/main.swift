// Dash Hands for macOS: the one process in Dash that clicks and types.
//
// Speaks JSON lines on stdin/stdout, {"ev":"ready"} first. Started only when Hands is enabled and
// macOS has granted Dash Accessibility permission. Coordinates are macOS points (top-left of the
// main display), matching CGEvent and the Accessibility API.
//
//   {"id":1,"op":"ping"}                                   -> pid, trusted (AXIsProcessTrusted)
//   {"id":2,"op":"fg","ignorePid":123}                     -> the front app and its top window
//   {"id":3,"op":"win.activate","name":"TextEdit"}         or {"pid":456}: bring a running app forward
//   {"id":4,"op":"mouse.click","x":400,"y":300,"button":"left","double":false}
//   {"id":5,"op":"mouse.move" | "mouse.scroll" | "mouse.drag", ...}
//   {"id":6,"op":"keys.text","text":"hello","enter":false,"pid":456,"selfPid":123}
//   {"id":7,"op":"keys.press","keys":[91,78],"pid":456,"selfPid":123}   Windows key numbers (VK)
//   {"id":8,"op":"ax.focused"} / {"op":"ax.frompoint","x":..,"y":..}   name, role and frame only
//   {"id":9,"op":"keys.media","key":"volume_up","times":3}   volume_up | volume_down | mute | play
//   {"id":10,"op":"win.snap","side":"left","selfPid":123}    left | right | max: the front window
//
// Safety, the same rules as on Windows:
//   - keys go only to the app Hands is working in (`pid`): if another app is in front it is
//     brought back once, and if it is still not in front nothing is typed; never to Dash itself;
//   - before every key and click: if the person is holding a key or a mouse button, it stops at
//     once and says how far it got (Esc is a key, so Esc stops it too);
//   - a click on a password field and typing into one are refused (the field's subrole, and
//     macOS secure input, which is on whenever a password field has focus);
//   - nothing is posted without the Accessibility permission (macOS would drop it silently);
//   - it reads names, roles and frames of controls, never the text inside a text field.
import Foundation
import AppKit
import ApplicationServices
import Carbon

let HELPER_VERSION = 3
let LONG_TEXT = 300
let helperPid = Int(getpid())
let systemWide = AXUIElementCreateSystemWide()
_ = AXUIElementSetMessagingTimeout(systemWide, 0.5)
// Events come from the HID state, and the person's own keys and mouse are never held back after
// one (the default holds them back for 0.25 s, which would swallow an Esc).
let source = CGEventSource(stateID: .hidSystemState)
source?.localEventsSuppressionInterval = 0

// Windows virtual key numbers (the agent's words) to macOS key codes (ANSI positions).
let KEYMAP: [Int: CGKeyCode] = [
  0x08: 0x33, 0x09: 0x30, 0x0D: 0x24, 0x1B: 0x35, 0x20: 0x31,
  0x21: 0x74, 0x22: 0x79, 0x23: 0x77, 0x24: 0x73,
  0x25: 0x7B, 0x26: 0x7E, 0x27: 0x7C, 0x28: 0x7D, 0x2E: 0x75,
  0x70: 0x7A, 0x71: 0x78, 0x72: 0x63, 0x73: 0x76, 0x74: 0x60, 0x75: 0x61,
  0x76: 0x62, 0x77: 0x64, 0x78: 0x65, 0x79: 0x6D, 0x7A: 0x67, 0x7B: 0x6F,
  0x30: 0x1D, 0x31: 0x12, 0x32: 0x13, 0x33: 0x14, 0x34: 0x15,
  0x35: 0x17, 0x36: 0x16, 0x37: 0x1A, 0x38: 0x1C, 0x39: 0x19,
  0x41: 0x00, 0x42: 0x0B, 0x43: 0x08, 0x44: 0x02, 0x45: 0x0E, 0x46: 0x03, 0x47: 0x05,
  0x48: 0x04, 0x49: 0x22, 0x4A: 0x26, 0x4B: 0x28, 0x4C: 0x25, 0x4D: 0x2E, 0x4E: 0x2D,
  0x4F: 0x1F, 0x50: 0x23, 0x51: 0x0C, 0x52: 0x0F, 0x53: 0x01, 0x54: 0x11, 0x55: 0x20,
  0x56: 0x09, 0x57: 0x0D, 0x58: 0x07, 0x59: 0x10, 0x5A: 0x06,
  0xBB: 0x18, 0xBD: 0x1B, 0xBC: 0x2B, 0xBE: 0x2F, 0xBF: 0x2C, 0xC0: 0x32,
  0xDB: 0x21, 0xDC: 0x2A, 0xDD: 0x1E, 0xDE: 0x27,
]
// Shift, Control, Option and Command (the Windows key number stands for Command).
let MOD_FLAGS: [Int: CGEventFlags] = [0x10: .maskShift, 0x11: .maskControl, 0x12: .maskAlternate, 0x5B: .maskCommand]
let MOD_KEYS: [Int: CGKeyCode] = [0x10: 0x38, 0x11: 0x3B, 0x12: 0x3A, 0x5B: 0x37]
// Keys a Mac has no key code for (Print Screen, the media keys): refused by name.
let NOT_ON_MAC: Set<Int> = [0x2C, 0xAD, 0xAE, 0xAF, 0xB3]
// The person holding one of these is not "typing": caps lock reads as held while it is on, and fn.
let IGNORED_HELD: Set<Int> = [0x39, 0x3F]

// -------- small helpers --------
func emit(_ obj: [String: Any]) {
  if JSONSerialization.isValidJSONObject(obj), let data = try? JSONSerialization.data(withJSONObject: obj, options: []) {
    var line = data
    line.append(0x0A)
    FileHandle.standardOutput.write(line)
  } else {
    FileHandle.standardOutput.write(Data("{\"error\":\"unencodable reply\"}\n".utf8))
  }
}
func num(_ v: Any?) -> Double? {
  if let n = v as? NSNumber { let d = n.doubleValue; return d.isFinite ? d : nil }
  if let s = v as? String, let d = Double(s), d.isFinite { return d }
  return nil
}
func int(_ v: Any?) -> Int? {
  guard let d = num(v), abs(d) < 1e9 else { return nil }
  return Int(d.rounded())
}
func bool(_ v: Any?) -> Bool {
  if let b = v as? Bool { return b }
  if let n = v as? NSNumber { return n.intValue != 0 }
  return false
}
func str(_ v: Any?) -> String { return (v as? String) ?? "" }
func sleepMs(_ ms: Int) { usleep(useconds_t(max(0, ms) * 1000)) }
// Waits while letting macOS deliver what it has for this process (the front app changing).
func pump(_ ms: Int) {
  let end = Date(timeIntervalSinceNow: Double(ms) / 1000.0)
  while Date() < end {
    let step = Date(timeIntervalSinceNow: 0.02)
    if !RunLoop.current.run(mode: .default, before: step < end ? step : end) { usleep(5000) }
  }
}
func rectDict(_ r: CGRect) -> [String: Any] {
  func i(_ v: CGFloat) -> Int { return v.isFinite ? Int(v.rounded()) : 0 }
  return ["x": i(r.origin.x), "y": i(r.origin.y), "w": i(r.size.width), "h": i(r.size.height)]
}
func trusted() -> Bool { return AXIsProcessTrusted() }
func notTrusted() -> [String: Any] {
  return ["ok": false, "trusted": false, "error": "Accessibility is off for Dash, so macOS would ignore the mouse and keys"]
}

// -------- Accessibility: names, roles and frames (never a text field's contents) --------
func axAttr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
  var ref: CFTypeRef?
  let err = AXUIElementCopyAttributeValue(el, name as CFString, &ref)
  return err == .success ? ref : nil
}
func axString(_ el: AXUIElement, _ name: String) -> String {
  if let r = axAttr(el, name), let s = r as? String { return s }
  return ""
}
func axElement(_ ref: CFTypeRef?) -> AXUIElement? {
  guard let r = ref, CFGetTypeID(r) == AXUIElementGetTypeID() else { return nil }
  return (r as! AXUIElement)
}
func axRect(_ el: AXUIElement) -> [String: Any]? {
  var p = CGPoint.zero
  var s = CGSize.zero
  guard let pr = axAttr(el, "AXPosition"), CFGetTypeID(pr) == AXValueGetTypeID(), AXValueGetValue(pr as! AXValue, .cgPoint, &p) else { return nil }
  guard let sr = axAttr(el, "AXSize"), CFGetTypeID(sr) == AXValueGetTypeID(), AXValueGetValue(sr as! AXValue, .cgSize, &s) else { return nil }
  return rectDict(CGRect(origin: p, size: s))
}
func isSecure(_ el: AXUIElement?) -> Bool {
  guard let el = el else { return false }
  return axString(el, "AXSubrole") == "AXSecureTextField" || axString(el, "AXRole") == "AXSecureTextField"
}
func describe(_ el: AXUIElement) -> [String: Any] {
  let role = axString(el, "AXRole")
  var name = axString(el, "AXTitle")
  if name.isEmpty { name = axString(el, "AXDescription") }
  // A label's or a button's own words; a text field's value is the person's text and is never read.
  if name.isEmpty && (role == "AXStaticText" || role == "AXButton") { name = axString(el, "AXValue") }
  if name.isEmpty { name = axString(el, "AXHelp") }
  var out: [String: Any] = [
    "role": role, "subrole": axString(el, "AXSubrole"), "name": String(name.prefix(160)),
    "roleDescription": String(axString(el, "AXRoleDescription").prefix(60)), "isPassword": isSecure(el),
  ]
  if let r = axRect(el) { out["rect"] = r }
  var pid: pid_t = 0
  if AXUIElementGetPid(el, &pid) == .success { out["pid"] = Int(pid) }
  return out
}
func focusedElement() -> AXUIElement? { return trusted() ? axElement(axAttr(systemWide, "AXFocusedUIElement")) : nil }
func elementAt(_ x: Double, _ y: Double) -> AXUIElement? {
  if !trusted() { return nil }
  var el: AXUIElement?
  let err = AXUIElementCopyElementAtPosition(systemWide, Float(x), Float(y), &el)
  return err == .success ? el : nil
}
// On whenever a password field has focus anywhere (and in a terminal with Secure Keyboard Entry).
func secureInputOn() -> Bool { return IsSecureEventInputEnabled() }

// -------- the front app and its windows --------
func frontPid() -> Int {
  // Accessibility answers live; NSWorkspace needs its notifications delivered first.
  if trusted(), let app = axElement(axAttr(systemWide, "AXFocusedApplication")) {
    var p: pid_t = 0
    if AXUIElementGetPid(app, &p) == .success && p > 0 { return Int(p) }
  }
  pump(10)
  return Int(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
}
struct Win { let num: Int; let pid: Int; let title: String; let owner: String; let rect: CGRect }
// Normal windows on screen, front to back (layer 0: no menu bar, Dock, or the Knot's own overlay).
func windows() -> [Win] {
  let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
  guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return [] }
  var out: [Win] = []
  for w in list {
    let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
    if layer != 0 { continue }
    let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
    var rect = CGRect.zero
    if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b as CFDictionary) { rect = r }
    if alpha <= 0.01 || rect.size.width < 40 || rect.size.height < 40 { continue }
    out.append(Win(
      num: (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0,
      pid: (w[kCGWindowOwnerPID as String] as? NSNumber)?.intValue ?? 0,
      title: (w[kCGWindowName as String] as? String) ?? "",
      owner: (w[kCGWindowOwnerName as String] as? String) ?? "",
      rect: rect))
  }
  return out
}
func appName(_ pid: Int) -> String {
  if pid > 0, let a = NSRunningApplication(processIdentifier: pid_t(pid)) { return a.localizedName ?? "" }
  return ""
}
func windowTitle(_ pid: Int) -> String {
  let name = appName(pid)
  if let w = windows().first(where: { $0.pid == pid }), !w.title.isEmpty { return w.title }
  return name
}
func norm(_ s: String) -> String { return s.lowercased().filter { $0.isLetter || $0.isNumber } }
// exact: only an app whose own name (or bundle file name) is the wanted one; without it a name that
// contains the wanted one, or is contained in it, also counts.
func runningApp(named want: String, except: Int, exact: Bool = false) -> NSRunningApplication? {
  let w = norm(want)
  if w.count < 3 { return nil }
  let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && Int($0.processIdentifier) != except && Int($0.processIdentifier) != helperPid }
  for a in apps {
    let names = [norm(a.localizedName ?? ""), norm(a.bundleURL?.deletingPathExtension().lastPathComponent ?? "")]
    if names.contains(w) { return a }
  }
  if exact { return nil }
  for a in apps {
    let n = norm(a.localizedName ?? "")
    if n.count >= 3 && (w.contains(n) || n.contains(w)) { return a }
  }
  return nil
}
func bringToFront(_ app: NSRunningApplication) -> Bool {
  let pid = Int(app.processIdentifier)
  if frontPid() == pid { return true }
  if app.isHidden { _ = app.unhide() }
  _ = app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
  for _ in 0..<8 { pump(50); if frontPid() == pid { return true } }
  // macOS 14 and later may not let a background helper hand over the front; Launch Services can.
  if let url = app.bundleURL {
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = true
    NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
    for _ in 0..<15 { pump(100); if frontPid() == pid { return true } }
  }
  return frontPid() == pid
}

// -------- the person --------
// A key or a mouse button the person is holding right now, or nil. Checked before every click and
// between characters while typing.
// own: key codes the helper itself is posting right now (the carrier key of typed text), which can
// still read as held for a moment and must not be taken for the person's hand.
func personActive(own: Set<Int> = []) -> String? {
  let st = CGEventSourceStateID.hidSystemState
  if CGEventSource.buttonState(st, button: .left) || CGEventSource.buttonState(st, button: .right) || CGEventSource.buttonState(st, button: .center) { return "mouse" }
  for k in 0..<128 where !IGNORED_HELD.contains(k) && !own.contains(k) {
    if CGEventSource.keyState(st, key: CGKeyCode(k)) { return "keyboard (key \(k))" }
  }
  return nil
}

// -------- posting input --------
func mouse(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton, clicks: Int64 = 1) {
  guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
  e.setIntegerValueField(.mouseEventClickState, value: clicks)
  e.post(tap: .cghidEventTap)
}
func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
  guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
  e.flags = flags
  e.post(tap: .cghidEventTap)
}
func chord(_ vks: [Int]) {
  var flags = CGEventFlags()
  for v in vks { if let f = MOD_FLAGS[v] { flags.insert(f) } }
  let mains = vks.filter { MOD_FLAGS[$0] == nil }
  if mains.isEmpty {
    for v in vks { if let k = MOD_KEYS[v] { key(k, down: true, flags: flags) } }
    for v in vks.reversed() { if let k = MOD_KEYS[v] { key(k, down: false, flags: CGEventFlags()) } }
    return
  }
  for v in mains {
    guard let k = KEYMAP[v] else { continue }
    key(k, down: true, flags: flags)
    sleepMs(8)
    key(k, down: false, flags: flags)
  }
}
// One character (all its UTF-16 units, up to 20) as a key down and up carrying that text.
func typeCharacter(_ ch: Character) {
  let units = Array(String(ch).utf16.prefix(20))
  guard !units.isEmpty,
        let d = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
        let u = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return }
  units.withUnsafeBufferPointer { p in
    d.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress)
    u.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress)
  }
  d.flags = CGEventFlags()
  u.flags = CGEventFlags()
  d.post(tap: .cghidEventTap)
  u.post(tap: .cghidEventTap)
}
// Several lines go in as one paste (Command+V), so a line break is never an Enter that sends
// something; whatever was on the clipboard is put back afterwards.
func paste(_ text: String) -> Bool {
  let pb = NSPasteboard.general
  var saved: [[(NSPasteboard.PasteboardType, Data)]] = []
  for item in pb.pasteboardItems ?? [] {
    var parts: [(NSPasteboard.PasteboardType, Data)] = []
    for t in item.types { if let d = item.data(forType: t) { parts.append((t, d)) } }
    saved.append(parts)
  }
  pb.clearContents()
  if !pb.setString(text, forType: .string) { return false }
  let pasteTag = pb.changeCount
  sleepMs(30)
  key(0x09, down: true, flags: .maskCommand)
  sleepMs(8)
  key(0x09, down: false, flags: .maskCommand)
  // The app reads the clipboard a moment after the key (a browser later than an editor).
  pump(450)
  if pb.changeCount == pasteTag {
    pb.clearContents()
    var items: [NSPasteboardItem] = []
    for parts in saved {
      let it = NSPasteboardItem()
      for (t, d) in parts { _ = it.setData(d, forType: t) }
      items.append(it)
    }
    if !items.isEmpty { _ = pb.writeObjects(items) }
  }
  return true
}

// Keys go to the app Hands is working in (`pid`) and never to Dash itself. Brought back once if
// something else took the front; refused if it is still not in front.
func ensureTarget(_ req: [String: Any]) -> (ok: Bool, out: [String: Any]) {
  let selfPid = int(req["selfPid"]) ?? -1
  var refocused = false
  var front = frontPid()
  if let want = int(req["pid"]), want > 0, front != want {
    if let a = NSRunningApplication(processIdentifier: pid_t(want)) { _ = bringToFront(a); refocused = true }
    front = frontPid()
    if front != want {
      return (false, ["ok": false, "error": "\(appName(want).isEmpty ? "the app" : appName(want)) is not in front (\(appName(front).isEmpty ? "another app" : appName(front)) is), so nothing was typed", "window": windowTitle(front)])
    }
  }
  if selfPid > 0 && front == selfPid { return (false, ["ok": false, "error": "the keys would have gone to Dash itself", "window": windowTitle(front)]) }
  var out: [String: Any] = ["window": windowTitle(front), "refocused": refocused, "frontPid": front]
  if let f = focusedElement() {
    let d = describe(f)
    out["focus"] = d["name"] ?? ""
    out["focusType"] = d["roleDescription"] ?? ""
  }
  return (true, out)
}
func merged(_ a: [String: Any], _ b: [String: Any]) -> [String: Any] {
  var out = a
  for (k, v) in b where out[k] == nil { out[k] = v }
  return out
}

// -------- the operations --------
func opFg(_ req: [String: Any]) -> [String: Any] {
  let ignore = int(req["ignorePid"]) ?? -1
  let wins = windows()
  var pid = frontPid()
  // Dash itself in front (the Knot took a click): the app the person was in is the next window down.
  if pid == 0 || pid == ignore || pid == helperPid { pid = wins.first(where: { $0.pid != ignore && $0.pid != helperPid })?.pid ?? 0 }
  if pid == 0 { return ["ok": false, "hwnd": 0, "trusted": trusted()] }
  var bundle = ""
  var name = ""
  if let a = NSRunningApplication(processIdentifier: pid_t(pid)) { name = a.localizedName ?? ""; bundle = a.bundleIdentifier ?? "" }
  let w = wins.first(where: { $0.pid == pid })
  if name.isEmpty { name = w?.owner ?? "" }
  var out: [String: Any] = [
    "ok": true, "pid": pid, "process": name, "bundleId": bundle, "hwnd": w?.num ?? 0,
    "title": (w?.title ?? "").isEmpty ? name : (w?.title ?? ""), "titleKnown": !(w?.title ?? "").isEmpty,
    "cgFront": wins.first?.pid ?? 0, "trusted": trusted(),
  ]
  if let w = w { out["rect"] = rectDict(w.rect) }
  return out
}
func opActivate(_ req: [String: Any]) -> [String: Any] {
  let except = int(req["selfPid"]) ?? -1
  var app: NSRunningApplication? = nil
  if let pid = int(req["pid"]), pid > 0 {
    app = NSRunningApplication(processIdentifier: pid_t(pid))
  } else {
    if norm(str(req["name"])).count < 3 { return ["ok": false, "error": "name too short"] }
    app = runningApp(named: str(req["name"]), except: except, exact: bool(req["exact"]))
  }
  guard let a = app else { return ["ok": false, "found": false] }
  let front = bringToFront(a)
  return ["ok": front, "found": true, "process": a.localizedName ?? "", "pid": Int(a.processIdentifier)]
}
func opClick(_ req: [String: Any]) -> [String: Any] {
  guard trusted() else { return notTrusted() }
  guard let x = num(req["x"]), let y = num(req["y"]) else { return ["ok": false, "error": "no point to click"] }
  if let who = personActive() { return ["ok": false, "stopped": "person", "error": "you were using the \(who), so I did not click"] }
  let under = elementAt(x, y)
  if isSecure(under) { return ["ok": false, "refused": "password"] }
  let button = str(req["button"]).isEmpty ? "left" : str(req["button"])
  var down = CGEventType.leftMouseDown, up = CGEventType.leftMouseUp, b = CGMouseButton.left
  if button == "right" { down = .rightMouseDown; up = .rightMouseUp; b = .right }
  else if button == "middle" { down = .otherMouseDown; up = .otherMouseUp; b = .center }
  let p = CGPoint(x: x, y: y)
  mouse(.mouseMoved, p, .left)
  sleepMs(30)
  mouse(down, p, b, clicks: 1)
  mouse(up, p, b, clicks: 1)
  if bool(req["double"]) {
    sleepMs(60)
    mouse(down, p, b, clicks: 2)
    mouse(up, p, b, clicks: 2)
  }
  var out: [String: Any] = ["ok": true, "x": Int(x.rounded()), "y": Int(y.rounded()), "button": button]
  if let u = under { out["under"] = describe(u) }
  return out
}
func opMove(_ req: [String: Any]) -> [String: Any] {
  guard trusted() else { return notTrusted() }
  guard let x = num(req["x"]), let y = num(req["y"]) else { return ["ok": false, "error": "no point"] }
  mouse(.mouseMoved, CGPoint(x: x, y: y), .left)
  return ["ok": true]
}
func opScroll(_ req: [String: Any]) -> [String: Any] {
  guard trusted() else { return notTrusted() }
  let dy = int(req["dy"]) ?? 0, dx = int(req["dx"]) ?? 0
  if abs(dy) > 20 || abs(dx) > 20 { return ["ok": false, "error": "scroll too far"] }
  if let who = personActive() { return ["ok": false, "stopped": "person", "error": "you were using the \(who), so I did not scroll"] }
  if let x = num(req["x"]), let y = num(req["y"]) { mouse(.mouseMoved, CGPoint(x: x, y: y), .left); sleepMs(20) }
  // One Windows wheel step is about three lines. Positive is up (and left), as on Windows.
  guard let e = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: Int32(dy * 3), wheel2: Int32(dx * 3), wheel3: 0) else { return ["ok": false, "error": "no scroll event"] }
  e.post(tap: .cghidEventTap)
  return ["ok": true]
}
func opDrag(_ req: [String: Any]) -> [String: Any] {
  guard trusted() else { return notTrusted() }
  guard let x0 = num(req["x0"]), let y0 = num(req["y0"]), let x1 = num(req["x1"]), let y1 = num(req["y1"]) else { return ["ok": false, "error": "no points"] }
  if let who = personActive() { return ["ok": false, "stopped": "person", "error": "you were using the \(who), so I did not drag"] }
  let a = CGPoint(x: x0, y: y0)
  mouse(.mouseMoved, a, .left); sleepMs(40)
  mouse(.leftMouseDown, a, .left); sleepMs(60)
  let steps = 20
  for i in 1...steps {
    let t = Double(i) / Double(steps)
    mouse(.leftMouseDragged, CGPoint(x: x0 + (x1 - x0) * t, y: y0 + (y1 - y0) * t), .left)
    sleepMs(16)
  }
  sleepMs(60)
  mouse(.leftMouseUp, CGPoint(x: x1, y: y1), .left)
  return ["ok": true]
}
func opPress(_ req: [String: Any]) -> [String: Any] {
  guard trusted() else { return notTrusted() }
  let vks = ((req["keys"] as? [Any]) ?? []).compactMap { int($0) }
  if vks.count < 1 || vks.count > 4 { return ["ok": false, "error": "1 to 4 keys"] }
  for v in vks {
    if NOT_ON_MAC.contains(v) { return ["ok": false, "error": "key \(v) has no Mac key"] }
    if KEYMAP[v] == nil && MOD_FLAGS[v] == nil { return ["ok": false, "error": "key not allowed: \(v)"] }
  }
  if vks.count == 1 && vks[0] == 0x5B { return ["ok": false, "error": "key not allowed: Command alone"] }
  if let who = personActive() { return ["ok": false, "stopped": "person", "error": "you were using the \(who), so I did not press anything"] }
  let t = ensureTarget(req)
  if !t.ok { return t.out }
  chord(vks)
  return merged(["ok": true], t.out)
}
func opText(_ req: [String: Any]) -> [String: Any] {
  guard trusted() else { return notTrusted() }
  var held = personActive()
  if held != nil {
    for _ in 0..<5 {
      pump(45)
      held = personActive()
      if held == nil { break }
    }
  }
  if let who = held { return ["ok": false, "stopped": "person", "error": "you were using the \(who), so I did not type"] }
  let t = ensureTarget(req)
  if !t.ok { return t.out }
  if secureInputOn() || isSecure(focusedElement()) { return ["ok": false, "refused": "password", "secureInput": secureInputOn()] }
  var text = str(req["text"]).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
  var cap = 1500
  if let m = int(req["max"]) { cap = max(1, min(20000, m)) }
  if text.count > cap { text = String(text.prefix(cap)) }
  let target = (t.out["frontPid"] as? Int) ?? 0
  let total = text.count
  var how = "type"
  var typed = 0
  var stopped: String? = nil
  // Several lines, explicit paste mode, or long text go in via Cmd+V so Chromium/Electron inputs receive exact punctuation cleanly.
  if total > 0 && (bool(req["paste"]) || text.contains("\n") || total > LONG_TEXT) {
    how = paste(text) ? "paste" : "none"
    typed = how == "paste" ? total : 0
  } else {
    for ch in text {
      // Every tenth character, and before the first: still the same app in front, nobody typing.
      if typed % 10 == 0 {
        if frontPid() != target { stopped = "focus"; break }
        // After the first character the carrier key (code 0) is our own.
        if personActive(own: typed > 0 ? [0] : []) != nil { stopped = "person"; break }
      }
      typeCharacter(ch)
      typed += 1
      sleepMs(4)
    }
  }
  var submitted = false
  if bool(req["enter"]) && stopped == nil && how != "none" {
    sleepMs(80)
    key(0x24, down: true, flags: CGEventFlags())
    key(0x24, down: false, flags: CGEventFlags())
    submitted = true
  }
  var out: [String: Any] = ["chars": typed, "how": how, "verified": NSNull(), "submitted": submitted]
  if let s = stopped {
    out["stopped"] = s
    out["error"] = s == "focus"
      ? "another app came to the front after \(typed) of \(total) characters, so I stopped typing"
      : "you pressed a key or a mouse button after \(typed) of \(total) characters, so I stopped typing"
  } else if how == "none" {
    out["error"] = "the clipboard could not be used, so nothing was pasted"
  } else {
    out["ok"] = true
  }
  return merged(out, t.out)
}
func opFocused() -> [String: Any] {
  guard let f = focusedElement() else { return ["ok": true, "element": NSNull()] }
  return ["ok": true, "element": describe(f), "secureInput": secureInputOn()]
}
func opFromPoint(_ req: [String: Any]) -> [String: Any] {
  guard let x = num(req["x"]), let y = num(req["y"]), let el = elementAt(x, y) else { return ["ok": true, "element": NSNull()] }
  return ["ok": true, "element": describe(el)]
}

// The keyboard's own volume and play keys (the quick commands "turn it up", "mute", "pause"): the
// same system events the keys send, so macOS shows its own volume picture, as Windows does.
let MEDIA_KEYS: [String: Int] = ["volume_up": 0, "volume_down": 1, "mute": 7, "play": 16]
func mediaKey(_ code: Int) {
  for down in [true, false] {
    let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
    let data1 = (code << 16) | ((down ? 0xA : 0xB) << 8)
    if let e = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1) {
      e.cgEvent?.post(tap: .cghidEventTap)
    }
    sleepMs(8)
  }
}
func opMedia(_ req: [String: Any]) -> [String: Any] {
  guard trusted() else { return notTrusted() }
  guard let code = MEDIA_KEYS[str(req["key"])] else { return ["ok": false, "error": "no such media key"] }
  let times = max(1, min(10, int(req["times"]) ?? 1))
  for _ in 0..<times { mediaKey(code); sleepMs(30) }
  return ["ok": true, "presses": times]
}
// "Snap this left", "maximize": the front app's focused window is moved and sized through
// Accessibility to half (or all) of the usable part of the screen it is on. Never Dash's own window.
func opSnap(_ req: [String: Any]) -> [String: Any] {
  guard trusted() else { return notTrusted() }
  let side = str(req["side"])
  if !["left", "right", "max"].contains(side) { return ["ok": false, "error": "left, right or max"] }
  let selfPid = int(req["selfPid"]) ?? -1
  var pid = int(req["pid"]) ?? 0
  if pid <= 0 { pid = frontPid() }
  if pid <= 0 || pid == selfPid || pid == helperPid { return ["ok": false, "error": "no window in front to move"] }
  let app = AXUIElementCreateApplication(pid_t(pid))
  _ = AXUIElementSetMessagingTimeout(app, 0.8)
  guard let w = axElement(axAttr(app, "AXFocusedWindow")) ?? axElement(axAttr(app, "AXMainWindow")) else { return ["ok": false, "error": "that app has no window to move"] }
  var cur = CGRect.zero
  if let pr = axAttr(w, "AXPosition"), CFGetTypeID(pr) == AXValueGetTypeID() { var p = CGPoint.zero; if AXValueGetValue(pr as! AXValue, .cgPoint, &p) { cur.origin = p } }
  if let sr = axAttr(w, "AXSize"), CFGetTypeID(sr) == AXValueGetTypeID() { var z = CGSize.zero; if AXValueGetValue(sr as! AXValue, .cgSize, &z) { cur.size = z } }
  // The screen the window's middle is on. Accessibility counts from the top-left of the main
  // display; NSScreen counts from its bottom-left, so the usable frame is flipped.
  let mainH = NSScreen.screens.first?.frame.height ?? 0
  let mid = CGPoint(x: cur.midX, y: cur.midY)
  func flipped(_ r: CGRect) -> CGRect { return CGRect(x: r.minX, y: mainH - r.maxY, width: r.width, height: r.height) }
  let screen = NSScreen.screens.first(where: { flipped($0.frame).contains(mid) }) ?? NSScreen.main ?? NSScreen.screens.first
  guard let sc = screen else { return ["ok": false, "error": "no screen"] }
  let v = flipped(sc.visibleFrame)
  var to = v
  if side == "left" { to.size.width = (v.width / 2).rounded(.down) }
  if side == "right" { to.origin.x = v.minX + (v.width / 2).rounded(.down); to.size.width = v.width - (v.width / 2).rounded(.down) }
  var origin = to.origin
  var size = to.size
  guard let pv = AXValueCreate(.cgPoint, &origin), let sv = AXValueCreate(.cgSize, &size) else { return ["ok": false, "error": "could not make the frame"] }
  // Size, place, size: a window too big for where it starts is moved first by some apps.
  _ = AXUIElementSetAttributeValue(w, "AXSize" as CFString, sv)
  let e1 = AXUIElementSetAttributeValue(w, "AXPosition" as CFString, pv)
  let e2 = AXUIElementSetAttributeValue(w, "AXSize" as CFString, sv)
  if e1 != .success && e2 != .success { return ["ok": false, "error": "that window will not be moved"] }
  return ["ok": true, "rect": rectDict(to), "process": appName(pid)]
}

func handle(_ req: [String: Any]) -> [String: Any] {
  switch str(req["op"]) {
  case "ping": return ["ok": true, "pid": helperPid, "trusted": trusted(), "v": HELPER_VERSION, "os": ProcessInfo.processInfo.operatingSystemVersionString]
  case "fg": return opFg(req)
  case "win.activate": return opActivate(req)
  case "mouse.click": return opClick(req)
  case "mouse.move": return opMove(req)
  case "mouse.scroll": return opScroll(req)
  case "mouse.drag": return opDrag(req)
  case "keys.press": return opPress(req)
  case "keys.text": return opText(req)
  case "ax.focused": return opFocused()
  case "ax.frompoint": return opFromPoint(req)
  case "keys.media": return opMedia(req)
  case "win.snap": return opSnap(req)
  default: return ["error": "unknown op " + str(req["op"])]
  }
}
func handleLine(_ line: String) {
  guard let data = line.data(using: .utf8),
        let obj = try? JSONSerialization.jsonObject(with: data, options: []),
        let req = obj as? [String: Any] else { emit(["error": "not a JSON object"]); return }
  var res = handle(req)
  if let id = req["id"] { res["id"] = id }
  emit(res)
}

// stdin is read on its own thread; each request runs on the main thread, in order, while the main
// run loop delivers macOS's notifications. The helper ends when the app closes its stdin.
let reader = Thread {
  while let line = readLine(strippingNewline: true) {
    let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { continue }
    DispatchQueue.main.sync { handleLine(t) }
  }
  exit(0)
}
reader.start()
emit(["ev": "ready", "pid": helperPid, "trusted": trusted(), "v": HELPER_VERSION])
// A timer keeps the run loop from returning at once for want of a source.
let keepAlive = Timer(timeInterval: 3600, repeats: true) { _ in }
RunLoop.main.add(keepAlive, forMode: .default)
RunLoop.main.run()
