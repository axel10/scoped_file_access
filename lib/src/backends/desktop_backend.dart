import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart' as file_selector;

import '../models/access_types.dart';
import 'posix_io_mixin.dart';
import 'scoped_file_access_backend.dart';

/// Standard desktop backend using `dart:io` and `file_selector`
/// (used on Windows and non-Flatpak Linux).
class DesktopScopedFileAccessBackend extends ScopedFileAccessBackend
    with PosixIoMixin {
  @override
  Future<DirectoryPickResult> pickDirectory({String? initialDir}) async {
    final path = await file_selector.getDirectoryPath(
      initialDirectory: initialDir,
    );
    if (path == null || path.isEmpty) {
      return const DirectoryPickResult.cancelled();
    }
    return DirectoryPickResult.picked(path);
  }

  @override
  Future<List<String>?> pickFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  }) async {
    final groups = (extensions != null && extensions.isNotEmpty)
        ? <file_selector.XTypeGroup>[
            file_selector.XTypeGroup(extensions: extensions),
          ]
        : const <file_selector.XTypeGroup>[];

    if (allowMultiple) {
      final files = await file_selector.openFiles(acceptedTypeGroups: groups);
      if (files.isEmpty) return null;
      return files.map((f) => f.path).toList(growable: false);
    }
    final file = await file_selector.openFile(acceptedTypeGroups: groups);
    if (file == null) return null;
    return <String>[file.path];
  }

  @override
  Future<String?> saveFile({
    required String suggestedName,
    String? label,
    List<String>? extensions,
    String? dialogTitle,
    Uint8List? bytes,
  }) async {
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
      await posixWriteBytes(location.path, bytes);
    }
    return location.path;
  }

  @override
  Future<bool> canAccess(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return false;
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
  Future<bool> canWrite(String path) => posixCanWrite(path);

  @override
  Future<bool> fileExists(String path, {bool refreshOnMiss = false}) =>
      posixExists(path);

  @override
  Future<bool> directoryExists(String path) => posixDirectoryExists(path);

  @override
  Future<ScopedFileStat?> stat(String path) => posixStat(path);

  @override
  Future<List<ScopedFileEntry>> listEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) => posixListEntries(
    dirPath,
    recursive: recursive,
    extensions: extensions,
  );

  @override
  Stream<ScopedFileEntry> streamEntries(
    String dirPath, {
    bool recursive = false,
    List<String>? extensions,
  }) => posixStreamEntries(
    dirPath,
    recursive: recursive,
    extensions: extensions,
  );

  @override
  Stream<Uint8List> openRead(String path) => posixOpenRead(path);

  @override
  Future<void> writeStream(
    String path,
    Stream<List<int>> stream, {
    bool overwrite = true,
  }) => posixWriteStream(path, stream, overwrite: overwrite);

  @override
  Future<Uint8List> readBytes(String path) => posixReadBytes(path);

  @override
  Future<void> writeBytes(String path, Uint8List bytes) =>
      posixWriteBytes(path, bytes);

  @override
  Future<void> commitTempFile(
    String tempFilePath,
    String targetPath, {
    bool overwrite = true,
  }) => posixCommitTempFile(tempFilePath, targetPath, overwrite: overwrite);

  @override
  Future<bool> delete(String path) => posixDelete(path);
}
