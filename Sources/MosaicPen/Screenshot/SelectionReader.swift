import AppKit
import ApplicationServices

/// Read only the active selection. Do not synthesize ⌘C: a browser can intercept
/// it, and a stale clipboard may contain completely unrelated private data.
enum SelectionReader {
    private static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func element(_ name: String, of parent: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, of: parent), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let result = value as! AXUIElement
        AXUIElementSetMessagingTimeout(result, 0.10)
        return result
    }

    static func usable(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private static func selected(in element: AXUIElement) -> String? {
        if let text = usable(attribute(kAXSelectedTextAttribute, of: element) as? String) {
            return text
        }
        func string(_ name: String, for range: CFTypeRef) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(
                element, name as CFString, range, &value
            ) == .success else { return nil }
            return usable(value as? String)
        }
        // WebKit can span several DOM nodes. Its selection is an opaque pair
        // of text markers rather than a character range in one control.
        if let markers = attribute("AXSelectedTextMarkerRange", of: element),
           CFGetTypeID(markers) == AXTextMarkerRangeGetTypeID(),
           let text = string("AXStringForTextMarkerRange", for: markers) {
            return text
        }
        // Some editors report a range instead of the selected string. Ask the
        // host to resolve it so emoji and composed characters stay intact.
        guard let raw = attribute(kAXSelectedTextRangeAttribute, of: element),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range),
              range.location >= 0, range.length > 0 else { return nil }
        return string(kAXStringForRangeParameterizedAttribute, for: raw)
    }

    static func read(from pid: pid_t) async -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.10)
        // Accessing the application's role activates Chromium's accessibility
        // tree. Its focused web area may not exist until the next render tick.
        _ = attribute(kAXRoleAttribute, of: app)
        let original = element(kAXFocusedWindowAttribute, of: app)
        let deadline = ContinuousClock.now + .milliseconds(520)
        for wait in [0, 25, 45, 80, 125, 160] {
            if wait != 0 { try? await Task.sleep(for: .milliseconds(wait)) }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            if let original, let current = element(kAXFocusedWindowAttribute, of: app), !CFEqual(original, current) {
                return nil
            }
            guard let focused = element(kAXFocusedUIElementAttribute, of: app) else { continue }
            let role = attribute(kAXRoleAttribute, of: focused) as? String
            let subrole = attribute(kAXSubroleAttribute, of: focused) as? String
            guard role != kAXSecureTextFieldSubrole, subrole != kAXSecureTextFieldSubrole else { return nil }
            if let text = selected(in: focused) { return text }
            // Never borrow a page selection behind an empty input or password.
            if role == kAXTextAreaRole || role == kAXTextFieldRole || role == kAXComboBoxRole { return nil }
            if role != "AXWebArea" {
                var parent = focused
                for _ in 0..<6 {
                    guard let next = element(kAXParentAttribute, of: parent), ContinuousClock.now < deadline else { break }
                    parent = next
                    let kind = attribute(kAXRoleAttribute, of: parent) as? String
                    if kind == "AXWebArea" {
                        if let text = selected(in: parent) { return text }
                        break
                    }
                    if kind == kAXWindowRole || kind == kAXApplicationRole { break }
                }
            }
        }
        return nil
    }
}
