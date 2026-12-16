// SPDX-License-Identifier: MPL-2.0

import Flutter
import UIKit
import UniformTypeIdentifiers

/// Read-only folder access on iOS (decision 0004).
///
/// - The app's Documents folder is always a root (`UIFileSharingEnabled` and
///   `LSSupportsOpeningDocumentsInPlace` in the app's Info.plist make it visible
///   in Files and Finder). It needs no permission.
/// - Other folders are picked with `UIDocumentPickerViewController` and kept as
///   bookmarks (implicitly security-scoped on iOS). At launch every bookmark is
///   resolved (off the main thread) and `startAccessingSecurityScopedResource()`
///   is held for the life of the process, so the scanner (`dart:io`, any isolate)
///   and the audio engine can open `file://` URLs under the root. **Only this
///   plugin starts or stops security-scoped access**; the audio plugin never does.
/// - Nothing here writes, moves or deletes a file of a folder the app holds. The
///   picker grants read-write to the tree; read-only is enforced by this API
///   having no write call. A playlist file is picked and read in place, read
///   only; an export is a copy in the app's temporary folder that the system's
///   save dialog copies to the place the user chooses.
///
/// Threading: all bookmark, access and walk state lives on `queue` (serial);
/// replies go back on the main thread.
public class NeupodStoragePlugin: NSObject, FlutterPlugin, NeupodStorageApi, UIDocumentPickerDelegate {
  static let documentsId = "documents"
  private static let defaultsKey = "net.stuartfraser.neupod_storage.roots.v1"

  private struct Stored {
    let id: String
    var name: String
    var bookmark: Data
  }

  private struct Held {
    let url: URL
    /// True if startAccessingSecurityScopedResource() succeeded and must be balanced.
    let scoped: Bool
  }

  private weak var registrar: FlutterPluginRegistrar?
  private let queue = DispatchQueue(label: "net.stuartfraser.neupod_storage")
  /// Download states are metadata reads with no plugin state: they run here,
  /// not behind a walk on `queue`.
  private let statusQueue = DispatchQueue(label: "net.stuartfraser.neupod_storage.status", attributes: .concurrent)
  // Touched only on `queue`.
  private var stored: [Stored] = []
  private var held: [String: Held] = [:]
  private var walks: [String: Walk] = [:]
  // Touched only on the main thread.
  private var pendingPick: ((Result<StorageRoot?, Error>) -> Void)?
  private var pendingFile: ((Result<PickedFile?, Error>) -> Void)?
  private var pendingFileMax = 0
  private var filePicker: UIDocumentPickerViewController?
  private var pendingExport: ((Result<Bool, Error>) -> Void)?
  private var exportPicker: UIDocumentPickerViewController?
  private var exportFolder: URL?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = NeupodStoragePlugin()
    instance.registrar = registrar
    // Resolving bookmarks can touch the file system (an external drive, a
    // provider): never on the main thread at launch. Calls queue behind it.
    instance.queue.async { instance.loadAndResolve() }
    NeupodStorageApiSetup.setUp(binaryMessenger: registrar.messenger(), api: instance)
  }

  /// Runs [work] on `queue` and delivers its result on the main thread.
  private func onQueue<T>(_ completion: @escaping (Result<T, Error>) -> Void, _ work: @escaping () throws -> T) {
    queue.async {
      let result = Result { try work() }
      DispatchQueue.main.async { completion(result) }
    }
  }

  // MARK: Stored bookmarks (on `queue`)

  private func loadAndResolve() {
    let raw = UserDefaults.standard.array(forKey: Self.defaultsKey) as? [[String: Any]] ?? []
    stored = raw.compactMap { dict in
      guard let id = dict["id"] as? String, let name = dict["name"] as? String,
        let bookmark = dict["bookmark"] as? Data
      else { return nil }
      return Stored(id: id, name: name, bookmark: bookmark)
    }
    var changed = false
    for i in stored.indices where resolve(index: i) {
      changed = true
    }
    if changed { save() }
  }

  /// Resolves stored[index] and holds access. Returns true if the bookmark was stale and re-saved in `stored`.
  private func resolve(index: Int) -> Bool {
    let entry = stored[index]
    var stale = false
    guard
      let url = try? URL(
        resolvingBookmarkData: entry.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
    else { return false }  // Unresolvable (deleted, unplugged drive): the root shows as unavailable.
    if let old = held.removeValue(forKey: entry.id), old.scoped { old.url.stopAccessingSecurityScopedResource() }
    let scoped = url.startAccessingSecurityScopedResource()
    held[entry.id] = Held(url: url, scoped: scoped)
    guard stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    else { return false }
    stored[index].bookmark = fresh
    return true
  }

  private func save() {
    let raw: [[String: Any]] = stored.map { ["id": $0.id, "name": $0.name, "bookmark": $0.bookmark] }
    UserDefaults.standard.set(raw, forKey: Self.defaultsKey)
  }

  private var documentsURL: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
  }

  private func isReachable(_ id: String) -> Bool {
    guard let h = held[id] else { return false }
    return (try? h.url.checkResourceIsReachable()) ?? false
  }

  private func root(for entry: Stored) -> StorageRoot {
    StorageRoot(id: entry.id, displayName: entry.name, kind: .pickedFolder, available: isReachable(entry.id))
  }

  private func url(forRoot rootId: String) -> URL? {
    if rootId == Self.documentsId { return documentsURL }
    return held[rootId]?.url
  }

  /// Adds a folder the user has just granted (picker or test hook), or returns the root already holding it.
  private func add(url: URL, scoped: Bool) throws -> StorageRoot {
    let path = url.standardizedFileURL.resolvingSymlinksInPath().path
    for entry in stored {
      if let h = held[entry.id], h.url.standardizedFileURL.resolvingSymlinksInPath().path == path {
        if scoped { url.stopAccessingSecurityScopedResource() }  // Already held through the stored entry.
        return root(for: entry)
      }
    }
    let bookmark: Data
    do {
      bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    } catch {
      if scoped { url.stopAccessingSecurityScopedResource() }
      throw PigeonError(code: "bookmark-failed", message: error.localizedDescription, details: nil)
    }
    let entry = Stored(id: UUID().uuidString, name: url.lastPathComponent, bookmark: bookmark)
    stored.append(entry)
    held[entry.id] = Held(url: url, scoped: scoped)
    save()
    return root(for: entry)
  }

  // MARK: NeupodStorageApi

  func pickFolder(completion: @escaping (Result<StorageRoot?, Error>) -> Void) {
    if dialogOpen {
      completion(.failure(PigeonError(code: "busy", message: "the folder picker is already open", details: nil)))
      return
    }
    guard let presenter = topViewController() else {
      completion(.failure(PigeonError(code: "no-activity", message: "no view controller to present from", details: nil)))
      return
    }
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
    picker.allowsMultipleSelection = false
    picker.delegate = self
    pendingPick = completion
    presenter.present(picker, animated: true)
  }

  public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    if controller === filePicker {
      filePicked(urls.first)
      return
    }
    if controller === exportPicker {
      exportDone(saved: true)
      return
    }
    guard let completion = pendingPick else { return }
    pendingPick = nil
    guard let url = urls.first else {
      completion(.success(nil))
      return
    }
    let scoped = url.startAccessingSecurityScopedResource()
    onQueue(completion) { try self.add(url: url, scoped: scoped) }
  }

  public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    if controller === filePicker {
      filePicked(nil)
      return
    }
    if controller === exportPicker {
      exportDone(saved: false)
      return
    }
    pendingPick?(.success(nil))
    pendingPick = nil
  }

  func listRoots(completion: @escaping (Result<[StorageRoot], Error>) -> Void) {
    onQueue(completion) {
      // A bookmark that did not resolve at launch (a drive plugged in since,
      // a provider that was slow) gets another chance on every listing.
      var changed = false
      for i in self.stored.indices where !self.isReachable(self.stored[i].id) {
        if self.resolve(index: i) { changed = true }
      }
      if changed { self.save() }
      let docs = StorageRoot(id: Self.documentsId, displayName: "neuPod", kind: .appDocuments, available: true)
      return [docs] + self.stored.map(self.root(for:))
    }
  }

  // Android's shared music collection (MediaStore) has no iOS counterpart.
  func addSharedCollection(completion: @escaping (Result<StorageRoot?, Error>) -> Void) {
    completion(.failure(PigeonError(code: "unsupported", message: "the shared music collection is Android only", details: nil)))
  }

  func removeRoot(rootId: String, completion: @escaping (Result<Void, Error>) -> Void) {
    onQueue(completion) {
      if rootId == Self.documentsId {
        throw PigeonError(code: "not-removable", message: "the Documents folder is always a root", details: nil)
      }
      // Cancel its walks before access ends.
      self.walks = self.walks.filter { $0.value.rootId != rootId }
      if let h = self.held.removeValue(forKey: rootId), h.scoped {
        h.url.stopAccessingSecurityScopedResource()
      }
      self.stored.removeAll { $0.id == rootId }
      self.save()
    }
  }

  func startWalk(rootId: String, completion: @escaping (Result<String, Error>) -> Void) {
    onQueue(completion) {
      guard let root = self.url(forRoot: rootId), (try? root.checkResourceIsReachable()) == true else {
        throw PigeonError(code: "root-unavailable", message: "no access to \(rootId)", details: nil)
      }
      guard let walk = Walk(rootId: rootId, root: root) else {
        throw PigeonError(code: "root-unavailable", message: "cannot list \(rootId)", details: nil)
      }
      let id = UUID().uuidString
      self.walks[id] = walk
      return id
    }
  }

  func nextWalkBatch(walkId: String, maxEntries: Int64, completion: @escaping (Result<WalkBatch, Error>) -> Void) {
    let limit = max(1, Int(maxEntries))
    // The walk is looked up on `queue`, but its page is listed on the walk's
    // own queue: an enumerator stuck in a provider then holds up only its
    // own walk, never `listRoots`, `removeRoot`, `requestDownload` or
    // another root's walk.
    queue.async {
      guard let walk = self.walks[walkId] else {
        let error = PigeonError(
          code: "no-walk", message: "unknown, cancelled or finished walk \(walkId)", details: nil)
        DispatchQueue.main.async { completion(.failure(error)) }
        return
      }
      walk.queue.async {
        let batch = walk.next(limit: limit)
        if batch.done { self.queue.async { self.walks.removeValue(forKey: walkId) } }
        DispatchQueue.main.async { completion(.success(batch)) }
      }
    }
  }

  func cancelWalk(walkId: String) throws {
    queue.async { self.walks.removeValue(forKey: walkId) }
  }

  // MARK: iCloud downloads (owner decision 7)

  /// Asks iOS to download a file that a walk reported as not downloaded. iOS
  /// fetches it in the background (its own networking, not the app's); the
  /// app reads nothing until a later walk sees the file on the device. This
  /// never writes, moves or deletes: the file's content is the user's, as it
  /// is in iCloud.
  func requestDownload(uri: String, completion: @escaping (Result<Void, Error>) -> Void) {
    onQueue(completion) {
      guard let given = URL(string: uri), given.isFileURL else {
        throw PigeonError(code: "not-in-root", message: "not a file of a library folder", details: nil)
      }
      // Symlinks resolved on the whole URL, so a link inside a library
      // folder that points outside it is not under the root.
      let url = given.standardizedFileURL.resolvingSymlinksInPath()
      guard self.isUnderRoot(url) else {
        throw PigeonError(code: "not-in-root", message: "not a file of a library folder", details: nil)
      }
      let real = ICloudItem.realURL(url)
      // An error left from an earlier attempt is not this request's failure.
      ICloudItem.noteStaleError(for: real)
      do {
        try FileManager.default.startDownloadingUbiquitousItem(at: real)
      } catch {
        throw PigeonError(code: "download-failed", message: error.localizedDescription, details: nil)
      }
    }
  }

  func downloadStates(uris: [String], completion: @escaping (Result<[DownloadState], Error>) -> Void) {
    statusQueue.async {
      let states = uris.map { uri -> DownloadState in
        guard let url = URL(string: uri), url.isFileURL else { return .missing }
        return ICloudItem.downloadState(url)
      }
      DispatchQueue.main.async { completion(.success(states)) }
    }
  }

  /// Whether [url]'s folder is Documents or a held root, or inside one.
  /// Compares the folder, which exists even while the file is only a
  /// placeholder, with symlinks resolved (/var and /private/var).
  private func isUnderRoot(_ url: URL) -> Bool {
    func canonical(_ u: URL) -> String { u.standardizedFileURL.resolvingSymlinksInPath().path }
    let dir = canonical(url.deletingLastPathComponent())
    return ([documentsURL] + held.values.map { $0.url }).contains { root in
      let r = canonical(root)
      return dir == r || dir.hasPrefix(r.hasSuffix("/") ? r : r + "/")
    }
  }

  func openFd(uri: String, completion: @escaping (Result<Int64, Error>) -> Void) {
    completion(.failure(PigeonError(code: "unsupported", message: "iOS reads file:// URIs directly", details: nil)))
  }

  func appSupportPath() throws -> String {
    do {
      // Application Support/library, excluded from iCloud and device backups:
      // the library is rebuilt by rescanning (decision 0005).
      var dir = try FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
      ).appendingPathComponent("library", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try dir.setResourceValues(values)
      return dir.path
    } catch {
      throw PigeonError(code: "no-directory", message: error.localizedDescription, details: nil)
    }
  }

  func backedUpDataPath() throws -> String {
    // Application Support/stats, kept by iCloud and device backups (owner decision 20: ratings and play counts
    // survive a restore). The flag is set explicitly and read back, so a folder that was once excluded is fixed.
    // Excluding or including a folder applies to everything in it.
    var dir: URL
    do {
      dir = try FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
      ).appendingPathComponent("stats", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = false
      try dir.setResourceValues(values)
    } catch {
      throw PigeonError(code: "no-directory", message: error.localizedDescription, details: nil)
    }
    if try excluded(dir) {
      throw PigeonError(code: "no-directory", message: "\(dir.path) is still excluded from backup", details: nil)
    }
    return dir.path
  }

  func isExcludedFromBackup(path: String) throws -> Bool {
    try excluded(URL(fileURLWithPath: path))
  }

  private func excluded(_ url: URL) throws -> Bool {
    do {
      var u = url
      u.removeAllCachedResourceValues()
      return try u.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup ?? false
    } catch {
      throw PigeonError(code: "no-file", message: error.localizedDescription, details: nil)
    }
  }

  func debugAddRoot(path: String) throws -> StorageRoot {
    #if DEBUG
      let url = URL(fileURLWithPath: path, isDirectory: true)
      let scoped = url.startAccessingSecurityScopedResource()
      return try queue.sync { try self.add(url: url, scoped: scoped) }
    #else
      throw PigeonError(code: "unsupported", message: "debugAddRoot is for debug builds", details: nil)
    #endif
  }

  // MARK: Playlist files

  /// Whether one of this plugin's pickers is open (a second would lose the first's answer). Main thread.
  private var dialogOpen: Bool { pendingPick != nil || pendingFile != nil || pendingExport != nil }

  /// The most of a playlist file read at once (the app asks for 256 KiB, as the device reads).
  private static let maxReadBytes: Int64 = 16 * 1024 * 1024

  func pickFile(maxBytes: Int64, completion: @escaping (Result<PickedFile?, Error>) -> Void) {
    if dialogOpen {
      completion(.failure(PigeonError(code: "busy", message: "a picker is already open", details: nil)))
      return
    }
    guard let presenter = topViewController() else {
      completion(.failure(PigeonError(code: "no-activity", message: "no view controller to present from", details: nil)))
      return
    }
    var types: [UTType] = [.m3uPlaylist]
    for ext in ["m3u8", "m3u"] {
      if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
    }
    // Opened in place (not copied): its security-scoped access is held only for the read, and no
    // bookmark is kept. The caller checks the name.
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
    picker.allowsMultipleSelection = false
    picker.delegate = self
    pendingFile = completion
    pendingFileMax = Int(min(max(0, maxBytes), Self.maxReadBytes))
    filePicker = picker
    presenter.present(picker, animated: true)
  }

  private func filePicked(_ url: URL?) {
    guard let completion = pendingFile else { return }
    let limit = pendingFileMax
    pendingFile = nil
    filePicker = nil
    guard let url else {
      completion(.success(nil))
      return
    }
    statusQueue.async {
      let result = Result<PickedFile?, Error> { try self.readPicked(url, maxBytes: limit) }
      DispatchQueue.main.async { completion(result) }
    }
  }

  func debugReadFile(uri: String, maxBytes: Int64, completion: @escaping (Result<PickedFile, Error>) -> Void) {
    #if DEBUG
      guard let url = URL(string: uri), url.isFileURL else {
        completion(.failure(PigeonError(code: "open-failed", message: "not a file URL", details: nil)))
        return
      }
      let limit = Int(min(max(0, maxBytes), Self.maxReadBytes))
      statusQueue.async {
        let result = Result<PickedFile, Error> { try self.readPicked(url, maxBytes: limit) }
        DispatchQueue.main.async { completion(result) }
      }
    #else
      completion(.failure(PigeonError(code: "unsupported", message: "debugReadFile is for debug builds", details: nil)))
    #endif
  }

  /// Reads at most [maxBytes] of [url] (one byte more, to know whether there is more), in a
  /// coordinated read as Apple asks for a picked document, and finds the root it is in.
  private func readPicked(_ url: URL, maxBytes: Int) throws -> PickedFile {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    var data: Data?
    var readError: Error?
    var coordError: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordError) {
      real in
      do {
        let handle = try FileHandle(forReadingFrom: real)
        defer { try? handle.close() }
        data = try handle.read(upToCount: maxBytes + 1) ?? Data()
      } catch {
        readError = error
      }
    }
    if let error = coordError ?? readError as NSError? {
      throw PigeonError(code: "open-failed", message: error.localizedDescription, details: nil)
    }
    let all = data ?? Data()
    let cut = all.count > maxBytes
    let found = queue.sync { self.locate(url) }
    return PickedFile(
      name: url.lastPathComponent, bytes: FlutterStandardTypedData(bytes: cut ? all.prefix(maxBytes) : all), cut: cut,
      rootId: found?.0, relPath: found?.1)
  }

  /// The root (Documents or a held folder) that [url] is in, the deepest one, and its path there. On `queue`.
  private func locate(_ url: URL) -> (String, String)? {
    func canonical(_ u: URL) -> String { u.standardizedFileURL.resolvingSymlinksInPath().path }
    let file = canonical(url)
    var best: (String, String, Int)?
    let roots = [(Self.documentsId, documentsURL)] + stored.compactMap { s in held[s.id].map { (s.id, $0.url) } }
    for (id, root) in roots {
      let r = canonical(root)
      let prefix = r.hasSuffix("/") ? r : r + "/"
      guard file.hasPrefix(prefix), file.count > prefix.count else { continue }
      if best == nil || prefix.count > best!.2 { best = (id, String(file.dropFirst(prefix.count)), prefix.count) }
    }
    return best.map { ($0.0, $0.1) }
  }

  func exportFile(name: String, bytes: FlutterStandardTypedData, completion: @escaping (Result<Bool, Error>) -> Void) {
    if dialogOpen {
      completion(.failure(PigeonError(code: "busy", message: "a picker is already open", details: nil)))
      return
    }
    guard let presenter = topViewController() else {
      completion(.failure(PigeonError(code: "no-activity", message: "no view controller to present from", details: nil)))
      return
    }
    let safe = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
    // A copy in a folder of its own in the app's temporary folder, which the save dialog copies to the
    // place the user chooses; the folder is removed once the dialog is done.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "neupod-export-\(UUID().uuidString)", isDirectory: true)
    let file = folder.appendingPathComponent(safe.isEmpty ? "Playlist.m3u8" : safe)
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try bytes.data.write(to: file, options: .atomic)
    } catch {
      removeExportCopy(folder)
      completion(.failure(PigeonError(code: "write-failed", message: error.localizedDescription, details: nil)))
      return
    }
    let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
    picker.delegate = self
    pendingExport = completion
    exportPicker = picker
    exportFolder = folder
    presenter.present(picker, animated: true)
  }

  private func exportDone(saved: Bool) {
    let completion = pendingExport
    pendingExport = nil
    exportPicker = nil
    if let folder = exportFolder { removeExportCopy(folder) }
    exportFolder = nil
    completion?(.success(saved))
  }

  /// Removes the export's own copy in the app's temporary folder; never anything else.
  private func removeExportCopy(_ folder: URL) {
    guard folder.path.hasPrefix(FileManager.default.temporaryDirectory.path),
      folder.lastPathComponent.hasPrefix("neupod-export-")
    else { return }
    try? FileManager.default.removeItem(at: folder)
  }

  // MARK: Helpers

  private func topViewController() -> UIViewController? {
    var top = registrar?.viewController
    if top == nil {
      top = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap { $0.windows }
        .first { $0.isKeyWindow }?.rootViewController
    }
    while let presented = top?.presentedViewController { top = presented }
    return top
  }
}

/// How an iCloud file that is not on the device shows itself, from metadata
/// alone (never a read: reading a file that is not downloaded makes iOS fetch
/// it, or blocks until it has):
///
/// - a hidden placeholder `.Name.ext.icloud` in place of `Name.ext` (iCloud
///   Drive's older layout, still used for some containers);
/// - `ubiquitousItemDownloadingStatus` `notDownloaded`;
/// - the APFS dataless flag (`SF_DATALESS` in `st_flags`), which File Provider
///   sets on any file whose content is not local, including providers that
///   report no downloading status. `lstat` reads the inode only and does not
///   materialise the file.
enum ICloudItem {
  static let placeholderSuffix = ".icloud"
  /// `SF_DATALESS` in <sys/stat.h>, spelled out in case the SDK's Swift
  /// overlay does not import it.
  static let datalessFlag: UInt32 = 0x4000_0000

  /// The real file name for a placeholder name (`.a.flac.icloud` gives
  /// `a.flac`), or nil if [name] is not one.
  static func realName(ofPlaceholder name: String) -> String? {
    guard name.hasPrefix("."), name.hasSuffix(placeholderSuffix), name.count > 1 + placeholderSuffix.count
    else { return nil }
    return String(name.dropFirst().dropLast(placeholderSuffix.count))
  }

  /// The URL of the file a placeholder stands for, or [url] itself.
  static func realURL(_ url: URL) -> URL {
    guard let real = realName(ofPlaceholder: url.lastPathComponent) else { return url }
    return url.deletingLastPathComponent().appendingPathComponent(real)
  }

  private static let staleLock = NSLock()
  /// For each file asked for, the downloading error it had just before the
  /// request (by path). The same error read back afterwards is old news:
  /// iOS keeps the last error on the item until a new attempt replaces it.
  private static var staleErrors: [String: String] = [:]
  /// The paths in [staleErrors], oldest first.
  private static var staleOrder: [String] = []

  private static func currentError(_ real: URL) -> NSError? {
    var u = real
    u.removeAllCachedResourceValues()
    return (try? u.resourceValues(forKeys: [.ubiquitousItemDownloadingErrorKey]))?
      .ubiquitousItemDownloadingError as NSError?
  }

  private static func describe(_ e: NSError) -> String { "\(e.domain) \(e.code) \(e.userInfo.description)" }

  /// Most files remembered at once; past it the oldest notes are dropped
  /// (a dropped note can only make an old error read as `failed`).
  static let staleErrorLimit = 256

  static func noteStaleError(for real: URL) {
    let old = currentError(real).map(describe)
    staleLock.lock()
    defer { staleLock.unlock() }
    staleErrors[real.path] = old
    if old != nil {
      staleOrder.removeAll { $0 == real.path }
      staleOrder.append(real.path)
      while staleOrder.count > staleErrorLimit { staleErrors.removeValue(forKey: staleOrder.removeFirst()) }
    }
  }

  /// A request that has settled (downloaded, failed or gone) needs no note.
  private static func forgetStaleError(for real: URL) {
    staleLock.lock()
    defer { staleLock.unlock() }
    if staleErrors.removeValue(forKey: real.path) != nil { staleOrder.removeAll { $0 == real.path } }
  }

  /// Whether [error] on [real] is a new one, not the one it had before the
  /// request.
  private static func isFresh(_ error: NSError, for real: URL) -> Bool {
    staleLock.lock()
    defer { staleLock.unlock() }
    return staleErrors[real.path] != describe(error)
  }

  static func placeholderURL(_ real: URL) -> URL {
    real.deletingLastPathComponent().appendingPathComponent("." + real.lastPathComponent + placeholderSuffix)
  }

  static func isDataless(_ path: String) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0 else { return false }
    return st.st_flags & datalessFlag != 0
  }

  /// Where the download of the file at [url] (a real URL or a placeholder's)
  /// stands. Metadata only.
  static func downloadState(_ url: URL) -> DownloadState {
    let real = realURL(url)
    let state = stateOf(real)
    switch state {
    case .downloaded, .failed, .missing: forgetStaleError(for: real)
    case .notDownloaded, .downloading: break
    }
    return state
  }

  private static func stateOf(_ real: URL) -> DownloadState {
    let fm = FileManager.default
    let placeholder = fm.fileExists(atPath: placeholderURL(real).path)
    guard placeholder || fm.fileExists(atPath: real.path) else { return .missing }
    var u = real
    u.removeAllCachedResourceValues()
    let v = try? u.resourceValues(forKeys: [
      .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey, .ubiquitousItemDownloadingErrorKey,
    ])
    if v?.ubiquitousItemIsDownloading == true { return .downloading }
    if let error = v?.ubiquitousItemDownloadingError as NSError?, isFresh(error, for: real) { return .failed }
    if placeholder || v?.ubiquitousItemDownloadingStatus == .notDownloaded || isDataless(real.path) {
      return .notDownloaded
    }
    return .downloaded
  }
}

/// A pull-based recursive listing of one root. Created and looked up on the
/// plugin's queue; its pages are listed on its own `queue`, one at a time.
final class Walk {
  /// Pages of this walk are listed here, one at a time, off the plugin's
  /// queue (see `nextWalkBatch`).
  let queue = DispatchQueue(label: "net.stuartfraser.neupod_storage.walk")
  /// What every entry needs: file system metadata, answered from the
  /// directory listing.
  private static let localKeys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
  /// Plus, under an iCloud root, the download status. Any `ubiquitous*` key
  /// is asked of the system's file provider daemon file by file, about 2 ms
  /// a file on the simulator and 5 ms on an iPhone 15 Pro: asked of every
  /// file, it made a rescan with nothing changed take 100 s at 20,000
  /// tracks (docs/app/PROGRESS.md, Note of 2026-12-08). The app's Documents
  /// folder is the slow one: "On My iPhone" goes through the file provider,
  /// so each answer is a round trip, and it is always nil there. A folder
  /// that is not in iCloud holds nothing that is (outside iCloud
  /// `isUbiquitousItem` is false or nil, and so is the download status), so
  /// the status is asked only under a root in iCloud, or one whose answer
  /// cannot be read. A file evicted by any provider is still found from the
  /// placeholder name and the dataless flag, which cost nothing extra.
  private static let iCloudKeys: [URLResourceKey] = localKeys + [.ubiquitousItemDownloadingStatusKey]
  /// [localKeys] or [iCloudKeys], chosen once for the root on the first
  /// page, so on the walk's own `queue`: a provider slow to answer for the
  /// root then holds up only this walk, never the plugin's queue.
  private lazy var keys: [URLResourceKey] = Self.keys(forRoot: root)

  /// In iCloud: true. Not: false, or no value (the volume has no iCloud
  /// storage; the app's Documents folder answers so). A root whose answer
  /// cannot be read is taken as in iCloud.
  private static func keys(forRoot root: URL) -> [URLResourceKey] {
    var url = root
    url.removeAllCachedResourceValues()
    let inICloud: Bool
    do {
      inICloud = try url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem ?? false
    } catch {
      inICloud = true
    }
    return inICloud ? iCloudKeys : localKeys
  }
  /// How long a page waits for its coordinated read to start before giving
  /// up on it (another process holding a write on the folder, a provider
  /// that does not answer). The walk then ends incomplete: the scan keeps
  /// what it had and never hangs.
  static let coordinationWait: TimeInterval = 15

  let rootId: String
  private let root: URL
  private let enumerator: FileManager.DirectoryEnumerator
  /// Path components of the current item relative to the root, kept from `enumerator.level`
  /// so that symlinked prefixes (/var vs /private/var) never matter.
  private var stack: [String] = []
  /// Set when part of the tree could not be listed; the walk is then not complete.
  private var incomplete = false
  private let errors: ErrorFlag

  /// The enumerator's error handler runs synchronously inside nextObject().
  private final class ErrorFlag { var hit = false }

  init?(rootId: String, root: URL) {
    self.rootId = rootId
    self.root = root
    let flag = ErrorFlag()
    errors = flag
    // Hidden files are not skipped by the enumerator, so iCloud placeholders
    // (".Name.ext.icloud") are seen; other hidden names are skipped below.
    // A placeholder downloaded while the walk runs may be seen twice (as the
    // placeholder and as the file); the scanner keys on the relative path, so
    // it is still one track. Only the local keys are prefetched with the
    // listing; under an iCloud root the download status is asked file by
    // file in `next`.
    guard
      let e = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: Self.localKeys, options: [],
        errorHandler: { _, _ in
          flag.hit = true  // an unreadable folder: carry on, but the walk is not complete
          return true
        })
    else { return nil }
    enumerator = e
  }

  func next(limit: Int) -> WalkBatch {
    var out: [StorageEntry] = []
    var done = false
    // Coordinated metadata read of the tree, as Apple asks for iCloud folders.
    // `.immediatelyAvailableMetadataOnly`: never wait for a provider to
    // fetch anything. A watchdog cancels the coordination if it has not
    // started within `coordinationWait`; `cancel()` stops only a wait, never
    // a running accessor.
    let coordinator = NSFileCoordinator(filePresenter: nil)
    let watchdog = DispatchWorkItem { coordinator.cancel() }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.coordinationWait, execute: watchdog)
    var coordError: NSError?
    var ran = false
    coordinator.coordinate(readingItemAt: root, options: [.immediatelyAvailableMetadataOnly], error: &coordError) { _ in
      watchdog.cancel()
      ran = true
      let keys = Set(self.keys)  // the root's answer, read on the first page
      while out.count < limit {
        guard let url = enumerator.nextObject() as? URL else {
          done = true
          return
        }
        let level = enumerator.level
        let name = url.lastPathComponent
        stack.removeLast(max(0, stack.count - (level - 1)))
        stack.append(name)
        if level > 64 {  // depth cap: a link loop or a pathological tree
          enumerator.skipDescendants()
          incomplete = true
          continue
        }
        let values = try? url.resourceValues(forKeys: keys)
        if values?.isDirectory == true {
          if name.hasPrefix(".") { enumerator.skipDescendants() }
          continue
        }
        var relName = name
        var fileURL = url
        var state = EntryState.local
        if name.hasPrefix(".") {
          // Hidden: only an iCloud placeholder is listed, under the name and
          // URL of the file it stands for (the URI then stays the same once
          // the file is downloaded).
          guard let real = ICloudItem.realName(ofPlaceholder: name) else { continue }
          relName = real
          fileURL = ICloudItem.realURL(url)
          state = .notDownloaded
        } else if values?.ubiquitousItemDownloadingStatus == .notDownloaded || ICloudItem.isDataless(url.path) {
          state = .notDownloaded
        }
        let rel = (stack.dropLast() + [relName]).joined(separator: "/")
        let size = Int64(values?.fileSize ?? 0)
        let mtime = Int64((values?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
        out.append(
          StorageEntry(
            relPath: rel, uri: fileURL.absoluteString, size: state == .local ? size : 0, modifiedMs: mtime,
            state: state))
      }
    }
    watchdog.cancel()
    if coordError != nil || !ran {
      // The coordinated read failed: end the walk, and say it is incomplete.
      incomplete = true
      done = true
    }
    if errors.hit { incomplete = true }
    if done, (try? root.checkResourceIsReachable()) != true {
      incomplete = true  // the drive or provider went away: the enumerator just ran dry
    }
    return WalkBatch(entries: out, done: done, complete: done && !incomplete)
  }
}
