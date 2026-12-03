import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'backends/android_backend.dart';
import 'backends/apple_backend.dart';
import 'backends/desktop_backend.dart';
import 'backends/linux_backend.dart';
import 'backends/scoped_file_access_backend.dart';
import 'models/access_types.dart';

/// Unified cross-platform entry point for authorized file & directory access.
///
/// Callers operate on plain logical paths while platform specifics (Apple
/// security-scoped bookmarks/leases, Android SAF `treeUri` mapping and
/// `DocumentFile` streaming, Linux Flatpak Portal grants, or direct `dart:io`
/// on desktop) are handled internally.
abstract final class ScopedFileAccess {
  static ScopedFileAccessBackend? _backendOverride;
  static ScopedFileAccessBackend? _defaultBackend;

  static ScopedFileAccessBackend get backend {
    return _backendOverride ?? (_defaultBackend ??= _createDefaultBackend());
  }

  static ScopedFileAccessBackend _createDefaultBackend() {
    if (Platform.isIOS || Platform.isMacOS) {
      return AppleScopedFileAccessBackend();
    }
    if (Platform.isAndroid) {
      return AndroidScopedFileAccessBackend();
    }
    if (Platform.isLinux) {
      return LinuxScopedFileAccessBackend();
    }
    return DesktopScopedFileAccessBackend();
  }

  /// Replaces the active backend in tests; pass `null` to restore defaults.
  @visibleForTesting
  static void setBackendForTest(ScopedFileAccessBackend? backend) {
    _backendOverride = backend;
    if (backend == null) {
      _defaultBackend = null;
    }
  }

  /// 该平台是否需要「会话级持久访问」才能读取已配置的根。
  ///
  /// Apple（bookmark）与 Linux（portal documentId）为 true，Android 与桌面为
  /// false。用它决定要不要做「启动时恢复书签 / 同步租约」这类平台专属动作。
  ///
  /// **不要**用它决定要不要调 [hold] / [release]：那些原语在非 Apple 平台
  /// 内部就是 no-op，判了只会让每条调用路径都要理解 Apple 的租约模型。
  static bool get supportsPersistentGrants =>
      backend.supportsPersistentGrants;

  // ---------------------------------------------------------------------------
  // Path Normalization, Sandbox Resolution & Private Path Detection
  // ---------------------------------------------------------------------------

  static void configureSandbox({
    String? docDir,
    String? libDir,
    Iterable<String>? externalRoots,
    Iterable<String>? historicalSandboxUuids,
  }) => backend.configureSandbox(
    docDir: docDir,
    libDir: libDir,
    externalRoots: externalRoots,
    historicalSandboxUuids: historicalSandboxUuids,
  );

  static void addHistoricalSandboxUuids(Iterable<String> uuids) =>
      backend.addHistoricalSandboxUuids(uuids);

  static String resolvePathSync(String path) => backend.resolvePathSync(path);

  static Future<String> resolvePath(String path) => backend.resolvePath(path);

  static bool isAppPrivatePath(String path) => backend.isAppPrivatePath(path);

  // ---------------------------------------------------------------------------
  // Pickers & Persistent Grants
  // ---------------------------------------------------------------------------

  static Future<DirectoryPickResult> pickDirectory({String? initialDir}) =>
      backend.pickDirectory(initialDir: initialDir);

  static Future<List<String>?> pickFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  }) => backend.pickFiles(
    extensions: extensions,
    allowMultiple: allowMultiple,
  );

  static Future<List<String>?> pickMedia({
    bool allowMultiple = false,
    bool includeImages = true,
    bool includeVideos = true,
  }) => backend.pickMedia(
    allowMultiple: allowMultiple,
    includeImages: includeImages,
    includeVideos: includeVideos,
  );

  static Future<String?> saveFile({
    required String suggestedName,
    String? label,
    List<String>? extensions,
    String? dialogTitle,
    Uint8List? bytes,
  }) => backend.saveFile(
    suggestedName: suggestedName,
    label: label,
    extensions: extensions,
    dialogTitle: dialogTitle,
    bytes: bytes,
  );

  /// 恢复所有持久化授权（Apple 的 security-scoped bookmark、Linux Flatpak 的
  /// portal documentId），返回「旧路径 → 新路径」的迁移映射。
  ///
  /// 只返回真的变了的路径；没有持久化授权概念的平台返回空映射。
  /// 调用方**不需要判平台**：没有可恢复内容时它就是一次空操作。
  ///
  /// 典型用法是在启动、加载根目录之前调用一次，拿到映射后迁移数据库与配置。
  static Future<Map<String, String>> syncGrants() => backend.syncGrants();

  static Future<bool> registerPersistentGrant(String path) =>
      backend.registerPersistentGrant(path);

  static Future<bool> hasPersistentGrant(String path) =>
      backend.hasPersistentGrant(path);

  static Future<bool> canAccess(String path) => backend.canAccess(path);

  static Future<bool> canWrite(String path) => backend.canWrite(path);

  static Future<bool> hasMediaReadPermission({bool forceRefresh = false}) =>
      backend.hasMediaReadPermission(forceRefresh: forceRefresh);

  /// 申请媒体库读权限，返回最终是否已授权（用户拒绝时返回 false，不抛异常）。
  ///
  /// 平台差异全部在插件内：Android 按 SDK 版本选择 READ_MEDIA_AUDIO /
  /// READ_EXTERNAL_STORAGE 并发起系统弹窗；桌面与 Apple 没有这个概念，
  /// 直接返回当前状态。调用方可以**无条件调用**，不需要判平台。
  ///
  /// 注意：Android 13+ 授予的是「媒体库可见性」，拿到 true 不代表外部存储
  /// 目录可以绕开 SAF 直接读——目录内文件仍应走 [streamEntries] / [readBytes]
  /// 等插件方法。
  static Future<bool> requestMediaReadPermission() =>
      backend.requestMediaReadPermission();

  static Future<Map<String, String?>> prepareWriteAccess(List<String> paths) =>
      backend.prepareWriteAccess(paths);

  static Future<void> revokeGrant(String path) => backend.revokeGrant(path);

  static Future<List<String>> listGrantedRoots() => backend.listGrantedRoots();

  // ---------------------------------------------------------------------------
  // Transparent File & Directory I/O
  // ---------------------------------------------------------------------------

  /// 路径是否存在**且是文件**。
  ///
  /// 不是「路径存在」：目录会返回 false（Android SAF 侧显式按
  /// `!isDirectory` 过滤，POSIX 侧等价于 `File(path).exists()`）。
  /// 用途是「这个位置有没有这个文件」——重名探测、找 `cover.jpg`、
  /// 判断用户选中的是不是单曲而非文件夹。
  ///
  /// **判断目录请用 [directoryExists]**，拿它测目录会一律假阴性。
  /// 当 [refreshOnMiss] 为 true 且首次探测为 false 时，会在需要持久化授权的
  /// 平台（如 Apple）先刷新一次作用域再重试探测，避免后台回收导致假阴性。
  static Future<bool> fileExists(String path, {bool refreshOnMiss = false}) =>
      backend.fileExists(path, refreshOnMiss: refreshOnMiss);

  /// 路径是否存在**且是目录**。扫描根可用性、目录迁移等场景用这个。
  static Future<bool> directoryExists(String path) =>
      backend.directoryExists(path);

  static Future<ScopedFileStat?> stat(String path) => backend.stat(path);

  static Future<List<String>> listFiles(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) => backend.listFiles(
    dirPath,
    recursive: recursive,
    extensions: extensions,
  );

  static Future<List<ScopedFileEntry>> listEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) => backend.listEntries(
    dirPath,
    recursive: recursive,
    extensions: extensions,
  );

  static Stream<ScopedFileEntry> streamEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) => backend.streamEntries(
    dirPath,
    recursive: recursive,
    extensions: extensions,
  );

  static Stream<Uint8List> openRead(String path) => backend.openRead(path);

  static Future<void> writeStream(
    String path,
    Stream<List<int>> stream, {
    bool overwrite = true,
  }) => backend.writeStream(path, stream, overwrite: overwrite);

  static Future<Uint8List> readBytes(String path) => backend.readBytes(path);

  static Future<String> readString(String path, {Encoding encoding = utf8}) =>
      backend.readString(path, encoding: encoding);

  static Future<void> writeBytes(String path, Uint8List bytes) =>
      backend.writeBytes(path, bytes);

  static Future<void> writeString(
    String path,
    String content, {
    Encoding encoding = utf8,
  }) => backend.writeString(path, content, encoding: encoding);

  static Future<bool> delete(String path) => backend.delete(path);

  // ---------------------------------------------------------------------------
  // Scoped Leases & Native Interop Bridge
  // ---------------------------------------------------------------------------

  static Future<ScopedAccessLease> hold(
    String path, {
    required ScopedAccessHolder holder,
  }) => backend.hold(path, holder: holder);

  static Future<ScopedAccessLease> holdExclusive(
    String path, {
    required ScopedAccessHolder holder,
    int? generation,
  }) => backend.holdExclusive(path, holder: holder, generation: generation);

  static Future<void> release(
    String path, {
    required ScopedAccessHolder holder,
  }) => backend.release(path, holder: holder);

  static Future<void> releaseHolder(
    ScopedAccessHolder holder, {
    int? generation,
  }) => backend.releaseHolder(holder, generation: generation);

  static bool isHeld(String path, {required ScopedAccessHolder holder}) =>
      backend.isHeld(path, holder: holder);

  static Set<String> heldPaths({required ScopedAccessHolder holder}) =>
      backend.heldPaths(holder: holder);

  /// Synchronizes the active held paths for [holder] to match [desiredPaths],
  /// releasing stale holds and acquiring missing ones. Returns paths whose
  /// hold returned `granted == false`.
  static Future<Set<String>> syncHeldPaths(
    Iterable<String> desiredPaths, {
    required ScopedAccessHolder holder,
    int? generation,
  }) => backend.syncHeldPaths(
    desiredPaths,
    holder: holder,
    generation: generation,
  );

  static Future<List<String>> refreshActiveScopes() =>
      backend.refreshActiveScopes();

  static Future<bool> forceRefreshScope(String path) =>
      backend.forceRefreshScope(path);

  /// Provides an FFmpeg-compatible input string for [path]: local paths and
  /// remote URLs are passed directly (with a read lease when needed), while
  /// Android `content://` URIs are bridged through an auto-closed `pipe:<fd>`.
  static Future<T> withFfmpegInput<T>(
    String path,
    Future<T> Function(String input) action,
  ) => backend.withFfmpegInput(path, action);

  static Future<T> withReadAccess<T>(
    String path,
    Future<T> Function(String readableTarget) action,
  ) => backend.withReadAccess(path, action);

  static Future<T> withNativeTarget<T>(
    String path,
    Future<T> Function(ScopedNativeTarget target) action,
  ) => backend.withNativeTarget(path, action);

  static Future<T> withReadAccessMany<T>(
    List<String> paths,
    Future<T> Function(Map<String, String> readableTargets) action,
  ) => backend.withReadAccessMany(paths, action);

  static Future<T> withNativeTargets<T>(
    List<String> paths,
    Future<T> Function(Map<String, ScopedNativeTarget> targets) action,
  ) => backend.withNativeTargets(paths, action);

  static Future<T> withWriteAccess<T>(
    Iterable<String> paths,
    Future<T> Function() action,
  ) => backend.withWriteAccess(paths, action);

  static Future<String> resolveReadableUri(String path) =>
      backend.resolveReadableUri(path);

  static Future<Map<String, String>> resolveReadableUris(List<String> paths) =>
      backend.resolveReadableUris(paths);

  static Future<int?> openFileDescriptor(
    String pathOrUri, {
    String mode = 'r',
  }) => backend.openFileDescriptor(pathOrUri, mode: mode);

  static Future<T> withFileDescriptor<T>(
    String pathOrUri,
    Future<T> Function(int? fd) action, {
    String mode = 'r',
  }) => backend.withFileDescriptor(pathOrUri, action, mode: mode);

  /// 安全写入 [targetPath]。
  ///
  /// [mode] 为 [WriteMode.atomic] 时无条件走 staging + commit，保证目标路径
  /// 不会留下半截文件（下载、导出场景用）；默认 [WriteMode.directOrStage]
  /// 表示「能直写就直写」，仅在目标不可直接写时（如 Android SAF 目录）才中转
  /// （转码场景用）。
  static Future<T> withWritableFile<T>(
    String targetPath,
    Future<T> Function(String writablePath) action, {
    bool overwrite = true,
    WriteMode mode = WriteMode.directOrStage,
  }) => backend.withWritableFile(
    targetPath,
    action,
    overwrite: overwrite,
    mode: mode,
  );

  static Future<List<String>> drainPendingOpenedFiles() =>
      backend.drainPendingOpenedFiles();

  static void attachOpenedFilesHandler(
    void Function(List<String> paths) handler,
  ) => backend.attachOpenedFilesHandler(handler);
}

/// Dart-only plugin registrant for Linux (`dartPluginClass` in pubspec.yaml).
class ScopedFileAccessLinux {
  static void registerWith() {
    // Default backend resolution already picks LinuxScopedFileAccessBackend.
  }
}

/// Dart-only plugin registrant for Windows (`dartPluginClass` in pubspec.yaml).
class ScopedFileAccessWindows {
  static void registerWith() {
    // Default backend resolution already picks DesktopScopedFileAccessBackend.
  }
}
