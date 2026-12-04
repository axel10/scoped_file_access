#if os(iOS)
import Flutter
import UIKit
#elseif os(macOS)
import Cocoa
import FlutterMacOS
#endif
import UniformTypeIdentifiers

public class ScopedFileAccessPlugin: NSObject, FlutterPlugin, AppleFileAccessHostApi {
  /// 进程级共享协调器：iOS/macOS 多场景/多窗口共用同一份持久化书签与作用域引用计数。
  static let sharedFileAccess = SecurityScopedFileAccessCoordinator()

  /// 「用 Vynody 打开文件」的待投递队列。
  ///
  /// 系统的外部文件打开回调可能在 Dart 侧挂上回调之前到达（冷启动），
  /// 也可能在之后到达（应用已运行、用户双击/分享文件）。前者需要排队等 drain，后者
  /// 直接推送，所以两件事都要在插件里，业务层只消费路径。
  private static let pendingOpenedPathsLock = NSLock()
  private static var pendingOpenedPaths: [String] = []
  private static var isOpenedFilesReady = false
  private static var openedFilesFlutterApi: AppleOpenedFilesFlutterApi?

  let fileAccess: SecurityScopedFileAccessCoordinator

  public override convenience init() {
    self.init(fileAccess: Self.sharedFileAccess)
  }

  init(fileAccess: SecurityScopedFileAccessCoordinator) {
    self.fileAccess = fileAccess
    super.init()
  }

  #if os(iOS)
  private enum ActivePickerMode {
    case directory(CheckedContinuation<AppleDirectoryPickResult, Never>)
    case files(CheckedContinuation<[String]?, Never>)
  }

  private var activePickerMode: ActivePickerMode?
  #endif

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = ScopedFileAccessPlugin()
    #if os(iOS)
    let messenger = registrar.messenger()
    openedFilesFlutterApi = AppleOpenedFilesFlutterApi(binaryMessenger: messenger)
    AppleFileAccessHostApiSetup.setUp(binaryMessenger: messenger, api: instance)
    registrar.addSceneDelegate(instance)
    #elseif os(macOS)
    let messenger = registrar.messenger
    AppleFileAccessHostApiSetup.setUp(binaryMessenger: messenger, api: instance)
    openedFilesFlutterApi = AppleOpenedFilesFlutterApi(binaryMessenger: messenger)
    #endif
  }

  // MARK: - AppleFileAccessHostApi

  @MainActor
  func pickAndAuthorizeDirectory() async -> AppleDirectoryPickResult {
    #if os(iOS)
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
    #elseif os(macOS)
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true

    let response = panel.runModal()
    guard response == .OK, let url = panel.url else {
      return AppleDirectoryPickResult(path: nil, denied: false)
    }

    let path = url.standardizedFileURL.resolvingSymlinksInPath().path
    guard Self.isDirectoryReadable(path: path) else {
      return AppleDirectoryPickResult(path: nil, denied: true)
    }

    _ = fileAccess.registerPersistentAccess(for: url)
    return AppleDirectoryPickResult(path: path, denied: false)
    #endif
  }

  @MainActor
  func pickAndAuthorizeFiles(extensions: [String]?, allowMultiple: Bool) async -> [String]? {
    let mappedTypes = (extensions ?? [])
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }
      .filter { !$0.isEmpty }
      .compactMap { UTType(filenameExtension: $0) }

    #if os(iOS)
    guard activePickerMode == nil else {
      return nil
    }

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
    #elseif os(macOS)
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = allowMultiple
    if !mappedTypes.isEmpty {
      panel.allowedContentTypes = mappedTypes
    }

    let response = panel.runModal()
    guard response == .OK else {
      return nil
    }

    var pickedPaths: [String] = []
    for url in panel.urls {
      guard url.isFileURL else { continue }
      _ = fileAccess.registerPersistentAccess(for: url)
      pickedPaths.append(url.standardizedFileURL.resolvingSymlinksInPath().path)
    }
    return pickedPaths.isEmpty ? nil : pickedPaths
    #endif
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

  func beginScopedAccess(path: String, holder: AppleAccessHolder) throws -> Bool {
    fileAccess.beginScopedAccess(for: path, holder: holder.scopeHolderId)
  }

  func endScopedAccess(path: String, holder: AppleAccessHolder) throws {
    fileAccess.releaseAccess(for: path, holder: holder.scopeHolderId)
  }

  func syncHolderPaths(holder: AppleAccessHolder, paths: [String], generation: Int64) throws -> [String] {
    fileAccess.syncHolderPaths(holder: holder.scopeHolderId, paths: paths, generation: generation)
  }

  func refreshActiveScopes() throws -> [String] {
    fileAccess.refreshActiveScopes()
  }

  func forceRefreshScope(path: String) throws -> Bool {
    fileAccess.forceRefreshScope(for: path)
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

  // MARK: - Opened Files

  /// 由 AppDelegate 在 `application(_:openFiles:)` / `open urls` 里调用。
  ///
  /// security scope 与 bookmark 登记都在这里完成，业务层只会拿到普通路径，
  /// 不需要再事后补 `registerPersistentGrant`。
  @discardableResult
  public static func handleOpenedFileURLs(_ urls: [URL]) -> [String] {
    handleOpenedFileURLs(urls, using: sharedFileAccess)
  }

  @discardableResult
  func handleOpenedFileURLs(_ urls: [URL]) -> [String] {
    Self.handleOpenedFileURLs(urls, using: fileAccess)
  }

  private static func handleOpenedFileURLs(
    _ urls: [URL],
    using coordinator: SecurityScopedFileAccessCoordinator
  ) -> [String] {
    var paths: [String] = []
    for url in urls {
      guard url.isFileURL else { continue }
      let started = url.startAccessingSecurityScopedResource()
      defer {
        if started {
          url.stopAccessingSecurityScopedResource()
        }
      }
      _ = coordinator.registerPersistentAccess(for: url)
      paths.append(url.standardizedFileURL.resolvingSymlinksInPath().path)
    }
    notifyOpenedPaths(paths)
    return paths
  }

  private static func notifyOpenedPaths(_ paths: [String]) {
    guard !paths.isEmpty else { return }
    var targetApi: AppleOpenedFilesFlutterApi?
    pendingOpenedPathsLock.lock()
    if isOpenedFilesReady, let api = openedFilesFlutterApi {
      targetApi = api
    } else {
      pendingOpenedPaths.append(contentsOf: paths)
    }
    pendingOpenedPathsLock.unlock()

    if let targetApi {
      Task { @MainActor in
        try? await targetApi.onOpenedFiles(paths: paths)
      }
    }
  }

  #if DEBUG
  static func debugResetPendingOpenedPathsForTest() {
    pendingOpenedPathsLock.lock()
    pendingOpenedPaths.removeAll()
    isOpenedFilesReady = false
    pendingOpenedPathsLock.unlock()
  }
  #endif

  // MARK: - Helpers

  #if os(iOS)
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
  #endif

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

    #if os(iOS)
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
    #else
    if let values = try? standardized.resourceValues(forKeys: [.localizedNameKey]),
       let localizedName = values.localizedName,
       !localizedName.isEmpty,
       localizedName != standardized.lastPathComponent {
      return localizedName
    }

    let fmDisplayName = FileManager.default.displayName(atPath: standardized.path)
    if !fmDisplayName.isEmpty, fmDisplayName != standardized.lastPathComponent {
      return fmDisplayName
    }

    return nil
    #endif
  }
}

#if os(iOS)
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
      guard Self.isDirectoryReadable(path: path),
            fileAccess.registerPersistentAccess(for: url) else {
        continuation.resume(returning: AppleDirectoryPickResult(path: nil, denied: true))
        return
      }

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
#endif
