import XCTest
import UIKit
import NeutrinoCore
import NeutrinoCrypto
@testable import NeutrinoPhotos

/// Automatic backup (issue #36): what it takes off the queue, when it holds, and that a photo which
/// is in the account already is never sent a second time.
@MainActor
final class AutoBackupTests: XCTestCase {

    private var directory: URL!
    private var settings: AppSettings!
    private var monitor: NetworkMonitor!
    private var pipeline: MediaImportPipeline!
    private var store: LocalStore!

    override func setUp() async throws {
        MockURLProtocol.reset()
        TestServer.use()
        TestTokens.install()
        TestKeys.install()
        directory = makeTemporaryDirectory()
        let defaults = makeTemporaryDefaults()
        settings = AppSettings(defaults: defaults)
        settings.backsUpAutomatically = true
        monitor = NetworkMonitor(autoStart: false)
        monitor.setPathForTesting(isOnline: true, isExpensive: false)
        store = try LocalStore(url: directory.appendingPathComponent("backup.sqlite"))
        let api = APIClient(session: MockURLProtocol.makeSession())
        pipeline = MediaImportPipeline(content: MediaContentService(api: api, store: store),
                                       library: PhotoLibraryService(api: api, store: store),
                                       settings: settings, ledger: ImportLedger(store: store, defaults: defaults))
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        TestTokens.remove()
        TestKeys.remove()
        TestServer.reset()
    }

    private func makeService() -> LibraryImportService {
        LibraryImportService(pipeline: pipeline, deviceLibrary: DevicePhotoLibrary(),
                             settings: settings, monitor: monitor, store: store)
    }

    private func asset(_ id: String) -> ScannedAsset {
        ScannedAsset(localIdentifier: id, creationDate: Date(), isVideo: false,
                     pixelWidth: 10, pixelHeight: 10, duration: 0)
    }

    private func device(_ id: String) -> DeviceAsset {
        DeviceAsset(localIdentifier: id, creationDate: Date(timeIntervalSince1970: 1_700_000_000),
                    coordinate: nil, isFavorite: false, isLivePhoto: false, isRAW: false, subtypes: [],
                    pixelWidth: 10, pixelHeight: 10)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition())
    }

    // MARK: - What a backup takes

    func testNothingNewIsUpToDate() async throws {
        try await store.recordImport(localIdentifier: "asset-1", fingerprint: nil, photoID: "p")
        let sut = makeService()
        let isDone = await sut.backUp([asset("asset-1")])
        XCTAssertTrue(isDone)
        XCTAssertEqual(sut.phase, .idle)
    }

    /// Neither asset exists on the test device, so each one taken off the queue is skipped.
    func testABackupLeavesAnImportSomebodyPausedAlone() async throws {
        try await store.replaceImportQueue(with: [ImportQueueItem(localIdentifier: "library-1", sortIndex: 0)])
        let sut = makeService()
        await sut.restore()
        sut.start()
        sut.pause()

        let isDone = await sut.backUp([asset("new-1")])

        XCTAssertFalse(isDone, "it isn't in the account, whatever the reason")
        let left = try await store.nextPendingImportItems(limit: 10).map(\.localIdentifier)
        XCTAssertEqual(left, ["library-1"])
        XCTAssertEqual(sut.phase, .paused(nil))
    }

    func testABackupWaitsForAChargerOnlyWhenAsked() async throws {
        let sut = makeService()
        sut.isCharging = { false }
        settings.backsUpOnlyWhileCharging = true
        let backup = Task { await sut.backUp([asset("new-1")]) }
        await waitUntil { sut.isWaiting }

        // Starting an import by hand doesn't wait for one.
        sut.start()
        XCTAssertNil(sut.holdReason())
        sut.pause()
        _ = await backup.value
    }

    // MARK: - Only once

    private static let photoJSON = #"{"id":"photo-1","fileId":"file-1","fileName":"a.jpg","mimeType":"image/jpeg","sizeBytes":1,"isStarred":false,"isArchived":false,"captureDate":"2023-11-14T22:13:20","createdAt":"2023-11-14T22:13:20","updatedAt":"2023-11-14T22:13:20","metadata":{"width":10}}"#

    private func answer(_ find: String, findStatus: Int = 200) {
        MockURLProtocol.handler = { request in
            let path = request.url!.path
            let (status, json): (Int, String) = path.hasSuffix("/imported-files/find") ? (findStatus, find)
                : path.hasSuffix("/files/upload")
                    ? (201, #"{"id":"file-1","name":"a","sizeBytes":1,"mimeType":"image/jpeg","importSource":"photo-sync:asset-1"}"#)
                : (200, Self.photoJSON)
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                    Data(json.utf8))
        }
    }

    private func importOne() async throws -> MediaImportPipeline.Outcome {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).jpegData(withCompressionQuality: 1) { _ in }
        return try await pipeline.importPhoto(ImagePreparation.prepare(image, suggestedName: "a.jpg"),
                                              fileName: "a.jpg", device: device("asset-1"))
    }

    private var paths: [String] { MockURLProtocol.requests.compactMap(\.url?.path) }

    func testAPhotoDriveBackedUpIsAddedToTheLibraryAndNotSentAgain() async throws {
        answer(#"{"files":[{"importSource":"photo-sync:asset-1","fileId":"file-1","trashed":false}]}"#)
        let outcome = try await importOne()
        XCTAssertEqual(outcome.item?.fileID, "file-1")
        XCTAssertFalse(paths.contains { $0.hasSuffix("/files/upload") })
        XCTAssertTrue(pipeline.ledger.contains(localIdentifier: "asset-1"))
    }

    func testAPhotoThrownAwayDoesNotComeBack() async throws {
        answer(#"{"files":[{"importSource":"photo-sync:asset-1","fileId":"file-1","trashed":true}]}"#)
        let outcome = try await importOne()
        XCTAssertNil(outcome.item)
        XCTAssertTrue(outcome.wasDuplicate)
        XCTAssertEqual(paths.count, 1)
        XCTAssertTrue(pipeline.ledger.contains(localIdentifier: "asset-1"))
    }

    func testANewPhotoIsSentWithItsKeyAndNameInOneRequest() async throws {
        answer(#"{"files":[]}"#)
        _ = try await importOne()
        let body = String(decoding: try XCTUnwrap(MockURLProtocol.body(forPathContaining: "/files/upload")), as: UTF8.self)
        for field in ["encrypted_file_key", "key_version", "import_source", "created_at"] {
            XCTAssertTrue(body.contains("name=\"\(field)\""), field)
        }
        XCTAssertTrue(body.contains("photo-sync:asset-1"))
        XCTAssertTrue(body.contains("2023-11-14T22:13:20Z"))
        XCTAssertLessThan(try XCTUnwrap(body.range(of: "import_source")).lowerBound,
                          try XCTUnwrap(body.range(of: "name=\"file\"")).lowerBound)
        XCTAssertFalse(paths.contains { $0.hasSuffix("/key") }, "the key went with the file")
    }

    func testAnOlderServerThatCannotBeAskedStillTakesPhotos() async throws {
        answer("", findStatus: 404)
        let outcome = try await importOne()
        XCTAssertNotNil(outcome.item)
    }

    func testNothingIsSentWhenTheServerDoesNotSay() async throws {
        answer("", findStatus: 500)
        do {
            _ = try await importOne()
            XCTFail("it may be there already")
        } catch {}
        XCTAssertFalse(paths.contains { $0.hasSuffix("/files/upload") })
    }
}
