import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_file_access/scoped_file_access.dart';

class _InMemoryGrantStorage implements GrantKeyValueStorage {
  final Map<String, String> data = <String, String>{};

  @override
  Future<String?> getString(String key) async => data[key];

  @override
  Future<void> setString(String key, String value) async {
    data[key] = value;
  }
}

class _FakeAndroidSafHostApi extends AndroidSafHostApi {
  AndroidSafDirectoryPickResult? nextPick;
  final Map<String, Uint8List> filesByRelPath = {};
  final List<String> ops = [];

  @override
  Future<AndroidSafDirectoryPickResult?> pickDirectory({
    String? initialPath,
  }) async => nextPick;

  @override
  Future<AndroidSafSaveResult> saveFileFromPath({
    required String treeUri,
    required String sourcePath,
    required String relativePath,
    required bool overwrite,
  }) async {
    ops.add('saveFileFromPath:$relativePath');
    final bytes = await File(sourcePath).readAsBytes();
    filesByRelPath[relativePath] = bytes;
    return AndroidSafSaveResult(
      savedUri: 'content://doc/$relativePath',
      displayPath: '/storage/emulated/0/Music/$relativePath',
    );
  }

  @override
  Future<AndroidSafSaveResult> saveBytes({
    required String treeUri,
    required Uint8List bytes,
    required String relativePath,
    required bool overwrite,
  }) async {
    ops.add('saveBytes:$relativePath');
    filesByRelPath[relativePath] = bytes;
    return AndroidSafSaveResult(
      savedUri: 'content://doc/$relativePath',
      displayPath: '/storage/emulated/0/Music/$relativePath',
    );
  }

  @override
  Future<Uint8List?> readBytes({
    required String treeUri,
    required String relativePath,
  }) async {
    ops.add('readBytes:$relativePath');
    return filesByRelPath[relativePath];
  }

  @override
  Future<Uint8List?> readBytesFromUri(String uri) async {
    ops.add('readBytesFromUri:$uri');
    return Uint8List.fromList(utf8.encode('from_uri'));
  }

  @override
  Future<bool> fileExists({
    required String treeUri,
    required String relativePath,
  }) async {
    return filesByRelPath.containsKey(relativePath);
  }

  @override
  Future<bool> directoryExists({
    required String treeUri,
    String? relativePath,
  }) async => true;

  @override
  Future<AndroidSafStatResult?> stat({
    required String treeUri,
    required String relativePath,
  }) async {
    final data = filesByRelPath[relativePath];
    if (data == null) return null;
    return AndroidSafStatResult(
      exists: true,
      isDirectory: false,
      size: data.length,
      lastModifiedMs: 1700000000000,
    );
  }

  @override
  Future<AndroidSafStatResult?> statUri(String uri) async => null;

  @override
  Future<bool> deleteFile({
    required String treeUri,
    required String relativePath,
  }) async {
    return filesByRelPath.remove(relativePath) != null;
  }

  @override
  Future<List<String>> listFiles({
    required String treeUri,
    required String relativeSubPath,
    required bool recursive,
    List<String>? extensions,
  }) async {
    return filesByRelPath.keys.toList();
  }

  @override
  Future<int?> openFileDescriptor({
    required String uri,
    required String mode,
  }) async {
    ops.add('openFd:$uri:$mode');
    return 99;
  }
}

void main() {
  group('AndroidScopedFileAccessBackend', () {
    late _FakeAndroidSafHostApi safApi;
    late AndroidSafGrantStore grantStore;
    late AndroidScopedFileAccessBackend backend;
    late Directory tempDir;

    setUp(() async {
      safApi = _FakeAndroidSafHostApi();
      grantStore = AndroidSafGrantStore(storage: _InMemoryGrantStorage());
      backend = AndroidScopedFileAccessBackend(
        safApi: safApi,
        grantStore: grantStore,
      );
      tempDir = await Directory.systemTemp.createTemp('sfa_android_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('pickDirectory persists treeUri and routes SAF read/write/commit/list', () async {
      safApi.nextPick = AndroidSafDirectoryPickResult(
        treeUri: 'content://com.android.externalstorage.documents/tree/primary%3AMusic',
        displayPath: '/storage/emulated/0/Music',
      );
      final picked = await backend.pickDirectory();
      expect(picked.path, '/storage/emulated/0/Music');

      const lrcPath = '/storage/emulated/0/Music/Artist/song.lrc';
      await backend.writeString(lrcPath, '[00:00.00]Line');
      expect(safApi.ops, contains('saveBytes:Artist/song.lrc'));
      expect(await backend.exists(lrcPath), isTrue);
      expect(await backend.readString(lrcPath), '[00:00.00]Line');

      final stat = await backend.stat(lrcPath);
      expect(stat?.size, '[00:00.00]Line'.length);

      final tempFile = File(p.join(tempDir.path, 'dl.flac'));
      await tempFile.writeAsBytes([10, 20, 30]);
      await backend.commitTempFile(
        tempFile.path,
        '/storage/emulated/0/Music/Artist/song.flac',
      );
      expect(safApi.ops, contains('saveFileFromPath:Artist/song.flac'));
      expect(await tempFile.exists(), isFalse);

      final listed = await backend.listFiles('/storage/emulated/0/Music');
      expect(listed, contains('/storage/emulated/0/Music/Artist/song.lrc'));
      expect(listed, contains('/storage/emulated/0/Music/Artist/song.flac'));
    });

    test('resolveReadableUris handles mixed POSIX and SAF paths', () async {
      await grantStore.saveMapping(
        '/storage/emulated/0/Music',
        'content://com.android.externalstorage.documents/tree/primary%3AMusic',
      );
      final localFile = File(p.join(tempDir.path, 'local.mp3'));
      await localFile.writeAsBytes([1, 2]);

      final resolved = await backend.resolveReadableUris([
        localFile.path,
        '/storage/emulated/0/Music/Album/track.flac',
      ]);
      expect(resolved[localFile.path], localFile.path);
      expect(
        resolved['/storage/emulated/0/Music/Album/track.flac'],
        startsWith('content://com.android.externalstorage.documents/tree/'),
      );
    });
  });
}
