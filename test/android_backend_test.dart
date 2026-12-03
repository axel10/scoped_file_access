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
  final Map<String, Uint8List> filesByUri = {};
  final Map<String, (Uint8List data, int offset)> activeStreams = {};
  final List<String> ops = [];

  /// 媒体读权限的假状态：request 时按 [grantOnRequest] 决定是否授予。
  bool mediaReadGranted = false;
  bool grantOnRequest = true;
  int mediaReadRequestCount = 0;

  @override
  Future<bool> hasMediaReadPermission() async => mediaReadGranted;

  @override
  Future<bool> requestMediaReadPermission() async {
    mediaReadRequestCount++;
    mediaReadGranted = grantOnRequest;
    return mediaReadGranted;
  }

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
  Future<bool> deleteUri(String uri) async {
    ops.add('deleteUri:$uri');
    return filesByUri.remove(uri) != null;
  }

  @override
  Future<bool> writeBytesToUri({
    required String uri,
    required Uint8List bytes,
  }) async {
    ops.add('writeBytesToUri:$uri');
    filesByUri[uri] = bytes;
    return true;
  }

  @override
  Future<bool> saveFileFromPathToUri({
    required String uri,
    required String sourcePath,
  }) async {
    ops.add('saveFileFromPathToUri:$uri');
    filesByUri[uri] = await File(sourcePath).readAsBytes();
    return true;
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
  Future<List<AndroidSafFileEntry>> listFileEntries({
    required String treeUri,
    required String relativeSubPath,
    required bool recursive,
    List<String>? extensions,
  }) async {
    return filesByRelPath.entries
        .map(
          (e) => AndroidSafFileEntry(
            relativePath: e.key,
            size: e.value.length,
            lastModifiedMs: 1700000000000,
          ),
        )
        .toList();
  }

  @override
  Future<String?> openReadStream(String uri) async {
    ops.add('openReadStream:$uri');
    if (filesByUri.containsKey(uri)) {
      activeStreams['s1'] = (filesByUri[uri]!, 0);
      return 's1';
    }
    for (final entry in filesByRelPath.entries) {
      if (uri.endsWith(Uri.encodeComponent(entry.key))) {
        activeStreams['s1'] = (entry.value, 0);
        return 's1';
      }
    }
    return null;
  }

  @override
  Future<Uint8List?> readStreamChunk({
    required String streamId,
    required int maxBytes,
  }) async {
    final state = activeStreams[streamId];
    if (state == null) return null;
    final (data, offset) = state;
    if (offset >= data.length) return null;
    final end = (offset + maxBytes).clamp(0, data.length);
    activeStreams[streamId] = (data, end);
    return Uint8List.sublistView(data, offset, end);
  }

  @override
  Future<void> closeReadStream(String streamId) async {
    ops.add('closeReadStream:$streamId');
    activeStreams.remove(streamId);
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

    test('listEntries includes size & lastModified, openRead streams SAF, and content:// write/delete work', () async {
      safApi.nextPick = AndroidSafDirectoryPickResult(
        treeUri: 'content://com.android.externalstorage.documents/tree/primary%3AMusic',
        displayPath: '/storage/emulated/0/Music',
      );
      await backend.pickDirectory();

      final target = '/storage/emulated/0/Music/album/track.flac';
      await backend.writeBytes(target, Uint8List.fromList(utf8.encode('flac_payload')));

      final entries = await backend.listEntries('/storage/emulated/0/Music', recursive: true);
      expect(entries, hasLength(1));
      expect(entries.first.path, target);
      expect(entries.first.size, 'flac_payload'.length);
      expect(entries.first.lastModified?.millisecondsSinceEpoch, 1700000000000);

      final streamed = await backend.openRead(target).expand((c) => c).toList();
      expect(utf8.decode(streamed), 'flac_payload');
      expect(safApi.ops, contains('closeReadStream:s1'));

      const contentUri = 'content://com.android.externalstorage.documents/document/primary%3AMusic%2Fnote.lrc';
      await backend.writeBytes(contentUri, Uint8List.fromList(utf8.encode('lrc')));
      expect(utf8.decode(safApi.filesByUri[contentUri]!), 'lrc');
      expect(await backend.delete(contentUri), isTrue);
      expect(safApi.filesByUri.containsKey(contentUri), isFalse);
    });
  });

  group('AndroidScopedFileAccessBackend.requestMediaReadPermission', () {
    late _FakeAndroidSafHostApi safApi;
    late AndroidScopedFileAccessBackend backend;

    setUp(() {
      safApi = _FakeAndroidSafHostApi();
      backend = AndroidScopedFileAccessBackend(
        safApi: safApi,
        grantStore: AndroidSafGrantStore(storage: _InMemoryGrantStorage()),
      );
    });

    test('已授权时不触发系统申请，直接返回 true', () async {
      safApi.mediaReadGranted = true;

      expect(await backend.requestMediaReadPermission(), isTrue);
      expect(safApi.mediaReadRequestCount, 0);
    });

    test('未授权时走系统申请，并把授权结果写入缓存', () async {
      safApi
        ..mediaReadGranted = false
        ..grantOnRequest = true;

      expect(await backend.requestMediaReadPermission(), isTrue);
      expect(safApi.mediaReadRequestCount, 1);
      // 缓存命中：紧接着的查询不应再次弹窗
      expect(await backend.hasMediaReadPermission(), isTrue);
      expect(safApi.mediaReadRequestCount, 1);
    });

    test('用户拒绝时返回 false，不抛异常', () async {
      safApi
        ..mediaReadGranted = false
        ..grantOnRequest = false;

      expect(await backend.requestMediaReadPermission(), isFalse);
      expect(safApi.mediaReadRequestCount, 1);
      expect(await backend.hasMediaReadPermission(), isFalse);
    });
  });
}
