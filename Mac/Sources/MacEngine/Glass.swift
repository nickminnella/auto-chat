import CoreGraphics
import Foundation

/// A screen this Mac can see and touch: a booted simulator, or an iPhone on a cable.
/// Positions are in points from the top left.
public protocol Glass: AnyObject {
    var size: CGSize { get }
    /// The accessibility elements of the app in front. Nil if this screen gives none,
    /// and what is on it has to be read from its picture.
    func elements() -> [RawElement]?
    var hasElements: Bool { get }
    /// Returns once the picture has stopped moving. False if this screen can't tell.
    func waitUntilStill() -> Bool
    /// The screen as it is now.
    func picture() -> CGImage?
    /// The app in front, "com.apple.springboard" for the Home Screen, nil if unknown.
    func frontApp() -> String?
    /// One finger: down at the first point, through the rest at their times, then up.
    func stroke(_ points: [(at: CGPoint, time: TimeInterval)])
    /// One keyboard key, by HID usage, with modifier keys held.
    func key(_ usage: UInt32, modifiers: [UInt32])
    func home()
    func launch(_ bundle: String) throws
    func open(_ url: URL) throws
    func copy(_ text: String) throws
    /// Display name to bundle id.
    func installedApps() -> [String: String]
}

public extension Glass {
    func waitUntilStill() -> Bool { false }
}

/// An element as the accessibility service describes it.
public struct RawElement: Equatable {
    public var role: String
    public var subrole: String
    public var label: String
    public var value: String
    public var frame: CGRect
    public var enabled: Bool
    public var focused: Bool

    public init(role: String, subrole: String = "", label: String = "", value: String = "", frame: CGRect,
                enabled: Bool = true, focused: Bool = false) {
        self.role = role; self.subrole = subrole; self.label = label; self.value = value
        self.frame = frame; self.enabled = enabled; self.focused = focused
    }
}
