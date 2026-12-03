import 'backends/scoped_file_access_backend.dart';
import 'models/access_types.dart';
import 'scoped_file_access.dart';

/// A stateful, [ScopedAccessHolder]-bound client for managing scoped access
/// leases, generation-based race protection, and scope-refresh retries.
///
/// Using an instance of [ScopedAccessClient] avoids scattering raw generation
/// counters, holder arguments, and `forceRefreshScope` retry loops across
/// callers such as audio engines and library scanners.
class ScopedAccessClient {
  ScopedAccessClient({
    required this.holder,
    ScopedFileAccessBackend? backend,
  }) : _backend = backend;

  /// The holder identity associated with all leases managed by this client.
  final ScopedAccessHolder holder;
  final ScopedFileAccessBackend? _backend;

  int _generation = 0;

  ScopedFileAccessBackend get _resolvedBackend =>
      _backend ?? ScopedFileAccess.backend;

  /// The latest generation number issued by this client.
  int get currentGeneration => _generation;

  /// Starts a new operation epoch, invalidating any previously issued
  /// [ScopedLeaseEpoch] instances.
  ScopedLeaseEpoch beginEpoch() => ScopedLeaseEpoch._(this, ++_generation);

  /// Whether [path] is currently held by [holder].
  bool isHeld(String path) => _resolvedBackend.isHeld(path, holder: holder);

  /// All paths currently held by [holder].
  Set<String> heldPaths() => _resolvedBackend.heldPaths(holder: holder);

  /// Acquires a non-exclusive lease for [path] under [holder].
  ///
  /// When [refreshOnFailure] is true and the initial hold is not granted,
  /// attempts [ScopedFileAccessBackend.forceRefreshScope] once and retries.
  Future<ScopedAccessLease> hold(
    String path, {
    ScopedLeaseEpoch? epoch,
    bool refreshOnFailure = false,
  }) async {
    if (epoch != null && !epoch.isCurrent) {
      return ScopedAccessLease(path: path, holder: holder, granted: false);
    }
    var lease = await _resolvedBackend.hold(path, holder: holder);
    if (refreshOnFailure && !lease.granted && (epoch?.isCurrent ?? true)) {
      final refreshed = await _resolvedBackend.forceRefreshScope(path);
      if (refreshed && (epoch?.isCurrent ?? true)) {
        lease = await _resolvedBackend.hold(path, holder: holder);
      }
    }
    return lease;
  }

  /// Acquires an exclusive lease for [path] under [holder], releasing any other
  /// paths previously held by [holder].
  ///
  /// If [epoch] is omitted, a new epoch is started automatically.
  /// When [refreshOnFailure] is true and the initial hold is not granted,
  /// refreshes the scope once and retries while [epoch] remains current.
  Future<ScopedAccessLease> holdExclusive(
    String path, {
    ScopedLeaseEpoch? epoch,
    bool refreshOnFailure = true,
  }) async {
    final effectiveEpoch = epoch ?? beginEpoch();
    if (!effectiveEpoch.isCurrent) {
      return ScopedAccessLease(path: path, holder: holder, granted: false);
    }
    var lease = await _resolvedBackend.holdExclusive(
      path,
      holder: holder,
      generation: effectiveEpoch.generation,
    );
    if (refreshOnFailure && !lease.granted && effectiveEpoch.isCurrent) {
      final refreshed = await _resolvedBackend.forceRefreshScope(path);
      if (refreshed && effectiveEpoch.isCurrent) {
        lease = await _resolvedBackend.holdExclusive(
          path,
          holder: holder,
          generation: effectiveEpoch.generation,
        );
      }
    }
    return lease;
  }

  /// Synchronizes the active held paths for [holder] to match [desiredPaths].
  ///
  /// Returns the set of paths whose hold still failed. When [refreshOnFailure]
  /// is true, any initially failed paths trigger a scope refresh and one retry
  /// while [epoch] remains current.
  Future<Set<String>> sync(
    Iterable<String> desiredPaths, {
    ScopedLeaseEpoch? epoch,
    bool refreshOnFailure = true,
  }) async {
    final paths = desiredPaths.toList(growable: false);
    final effectiveEpoch = epoch ?? beginEpoch();
    if (!effectiveEpoch.isCurrent) {
      return const <String>{};
    }
    var failed = await _resolvedBackend.syncHeldPaths(
      paths,
      holder: holder,
      generation: effectiveEpoch.generation,
    );
    if (refreshOnFailure && failed.isNotEmpty && effectiveEpoch.isCurrent) {
      for (final failedPath in failed) {
        if (!effectiveEpoch.isCurrent) return failed;
        await _resolvedBackend.forceRefreshScope(failedPath);
      }
      if (!effectiveEpoch.isCurrent) return failed;
      failed = await _resolvedBackend.syncHeldPaths(
        paths,
        holder: holder,
        generation: effectiveEpoch.generation,
      );
    }
    return failed;
  }

  /// Forces a scope refresh for [path] on the underlying backend.
  Future<bool> forceRefreshScope(String path) =>
      _resolvedBackend.forceRefreshScope(path);

  /// Releases the lease for a single [path] under [holder].
  Future<void> release(String path) =>
      _resolvedBackend.release(path, holder: holder);

  /// Advances the generation and releases all paths held by [holder].
  Future<void> releaseAll() async {
    final gen = ++_generation;
    await _resolvedBackend.releaseHolder(holder, generation: gen);
  }
}

/// Generation token issued by [ScopedAccessClient.beginEpoch] to guard async
/// workflows against stale completions.
class ScopedLeaseEpoch {
  ScopedLeaseEpoch._(this._client, this.generation);

  final ScopedAccessClient _client;

  /// Monotonic generation number associated with this epoch.
  final int generation;

  /// True while no newer epoch or [ScopedAccessClient.releaseAll] has started.
  bool get isCurrent => _client._generation == generation;

  /// Runs [action] only if this epoch is still current before and after
  /// awaiting; returns `null` if superseded.
  Future<T?> guard<T>(Future<T> Function() action) async {
    if (!isCurrent) return null;
    final result = await action();
    if (!isCurrent) return null;
    return result;
  }
}
