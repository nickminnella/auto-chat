import Core
import CoreGraphics
import Foundation
import ImageIO

/// An iPhone on a USB cable, iOS 27 or later. The Rust helper in ../Phone speaks
/// Apple's remote touch to it; this asks that helper, one line of JSON at a time.
public final class Device: Glass {
    private let udid: String
    private let helper: Helper
    public private(set) var size = CGSize.zero

    public init(udid: String, helper path: String) throws {
        self.udid = udid
        helper = Helper(path: path, arguments: ["serve", udid],
                        silent: "The iPhone stopped answering. Check that it is unlocked, and its cable or Tailscale.") { _ in
            "Couldn't reach the iPhone. Unlock it, and plug it in or turn on Tailscale on it."
        }
        try helper.connect()
        guard let shot = try screenshot() else { throw ModelError("The iPhone gave no picture of its screen.") }
        let scale = shot.scale ?? (shot.image.width >= 1000 ? 3 : 2)
        size = CGSize(width: CGFloat(shot.image.width) / scale, height: CGFloat(shot.image.height) / scale)
    }

    private func screenshot() throws -> (image: CGImage, scale: CGFloat?)? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("autochat-\(udid).img")
        defer { try? FileManager.default.removeItem(at: file) }
        let reply = try helper.ask("screenshot", ["path": file.path])
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return (image, (reply["scale"] as? NSNumber).map { CGFloat($0.doubleValue) })
    }

    // The phone gives no element tree this way, so the picture is read instead.
    public var hasElements: Bool { false }
    public func elements() -> [RawElement]? { nil }

    public func picture() -> CGImage? {
        do { return try screenshot()?.image } catch {
            NSLog("autochat: screenshot: %@", error.localizedDescription)
            return nil
        }
    }

    public func frontApp() -> String? { (try? helper.ask("front"))?["bundle"] as? String }

    public func stroke(_ points: [(at: CGPoint, time: TimeInterval)]) {
        helper.tell("touch", ["points": points.map { [$0.at.x / size.width, $0.at.y / size.height, $0.time * 1000] }])
    }

    public func key(_ usage: UInt32, modifiers: [UInt32]) { helper.tell("key", ["usage": usage, "modifiers": modifiers]) }
    public func home() { helper.tell("home") }
    public func launch(_ bundle: String) throws { try helper.ask("launch", ["bundle": bundle]) }
    public func open(_ url: URL) throws { try helper.ask("open_url", ["url": url.absoluteString]) }
    public func copy(_ text: String) throws { try helper.ask("clipboard", ["text": text]) }
    public func installedApps() -> [String: String] { (try? helper.ask("apps"))?["apps"] as? [String: String] ?? [:] }
}
