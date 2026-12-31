import Foundation

/// App names a person would say, mapped to bundle ids.
public enum AppCatalog {
    public static let builtIn: [String: String] = [
        "settings": "com.apple.Preferences", "safari": "com.apple.mobilesafari", "messages": "com.apple.MobileSMS",
        "mail": "com.apple.mobilemail", "phone": "com.apple.mobilephone", "facetime": "com.apple.facetime",
        "camera": "com.apple.camera", "photos": "com.apple.mobileslideshow", "clock": "com.apple.mobiletimer",
        "calendar": "com.apple.mobilecal", "notes": "com.apple.mobilenotes", "reminders": "com.apple.reminders",
        "maps": "com.apple.Maps", "weather": "com.apple.weather", "music": "com.apple.Music",
        "app store": "com.apple.AppStore", "calculator": "com.apple.calculator", "files": "com.apple.DocumentsApp",
        "contacts": "com.apple.MobileAddressBook", "health": "com.apple.Health", "wallet": "com.apple.Passbook",
        "podcasts": "com.apple.podcasts", "books": "com.apple.iBooks", "shortcuts": "com.apple.shortcuts",
        "translate": "com.apple.Translate", "home": "com.apple.Home", "stocks": "com.apple.stocks",
        "voice memos": "com.apple.VoiceMemos", "tv": "com.apple.tv", "find my": "com.apple.findmy",
        "compass": "com.apple.compass", "measure": "com.apple.measure", "fitness": "com.apple.Fitness",
        "freeform": "com.apple.freeform", "news": "com.apple.news", "passwords": "com.apple.Passwords",
        "youtube": "com.google.ios.youtube", "youtube music": "com.google.ios.youtubemusic",
        "gmail": "com.google.Gmail", "google maps": "com.google.Maps", "chrome": "com.google.chrome.ios",
        "google drive": "com.google.Drive", "google": "com.google.GoogleMobile",
        "whatsapp": "net.whatsapp.WhatsApp", "instagram": "com.burbn.instagram", "facebook": "com.facebook.Facebook",
        "messenger": "com.facebook.Messenger", "x": "com.atebits.Tweetie2", "twitter": "com.atebits.Tweetie2",
        "telegram": "ph.telegra.Telegraph", "signal": "org.whispersystems.signal", "discord": "com.hammerandchisel.discord",
        "slack": "com.tinyspeck.chatlyio", "snapchat": "com.toyopagroup.picaboo", "tiktok": "com.zhiliaoapp.musically",
        "reddit": "com.reddit.Reddit", "linkedin": "com.linkedin.LinkedIn", "spotify": "com.spotify.client",
        "netflix": "com.netflix.Netflix", "uber": "com.ubercab.UberClient", "lyft": "com.zimride.instant",
        "amazon": "com.amazon.Amazon", "claude": "com.anthropic.claude", "zoom": "us.zoom.videomeetings",
    ]

    /// `installed` is the phone's own name → bundle id list, when iOS will give it to us.
    public static func resolve(_ name: String, installed: [String: String] = [:]) -> String? {
        var wanted = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let phone = Dictionary(installed.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        // The phone's own name as it stands, so "Cash App" and "Booking.com" are not taken apart.
        if let exact = phone[wanted] { return exact }
        if wanted.hasSuffix(" app") { wanted = String(wanted.dropLast(4)) }
        if wanted.isEmpty { return nil }
        // Already a bundle id.
        if wanted.contains("."), !wanted.contains(" ") { return name.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let exact = phone[wanted] ?? builtIn[wanted] { return exact }
        // "google map" → "google maps": a prefix match, the phone's apps first, then the shortest name.
        guard wanted.count >= 3 else { return nil }
        for list in [phone, builtIn] {
            let near = list.keys.filter { $0.hasPrefix(wanted) }
            if let best = near.min(by: { ($0.count, $0) < ($1.count, $1) }) { return list[best] }
        }
        return nil
    }
}
