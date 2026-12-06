// Dumps the accessibility tree of a running process as assistive apps (VoiceOver) see it.
// usage: swift axdump.swift <pid>
import ApplicationServices
import Foundation
print("trusted:", AXIsProcessTrusted())
let pid = pid_t(Int32(CommandLine.arguments[1])!)
let app = AXUIElementCreateApplication(pid)
func attr(_ e: AXUIElement, _ a: String) -> AnyObject? { var v: AnyObject?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil }
func dump(_ e: AXUIElement, _ d: Int) {
    guard d < 16 else { return }
    let role = attr(e, kAXRoleAttribute) as? String ?? "?"
    let sub = attr(e, kAXSubroleAttribute) as? String ?? ""
    let title = attr(e, kAXTitleAttribute) as? String ?? ""
    let desc = attr(e, kAXDescriptionAttribute) as? String ?? ""
    let val = attr(e, kAXValueAttribute).map { "\($0)" } ?? ""
    let sel = (attr(e, kAXSelectedAttribute) as? Bool) == true ? " SELECTED" : ""
    let exp = (attr(e, kAXDisclosingAttribute) as? Bool).map { " disclosing=\($0)" } ?? ""
    if role != "AXUnknown" { print(String(repeating: "  ", count: d) + "\(role)\(sub.isEmpty ? "" : "/" + sub) title=\"\(title)\" desc=\"\(desc)\" value=\"\(val)\"\(sel)\(exp)") }
    for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { dump(c, d + 1) }
}
for w in (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] { dump(w, 0) }
