import Cocoa
import FlutterMacOS
import UniformTypeIdentifiers

public class ScopedFileAccessPlugin: NSObject, FlutterPlugin, AppleFileAccessHostApi {
  /// 进程级共享协调器：macOS 多窗口共用同一份持久化书签与作用域引用计数。
  static let sharedFileAccess = SecurityScopedFileAccessCoordinator()

  /// 「用 Vynody 打开文件」的待投递队列。
  ///
  /// Finder 的 `openFiles` / `open urls` 可能在 Dart 侧挂上回调之前到达（冷启动），
  /// 也可能在之后到达（应用已运行、用户双击文件）。前者需要排队等 drain，后者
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

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = ScopedFileAccessPlugin()
    AppleFileAccessHostApiSetup.setUp(binaryMessenger: registrar.messenger, api: instance)
    openedFilesFlutterApi = AppleOpenedFilesFlutterApi(binaryMessenger: registrar.messenger)
  }

  // MARK: - AppleFileAccessHostApi

  @MainActor
  func pickAndAuthorizeDirectory() async -> AppleDirectoryPickResult {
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
  }

  @MainActor
  func pickAndAuthorizeFiles(extensions: [String]?, allowMultiple: Bool) async -> [String]? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = allowMultiple

    let mappedTypes = (extensions ?? [])
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }
      .filter { !$0.isEmpty }
      .compactMap { UTType(filenameExtension: $0) }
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
    let url = URL(fileURLWithPath: path)
    let standardized = url.standardizedFileURL.resolvingSymlinksInPath()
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
  }

  func drainPendingOpenedFiles() throws -> [String] {
    Self.pendingOpenedPathsLock.lock()
    defer { Self.pendingOpenedPathsLock.unlock() }
    Self.isOpenedFilesReady = true
    let paths = Self.pendingOpenedPaths
    Self.pendingOpenedPaths.removeAll()
    return paths
  }

  /// 由 AppDelegate 在 `application(_:openFiles:)` / `open urls` 里调用。
  ///
  /// security scope 与 bookmark 登记都在这里完成，业务层只会拿到普通路径，
  /// 不需要再事后补 `registerPersistentGrant`。
  @discardableResult
  public static func handleOpenedFileURLs(_ urls: [URL]) -> [String] {
    var paths: [String] = []
    for url in urls {
      guard url.isFileURL else { continue }
      let started = url.startAccessingSecurityScopedResource()
      defer {
        if started {
          url.stopAccessingSecurityScopedResource()
        }
      }
      _ = sharedFileAccess.registerPersistentAccess(for: url)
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
}
