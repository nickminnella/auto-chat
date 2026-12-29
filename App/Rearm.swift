import Core
import Foundation
import Network

/// Mounting Apple's developer image from the phone itself. The image does not
/// survive a restart, and without it iOS will not start the engine.
enum Rearm {
    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    /// Where the pairing key is kept. It grants debugging access to the phone,
    /// so it must not travel in backups.
    private static var vault: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pairing", isDirectory: true)
    }
    static var pairing: URL { vault.appendingPathComponent("pairing.plist") }
    /// The Mac puts a new key in Documents; this takes it out of the backups' reach.
    static func securePairing() {
        try? Backups.keepOut("pairing.plist", from: documents, in: vault)
    }
    static var image: URL { documents.appendingPathComponent("ddi", isDirectory: true) }

    static var hasPairing: Bool { FileManager.default.fileExists(atPath: pairing.path) }
    static var hasImage: Bool {
        FileManager.default.fileExists(atPath: image.appendingPathComponent("BuildManifest.plist").path)
    }
    static var isSetUp: Bool { hasPairing && hasImage }

    /// Is LocalDevVPN routing the phone's own debug service back to us?
    static func tunnelIsUp() async -> Bool {
        let connection = NWConnection(host: "10.7.0.1", port: 49152, using: .tcp)
        let queue = DispatchQueue(label: "autochat.probe")
        final class Once: @unchecked Sendable { var done = false } // touched only on the queue
        let once = Once()
        return await withCheckedContinuation { continuation in
            @Sendable func finish(_ up: Bool) {
                if once.done { return }
                once.done = true
                connection.cancel()
                continuation.resume(returning: up)
            }
            connection.stateUpdateHandler = { state in
                if case .ready = state { finish(true) }
                if case .failed = state { finish(false) }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1.5) { finish(false) }
        }
    }

    /// "mounted", "already" or "error: …".
    static func arm() async -> String {
        securePairing()
        let pairingPath = pairing.path, imagePath = image.path
        return await Task.detached(priority: .userInitiated) {
            guard let raw = autochat_arm(pairingPath, imagePath) else { return "error: no answer" }
            defer { autochat_free(raw) }
            return String(cString: raw)
        }.value
    }
}
