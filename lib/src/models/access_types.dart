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

/// Standard holder identifiers for scoped access leases (used on Apple
/// platforms to balance `startAccessingSecurityScopedResource` refcounts).
abstract final class ScopedAccessHolder {
  static const String scanner = 'scanner';
  static const String playback = 'playback';
  static const String sharing = 'sharing';

  /// 已不再由业务层使用：转码输出目录的租约现在由 `withWritableFile` 内部的
  /// `_withTransient` 以 [writer] 名义持有。保留常量仅为兼容既有调用方。
  static const String converter = 'converter';

  static const String writer = 'writer';
  static const String reader = 'reader';
  static const String fallback = 'default';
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
  final String holder;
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
