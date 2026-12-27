import Testing
@testable import CodaCore
import AVFoundation
import Foundation
import os

/// Serialized, and each test starts from `reset()`: the host table is
/// process-wide.
@Suite("NeteaseCDNHost", .serialized)
struct NeteaseCDNHostTests {

    private static let path = "/20260924/abcdef/obj/wo3DlMOGwrbDjj7DisKw/12345/6789/abcd/e1f2.mp3?vuutv=xyz"

    private func url(_ host: String, scheme: String = "https") -> URL {
        URL(string: "\(scheme)://\(host)\(Self.path)")!
    }

    private let dns = URLError(.cannotFindHost)

    init() {
        NeteaseCDNHost.reset()
    }

    @Test func swapsBetweenTwinHostsKeepingPathAndQuery() {
        #expect(NeteaseCDNHost.alternate(for: url("m801.music.126.net")) == url("m801c.music.126.net"))
        #expect(NeteaseCDNHost.alternate(for: url("m801c.music.126.net")) == url("m801.music.126.net"))
        #expect(NeteaseCDNHost.alternate(for: url("m7.music.126.net", scheme: "http"))
                == url("m7c.music.126.net", scheme: "http"))
    }

    @Test func leavesOtherHostsAlone() {
        for host in ["music.126.net", "p1.music.126.net", "m.music.126.net", "mc.music.126.net",
                     "m801x.music.126.net", "m801.music.163.com", "example.com"] {
            #expect(NeteaseCDNHost.alternate(for: url(host)) == nil, "\(host)")
        }
    }

    @Test func onlyConnectionFailuresCountAsUnreachable() {
        #expect(NeteaseCDNHost.isHostUnreachable(URLError(.cannotFindHost)))
        #expect(NeteaseCDNHost.isHostUnreachable(URLError(.dnsLookupFailed)))
        #expect(NeteaseCDNHost.isHostUnreachable(URLError(.cannotConnectToHost)))
        #expect(NeteaseCDNHost.isHostUnreachable(URLError(.timedOut)))
        // What a hijacking resolver produces.
        #expect(NeteaseCDNHost.isHostUnreachable(URLError(.serverCertificateUntrusted)))
        // What the URLSession delegate actually hands over: a bridged NSError.
        #expect(NeteaseCDNHost.isHostUnreachable(
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)))
        // What AVPlayerItem.error looks like: AVFoundation -11800 over the
        // CFNetwork failure.
        let cfNetwork = NSError(domain: kCFErrorDomainCFNetwork as String, code: -1003)
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: -11800,
                              userInfo: [NSUnderlyingErrorKey: cfNetwork])
        #expect(NeteaseCDNHost.isHostUnreachable(wrapped))
        // A getaddrinfo failure (kCFHostErrorUnknown).
        #expect(NeteaseCDNHost.isHostUnreachable(
            NSError(domain: kCFErrorDomainCFNetwork as String, code: 2)))
        // Several attempts, one of which is the DNS failure.
        let several = NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown, userInfo: [
            NSMultipleUnderlyingErrorsKey: [NSError(domain: NSPOSIXErrorDomain, code: 50),
                                            NSError(domain: NSURLErrorDomain, code: NSURLErrorDNSLookupFailed)],
        ])
        #expect(NeteaseCDNHost.isHostUnreachable(several))

        #expect(!NeteaseCDNHost.isHostUnreachable(NSError(domain: AVFoundationErrorDomain, code: -11800)))
        #expect(!NeteaseCDNHost.isHostUnreachable(URLError(.secureConnectionFailed)))
        #expect(!NeteaseCDNHost.isHostUnreachable(URLError(.networkConnectionLost)))
        #expect(!NeteaseCDNHost.isHostUnreachable(URLError(.cancelled)))
        #expect(!NeteaseCDNHost.isHostUnreachable(URLError(.badServerResponse)))
        #expect(!NeteaseCDNHost.isHostUnreachable(CocoaError(.fileNoSuchFile)))
    }

    @Test func failoverReturnsTheTwinOnlyForHostFailures() {
        let bad = url("m801.music.126.net")
        #expect(NeteaseCDNHost.failover(from: bad, after: URLError(.badServerResponse)) == nil)
        #expect(NeteaseCDNHost.preferred(for: bad) == bad)
        #expect(NeteaseCDNHost.failover(from: url("example.com"), after: dns) == nil)
        #expect(NeteaseCDNHost.failover(from: bad, after: dns) == url("m801c.music.126.net"))
    }

    @Test func prefersTwinWhileHostIsMarkedUnreachable() {
        let now: TimeInterval = 1000
        let bad = url("m801.music.126.net")
        #expect(NeteaseCDNHost.preferred(for: bad, now: now) == bad)
        _ = NeteaseCDNHost.failover(from: bad, after: dns, now: now)
        #expect(NeteaseCDNHost.preferred(for: bad, now: now) == url("m801c.music.126.net"))
        #expect(NeteaseCDNHost.preferred(for: bad, now: now + NeteaseCDNHost.unreachableTTL + 1) == bad)
    }

    @Test func answeringClearsTheMark() {
        let bad = url("m801.music.126.net")
        _ = NeteaseCDNHost.failover(from: bad, after: dns, now: 1000)
        NeteaseCDNHost.markReachable(bad, now: 1001)
        #expect(NeteaseCDNHost.preferred(for: bad, now: 1002) == bad)
    }

    /// The dead host failed, the twin worked for a while, then hiccuped once.
    /// Requests must stay on the twin, not go back to the dead host.
    @Test func bothMarkedPrefersTheOneThatAnsweredLast() {
        let dead = url("m801.music.126.net"), twin = url("m801c.music.126.net")
        #expect(NeteaseCDNHost.failover(from: dead, after: dns, now: 1000) == twin)
        NeteaseCDNHost.markReachable(twin, now: 1001)
        // The twin's own twin (the dead host) failed recently: no bounce back.
        #expect(NeteaseCDNHost.failover(from: twin, after: URLError(.timedOut), now: 1100) == nil)
        #expect(NeteaseCDNHost.preferred(for: dead, now: 1101) == twin)
        #expect(NeteaseCDNHost.preferred(for: twin, now: 1101) == twin)
    }

    @Test func bothMarkedWithNoHistoryStaysPut() {
        let host = url("m801.music.126.net"), twin = url("m801c.music.126.net")
        _ = NeteaseCDNHost.failover(from: host, after: dns, now: 1000)
        _ = NeteaseCDNHost.failover(from: twin, after: dns, now: 1000)
        #expect(NeteaseCDNHost.preferred(for: host, now: 1000) == host)
    }

    // MARK: - Prefetch & background download failover

    @Test @MainActor func prefetchRetriesDNSFailureAndNextSongStartsOnTwin() async throws {
        let dead = url("m9401.music.126.net")
        let twin = try #require(NeteaseCDNHost.alternate(for: dead))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = AudioCache(cacheDirectory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        var requests: [URLRequest] = []
        let body = Data(repeating: 1, count: 1024)
        let prefetcher = QueuePrefetcher(cache: cache, cacheLimitMB: { 100 }, isDownloaded: { _ in false },
            resolver: { _, _ in .init(url: dead, servedQuality: "exhigh", byteCount: 1024, fileExtension: "mp3") },
            download: { request in
                requests.append(request)
                if request.url == dead { throw URLError(.cannotFindHost) }
                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try body.write(to: temporary)
                return (temporary, HTTPURLResponse(url: twin, statusCode: 200, httpVersion: nil,
                                                  headerFields: ["Content-Type": "audio/mpeg"])!)
            }, completion: { _ in })
        defer { prefetcher.cancel() }
        let tracks = try [1, 2, 3].map { id in
            try JSONDecoder().decode(Track.self, from: Data("{\"id\":\(id),\"name\":\"Song\",\"dt\":3000}".utf8))
        }
        prefetcher.update(.init(currentTrackID: 1, tracks: tracks, quality: "exhigh",
                                pendingDownloadTrackIDs: []))
        for _ in 0..<600 {
            if prefetcher.completedTrackIDs == [2, 3] { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(prefetcher.completedTrackIDs == [2, 3])
        #expect(requests.map(\.url) == [dead, twin, twin])
        #expect(requests.allSatisfy { !$0.allowsExpensiveNetworkAccess && !$0.allowsConstrainedNetworkAccess })
        let entry = try #require(try await cache.entry(for: 2, requestedQuality: "exhigh"))
        #expect(try Data(contentsOf: entry.fileURL) == body)
    }

    @Test func backgroundDownloadReportsDNSButNotTimeoutAfterResponse() {
        let dead = url("m9402.music.126.net")
        let twin = NeteaseCDNHost.alternate(for: dead)!
        let stream = AsyncStream<DownloadTransportEvent>.makeStream()
        defer { stream.continuation.finish() }
        let delegate = DownloadSessionDelegate(inbox: FileManager.default.temporaryDirectory, continuation: stream.continuation)
        let task = CDNDownloadTask(url: dead)
        task.taskDescription = "\(UUID()).\(UUID())"
        delegate.urlSession(.shared, task: task, didCompleteWithError: URLError(.cannotFindHost))
        #expect(NeteaseCDNHost.preferred(for: dead) == twin)
        task.receivedResponse = HTTPURLResponse(url: dead, statusCode: 200, httpVersion: nil, headerFields: nil)
        delegate.urlSession(.shared, task: task, didCompleteWithError: URLError(.timedOut))
        #expect(NeteaseCDNHost.preferred(for: dead) == dead)
    }
}

private final class CDNDownloadTask: URLSessionDownloadTask, @unchecked Sendable {
    let url: URL
    var receivedResponse: URLResponse?
    init(url: URL) { self.url = url; super.init() }
    override var currentRequest: URLRequest? { URLRequest(url: url) }
    override var response: URLResponse? { receivedResponse }
}
