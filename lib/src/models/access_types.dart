import '../apple_api.g.dart' as apple_api;

/// Result of picking a directory, keeping user cancellation and system access
/// denial distinguishable.
class DirectoryPickResult {
  const DirectoryPickResult._({this.path, this.accessDenied = false});

  const DirectoryPickResult.picked(String path) : this._(path: path);

  const DirectoryPickResult.cancelled() : this._();

  const DirectoryPickResult.denied() : this._(accessDenied: true);

  final String? path;

  /// True when the system returned a folder that the app cannot read.
  final bool accessDenied;

  bool get hasPath => path != null && path!.isNotEmpty;

  bool get isCancelled => !accessDenied && !hasPath;
}

/// Platform-agnostic file metadata returned by `ScopedFileAccess.stat`.
class ScopedFileStat {
  const ScopedFileStat({
    required this.exists,
    required this.isDirectory,
    required this.size,
    this.lastModified,
  });

  final bool exists;
  final bool isDirectory;
  final int size;
  final DateTime? lastModified;
}

/// File entry returned by `ScopedFileAccess.listEntries` with optional
/// pre-fetched metadata so callers do not need a second `stat` pass.
class ScopedFileEntry {
  const ScopedFileEntry({
    required this.path,
    this.size = 0,
    this.lastModified,
  });

  final String path;
  final int size;
  final DateTime? lastModified;
}

/// Strongly-typed native access target returned by `withNativeTarget`.
///
/// Explicitly distinguishes a local filesystem path (safe to pass to `File` or
/// C++ `fopen`) from a virtual/content URI (must be opened via FD or Android
/// `ContentResolver`).
class ScopedNativeTarget {
  const ScopedNativeTarget({
    required this.logicalPath,
    required this.target,
  });

  final String logicalPath;
  final String target;

  bool get isContentUri => target.startsWith('content://');
  bool get isVirtualUri => target.contains('://');
  bool get isLocalFilePath => !isVirtualUri;
  String? get localFilePath => isLocalFilePath ? target : null;
}

/// Write strategy for [ScopedFileAccess.withWritableFile].
enum WriteMode {
  /// Write directly to the target path when the platform allows it; fall back
  /// to staging in a temporary file and committing when direct writes are not
  /// possible (e.g. Android SAF trees).
  directOrStage,

  /// Always write to a staging temporary file and atomically commit on success,
  /// guaranteeing the target never contains a partial file (e.g. downloads).
  atomic,
}

/// Standard holder identifiers for scoped access leases (used on Apple
/// platforms to balance `startAccessingSecurityScopedResource` refcounts).
enum ScopedAccessHolder {
  scanner('scanner'),
  playback('playback'),
  sharing('sharing'),
  writer('writer'),
  reader('reader'),
  fallback('default');

  const ScopedAccessHolder(this.id);

  /// Stable identifier passed across platform channels.
  final String id;

  /// Pigeon-side enum that crosses the Dart/native boundary. The exhaustive
  /// switch makes adding a holder without updating native code a compile error.
  apple_api.AppleAccessHolder get pigeon => switch (this) {
    ScopedAccessHolder.scanner => apple_api.AppleAccessHolder.scanner,
    ScopedAccessHolder.playback => apple_api.AppleAccessHolder.playback,
    ScopedAccessHolder.sharing => apple_api.AppleAccessHolder.sharing,
    ScopedAccessHolder.writer => apple_api.AppleAccessHolder.writer,
    ScopedAccessHolder.reader => apple_api.AppleAccessHolder.reader,
    ScopedAccessHolder.fallback => apple_api.AppleAccessHolder.fallback,
  };

  /// Long-lived holders whose active path sets are reconciled atomically on the
  /// native side via `syncHolderPaths`.
  ///
  /// Exhaustive on purpose: adding a holder must force an explicit decision
  /// here and in Swift's `AppleAccessHolder.isPersistent`. A default of
  /// "transient" on one side and "persistent" on the other silently breaks
  /// the per-holder ledger.
  bool get isPersistent => switch (this) {
    ScopedAccessHolder.scanner => true,
    ScopedAccessHolder.playback => true,
    ScopedAccessHolder.sharing => true,
    ScopedAccessHolder.writer => false,
    ScopedAccessHolder.reader => false,
    ScopedAccessHolder.fallback => false,
  };

  static ScopedAccessHolder fromWire(apple_api.AppleAccessHolder wire) =>
      switch (wire) {
        apple_api.AppleAccessHolder.scanner => ScopedAccessHolder.scanner,
        apple_api.AppleAccessHolder.playback => ScopedAccessHolder.playback,
        apple_api.AppleAccessHolder.sharing => ScopedAccessHolder.sharing,
        apple_api.AppleAccessHolder.writer => ScopedAccessHolder.writer,
        apple_api.AppleAccessHolder.reader => ScopedAccessHolder.reader,
        apple_api.AppleAccessHolder.fallback => ScopedAccessHolder.fallback,
      };

  /// Short-lived reference-counted holders used around individual I/O actions.
  bool get isTransient => !isPersistent;

  @override
  String toString() => id;
}

/// A lease representing an active scoped access hold. Releasing is idempotent.
class ScopedAccessLease {
  ScopedAccessLease({
    required this.path,
    required this.holder,
    required this.granted,
    Future<void> Function()? onRelease,
  }) : _onRelease = onRelease;

  final String path;
  final ScopedAccessHolder holder;
  final bool granted;
  final Future<void> Function()? _onRelease;
  bool _released = false;

  Future<void> release() async {
    if (_released) return;
    _released = true;
    await _onRelease?.call();
  }
}

/// Exception thrown when a scoped file operation fails due to missing
/// permissions or platform I/O errors.
class ScopedFileAccessException implements Exception {
  const ScopedFileAccessException(
    this.message, {
    this.path,
    this.cause,
  });

  final String message;
  final String? path;
  final Object? cause;

  @override
  String toString() => path == null
      ? 'ScopedFileAccessException: $message'
      : 'ScopedFileAccessException($path): $message';
}
