import Foundation

/// Decides when to stop and ask. The model reads whatever is on screen, so this
/// check is in code and does not depend on the model choosing to be careful.
public enum Safety {
    /// Always asked about: these spend, destroy or change something.
    static let alwaysWords = [
        "delete", "remove", "erase", "trash", "pay", "payment", "buy", "purchase", "place order", "order now",
        "confirm", "transfer", "submit", "sign out", "log out", "reset", "unsubscribe", "subscribe", "donate",
        "book now", "checkout", "check out", "call", "install", "allow", "accept", "agree", "block", "report",
    ]

    /// These only put something out there, so the person may stop being asked.
    static let sendingWords = ["send", "post", "publish", "share", "paste"]

    /// Where "Send" sends money.
    static let moneyApps = [
        "com.apple.Passbook", "net.kortina.labs.Venmo", "com.squareup.cash", "com.yourcompany.PPClient",
        "com.zellepay.zelle", "com.revolut.revolut", "com.transferwise.Transferwise",
    ]

    static let messagingApps = [
        "com.apple.MobileSMS", "com.apple.mobilemail", "net.whatsapp.WhatsApp", "ph.telegra.Telegraph",
        "org.whispersystems.signal", "com.hammerandchisel.discord", "com.tinyspeck.chatlyio",
        "com.facebook.Messenger", "net.whatsapp.WhatsAppSMB", "com.burbn.instagram", "com.atebits.Tweetie2", "com.google.Gmail",
    ]

    /// Whole words only, so "Settings" never matches "send" and "Postcode" never matches "post".
    public static func isRisky(label: String) -> Bool {
        alwaysAsks(label: label) || has(label, sendingWords)
    }

    public static func alwaysAsks(label: String) -> Bool { has(label, alwaysWords) }

    private static func has(_ label: String, _ list: [String]) -> Bool {
        let words = " " + label.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ") + " "
        return list.contains { words.contains(" \($0) ") }
    }

    /// Whether a tap needs a yes. Paying and deleting always do. Plain sending
    /// can be waved through, but not where money is involved.
    public static func tapNeedsYes(label: String, screen: ScreenState?, app: String?, askBeforeSending: Bool) -> Bool {
        alwaysAsks(label: label)
            || has(label, sendingWords) && (askBeforeSending || involvesMoney(screen, app: app))
    }

    /// A tap on something that could not be read. Where money is, it may pay;
    /// in a chat or mail app it may send.
    public static func unreadTapNeedsYes(screen: ScreenState?, app: String?, askBeforeSending: Bool) -> Bool {
        involvesMoney(screen, app: app) || askBeforeSending && submitSends(app: app)
    }

    /// What a drag would touch that needs a yes, or nil. Besides dragging onto
    /// or from a button that pays or deletes, a quick sideways swipe on a list
    /// row can delete it, and one where money is can pay ("slide to send").
    public static func dragRisk(_ points: [(x: Int, y: Int)], screen: ScreenState, app: String?,
                                askBeforeSending: Bool) -> String? {
        func under(_ point: (x: Int, y: Int)) -> [ScreenElement] {
            screen.elements.filter {
                $0.type != "Window" && point.x >= $0.x && point.x < $0.x + $0.width
                    && point.y >= $0.y && point.y < $0.y + $0.height
                    && $0.width * $0.height < screen.width * screen.height / 4
            }
        }
        // Every point can be a touch: a stroke that ends where it began is a tap.
        for element in points.flatMap(under)
        where tapNeedsYes(label: element.label, screen: screen, app: app, askBeforeSending: askBeforeSending) {
            return element.label
        }
        // Sideways strokes on a row can add up to deleting it, held first or not.
        var travel = 0
        for (from, to) in zip(points, points.dropFirst()) {
            let across = abs(to.x - from.x)
            guard across > abs(to.y - from.y) else { continue }
            let there = under(from)
            // Some sliders only show up as a nameless cell holding a percentage.
            if there.contains(where: {
                ["Slider", "Picker", "PickerWheel", "SegmentedControl"].contains($0.type)
                    || ($0.type == "Cell" && $0.label.isEmpty && $0.value.hasSuffix("%"))
            }) { continue }
            let row = there.contains {
                $0.type == "Cell" || $0.width >= screen.width * 4 / 5 && (30...screen.height / 6).contains($0.height)
            }
            guard row || involvesMoney(screen, app: app) else { continue }
            travel += across
            if travel > screen.width / 5 { return there.first { !$0.label.isEmpty }?.label ?? "this row" }
        }
        return nil
    }

    public static func isBrowser(_ app: String?) -> Bool { app.map(browsers.contains) ?? true }

    /// A payment app, or an amount of money on the screen.
    public static func involvesMoney(_ screen: ScreenState?, app: String?) -> Bool {
        if app.map(moneyApps.contains) == true { return true }
        let amount = #"[$€£¥₹]\s?\d|\d\s?[€£]|\b(USD|EUR|GBP)\b"#
        return screen?.elements.contains {
            "\($0.label) \($0.value)".range(of: amount, options: .regularExpression) != nil
        } ?? false
    }

    /// Return in a chat or mail app sends the message. An app that cannot be
    /// named might be one.
    public static func submitSends(app: String?) -> Bool {
        app.map(messagingApps.contains) ?? true
    }

    /// Where what is typed can end up at any web address: browsers, and the Home
    /// Screen's search, which opens them.
    static let browsers = [
        "com.apple.mobilesafari", "com.apple.springboard", "com.apple.Spotlight", "com.google.chrome.ios",
        "com.google.GoogleMobile", "org.mozilla.ios.Firefox", "com.microsoft.msedge", "com.brave.ios.browser",
        "com.duckduckgo.mobile.ios", "com.opera.OperaTouch", "org.mozilla.ios.Focus",
    ]

    /// Anything typed there, and an address typed anywhere: other apps open and
    /// preview links too.
    public static func typingLeaves(_ text: String, app: String?) -> Bool {
        let address = #"://|[\p{L}\p{N}-]\.\p{L}{2,}|\d{1,3}(\.\d{1,3}){3}"#
        return (app.map(browsers.contains) ?? true) || text.range(of: address, options: .regularExpression) != nil
    }

    /// Whether these words are part of what the person asked for.
    public static func said(_ text: String, in task: String) -> Bool {
        let wanted = flat(text)
        guard !wanted.isEmpty else { return false }
        // Every character has to be theirs, symbols too, and no word cut short.
        let whole = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: wanted) + #"(?![\p{L}\p{N}])"#
        return flat(task).range(of: whole, options: .regularExpression) != nil
    }

    private static func flat(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Whether a link holds nothing but what the person asked for: a web address
    /// they gave in full, or a map search in their own words.
    public static func asked(_ url: URL, in task: String) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https":
            let wanted = bare(url.absoluteString)
            return task.split(whereSeparator: \.isWhitespace).contains {
                bare($0.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'()<>“”"))) == wanted
            }
        case "maps":
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), (parts.host ?? "").isEmpty,
                  parts.path.isEmpty, parts.fragment == nil, let items = parts.queryItems, !items.isEmpty
            else { return false }
            let search = ["q", "query", "address", "saddr", "daddr"]
            return items.allSatisfy {
                search.contains($0.name) && said(($0.value ?? "").replacingOccurrences(of: "+", with: " "), in: task)
            }
        default:
            return false
        }
    }

    /// An address without the parts people leave out when they say it.
    private static func bare(_ address: String) -> String {
        var text = address.lowercased()
        for prefix in ["https://", "http://", "www."] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }
}

/// The one question the engine is waiting on. An answer counts only for the
/// question it was given to, so a delayed "Allow" cannot approve the next one.
public struct Approval {
    public private(set) var question: String?
    public private(set) var id = 0
    public private(set) var answer: Bool?
    /// The question is whether to carry on after the person took the phone.
    public private(set) var isPause = false

    public init() {}

    public mutating func ask(_ text: String, pause: Bool = false) {
        id += 1; question = text; answer = nil; isPause = pause
    }

    public mutating func reply(_ allow: Bool, to asked: Int) {
        if question != nil, asked == id, answer == nil { answer = allow }
    }

    public mutating func clear() { question = nil; answer = nil; isPause = false }
}
