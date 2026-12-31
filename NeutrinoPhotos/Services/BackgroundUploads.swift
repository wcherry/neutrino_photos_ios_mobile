import Foundation
import NeutrinoCore
import os.log

// MARK: - BackgroundUploads

/// Uploads that iOS carries on with while this app is suspended, or not running at all.
///
/// Each one is named after the photo it is for. If the app is killed while waiting, nobody hears
/// how the upload ended, and nobody needs to: the request carries everything the file needs, its
/// key included, so the next run asks the server whether that photo arrived.
final class BackgroundUploads: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    static let shared = BackgroundUploads()

    private struct Waiter {
        let continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>
        let onProgress: (@MainActor (Double) -> Void)?
        var answer = Data()
    }

    private let lock = NSLock()
    private var waiters: [Int: Waiter] = [:]
    private var hasCleared = false
    private var eventsDelivered: (() -> Void)?

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: "com.neutrino.photos.uploads")
        configuration.sessionSendsLaunchEvents = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Where request bodies wait. Not the staging folder, which is emptied while iOS may still be
    /// reading from here.
    let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("uploads", isDirectory: true)

    /// Sends `body` and answers what the server said. Waits across a suspension, however long.
    func upload(_ request: URLRequest, body: URL, name: String,
                onProgress: (@MainActor (Double) -> Void)?) async throws -> (Data, HTTPURLResponse) {
        let task = session.uploadTask(with: request, fromFile: body)
        task.taskDescription = name
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    waiters[task.taskIdentifier] = Waiter(continuation: continuation, onProgress: onProgress)
                }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Returns once no upload called `name` is under way: one may be left from before the app was
    /// last closed, and starting another would send the photo twice.
    func waitForEarlier(_ name: String) async throws {
        while await session.allTasks.contains(where: { $0.taskDescription == name && $0.state != .completed }) {
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// Deletes the bodies of uploads whose app was closed before they ended. Only does so the first
    /// time, before this launch has any of its own.
    func removeLeftovers() async {
        guard lock.withLock({ defer { hasCleared = true }; return !hasCleared }),
              await session.allTasks.isEmpty else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    /// iOS woke or started the app because uploads ended. `completion` tells it that they have
    /// been dealt with, and that the app may be suspended again.
    func handleEvents(completion: @escaping () -> Void) {
        lock.withLock { eventsDelivered = completion }
        _ = session
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { waiters[dataTask.taskIdentifier]?.answer.append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0,
              let onProgress = lock.withLock({ waiters[task.taskIdentifier]?.onProgress }) else { return }
        let fraction = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        Task { @MainActor in onProgress(fraction) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let waiter = lock.withLock({ waiters.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let http = task.response as? HTTPURLResponse, error == nil {
            waiter.continuation.resume(returning: (waiter.answer, http))
        } else {
            waiter.continuation.resume(throwing: error ?? URLError(.badServerResponse))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let completion = lock.withLock { () -> (() -> Void)? in
            defer { eventsDelivered = nil }
            return eventsDelivered
        }
        // Time for the run that was waiting to start its next upload. iOS allows about 30 seconds.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { completion?() }
    }
}
