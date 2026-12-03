import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;

import '../android_api.g.dart';
import '../models/access_types.dart';
import '../store/android_saf_grant_store.dart';
import 'posix_io_mixin.dart';
import 'scoped_file_access_backend.dart';

/// Android backend routing seamlessly between direct POSIX `dart:io` and
/// SAF (`AndroidSafHostApi`) based on persisted `treeUri` mappings.
class AndroidScopedFileAccessBackend extends ScopedFileAccessBackend
    with PosixIoMixin {
  AndroidScopedFileAccessBackend({
    AndroidSafHostApi? safApi,
    AndroidSafGrantStore? grantStore,
  }) : _safApi = safApi ?? AndroidSafHostApi(),
       _grantStore = grantStore ?? AndroidSafGrantStore();

  final AndroidSafHostApi _safApi;
  final AndroidSafGrantStore _grantStore;
  void Function(List<String> paths)? _openedFilesHandler;
  bool? _cachedMediaReadPermission;
  DateTime? _mediaPermissionCachedAt;
  static const Duration _mediaPermissionCacheTtl = Duration(seconds: 10);

  @override
  Future<List<String>> drainPendingOpenedFiles() async {
    try {
      return await _safApi.drainPendingOpenedFiles();
    } catch (_) {
      return const <String>[];
    }
  }

  @override
  void attachOpenedFilesHandler(void Function(List<String> paths) handler) {
    _openedFilesHandler = handler;
    AndroidOpenedFilesFlutterApi.setUp(_AndroidOpenedFilesHandler(this));
  }

  /// 原生把新到达的外部文件推过来时调用（intent 由插件自己接）。
  void handleOpenedFilesFromNative(List<String> paths) {
    if (paths.isEmpty) return;
    _openedFilesHandler?.call(paths);
  }

  @override
  Future<bool> requestMediaReadPermission() async {
    // 已授权时直接返回，不弹窗；MANAGE_EXTERNAL_STORAGE 已授予的情况也算已授权。
    if (await hasMediaReadPermission(forceRefresh: true)) return true;
    bool granted;
    try {
      granted = await _safApi.requestMediaReadPermission();
    } catch (_) {
      granted = false;
    }
    _cachedMediaReadPermission = granted;
    _mediaPermissionCachedAt = DateTime.now();
    return granted;
  }

  @override
  Future<bool> hasMediaReadPermission({bool forceRefresh = false}) async {
    final now = DateTime.now();
    if (!forceRefresh &&
        _cachedMediaReadPermission != null &&
        _mediaPermissionCachedAt != null &&
        now.difference(_mediaPermissionCachedAt!) < _mediaPermissionCacheTtl) {
      return _cachedMediaReadPermission!;
    }
    try {
      final granted = await _safApi.hasMediaReadPermission();
      _cachedMediaReadPermission = granted;
      _mediaPermissionCachedAt = now;
      return granted;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<Map<String, String?>> prepareWriteAccess(List<String> paths) async {
    if (paths.isEmpty) return const <String, String?>{};
    final mappings = await _grantStore.getMappings();
    final results = <String, String?>{};
    final pendingSystemRequest = <String>[];

    for (final raw in paths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) {
        results[raw] = null;
        continue;
      }
      if (_isContentUri(trimmed)) {
        pendingSystemRequest.add(trimmed);
        continue;
      }
      if (await posixCanWrite(trimmed)) {
        results[raw] = trimmed;
        continue;
      }
      final safUri = AndroidSafGrantStore.resolvePhysicalPathToSafUri(
        trimmed,
        mappings,
      );
      if (safUri != null) {
        results[raw] = safUri;
        continue;
      }
      pendingSystemRequest.add(trimmed);
    }

    if (pendingSystemRequest.isNotEmpty) {
      try {
        final requested = await _safApi.requestWritePermissions(
          pendingSystemRequest,
        );
        for (final path in pendingSystemRequest) {
          results[path] = requested[path];
        }
      } catch (_) {
        for (final path in pendingSystemRequest) {
          results[path] = null;
        }
      }
    }

    return results;
  }

  static bool _isContentUri(String path) => path.startsWith('content://');

  static bool _isVirtualUri(String path) {
    if (_isContentUri(path)) return true;
    final idx = path.indexOf('://');
    return idx > 0;
  }

  @override
  bool isAppPrivatePath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty || _isVirtualUri(trimmed)) return false;
    if (trimmed.contains('/data/data/') ||
        trimmed.contains('/data/user/') ||
        trimmed.contains('/Android/data/')) {
      return true;
    }
    return super.isAppPrivatePath(trimmed);
  }

  @override
  Future<DirectoryPickResult> pickDirectory({String? initialDir}) async {
    try {
      final result = await _safApi.pickDirectory(initialPath: initialDir);
      if (result == null ||
          result.treeUri.isEmpty ||
          result.displayPath.isEmpty) {
        return const DirectoryPickResult.cancelled();
      }
      await _grantStore.saveMapping(result.displayPath, result.treeUri);
      return DirectoryPickResult.picked(result.displayPath);
    } catch (_) {
      return const DirectoryPickResult.cancelled();
    }
  }

  @override
  Future<List<String>?> pickFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  }) async {
    final effectiveType = (extensions != null && extensions.isNotEmpty)
        ? FileType.custom
        : FileType.any;
    final result = await FilePicker.pickFiles(
      type: effectiveType,
      allowedExtensions: effectiveType == FileType.custom ? extensions : null,
      allowMultiple: allowMultiple,
    );
    if (result == null || result.files.isEmpty) return null;
    final paths = result.files
        .map((f) => f.path)
        .whereType<String>()
        .toList(growable: false);
    return paths.isEmpty ? null : paths;
  }

  @override
  Future<String?> saveFile({
    required String suggestedName,
    String? label,
    List<String>? extensions,
    String? dialogTitle,
    Uint8List? bytes,
  }) {
    return FilePicker.saveFile(
      dialogTitle: dialogTitle,
      fileName: suggestedName,
      type: extensions != null ? FileType.custom : FileType.any,
      allowedExtensions: extensions,
      bytes: bytes,
    );
  }

  @override
  Future<Map<String, String>> syncGrants() async {
    // Android 没有需要迁移的授权：SAF 的 treeUri 与路径的映射存在本地
    // grant store 里，重启或换挂载点都不会让映射失效，访问时按需解析即可。
    //
    // 曾经这里对每条映射调一次 directoryExists 然后什么也不做（注释说
    // 「prune 掉失效的」，但空 if 体等于没有 prune），是启动期的纯浪费。
    return const <String, String>{};
  }

  @override
  Future<bool> hasPersistentGrant(String path) async {
    if (_isContentUri(path)) return true;
    final mapping = await _grantStore.findBestMapping(path);
    return mapping != null;
  }

  @override
  Future<bool> canAccess(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return false;
    if (_isContentUri(trimmed)) {
      final info = await _safApi.statUri(trimmed);
      return info?.exists ?? false;
    }
    if (_isVirtualUri(trimmed)) return true;

    final mapping = await _grantStore.findBestMapping(trimmed);
    if (mapping != null) {
      final rel = AndroidSafGrantStore.relativePath(mapping.key, trimmed);
      if (rel.isEmpty) {
        return _safApi.directoryExists(treeUri: mapping.value);
      }
      final info = await _safApi.stat(treeUri: mapping.value, relativePath: rel);
      return info?.exists ?? false;
    }

    try {
      final type = await FileSystemEntity.type(trimmed);
      if (type == FileSystemEntityType.notFound) return false;
      if (type == FileSystemEntityType.directory) {
        await Directory(trimmed).list(followLinks: false).take(1).toList();
        return true;
      }
      final raf = await File(trimmed).open(mode: FileMode.read);
      await raf.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> canWrite(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return false;
    if (_isContentUri(trimmed)) {
      final info = await _safApi.statUri(trimmed);
      return info?.exists ?? false;
    }
    if (await posixCanWrite(trimmed)) {
      return true;
    }
    final mapping = await _grantStore.findBestMapping(trimmed);
    if (mapping != null) {
      final rel = AndroidSafGrantStore.relativePath(mapping.key, trimmed);
      return _safApi.directoryExists(
        treeUri: mapping.value,
        relativePath: rel.isEmpty ? null : rel,
      );
    }
    return false;
  }

  @override
  Future<void> revokeGrant(String path) => _grantStore.removeMapping(path);

  @override
  Future<List<String>> listGrantedRoots() async {
    final mappings = await _grantStore.getMappings();
    return mappings.keys.toList(growable: false);
  }

  @override
  Future<bool> fileExists(String path, {bool refreshOnMiss = false}) async {
    if (_isContentUri(path)) {
      final info = await _safApi.statUri(path);
      return info != null && info.exists && !info.isDirectory;
    }
    final mapping = await _grantStore.findBestMapping(path);
    if (mapping != null) {
      final rel = AndroidSafGrantStore.relativePath(mapping.key, path);
      if (rel.isEmpty) return false;
      return _safApi.fileExists(treeUri: mapping.value, relativePath: rel);
    }
    return posixExists(path);
  }

  @override
  Future<bool> directoryExists(String path) async {
    if (_isContentUri(path)) {
      final info = await _safApi.statUri(path);
      return info != null && info.exists && info.isDirectory;
    }
    final mapping = await _grantStore.findBestMapping(path);
    if (mapping != null) {
      final rel = AndroidSafGrantStore.relativePath(mapping.key, path);
      return _safApi.directoryExists(
        treeUri: mapping.value,
        relativePath: rel.isEmpty ? null : rel,
      );
    }
    return posixDirectoryExists(path);
  }

  @override
  Future<ScopedFileStat?> stat(String path) async {
    if (_isContentUri(path)) {
      final info = await _safApi.statUri(path);
      return _toStat(info);
    }
    final mapping = await _grantStore.findBestMapping(path);
    if (mapping != null) {
      final rel = AndroidSafGrantStore.relativePath(mapping.key, path);
      final info = await _safApi.stat(treeUri: mapping.value, relativePath: rel);
      return _toStat(info);
    }
    return posixStat(path);
  }

  @override
  Future<List<ScopedFileEntry>> listEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) async {
    final mapping = await _grantStore.findBestMapping(dirPath);
    if (mapping != null) {
      final relSub = AndroidSafGrantStore.relativePath(mapping.key, dirPath);
      final rawEntries = await _safApi.listFileEntries(
        treeUri: mapping.value,
        relativeSubPath: relSub,
        recursive: recursive,
        extensions: extensions,
      );
      final base = relSub.isEmpty ? mapping.key : p.join(mapping.key, relSub);
      return rawEntries
          .map(
            (entry) => ScopedFileEntry(
              path: p.join(base, entry.relativePath),
              size: entry.size,
              lastModified: entry.lastModifiedMs > 0
                  ? DateTime.fromMillisecondsSinceEpoch(entry.lastModifiedMs)
                  : null,
            ),
          )
          .toList(growable: false);
    }
    return posixListEntries(
      dirPath,
      recursive: recursive,
      extensions: extensions,
    );
  }

  @override
  Stream<ScopedFileEntry> streamEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) async* {
    final mapping = await _grantStore.findBestMapping(dirPath);
    if (mapping != null) {
      final entries = await listEntries(
        dirPath,
        recursive: recursive,
        extensions: extensions,
      );
      for (final entry in entries) {
        yield entry;
      }
      return;
    }

    if (!isAppPrivatePath(dirPath) && !await hasMediaReadPermission()) {
      return;
    }

    yield* posixStreamEntries(
      dirPath,
      recursive: recursive,
      extensions: extensions,
    );
  }

  static const int _safStreamChunkBytes = 256 * 1024;

  @override
  Stream<Uint8List> openRead(String path) async* {
    if (_isContentUri(path)) {
      yield* _openSafReadStream(path);
      return;
    }

    if (_isPosixFileReadable(path)) {
      yield* posixOpenRead(path);
      return;
    }

    final resolvedUri = await resolveReadableUri(path);
    if (_isContentUri(resolvedUri)) {
      yield* _openSafReadStream(resolvedUri);
      return;
    }
    yield* posixOpenRead(path);
  }

  Stream<Uint8List> _openSafReadStream(String uri) async* {
    final streamId = await _safApi.openReadStream(uri);
    if (streamId == null || streamId.isEmpty) {
      throw ScopedFileAccessException('Unable to open SAF read stream.', path: uri);
    }
    try {
      while (true) {
        final chunk = await _safApi.readStreamChunk(
          streamId: streamId,
          maxBytes: _safStreamChunkBytes,
        );
        if (chunk == null || chunk.isEmpty) {
          break;
        }
        yield chunk;
      }
    } finally {
      try {
        await _safApi.closeReadStream(streamId);
      } catch (_) {}
    }
  }

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> stream, {
    bool overwrite = true,
  }) async {
    final mapping = _isContentUri(path) ? null : await _grantStore.findBestMapping(path);
    if (_isContentUri(path) || mapping != null) {
      final tempPath = await createStagingTempFilePath(prefix: 'saf_stage');
      final tempFile = File(tempPath);
      final sink = tempFile.openWrite();
      try {
        await sink.addStream(stream);
        await sink.flush();
        await sink.close();
        await commitTempFile(tempPath, path, overwrite: overwrite);
      } catch (e) {
        try {
          await sink.close();
        } catch (_) {}
        try {
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
        } catch (_) {}
        rethrow;
      }
      return;
    }

    await posixWriteStream(path, stream, overwrite: overwrite);
  }

  @override
  Future<Uint8List> readBytes(String path) async {
    if (_isContentUri(path)) {
      final data = await _safApi.readBytesFromUri(path);
      if (data == null) {
        throw ScopedFileAccessException('Unable to read content URI.', path: path);
      }
      return data;
    }

    // Fast path if direct POSIX read succeeds (e.g. app-private or READ_MEDIA_AUDIO).
    try {
      return await posixReadBytes(path);
    } catch (_) {
      final mapping = await _grantStore.findBestMapping(path);
      if (mapping != null) {
        final rel = AndroidSafGrantStore.relativePath(mapping.key, path);
        if (rel.isNotEmpty) {
          final data = await _safApi.readBytes(
            treeUri: mapping.value,
            relativePath: rel,
          );
          if (data == null) {
            throw ScopedFileAccessException(
              'File does not exist in SAF directory.',
              path: path,
            );
          }
          return data;
        }
      }
      rethrow;
    }
  }

  @override
  Future<void> writeBytes(String path, Uint8List bytes) async {
    if (_isContentUri(path)) {
      final ok = await _safApi.writeBytesToUri(uri: path, bytes: bytes);
      if (!ok) {
        throw ScopedFileAccessException('Unable to write bytes to content URI.', path: path);
      }
      return;
    }
    final mapping = await _grantStore.findBestMapping(path);
    if (mapping != null) {
      final rel = AndroidSafGrantStore.relativePath(mapping.key, path);
      if (rel.isEmpty) {
        throw ScopedFileAccessException(
          'Cannot overwrite SAF root directory as a file.',
          path: path,
        );
      }
      await _safApi.saveBytes(
        treeUri: mapping.value,
        bytes: bytes,
        relativePath: rel,
        overwrite: true,
      );
      return;
    }
    await posixWriteBytes(path, bytes);
  }

  @override
  Future<void> commitTempFile(
    String tempFilePath,
    String targetPath, {
    bool overwrite = true,
  }) async {
    if (_isContentUri(targetPath)) {
      final ok = await _safApi.saveFileFromPathToUri(
        uri: targetPath,
        sourcePath: tempFilePath,
      );
      if (!ok) {
        throw ScopedFileAccessException('Unable to save temp file to content URI.', path: targetPath);
      }
      try {
        final temp = File(tempFilePath);
        if (await temp.exists()) {
          await temp.delete();
        }
      } catch (_) {}
      return;
    }
    final mapping = await _grantStore.findBestMapping(targetPath);
    if (mapping != null) {
      final rel = AndroidSafGrantStore.relativePath(mapping.key, targetPath);
      if (rel.isEmpty) {
        throw ScopedFileAccessException(
          'Cannot write temp file to SAF root directory.',
          path: targetPath,
        );
      }
      await _safApi.saveFileFromPath(
        treeUri: mapping.value,
        sourcePath: tempFilePath,
        relativePath: rel,
        overwrite: overwrite,
      );
      try {
        final temp = File(tempFilePath);
        if (await temp.exists()) {
          await temp.delete();
        }
      } catch (_) {}
      return;
    }

    await posixCommitTempFile(tempFilePath, targetPath, overwrite: overwrite);
  }

  @override
  Future<bool> delete(String path) async {
    if (_isContentUri(path)) {
      return _safApi.deleteUri(path);
    }
    final mapping = await _grantStore.findBestMapping(path);
    if (mapping != null) {
      final rel = AndroidSafGrantStore.relativePath(mapping.key, path);
      if (rel.isEmpty) return false;
      return _safApi.deleteFile(treeUri: mapping.value, relativePath: rel);
    }
    return posixDelete(path);
  }

  @override
  Future<String> resolveReadableUri(String path) async {
    final resolved = await resolveReadableUris(<String>[path]);
    return resolved[path] ?? path;
  }

  @override
  Future<Map<String, String>> resolveReadableUris(List<String> paths) async {
    if (paths.isEmpty) return const <String, String>{};
    final mappings = await _grantStore.getMappings();
    final result = <String, String>{};

    for (final path in paths) {
      if (_isVirtualUri(path) || _isPosixFileReadable(path)) {
        result[path] = path;
        continue;
      }
      final safUri = AndroidSafGrantStore.resolvePhysicalPathToSafUri(
        path,
        mappings,
      );
      result[path] = safUri ?? path;
    }
    return result;
  }

  @override
  Future<T> withReadAccess<T>(
    String path,
    Future<T> Function(String readableTarget) action,
  ) async {
    final target = await resolveReadableUri(path);
    return action(target);
  }

  @override
  Future<T> withWritableFile<T>(
    String targetPath,
    Future<T> Function(String writablePath) action, {
    bool overwrite = true,
    WriteMode mode = WriteMode.directOrStage,
  }) async {
    // WriteMode.atomic 时跳过「能直写就直写」的捷径：目标是 SAF `content://`
    // 或公有目录时直写成功不代表进程崩溃后文件完整，必须走 staging + commit
    // 才能保证不留半截。
    if (mode != WriteMode.atomic &&
        !_isVirtualUri(targetPath) &&
        (isAppPrivatePath(targetPath) || await posixCanWrite(targetPath))) {
      return action(targetPath);
    }
    return stagedWrite(targetPath, action, overwrite: overwrite);
  }

  @override
  Future<int?> openFileDescriptor(String pathOrUri, {String mode = 'r'}) async {
    final target = mode == 'r'
        ? await resolveReadableUri(pathOrUri)
        : (await _resolveUriForMode(pathOrUri));
    return _safApi.openFileDescriptor(uri: target, mode: mode);
  }

  Future<String> _resolveUriForMode(String pathOrUri) async {
    if (_isContentUri(pathOrUri)) return pathOrUri;
    final mappings = await _grantStore.getMappings();
    return AndroidSafGrantStore.resolvePhysicalPathToSafUri(
          pathOrUri,
          mappings,
        ) ??
        pathOrUri;
  }

  static bool _isPosixFileReadable(String path) {
    try {
      final raf = File(path).openSync(mode: FileMode.read);
      raf.closeSync();
      return true;
    } catch (_) {
      return false;
    }
  }

  static ScopedFileStat? _toStat(AndroidSafStatResult? raw) {
    if (raw == null || !raw.exists) return null;
    return ScopedFileStat(
      exists: raw.exists,
      isDirectory: raw.isDirectory,
      size: raw.size,
      lastModified: raw.lastModifiedMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(raw.lastModifiedMs)
          : null,
    );
  }
}

class _AndroidOpenedFilesHandler implements AndroidOpenedFilesFlutterApi {
  _AndroidOpenedFilesHandler(this._backend);

  final AndroidScopedFileAccessBackend _backend;

  @override
  void onOpenedFiles(List<String> paths) =>
      _backend.handleOpenedFilesFromNative(paths);
}
