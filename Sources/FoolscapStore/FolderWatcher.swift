import Foundation

/// Watches the notebook folder for changes made by other processes (iCloud,
/// another editor). Two mechanisms are combined and debounced: an
/// NSFilePresenter on the root, which iCloud notifies directly, and a
/// DispatchSource on the Daily directory as a belt-and-braces fallback.
public final class FolderWatcher: NSObject, NSFilePresenter, @unchecked Sendable {
    public let presentedItemURL: URL?
    public let presentedItemOperationQueue = OperationQueue()
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "foolscap.folderwatcher")
    private var pending: DispatchWorkItem?
    /// Read and written on `queue`: once stopped, queued events are dropped.
    private var active = false
    private var sources: [DispatchSourceFileSystemObject] = []
    private var started = false
    /// Until when the directory sources' events are the app's own writes (on `queue`).
    private var ownWriteUntil: DispatchTime = .now()

    public init(root: URL, watchedSubdirectories: [URL], onChange: @escaping @Sendable () -> Void) {
        presentedItemURL = root
        self.onChange = onChange
        super.init()
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
        for dir in watchedSubdirectories { addSource(for: dir) }
    }

    public func start() {
        guard !started else { return }
        started = true
        queue.sync { active = true }
        NSFileCoordinator.addFilePresenter(self)
        sources.forEach { $0.resume() }
    }

    public func stop() {
        guard started else { return }
        started = false
        // A debounced callback still pending would rescan after a restore
        // had already begun replacing the files.
        queue.sync { active = false; pending?.cancel(); pending = nil }
        NSFileCoordinator.removeFilePresenter(self)
        sources.forEach { $0.cancel() }
        sources.removeAll()
    }

    deinit { stop() }

    private func addSource(for dir: URL) {
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .attrib], queue: queue)
        src.setEventHandler { [weak self] in self?.directoryChanged() }
        src.setCancelHandler { close(fd) }
        sources.append(src)
    }

    /// A save is about to write a note. Its coordinated write passes this presenter,
    /// so the presenter hears nothing, but the directory source on `Daily/` sees the
    /// atomic rename: without this each autosave of a daily note came back 0.3 s later
    /// as an external change, a rescan stat-ing every note and a reload of every shelf.
    public func noteOwnWrite() {
        queue.sync { ownWriteUntil = .now() + 1.0 }
    }

    /// Runs on `queue`. The presenter still reports iCloud's changes inside the window.
    private func directoryChanged() {
        guard DispatchTime.now() >= ownWriteUntil else { return }
        schedule()
    }

    private func schedule() {
        queue.async { [self] in
            guard active else { return }
            pending?.cancel()
            let item = DispatchWorkItem { [onChange] in onChange() }
            pending = item
            queue.asyncAfter(deadline: .now() + 0.3, execute: item)
        }
    }

    // MARK: NSFilePresenter
    public func presentedItemDidChange() { schedule() }
    public func presentedSubitemDidChange(at url: URL) { schedule() }
    public func presentedSubitemDidAppear(at url: URL) { schedule() }
    public func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { schedule() }
    public func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        schedule(); completionHandler(nil)
    }
}
