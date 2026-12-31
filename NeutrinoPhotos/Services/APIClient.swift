import Foundation
import os.log
import NeutrinoCore
import NeutrinoAuth
import NeutrinoCrypto

// MARK: - APIError

enum APIError: LocalizedError {
    case notAuthenticated
    case network(underlying: Error)
    case server(statusCode: Int)
    case decoding(underlying: Error)
    case notFound

    var errorDescription: String? {
        switch self {
        case .notAuthenticated:       return "You are not signed in."
        case .network(let err):       return Self.describe(transport: err)
        case .server(let code):       return "Server error (\(code))."
        case .decoding(let err):      return "Failed to read server response: \(err.localizedDescription)"
        case .notFound:               return "That item is no longer available."
        }
    }

    /// What a transport failure actually was, in a sentence somebody can act on.
    ///
    /// Every one of these used to read "A network error occurred. Please check your connection."
    /// — the same sentence whether the phone is in a tunnel, the server took a minute to answer,
    /// or the TLS handshake was refused. Those have nothing in common except the layer they happen
    /// at, and three of them are not something checking your connection will fix. The underlying
    /// `URLError` has been carried in ``network(underlying:)`` since this type existed; this is
    /// what reads it.
    ///
    /// **The numeric code is in the text on purpose.** A bug report arrives as a screenshot of a
    /// banner, and `URLError` codes are the vocabulary this failure is actually discussed in — a
    /// `-1005` in the corner of one separates "the connection dropped mid-response", which is a
    /// server or proxy question, from `-1001` "the server never answered", which is a slow query.
    /// Guessing between those from an unlabelled sentence is what issue #3 cost.
    static func describe(transport error: Error) -> String {
        guard let urlError = error as? URLError else {
            return "The request could not be completed. \(error.localizedDescription)"
        }
        // Named rather than interpolated bare: `failingURL` is absent for failures that happen
        // before a connection is attempted, and "could not be reached" is still the right sentence
        // without it.
        let server = urlError.failingURL?.host.map { " \($0)" } ?? ""

        let reason: String
        switch urlError.code {
        case .notConnectedToInternet:
            reason = "This device is offline. Please check your connection."
        case .networkConnectionLost:
            reason = "The connection dropped part-way through the response."
        case .timedOut:
            reason = "The server took too long to answer."
        case .cannotFindHost, .dnsLookupFailed:
            reason = "Could not find\(server)."
        case .cannotConnectToHost:
            reason = "Could not connect to\(server)."
        case .dataNotAllowed:
            reason = "Cellular data is turned off for this app."
        case .internationalRoamingOff:
            reason = "Data roaming is turned off."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            reason = "The secure connection to\(server) failed."
        case .appTransportSecurityRequiresSecureConnection:
            reason = "That server must be reached over HTTPS."
        case .unsupportedURL, .badURL:
            reason = "The server address is not a valid URL. Check it in Settings."
        default:
            reason = "A network error occurred. Please check your connection."
        }
        return "\(reason) (\(urlError.code.rawValue))"
    }
}

// MARK: - Cancellation

extension Error {

    /// True when this is the surrounding task being cancelled rather than something going wrong.
    ///
    /// Cancellation is routine here — SwiftUI cancels a `.task` when its `id` changes or the view
    /// goes away, and ``ContentView`` re-keys its library refresh on `importer.isImporting`, so an
    /// import starting mid-refresh cancels the request in flight. That is not a failure the user
    /// caused or can act on, and `CancellationError` has no message worth reading: its
    /// `localizedDescription` is the raw "The operation couldn't be completed.
    /// (Swift.CancellationError error 1.)". Every catch that would put an error on screen asks this
    /// first and stays quiet.
    ///
    /// `URLError.cancelled` counts too. ``APIClient`` maps it to `CancellationError` on the paths it
    /// owns, but a cancelled transfer can still reach a caller through a wrapped
    /// ``APIError/network(underlying:)``, so both shapes are unwrapped here rather than at each
    /// call site.
    var isCancellation: Bool {
        if self is CancellationError { return true }
        if let urlError = self as? URLError { return urlError.code == .cancelled }
        if case .network(let underlying)? = self as? APIError { return underlying.isCancellation }
        return false
    }
}

// MARK: - APIClient

/// Every authorized request this app makes to Neutrino goes through here.
///
/// The three services above it — library, albums, media content — differ in what they ask for, not
/// in how they ask: refresh the token, attach it, check the status, decode. Written once because
/// the parts that are easy to get subtly wrong (a 404 that means "no key" rather than "failed", a
/// cancelled upload that must stay distinguishable from a failed one) should have exactly one
/// implementation to get right.
///
/// The token is read from the Keychain per request rather than held, so a refresh that happens
/// between two calls is picked up by the second without anything being notified.
///
/// `ObservableObject` only so the composition root can hold it in a `@StateObject` alongside the
/// services that use it — it publishes nothing, and a view has no reason to observe it. Held that
/// way because SwiftUI may re-create an `App` value, and a client rebuilt behind services still
/// pointing at the old one would be handed the `authService` reference they never see.
@MainActor
final class APIClient: ObservableObject {

    // MARK: - Dependencies

    /// Set once at app launch. Every request gives it the chance to refresh an expiring token
    /// first, which is why no service has to think about expiry.
    weak var authService: AuthService?

    // MARK: - Private

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "NeutrinoPhotos",
                                category: "APIClient")

    private let session: URLSession
    /// Nil in tests, whose session can't stand in for one that outlives the app.
    let backgroundUploads: BackgroundUploads?

    var baseURL: String { AuthService.baseURL }

    // MARK: - Init

    /// - Parameter session: injected in tests as a `MockURLProtocol`-backed session.
    init(session: URLSession = .shared, backgroundUploads: BackgroundUploads? = nil) {
        self.session = session
        self.backgroundUploads = backgroundUploads
    }

    // MARK: - JSON

    func get<T: Decodable>(_ path: String, decoder: JSONDecoder) async throws -> T {
        try await decode(try await send(method: "GET", path: path), with: decoder)
    }

    /// A GET whose 404 and 403 are facts rather than failures — "this file has no key ref", "this
    /// item is not shared with you" — and which answers nil for them.
    func getIfPresent<T: Decodable>(_ path: String, decoder: JSONDecoder) async throws -> T? {
        let request = try makeRequest(method: "GET", path: path)
        let (data, http) = try await execute(request)
        if http.statusCode == 404 || http.statusCode == 403 { return nil }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.server(statusCode: http.statusCode)
        }
        return try await decode(data, with: decoder)
    }

    @discardableResult
    func post<T: Decodable>(_ path: String, body: (any Encodable)? = nil,
                            decoder: JSONDecoder) async throws -> T {
        try await decode(try await send(method: "POST", path: path, json: body), with: decoder)
    }

    @discardableResult
    func patch<T: Decodable>(_ path: String, body: any Encodable, decoder: JSONDecoder) async throws -> T {
        try await decode(try await send(method: "PATCH", path: path, json: body), with: decoder)
    }

    /// A request whose response body is of no interest — the several endpoints that answer 204.
    func send(method: String, path: String, json: (any Encodable)? = nil) async throws -> Data {
        let request = try makeRequest(method: method, path: path, json: json)
        let (data, http) = try await execute(request)
        guard (200...299).contains(http.statusCode) else {
            throw APIError.server(statusCode: http.statusCode)
        }
        return data
    }

    // MARK: - Bytes

    /// Raw response bytes — how an encrypted original is fetched, since it is ciphertext rather
    /// than anything a `JSONDecoder` should be pointed at.
    func data(path: String) async throws -> Data {
        try await send(method: "GET", path: path)
    }

    /// Raw bytes whose absence is a fact rather than a failure — the bytes equivalent of
    /// ``getIfPresent(_:decoder:)``.
    ///
    /// A cover thumbnail is the case this exists for: the listing hands out its URL from the same
    /// row that records whether there is one, so a 404 here means the thumbnail was replaced or
    /// swept between the listing and the fetch. That is a placeholder in one grid cell, not an
    /// error worth showing anybody.
    func dataIfPresent(path: String) async throws -> Data? {
        try await answerIfPresent(path: path)?.data
    }

    private func answerIfPresent(path: String) async throws -> (data: Data, response: HTTPURLResponse)? {
        let request = try makeRequest(method: "GET", path: path)
        let (data, http) = try await execute(request)
        if http.statusCode == 404 || http.statusCode == 403 { return nil }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.server(statusCode: http.statusCode)
        }
        return (data, http)
    }

    /// Downloads to a file rather than into memory, and moves it to `destination`.
    ///
    /// The difference matters at exactly one size: a 10 GB video fetched with ``data(path:)`` is
    /// 10 GB of `Data`, and the phone does not have it. `URLSession`'s download task spools to disk
    /// as the bytes arrive, so peak memory is a buffer regardless of the file. Everything large
    /// goes through here; a two-megabyte photograph is not worth the extra file write.
    ///
    /// The temporary file `URLSession` hands back is deleted the moment the delegate returns, so
    /// the move happens here rather than at the call site.
    func download(path: String, to destination: URL,
                  onProgress: (@MainActor (Double) -> Void)? = nil) async throws {
        var request = try makeRequest(method: "GET", path: path)
        try await authorize(&request)
        logger.debug("--> GET (stream) \(request.url?.path ?? "?", privacy: .public)")

        do {
            let (temporaryURL, response): (URL, URLResponse)
            if let onProgress {
                let reporter = DownloadProgressReporter(onProgress)
                (temporaryURL, response) = try await session.download(for: request, delegate: reporter)
            } else {
                (temporaryURL, response) = try await session.download(for: request)
            }
            guard let http = response as? HTTPURLResponse else { throw APIError.server(statusCode: 0) }
            logger.debug("<-- \(http.statusCode) \(request.url?.path ?? "?", privacy: .public) (streamed)")
            guard (200...299).contains(http.statusCode) else {
                try? FileManager.default.removeItem(at: temporaryURL)
                throw APIError.server(statusCode: http.statusCode)
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.network(underlying: error)
        }
    }

    /// Sends `body` and returns the response bytes.
    ///
    /// - Parameter onProgress: fraction of the bytes sent, 0 to 1, reported on the main actor.
    ///   Originals are stored at full resolution, so an import is several megabytes over whatever
    ///   connection the phone has — not something to spin blankly through.
    ///
    /// Cancelling the surrounding `Task` cancels the transfer: `URLSession`'s async methods
    /// propagate cancellation to the underlying task. That is reported as `CancellationError` and
    /// never as a network failure, so a caller can tell "the user stopped it" from "it broke".
    func upload(method: String, path: String, contentType: String, body: Data,
                onProgress: (@MainActor (Double) -> Void)? = nil) async throws -> Data {
        var request = try makeRequest(method: method, path: path)
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        try await authorize(&request)

        do {
            let (data, response): (Data, URLResponse)
            if let onProgress {
                let reporter = UploadProgressReporter(onProgress)
                (data, response) = try await session.upload(for: request, from: body, delegate: reporter)
            } else {
                (data, response) = try await session.upload(for: request, from: body)
            }
            guard let http = response as? HTTPURLResponse else { throw APIError.server(statusCode: 0) }
            logger.debug("<-- \(http.statusCode) \(request.url?.path ?? "?", privacy: .public)")
            guard (200...299).contains(http.statusCode) else {
                throw APIError.server(statusCode: http.statusCode)
            }
            return data
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            // `URLSession` reports a cancelled task this way rather than as `CancellationError`.
            throw CancellationError()
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.network(underlying: error)
        }
    }

    /// The same, sending a file from disk rather than a `Data` in memory.
    ///
    /// `URLSession` streams the file as it goes, so an upload's peak memory is a buffer instead of
    /// the whole body. That is what makes a multi-gigabyte video uploadable at all: the encrypted
    /// copy is written to a temporary file chunk by chunk (``MediaCrypto/encryptStream(from:to:dek:chunkSize:)``)
    /// and then handed to this, and neither half ever holds the video.
    ///
    /// - Parameter background: hands it to iOS, to finish even while the app is suspended.
    func upload(method: String, path: String, contentType: String, bodyFile: URL,
                background: DeviceUpload? = nil,
                onProgress: (@MainActor (Double) -> Void)? = nil) async throws -> Data {
        var request = try makeRequest(method: method, path: path)
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        try await authorize(&request)

        do {
            let (data, response): (Data, URLResponse)
            if let background, let backgroundUploads {
                request.allowsExpensiveNetworkAccess = background.allowsCellular
                (data, response) = try await backgroundUploads.upload(
                    request, body: bodyFile, name: background.source, onProgress: onProgress)
            } else if let onProgress {
                let reporter = UploadProgressReporter(onProgress)
                (data, response) = try await session.upload(for: request, fromFile: bodyFile,
                                                            delegate: reporter)
            } else {
                (data, response) = try await session.upload(for: request, fromFile: bodyFile)
            }
            guard let http = response as? HTTPURLResponse else { throw APIError.server(statusCode: 0) }
            logger.debug("<-- \(http.statusCode) \(request.url?.path ?? "?", privacy: .public) (streamed)")
            guard (200...299).contains(http.statusCode) else {
                throw APIError.server(statusCode: http.statusCode)
            }
            return data
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.network(underlying: error)
        }
    }

    // MARK: - Private

    private func decode<T: Decodable>(_ data: Data, with decoder: JSONDecoder) async throws -> T {
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw APIError.decoding(underlying: error)
        }
    }

    private func makeRequest(method: String, path: String, json: (any Encodable)? = nil) throws -> URLRequest {
        guard let url = URL(string: baseURL + path) else { throw APIError.server(statusCode: 0) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                request.httpBody = try JSONEncoder().encode(json)
            } catch {
                throw APIError.decoding(underlying: error)
            }
        }
        return request
    }

    private func authorize(_ request: inout URLRequest) async throws {
        await authService?.refreshTokenIfNeeded()
        guard let token = KeychainService.load(forKey: AuthService.accessTokenKey) else {
            throw APIError.notAuthenticated
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }

    private func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = request
        try await authorize(&request)
        logger.debug("--> \(request.httpMethod ?? "?", privacy: .public) \(request.url?.path ?? "?", privacy: .public)")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, retry: .default)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            // Logged here rather than left to the caller: every JSON request in the app funnels
            // through this one `catch`, and the code is what a report of "connection error" needs
            // and a banner alone has never carried.
            logger.error("""
                <-- transport failure \(request.url?.path ?? "?", privacy: .public): \
                \((error as? URLError)?.code.rawValue ?? 0, privacy: .public) \
                \(error.localizedDescription, privacy: .public)
                """)
            throw APIError.network(underlying: error)
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.server(statusCode: 0) }
        logger.debug("<-- \(http.statusCode) \(request.url?.path ?? "?", privacy: .public)")
        return (data, http)
    }
}

// MARK: - ThumbnailFetching

/// The grid's picture, fetched. Declared here rather than beside ``ThumbnailFetching`` because a
/// protocol inheriting `Sendable` must be conformed to in the file that declares the class.
extension APIClient: ThumbnailFetching {
    /// Opened if it is sealed with the file's key, so what the cache keeps is always a picture.
    func thumbnailData(at path: String) async throws -> Data? {
        guard let (data, response) = try await answerIfPresent(path: path) else { return nil }
        return try await SealedThumbnail.picture(data, response: response) {
            let parts = path.split(separator: "/")
            guard let files = parts.firstIndex(of: "files"), files + 1 < parts.count else { return nil }
            return try await self.fileKey(fileID: String(parts[files + 1]))
        }
    }
}

// MARK: - UploadProgressReporter

/// Forwards `URLSession`'s byte counts to the main actor.
///
/// A per-task delegate rather than a session-wide one, so it lives exactly as long as the request
/// it reports on and two concurrent uploads cannot report each other's progress. `URLSession` calls
/// this on its own queue, which is why every report hops actors before it reaches the UI.
final class UploadProgressReporter: NSObject, URLSessionTaskDelegate {

    private let report: @MainActor (Double) -> Void

    init(_ report: @escaping @MainActor (Double) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        // A chunked body reports -1 for the expected total, which is not a fraction of anything.
        guard totalBytesExpectedToSend > 0 else { return }
        let fraction = min(1, max(0, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
        let report = report
        Task { @MainActor in report(fraction) }
    }
}

// MARK: - DownloadProgressReporter

/// The download-side counterpart to ``UploadProgressReporter``.
///
/// Separate because the callbacks are on different delegate protocols — and because a download of
/// unknown length (`Content-Length` absent, which a streamed response is entitled to omit) reports
/// -1 for the total, where an honest "still going" beats a fraction invented from nothing.
final class DownloadProgressReporter: NSObject, URLSessionDownloadDelegate {

    private let report: @MainActor (Double) -> Void

    init(_ report: @escaping @MainActor (Double) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1, max(0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        let report = report
        Task { @MainActor in report(fraction) }
    }

    /// Required by the protocol. The `async` download API takes the file from its own continuation,
    /// so there is nothing to do here.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}
