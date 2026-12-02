import Foundation

/// Switchboard's folder in Application Support: sessions, hook socket and
/// helper, handovers, health log. Debug builds use their own, so launching one
/// never resumes the installed app's sessions or takes over its hook socket.
enum AppSupport {
    #if DEBUG
    static let folderName = "Switchboard Debug"
    #else
    static let folderName = "Switchboard"
    #endif

    static func directory(fileManager: FileManager = .default) throws -> URL {
        try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }
}
