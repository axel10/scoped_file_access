import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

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
    final dir = Directory(dirPath);
    if (!await dir.exists()) return const <String>[];

    final normalizedExts = extensions
        ?.map((e) => e.trim().toLowerCase().replaceFirst(RegExp(r'^\.'), ''))
        .where((e) => e.isNotEmpty)
        .toSet();

    final files = <String>[];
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
      files.add(entity.path);
    }
    return files;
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
