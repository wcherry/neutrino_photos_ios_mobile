import BackgroundTasks
import Foundation
import Photos
import UIKit
import os.log

// MARK: - AutoBackupService

/// Uploads new photos by itself, in the background too (issue #36).
///
/// It decides *when* and *what*; the uploading is ``LibraryImportService``'s, so a photo that is
/// backed up is the same as one that was imported by hand.
///
/// **What** is everything added to the photo library since backup was turned on, going by Apple
/// Photos' own change history. The place reached in that history only moves on once everything up
/// to there is uploaded, so whatever was missed (a failure, a killed app) is found again next time.
///
/// **When** is on opening the app, on a new photo while it is open, and whenever iOS grants
/// background time. iOS decides how often that is, and grants none to an app that was swiped away
/// until it is opened again.
@MainActor
final class AutoBackupService: NSObject, ObservableObject {

    static let refreshTask = "com.neutrino.photos.backup.refresh"
    static let processingTask = "com.neutrino.photos.backup"

    enum Keys {
        static let position = "backup.position"
        static let lastCheck = "backup.lastCheck"
        static let lastCompleted = "backup.lastCompleted"
    }

    /// When everything new was last known to be uploaded.
    @Published private(set) var lastCompletedAt: Date?

    private let importer: LibraryImportService
    private let deviceLibrary: DevicePhotoLibrary
    private let settings: AppSettings
    private let defaults: UserDefaults
    /// Makes sure that somebody is signed in and that the import queue has been read. A background
    /// launch draws nothing, so no view has done it.
    private let prepare: () async -> Bool
    private var current: Task<Void, Never>?
    private var runsAgain = false
    /// What has been tried since the app was started.
    private var tried: Set<String> = []
    private var isObserving = false

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "NeutrinoPhotos",
                                category: "AutoBackupService")

    init(importer: LibraryImportService, deviceLibrary: DevicePhotoLibrary, settings: AppSettings,
         defaults: UserDefaults = .standard, prepare: @escaping () async -> Bool) {
        self.importer = importer
        self.deviceLibrary = deviceLibrary
        self.settings = settings
        self.defaults = defaults
        self.prepare = prepare
        lastCompletedAt = defaults.object(forKey: Keys.lastCompleted) as? Date
    }

    // MARK: - Turning it on

    /// - Returns: false when the photo library can't be read, and backup therefore stays off.
    @discardableResult
    func setEnabled(_ enabled: Bool) async -> Bool {
        if enabled {
            var access = deviceLibrary.access
            if !access.isUsable { access = await deviceLibrary.requestAccess() }
            guard access.isUsable else { return false }
            savePosition(PHPhotoLibrary.shared().currentChangeToken, at: Date())
        }
        settings.backsUpAutomatically = enabled
        if enabled { await run() }
        return true
    }

    /// Signing out: the next account starts with backup off.
    func reset() {
        settings.backsUpAutomatically = false
        [Keys.position, Keys.lastCheck, Keys.lastCompleted].forEach(defaults.removeObject(forKey:))
        lastCompletedAt = nil
        BGTaskScheduler.shared.cancelAllTaskRequests()
    }

    // MARK: - Running

    /// Uploads whatever is new. Returns when that is done, or is waiting for a connection or power.
    ///
    /// - Parameter libraryChanged: only for photos that weren't tried yet. Fetching an original from
    ///   iCloud also counts as a change to the library, and one that keeps failing would otherwise
    ///   be tried without end.
    func run(libraryChanged: Bool = false) async {
        if let current {
            runsAgain = true
            return await current.value
        }
        let work = Task {
            await runOnce(libraryChanged: libraryChanged)
            while runsAgain {
                runsAgain = false
                await runOnce(libraryChanged: true)
            }
        }
        current = work
        await work.value
        current = nil
    }

    private func runOnce(libraryChanged: Bool) async {
        guard settings.backsUpAutomatically, await prepare(), deviceLibrary.access.isUsable else { return }
        observe()
        defer { schedule() }

        let startedAt = Date()
        let position = PHPhotoLibrary.shared().currentChangeToken
        let new = deviceLibrary.assets(addedSince: savedPosition(),
                                       orCreatedSince: defaults.object(forKey: Keys.lastCheck) as? Date ?? startedAt)
        let identifiers = Set(new.map(\.localIdentifier))
        if libraryChanged, !identifiers.isEmpty, identifiers.isSubset(of: tried) { return }
        tried.formUnion(identifiers)
        if await importer.backUp(new) {
            savePosition(position, at: startedAt)
            lastCompletedAt = Date()
            defaults.set(lastCompletedAt, forKey: Keys.lastCompleted)
        } else {
            logger.notice("backup of \(new.count) new item(s) isn't finished")
        }
    }

    private func savedPosition() -> PHPersistentChangeToken? {
        defaults.data(forKey: Keys.position).flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: $0)
        }
    }

    private func savePosition(_ token: PHPersistentChangeToken, at date: Date) {
        let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
        defaults.set(data, forKey: Keys.position)
        defaults.set(date, forKey: Keys.lastCheck)
    }

    private func observe() {
        guard !isObserving else { return }
        isObserving = true
        PHPhotoLibrary.shared().register(self)
    }

    // MARK: - Background time

    /// Has to be called before the app has finished launching.
    func registerBackgroundTasks() {
        for identifier in [Self.refreshTask, Self.processingTask] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
                MainActor.assumeIsolated { self?.handle(task) }
            }
        }
    }

    private func handle(_ task: BGTask) {
        var isFinished = false
        var isExpired = false
        task.expirationHandler = { Task { @MainActor in isExpired = true } }
        Task {
            await run()
            isFinished = true
        }
        // Not kept waiting for Wi-Fi or a charger, nor past its time: the run is suspended with
        // the app then, and goes on when an upload ends or iOS grants the next turn.
        Task {
            while !isFinished, !isExpired, !importer.isWaiting {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            task.setTaskCompleted(success: isFinished)
        }
    }

    /// Asks for background time: a short turn soon, and a long one, which iOS usually grants
    /// overnight on power.
    func schedule() {
        guard settings.backsUpAutomatically else { return }
        let long = BGProcessingTaskRequest(identifier: Self.processingTask)
        long.requiresNetworkConnectivity = true
        long.requiresExternalPower = settings.backsUpOnlyWhileCharging
        for request in [BGAppRefreshTaskRequest(identifier: Self.refreshTask), long] {
            request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                logger.error("no background time: \(error, privacy: .public)")
            }
        }
    }
}

extension AutoBackupService: PHPhotoLibraryChangeObserver {
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in await run(libraryChanged: true) }
    }
}
