import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/access_types.dart';

/// Shared `dart:io` filesystem primitives used by desktop, Linux, Apple,
/// and direct-storage Android code paths.
mixin PosixIoMixin {
  Future<bool> posixExists(String path) async {
    return File(path).exists();
  }

  Future<bool> posixDirectoryExists(String path) async {
    return Directory(path).exists();
  }

  Future<ScopedFileStat?> posixStat(String path) async {
    final stat = await FileStat.stat(path);
    if (stat.type == FileSystemEntityType.notFound) {
      return null;
    }
    return ScopedFileStat(
      exists: true,
      isDirectory: stat.type == FileSystemEntityType.directory,
      size: stat.type == FileSystemEntityType.directory ? 0 : stat.size,
      lastModified: stat.modified,
    );
  }

  Future<List<String>> posixListFiles(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) async {
    final entries = await posixListEntries(
      dirPath,
      recursive: recursive,
      extensions: extensions,
    );
    return entries.map((e) => e.path).toList(growable: false);
  }

  static const Set<String> _protectedDirNames = <String>{
    r'$recycle.bin',
    'system volume information',
  };

  static bool _isProtectedSystemPath(String filePath) {
    final lower = filePath.toLowerCase();
    for (final segment in p.split(lower)) {
      if (_protectedDirNames.contains(segment)) return true;
    }
    return false;
  }

  Stream<ScopedFileEntry> posixStreamEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) async* {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return;

    final normalizedExts = extensions
        ?.map((e) => e.toLowerCase().replaceFirst('.', ''))
        .where((e) => e.isNotEmpty)
        .toSet();

    var processed = 0;
    final stream = dir
        .list(recursive: recursive, followLinks: false)
        .handleError((Object _) {});

    await for (final entity in stream) {
      processed++;
      if (processed % 256 == 0) {
        await Future<void>.delayed(Duration.zero);
      }

      if (entity is! File) continue;
      if (_isProtectedSystemPath(entity.path)) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('._')) continue;

      if (normalizedExts != null && normalizedExts.isNotEmpty) {
        final ext = p.extension(name).toLowerCase().replaceFirst('.', '');
        if (!normalizedExts.contains(ext)) continue;
      }

      int size = 0;
      DateTime? lastModified;
      try {
        final stat = entity.statSync();
        size = stat.size;
        lastModified = stat.modified;
      } catch (_) {}

      yield ScopedFileEntry(
        path: entity.path,
        size: size,
        lastModified: lastModified,
      );
    }
  }

  Future<List<ScopedFileEntry>> posixListEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) return const <ScopedFileEntry>[];

    final normalizedExts = extensions
        ?.map((e) => e.trim().toLowerCase().replaceFirst(RegExp(r'^\.'), ''))
        .where((e) => e.isNotEmpty)
        .toSet();

    final entries = <ScopedFileEntry>[];
    await for (final entity in dir.list(
      recursive: recursive,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (name.startsWith('._')) continue;

      if (normalizedExts != null && normalizedExts.isNotEmpty) {
        final ext = p.extension(name).toLowerCase().replaceFirst('.', '');
        if (!normalizedExts.contains(ext)) continue;
      }

      int size = 0;
      DateTime? lastModified;
      try {
        final stat = entity.statSync();
        size = stat.size;
        lastModified = stat.modified;
      } catch (_) {}

      entries.add(
        ScopedFileEntry(
          path: entity.path,
          size: size,
          lastModified: lastModified,
        ),
      );
    }
    return entries;
  }

  Stream<Uint8List> posixOpenRead(String path) {
    return File(path).openRead().map(
      (chunk) => chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
    );
  }

  Future<void> posixWriteStream(
    String path,
    Stream<List<int>> stream, {
    bool overwrite = true,
  }) async {
    final targetFile = File(path);
    final parent = targetFile.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    final tempFile = File(
      '$path.${DateTime.now().microsecondsSinceEpoch}.vynody_tmp',
    );
    final sink = tempFile.openWrite();
    try {
      await sink.addStream(stream);
      await sink.flush();
      await sink.close();
      await posixCommitTempFile(tempFile.path, path, overwrite: overwrite);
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
  }

  Future<String> createStagingTempFilePath({String prefix = 'scoped_tmp'}) async {
    final tempDir = await getTemporaryDirectory();
    return p.join(
      tempDir.path,
      '${prefix}_${DateTime.now().microsecondsSinceEpoch}',
    );
  }

  Future<bool> posixCanWrite(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return false;
    try {
      var checkDir = Directory(trimmed);
      if (!await checkDir.exists()) {
        // If `trimmed` looks like a file or non-existent dir, probe nearest existing ancestor.
        while (!await checkDir.exists() &&
            checkDir.path != checkDir.parent.path) {
          checkDir = checkDir.parent;
        }
      }
      if (!await checkDir.exists()) return false;
      final probeFile = File(
        p.join(
          checkDir.path,
          '.vynody_probe_${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
      await probeFile.writeAsString('probe', flush: true);
      if (await probeFile.exists()) {
        await probeFile.delete();
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<Uint8List> posixReadBytes(String path) async {
    return File(path).readAsBytes();
  }

  Future<String> posixReadString(String path, {Encoding encoding = utf8}) async {
    return File(path).readAsString(encoding: encoding);
  }

  Future<void> posixWriteBytes(String path, Uint8List bytes) async {
    final file = File(path);
    final parent = file.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    await file.writeAsBytes(bytes, flush: true);
  }

  Future<void> posixWriteString(
    String path,
    String content, {
    Encoding encoding = utf8,
  }) async {
    final file = File(path);
    final parent = file.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    await file.writeAsString(content, encoding: encoding, flush: true);
  }

  Future<void> posixCommitTempFile(
    String tempFilePath,
    String targetPath, {
    bool overwrite = true,
  }) async {
    final tempFile = File(tempFilePath);
    if (!await tempFile.exists()) {
      throw ScopedFileAccessException(
        'Source temporary file does not exist.',
        path: tempFilePath,
      );
    }

    final resolvedTarget = overwrite
        ? targetPath
        : await _resolveNonCollidingPath(targetPath);

    final targetFile = File(resolvedTarget);
    final parent = targetFile.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    if (overwrite && await targetFile.exists()) {
      await targetFile.delete();
    }

    try {
      await tempFile.rename(resolvedTarget);
    } on FileSystemException {
      // Cross-device rename fallback (e.g. EXDEV across volumes).
      await tempFile.copy(resolvedTarget);
      try {
        await tempFile.delete();
      } catch (_) {}
    }
  }

  Future<bool> posixDelete(String path) async {
    final file = File(path);
    if (await file.exists()) {
      await file.delete();
      return true;
    }
    return false;
  }

  Future<String> _resolveNonCollidingPath(String targetPath) async {
    if (!await File(targetPath).exists()) return targetPath;
    final dir = p.dirname(targetPath);
    final base = p.basenameWithoutExtension(targetPath);
    final ext = p.extension(targetPath);
    for (var i = 1; i < 10000; i++) {
      final candidate = p.join(dir, '$base ($i)$ext');
      if (!await File(candidate).exists()) {
        return candidate;
      }
    }
    return targetPath;
  }
}
