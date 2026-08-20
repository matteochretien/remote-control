import Foundation

/// One `<D:response>` from a `PROPFIND`: a resource and the properties the
/// server was willing to report for it.
struct WebDAVResource: Equatable {
    /// The href exactly as the server wrote it, still percent-encoded.
    var href: String
    /// The href's path, decoded, with any trailing slash removed. This is what
    /// gets matched against the paths we asked about.
    var path: String
    var isCollection: Bool
    var size: UInt64
    var modified: Date?
    /// True when the server reported no `resourcetype` at all — the property
    /// was missing rather than empty. Kept apart from `isCollection` because
    /// "not a collection" and "wouldn't say" are different answers.
    var resourceTypeReported: Bool
}

/// Parser for the `207 Multi-Status` body a `PROPFIND` comes back with.
///
/// WebDAV bodies are XML with namespaces, and servers disagree about
/// everything the spec left open: the prefix for the `DAV:` namespace (`D:`,
/// `d:`, `lp1:`, none at all), whether hrefs are absolute URLs or paths,
/// whether a collection's href ends in a slash, and how many `propstat` blocks
/// a response is split into. So this leans on `XMLParser`'s namespace
/// processing rather than on prefixes, takes properties only from `propstat`
/// blocks whose status is 2xx, and normalises hrefs down to a plain decoded
/// path.
enum WebDAVMultiStatus {
    /// Parse a multistatus body. Throws only when the document isn't XML at
    /// all — a response with no usable properties simply yields no resources,
    /// since one unreadable entry shouldn't cost you the listing.
    static func parse(_ data: Data) throws -> [WebDAVResource] {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        let collector = Collector()
        parser.delegate = collector
        guard parser.parse() else {
            throw TransferError.operationFailed(
                "The server's reply wasn't valid XML"
                + (parser.parserError.map { " (\($0.localizedDescription))" } ?? "")
                + ". Check the server URL points at a WebDAV endpoint."
            )
        }
        return collector.resources
    }

    /// Turn an href into a decoded, slash-free path for comparison and display.
    ///
    /// An href may be a full URL (`https://host/dav/a%20b/`) or a bare path
    /// (`/dav/a%20b/`), and RFC 4918 allows either. Both reduce to `/dav/a b`.
    static func path(fromHref href: String) -> String {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        var path: String

        if let components = URLComponents(string: trimmed), components.scheme != nil {
            path = components.percentEncodedPath
        } else {
            // A bare path. Strip a query or fragment if one somehow appears —
            // neither is part of the resource's name.
            path = trimmed
            if let cut = path.firstIndex(where: { $0 == "?" || $0 == "#" }) {
                path = String(path[..<cut])
            }
        }

        path = path.removingPercentEncoding ?? path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path.isEmpty ? "/" : path
    }

    /// `getlastmodified` is RFC 1123 by definition, but servers reach for
    /// ISO 8601 often enough (it's what `creationdate` uses) that both are
    /// worth trying before giving up on a date.
    static func date(fromDAVString text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let date = rfc1123.date(from: trimmed) { return date }
        if let date = iso8601.date(from: trimmed) { return date }
        if let date = iso8601NoFraction.date(from: trimmed) { return date }
        return nil
    }

    private static let rfc1123: DateFormatter = {
        let formatter = DateFormatter()
        // Fixed locale and zone: the month and day names are protocol
        // constants, not something to be read in the user's language.
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let iso8601NoFraction = ISO8601DateFormatter()
}

// MARK: - The parse itself

/// Walks the document, assembling one `WebDAVResource` per `<D:response>`.
///
/// The state machine is deliberately small: a response is being built, inside
/// it a propstat is being built, and text accumulates into whichever leaf
/// element is open. Properties are only folded into the response once the
/// propstat's status is known to be a success, which is what keeps a
/// `404 Not Found` block for an unsupported property from zeroing out a size
/// reported correctly in the block next to it.
private final class Collector: NSObject, XMLParserDelegate {
    private(set) var resources: [WebDAVResource] = []

    private static let dav = "DAV:"

    /// Properties gathered from one `<D:propstat>`.
    private struct PropStat {
        var status: String = ""
        var isCollection = false
        var resourceTypeReported = false
        var size: UInt64?
        var modified: Date?
    }

    private var href: String?
    private var inResponse = false
    private var propStat: PropStat?
    private var inResourceType = false
    /// Text of the innermost element, reset every time one opens. Parsers
    /// deliver text in arbitrarily many pieces, so it has to accumulate.
    private var text = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        text = ""
        // Only DAV: elements drive the state machine. A server is free to add
        // its own properties in its own namespace, and those are ignored —
        // including any that happen to be named `collection`.
        guard namespaceURI == Self.dav else { return }

        switch elementName {
        case "response":
            inResponse = true
            href = nil
        case "propstat":
            propStat = PropStat()
        case "resourcetype":
            inResourceType = true
        case "collection":
            if inResourceType { propStat?.isCollection = true }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        defer { text = "" }
        guard namespaceURI == Self.dav else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)

        switch elementName {
        case "href":
            // A propstat has no href of its own; only take the response's.
            if inResponse, propStat == nil, href == nil { href = value }
        case "resourcetype":
            inResourceType = false
            propStat?.resourceTypeReported = true
        case "getcontentlength":
            propStat?.size = UInt64(value)
        case "getlastmodified":
            propStat?.modified = WebDAVMultiStatus.date(fromDAVString: value)
        case "status":
            if propStat != nil { propStat?.status = value }
        case "propstat":
            if let stat = propStat, Self.isSuccess(stat.status) { merge(stat) }
            propStat = nil
        case "response":
            finishResponse()
        default:
            break
        }
    }

    /// Fold one successful propstat into the response being built.
    private var merged = PropStat()

    private func merge(_ stat: PropStat) {
        if stat.resourceTypeReported {
            merged.resourceTypeReported = true
            merged.isCollection = merged.isCollection || stat.isCollection
        }
        if let size = stat.size { merged.size = size }
        if let modified = stat.modified { merged.modified = modified }
    }

    private func finishResponse() {
        defer {
            inResponse = false
            propStat = nil
            merged = PropStat()
            href = nil
        }
        guard let href, !href.isEmpty else { return }
        resources.append(WebDAVResource(
            href: href,
            path: WebDAVMultiStatus.path(fromHref: href),
            isCollection: merged.isCollection,
            // A collection has no length of its own; some servers send one
            // anyway, and it means nothing.
            size: merged.isCollection ? 0 : (merged.size ?? 0),
            modified: merged.modified,
            resourceTypeReported: merged.resourceTypeReported
        ))
    }

    /// `<D:status>HTTP/1.1 200 OK</D:status>` — anything 2xx counts.
    private static func isSuccess(_ status: String) -> Bool {
        guard let code = status.split(separator: " ").compactMap({ Int($0) }).first else {
            // No parsable code. Servers that omit it are answering about
            // properties they did return, so take them at their word.
            return true
        }
        return (200..<300).contains(code)
    }
}
