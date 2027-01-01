import Core
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Sees and touches a screen from this Mac, with remote touch instead of a test runner.
public final class RemotePhone: PhoneDriver {
    private let glass: Glass
    public let ownApp: String
    private var installed: [String: String]?
    /// Nothing is read until what was last done has had time to show.
    private var lastInput = Date.distantPast
    private var answerTime = RemotePhone.afterTouch
    /// A touch may start a new screen sliding in; keys change the one that is there.
    private static let afterTouch: TimeInterval = 0.7, afterKeys: TimeInterval = 0.3

    public init(glass: Glass, ownApp: String) {
        self.glass = glass
        self.ownApp = ownApp
    }

    public var readsEverything: Bool { glass.hasElements }
    public var chatIsFront: Bool { frontApp == ownApp }

    public var popUp: Bool {
        guard glass.hasElements, frontApp == "com.apple.springboard", let shown = glass.elements() else { return false }
        return Self.isPopUp(shown)
    }

    /// A title and a few buttons and nothing else. The Home screen, which is iOS in front
    /// too, has more on it than that.
    static func isPopUp(_ elements: [RawElement]) -> Bool {
        let shown = elements.filter { $0.role != "AXApplication" }
        return (1...4).contains(shown.filter { $0.role == "AXButton" }.count)
            && shown.contains { $0.role == "AXStaticText" }
            && shown.allSatisfy { ["AXButton", "AXStaticText", "AXTextField"].contains($0.role) }
    }

    public var frontApp: String? {
        settle()
        return glass.frontApp()
    }

    private var apps: [String: String] {
        if let installed { return installed }
        let found = glass.installedApps()
        if !found.isEmpty { installed = found }
        return found
    }

    private func settle() {
        let left = answerTime - Date().timeIntervalSince(lastInput)
        if left > 0 { wait(seconds: left) }
    }

    private func touched(_ showing: TimeInterval = RemotePhone.afterTouch) {
        lastInput = Date()
        // Only a screen with an element tree has been tried with less.
        answerTime = glass.hasElements ? showing : Self.afterTouch
    }

    public func steady() {
        // A screen that can't say when it has stopped is given a little longer.
        if !glass.waitUntilStill() { wait(seconds: 0.5) }
    }

    public func wait(seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - Seeing

    public func screen(withImage: Bool) -> ScreenState {
        let bundle = frontApp
        let size = glass.size
        // A screen read in the middle of a transition comes back empty.
        let read = drawn(within: 1.5)
        let shot = withImage || read == nil ? glass.picture() : nil
        var elements = read ?? Reading.elements(text: shot.map { Self.text(in: $0, screen: size) } ?? [], screen: size)
        let keyboardTop = Reading.keyboardTop(elements, height: Int(size.height))
        if let keyboardTop { elements.removeAll { $0.centerY >= keyboardTop } }
        var name = bundle.map(describe) ?? "Another app"
        if keyboardTop != nil { name += " — keyboard is open" }
        return ScreenState(app: name, width: Int(size.width), height: Int(size.height), elements: elements,
                           image: shot.flatMap { Self.jpeg($0, size: size) }, keyboardTop: keyboardTop)
    }

    /// The elements on screen, given a moment to appear. Nil where there is no element tree.
    @discardableResult
    private func drawn(within seconds: Double) -> [ScreenElement]? {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            guard let raw = glass.elements() else { return nil }
            let found = Reading.elements(raw, screen: glass.size)
            if !found.isEmpty || Date() >= deadline { return found }
            wait(seconds: 0.3)
        }
    }

    private func describe(_ bundle: String) -> String {
        if bundle == "com.apple.springboard" { return "Home Screen" }
        let known = apps.first { $0.value == bundle }?.key
            ?? AppCatalog.builtIn.first { $0.value == bundle }?.key.capitalized
        return known.map { "\($0) (\(bundle))" } ?? bundle
    }

    /// Scaled to points, so a pixel in the picture is a tap coordinate.
    static func jpeg(_ image: CGImage, size: CGSize) -> Data? {
        let width = Int(size.width), height = Int(size.height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: size))
        let data = NSMutableData()
        guard let small = context.makeImage(),
              let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(out, small, [kCGImageDestinationLossyCompressionQuality: 0.55] as CFDictionary)
        return CGImageDestinationFinalize(out) ? data as Data : nil
    }

    /// The words in a picture and where they are, in points.
    static func text(in image: CGImage, screen: CGSize) -> [(text: String, box: CGRect)] {
        let request = VNRecognizeTextRequest()
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { found in
            guard let best = found.topCandidates(1).first else { return nil }
            let box = found.boundingBox // fractions, from the bottom left
            return (best.string, CGRect(x: box.minX * screen.width, y: (1 - box.maxY) * screen.height,
                                        width: box.width * screen.width, height: box.height * screen.height))
        }
    }

    // MARK: - Opening

    public func openApp(_ name: String) throws -> String {
        guard let bundle = AppCatalog.resolve(name, installed: apps) else {
            throw ModelError("I don't know an app called \(name). Try its bundle id, or open it from the Home Screen.")
        }
        if !apps.isEmpty, !apps.values.contains(bundle) { throw ModelError("\(name) is not installed here.") }
        try glass.launch(bundle)
        // The first launch in a simulator that has just started can take well over 8 s.
        guard arrives(bundle, within: 30) else { throw ModelError("\(name) did not open.") }
        // A launching app is in front before it has drawn anything.
        drawn(within: 5)
        wait(seconds: 0.3)
        return "Opened \(name)."
    }

    @discardableResult
    private func arrives(_ bundle: String, within seconds: Double) -> Bool {
        touched()
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            let front = frontApp
            // A screen that can't say what is in front is taken at its word. One with an element
            // tree can, and says nothing only while the switch is still going on.
            if front == bundle || front == nil && !glass.hasElements { return true }
            wait(seconds: 0.2)
        } while Date() < deadline
        return false
    }

    public func resume(_ bundle: String?) {
        guard let bundle, frontApp != bundle else { return }
        if bundle == "com.apple.springboard" { return pressHome() }
        if (try? glass.launch(bundle)) != nil { arrives(bundle, within: 4) }
    }

    public func returnToChat() { resume(ownApp) }

    public func openURL(_ url: URL) throws {
        try glass.open(url)
        touched()
        wait(seconds: 1.2)
    }

    public func pressHome() {
        let springboard = "com.apple.springboard"
        settle()
        glass.home()
        // Leaving an app takes a moment, longer with a keyboard up. A second press comes
        // only once the first has clearly not landed: two close together open the app switcher.
        if !arrives(springboard, within: 2.5) {
            glass.home()
            arrives(springboard, within: 2.5)
        }
        wait(seconds: 0.3)
    }

    // MARK: - Touching

    private func press(_ point: CGPoint, for seconds: TimeInterval) {
        glass.stroke([(point, 0), (point, seconds)])
        touched()
    }

    public func tap(x: Int, y: Int, long: Bool) {
        settle()
        press(CGPoint(x: x, y: y), for: long ? 0.9 : 0.05)
    }

    public func tapKeys(_ points: [(x: Int, y: Int)]) {
        settle()
        for (i, point) in points.enumerated() {
            if i > 0 { wait(seconds: 0.08) }
            press(CGPoint(x: point.x, y: point.y), for: 0.04)
        }
    }

    public func drag(_ points: [(x: Int, y: Int)], hold: Bool) {
        settle()
        for (leg, (from, to)) in zip(points, points.dropFirst()).enumerated() {
            let start = CGPoint(x: from.x, y: from.y), end = CGPoint(x: to.x, y: to.y)
            // Held still at the end, so a list does not fling and a slider stays put.
            let held = hold && leg == 0 ? 0.8 : 0.05
            glass.stroke([(start, 0), (start, held), (end, held + 0.4), (end, held + 0.5)])
        }
        touched()
    }

    public func scroll(_ direction: ScrollDirection) {
        settle()
        let midX = glass.size.width / 2, midY = glass.size.height / 2
        let dx = glass.size.width * 0.35, dy = glass.size.height * 0.28
        // Seeing further down means dragging the content up.
        let (from, to): (CGPoint, CGPoint)
        switch direction {
        case .down: (from, to) = (CGPoint(x: midX, y: midY + dy), CGPoint(x: midX, y: midY - dy))
        case .up: (from, to) = (CGPoint(x: midX, y: midY - dy), CGPoint(x: midX, y: midY + dy))
        case .right: (from, to) = (CGPoint(x: midX + dx, y: midY), CGPoint(x: midX - dx, y: midY))
        case .left: (from, to) = (CGPoint(x: midX - dx, y: midY), CGPoint(x: midX + dx, y: midY))
        }
        glass.stroke([(from, 0), (to, 0.3), (to, 0.45)])
        touched()
    }

    // MARK: - Typing

    /// The field that has the keyboard, where the screen can tell.
    private func field() -> RawElement? {
        glass.elements()?.first { $0.focused && ["AXTextField", "AXTextArea", "AXComboBox"].contains($0.role) }
    }

    private func send(_ text: String) throws {
        if let presses = Keys.presses(text) {
            for press in presses { glass.key(press.usage, modifiers: press.shift ? [Keys.shift] : []) }
        } else {
            // No key for an emoji or an accent: those go by way of the clipboard.
            try glass.copy(text)
            glass.key(Keys.v, modifiers: [Keys.command])
        }
        touched(Self.afterKeys)
    }

    public func type(_ text: String, submit: Bool) throws {
        settle()
        try send(text)
        // Return can lead to another screen.
        if submit { glass.key(Keys.returnKey, modifiers: []) }
        // A newline typed is Return too.
        if submit || text.contains(where: \.isNewline) { touched() }
    }

    public func focusedText() -> String? {
        settle()
        return field()?.value
    }

    public func clearText() throws {
        settle()
        glass.key(Keys.a, modifiers: [Keys.command])
        glass.key(Keys.delete, modifiers: [])
        touched(Self.afterKeys)
        // Where select-all is not understood, delete backwards from the end.
        if let left = field()?.value, !left.isEmpty {
            for _ in 0..<min(left.count, 500) { glass.key(Keys.delete, modifiers: []) }
            touched(Self.afterKeys)
        }
    }

    public func paste() throws {
        settle()
        glass.key(Keys.v, modifiers: [Keys.command])
        touched()
        wait(seconds: 0.4)
    }
}
