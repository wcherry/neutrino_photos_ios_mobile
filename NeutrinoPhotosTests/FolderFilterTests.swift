import XCTest
@testable import NeutrinoPhotos

/// Limiting the timeline to a Drive folder (issue #14).
final class FolderFilterTests: XCTestCase {

    private let folders = [
        DriveFolder(id: "photos", name: "Photos"),
        DriveFolder(id: "2025", name: "2025", parentID: "photos"),
        DriveFolder(id: "trips", name: "Trips", parentID: "2025"),
        DriveFolder(id: "work-trips", name: "Trips"),
        DriveFolder(id: "letters", name: "Letters"),
    ]

    private func item(_ id: String, in folder: String?) -> MediaItem {
        MediaItem(id: id, fileID: "f-" + id, fileName: "a.jpg", mimeType: "image/jpeg", sizeBytes: 1,
                  folderID: folder, createdAt: Date(), updatedAt: Date())
    }

    private lazy var items = [item("root", in: nil), item("photo", in: "photos"), item("trip", in: "trips"),
                              item("work", in: "work-trips"), item("shared", in: "someone-elses")]

    private func apply(_ selected: String?, subfolders: Bool = true) -> (ids: [String], paths: [String], current: String?) {
        let result = FolderFilter(folders: folders, selected: selected, includesSubfolders: subfolders).apply(to: items)
        return (result.items.map(\.id), result.choices.map(\.path), result.current?.id)
    }

    func testAllPhotosAreShownUntilAFolderIsChosen() {
        XCTAssertEqual(apply(nil).ids, items.map(\.id))
    }

    func testAFolderShowsWhatIsInItAndUnlessToldOtherwiseBelowIt() {
        XCTAssertEqual(apply("photos").ids, ["photo", "trip"])
        XCTAssertEqual(apply("photos", subfolders: false).ids, ["photo"])
        XCTAssertEqual(apply("2025").ids, ["trip"])
    }

    func testOnlyFoldersWithPhotosAreOfferedByTheirWholePath() {
        XCTAssertEqual(apply(nil).paths, ["Photos", "Photos › 2025", "Photos › 2025 › Trips", "Trips"])
        XCTAssertEqual(apply(nil, subfolders: false).paths, ["Photos", "Photos › 2025 › Trips", "Trips"])
        // The chosen one stays, or there would be no telling why nothing is shown.
        XCTAssertEqual(apply("letters").paths.first, "Letters")
        XCTAssertEqual(apply("letters").ids, [])
    }

    func testAFolderThatIsGoneFiltersNothing() {
        XCTAssertEqual(apply("deleted").ids, items.map(\.id))
        XCTAssertNil(apply("deleted").current)
    }

    func testFoldersInsideEachOtherDoNotHang() {
        let loop = [DriveFolder(id: "a", name: "A", parentID: "b"), DriveFolder(id: "b", name: "B", parentID: "a")]
        let result = FolderFilter(folders: loop, selected: "a", includesSubfolders: true).apply(to: [item("x", in: "b")])
        XCTAssertEqual(result.items.map(\.id), ["x"])
    }

    func testThePhotosFolderComesFromTheServerAndIsKeptOnTheDevice() async throws {
        let json = #"{"id":"p","fileId":"f","folderId":"trips","fileName":"a.jpg","mimeType":"image/jpeg","sizeBytes":1,"isStarred":false,"isArchived":false,"createdAt":0,"updatedAt":0}"#
        let decoded = try JSONDecoder().decode(MediaItem.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.folderID, "trips")

        let store = try LocalStore(url: makeTemporaryDirectory().appendingPathComponent("folders.sqlite"))
        try await store.save(decoded)
        let kept = try await store.libraryItems()
        XCTAssertEqual(kept.first?.folderID, "trips")
    }

    @MainActor
    func testTheFolderListOutlivesALaunchWithoutAConnection() async throws {
        TestServer.use()
        TestTokens.install()
        defer { MockURLProtocol.reset(); TestTokens.remove(); TestServer.reset() }
        let store = try LocalStore(url: makeTemporaryDirectory().appendingPathComponent("folders.sqlite"))
        let api = APIClient(session: MockURLProtocol.makeSession())

        MockURLProtocol.respond(json: #"{"folders":[{"id":"b","name":"B","parentId":"a"},{"id":"a","name":"A","parentId":null}]}"#)
        await PhotosDriveService(api: api, store: store).loadFolders()
        MockURLProtocol.fail(with: .notConnectedToInternet)
        let offline = PhotosDriveService(api: api, store: store)
        await offline.loadFolders()

        XCTAssertEqual(offline.folders, [DriveFolder(id: "b", name: "B", parentID: "a"), DriveFolder(id: "a", name: "A")])
    }
}
