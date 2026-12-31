import Foundation

/// Brings the engine into this app: Apple's test framework from the developer
/// image, then the engine's own test bundle, which the setup script puts in the app.
@MainActor
enum EngineLoader {
    private static let xctest = "/System/Developer/Library/Frameworks/XCTest.framework/XCTest"

    /// Nil once the engine has been asked to start, otherwise why it can't be.
    static func start() -> String? {
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let bundle = Bundle(url: plugins.appendingPathComponent("AutoEngine.xctest")) else {
            return "This build has no engine in it. On a Mac, run scripts/setup-phone.sh."
        }
        guard dlopen(xctest, RTLD_NOW) != nil else {
            return "The engine needs Apple's developer image. After a restart, connect LocalDevVPN and tap Start again."
        }
        do { try bundle.loadAndReturnError() } catch {
            return "The engine didn't load: \(error.localizedDescription)"
        }
        guard let host = NSClassFromString("AutoEngineHost") as? NSObject.Type else {
            return "This build's engine is out of date. On a Mac, run scripts/setup-phone.sh."
        }
        host.perform(NSSelectorFromString("start"))
        return nil
    }
}
