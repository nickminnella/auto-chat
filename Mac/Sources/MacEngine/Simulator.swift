import Core
import CoreGraphics
import Foundation
import ImageIO
import Darwin

/// A booted simulator on this Mac. The Rust helper in ../Sim touches it and reads its
/// screen; the rest goes through simctl.
public final class Simulator: Glass {
    private let udid: String
    private let helper: Helper
    /// Bundle ids of the processes seen so far.
    private var bundles: [Int32: String] = [:]
    public private(set) var size = CGSize.zero

    public init(udid: String, helper path: String) throws {
        self.udid = udid
        helper = Helper(path: path, arguments: ["serve", udid], silent: "The simulator stopped answering.") { why in
            why ?? "Couldn't reach the simulator."
        }
        let hello = try helper.connect()
        guard let width = (hello["width"] as? NSNumber)?.doubleValue, width > 0,
              let height = (hello["height"] as? NSNumber)?.doubleValue, height > 0
        else { throw ModelError("The simulator didn't say how big its screen is.") }
        size = CGSize(width: width, height: height)
    }

    public var hasElements: Bool { true }

    // A simulator is slow to answer just after it starts or an app opens, and for longer
    // on a busy Mac. So it is asked again, and "can't tell yet" isn't taken for an answer.

    /// Holds up until the simulator can be read, so that the first task finds it awake.
    public func waitUntilReady(within seconds: TimeInterval = 90) {
        guard frontPid(within: seconds) != nil else { return }
        _ = elements()
    }

    /// The process in front, or nil if it still can't be told after that long.
    func frontPid(within seconds: TimeInterval) -> Int32? {
        again(within: seconds) {
            let pid = ((try? helper.ask("front"))?["pid"] as? NSNumber)?.int32Value ?? 0
            return pid > 0 ? pid : nil
        }
    }

    private func again<T>(within seconds: TimeInterval, _ ask: () -> T?) -> T? {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if let answer = ask() { return answer }
            if Date() >= deadline { return nil }
            Thread.sleep(forTimeInterval: 0.3)
        }
    }

    @discardableResult
    private func simctl(_ arguments: [String], input: Data? = nil) throws -> Data {
        try run("/usr/bin/xcrun", ["simctl"] + arguments, input: input)
    }

    public func elements() -> [RawElement]? {
        // A long list can take seconds the first time, one answer per element.
        let answer: [String: Any]? = again(within: 20) {
            do { return try helper.ask("elements", within: 60) } catch {
                NSLog("autochat: elements: %@", error.localizedDescription)
                return nil
            }
        }
        guard let reply = answer else { return nil }
        return (reply["elements"] as? [[String: Any]])?.map { entry in
            func text(_ key: String) -> String { entry[key] as? String ?? "" }
            func number(_ key: String) -> Double { (entry[key] as? NSNumber)?.doubleValue ?? 0 }
            let label = [text("label"), text("title"), text("placeholder")].first { !$0.isEmpty } ?? ""
            return RawElement(role: text("role"), subrole: text("subrole"), label: label, value: text("value"),
                              frame: CGRect(x: number("x"), y: number("y"), width: number("w"), height: number("h")),
                              enabled: (entry["enabled"] as? NSNumber)?.boolValue ?? true,
                              focused: (entry["focused"] as? NSNumber)?.boolValue ?? false)
        }
    }

    public func frontApp() -> String? {
        guard let pid = frontPid(within: 8) else { return nil }
        if let known = bundles[pid] { return known }
        // A simulator's apps are processes of this Mac: the app folder around one says which it is.
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        let folder = URL(fileURLWithPath: String(cString: path)).deletingLastPathComponent()
        guard let info = NSDictionary(contentsOf: folder.appendingPathComponent("Info.plist")),
              let bundle = info["CFBundleIdentifier"] as? String else { return nil }
        bundles[pid] = bundle
        return bundle
    }

    public func waitUntilStill() -> Bool { (try? helper.ask("still")) != nil }

    public func picture() -> CGImage? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("autochat-\(udid).jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        // The helper copies the picture in milliseconds; simctl takes most of a second.
        let copied = (try? helper.ask("picture", ["path": file.path])) != nil
        guard copied || (try? simctl(["io", udid, "screenshot", "--type=jpeg", file.path])) != nil,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    public func stroke(_ points: [(at: CGPoint, time: TimeInterval)]) {
        helper.tell("touch", ["points": points.map { [$0.at.x / size.width, $0.at.y / size.height, $0.time * 1000] }])
    }

    public func key(_ usage: UInt32, modifiers: [UInt32]) { helper.tell("key", ["usage": usage, "modifiers": modifiers]) }
    public func home() { helper.tell("home") }

    public func launch(_ bundle: String) throws {
        // Asking CoreSimulator directly is much quicker than starting simctl.
        do { try helper.ask("launch", ["bundle": bundle]) } catch { try simctl(["launch", udid, bundle]) }
    }

    public func open(_ url: URL) throws { try simctl(["openurl", udid, url.absoluteString]) }

    public func copy(_ text: String) throws {
        let text = Data(text.utf8)
        // The first copy after a start can time out while the pasteboard service wakes.
        do { try simctl(["pbcopy", udid], input: text) } catch { try simctl(["pbcopy", udid], input: text) }
    }

    public func installedApps() -> [String: String] {
        guard let listed = try? simctl(["listapps", udid]),
              let apps = try? PropertyListSerialization.propertyList(from: listed, format: nil) as? [String: [String: Any]]
        else { return [:] }
        var names: [String: String] = [:]
        for (bundle, about) in apps {
            let name = about["CFBundleDisplayName"] as? String ?? about["CFBundleName"] as? String ?? ""
            let tags = about["SBAppTags"] as? [String] ?? []
            if !name.isEmpty, !tags.contains("hidden") { names[name] = bundle }
        }
        return names
    }
}
