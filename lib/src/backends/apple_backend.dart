import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:file_selector/file_selector.dart' as file_selector;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../apple_api.g.dart';
import '../models/access_types.dart';
import '../store/apple_sandbox_path_resolver.dart';
import 'posix_io_mixin.dart';
import 'scoped_file_access_backend.dart';

class _AppleOpenedFilesHandler implements AppleOpenedFilesFlutterApi {
  _AppleOpenedFilesHandler(this._callback);

  final void Function(List<String> paths) _callback;

  @override
  void onOpenedFiles(List<String> paths) {
    _callback(paths);
  }
}

/// Apple (iOS & macOS) backend using Pigeon [AppleFileAccessHostApi] for
/// security-scoped bookmarks, pickers, and reference-counted leases while
/// performing actual I/O via `dart:io`.
class AppleScopedFileAccessBackend extends ScopedFileAccessBackend
    with PosixIoMixin {
  AppleScopedFileAccessBackend({
    AppleFileAccessHostApi? hostApi,
    bool? isIOSOverride,
  }) : _hostApi = hostApi ?? AppleFileAccessHostApi(),
       _isIOSOverride = isIOSOverride;

  final AppleFileAccessHostApi _hostApi;
  final bool? _isIOSOverride;

  bool get _isIOS => _isIOSOverride ?? Platform.isIOS;

  @override
  bool get supportsPersistentGrants => true;

  final Map<String, ScopedAccessLease> _held = <String, ScopedAccessLease>{};
  final Map<String, Future<ScopedAccessLease>> _pending =
      <String, Future<ScopedAccessLease>>{};
  final Map<ScopedAccessHolder, int> _holderGenerations =
      <ScopedAccessHolder, int>{};

  static String _key(ScopedAccessHolder holder, String path) =>
      '${holder.id}|$path';

  int _resolveGeneration(ScopedAccessHolder holder, int? requested) {
    final current = _holderGenerations[holder] ?? 0;
    if (requested != null) {
      if (requested > current) {
        _holderGenerations[holder] = requested;
      }
      return requested;
    }
    final next = current + 1;
    _holderGenerations[holder] = next;
    return next;
  }

  @override
  void configureSandbox({
    String? docDir,
    String? libDir,
    Iterable<String>? externalRoots,
    Iterable<String>? historicalSandboxUuids,
  }) {
    super.configureSandbox(
      docDir: docDir,
      libDir: libDir,
      externalRoots: externalRoots,
      historicalSandboxUuids: historicalSandboxUuids,
    );
    AppleSandboxPathResolver.configure(
      docDir: docDir,
      libDir: libDir,
      externalRoots: externalRoots,
      historicalSandboxUuids: historicalSandboxUuids,
    );
  }

  @override
  void addHistoricalSandboxUuids(Iterable<String> uuids) {
    AppleSandboxPathResolver.addHistoricalSandboxUuids(uuids);
  }

  @override
  String normalizePath(String path) =>
      AppleScopedFileAccessBackend.normalizeApplePath(path);

  @override
  String resolvePathSync(String path) {
    final resolved = AppleSandboxPathResolver.resolveSandboxPath(path);
    return normalizePath(resolved);
  }

  @override
  Future<String> resolvePath(String path) async {
    final resolved = resolvePathSync(path);
    if (resolved.isEmpty || !_isLocalFilePath(resolved)) {
      return resolved;
    }
    if (isAppPrivatePath(resolved)) {
      return resolved;
    }
    final bookmarkResolved = await resolveBookmarkPath(resolved);
    if (bookmarkResolved != null && bookmarkResolved.trim().isNotEmpty) {
      return normalizePath(bookmarkResolved);
    }
    return resolved;
  }

  @override
  bool isAppPrivatePath(String path) {
    if (AppleSandboxPathResolver.isSandboxInternalPath(path)) {
      return true;
    }
    return super.isAppPrivatePath(path);
  }

  static String normalizeApplePath(String path) {
    var trimmed = path.trim();
    if (trimmed.isEmpty) return trimmed;
    if (trimmed.startsWith('file://')) {
      try {
        trimmed = Uri.parse(trimmed).toFilePath();
      } catch (_) {}
    }
    if (trimmed.contains('://')) return trimmed;
    var normalized = p.normalize(trimmed);
    if (normalized.length > 1 && normalized.endsWith(p.separator)) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    if (normalized.startsWith('/private/var/')) {
      normalized = normalized.substring('/private'.length);
    }
    return normalized;
  }

  // Keep static helper for existing internal callers.
  static String normalizePathStatic(String path) => normalizeApplePath(path);

  static bool _isLocalFilePath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.startsWith('file://')) return true;
    return !trimmed.contains('://');
  }

  @override
  Future<DirectoryPickResult> pickDirectory({String? initialDir}) async {
    try {
      final result = await _hostApi.pickAndAuthorizeDirectory();
      if (result.denied) return const DirectoryPickResult.denied();
      final path = result.path;
      if (path == null || path.isEmpty) {
        return const DirectoryPickResult.cancelled();
      }
      return DirectoryPickResult.picked(normalizePath(path));
    } catch (e) {
      debugPrint('[ScopedFileAccess] Apple pickDirectory failed: $e');
      return const DirectoryPickResult.cancelled();
    }
  }

  @override
  Future<List<String>?> pickFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  }) async {
    try {
      final picked = await _hostApi.pickAndAuthorizeFiles(
        extensions: extensions,
        allowMultiple: allowMultiple,
      );
      return picked?.map(normalizePath).toList(growable: false);
    } catch (e) {
      debugPrint('[ScopedFileAccess] Apple pickFiles failed: $e');
      return null;
    }
  }

  @override
  Future<List<String>?> pickMedia({
    bool allowMultiple = false,
    bool includeImages = true,
    bool includeVideos = true,
  }) async {
    if (_isIOS) {
      final FileType type;
      if (includeImages && includeVideos) {
        type = FileType.media;
      } else if (includeImages) {
        type = FileType.image;
      } else if (includeVideos) {
        type = FileType.video;
      } else {
        type = FileType.any;
      }
      final result = await FilePicker.pickFiles(
        type: type,
        allowMultiple: allowMultiple,
      );
      if (result == null) return null;
      final paths = result.files
          .map((f) => f.path)
          .whereType<String>()
          .map(normalizePath)
          .toList(growable: false);
      return paths.isEmpty ? null : paths;
    }
    return pickFiles(allowMultiple: allowMultiple);
  }

  @override
  Future<String?> saveFile({
    required String suggestedName,
    String? label,
    List<String>? extensions,
    String? dialogTitle,
    Uint8List? bytes,
  }) async {
    if (_isIOS) {
      return FilePicker.saveFile(
        dialogTitle: dialogTitle,
        fileName: suggestedName,
        type: extensions != null ? FileType.custom : FileType.any,
        allowedExtensions: extensions,
        bytes: bytes,
      );
    }

    final groups = (extensions != null && extensions.isNotEmpty)
        ? <file_selector.XTypeGroup>[
            file_selector.XTypeGroup(label: label, extensions: extensions),
          ]
        : const <file_selector.XTypeGroup>[];
    final location = await file_selector.getSaveLocation(
      suggestedName: suggestedName,
      acceptedTypeGroups: groups,
    );
    if (location == null) return null;
    if (bytes != null) {
      await writeBytes(location.path, bytes);
    }
    return location.path;
  }

  @override
  Future<Map<String, String>> syncGrants() async {
    final storedPaths = await listGrantedRoots();
    if (storedPaths.isEmpty) return const <String, String>{};

    final migrated = <String, String>{};
    for (final rawPath in storedPaths) {
      final normalized = normalizePath(rawPath);
      if (normalized.isEmpty) continue;
      final resolved = await resolveBookmarkPath(normalized);
      if (resolved != null && resolved.isNotEmpty) {
        final normResolved = normalizePath(resolved);
        if (normResolved != normalized) {
          migrated[normalized] = normResolved;
        }
      }
    }
    return migrated;
  }

  @override
  Future<bool> registerPersistentGrant(String path) async {
    final normalized = normalizePath(path);
    if (normalized.isEmpty || !_isLocalFilePath(normalized)) return true;
    try {
      return await _hostApi.registerPersistentAccess(normalized);
    } catch (e) {
      debugPrint('[ScopedFileAccess] registerPersistentAccess failed: $e');
      return false;
    }
  }

  @override
  Future<bool> hasPersistentGrant(String path) async {
    if (path.isEmpty) return true;
    try {
      return await _hostApi.hasPersistentAccess(normalizePath(path));
    } catch (e) {
      debugPrint('[ScopedFileAccess] hasPersistentAccess failed: $e');
      return false;
    }
  }

  @override
  Future<bool> canAccess(String path) async {
    final normalized = normalizePath(path);
    if (normalized.isEmpty || !_isLocalFilePath(normalized)) return false;
    return withReadAccess(normalized, (target) async {
      try {
        final type = await FileSystemEntity.type(target);
        if (type == FileSystemEntityType.notFound) return false;
        if (type == FileSystemEntityType.directory) {
          await Directory(target).list(followLinks: false).take(1).toList();
          return true;
        }
        final raf = await File(target).open(mode: FileMode.read);
        await raf.close();
        return true;
      } catch (_) {
        return false;
      }
    });
  }

  @override
  Future<bool> canWrite(String path) {
    final normalized = normalizePath(path);
    if (normalized.isEmpty || !_isLocalFilePath(normalized)) {
      return Future<bool>.value(false);
    }
    return withWriteAccess(<String>[normalized], () => posixCanWrite(normalized));
  }

  @override
  Future<void> revokeGrant(String path) async {
    if (path.isEmpty) return;
    final normalized = normalizePath(path);
    final matching = _held.values
        .where(
          (lease) =>
              lease.path == normalized || p.isWithin(normalized, lease.path),
        )
        .toList(growable: false);
    for (final lease in matching) {
      await lease.release();
    }
    try {
      await _hostApi.forgetPersistentAccess(normalized);
    } catch (e) {
      debugPrint('[ScopedFileAccess] forgetPersistentAccess failed: $e');
    }
  }

  @override
  Future<List<String>> listGrantedRoots() async {
    try {
      return await _hostApi.listPersistentAccessPaths();
    } catch (e) {
      debugPrint('[ScopedFileAccess] listPersistentAccessPaths failed: $e');
      return const <String>[];
    }
  }

  @override
  Future<String?> resolveBookmarkPath(String path) async {
    if (path.isEmpty) return null;
    try {
      return await _hostApi.resolveBookmarkPath(normalizePath(path));
    } catch (e) {
      debugPrint('[ScopedFileAccess] resolveBookmarkPath failed: $e');
      return null;
    }
  }

  @override
  Future<String?> getDirectoryDisplayName(String path) async {
    if (path.isEmpty) return null;
    try {
      return await _hostApi.getDirectoryDisplayName(normalizePath(path));
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // Transparent I/O wrapped in transient leases
  // ---------------------------------------------------------------------------

  @override
  Future<bool> fileExists(String path, {bool refreshOnMiss = false}) async {
    final norm = normalizePath(path);
    if (await withReadAccess(norm, posixExists)) {
      return true;
    }
    if (!refreshOnMiss) return false;
    final refreshed = await forceRefreshScope(norm);
    if (!refreshed) return false;
    return withReadAccess(norm, posixExists);
  }

  @override
  Future<bool> directoryExists(String path) {
    final norm = normalizePath(path);
    return withReadAccess(norm, posixDirectoryExists);
  }

  @override
  Future<ScopedFileStat?> stat(String path) {
    final norm = normalizePath(path);
    return withReadAccess(norm, posixStat);
  }

  @override
  Future<List<ScopedFileEntry>> listEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) {
    final norm = normalizePath(dirPath);
    return withReadAccess(
      norm,
      (target) => posixListEntries(
        target,
        recursive: recursive,
        extensions: extensions,
      ),
    );
  }

  @override
  Stream<ScopedFileEntry> streamEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) async* {
    final norm = normalizePath(dirPath);
    if (norm.isEmpty || !_isLocalFilePath(norm)) return;
    final acquired = await _beginRaw(norm, ScopedAccessHolder.reader);
    try {
      yield* posixStreamEntries(
        norm,
        recursive: recursive,
        extensions: extensions,
      );
    } finally {
      if (acquired) {
        await _endRaw(norm, ScopedAccessHolder.reader);
      }
    }
  }

  @override
  Stream<Uint8List> openRead(String path) async* {
    final norm = normalizePath(path);
    final acquired =
        norm.isNotEmpty &&
        _isLocalFilePath(norm) &&
        await _beginRaw(norm, ScopedAccessHolder.reader);
    try {
      yield* posixOpenRead(norm);
    } finally {
      if (acquired) {
        await _endRaw(norm, ScopedAccessHolder.reader);
      }
    }
  }

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> stream, {
    bool overwrite = true,
  }) {
    final norm = normalizePath(path);
    return withWriteAccess(
      <String>[norm],
      () => posixWriteStream(norm, stream, overwrite: overwrite),
    );
  }

  @override
  Future<Uint8List> readBytes(String path) {
    final norm = normalizePath(path);
    return withReadAccess(norm, posixReadBytes);
  }

  @override
  Future<void> writeBytes(String path, Uint8List bytes) {
    final norm = normalizePath(path);
    return withWriteAccess(<String>[norm], () => posixWriteBytes(norm, bytes));
  }

  @override
  Future<void> commitTempFile(
    String tempFilePath,
    String targetPath, {
    bool overwrite = true,
  }) {
    final normTemp = normalizePath(tempFilePath);
    final normTarget = normalizePath(targetPath);
    return withWriteAccess(
      <String>[normTarget],
      () => posixCommitTempFile(normTemp, normTarget, overwrite: overwrite),
    );
  }

  @override
  Future<bool> delete(String path) {
    final norm = normalizePath(path);
    return withWriteAccess(<String>[norm], () => posixDelete(norm));
  }

  // ---------------------------------------------------------------------------
  // Leases & Native Access
  // ---------------------------------------------------------------------------

  @override
  Future<ScopedAccessLease> hold(
    String path, {
    required ScopedAccessHolder holder,
  }) {
    final normalized = normalizePath(path);
    if (normalized.isEmpty || !_isLocalFilePath(normalized)) {
      return Future<ScopedAccessLease>.value(
        ScopedAccessLease(path: normalized, holder: holder, granted: true),
      );
    }
    final key = _key(holder, normalized);

    final existing = _held[key];
    if (existing != null) {
      return Future<ScopedAccessLease>.value(
        ScopedAccessLease(
          path: normalized,
          holder: holder,
          granted: existing.granted,
        ),
      );
    }

    final inFlight = _pending[key];
    if (inFlight != null) {
      return inFlight.then(
        (lease) => ScopedAccessLease(
          path: normalized,
          holder: holder,
          granted: lease.granted,
        ),
      );
    }

    final future = _acquire(normalized, holder, key);
    _pending[key] = future;
    future.whenComplete(() => _pending.remove(key));
    return future;
  }

  Future<ScopedAccessLease> _acquire(
    String normalized,
    ScopedAccessHolder holder,
    String key,
  ) async {
    final startGen = _holderGenerations[holder] ?? 0;
    var granted = await _beginRaw(normalized, holder);
    if (!granted) {
      await registerPersistentGrant(normalized);
      granted = await _beginRaw(normalized, holder);
    }

    if (holder.isPersistent && (_holderGenerations[holder] ?? 0) != startGen) {
      if (granted && !_held.containsKey(key)) {
        await _endRaw(normalized, holder);
      }
      return ScopedAccessLease(
        path: normalized,
        holder: holder,
        granted: _held[key]?.granted ?? false,
      );
    }

    late final ScopedAccessLease lease;
    lease = ScopedAccessLease(
      path: normalized,
      holder: holder,
      granted: granted,
      onRelease: granted
          ? () async {
              _held.removeWhere((_, existing) => identical(existing, lease));
              await _endRaw(normalized, holder);
            }
          : null,
    );
    if (granted) {
      _held[key] = lease;
    }
    return lease;
  }

  @override
  Future<ScopedAccessLease> holdExclusive(
    String path, {
    required ScopedAccessHolder holder,
    int? generation,
  }) async {
    final normalized = normalizePath(path);
    if (normalized.isEmpty || !_isLocalFilePath(normalized)) {
      await releaseHolder(holder, generation: generation);
      return ScopedAccessLease(path: normalized, holder: holder, granted: true);
    }
    if (holder.isPersistent) {
      final effectiveGen = _resolveGeneration(holder, generation);
      if (effectiveGen < (_holderGenerations[holder] ?? 0)) {
        return ScopedAccessLease(
          path: normalized,
          holder: holder,
          granted: false,
        );
      }
      var failed = await syncHeldPaths(
        <String>[normalized],
        holder: holder,
        generation: effectiveGen,
      );
      if (failed.contains(normalized) &&
          effectiveGen >= (_holderGenerations[holder] ?? 0)) {
        await registerPersistentGrant(normalized);
        if (effectiveGen >= (_holderGenerations[holder] ?? 0)) {
          failed = await syncHeldPaths(
            <String>[normalized],
            holder: holder,
            generation: effectiveGen,
          );
        }
      }
      if (effectiveGen < (_holderGenerations[holder] ?? 0)) {
        return ScopedAccessLease(
          path: normalized,
          holder: holder,
          granted: false,
        );
      }
      final lease = _held[_key(holder, normalized)];
      if (lease != null && !failed.contains(normalized)) {
        return lease;
      }
      return ScopedAccessLease(
        path: normalized,
        holder: holder,
        granted: false,
      );
    }

    final targetKey = _key(holder, normalized);
    final lease = await hold(normalized, holder: holder);

    final staleKeys = _held.entries
        .where((e) => e.value.holder == holder && e.key != targetKey)
        .map((e) => e.key)
        .toList(growable: false);
    for (final key in staleKeys) {
      final stale = _held.remove(key);
      if (stale != null) {
        await stale.release();
      }
    }
    return lease;
  }

  @override
  Future<void> release(
    String path, {
    required ScopedAccessHolder holder,
  }) async {
    final normalized = normalizePath(path);
    final lease = _held.remove(_key(holder, normalized));
    if (lease != null) {
      await lease.release();
    }
  }

  @override
  Future<void> releaseHolder(
    ScopedAccessHolder holder, {
    int? generation,
  }) async {
    if (holder.isPersistent) {
      await syncHeldPaths(
        const <String>[],
        holder: holder,
        generation: generation,
      );
      return;
    }
    final keys = _held.entries
        .where((e) => e.value.holder == holder)
        .map((e) => e.key)
        .toList(growable: false);
    for (final key in keys) {
      final lease = _held.remove(key);
      if (lease != null) {
        await lease.release();
      }
    }
  }

  @override
  Future<Set<String>> syncHeldPaths(
    Iterable<String> desiredPaths, {
    required ScopedAccessHolder holder,
    int? generation,
  }) async {
    if (!holder.isPersistent) {
      return super.syncHeldPaths(
        desiredPaths,
        holder: holder,
        generation: generation,
      );
    }
    final effectiveGen = _resolveGeneration(holder, generation);
    if (effectiveGen < (_holderGenerations[holder] ?? 0)) {
      return const <String>{};
    }

    final desired = desiredPaths
        .map(normalizePath)
        .where((path) => path.isNotEmpty && _isLocalFilePath(path))
        .toSet();

    late final List<String> failedList;
    try {
      failedList = await _hostApi.syncHolderPaths(
        holder.pigeon,
        desired.toList(growable: false),
        effectiveGen,
      );
    } catch (e) {
      debugPrint('[ScopedFileAccess] syncHolderPaths failed ($holder): $e');
      return desired;
    }

    if (effectiveGen < (_holderGenerations[holder] ?? 0)) {
      return const <String>{};
    }

    final failed = failedList.map(normalizePath).toSet();
    _held.removeWhere((_, lease) => lease.holder == holder);
    for (final path in desired) {
      if (failed.contains(path)) continue;
      final key = _key(holder, path);
      late final ScopedAccessLease lease;
      lease = ScopedAccessLease(
        path: path,
        holder: holder,
        granted: true,
        onRelease: () async {
          if (identical(_held[key], lease)) {
            _held.remove(key);
            await _endRaw(path, holder);
          }
        },
      );
      _held[key] = lease;
    }
    return failed;
  }

  @override
  Future<List<String>> refreshActiveScopes() async {
    try {
      return await _hostApi.refreshActiveScopes();
    } catch (e) {
      debugPrint('[ScopedFileAccess] refreshActiveScopes failed: $e');
      return const <String>[];
    }
  }

  @override
  Future<bool> forceRefreshScope(String path) async {
    final normalized = normalizePath(path);
    if (normalized.isEmpty || !_isLocalFilePath(normalized)) return true;
    try {
      return await _hostApi.forceRefreshScope(normalized);
    } catch (e) {
      debugPrint('[ScopedFileAccess] forceRefreshScope failed ($normalized): $e');
      return false;
    }
  }

  @override
  bool isHeld(String path, {required ScopedAccessHolder holder}) =>
      _held.containsKey(_key(holder, normalizePath(path)));

  @override
  Set<String> heldPaths({required ScopedAccessHolder holder}) => _held.values
      .where((lease) => lease.holder == holder)
      .map((lease) => lease.path)
      .toSet();

  @override
  Future<T> withWritableFile<T>(
    String targetPath,
    Future<T> Function(String writablePath) action, {
    bool overwrite = true,
    WriteMode mode = WriteMode.directOrStage,
  }) {
    final norm = normalizePath(targetPath);
    // 同时覆盖目标文件路径本身与父目录：既支持单文件精确书签写入，也兼容父目录向上解析及 atomic 临时文件提交。
    final dir = p.dirname(norm);
    final targetPaths = dir == norm ? <String>[norm] : <String>[norm, dir];
    return withWriteAccess(targetPaths, () {
      if (mode == WriteMode.atomic) {
        return stagedWrite(norm, action, overwrite: overwrite);
      }
      return action(norm);
    });
  }

  @override
  Future<T> withReadAccess<T>(
    String path,
    Future<T> Function(String readableTarget) action,
  ) async {
    final norm = normalizePath(path);
    return _withTransient(
      <String>[norm],
      ScopedAccessHolder.reader,
      () => action(norm),
    );
  }

  @override
  Future<T> withReadAccessMany<T>(
    List<String> paths,
    Future<T> Function(Map<String, String> readableTargets) action,
  ) async {
    final normalized = paths.map(normalizePath).toList(growable: false);
    final map = <String, String>{
      for (var i = 0; i < paths.length; i++) paths[i]: normalized[i],
    };
    return _withTransient(
      normalized,
      ScopedAccessHolder.reader,
      () => action(map),
    );
  }

  @override
  Future<T> withWriteAccess<T>(
    Iterable<String> paths,
    Future<T> Function() action,
  ) {
    return _withTransient(paths, ScopedAccessHolder.writer, action);
  }

  Future<T> _withTransient<T>(
    Iterable<String> paths,
    ScopedAccessHolder holder,
    Future<T> Function() body,
  ) async {
    final acquired = <String>[];
    try {
      for (final raw in paths) {
        if (raw.isEmpty || !_isLocalFilePath(raw)) continue;
        final path = normalizePath(raw);
        if (await _beginRaw(path, holder)) {
          acquired.add(path);
        }
      }
      return await body();
    } finally {
      for (final path in acquired) {
        await _endRaw(path, holder);
      }
    }
  }

  Future<bool> _beginRaw(String path, ScopedAccessHolder holder) async {
    try {
      return await _hostApi.beginScopedAccess(path, holder.pigeon);
    } catch (e) {
      debugPrint('[ScopedFileAccess] beginScopedAccess failed ($path): $e');
      return false;
    }
  }

  Future<void> _endRaw(String path, ScopedAccessHolder holder) async {
    try {
      await _hostApi.endScopedAccess(path, holder.pigeon);
    } catch (_) {}
  }

  @override
  Future<String> resolveReadableUri(String path) async => normalizePath(path);

  @override
  Future<List<String>> drainPendingOpenedFiles() async {
    try {
      return await _hostApi.drainPendingOpenedFiles();
    } catch (_) {
      return const <String>[];
    }
  }

  @override
  void attachOpenedFilesHandler(void Function(List<String> paths) handler) {
    AppleOpenedFilesFlutterApi.setUp(_AppleOpenedFilesHandler(handler));
  }
}
