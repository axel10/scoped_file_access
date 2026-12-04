import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scoped_file_access/scoped_file_access.dart';
import 'package:scoped_file_access/testing.dart';

class _FakeAppleHostApi extends AppleFileAccessHostApi {
  final List<(String op, String path, String holder)> scopeEvents = [];
  final List<(String holder, List<String> paths, int generation)> syncCalls = [];
  final Map<String, Set<String>> activeByHolder = {};
  final Map<String, int> lastGenByHolder = {};
  final Map<String, String> bookmarkResolutions = {};
  final Set<String> persistentPaths = {};
  AppleDirectoryPickResult nextDirectoryResult = AppleDirectoryPickResult();
  bool beginResult = true;
  Duration? syncDelay;
  int refreshCalls = 0;
  final List<String> forceRefreshCalls = [];
  bool forceRefreshResult = true;

  @override
  Future<AppleDirectoryPickResult> pickAndAuthorizeDirectory() async =>
      nextDirectoryResult;

  @override
  Future<List<String>?> pickAndAuthorizeFiles({
    List<String>? extensions,
    required bool allowMultiple,
  }) async => null;

  @override
  Future<bool> registerPersistentAccess(String path) async {
    persistentPaths.add(path);
    return true;
  }

  @override
  Future<void> forgetPersistentAccess(String path) async {
    persistentPaths.remove(path);
  }

  @override
  Future<bool> hasPersistentAccess(String path) async =>
      persistentPaths.contains(path);

  @override
  Future<List<String>> listPersistentAccessPaths() async =>
      persistentPaths.toList();

  @override
  Future<String?> resolveBookmarkPath(String path) async =>
      bookmarkResolutions[path] ?? path;

  @override
  Future<bool> beginScopedAccess(String path, AppleAccessHolder holderEnum) async {
    final holder = ScopedAccessHolder.fromWire(holderEnum).id;
    scopeEvents.add(('begin', path, holder));
    if (beginResult) {
      activeByHolder.putIfAbsent(holder, () => <String>{}).add(path);
    }
    return beginResult;
  }

  @override
  Future<void> endScopedAccess(String path, AppleAccessHolder holderEnum) async {
    final holder = ScopedAccessHolder.fromWire(holderEnum).id;
    scopeEvents.add(('end', path, holder));
    activeByHolder[holder]?.remove(path);
  }

  @override
  Future<List<String>> syncHolderPaths(
    AppleAccessHolder holderEnum,
    List<String> paths,
    int generation,
  ) async {
    final holder = ScopedAccessHolder.fromWire(holderEnum).id;
    syncCalls.add((holder, List<String>.from(paths), generation));
    if (syncDelay != null) {
      await Future<void>.delayed(syncDelay!);
    }
    final lastGen = lastGenByHolder[holder];
    if (lastGen != null && generation < lastGen) {
      return const <String>[];
    }
    lastGenByHolder[holder] = generation;

    final current = activeByHolder.putIfAbsent(holder, () => <String>{});
    final desired = paths.toSet();
    final failed = <String>[];

    for (final p in desired) {
      if (!current.contains(p)) {
        scopeEvents.add(('begin', p, holder));
        if (beginResult) {
          current.add(p);
        } else {
          failed.add(p);
        }
      }
    }
    for (final stale in current.where((p) => !desired.contains(p)).toList()) {
      scopeEvents.add(('end', stale, holder));
      current.remove(stale);
    }
    return failed;
  }

  @override
  Future<List<String>> refreshActiveScopes() async {
    refreshCalls++;
    return const <String>[];
  }

  @override
  Future<bool> forceRefreshScope(String path) async {
    forceRefreshCalls.add(path);
    return forceRefreshResult;
  }

  @override
  Future<String?> getDirectoryDisplayName(String path) async => null;

  @override
  Future<List<String>> drainPendingOpenedFiles() async => const <String>[];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AppleScopedFileAccessBackend', () {
    late _FakeAppleHostApi hostApi;
    late AppleScopedFileAccessBackend backend;

    setUp(() {
      hostApi = _FakeAppleHostApi();
      backend = AppleScopedFileAccessBackend(
        hostApi: hostApi,
        isIOSOverride: true,
      );
    });

    test('pickDirectory maps denied vs cancelled vs picked', () async {
      hostApi.nextDirectoryResult = AppleDirectoryPickResult(denied: true);
      expect((await backend.pickDirectory()).accessDenied, isTrue);

      hostApi.nextDirectoryResult = AppleDirectoryPickResult();
      expect((await backend.pickDirectory()).isCancelled, isTrue);

      hostApi.nextDirectoryResult = AppleDirectoryPickResult(
        path: '/private/var/mobile/Music/',
      );
      final picked = await backend.pickDirectory();
      expect(picked.hasPath, isTrue);
      expect(picked.path, '/var/mobile/Music');
    });

    test('hold deduplicates leases and holdExclusive releases stale paths', () async {
      final l1 = await backend.hold(
        '/music/a',
        holder: ScopedAccessHolder.playback,
      );
      final l2 = await backend.hold(
        '/music/a',
        holder: ScopedAccessHolder.playback,
      );
      expect(l1.granted, isTrue);
      expect(l2.granted, isTrue);
      expect(hostApi.scopeEvents.where((e) => e.$1 == 'begin').length, 1);

      await backend.holdExclusive(
        '/music/b',
        holder: ScopedAccessHolder.playback,
      );
      expect(backend.heldPaths(holder: ScopedAccessHolder.playback), {'/music/b'});
      expect(
        hostApi.scopeEvents,
        contains(('end', '/music/a', ScopedAccessHolder.playback.id)),
      );
    });

    test('withReadAccess normalizes /private/var and balances begin/end', () async {
      final result = await backend.withReadAccess(
        '/private/var/mobile/song.flac',
        (target) async {
          expect(target, '/var/mobile/song.flac');
          return 42;
        },
      );
      expect(result, 42);
      expect(hostApi.scopeEvents, [
        ('begin', '/var/mobile/song.flac', ScopedAccessHolder.reader.id),
        ('end', '/var/mobile/song.flac', ScopedAccessHolder.reader.id),
      ]);
    });

    test('syncGrants reports migrated bookmark paths', () async {
      hostApi.persistentPaths.add('/old/container/Music');
      hostApi.bookmarkResolutions['/old/container/Music'] =
          '/new/container/Music';
      final migrated = await backend.syncGrants();
      expect(migrated, {'/old/container/Music': '/new/container/Music'});
    });

    test('syncHeldPaths reconciles active holds for a holder', () async {
      await backend.hold('/music/a', holder: ScopedAccessHolder.scanner);
      await backend.hold('/music/b', holder: ScopedAccessHolder.scanner);

      final failed = await backend.syncHeldPaths(
        const ['/music/b', '/music/c'],
        holder: ScopedAccessHolder.scanner,
      );

      expect(failed, isEmpty);
      expect(
        backend.heldPaths(holder: ScopedAccessHolder.scanner),
        {'/music/b', '/music/c'},
      );
      expect(
        hostApi.scopeEvents,
        contains(('end', '/music/a', ScopedAccessHolder.scanner.id)),
      );
      expect(
        hostApi.scopeEvents,
        contains(('begin', '/music/c', ScopedAccessHolder.scanner.id)),
      );
    });

    test('virtual URIs are no-op in hold, holdExclusive, registerPersistentGrant, and withReadAccess', () async {
      await backend.hold('/music/a', holder: ScopedAccessHolder.playback);
      hostApi.scopeEvents.clear();

      final reg = await backend.registerPersistentGrant('https://example.com/a.mp3');
      expect(reg, isTrue);

      final lease = await backend.hold(
        'ipod-library://item/item.mp3?id=1',
        holder: ScopedAccessHolder.playback,
      );
      expect(lease.granted, isTrue);

      final read = await backend.withReadAccess(
        'subsonic://server/track/1',
        (target) async => target,
      );
      expect(read, 'subsonic://server/track/1');
      expect(hostApi.scopeEvents, isEmpty);

      // holdExclusive with a remote URL releases previous local playback holds.
      await backend.holdExclusive(
        'https://example.com/stream.flac',
        holder: ScopedAccessHolder.playback,
      );
      expect(backend.heldPaths(holder: ScopedAccessHolder.playback), isEmpty);
      expect(
        hostApi.scopeEvents,
        contains(('end', '/music/a', ScopedAccessHolder.playback.id)),
      );
    });

    test('streamEntries uses transient reader holder and never revokes scanner lease', () async {
      final tempDir = await Directory.systemTemp.createTemp('sfa_stream_');
      try {
        await File('${tempDir.path}/a.flac').writeAsBytes(const [1, 2, 3]);
        await backend.hold(tempDir.path, holder: ScopedAccessHolder.scanner);

        final entries = await backend.streamEntries(tempDir.path).toList();
        expect(entries.length, 1);
        expect(backend.isHeld(tempDir.path, holder: ScopedAccessHolder.scanner), isTrue);
        expect(
          hostApi.activeByHolder[ScopedAccessHolder.scanner.id],
          contains(AppleScopedFileAccessBackend.normalizeApplePath(tempDir.path)),
        );
        expect(
          hostApi.scopeEvents.where((e) => e.$1 == 'end' && e.$3 == ScopedAccessHolder.scanner.id),
          isEmpty,
        );
        expect(
          hostApi.scopeEvents,
          containsAllInOrder([
            ('begin', AppleScopedFileAccessBackend.normalizeApplePath(tempDir.path), ScopedAccessHolder.reader.id),
            ('end', AppleScopedFileAccessBackend.normalizeApplePath(tempDir.path), ScopedAccessHolder.reader.id),
          ]),
        );
      } finally {
        await tempDir.delete(recursive: true);
      }
    });

    test('out-of-order concurrent holdExclusive with stale generation never drops newer track', () async {
      hostApi.syncDelay = const Duration(milliseconds: 20);
      final staleFuture = backend.holdExclusive(
        '/music/old.flac',
        holder: ScopedAccessHolder.playback,
        generation: 1,
      );
      final newerFuture = backend.holdExclusive(
        '/music/new.flac',
        holder: ScopedAccessHolder.playback,
        generation: 2,
      );
      await Future.wait([staleFuture, newerFuture]);

      // Even if a stale generation=1 arrives late, it must not clobber generation=2.
      await backend.holdExclusive(
        '/music/very_old.flac',
        holder: ScopedAccessHolder.playback,
        generation: 1,
      );

      expect(
        backend.heldPaths(holder: ScopedAccessHolder.playback),
        {'/music/new.flac'},
      );
      expect(
        hostApi.activeByHolder[ScopedAccessHolder.playback.id],
        {'/music/new.flac'},
      );
    });

    test('withWritableFile requests write access on target file (and parent dir for atomic)', () async {
      final tempDir = await Directory.systemTemp.createTemp('sfa_writable_');
      const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, (call) async {
        if (call.method == 'getTemporaryDirectory') {
          return tempDir.path;
        }
        return null;
      });
      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, null);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      final singleTarget = '${tempDir.path}/single.flac';
      await backend.withWritableFile(
        singleTarget,
        (writable) async => writable,
        mode: WriteMode.directOrStage,
      );
      final normSingle = AppleScopedFileAccessBackend.normalizeApplePath(singleTarget);
      final normTempDir = AppleScopedFileAccessBackend.normalizeApplePath(tempDir.path);
      expect(
        hostApi.scopeEvents,
        containsAllInOrder([
          ('begin', normSingle, ScopedAccessHolder.writer.id),
          ('begin', normTempDir, ScopedAccessHolder.writer.id),
          ('end', normSingle, ScopedAccessHolder.writer.id),
          ('end', normTempDir, ScopedAccessHolder.writer.id),
        ]),
      );

      hostApi.scopeEvents.clear();
      final subDir = Directory('${tempDir.path}/folder');
      await subDir.create(recursive: true);
      final atomicTarget = '${subDir.path}/atomic.flac';
      await backend.withWritableFile(
        atomicTarget,
        (writable) async {
          await File(writable).writeAsBytes(const [1, 2, 3]);
          return writable;
        },
        mode: WriteMode.atomic,
      );
      final normAtomic = AppleScopedFileAccessBackend.normalizeApplePath(atomicTarget);
      final normParent = AppleScopedFileAccessBackend.normalizeApplePath(subDir.path);
      expect(
        hostApi.scopeEvents,
        containsAll([
          ('begin', normAtomic, ScopedAccessHolder.writer.id),
          ('begin', normParent, ScopedAccessHolder.writer.id),
          ('end', normAtomic, ScopedAccessHolder.writer.id),
          ('end', normParent, ScopedAccessHolder.writer.id),
        ]),
      );
      expect(await File(atomicTarget).readAsBytes(), const [1, 2, 3]);
    });

    test('refreshActiveScopes and forceRefreshScope delegate to hostApi', () async {
      await backend.refreshActiveScopes();
      expect(hostApi.refreshCalls, 1);

      final ok = await backend.forceRefreshScope('/private/var/mobile/song.flac');
      expect(ok, isTrue);
      expect(hostApi.forceRefreshCalls, ['/var/mobile/song.flac']);
    });

    test('fileExists(refreshOnMiss: true) refreshes scope on miss and skips when false', () async {
      final missing = '/private/var/mobile/nonexistent_song.flac';
      expect(await backend.fileExists(missing), isFalse);
      expect(hostApi.forceRefreshCalls, isEmpty);

      expect(await backend.fileExists(missing, refreshOnMiss: true), isFalse);
      expect(hostApi.forceRefreshCalls, ['/var/mobile/nonexistent_song.flac']);
    });
  });
}
