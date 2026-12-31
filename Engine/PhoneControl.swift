import Core
import UIKit
import XCTest

/// Sees and touches the phone through XCUITest.
final class PhoneControl: PhoneDriver {
    /// The chat app: this one on an iPhone, and in a simulator our id without the runner's suffix.
    static let chatID = (Bundle.main.bundleIdentifier ?? "")
        .replacingOccurrences(of: ".engine.xctrunner", with: "")

    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private lazy var size: CGSize = springboard.frame.size
    private lazy var installed: [String: String] = Self.installedApps()
    private var lastOpened: String?

    /// Apps installed after the setup script last ran are not in its list.
    private static let unnamed = "I can't tell which app this is, so I can't type into it. "
        + "If it's a new app, install auto-chat again from the Mac."

    var ownApp: String { Self.chatID }

    var chatIsFront: Bool { frontApp == Self.chatID }

    var frontApp: String? {
        finishTap()
        // Should iOS stop listing processes, ask the chat whether it is in front.
        if activePIDs().isEmpty {
            return XCUIApplication(bundleIdentifier: Self.chatID).state == .runningForeground ? Self.chatID : nil
        }
        return front().bundle
    }

    // MARK: - Seeing

    func screen(withImage: Bool) -> ScreenState {
        var (name, app, _) = front()
        if springboard.alerts.firstMatch.exists { (name, app) = ("System alert", springboard) }
        var elements: [ScreenElement] = []
        var keyboardTop: Int?
        if let app, let root = try? app.snapshot() {
            collect(root, into: &elements, keyboardTop: &keyboardTop)
        }
        if keyboardTop != nil { name += " — keyboard is open" }
        // An app we cannot name has no elements to read; the picture stands in for them.
        return ScreenState(app: name, width: Int(size.width), height: Int(size.height),
                           elements: elements, image: withImage ? picture() : nil, keyboardTop: keyboardTop)
    }

    private static let interactive: Set<XCUIElement.ElementType> = [
        .button, .cell, .link, .textField, .secureTextField, .textView, .searchField, .switch, .toggle,
        .slider, .segmentedControl, .picker, .pickerWheel, .datePicker, .icon, .menuItem, .tab, .key,
    ]

    private static let typeNames: [XCUIElement.ElementType: String] = [
        .button: "Button", .cell: "Cell", .link: "Link", .textField: "TextField", .secureTextField: "PasswordField",
        .textView: "TextView", .searchField: "SearchField", .switch: "Switch", .toggle: "Toggle", .slider: "Slider",
        .staticText: "Text", .image: "Image", .icon: "Icon", .menuItem: "MenuItem", .tab: "Tab",
        .pickerWheel: "PickerWheel", .navigationBar: "NavigationBar", .alert: "Alert",
        .segmentedControl: "SegmentedControl",
        // An app's own keypad (an iPhone's Calculator). The system keyboard is left out above.
        .key: "Button",
    ]

    private func collect(_ node: XCUIElementSnapshot, into list: inout [ScreenElement], keyboardTop: inout Int?) {
        let frame = node.frame
        // Individual keys would drown the list; typing does not need them.
        if node.elementType == .keyboard {
            if frame.height > 1, frame.minY < size.height { keyboardTop = Int(frame.minY) }
            return
        }
        // A long list is cut off, but the keyboard is still looked for.
        let visible = list.count <= 400 && frame.width > 1 && frame.height > 1
            && frame.midX >= 0 && frame.midX < size.width && frame.midY >= 0 && frame.midY < size.height
        if visible {
            let label = node.label.isEmpty ? (node.placeholderValue ?? "") : node.label
            var value = node.value.map { "\($0)" } ?? ""
            if node.elementType == .secureTextField { value = "" }
            if node.elementType == .switch { value = value == "1" ? "on" : "off" }
            if Self.interactive.contains(node.elementType) || !label.isEmpty || !value.isEmpty {
                let element = ScreenElement(
                    type: Self.typeNames[node.elementType] ?? "Element", label: label, value: value,
                    x: Int(frame.minX), y: Int(frame.minY), width: Int(frame.width), height: Int(frame.height),
                    enabled: node.isEnabled)
                // Wrappers repeat their child's label at the same spot.
                let repeated = list.contains {
                    $0.label == element.label && $0.value == element.value
                        && $0.centerX == element.centerX && $0.centerY == element.centerY
                }
                let container = node.elementType == .window || node.elementType == .application
                if !repeated && !container { list.append(element) }
            }
        }
        for child in node.children { collect(child, into: &list, keyboardTop: &keyboardTop) }
    }

    /// Scaled to points, so a pixel in the picture is a tap coordinate.
    private func picture() -> Data? {
        let shot = XCUIScreen.main.screenshot().image
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format)
            .jpegData(withCompressionQuality: 0.55) { _ in shot.draw(in: CGRect(origin: .zero, size: size)) }
    }

    // XCUIApplication.state lags after a switch (an app left behind still says
    // it is in front), so what is in front is decided by process id.

    /// Processes XCTest's accessibility client calls active, front first.
    private func activePIDs() -> [Int32] {
        let device = XCUIDevice.shared as NSObject
        let interface = NSSelectorFromString("accessibilityInterface")
        let active = NSSelectorFromString("activeApplications")
        guard device.responds(to: interface),
              let client = device.perform(interface)?.takeUnretainedValue() as? NSObject, client.responds(to: active),
              let elements = client.perform(active)?.takeUnretainedValue() as? [NSObject] else { return [] }
        return elements.compactMap {
            $0.responds(to: NSSelectorFromString("processIdentifier"))
                ? ($0.value(forKey: "processIdentifier") as? NSNumber)?.int32Value : nil
        }
    }

    private static func pid(of app: XCUIApplication) -> Int32 {
        guard app.responds(to: NSSelectorFromString("processID")) else { return 0 }
        return (app.value(forKey: "processID") as? NSNumber)?.int32Value ?? 0
    }

    /// Bundle ids already matched to a process ("" when nothing matched).
    private var bundles: [Int32: String] = [:]

    private func bundle(for pid: Int32) -> String? {
        if let known = bundles[pid] { return known.isEmpty ? nil : known }
        let candidates = [lastOpened, Self.chatID, "com.apple.springboard"].compactMap { $0 }
            + AppCatalog.builtIn.values.sorted() + installed.values.sorted()
        for bundle in candidates where Self.pid(of: XCUIApplication(bundleIdentifier: bundle)) == pid {
            bundles[pid] = bundle
            return bundle
        }
        bundles[pid] = ""
        return nil
    }

    /// The name to show, the app to read (nil if it cannot be named) and its id.
    private func front() -> (name: String, app: XCUIApplication?, bundle: String?) {
        finishTap()
        let pids = activePIDs()
        let home = Self.pid(of: springboard)
        var apps = pids.filter { $0 != home }
        // Mid-switch both apps are listed; the one just asked for is the one arriving.
        if apps.count > 1, let lastOpened,
           let arriving = apps.first(where: { bundle(for: $0) == lastOpened }) {
            apps = [arriving]
        }
        if let pid = apps.first {
            guard let bundle = bundle(for: pid) else { return ("Another app", nil, nil) }
            return (describe(bundle), XCUIApplication(bundleIdentifier: bundle), bundle)
        }
        return ("Home Screen", springboard, "com.apple.springboard")
    }

    /// Waits until the app is the only one in front.
    private func arrives(_ app: XCUIApplication, within seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let home = Self.pid(of: springboard)
            let pid = Self.pid(of: app)
            if pid > 0, activePIDs().filter({ $0 != home }) == [pid] { return true }
            wait(seconds: 0.1)
        }
        return pidIsActive(Self.pid(of: app))
    }

    private func pidIsActive(_ pid: Int32) -> Bool { pid > 0 && activePIDs().contains(pid) }

    private func describe(_ bundle: String) -> String {
        let known = installed.first { $0.value == bundle }?.key
            ?? AppCatalog.builtIn.first { $0.value == bundle }?.key.capitalized
        return known.map { "\($0) (\(bundle))" } ?? bundle
    }

    /// The phone's app list: the one the setup script saved, plus whatever iOS still hands out.
    private static func installedApps() -> [String: String] {
        var apps: [String: String] = [:]
        let saved = URL.documentsDirectory.appendingPathComponent("apps.json")
        if let data = try? Data(contentsOf: saved),
           let listed = try? JSONDecoder().decode([String: String].self, from: data) {
            apps = listed
        }
        guard let type = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
              let workspace = type.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject,
              workspace.responds(to: NSSelectorFromString("allApplications")),
              let proxies = workspace.perform(NSSelectorFromString("allApplications"))?.takeUnretainedValue() as? [NSObject]
        else { return apps }
        for proxy in proxies {
            guard proxy.responds(to: NSSelectorFromString("applicationIdentifier")),
                  proxy.responds(to: NSSelectorFromString("localizedName")),
                  let bundle = proxy.value(forKey: "applicationIdentifier") as? String,
                  let name = proxy.value(forKey: "localizedName") as? String, !name.isEmpty else { continue }
            apps[name] = bundle
        }
        return apps
    }

    #if targetEnvironment(simulator)
    /// XCTest spends minutes failing to launch an app that isn't there, so look first.
    private static func isMissing(_ bundle: String) -> Bool {
        guard let type = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
              let workspace = type.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject
        else { return false }
        let selector = NSSelectorFromString("applicationIsInstalled:")
        guard workspace.responds(to: selector) else { return false }
        typealias Ask = @convention(c) (NSObject, Selector, NSString) -> Bool
        return !unsafeBitCast(workspace.method(for: selector), to: Ask.self)(workspace, selector, bundle as NSString)
    }
    #endif

    // MARK: - Touching

    /// The last tap, until it has been played and the app given time to answer.
    private var unseen: (sent: Touch.Sent, points: [CGPoint], since: Date, before: Int)?

    /// Long enough for a tap that opens another app to show that it has.
    private static let answerTime: TimeInterval = 0.7

    /// Sees the last tap through. Everything that looks or touches starts here.
    private func finishTap() {
        guard let tap = unseen else { return }
        unseen = nil
        // Refused, so nothing was pressed: press the slow way. Not long after, though,
        // when what was aimed at may be gone.
        if !tap.sent.wait(), Date().timeIntervalSince(tap.since) < 5 {
            for spot in tap.points { point(spot.x, spot.y).tap() }
            wait(seconds: 0.5)
        }
        let left = Self.answerTime - Date().timeIntervalSince(tap.since)
        if left > 0 { wait(seconds: left) }
        settle(atMost: tap.before)
    }

    /// Returns as soon as the touch is on its way.
    private func press(_ points: [CGPoint]) {
        finishTap()
        let before = others()
        if let sent = Touch.press(points, on: springboard) {
            unseen = (sent, points, Date().addingTimeInterval(sent.last), before)
        } else {
            for spot in points { point(spot.x, spot.y).tap() }
            wait(seconds: 0.5)
            settle(atMost: before)
        }
    }

    private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        springboard.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
    }

    func openApp(_ name: String) throws -> String {
        guard let bundle = AppCatalog.resolve(name, installed: installed) else {
            throw ModelError("I don't know an app called \(name). Try its bundle id, or open it from the Home Screen.")
        }
        #if targetEnvironment(simulator)
        if Self.isMissing(bundle) {
            throw ModelError("\(name) is not on this simulated iPhone, which has only some of Apple's apps. "
                + "Use Safari for it if the web will do, and otherwise say it isn't available here.")
        }
        #endif
        finishTap()
        let app = XCUIApplication(bundleIdentifier: bundle)
        app.activate()
        lastOpened = bundle
        guard arrives(app, within: 6) else { throw ModelError("\(name) did not open. It may not be installed.") }
        wait(seconds: 0.3)
        return "Opened \(name)."
    }

    func tap(x: Int, y: Int, long: Bool) {
        guard long else { return press([CGPoint(x: x, y: y)]) }
        finishTap()
        let before = others()
        point(CGFloat(x), CGFloat(y)).press(forDuration: 0.9)
        wait(seconds: 0.5)
        settle(atMost: before)
    }

    func tapKeys(_ points: [(x: Int, y: Int)]) {
        press(points.map { CGPoint(x: $0.x, y: $0.y) })
    }

    /// How many apps are listed besides the Home Screen.
    private func others() -> Int {
        let home = Self.pid(of: springboard)
        return activePIDs().filter { $0 != home }.count
    }

    /// Lets an app switch that the last step started finish, so that it is not
    /// taken for the person switching. Mid-switch both apps are listed. Apps that
    /// were listed all along (a floating video, say) are not waited for.
    private func settle(atMost before: Int) {
        let deadline = Date().addingTimeInterval(2)
        while others() > max(before, 1), Date() < deadline { wait(seconds: 0.1) }
    }

    func type(_ text: String, submit: Bool) throws {
        guard let app = front().app else { throw ModelError(Self.unnamed) }
        guard app.keyboards.firstMatch.waitForExistence(timeout: 1.5) else {
            throw ModelError("No keyboard is up. Tap the text field first.")
        }
        let before = others()
        app.typeText(submit ? text + "\n" : text)
        wait(seconds: 0.3)
        settle(atMost: before)
    }

    func drag(_ points: [(x: Int, y: Int)], hold: Bool) {
        finishTap()
        for (leg, (from, to)) in zip(points, points.dropFirst()).enumerated() {
            // Held still at the end, so a list does not fling and a slider stays put.
            point(CGFloat(from.x), CGFloat(from.y))
                .press(forDuration: hold && leg == 0 ? 0.8 : 0.05,
                       thenDragTo: point(CGFloat(to.x), CGFloat(to.y)),
                       withVelocity: .default, thenHoldForDuration: 0.1)
        }
        wait(seconds: 0.4)
    }

    private func focusedField() throws -> (XCUIApplication, XCUIElement) {
        guard let app = front().app else { throw ModelError(Self.unnamed) }
        let field = app.descendants(matching: .any)
            .matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        guard field.waitForExistence(timeout: 1.5) else {
            throw ModelError("No field has the keyboard. Tap the text field first.")
        }
        return (app, field)
    }

    /// An empty field reports its placeholder as its value.
    private func contents(of field: XCUIElement) -> String {
        let value = field.value as? String ?? ""
        return value == field.placeholderValue ? "" : value
    }

    func focusedText() -> String? {
        (try? focusedField()).map { contents(of: $0.1) }
    }

    func clearText() throws {
        let (app, field) = try focusedField()
        if contents(of: field).isEmpty { return }
        let delete = XCUIKeyboardKey.delete.rawValue
        field.typeKey("a", modifierFlags: .command)
        app.typeText(delete)
        wait(seconds: 0.3)
        // Where select-all is not understood, delete backwards from the end.
        if !contents(of: field).isEmpty {
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.9)).tap()
            app.typeText(String(repeating: delete, count: min(contents(of: field).count, 500)))
            wait(seconds: 0.3)
        }
        guard contents(of: field).isEmpty else { throw ModelError("The field still has text in it.") }
    }

    func paste() throws {
        let (app, field) = try focusedField()
        field.press(forDuration: 1.0)
        for item in [app.menuItems["Paste"], app.buttons["Paste"]] where item.waitForExistence(timeout: 1.5) {
            item.tap()
            wait(seconds: 0.4)
            return
        }
        throw ModelError("No Paste button appeared. The clipboard may be empty.")
    }

    func scroll(_ direction: ScrollDirection) {
        finishTap()
        let midX = size.width / 2, midY = size.height / 2
        let dx = size.width * 0.35, dy = size.height * 0.28
        // Seeing further down means dragging the content up.
        let (from, to): (CGPoint, CGPoint)
        switch direction {
        case .down: (from, to) = (CGPoint(x: midX, y: midY + dy), CGPoint(x: midX, y: midY - dy))
        case .up: (from, to) = (CGPoint(x: midX, y: midY - dy), CGPoint(x: midX, y: midY + dy))
        case .right: (from, to) = (CGPoint(x: midX + dx, y: midY), CGPoint(x: midX - dx, y: midY))
        case .left: (from, to) = (CGPoint(x: midX - dx, y: midY), CGPoint(x: midX + dx, y: midY))
        }
        // Quick drag, brief hold so the list does not fling past things.
        point(from.x, from.y).press(forDuration: 0.02, thenDragTo: point(to.x, to.y),
                                    withVelocity: 1500, thenHoldForDuration: 0.1)
        wait(seconds: 0.3)
    }

    func openURL(_ url: URL) throws {
        finishTap()
        let before = others()
        XCUIDevice.shared.system.open(url)
        wait(seconds: 1.2)
        settle(atMost: before)
    }

    func pressHome() {
        finishTap()
        XCUIDevice.shared.press(.home)
        wait(seconds: 0.5)
        let deadline = Date().addingTimeInterval(1)
        while others() > 0, Date() < deadline { wait(seconds: 0.1) }
    }

    func resume(_ bundle: String?) {
        guard let bundle, front().bundle != bundle else { return }
        if bundle == "com.apple.springboard" { return pressHome() }
        let app = XCUIApplication(bundleIdentifier: bundle)
        lastOpened = bundle
        app.activate()
        _ = arrives(app, within: 4)
    }

    func returnToChat() {
        finishTap()
        // Activating the app this runs in, when it is already in front, is not for XCTest to do.
        if Bundle.main.bundleIdentifier == Self.chatID, UIApplication.shared.applicationState == .active {
            lastOpened = Self.chatID
            return
        }
        let chat = XCUIApplication(bundleIdentifier: Self.chatID)
        lastOpened = Self.chatID
        chat.activate()
        _ = arrives(chat, within: 4)
    }

    func wait(seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
