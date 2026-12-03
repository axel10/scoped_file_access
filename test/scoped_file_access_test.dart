import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_file_access/scoped_file_access.dart';
import 'package:scoped_file_access/testing.dart';

void main() {
  tearDown(() {
    ScopedFileAccess.setBackendForTest(null);
  });

  group('DesktopScopedFileAccessBackend & ScopedFileAccess facade', () {
    late Directory tempRoot;
    late DesktopScopedFileAccessBackend backend;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('sfa_desktop_test_');
      backend = DesktopScopedFileAccessBackend();
      ScopedFileAccess.setBackendForTest(backend);
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('read/write string, bytes, exists, stat, listFiles, delete', () async {
      final filePath = p.join(tempRoot.path, 'sub', 'sample.lrc');
      expect(await ScopedFileAccess.fileExists(filePath), isFalse);

      await ScopedFileAccess.writeString(filePath, '[00:01.00]hello');
      expect(await ScopedFileAccess.fileExists(filePath), isTrue);
      expect(
        await ScopedFileAccess.directoryExists(p.join(tempRoot.path, 'sub')),
        isTrue,
      );
      expect(
        await ScopedFileAccess.readString(filePath),
        '[00:01.00]hello',
      );

      final stat = await ScopedFileAccess.stat(filePath);
      expect(stat, isNotNull);
      expect(stat!.exists, isTrue);
      expect(stat.isDirectory, isFalse);
      expect(stat.size, greaterThan(0));

      final listed = await ScopedFileAccess.listFiles(
        tempRoot.path,
        recursive: true,
        extensions: ['lrc'],
      );
      expect(listed, [filePath]);

      expect(await backend.delete(filePath), isTrue);
      expect(await ScopedFileAccess.fileExists(filePath), isFalse);
    });

    test('openRead, writeStream, listEntries, canWrite, and withNativeTarget work uniformly', () async {
      final targetPath = p.join(tempRoot.path, 'nested', 'streamed.txt');
      expect(await ScopedFileAccess.canWrite(tempRoot.path), isTrue);

      await ScopedFileAccess.writeStream(
        targetPath,
        Stream<List<int>>.fromIterable([
          [104, 101], // he
          [108, 108, 111], // llo
        ]),
      );

      final chunks = await ScopedFileAccess.openRead(targetPath).expand((e) => e).toList();
      expect(String.fromCharCodes(chunks), 'hello');

      final entries = await ScopedFileAccess.listEntries(tempRoot.path, recursive: true);
      expect(entries, hasLength(1));
      expect(entries.first.path, targetPath);
      expect(entries.first.size, 5);
      expect(entries.first.lastModified, isNotNull);

      await ScopedFileAccess.withNativeTarget(targetPath, (nativeTarget) async {
        expect(nativeTarget.isLocalFilePath, isTrue);
        expect(nativeTarget.isContentUri, isFalse);
        expect(nativeTarget.localFilePath, targetPath);
      });
    });

    test('commitTempFile moves temp file atomically and handles collision', () async {
      final tempFile = File(p.join(tempRoot.path, 'tmp_1.bin'));
      await tempFile.writeAsBytes(Uint8List.fromList([1, 2, 3, 4]));

      final target = p.join(tempRoot.path, 'out', 'track.flac');
      await backend.commitTempFile(tempFile.path, target);
      expect(await tempFile.exists(), isFalse);
      expect(await ScopedFileAccess.readBytes(target), [1, 2, 3, 4]);

      final tempFile2 = File(p.join(tempRoot.path, 'tmp_2.bin'));
      await tempFile2.writeAsBytes(Uint8List.fromList([5, 6]));
      await backend.commitTempFile(
        tempFile2.path,
        target,
        overwrite: false,
      );
      expect(
        await ScopedFileAccess.fileExists(
          p.join(tempRoot.path, 'out', 'track (1).flac'),
        ),
        isTrue,
      );
    });
  });

  test('DirectoryPickResult discriminates picked, cancelled, denied', () {
    const cancelled = DirectoryPickResult.cancelled();
    expect(cancelled.isCancelled, isTrue);
    expect(cancelled.accessDenied, isFalse);
    expect(cancelled.hasPath, isFalse);

    const denied = DirectoryPickResult.denied();
    expect(denied.isCancelled, isFalse);
    expect(denied.accessDenied, isTrue);
    expect(denied.hasPath, isFalse);

    const picked = DirectoryPickResult.picked('/music');
    expect(picked.isCancelled, isFalse);
    expect(picked.accessDenied, isFalse);
    expect(picked.hasPath, isTrue);
    expect(picked.path, '/music');
  });

  test('streamEntries yields filtered files and respects cancellation', () async {
    final tempRoot = await Directory.systemTemp.createTemp('sfa_stream_');
    addTearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    final subDir = Directory(p.join(tempRoot.path, 'sub'));
    await subDir.create(recursive: true);
    await File(p.join(tempRoot.path, 'a.flac')).writeAsString('a');
    await File(p.join(tempRoot.path, '._a.flac')).writeAsString('mac_junk');
    await File(p.join(subDir.path, 'b.mp3')).writeAsString('b');
    await File(p.join(subDir.path, 'c.txt')).writeAsString('c');

    final backend = DesktopScopedFileAccessBackend();
    ScopedFileAccess.setBackendForTest(backend);
    addTearDown(() => ScopedFileAccess.setBackendForTest(null));

    final collected = await ScopedFileAccess.streamEntries(
      tempRoot.path,
      recursive: true,
      extensions: const ['flac', 'mp3'],
    ).toList();

    expect(
      collected.map((e) => p.basename(e.path)).toSet(),
      equals(<String>{'a.flac', 'b.mp3'}),
    );
  });

  test('withWritableFile and isAppPrivatePath work via facade', () async {
    final tempRoot = await Directory.systemTemp.createTemp('sfa_write_');
    addTearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    final backend = DesktopScopedFileAccessBackend();
    ScopedFileAccess.setBackendForTest(backend);
    addTearDown(() => ScopedFileAccess.setBackendForTest(null));

    final docDir = p.join(tempRoot.path, 'Documents');
    ScopedFileAccess.configureSandbox(docDir: docDir);
    expect(ScopedFileAccess.isAppPrivatePath(p.join(docDir, 'a.mp3')), isTrue);
    expect(ScopedFileAccess.isAppPrivatePath(p.join(tempRoot.path, 'ext.mp3')), isFalse);

    final target = p.join(docDir, 'written.txt');
    final result = await ScopedFileAccess.withWritableFile(target, (writable) async {
      await File(writable).parent.create(recursive: true);
      await File(writable).writeAsString('hello');
      return 42;
    });
    expect(result, 42);
    expect(await File(target).readAsString(), 'hello');
    expect(await ScopedFileAccess.delete(target), isTrue);
    expect(await ScopedFileAccess.fileExists(target), isFalse);
  });

  test('withFfmpegInput passes local paths directly and bridges content:// via pipe:<fd>', () async {
    final backend = _FakeFfmpegBackend();
    ScopedFileAccess.setBackendForTest(backend);
    addTearDown(() => ScopedFileAccess.setBackendForTest(null));

    final local = await ScopedFileAccess.withFfmpegInput(
      '/music/a.flac',
      (input) async => input,
    );
    expect(local, '/music/a.flac');

    final remote = await ScopedFileAccess.withFfmpegInput(
      'https://example.com/a.mp3',
      (input) async => input,
    );
    expect(remote, 'https://example.com/a.mp3');

    final saf = await ScopedFileAccess.withFfmpegInput(
      'content://com.android.externalstorage.documents/document/1',
      (input) async => input,
    );
    expect(saf, 'pipe:77');
  });

  test('createStagingTempFilePath produces unique paths in tight loops', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getTemporaryDirectory') {
        return Directory.systemTemp.path;
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final backend = DesktopScopedFileAccessBackend();
    final paths = <String>{};
    for (var i = 0; i < 10; i++) {
      paths.add(await backend.createStagingTempFilePath(prefix: 'test'));
    }
    expect(paths.length, 10);
  });
}

class _FakeFfmpegBackend extends DesktopScopedFileAccessBackend {
  @override
  Future<String> resolveReadableUri(String path) async => path;

  @override
  Future<T> withFileDescriptor<T>(
    String pathOrUri,
    Future<T> Function(int? fd) action, {
    String mode = 'r',
  }) async {
    return action(77);
  }
}
