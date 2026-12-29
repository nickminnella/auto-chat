import Foundation
import ObjectiveC.runtime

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
