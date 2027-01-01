import Foundation

public struct ScreenElement: Equatable {
    public var type: String
    public var label: String
    public var value: String
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var enabled: Bool

    public init(type: String, label: String, value: String = "", x: Int, y: Int, width: Int, height: Int, enabled: Bool = true) {
        self.type = type; self.label = label; self.value = value
        self.x = x; self.y = y; self.width = width; self.height = height; self.enabled = enabled
    }

    public var centerX: Int { x + width / 2 }
    public var centerY: Int { y + height / 2 }

    /// Where to take hold of it: a slider by its thumb, anything else by the middle.
    var grip: (x: Int, y: Int) {
        guard type == "Slider", value.hasSuffix("%"), let percent = Double(value.dropLast()) else { return (centerX, centerY) }
        let thumb = 28.0
        return (x + Int(thumb / 2 + (Double(width) - thumb) * percent / 100), centerY)
    }
}

public struct ScreenState: Equatable {
    public var app: String
    public var width: Int
    public var height: Int
    public var elements: [ScreenElement]
    /// JPEG sized to the screen in points, so image pixels are tap coordinates.
    public var image: Data?
    /// Where the keyboard starts, if one is up. Its keys are not in `elements`.
    public var keyboardTop: Int?

    public init(app: String, width: Int, height: Int, elements: [ScreenElement], image: Data? = nil,
                keyboardTop: Int? = nil) {
        self.app = app; self.width = width; self.height = height; self.elements = elements; self.image = image
        self.keyboardTop = keyboardTop
    }

    public static let maxElements = 140

    /// The compact text the model reads. Element numbers are positions in `elements`, from 1.
    public var text: String {
        var lines = ["App: \(app). Screen \(width)x\(height) points."]
        for (i, e) in elements.prefix(Self.maxElements).enumerated() {
            var line = "[\(i + 1)] \(e.type)"
            if !e.label.isEmpty { line += " \"\(Self.clip(e.label))\"" }
            if !e.value.isEmpty, e.value != e.label { line += " = \"\(Self.clip(e.value))\"" }
            if !e.enabled { line += " (disabled)" }
            line += " @\(e.centerX),\(e.centerY)"
            lines.append(line)
        }
        if elements.count > Self.maxElements { lines.append("... \(elements.count - Self.maxElements) more not shown; scroll to see them") }
        if elements.isEmpty { lines.append("(no readable elements; call look with screenshot true)") }
        return lines.joined(separator: "\n")
    }

    /// Whether an element seen on `before` is still there with nothing new over
    /// it, on what is still the same page.
    func stillShows(_ element: ScreenElement, since before: ScreenState) -> Bool {
        func name(_ e: ScreenElement) -> String { "\(e.type)|\(e.label)|\(e.x),\(e.y),\(e.width),\(e.height)" }
        func there(_ screen: ScreenState) -> [String] {
            screen.elements.filter {
                element.centerX >= $0.x && element.centerX < $0.x + $0.width
                    && element.centerY >= $0.y && element.centerY < $0.y + $0.height
            }.map(name)
        }
        func page(_ screen: ScreenState) -> [String] {
            screen.elements.filter { $0.type == "NavigationBar" || $0.type == "Heading" || $0.type == "Alert" }.map { $0.type + $0.label }
        }
        let now = there(self), then = there(before)
        return app == before.app && page(self) == page(before) && now.contains(name(element)) && now.allSatisfy(then.contains)
    }

    /// Those of `next`, from the first, that are keys of a number pad on this
    /// screen. A pad is the digits 1 to 9 standing three by three with a 0 by
    /// them, so that page numbers, calendar days and level grids are not taken
    /// for one. Its keys are those within a row or column of the nine.
    func padKeys(_ next: ArraySlice<ScreenElement>) -> ArraySlice<ScreenElement> {
        let digits = (1...9).compactMap { n in elements.first { $0.type == "Button" && $0.label == String(n) } }
        guard digits.count == 9 else { return next.prefix(0) }
        func level(_ a: Int, _ b: Int) -> Bool { abs(a - b) <= 3 }
        let square = (0..<9).allSatisfy {
            level(digits[$0].centerX, digits[$0 % 3].centerX) && level(digits[$0].centerY, digits[$0 / 3 * 3].centerY)
        }
        guard square, !level(digits[0].centerX, digits[1].centerX), !level(digits[1].centerX, digits[2].centerX),
              !level(digits[0].centerY, digits[3].centerY), !level(digits[3].centerY, digits[6].centerY)
        else { return next.prefix(0) }
        func around(_ one: Int, _ other: Int, pitch: Int) -> ClosedRange<Int> {
            (min(one, other) - pitch - 3)...(max(one, other) + pitch + 3)
        }
        let across = around(digits[0].centerX, digits[2].centerX, pitch: abs(digits[1].centerX - digits[0].centerX))
        let down = around(digits[0].centerY, digits[6].centerY, pitch: abs(digits[3].centerY - digits[0].centerY))
        func onPad(_ e: ScreenElement) -> Bool {
            e.type == "Button" && e.enabled && across.contains(e.centerX) && down.contains(e.centerY)
                && e.centerY < keyboardTop ?? height
        }
        guard elements.contains(where: { $0.label == "0" && onPad($0) }) else { return next.prefix(0) }
        let keys: Set = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
                         ".", ",", "+", "-", "−", "×", "÷", "*", "/", "=", "%", "#"]
        return next.prefix { keys.contains($0.label) && onPad($0) }
    }

    /// The element a tap at this point would land on: the smallest one that contains it.
    public func element(atX px: Int, y py: Int) -> ScreenElement? {
        elements.filter { px >= $0.x && px < $0.x + $0.width && py >= $0.y && py < $0.y + $0.height }
            .min { $0.width * $0.height < $1.width * $1.height }
    }

    static func clip(_ s: String) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 90 ? String(flat.prefix(90)) + "…" : flat
    }
}
