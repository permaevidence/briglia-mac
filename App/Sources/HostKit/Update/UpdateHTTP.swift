import CryptoKit
import Foundation

/// One HTTP exchange of an update check.
public struct UpdateHTTPResponse: Equatable, Sendable {
    public let status: Int
    public let body: Data
    public init(status: Int, body: Data) { self.status = status; self.body = body }
}

public enum UpdateHTTPFailure: String, Error, Sendable {
    case unreachable, timeout, tooLarge = "too_large", redirect, notHTTPS = "not_https"
    /// A download answered with something other than 200.
    case status
    /// A download's file could not be created or written.
    case file
}

/// A release artifact as it arrived: how many bytes, and their SHA-256 (lowercase hex).
public struct UpdateDownload: Equatable, Sendable {
    public let bytes: Int64
    public let sha256: String
    public init(bytes: Int64, sha256: String) { self.bytes = bytes; self.sha256 = sha256 }
}

/// How the checks reach the network. The authority's two reads (§18 N6) never follow a redirect and never use a cache;
/// the manifest's read follows a redirect only to one of the policy's hosts, over HTTPS (GitHub serves a release
/// asset through its download hosts). `redirectHosts` empty: no redirect at all.
public protocol UpdateTransport: Sendable {
    func get(_ url: URL, maxBytes: Int, redirectHosts: Set<String>) async -> Result<UpdateHTTPResponse, UpdateHTTPFailure>
    func post(_ url: URL, json body: Data, maxBytes: Int) async -> Result<UpdateHTTPResponse, UpdateHTTPFailure>
    /// A release artifact streamed into `target` (created new and owner-only, never through a link), never more than
    /// `maxBytes`, hashed as it arrives (§8.5 "On [Update]" step 2). On any failure the file is gone.
    func download(_ url: URL, to target: DownloadTarget, maxBytes: Int64, redirectHosts: Set<String>) async -> Result<UpdateDownload, UpdateHTTPFailure>
}

/// The file a download makes: a name in a folder the caller holds open (a staging folder, §8.5), or a path.
public struct DownloadTarget: Sendable {
    /// The folder's descriptor, or `AT_FDCWD` for a path. The caller keeps it open until the download has returned.
    public let folder: Int32
    public let name: String
    public init(folder: Int32, name: String) { self.folder = folder; self.name = name }
    public static func path(_ file: URL) -> DownloadTarget { DownloadTarget(folder: AT_FDCWD, name: file.path) }
}

/// Where a download's bytes go: a new owner-only file, never more than `limit` bytes, hashed as they arrive.
public final class DownloadSink: @unchecked Sendable {
    public let limit: Int64
    public private(set) var count: Int64 = 0
    /// A write failed (as opposed to the limit being passed).
    public private(set) var writeFailed = false
    private var fd: Int32
    private let target: DownloadTarget
    private var hasher = SHA256()
    private var buffer = [UInt8]()

    /// nil: the file could not be created (it already exists, is a link, or the folder refuses it).
    public init?(target: DownloadTarget, limit: Int64) {
        let fd = openat(target.folder, target.name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        // Owner-only and readable by its owner whatever the umask (the unpacking reads it).
        guard fchmod(fd, 0o600) == 0 else { close(fd); unlinkat(target.folder, target.name, 0); return nil }
        self.fd = fd; self.target = target; self.limit = limit
        buffer.reserveCapacity(1 << 16)
    }

    public convenience init?(file: URL, limit: Int64) { self.init(target: .path(file), limit: limit) }

    /// False once the limit is passed or a write failed: stop sending.
    public func append(_ byte: UInt8) -> Bool {
        guard count < limit, !writeFailed, fd >= 0 else { return false }
        count += 1
        buffer.append(byte)
        if buffer.count >= 1 << 16 { flush() }
        return !writeFailed
    }

    public func append(_ data: Data) -> Bool {
        for byte in data where !append(byte) { return false }
        return true
    }

    private func flush() {
        guard !buffer.isEmpty, fd >= 0 else { return }
        hasher.update(data: buffer)
        var offset = 0
        while offset < buffer.count {
            let n = buffer[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; writeFailed = true; return }
            offset += n
        }
        buffer.removeAll(keepingCapacity: true)
    }

    /// Everything written and on disk: the count and the digest (nil when a write or the flush failed).
    public func finish() -> UpdateDownload? {
        flush()
        guard !writeFailed, fd >= 0, fsync(fd) == 0 else { abandon(); return nil }
        close(fd)
        fd = -1
        return UpdateDownload(bytes: count, sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    /// Closed and removed.
    public func abandon() {
        if fd >= 0 { close(fd); fd = -1 }
        unlinkat(target.folder, target.name, 0)
    }
}

/// The real transport: an ephemeral session without a cache, cookies or stored credentials; every exchange bounded in
/// time (10 s from its start to its last byte, §8.3) and in size.
public final class URLSessionUpdateTransport: NSObject, UpdateTransport, URLSessionTaskDelegate, @unchecked Sendable {
    public static let limit: TimeInterval = 10
    /// A download: no more than a minute without a byte, and half an hour in all.
    public static let downloadIdle: TimeInterval = 60
    public static let downloadLimit: TimeInterval = 30 * 60
    #if LAB || DRIVER
    private let allowLoopbackHTTP: Bool
    #endif
    public let session: URLSession
    private let downloads: URLSession

    public init(allowLoopbackHTTP: Bool = false) {
        #if LAB || DRIVER
        self.allowLoopbackHTTP = allowLoopbackHTTP
        #endif
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = Self.limit
        config.timeoutIntervalForResource = Self.limit
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
        let long = config.copy() as! URLSessionConfiguration
        long.timeoutIntervalForRequest = Self.downloadIdle
        long.timeoutIntervalForResource = Self.downloadLimit
        downloads = URLSession(configuration: long)
        super.init()
    }

    /// Per task: the hosts this exchange may be redirected to, each hop checked before it is followed.
    private final class Redirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let hosts: Set<String>
        var refused = false
        init(hosts: Set<String>) { self.hosts = hosts }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard URLSessionUpdateTransport.mayFollow(request.url, hosts: hosts) else { refused = true; return completionHandler(nil) }
            completionHandler(request)
        }
    }

    /// A redirect is followed only to HTTPS on one of `hosts` (no user, password or port of its own).
    static func mayFollow(_ url: URL?, hosts: Set<String>) -> Bool {
        guard let url, url.scheme == "https", let host = url.host?.lowercased(), hosts.contains(host),
              url.user == nil, url.password == nil, url.port == nil else { return false }
        return true
    }

    func permitted(_ url: URL) -> Bool {
        if url.scheme == "https" { return true }
        #if LAB || DRIVER
        return allowLoopbackHTTP && url.scheme == "http" && url.host == "127.0.0.1"
        #else
        return false
        #endif
    }

    public func get(_ url: URL, maxBytes: Int, redirectHosts: Set<String>) async -> Result<UpdateHTTPResponse, UpdateHTTPFailure> {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: Self.limit)
        request.httpMethod = "GET"
        return await exchange(request, maxBytes: maxBytes, redirectHosts: redirectHosts)
    }

    public func post(_ url: URL, json body: Data, maxBytes: Int) async -> Result<UpdateHTTPResponse, UpdateHTTPFailure> {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: Self.limit)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return await exchange(request, maxBytes: maxBytes, redirectHosts: [])
    }

    public func download(_ url: URL, to target: DownloadTarget, maxBytes: Int64, redirectHosts: Set<String>) async -> Result<UpdateDownload, UpdateHTTPFailure> {
        guard permitted(url) else { return .failure(.notHTTPS) }
        guard let sink = DownloadSink(target: target, limit: maxBytes) else { return .failure(.file) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: Self.downloadIdle)
        request.httpMethod = "GET"
        let redirects = Redirects(hosts: redirectHosts)
        let session = downloads
        // The group ends only when both of its tasks have: nothing writes to the file after it returns.
        let result = await withTaskGroup(of: Result<UpdateDownload, UpdateHTTPFailure>?.self) { group in
            group.addTask {
                do {
                    let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
                    guard let http = response as? HTTPURLResponse else { return .failure(.unreachable) }
                    if redirects.refused || (300 ..< 400).contains(http.statusCode) { return .failure(.redirect) }
                    guard http.statusCode == 200 else { return .failure(.status) }
                    for try await byte in bytes where !sink.append(byte) {
                        return .failure(sink.writeFailed ? .file : .tooLarge)
                    }
                    guard let done = sink.finish() else { return .failure(.file) }
                    return .success(done)
                } catch {
                    return redirects.refused ? .failure(.redirect) : .failure(.unreachable)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(Self.downloadLimit * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .failure(.timeout)
        }
        if case .failure = result { sink.abandon() }
        return result
    }

    private func exchange(_ request: URLRequest, maxBytes: Int, redirectHosts: Set<String>) async -> Result<UpdateHTTPResponse, UpdateHTTPFailure> {
        guard let url = request.url, permitted(url) else { return .failure(.notHTTPS) }
        let redirects = Redirects(hosts: redirectHosts)
        let session = self.session
        return await withTaskGroup(of: Result<UpdateHTTPResponse, UpdateHTTPFailure>?.self) { group in
            group.addTask {
                do {
                    let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
                    guard let http = response as? HTTPURLResponse else { return .failure(.unreachable) }
                    if redirects.refused || (300 ..< 400).contains(http.statusCode) { return .failure(.redirect) }
                    var body = Data()
                    for try await byte in bytes {
                        body.append(byte)
                        if body.count > maxBytes { return .failure(.tooLarge) }
                    }
                    return .success(UpdateHTTPResponse(status: http.statusCode, body: body))
                } catch {
                    return redirects.refused ? .failure(.redirect) : .failure(.unreachable)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(Self.limit * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .failure(.timeout)
        }
    }
}
