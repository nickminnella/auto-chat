import XCTest

/// On the iPhone the engine runs inside auto-chat, which loads this bundle and
/// starts it. In a simulator on a Mac it runs as an ordinary UI test instead.
@objc(AutoEngineHost)
final class EngineHost: NSObject {
    private static var running = false

    /// On the main thread. Returns at once; the engine takes its turns afterwards.
    @objc static func start() {
        // A run loop block, not a main queue one: the engine turns the run loop
        // while it works, and that only serves the app's own tasks from here.
        RunLoop.main.perform {
            guard !running, enableAutomation() else { return }
            running = true
            AutoEngine(selector: #selector(AutoEngine.testEngine)).run()
            running = false
        }
    }

    private static var enabled = false

    /// Apple's test runner does this before it runs a test; in an ordinary app it
    /// has to be asked for. The function is XCTest's own, looked up by name.
    private static func enableAutomation() -> Bool {
        if enabled { return true }
        typealias Enable = @convention(c) (AutoreleasingUnsafeMutablePointer<NSError?>) -> Bool
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "XCUIEnableUIAutomation") else {
            NSLog("AutoEngine: this developer image can't enable UI automation")
            return false
        }
        var error: NSError?
        enabled = unsafeBitCast(symbol, to: Enable.self)(&error)
        if !enabled { NSLog("AutoEngine: UI automation refused: %@", error?.localizedDescription ?? "no reason given") }
        return enabled
    }
}
