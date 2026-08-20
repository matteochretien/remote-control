import Testing
import Foundation
@testable import RemoteControlKit

// MARK: - Fixtures
//
// Real bodies from the three server families that behave differently: Nextcloud
// (lowercase `d:` prefix, hrefs under a long base path, a 404 propstat next to
// the 200 one), Apache mod_dav (uppercase `D:`, an extra namespace with its own
// prefix, absolute-URL hrefs), and a minimal server that uses no prefix at all
// and puts DAV: on as the default namespace.

private let nextcloudBody = """
<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns" xmlns:oc="http://owncloud.org/ns">
  <d:response>
    <d:href>/remote.php/dav/files/alice/Photos/</d:href>
    <d:propstat>
      <d:prop>
        <d:resourcetype><d:collection/></d:resourcetype>
        <d:getlastmodified>Wed, 12 Mar 2025 10:04:11 GMT</d:getlastmodified>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
    <d:propstat>
      <d:prop><d:getcontentlength/></d:prop>
      <d:status>HTTP/1.1 404 Not Found</d:status>
    </d:propstat>
  </d:response>
  <d:response>
    <d:href>/remote.php/dav/files/alice/Photos/Holiday%202024/</d:href>
    <d:propstat>
      <d:prop>
        <d:resourcetype><d:collection/></d:resourcetype>
        <d:getlastmodified>Thu, 13 Mar 2025 09:00:00 GMT</d:getlastmodified>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
  <d:response>
    <d:href>/remote.php/dav/files/alice/Photos/sunset.jpg</d:href>
    <d:propstat>
      <d:prop>
        <d:resourcetype/>
        <d:getcontentlength>2847362</d:getcontentlength>
        <d:getlastmodified>Fri, 14 Mar 2025 18:22:05 GMT</d:getlastmodified>
      </d:prop>
      <d:status>HTTP/1.1 200 OK</d:status>
    </d:propstat>
  </d:response>
</d:multistatus>
"""

private let apacheBody = """
<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:" xmlns:ns0="DAV:">
  <D:response xmlns:lp1="DAV:" xmlns:lp2="http://apache.org/dav/props/">
    <D:href>https://dav.example.com:8443/share/</D:href>
    <D:propstat>
      <D:prop>
        <lp1:resourcetype><D:collection/></lp1:resourcetype>
        <lp1:getlastmodified>Mon, 03 Feb 2025 07:15:00 GMT</lp1:getlastmodified>
        <lp2:executable>T</lp2:executable>
      </D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
  <D:response xmlns:lp1="DAV:">
    <D:href>https://dav.example.com:8443/share/notes%20%26%20plans.txt</D:href>
    <D:propstat>
      <D:prop>
        <lp1:resourcetype/>
        <lp1:getcontentlength>1024</lp1:getcontentlength>
        <lp1:getlastmodified>Mon, 03 Feb 2025 07:14:59 GMT</lp1:getlastmodified>
      </D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
</D:multistatus>
"""

private let defaultNamespaceBody = """
<?xml version="1.0"?>
<multistatus xmlns="DAV:">
  <response>
    <href>/dav/</href>
    <propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat>
  </response>
  <response>
    <href>/dav/rapport%20final.pdf</href>
    <propstat>
      <prop>
        <resourcetype/>
        <getcontentlength>512</getcontentlength>
        <getlastmodified>2025-03-14T18:22:05Z</getlastmodified>
      </prop>
      <status>HTTP/1.1 200 OK</status>
    </propstat>
  </response>
</multistatus>
"""

// MARK: - Multistatus parsing

@Test func parsesNextcloudListing() throws {
    let resources = try WebDAVMultiStatus.parse(Data(nextcloudBody.utf8))
    #expect(resources.count == 3)

    // The collection itself, with its trailing slash taken off.
    #expect(resources[0].path == "/remote.php/dav/files/alice/Photos")
    #expect(resources[0].isCollection)

    // A percent-encoded space in a folder name is decoded once.
    #expect(resources[1].path == "/remote.php/dav/files/alice/Photos/Holiday 2024")
    #expect(resources[1].isCollection)
    #expect(resources[1].size == 0)

    #expect(resources[2].path == "/remote.php/dav/files/alice/Photos/sunset.jpg")
    #expect(!resources[2].isCollection)
    #expect(resources[2].size == 2_847_362)
    #expect(resources[2].modified != nil)
}

@Test func ignoresPropertiesFromFailedPropstatBlocks() throws {
    // Nextcloud answers `getcontentlength` on a folder with its own 404
    // propstat. Nothing in that block may reach the entry.
    let resources = try WebDAVMultiStatus.parse(Data(nextcloudBody.utf8))
    #expect(resources[0].size == 0)
    #expect(resources[0].isCollection)
}

@Test func parsesApacheListingWithForeignPrefixes() throws {
    let resources = try WebDAVMultiStatus.parse(Data(apacheBody.utf8))
    #expect(resources.count == 2)
    // A full URL href reduces to its path.
    #expect(resources[0].path == "/share")
    #expect(resources[0].isCollection)
    #expect(resources[1].path == "/share/notes & plans.txt")
    #expect(!resources[1].isCollection)
    #expect(resources[1].size == 1024)
}

@Test func parsesDAVAsTheDefaultNamespace() throws {
    let resources = try WebDAVMultiStatus.parse(Data(defaultNamespaceBody.utf8))
    #expect(resources.count == 2)
    #expect(resources[0].isCollection)
    #expect(resources[1].path == "/dav/rapport final.pdf")
    #expect(resources[1].size == 512)
    // An ISO 8601 date where RFC 1123 was expected is still a date.
    #expect(resources[1].modified != nil)
}

@Test func ignoresCollectionElementFromAnotherNamespace() throws {
    // A server property that happens to be called `collection` must not turn a
    // file into a folder.
    let body = """
    <?xml version="1.0"?>
    <d:multistatus xmlns:d="DAV:" xmlns:x="http://example.com/ns">
      <d:response>
        <d:href>/dav/report.txt</d:href>
        <d:propstat>
          <d:prop>
            <d:resourcetype><x:collection/></d:resourcetype>
            <d:getcontentlength>7</d:getcontentlength>
          </d:prop>
          <d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat>
      </d:response>
    </d:multistatus>
    """
    let resources = try WebDAVMultiStatus.parse(Data(body.utf8))
    #expect(resources.count == 1)
    #expect(!resources[0].isCollection)
    #expect(resources[0].size == 7)
}

@Test func rejectsBodiesThatArentXML() {
    // What a server that isn't a WebDAV endpoint sends back.
    let html = Data("<!DOCTYPE html><html><body><h1>It works!</h1>".utf8)
    #expect(throws: TransferError.self) { try WebDAVMultiStatus.parse(html) }
}

@Test func parsesAnEmptyMultistatus() throws {
    let body = Data(#"<?xml version="1.0"?><d:multistatus xmlns:d="DAV:"/>"#.utf8)
    #expect(try WebDAVMultiStatus.parse(body).isEmpty)
}

// MARK: - Hrefs

@Test func hrefPathsAreNormalised() {
    #expect(WebDAVMultiStatus.path(fromHref: "/dav/a/") == "/dav/a")
    #expect(WebDAVMultiStatus.path(fromHref: "/dav/a") == "/dav/a")
    #expect(WebDAVMultiStatus.path(fromHref: "https://h/dav/a/") == "/dav/a")
    #expect(WebDAVMultiStatus.path(fromHref: "https://h:8443/dav/a b") == "/dav/a b")
    #expect(WebDAVMultiStatus.path(fromHref: "/dav/caf%C3%A9.txt") == "/dav/café.txt")
    #expect(WebDAVMultiStatus.path(fromHref: "  /dav/x  ") == "/dav/x")
    #expect(WebDAVMultiStatus.path(fromHref: "/") == "/")
}

// MARK: - Dates

@Test func parsesBothDateFormatsServersUse() {
    let rfc1123 = WebDAVMultiStatus.date(fromDAVString: "Fri, 14 Mar 2025 18:22:05 GMT")
    #expect(rfc1123 != nil)
    let iso = WebDAVMultiStatus.date(fromDAVString: "2025-03-14T18:22:05Z")
    #expect(iso != nil)
    // Both spellings of the same instant agree.
    #expect(abs(rfc1123!.timeIntervalSince(iso!)) < 1)

    #expect(WebDAVMultiStatus.date(fromDAVString: "not a date") == nil)
    #expect(WebDAVMultiStatus.date(fromDAVString: "") == nil)
}

// MARK: - URL building

private func davConnection(
    basePath: String? = "/remote.php/dav/files/alice",
    host: String = "cloud.example.com",
    port: Int? = nil,
    useTLS: Bool = true
) -> Connection {
    Connection(
        name: "dav",
        proto: .webdav,
        host: host,
        port: port,
        username: "alice",
        authKind: .password,
        basePath: basePath,
        useTLS: useTLS
    )
}

@Test func buildsURLsUnderTheBasePath() async throws {
    let client = WebDAVClient(connection: davConnection(), secret: "pw")

    let file = try await client.url(for: "/Photos/sunset.jpg", isDirectory: false)
    #expect(file.absoluteString
        == "https://cloud.example.com/remote.php/dav/files/alice/Photos/sunset.jpg")

    // A collection is addressed with a trailing slash, or servers redirect.
    let folder = try await client.url(for: "/Photos", isDirectory: true)
    #expect(folder.absoluteString
        == "https://cloud.example.com/remote.php/dav/files/alice/Photos/")

    // The root of the connection is the base path itself.
    let root = try await client.url(for: "/", isDirectory: true)
    #expect(root.absoluteString == "https://cloud.example.com/remote.php/dav/files/alice/")
}

@Test func encodesEachPathComponentSeparately() async throws {
    let client = WebDAVClient(connection: davConnection(basePath: "/dav"), secret: "pw")

    let spaced = try await client.url(for: "/Holiday 2024/a b.jpg", isDirectory: false)
    #expect(spaced.absoluteString == "https://cloud.example.com/dav/Holiday%202024/a%20b.jpg")

    // A `#` or `?` in a filename must not start a fragment or a query.
    let awkward = try await client.url(for: "/notes #1?draft.txt", isDirectory: false)
    #expect(awkward.absoluteString == "https://cloud.example.com/dav/notes%20%231%3Fdraft.txt")

    let accented = try await client.url(for: "/café/résumé.pdf", isDirectory: false)
    #expect(accented.absoluteString
        == "https://cloud.example.com/dav/caf%C3%A9/r%C3%A9sum%C3%A9.pdf")
}

@Test func pathsCantEscapeTheBasePath() async throws {
    let client = WebDAVClient(connection: davConnection(), secret: "pw")

    // `..` is resolved before the URL is built, and can't climb past the root.
    let escaped = try await client.url(for: "/Photos/../../../etc/passwd", isDirectory: false)
    #expect(escaped.absoluteString
        == "https://cloud.example.com/remote.php/dav/files/alice/etc/passwd")

    let climbed = try await client.url(for: "/../..", isDirectory: true)
    #expect(climbed.absoluteString == "https://cloud.example.com/remote.php/dav/files/alice/")
}

@Test func onlyNonDefaultPortsAppearInTheURL() async throws {
    let implicit = WebDAVClient(connection: davConnection(basePath: nil), secret: "pw")
    #expect(try await implicit.url(for: "/x", isDirectory: false).absoluteString
        == "https://cloud.example.com/x")

    let plain = WebDAVClient(
        connection: davConnection(basePath: nil, port: 80, useTLS: false), secret: "pw"
    )
    #expect(try await plain.url(for: "/x", isDirectory: false).absoluteString
        == "http://cloud.example.com/x")

    let odd = WebDAVClient(connection: davConnection(basePath: "/dav", port: 8443), secret: "pw")
    #expect(try await odd.url(for: "/x", isDirectory: false).absoluteString
        == "https://cloud.example.com:8443/dav/x")
}

@Test func handlesIPv6Hosts() async throws {
    let client = WebDAVClient(
        connection: davConnection(basePath: "/dav", host: "fd00::1", port: 8080), secret: "pw"
    )
    #expect(try await client.url(for: "/x", isDirectory: false).absoluteString
        == "https://[fd00::1]:8080/dav/x")
}

@Test func basePathIsTidiedIntoShape() {
    #expect(davConnection(basePath: "dav/files/").normalizedBasePath == "/dav/files")
    #expect(davConnection(basePath: "/dav/files").normalizedBasePath == "/dav/files")
    #expect(davConnection(basePath: "/").normalizedBasePath == "")
    #expect(davConnection(basePath: "  ").normalizedBasePath == "")
    #expect(davConnection(basePath: nil).normalizedBasePath == "")
}

// MARK: - Statuses

@Test func transientStatusesAreWorthRetrying() {
    #expect(WebDAVStatus.error(503, method: "GET", path: "/a").isTransient)
    #expect(WebDAVStatus.error(429, method: "PUT", path: "/a").isTransient)
    // A refusal is a refusal however many times you ask.
    #expect(!WebDAVStatus.error(403, method: "GET", path: "/a").isTransient)
    #expect(!WebDAVStatus.error(404, method: "GET", path: "/a").isTransient)
    #expect(!WebDAVStatus.error(507, method: "PUT", path: "/a").isTransient)
}

@Test func statusesMapOntoTheRightFailures() {
    #expect(WebDAVStatus.error(401, method: "PROPFIND", path: "/a")
        == .authenticationFailed("The server rejected the credentials for this connection."))
    if case .permissionDenied = WebDAVStatus.error(403, method: "GET", path: "/a") {} else {
        Issue.record("403 should read as permission denied, so the UI can offer what it offers")
    }
    #expect(WebDAVStatus.isSuccess(207))
    #expect(WebDAVStatus.isSuccess(204))
    #expect(!WebDAVStatus.isSuccess(301))
}

@Test func errorMessagesQuoteWhatTheServerSaid() {
    let body = Data("<d:error><s:message>Quota exceeded</s:message></d:error>".utf8)
    let message = WebDAVStatus.error(507, method: "PUT", path: "/big.iso", body: body)
        .errorDescription ?? ""
    #expect(message.contains("big.iso"))
    #expect(message.contains("Quota exceeded"))
}

@Test func transportFailuresAreToldApartFromRefusals() {
    let host = "cloud.example.com"
    let timedOut = WebDAVStatus.error(
        fromTransport: URLError(.timedOut), host: host
    ) as? TransferError
    #expect(timedOut?.isTransient == true)

    let untrusted = WebDAVStatus.error(
        fromTransport: URLError(.serverCertificateUntrusted), host: host
    ) as? TransferError
    #expect(untrusted?.errorDescription?.contains("certificate") == true)

    // Cancellation is never a failure to report or retry.
    #expect(WebDAVStatus.error(fromTransport: URLError(.cancelled), host: host)
        is CancellationError)
}

// MARK: - Protocol capabilities

@Test func webDAVAdvertisesWhatItCanActuallyDo() {
    let proto = ConnectionProtocol.webdav
    // Ranges make split downloads work; there's no ranged write in the spec.
    #expect(proto.supportsSegmentedDownload)
    #expect(!proto.supportsSegmentedUpload)
    #expect(proto.usesBasePath)
    #expect(proto.usesTLSChoice)
    #expect(!proto.usesShare)
    #expect(!proto.supportsAgent)
    #expect(proto.defaultPort(secure: true) == 443)
    #expect(proto.defaultPort(secure: false) == 80)
    #expect(AuthKind.available(for: .webdav) == [.password, .token, .anonymous])
    // Only the protocols that have one get a TLS choice.
    #expect(!ConnectionProtocol.sftp.usesTLSChoice)
}

@Test func webDAVClientOffersTheOptionalCapabilities() {
    let client: TransferClient = TransferClientFactory.make(
        for: davConnection(), secret: "pw"
    )
    #expect(client is WebDAVClient)
    // These casts are how FileAccess decides what a connection can do, so they
    // are the thing worth asserting rather than the conformances themselves.
    #expect(client is RandomAccessReadable)
    #expect(client is RangedFileDownloadable)
    // One request per player request when streaming, not one per chunk.
    #expect(client is RangeStreamable)
    #expect(client is ServerSideCopyable)
    #expect(client is FolderMeasurable)
    // WebDAV has no sudo, and no way to write part of a file.
    #expect(!(client is ElevatableClient))
    #expect(!(client is RandomAccessWritable))
}

@Test func connectionsSurviveAFileWrittenBeforeWebDAVExisted() throws {
    // A connections.json from an earlier build has no useTLS and no basePath.
    let json = Data("""
    [{"id":"3F2504E0-4F89-11D3-9A0C-0305E82C3301","name":"Pi","proto":"sftp",
      "host":"raspberrypi","port":22,"username":"matteo","authKind":"agent",
      "remotePath":"","parallelTransfers":0,"speedLimitKiBps":0}]
    """.utf8)
    let decoded = try JSONDecoder().decode([Connection].self, from: json)
    #expect(decoded.count == 1)
    #expect(decoded[0].basePath == nil)
    // TLS defaults on, which is what a new WebDAV connection should get too.
    #expect(decoded[0].useTLS)
    #expect(decoded[0].port == 22)
}
