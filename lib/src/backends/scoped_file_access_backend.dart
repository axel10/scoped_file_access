import 'dart:convert';
import 'dart:typed_data';

import '../models/access_types.dart';

/// Platform backend contract implemented per OS (Apple, Android, Linux, Desktop)
/// or mocked with an in-memory implementation during unit tests.
abstract class ScopedFileAccessBackend {
  /// Whether this platform uses explicit security-scoped leases.
  bool get usesScopedLeases => false;

  // ---------------------------------------------------------------------------
  // Pickers & Grants
  // ---------------------------------------------------------------------------

  Future<DirectoryPickResult> pickDirectory({String? initialDir});

  Future<List<String>?> pickFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  });

  Future<String?> saveFile({
    required String suggestedName,
    String? label,
    List<String>? extensions,
    String? dialogTitle,
    Uint8List? bytes,
  });

  Future<Map<String, String>> restoreAllGrants() async =>
      const <String, String>{};

  Future<bool> registerPersistentGrant(String path) async => true;

  Future<bool> hasPersistentGrant(String path) async => true;

  Future<bool> canAccess(String path);

  Future<bool> canWrite(String path) => canAccess(path);

  Future<void> revokeGrant(String path) async {}

  Future<List<String>> listGrantedRoots() async => const <String>[];

  Future<String?> resolveBookmarkPath(String path) async => null;

  Future<String?> getDirectoryDisplayName(String path) async => null;

  // ---------------------------------------------------------------------------
  // Transparent File & Directory I/O
  // ---------------------------------------------------------------------------

  Future<bool> exists(String path);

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
    required String holder,
  }) async {
    return ScopedAccessLease(path: path, holder: holder, granted: true);
  }

  Future<ScopedAccessLease> holdExclusive(
    String path, {
    required String holder,
  }) async {
    return hold(path, holder: holder);
  }

  Future<void> release(String path, {required String holder}) async {}

  Future<void> releaseHolder(String holder) async {}

  bool isHeld(String path, {required String holder}) => false;

  Set<String> heldPaths({required String holder}) => const <String>{};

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

  // ---------------------------------------------------------------------------
  // External Open Events (primarily iOS scene openURLContexts)
  // ---------------------------------------------------------------------------

  Future<List<String>> drainPendingOpenedFiles() async => const <String>[];

  void attachOpenedFilesHandler(void Function(List<String> paths) handler) {}
}
