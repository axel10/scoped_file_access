import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:scoped_file_access/scoped_file_access.dart';
import 'package:scoped_file_access/testing.dart';

class _FakeLeaseBackend extends DesktopScopedFileAccessBackend {
  final Set<String> failSyncPaths = <String>{};
  final Set<String> failHoldPaths = <String>{};
  final List<String> refreshedPaths = <String>[];
  final List<(ScopedAccessHolder, List<String>, int?)> syncCalls =
      <(ScopedAccessHolder, List<String>, int?)>[];
  final List<(ScopedAccessHolder, int?)> releaseHolderCalls =
      <(ScopedAccessHolder, int?)>[];
  final Map<ScopedAccessHolder, Set<String>> heldByHolder =
      <ScopedAccessHolder, Set<String>>{};
  bool refreshSucceeds = true;
  bool clearFailureOnRefresh = true;
  Completer<void>? syncGate;

  @override
  bool isHeld(String path, {required ScopedAccessHolder holder}) =>
      heldByHolder[holder]?.contains(path) ?? false;

  @override
  Set<String> heldPaths({required ScopedAccessHolder holder}) =>
      Set<String>.from(heldByHolder[holder] ?? const <String>{});

  @override
  Future<ScopedAccessLease> hold(
    String path, {
    required ScopedAccessHolder holder,
  }) async {
    final granted = !failHoldPaths.contains(path);
    if (granted) {
      heldByHolder.putIfAbsent(holder, () => <String>{}).add(path);
    }
    return ScopedAccessLease(path: path, holder: holder, granted: granted);
  }

  @override
  Future<ScopedAccessLease> holdExclusive(
    String path, {
    required ScopedAccessHolder holder,
    int? generation,
  }) async {
    final failed = await syncHeldPaths(
      <String>[path],
      holder: holder,
      generation: generation,
    );
    return ScopedAccessLease(
      path: path,
      holder: holder,
      granted: !failed.contains(path),
    );
  }

  @override
  Future<Set<String>> syncHeldPaths(
    Iterable<String> desiredPaths, {
    required ScopedAccessHolder holder,
    int? generation,
  }) async {
    final desired = desiredPaths.toList(growable: false);
    syncCalls.add((holder, desired, generation));
    if (syncGate != null) {
      await syncGate!.future;
    }
    final failed = desired.where(failSyncPaths.contains).toSet();
    final current = heldByHolder.putIfAbsent(holder, () => <String>{});
    current
      ..clear()
      ..addAll(desired.where((p) => !failed.contains(p)));
    return failed;
  }

  @override
  Future<bool> forceRefreshScope(String path) async {
    refreshedPaths.add(path);
    if (refreshSucceeds && clearFailureOnRefresh) {
      failSyncPaths.remove(path);
      failHoldPaths.remove(path);
    }
    return refreshSucceeds;
  }

  @override
  Future<void> release(
    String path, {
    required ScopedAccessHolder holder,
  }) async {
    heldByHolder[holder]?.remove(path);
  }

  @override
  Future<void> releaseHolder(
    ScopedAccessHolder holder, {
    int? generation,
  }) async {
    releaseHolderCalls.add((holder, generation));
    heldByHolder.remove(holder);
  }
}

void main() {
  late _FakeLeaseBackend backend;
  late ScopedAccessClient client;

  setUp(() {
    backend = _FakeLeaseBackend();
    client = ScopedAccessClient(
      holder: ScopedAccessHolder.playback,
      backend: backend,
    );
  });

  test('beginEpoch invalidates previous epochs and guards async work', () async {
    final epoch1 = client.beginEpoch();
    expect(epoch1.isCurrent, isTrue);

    final completer = Completer<String>();
    final guardedFuture = epoch1.guard(() => completer.future);

    final epoch2 = client.beginEpoch();
    expect(epoch1.isCurrent, isFalse);
    expect(epoch2.isCurrent, isTrue);

    completer.complete('stale');
    expect(await guardedFuture, isNull);

    final fresh = await epoch2.guard(() async => 'fresh');
    expect(fresh, 'fresh');
  });

  test('sync refreshes failed paths and retries once when refreshOnFailure is true', () async {
    backend.failSyncPaths.add('/music/a.flac');

    final failed = await client.sync(<String>['/music/a.flac', '/music/b.flac']);
    expect(failed, isEmpty);
    expect(backend.refreshedPaths, ['/music/a.flac']);
    expect(backend.syncCalls, hasLength(2));
    expect(client.heldPaths(), {'/music/a.flac', '/music/b.flac'});
  });

  test('holdExclusive refreshes and retries when initial hold fails', () async {
    backend.failSyncPaths.add('/music/track.flac');

    final lease = await client.holdExclusive('/music/track.flac');
    expect(lease.granted, isTrue);
    expect(backend.refreshedPaths, ['/music/track.flac']);
    expect(client.isHeld('/music/track.flac'), isTrue);
  });

  test('releaseAll advances generation and releases holder', () async {
    final epoch = client.beginEpoch();
    await client.releaseAll();

    expect(epoch.isCurrent, isFalse);
    expect(backend.releaseHolderCalls, [
      (ScopedAccessHolder.playback, client.currentGeneration),
    ]);
  });

  test('superseded epoch skips retry after syncGate completes', () async {
    backend.failSyncPaths.add('/music/slow.flac');
    backend.syncGate = Completer<void>();

    final epoch1 = client.beginEpoch();
    final future = client.sync(<String>['/music/slow.flac'], epoch: epoch1);

    final epoch2 = client.beginEpoch();
    expect(epoch2.isCurrent, isTrue);

    backend.syncGate!.complete();
    final failed = await future;
    expect(failed, {'/music/slow.flac'});
    expect(backend.refreshedPaths, isEmpty);
  });
}
