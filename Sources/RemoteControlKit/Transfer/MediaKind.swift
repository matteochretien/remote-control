import Foundation
import UniformTypeIdentifiers

/// Decides which files are worth streaming rather than downloading.
public enum MediaKind {
    /// Audio and video play fine from a seekable URL, so they can start
    /// immediately instead of waiting for a full download. Everything else
    /// (documents, archives, code) is small enough or must be complete to be
    /// useful, so it's downloaded.
    public static func isStreamable(_ name: String) -> Bool {
        // ".ts" is registered as an MPEG transport stream, but on a developer's
        // machine it is almost always TypeScript — and the app registered to
        // open it is an editor, which would be handed a stream URL it can't
        // use. Ambiguous enough that the safe answer is "not media".
        if ambiguousExtensions.contains(fileExtension(of: name)) { return false }

        if let type = type(of: name),
           type.conforms(to: .audiovisualContent)
            || type.conforms(to: .movie)
            || type.conforms(to: .audio) {
            return true
        }
        // Some containers only resolve to a UTType when a player that declares
        // them is installed (.mkv maps to io.iina.mkv, for instance), so don't
        // let the presence of a third-party app decide whether we stream.
        return knownTypes[fileExtension(of: name)] != nil
    }

    /// MIME type for the HTTP response, so the player picks the right demuxer.
    public static func contentType(for name: String) -> String {
        let ext = fileExtension(of: name)
        // Prefer our own table: several container types have a registered
        // UTType with no preferredMIMEType at all (.mkv, .ts, .m2ts).
        if let known = knownTypes[ext] { return known }
        return type(of: name)?.preferredMIMEType ?? "application/octet-stream"
    }

    /// Extensions that mean something else far more often than they mean media.
    private static let ambiguousExtensions: Set<String> = ["ts"]

    /// Containers macOS either doesn't type, or types without a MIME mapping.
    private static let knownTypes: [String: String] = [
        "mkv": "video/x-matroska",
        "webm": "video/webm",
        "avi": "video/x-msvideo",
        "flv": "video/x-flv",
        "wmv": "video/x-ms-wmv",
        "ts": "video/mp2t",
        "m2ts": "video/mp2t",
        "mts": "video/mp2t",
        "ogv": "video/ogg",
        "opus": "audio/opus",
        "flac": "audio/flac",
        "ogg": "audio/ogg",
        "wma": "audio/x-ms-wma",
        "aiff": "audio/aiff",
        "ape": "audio/x-ape",
    ]

    private static func fileExtension(of name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    /// The content type of `name`, used to find the app that should play it.
    public static func utType(for name: String) -> UTType? {
        type(of: name)
    }

    private static func type(of name: String) -> UTType? {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        return UTType(filenameExtension: ext)
    }
}
