import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/access_types.dart';

typedef _NativeCloseFn = int Function(int fd);

/// Platform backend contract implemented per OS (Apple, Android, Linux, Desktop)
/// or mocked with an in-memory implementation during unit tests.
abstract class ScopedFileAccessBackend {
  /// 该平台是否需要「会话级持久访问」才能读取已配置的根。
  ///
  /// - Apple：靠 security-scoped bookmark，begin/end 必须配对；
  /// - Linux：靠 documentId 恢复挂载点；
  /// - Android / 桌面：不需要。Android 的 SAF 授权由 grant store 维护，
  ///   属于另一套机制，不参与会话租约，所以这里是 false。
  ///
  /// 调用方用它决定「要不要做启动时的 bookmark 恢复 / 租约同步」这类平台专属
  /// 动作，**不要**用它决定「要不要调 hold/release」——那些原语在非 Apple
  /// 平台上本身就是 no-op，判了纯属多余。
  bool get supportsPersistentGrants => false;

  /// @Deprecated 调用方不应判断平台。租约原语在非 Apple 平台内部是 no-op，
  /// 直接调用即可；需要区分平台专属行为时用 [supportsPersistentGrants]。
  @Deprecated(
    '调用方不应判断平台。租约原语在非 Apple 平台是 no-op，直接调用即可；'
    '需要平台专属行为时用 supportsPersistentGrants。',
  )
  bool get usesScopedLeases => false;

  // ---------------------------------------------------------------------------
  // Path Normalization, Sandbox Resolution & Private Path Detection
  // ---------------------------------------------------------------------------

  String? _configuredDocDir;
  String? _configuredLibDir;

  void configureSandbox({
    String? docDir,
    String? libDir,
    Iterable<String>? externalRoots,
    Iterable<String>? historicalSandboxUuids,
  }) {
    if (docDir != null && docDir.isNotEmpty) {
      _configuredDocDir = normalizePath(docDir);
    }
    if (libDir != null && libDir.isNotEmpty) {
      _configuredLibDir = normalizePath(libDir);
    }
  }

  void addHistoricalSandboxUuids(Iterable<String> uuids) {}

  String normalizePath(String path) {
    var trimmed = path.trim();
    if (trimmed.isEmpty) return trimmed;
    if (trimmed.startsWith('file://')) {
      try {
        trimmed = Uri.parse(trimmed).toFilePath();
      } catch (_) {}
    }
    if (trimmed.contains('://')) return trimmed;
    var normalized = p.normalize(trimmed);
    if (normalized.length > 3 &&
        (normalized.endsWith('/') || normalized.endsWith(r'\'))) {
      normalized = normalized.substring(0, normalized.length - 1);
    } else if (normalized.length > 1 && normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  String resolvePathSync(String path) => normalizePath(path);

  Future<String> resolvePath(String path) async => resolvePathSync(path);

  bool isAppPrivatePath(String path) {
    final norm = normalizePath(path);
    if (norm.isEmpty || norm.contains('://')) return false;
    final doc = _configuredDocDir;
    if (doc != null && (norm == doc || p.isWithin(doc, norm))) {
      return true;
    }
    final lib = _configuredLibDir;
    if (lib != null && (norm == lib || p.isWithin(lib, norm))) {
      return true;
    }
    return false;
  }

  // ---------------------------------------------------------------------------
  // Pickers & Grants
  // ---------------------------------------------------------------------------

  Future<DirectoryPickResult> pickDirectory({String? initialDir});

  Future<List<String>?> pickFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  });

  Future<List<String>?> pickMedia({
    bool allowMultiple = false,
    bool includeImages = true,
    bool includeVideos = true,
  }) => pickFiles(allowMultiple: allowMultiple);

  Future<String?> saveFile({
    required String suggestedName,
    String? label,
    List<String>? extensions,
    String? dialogTitle,
    Uint8List? bytes,
  });

  /// 恢复所有持久化授权，返回「旧路径 → 新路径」的迁移映射。
  ///
  /// 只有路径真的变了才会出现在返回值里。没有持久化授权概念的平台
  /// （Android / 桌面）返回空映射，调用方可以**无条件调用**。
  Future<Map<String, String>> syncGrants() async => const <String, String>{};

  Future<bool> registerPersistentGrant(String path) async => true;

  Future<bool> hasPersistentGrant(String path) async => true;

  Future<bool> canAccess(String path);

  Future<bool> canWrite(String path) => canAccess(path);

  /// 申请媒体库读权限，返回最终是否已授权。
  ///
  /// 默认实现（桌面 / Apple）没有「媒体库读权限」这个概念，直接返回当前
  /// 查询结果，调用方可以无条件调用而不需要判平台。
  Future<bool> requestMediaReadPermission() => hasMediaReadPermission();

  Future<bool> hasMediaReadPermission({bool forceRefresh = false}) async =>
      true;

  Future<Map<String, String?>> prepareWriteAccess(List<String> paths) async =>
      <String, String?>{for (final path in paths) path: path};

  Future<void> revokeGrant(String path) async {}

  Future<List<String>> listGrantedRoots() async => const <String>[];

  Future<String?> resolveBookmarkPath(String path) async => null;

  Future<String?> getDirectoryDisplayName(String path) async => null;

  // ---------------------------------------------------------------------------
  // Transparent File & Directory I/O
  // ---------------------------------------------------------------------------

  /// 路径是否存在**且是文件**。
  ///
  /// 刻意不是「路径存在」——Android 的 SAF content:// 分支用
  /// `!info.isDirectory` 排除目录，SAF 映射分支用 fileExists，POSIX 分支等价于
  /// `File(path).exists()`。用途是「这个位置有没有这个文件」（重名探测、
  /// 找 cover.jpg、判断选中的是不是单曲）。**要判断目录用 [directoryExists]**，
  /// 拿它测目录会一律返回 false。
  Future<bool> fileExists(String path, {bool refreshOnMiss = false});

  /// 路径是否存在**且是目录**。扫描根可用性、目录迁移等场景必须用它。
  Future<bool> directoryExists(String path);

  Future<ScopedFileStat?> stat(String path);

  Future<List<String>> listFiles(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) async {
    final entries = await listEntries(
      dirPath,
      recursive: recursive,
      extensions: extensions,
    );
    return entries.map((e) => e.path).toList(growable: false);
  }

  Future<List<ScopedFileEntry>> listEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  });

  Stream<ScopedFileEntry> streamEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) async* {
    final entries = await listEntries(
      dirPath,
      recursive: recursive,
      extensions: extensions,
    );
    for (final entry in entries) {
      yield entry;
    }
  }

  Stream<Uint8List> openRead(String path) async* {
    yield await readBytes(path);
  }

  Future<void> writeStream(
    String path,
    Stream<List<int>> stream, {
    bool overwrite = true,
  }) async {
    final chunks = <int>[];
    await for (final chunk in stream) {
      chunks.addAll(chunk);
    }
    await writeBytes(path, Uint8List.fromList(chunks));
  }

  Future<Uint8List> readBytes(String path);

  Future<String> readString(String path, {Encoding encoding = utf8}) async {
    final bytes = await readBytes(path);
    return encoding.decode(bytes);
  }

  Future<void> writeBytes(String path, Uint8List bytes);

  Future<void> writeString(
    String path,
    String content, {
    Encoding encoding = utf8,
  }) async {
    await writeBytes(path, Uint8List.fromList(encoding.encode(content)));
  }

  Future<void> commitTempFile(
    String tempFilePath,
    String targetPath, {
    bool overwrite = true,
  });

  Future<bool> delete(String path);

  // ---------------------------------------------------------------------------
  // Scoped Leases & Native Interop Bridge
  // ---------------------------------------------------------------------------

  Future<ScopedAccessLease> hold(
    String path, {
    required ScopedAccessHolder holder,
  }) async {
    return ScopedAccessLease(path: path, holder: holder, granted: true);
  }

  Future<ScopedAccessLease> holdExclusive(
    String path, {
    required ScopedAccessHolder holder,
    int? generation,
  }) async {
    return hold(path, holder: holder);
  }

  Future<void> release(
    String path, {
    required ScopedAccessHolder holder,
  }) async {}

  Future<void> releaseHolder(
    ScopedAccessHolder holder, {
    int? generation,
  }) async {}

  bool isHeld(String path, {required ScopedAccessHolder holder}) => false;

  Set<String> heldPaths({required ScopedAccessHolder holder}) =>
      const <String>{};

  /// Synchronizes the active held paths for [holder] to match [desiredPaths]:
  /// releases any currently held paths not in [desiredPaths], and holds any
  /// missing paths. Returns paths for which [hold] reported `granted == false`.
  Future<Set<String>> syncHeldPaths(
    Iterable<String> desiredPaths, {
    required ScopedAccessHolder holder,
    int? generation,
  }) async {
    final desired = desiredPaths
        .map(normalizePath)
        .where((path) => path.isNotEmpty)
        .toSet();

    final active = heldPaths(holder: holder);
    for (final stale in active.where((path) => !desired.contains(path)).toList()) {
      await release(stale, holder: holder);
    }

    final failed = <String>{};
    for (final path in desired) {
      if (isHeld(path, holder: holder)) continue;
      final lease = await hold(path, holder: holder);
      if (!lease.granted) {
        failed.add(path);
      }
    }
    return failed;
  }

  /// Re-resolves stored bookmarks and re-acquires active security scopes on
  /// Apple platforms (e.g. after returning from background). Returns paths or
  /// scope keys that failed to refresh.
  Future<List<String>> refreshActiveScopes() async => const <String>[];

  /// Forces a fresh bookmark resolution and scope acquisition for [path].
  Future<bool> forceRefreshScope(String path) async => true;

  /// Provides an FFmpeg-compatible input string for [path]: local filesystem
  /// paths and non-content URIs (e.g. `http://`) are passed directly (holding
  /// a read lease when needed), while Android `content://` URIs are bridged
  /// through an auto-closed `pipe:<fd>` descriptor.
  Future<T> withFfmpegInput<T>(
    String path,
    Future<T> Function(String input) action,
  ) {
    return withNativeTarget(path, (target) async {
      if (!target.isContentUri) {
        return action(target.target);
      }
      return withFileDescriptor<T>(
        target.target,
        (fd) {
          if (fd != null && fd >= 0) {
            return action('pipe:$fd');
          }
          return action(target.target);
        },
        mode: 'r',
      );
    });
  }

  Future<T> withReadAccess<T>(
    String path,
    Future<T> Function(String readableTarget) action,
  ) => action(path);

  Future<T> withNativeTarget<T>(
    String path,
    Future<T> Function(ScopedNativeTarget target) action,
  ) => withReadAccess(
    path,
    (resolved) => action(ScopedNativeTarget(logicalPath: path, target: resolved)),
  );

  Future<T> withReadAccessMany<T>(
    List<String> paths,
    Future<T> Function(Map<String, String> readableTargets) action,
  ) async {
    final map = <String, String>{};
    for (final p in paths) {
      map[p] = await resolveReadableUri(p);
    }
    return action(map);
  }

  Future<T> withNativeTargets<T>(
    List<String> paths,
    Future<T> Function(Map<String, ScopedNativeTarget> targets) action,
  ) => withReadAccessMany(
    paths,
    (resolvedMap) => action({
      for (final entry in resolvedMap.entries)
        entry.key: ScopedNativeTarget(
          logicalPath: entry.key,
          target: entry.value,
        ),
    }),
  );

  Future<T> withWriteAccess<T>(
    Iterable<String> paths,
    Future<T> Function() action,
  ) => action();

  Future<String> resolveReadableUri(String path) async => path;

  Future<Map<String, String>> resolveReadableUris(List<String> paths) async {
    final result = <String, String>{};
    for (final path in paths) {
      result[path] = await resolveReadableUri(path);
    }
    return result;
  }

  Future<int?> openFileDescriptor(String pathOrUri, {String mode = 'r'}) async =>
      null;

  static final _NativeCloseFn? _nativeClose = Platform.isWindows
      ? null
      : ffi.DynamicLibrary.process()
            .lookupFunction<ffi.Int32 Function(ffi.Int32), _NativeCloseFn>(
              'close',
            );

  Future<T> withFileDescriptor<T>(
    String pathOrUri,
    Future<T> Function(int? fd) action, {
    String mode = 'r',
  }) async {
    final fd = await openFileDescriptor(pathOrUri, mode: mode);
    try {
      return await action(fd);
    } finally {
      if (fd != null && fd >= 0) {
        try {
          _nativeClose?.call(fd);
        } catch (_) {}
      }
    }
  }

  /// Writes [targetPath] through [action].
  ///
  /// [mode] 语义区分（调用方必须理解，别混用）：
  /// - [WriteMode.directOrStage]（默认）：解决「目标可能写不进去」。可直写就直写，
  ///   否则走 staging。适用于转码这类「失败就不产出」的场景。
  /// - [WriteMode.atomic]：解决「目标不能留半截」。无条件 staging + commit，
  ///   目标路径要么是旧内容、要么是完整新内容。适用于下载、导出这类「中途失败
  ///   会留下坏文件」的场景。
  Future<T> withWritableFile<T>(
    String targetPath,
    Future<T> Function(String writablePath) action, {
    bool overwrite = true,
    WriteMode mode = WriteMode.directOrStage,
  }) async {
    if (mode != WriteMode.atomic) return action(targetPath);
    return stagedWrite(targetPath, action, overwrite: overwrite);
  }

  /// 无条件 staging 写入：先写到临时路径，[action] 成功后 commit，失败或异常时清理。
  ///
  /// 保留目标文件的扩展名，因为下游（ffmpeg / TagLib）依赖扩展名推断容器格式。
  Future<T> stagedWrite<T>(
    String targetPath,
    Future<T> Function(String writablePath) action, {
    bool overwrite = true,
  }) async {
    final ext = p.extension(targetPath);
    final tempPath = '${await createStagingTempFilePath(prefix: 'write')}$ext';
    try {
      final result = await action(tempPath);
      if (await File(tempPath).exists()) {
        await commitTempFile(tempPath, targetPath, overwrite: overwrite);
      }
      return result;
    } finally {
      try {
        final temp = File(tempPath);
        if (await temp.exists()) {
          await temp.delete();
        }
      } catch (_) {}
    }
  }

  static int _stagingSeq = 0;

  /// 在应用临时目录中分配一个 staging 路径（不创建文件）。
  Future<String> createStagingTempFilePath({String prefix = 'scoped_tmp'}) async {
    final tempDir = await getTemporaryDirectory();
    final seq = _stagingSeq++;
    return p.join(
      tempDir.path,
      '${prefix}_${DateTime.now().microsecondsSinceEpoch}_$seq',
    );
  }

  // ---------------------------------------------------------------------------
  // External Open Events (primarily iOS scene openURLContexts)
  // ---------------------------------------------------------------------------

  Future<List<String>> drainPendingOpenedFiles() async => const <String>[];

  void attachOpenedFilesHandler(void Function(List<String> paths) handler) {}
}
