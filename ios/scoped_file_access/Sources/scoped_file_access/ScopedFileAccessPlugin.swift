import Flutter
import UIKit
import UniformTypeIdentifiers

public class ScopedFileAccessPlugin: NSObject, FlutterPlugin, AppleFileAccessHostApi {
  /// 进程级共享协调器：iOS/macOS 多场景共享同一份持久化书签与作用域计数。
  static let sharedFileAccess = SecurityScopedFileAccessCoordinator()

  private static let pendingOpenedPathsLock = NSLock()
  private static var pendingOpenedPaths: [String] = []
  private static var isOpenedFilesReady = false

  private var openedFilesFlutterApi: AppleOpenedFilesFlutterApi?
  let fileAccess: SecurityScopedFileAccessCoordinator

  public override convenience init() {
    self.init(fileAccess: Self.sharedFileAccess)
  }

  init(fileAccess: SecurityScopedFileAccessCoordinator) {
    self.fileAccess = fileAccess
    super.init()
  }

  private enum ActivePickerMode {
    case directory(CheckedContinuation<AppleDirectoryPickResult, Never>)
    case files(CheckedContinuation<[String]?, Never>)
  }

  private var activePickerMode: ActivePickerMode?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = ScopedFileAccessPlugin()
    instance.openedFilesFlutterApi = AppleOpenedFilesFlutterApi(binaryMessenger: registrar.messenger())
    AppleFileAccessHostApiSetup.setUp(binaryMessenger: registrar.messenger(), api: instance)
    registrar.addSceneDelegate(instance)
  }

  // MARK: - AppleFileAccessHostApi

  @MainActor
  func pickAndAuthorizeDirectory() async -> AppleDirectoryPickResult {
    guard activePickerMode == nil else {
      return AppleDirectoryPickResult(path: nil, denied: false)
    }

    return await withCheckedContinuation { continuation in
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
      picker.allowsMultipleSelection = false
      picker.delegate = self

      guard let topVC = Self.findTopViewController() else {
        continuation.resume(returning: AppleDirectoryPickResult(path: nil, denied: false))
        return
      }

      self.activePickerMode = .directory(continuation)
      topVC.present(picker, animated: true)
    }
  }

  @MainActor
  func pickAndAuthorizeFiles(extensions: [String]?, allowMultiple: Bool) async -> [String]? {
    guard activePickerMode == nil else {
      return nil
    }

    let mappedTypes = (extensions ?? [])
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }
      .filter { !$0.isEmpty }
      .compactMap { UTType(filenameExtension: $0) }
    let contentTypes = mappedTypes.isEmpty ? [UTType.item] : mappedTypes

    return await withCheckedContinuation { continuation in
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
      picker.allowsMultipleSelection = allowMultiple
      picker.delegate = self

      guard let topVC = Self.findTopViewController() else {
        continuation.resume(returning: nil)
        return
      }

      self.activePickerMode = .files(continuation)
      topVC.present(picker, animated: true)
    }
  }

  func registerPersistentAccess(path: String) throws -> Bool {
    fileAccess.registerPersistentAccess(for: path)
  }

  func forgetPersistentAccess(path: String) throws {
    fileAccess.forgetPersistentAccess(for: path)
  }

  func hasPersistentAccess(path: String) throws -> Bool {
    fileAccess.hasPersistentAccess(for: path)
  }

  func listPersistentAccessPaths() throws -> [String] {
    fileAccess.listPersistentAccessPaths()
  }

  func resolveBookmarkPath(path: String) throws -> String? {
    fileAccess.resolveBookmarkPath(for: path)
  }

  func beginScopedAccess(path: String, holder: String) throws -> Bool {
    fileAccess.beginScopedAccess(for: path, holder: holder)
  }

  func endScopedAccess(path: String, holder: String) throws {
    fileAccess.releaseAccess(for: path, holder: holder)
  }

  func getDirectoryDisplayName(path: String) throws -> String? {
    Self.resolveDisplayName(forPath: path)
  }

  func drainPendingOpenedFiles() throws -> [String] {
    Self.pendingOpenedPathsLock.lock()
    defer { Self.pendingOpenedPathsLock.unlock() }
    Self.isOpenedFilesReady = true
    let paths = Self.pendingOpenedPaths
    Self.pendingOpenedPaths.removeAll()
    return paths
  }

  // MARK: - Helpers

  private static func findTopViewController() -> UIViewController? {
    var topVC: UIViewController?
    if let scene = UIApplication.shared.connectedScenes
      .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
       let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
      topVC = window.rootViewController
    } else if let window = UIApplication.shared.windows.first(where: { $0.isKeyWindow })
      ?? UIApplication.shared.windows.first {
      topVC = window.rootViewController
    }
    while let presented = topVC?.presentedViewController {
      topVC = presented
    }
    return topVC
  }

  private static func isDirectoryReadable(path: String) -> Bool {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
      return false
    }
    do {
      _ = try FileManager.default.contentsOfDirectory(atPath: path)
      return true
    } catch {
      return false
    }
  }

  static func resolveDisplayName(forPath path: String) -> String? {
    let url = URL(fileURLWithPath: path)
    return resolveDisplayName(for: url)
  }

  static func resolveDisplayName(for url: URL) -> String? {
    let standardized = url.standardizedFileURL.resolvingSymlinksInPath()

    if let values = try? standardized.resourceValues(forKeys: [.localizedNameKey]),
       let localizedName = values.localizedName,
       !localizedName.isEmpty,
       localizedName != "Documents",
       localizedName != "Document",
       localizedName != standardized.lastPathComponent {
      return localizedName
    }

    let fmDisplayName = FileManager.default.displayName(atPath: standardized.path)
    if !fmDisplayName.isEmpty,
       fmDisplayName != "Documents",
       fmDisplayName != "Document",
       fmDisplayName != standardized.lastPathComponent {
      return fmDisplayName
    }

    let resolvedPath = standardized.path
    if resolvedPath.hasSuffix("/Documents")
      || resolvedPath.hasSuffix("/Document")
      || standardized.lastPathComponent == "Documents" {
      if let appDocPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        .first?.standardizedFileURL.resolvingSymlinksInPath().path {
        if resolvedPath == appDocPath || url.standardizedFileURL.path == appDocPath {
          let appName = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String
            ?? Bundle.main.infoDictionary?["CFBundleName"] as? String
            ?? "App"
          return appName
        }
      }
      return "Documents"
    }

    return nil
  }

  #if DEBUG
  static func debugResetPendingOpenedPathsForTest() {
    pendingOpenedPathsLock.lock()
    pendingOpenedPaths.removeAll()
    isOpenedFilesReady = false
    pendingOpenedPathsLock.unlock()
  }
  #endif

  private func notifyOpenedPaths(_ paths: [String]) {
    guard !paths.isEmpty else { return }
    var targetApi: AppleOpenedFilesFlutterApi?
    Self.pendingOpenedPathsLock.lock()
    if Self.isOpenedFilesReady, let api = openedFilesFlutterApi {
      targetApi = api
    } else {
      Self.pendingOpenedPaths.append(contentsOf: paths)
    }
    Self.pendingOpenedPathsLock.unlock()

    if let targetApi {
      Task { @MainActor in
        try? await targetApi.onOpenedFiles(paths: paths)
      }
    }
  }

  @discardableResult
  func handleOpenedFileURLs(_ urls: [URL]) -> [String] {
    var paths: [String] = []
    for url in urls {
      guard url.isFileURL else { continue }
      let started = url.startAccessingSecurityScopedResource()
      defer {
        if started {
          url.stopAccessingSecurityScopedResource()
        }
      }
      _ = fileAccess.registerPersistentAccess(for: url)
      paths.append(url.standardizedFileURL.resolvingSymlinksInPath().path)
    }
    notifyOpenedPaths(paths)
    return paths
  }
}

@available(iOS 13.0, *)
extension ScopedFileAccessPlugin: FlutterSceneLifeCycleDelegate {
  public func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions?
  ) -> Bool {
    guard let urlContexts = connectionOptions?.urlContexts, !urlContexts.isEmpty else {
      return false
    }
    return !handleOpenedFileURLs(urlContexts.map { $0.url }).isEmpty
  }

  public func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
    return !handleOpenedFileURLs(URLContexts.map { $0.url }).isEmpty
  }
}

extension ScopedFileAccessPlugin: UIDocumentPickerDelegate {
  public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let mode = activePickerMode else { return }
    activePickerMode = nil

    switch mode {
    case .directory(let continuation):
      guard let url = urls.first else {
        continuation.resume(returning: AppleDirectoryPickResult(path: nil, denied: false))
        return
      }

      let started = url.startAccessingSecurityScopedResource()
      defer {
        if started {
          url.stopAccessingSecurityScopedResource()
        }
      }

      let path = url.standardizedFileURL.resolvingSymlinksInPath().path
      guard Self.isDirectoryReadable(path: path) else {
        continuation.resume(returning: AppleDirectoryPickResult(path: nil, denied: true))
        return
      }

      _ = fileAccess.registerPersistentAccess(for: url)
      continuation.resume(returning: AppleDirectoryPickResult(path: path, denied: false))

    case .files(let continuation):
      var pickedPaths: [String] = []
      for url in urls {
        guard url.isFileURL else { continue }
        let started = url.startAccessingSecurityScopedResource()
        defer {
          if started {
            url.stopAccessingSecurityScopedResource()
          }
        }
        _ = fileAccess.registerPersistentAccess(for: url)
        pickedPaths.append(url.standardizedFileURL.resolvingSymlinksInPath().path)
      }
      continuation.resume(returning: pickedPaths.isEmpty ? nil : pickedPaths)
    }
  }

  public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard let mode = activePickerMode else { return }
    activePickerMode = nil

    switch mode {
    case .directory(let continuation):
      continuation.resume(returning: AppleDirectoryPickResult(path: nil, denied: false))
    case .files(let continuation):
      continuation.resume(returning: nil)
    }
  }
}
