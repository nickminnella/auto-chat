import Core
import Foundation

/// Turns what a screen reports into what the model reads. No device is needed here.
public enum Reading {
    private static let types = [
        "AXButton": "Button", "AXPopUpButton": "Button", "AXMenuButton": "Button", "AXMenuItem": "MenuItem",
        "AXStaticText": "Text", "AXHeading": "Heading", "AXLink": "Link", "AXImage": "Image", "AXCell": "Cell",
        "AXTextField": "TextField", "AXTextArea": "TextView", "AXComboBox": "TextField", "AXCheckBox": "Switch",
        "AXSwitch": "Switch", "AXSlider": "Slider", "AXRadioButton": "Tab", "AXPicker": "Picker",
        "AXPickerWheel": "PickerWheel", "AXSheet": "Alert",
    ]
    /// Shown even with no label, as something that can be tapped.
    private static let interactive: Set<String> = [
        "Button", "Cell", "Link", "TextField", "PasswordField", "TextView", "SearchField", "Switch", "Slider",
        "Picker", "PickerWheel", "MenuItem", "Tab",
    ]

    static func type(of element: RawElement) -> String {
        if element.subrole == "AXSecureTextField" { return "PasswordField" }
        if element.subrole == "AXSearchField" { return "SearchField" }
        if element.subrole == "AXSwitch" || element.subrole == "AXToggle" { return "Switch" }
        return types[element.role] ?? "Element"
    }

    public static func elements(_ raw: [RawElement], screen: CGSize) -> [ScreenElement] {
        var list: [ScreenElement] = []
        for element in raw where element.role != "AXApplication" && element.role != "AXWindow" {
            let frame = element.frame
            guard list.count <= 400, frame.width > 1, frame.height > 1,
                  frame.midX >= 0, frame.midX < screen.width, frame.midY >= 0, frame.midY < screen.height
            else { continue }
            let type = type(of: element)
            var value = element.value == element.label ? "" : element.value
            if type == "PasswordField" { value = "" }
            if type == "Switch" { value = element.value == "1" ? "on" : "off" }
            guard interactive.contains(type) || !element.label.isEmpty || !value.isEmpty else { continue }
            let made = ScreenElement(type: type, label: element.label, value: value,
                                     x: Int(frame.minX), y: Int(frame.minY),
                                     width: Int(frame.width), height: Int(frame.height), enabled: element.enabled)
            // Wrappers repeat their child's label at the same spot.
            let repeated = list.contains {
                $0.label == made.label && $0.value == made.value && $0.centerX == made.centerX && $0.centerY == made.centerY
            }
            if !repeated { list.append(made) }
        }
        return list
    }

    /// Where the on-screen keyboard starts. Its keys are left out of the list: typing does not need them.
    public static func keyboardTop(_ elements: [ScreenElement], height: Int) -> Int? {
        func letters(_ element: ScreenElement) -> String { element.label.lowercased().filter { !$0.isWhitespace } }
        let lower = elements.filter { $0.centerY > height / 2 }
        // Read from a picture, a whole row comes out as one run of letters.
        if let row = lower.filter({ letters($0).contains("qwerty") }).map(\.y).min() { return row - 12 }
        let keys = lower.filter { ["q", "w", "e", "r", "t", "y"].contains(letters($0)) }
        guard Set(keys.map(letters)).count == 6 else { return nil }
        return keys.map(\.y).min()
    }

    /// Text found in a picture, as elements, where there is no accessibility tree.
    public static func elements(text found: [(text: String, box: CGRect)], screen: CGSize) -> [ScreenElement] {
        found.sorted { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }.map {
            ScreenElement(type: "Text", label: $0.text, x: Int($0.box.minX), y: Int($0.box.minY),
                          width: Int($0.box.width), height: Int($0.box.height))
        }
    }
}

/// HID usages of a US hardware keyboard.
public enum Keys {
    public static let returnKey: UInt32 = 40, delete: UInt32 = 42, a: UInt32 = 4, v: UInt32 = 25
    public static let shift: UInt32 = 225, command: UInt32 = 227

    private static let plain: [Character: UInt32] = {
        var map: [Character: UInt32] = [:]
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { map[c] = 4 + UInt32(i) }
        for (i, c) in "1234567890".enumerated() { map[c] = 30 + UInt32(i) }
        map["\n"] = 40; map["\t"] = 43; map[" "] = 44
        for (c, usage) in zip("-=[]\\", 45...49) { map[c] = UInt32(usage) }
        for (c, usage) in zip(";'`,./", 51...56) { map[c] = UInt32(usage) }
        return map
    }()
    private static let shifted: [Character: Character] = Dictionary(uniqueKeysWithValues:
        zip("!@#$%^&*()_+{}|:\"~<>?", "1234567890-=[]\\;'`,./"))

    /// The presses that type this text, or nil if the keyboard has no key for some of it.
    public static func presses(_ text: String) -> [(usage: UInt32, shift: Bool)]? {
        var presses: [(UInt32, Bool)] = []
        for character in text {
            if let usage = plain[character] {
                presses.append((usage, false))
            } else if character.isUppercase, let usage = plain[Character(character.lowercased())] {
                presses.append((usage, true))
            } else if let base = shifted[character], let usage = plain[base] {
                presses.append((usage, true))
            } else {
                return nil
            }
        }
        return presses
    }
}
