import ObjectiveC.runtime
import UIKit
import XCTest

/// Touches handed straight to XCTest's event synthesizer. XCUICoordinate.tap()
/// takes several times as long to arrive at the same place.
enum Touch {
    /// A touch on its way. XCTest drops one sent on top of another, so `wait`
    /// before doing anything else.
    struct Sent {
        fileprivate final class Outcome { var refused = false }
        fileprivate let finished = DispatchSemaphore(value: 0)
        fileprivate let outcome = Outcome()
        /// Seconds from the first press to the last.
        let last: TimeInterval

        /// Blocks until it has been played, or five seconds. False if XCTest refused it.
        func wait() -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while finished.wait(timeout: .now() + .milliseconds(1)) != .success {
                // It may still have landed, and pressing again could press twice.
                if Date() > deadline { return true }
                RunLoop.current.run(until: Date())
            }
            return !outcome.refused
        }
    }

    /// Presses each point in turn, as one record. Nil if this cannot be done, and
    /// nothing was sent: an Xcode without these classes, or a screen that is not
    /// upright, where points sent this way land mirrored.
    static func press(_ points: [CGPoint], on springboard: XCUIApplication) -> Sent? {
        let device = XCUIDevice.shared as NSObject
        let synthesizer = NSSelectorFromString("eventSynthesizer")
        let send = NSSelectorFromString("synthesizeEvent:completion:")
        let start = NSSelectorFromString("initForTouchAtPoint:offset:"), lift = NSSelectorFromString("liftUpAtOffset:")
        let name = NSSelectorFromString("initWithName:interfaceOrientation:")
        let add = NSSelectorFromString("addPointerEventPath:")
        let turned = "interfaceOrientation"
        let alloc = NSSelectorFromString("alloc")
        let portrait = UIInterfaceOrientation.portrait.rawValue
        guard device.responds(to: synthesizer), springboard.responds(to: NSSelectorFromString(turned)),
              (springboard.value(forKey: turned) as? NSNumber)?.intValue == portrait,
              let player = device.perform(synthesizer)?.takeUnretainedValue() as? NSObject, player.responds(to: send),
              let pathClass = NSClassFromString("XCPointerEventPath"),
              let recordClass = NSClassFromString("XCSynthesizedEventRecord"),
              class_getInstanceMethod(pathClass, start) != nil, class_getInstanceMethod(pathClass, lift) != nil,
              class_getInstanceMethod(recordClass, name) != nil, class_getInstanceMethod(recordClass, add) != nil
        else { return nil }

        // Their arguments are not all objects, so they are called by address.
        typealias Start = @convention(c) (Unmanaged<AnyObject>, Selector, CGPoint, Double) -> Unmanaged<AnyObject>
        typealias Lift = @convention(c) (AnyObject, Selector, Double) -> Void
        typealias Name = @convention(c) (Unmanaged<AnyObject>, Selector, NSString, Int) -> Unmanaged<AnyObject>
        typealias Add = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        typealias Send = @convention(c) (NSObject, Selector, AnyObject,
                                         @escaping @convention(block) (Bool, NSError?) -> Void) -> Void
        func call<F>(_ type: AnyClass, _ selector: Selector, as: F.Type) -> F {
            unsafeBitCast(class_getMethodImplementation(type, selector), to: F.self)
        }

        guard let blank = (recordClass as AnyObject).perform(alloc) else { return nil }
        let record = call(recordClass, name, as: Name.self)(blank, name, "tap", portrait).takeRetainedValue()
        var down = 0.0
        for (number, point) in points.enumerated() {
            guard let blank = (pathClass as AnyObject).perform(alloc) else { return nil }
            // Down for five thousandths of a second, the next one as long after.
            // The same spot again waits longer, or an app may count two presses as one.
            if number > 0 { down += point == points[number - 1] ? 0.1 : 0.01 }
            let path = call(pathClass, start, as: Start.self)(blank, start, point, down).takeRetainedValue()
            call(pathClass, lift, as: Lift.self)(path, lift, down + 0.005)
            call(recordClass, add, as: Add.self)(record, add, path)
        }
        let sent = Sent(last: down)
        unsafeBitCast(player.method(for: send), to: Send.self)(player, send, record) { played, error in
            if !played || error != nil {
                NSLog("AutoEngine: touch refused: %@", error?.localizedDescription ?? "no reason given")
                sent.outcome.refused = true
            }
            sent.finished.signal()
        }
        return sent
    }
}

/// Private XCTest behaviour, looked up at run time so a missing symbol is
/// skipped rather than fatal.
enum XCTestTweaks {
    static func apply() {
        // A test that runs for hours would otherwise record the screen the whole time.
        UserDefaults.standard.register(defaults: ["DisableDiagnosticScreenRecordings": true,
                                                  "DisableDiagnosticScreenshots": true])
        skipIdleWaits()
    }

    /// XCTest waits for an app to stop animating before and after every step,
    /// which costs seconds. The agent reads the screen after each step anyway.
    private static func skipIdleWaits() {
        guard let process = NSClassFromString("XCUIApplicationProcess") else { return }
        let one = NSSelectorFromString("waitForQuiescenceIncludingAnimationsIdle:")
        if let method = class_getInstanceMethod(process, one) {
            let block: @convention(block) (AnyObject, Bool) -> Void = { _, _ in }
            method_setImplementation(method, imp_implementationWithBlock(block))
            return
        }
        let two = NSSelectorFromString("waitForQuiescenceIncludingAnimationsIdle:isPreEvent:")
        if let method = class_getInstanceMethod(process, two) {
            let block: @convention(block) (AnyObject, Bool, Bool) -> Void = { _, _, _ in }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }
}
