import 'package:flutter_test/flutter_test.dart';
import 'package:scoped_file_access/scoped_file_access.dart';
import 'package:scoped_file_access/testing.dart';

class _FakeAppleHostApi extends AppleFileAccessHostApi {
  final List<(String op, String path, String holder)> scopeEvents = [];
  final Map<String, String> bookmarkResolutions = {};
  final Set<String> persistentPaths = {};
  AppleDirectoryPickResult nextDirectoryResult = AppleDirectoryPickResult();
  bool beginResult = true;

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
  Future<bool> beginScopedAccess(String path, String holder) async {
    scopeEvents.add(('begin', path, holder));
    return beginResult;
  }

  @override
  Future<void> endScopedAccess(String path, String holder) async {
    scopeEvents.add(('end', path, holder));
  }

  @override
  Future<String?> getDirectoryDisplayName(String path) async => null;

  @override
  Future<List<String>> drainPendingOpenedFiles() async => const <String>[];
}

void main() {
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
  });
}
