// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import ApplicationServices
import Foundation

/// Shared C-API wrappers over `AXUIElement` used by `AXInserter`, `AXReadBack`,
/// and `ScreenTextReader`.
enum AXElement {
    static func elementAttribute(_ attribute: String, of parent: AXUIElement, timeout: Float? = nil) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, attribute as CFString, &ref) == .success,
              let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        let element = unsafeDowncast(value as AnyObject, to: AXUIElement.self)
        if let timeout { AXUIElementSetMessagingTimeout(element, timeout) }
        return element
    }

    static func stringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? String
    }

    static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    /// True for password fields (checked on role AND subrole — toolkits disagree).
    static func isSecureTextField(_ element: AXUIElement) -> Bool {
        stringAttribute(kAXRoleAttribute, of: element) == kAXSecureTextFieldSubrole
            || stringAttribute(kAXSubroleAttribute, of: element) == kAXSecureTextFieldSubrole
    }

    /// Exists (answers for its role) and is not a password field.
    static func isReadableTextElement(_ element: AXUIElement) -> Bool {
        guard let role = stringAttribute(kAXRoleAttribute, of: element) else { return false }
        if role == kAXSecureTextFieldSubrole { return false }
        return stringAttribute(kAXSubroleAttribute, of: element) != kAXSecureTextFieldSubrole
    }

    static func rangeAttribute(_ attribute: String, of element: AXUIElement) -> CFRange? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let value = ref, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        var range = CFRange()
        guard AXValueGetValue(unsafeDowncast(value as AnyObject, to: AXValue.self), .cfRange, &range) else {
            return nil
        }
        return range
    }

    static func characterCount(of element: AXUIElement) -> Int? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &ref) == .success else {
            return nil
        }
        return (ref as? NSNumber)?.intValue
    }

    /// Reads UTF-16 `range`, preferring the parameterized attribute so the rest
    /// of the field never crosses the process boundary. Falls back to the full
    /// value only when the field is known to be at most `wholeValueCap` chars.
    static func string(in element: AXUIElement, range: NSRange, wholeValueCap: Int) -> String? {
        guard range.location >= 0, range.length > 0 else { return nil }
        var cfRange = CFRange(location: range.location, length: range.length)
        if let parameter = AXValueCreate(.cfRange, &cfRange) {
            var resultRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &resultRef
            ) == .success, let text = resultRef as? String {
                return text
            }
        }
        guard let total = characterCount(of: element), total <= wholeValueCap,
              let value = stringAttribute(kAXValueAttribute, of: element) else {
            return nil
        }
        let whole = value as NSString
        guard NSMaxRange(range) <= whole.length else { return nil }
        return whole.substring(with: range)
    }
}
