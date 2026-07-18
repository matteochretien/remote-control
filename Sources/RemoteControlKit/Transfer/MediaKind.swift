import Foundation
import UniformTypeIdentifiers

/// Decides which files are worth streaming rather than downloading.
public enum MediaKind {
    /// Audio and video play fine from a seekable URL, so they can start
    /// immediately instead of waiting for a full download. Everything else
    /// (documents, archives, code) is small enough or must be complete to be
    /// useful, so it's downloaded.
    public static func isStreamable(_ name: String) -> Bool {
        guard let type = type(of: name) else { return false }
        return type.conforms(to: .audiovisualContent)
            || type.conforms(to: .movie)
            || type.conforms(to: .audio)
    }

    /// MIME type for the HTTP response, so the player picks the right demuxer.
    public static func contentType(for name: String) -> String {
        type(of: name)?.preferredMIMEType ?? "application/octet-stream"
    }

    private static func type(of name: String) -> UTType? {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        return UTType(filenameExtension: ext)
    }
}
