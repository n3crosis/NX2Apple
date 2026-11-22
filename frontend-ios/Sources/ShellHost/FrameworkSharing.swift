import CryptoKit
import Darwin
import Foundation
import Network
import Vapor

/// A host-supplied Cloudflare Quick Tunnel. Neither LAN nor receiving needs a tunnel.
public protocol FrameworkShareTunnel: Actor {
    func start(port: UInt16) async throws -> URL
    func stop() async
}

public enum FrameworkShareError: Error, LocalizedError, Equatable {
    case invitation, alreadySharing, externalUnavailable, localUnavailable
    case invalidArchive, requestRejected, incomplete, checksum, destination

    public var errorDescription: String? {
        // Never include a URL, authorization header or local file path.
        switch self {
        case .invitation: "Invalid sharing invitation"
        case .alreadySharing: "Sharing is already active"
        case .externalUnavailable: "External sharing is unavailable"
        case .localUnavailable: "Connect to a local network to share"
        case .invalidArchive: "Invalid sharing archive"
        case .requestRejected: "Sharing ended or the request was rejected"
        case .incomplete: "Incomplete sharing transfer"
        case .checksum: "Sharing archive checksum mismatch"
        case .destination: "Could not save the received archive"
        }
    }
}

/// LAN HTTP is not encrypted. External HTTPS exposes the transfer to the tunnel provider.
/// A trusted invitation carries both the random bearer token and the archive integrity commitment.
public struct FrameworkShareInvitation: Sendable {
    static let path = "/framework-share/1"
    static let sizeLimit: UInt64 = 64 << 30
    let address: URL
    let token: String
    let checksum: String
    let size: UInt64
    public let external: Bool

    public init(url: URL, allowExternal: Bool = false) throws {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.query == nil,
              parts.percentEncodedPath == Self.path,
              let fragment = parts.percentEncodedFragment,
              let host = parts.host else { throw FrameworkShareError.invitation }
        external = parts.scheme == "https"
        if external {
            guard allowExternal, Self.isTunnel(parts) else { throw FrameworkShareError.invitation }
        } else {
            guard parts.scheme == "http", Self.isLAN(host),
                  (1...65535).contains(parts.port ?? 0) else { throw FrameworkShareError.invitation }
        }
        let fields = fragment.split(separator: ".", omittingEmptySubsequences: false)
        let hex: (Substring) -> Bool = {
            $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard fields.count == 3, hex(fields[0]), hex(fields[1]), fields[2].utf8.count <= 11,
              let size = UInt64(fields[2]), size > 0, size <= Self.sizeLimit,
              String(size) == fields[2] else { throw FrameworkShareError.invitation }
        self.size = size
        token = String(fields[0])
        checksum = String(fields[1])
        parts.fragment = nil
        guard let address = parts.url else { throw FrameworkShareError.invitation }
        self.address = address
    }

    static func isTunnel(_ parts: URLComponents) -> Bool {
        guard parts.scheme == "https", parts.port == nil || parts.port == 443,
              let host = parts.host, host.hasSuffix(".trycloudflare.com") else { return false }
        let label = host.dropLast(".trycloudflare.com".count)
        return (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    // Numeric private IPv4 addresses only, matching the address the sender binds.
    static func isLAN(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4,
              zip(parts, octets).allSatisfy({ $0.0 == String($0.1) }) else { return false }
        return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) ||
            (octets[0] == 192 && octets[1] == 168) || (octets[0] == 169 && octets[1] == 254)
    }
}

public actor FrameworkShareServer {
    static let chunkSize = 1 << 20
    private let tunnel: (any FrameworkShareTunnel)?
    private var application: Application?
    private var authorization: FrameworkShareAuthorization?
    private var preparing: Task<(FrameworkShareArchive, String), Error>?
    private var starting = false
    private var stopping = false
    private var cancelled = false
    private var external = false

    public init(tunnel: (any FrameworkShareTunnel)? = nil) { self.tunnel = tunnel }

    /// The file is an opaque, completed export. The caller need not retain its name
    /// after startup, but must not modify its contents while sharing.
    public func start(file: URL, external: Bool = false) async throws -> URL {
        guard application == nil, !starting, !stopping else { throw FrameworkShareError.alreadySharing }
        guard !external || tunnel != nil else { throw FrameworkShareError.externalUnavailable }
        starting = true
        cancelled = false
        defer {
            starting = false
            preparing = nil
        }
        self.external = external
        let host: String
        if external {
            host = "127.0.0.1"
        } else {
            host = try Self.localAddress(on: await frameworkLANInterfaces())
        }
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        let prep = Task.detached(priority: .utility) {
            let source = try FrameworkShareArchive(file)
            return (source, try source.checksum())
        }
        preparing = prep
        let (source, checksum) = try await withTaskCancellationHandler {
            try await prep.value
        } onCancel: {
            prep.cancel()
        }
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { shareHex($0) }
        let authorization = FrameworkShareAuthorization(token: token)
        self.authorization = authorization
        var pendingApplication: Application?
        do {
            let app = try await Application.make(.production)
            pendingApplication = app
            app.logger.logLevel = .critical
            app.middleware = .init()
            app.http.server.configuration.hostname = host
            app.http.server.configuration.port = 0
            app.routes.defaultMaxBodySize = "1kb"
            app.get("framework-share", "1", "bytes", ":offset") { request async -> Response in
                let empty = HTTPHeaders([("Cache-Control", "no-store")])
                guard authorization.allows(request.headers.bearerAuthorization?.token) else {
                    return Response(status: .unauthorized, headers: empty)
                }
                guard let offset = request.parameters.get("offset", as: UInt64.self),
                      offset < source.size, offset.isMultiple(of: UInt64(Self.chunkSize)) else {
                    return Response(status: .rangeNotSatisfiable, headers: empty)
                }
                do {
                    let bytes = try await Task.detached(priority: .utility) { try source.chunk(offset) }.value
                    guard authorization.allows(request.headers.bearerAuthorization?.token) else {
                        return Response(status: .unauthorized, headers: empty)
                    }
                    return Response(status: .ok, headers: [
                        "Content-Type": "application/octet-stream", "Cache-Control": "no-store"
                    ], body: .init(data: bytes))
                } catch {
                    return Response(status: .conflict, headers: empty)
                }
            }
            try Task.checkCancellation()
            guard !cancelled else { throw CancellationError() }
            try await app.server.start(address: nil)
            guard !cancelled, !Task.isCancelled, let bound = app.http.server.shared.localAddress?.port,
                  let port = UInt16(exactly: bound) else { throw CancellationError() }
            var address = URLComponents()
            if external, let tunnel {
                let origin = try await tunnel.start(port: port)
                guard let remote = URLComponents(url: origin, resolvingAgainstBaseURL: false),
                      FrameworkShareInvitation.isTunnel(remote), remote.user == nil,
                      remote.password == nil, remote.query == nil, remote.fragment == nil,
                      remote.path.isEmpty || remote.path == "/" else { throw FrameworkShareError.externalUnavailable }
                address = remote
            } else {
                address.scheme = "http"
                address.host = host
                address.port = Int(port)
            }
            guard !cancelled, !Task.isCancelled else { throw CancellationError() }
            address.path = FrameworkShareInvitation.path
            address.fragment = "\(token).\(checksum).\(source.size)"
            guard let invitation = address.url else { throw FrameworkShareError.invitation }
            application = app
            self.external = external
            return invitation
        } catch {
            authorization.revoke()
            self.authorization = nil
            if let pendingApplication { try? await pendingApplication.asyncShutdown() }
            if external { await tunnel?.stop() }
            if cancelled || Task.isCancelled { throw CancellationError() }
            throw FrameworkShareError.requestRejected
        }
    }

    public func stop() async {
        cancelled = true
        preparing?.cancel()
        authorization?.revoke()
        guard !stopping else { return }
        stopping = true
        defer { stopping = false }
        if starting {
            if external { await tunnel?.stop() }
            return
        }
        guard let application else { return }
        try? await application.asyncShutdown()
        if external { await tunnel?.stop() }
        self.application = nil
        authorization = nil
        external = false
    }

    deinit {
        authorization?.revoke()
        preparing?.cancel()
        if let application {
            let activeTunnel = external ? tunnel : nil
            Task {
                try? await application.asyncShutdown()
                await activeTunnel?.stop()
            }
        }
    }

    private static func localAddress(on names: [String]) throws -> String {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { throw FrameworkShareError.localUnavailable }
        defer { freeifaddrs(interfaces) }
        var cursor = interfaces
        while let it = cursor {
            let interface = it.pointee
            cursor = interface.ifa_next
            guard names.contains(String(cString: interface.ifa_name)),
                  let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  interface.ifa_flags & UInt32(IFF_UP) != 0,
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer,
                           socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let host = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if FrameworkShareInvitation.isLAN(host) { return host }
            }
        }
        throw FrameworkShareError.localUnavailable
    }
}

public enum FrameworkShareClient {
    /// Writes only a fresh caller-owned path, removes it on any failure and
    /// returns only after the bytes match the size and SHA-256 from the invitation.
    /// Archive validation and installation belong to the caller.
    public static func receive(
        invitation url: URL, into destination: URL, allowExternal: Bool = false,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void = { _, _ in }
    ) async throws {
        let invitation = try FrameworkShareInvitation(url: url, allowExternal: allowExternal)
        try Task.checkCancellation()
        if !invitation.external { _ = try await frameworkLANInterfaces() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsCellularAccess = invitation.external
        configuration.waitsForConnectivity = !invitation.external
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration, delegate: FrameworkShareRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard destination.isFileURL else { throw FrameworkShareError.destination }
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw FrameworkShareError.destination }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            var received: UInt64 = 0
            var hash = SHA256()
            while received < invitation.size {
                try Task.checkCancellation()
                let count = Int(min(UInt64(FrameworkShareServer.chunkSize), invitation.size - received))
                let endpoint = invitation.address.appendingPathComponent("bytes").appendingPathComponent(String(received))
                var request = URLRequest(url: endpoint)
                request.setValue("Bearer \(invitation.token)", forHTTPHeaderField: "Authorization")
                let (stream, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.expectedContentLength <= count else { throw FrameworkShareError.requestRejected }
                var bytes = Data()
                bytes.reserveCapacity(count)
                for try await byte in stream {
                    guard bytes.count < count else { throw FrameworkShareError.incomplete }
                    bytes.append(byte)
                }
                guard bytes.count == count else { throw FrameworkShareError.incomplete }
                try output.write(contentsOf: bytes)
                hash.update(data: bytes)
                received += UInt64(bytes.count)
                progress(received, invitation.size)
            }
            try Task.checkCancellation()
            guard shareHex(hash.finalize()) == invitation.checksum else { throw FrameworkShareError.checksum }
            try output.close()
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: destination)
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            // Foundation can attach a request URL or file path to its errors.
            throw (error as? FrameworkShareError) ?? FrameworkShareError.requestRejected
        }
    }
}

/// Ask the system for a currently active Wi-Fi or Ethernet interface. Private
/// addresses alone are insufficient: cellular and VPN may assign them too.
private func frameworkLANInterfaces() async throws -> [String] {
    let monitor = NWPathMonitor()
    let (paths, continuation) = AsyncStream<[String]>.makeStream(bufferingPolicy: .bufferingNewest(1))
    monitor.pathUpdateHandler = { path in
        guard path.status == .satisfied else { continuation.yield([]); return }
        continuation.yield(path.availableInterfaces.filter {
            ($0.type == .wifi || $0.type == .wiredEthernet) && path.usesInterfaceType($0.type)
        }.map(\.name))
    }
    monitor.start(queue: DispatchQueue(label: "framework-share-lan-path"))
    defer { monitor.cancel(); continuation.finish() }
    return try await withThrowingTaskGroup(of: [String].self) { group in
        group.addTask {
            for await names in paths {
                guard !names.isEmpty else { throw FrameworkShareError.localUnavailable }
                return names
            }
            throw CancellationError()
        }
        group.addTask {
            try await Task.sleep(for: .seconds(3))
            throw FrameworkShareError.localUnavailable
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw FrameworkShareError.localUnavailable }
        return result
    }
}

private func shareHex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

private final class FrameworkShareRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class FrameworkShareAuthorization: @unchecked Sendable {
    private let lock = NSLock()
    private let deadline = ContinuousClock.now.advanced(by: .seconds(3600))
    private let token: [UInt8]
    private var revoked = false

    init(token: String) { self.token = Array(token.utf8) }

    func revoke() {
        lock.lock()
        defer { lock.unlock() }
        revoked = true
    }

    func allows(_ supplied: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !revoked, ContinuousClock.now < deadline, let supplied,
              supplied.utf8.count == token.count else { return false }
        var difference: UInt8 = 0
        for (a, b) in zip(supplied.utf8, token) { difference |= a ^ b }
        return difference == 0
    }
}

/// A pinned descriptor prevents later path changes from redirecting transfers.
/// Reads are positional, so concurrent requests never share a seek cursor.
private final class FrameworkShareArchive: @unchecked Sendable {
    private let fd: Int32
    let size: UInt64

    init(_ file: URL) throws {
        guard file.isFileURL else { throw FrameworkShareError.invalidArchive }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw FrameworkShareError.invalidArchive }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size > 0, UInt64(info.st_size) <= FrameworkShareInvitation.sizeLimit else {
            close(fd)
            throw FrameworkShareError.invalidArchive
        }
        self.fd = fd
        size = UInt64(info.st_size)
    }

    deinit { close(fd) }

    func chunk(_ offset: UInt64) throws -> Data {
        guard offset < size else { throw FrameworkShareError.incomplete }
        let count = Int(min(UInt64(FrameworkShareServer.chunkSize), size - offset))
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let base = buffer.baseAddress else { throw FrameworkShareError.incomplete }
            var read = 0
            while read < count {
                let n = pread(fd, base.advanced(by: read), count - read, off_t(offset) + off_t(read))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw FrameworkShareError.incomplete }
                read += n
            }
        }
        return data
    }

    func checksum() throws -> String {
        var hash = SHA256()
        var offset: UInt64 = 0
        while offset < size {
            try Task.checkCancellation()
            let bytes = try chunk(offset)
            hash.update(data: bytes)
            offset += UInt64(bytes.count)
        }
        return shareHex(hash.finalize())
    }
}
