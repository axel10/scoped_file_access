import 'package:path/path.dart' as p;

/// Classification of an Apple (iOS / macOS) file or directory path.
enum ApplePathKind {
  internalDocuments,
  internalLibrary,
  fileProviderStorage,
  externalAppContainer,
  externalFilesystem,
  nonFileUri,
}

/// Centralized resolver for Apple (iOS / macOS) sandbox path classification,
/// normalization, and historical container UUID migration.
class AppleSandboxPathResolver {
  AppleSandboxPathResolver._();

  static String? _currentDocDir;
  static String? _currentLibDir;
  static String? _currentSandboxRoot;

  static final Set<String> _externalRoots = <String>{};
  static final Set<String> _historicalSandboxUuids = <String>{};
  static final Map<String, String> _resolutionCache = <String, String>{};
  static const int _maxCacheSize = 10000;

  static final RegExp _iosThumbRegex = RegExp(
    r'^(?:thumbnails/|.*/Library(?:/Application Support)?/thumbnails/)(.+)$',
  );

  static final RegExp _appContainerRegex = RegExp(
    r'^((?:.*(?:/private)?/var/mobile|.*/CoreSimulator/Devices/[^/]+/data)?/Containers/Data/Application/[^/]+)/(Documents|Library(?:/Application Support)?)(?:/(.*))?$',
  );

  static void configure({
    String? docDir,
    String? libDir,
    Iterable<String>? externalRoots,
    Iterable<String>? historicalSandboxUuids,
  }) {
    _resolutionCache.clear();
    if (docDir != null && docDir.isNotEmpty) {
      _currentDocDir = normalize(docDir);
      _currentSandboxRoot = normalize(p.dirname(_currentDocDir!));
    }
    if (libDir != null && libDir.isNotEmpty) {
      _currentLibDir = normalize(libDir);
    }
    if (externalRoots != null) {
      _externalRoots
        ..clear()
        ..addAll(externalRoots.map(normalize).where((r) => r.isNotEmpty));
    }
    if (historicalSandboxUuids != null) {
      _historicalSandboxUuids
        ..clear()
        ..addAll(
          historicalSandboxUuids.map((u) => u.trim()).where((u) => u.isNotEmpty),
        );
    }
  }

  static void addHistoricalSandboxUuids(Iterable<String> uuids) {
    _resolutionCache.clear();
    _historicalSandboxUuids.addAll(
      uuids.map((u) => u.trim()).where((u) => u.isNotEmpty),
    );
  }

  static void resetForTest() {
    _currentDocDir = null;
    _currentLibDir = null;
    _currentSandboxRoot = null;
    _externalRoots.clear();
    _historicalSandboxUuids.clear();
    _resolutionCache.clear();
  }

  static Set<String> get historicalSandboxUuids =>
      Set.unmodifiable(_historicalSandboxUuids);
  static String? get currentDocDir => _currentDocDir;
  static String? get currentLibDir => _currentLibDir;
  static String? get currentSandboxRoot => _currentSandboxRoot;

  static String normalize(String path) {
    if (path.isEmpty) return path;
    var trimmed = path.trim();
    if (trimmed.startsWith('file://')) {
      try {
        trimmed = Uri.parse(trimmed).toFilePath();
      } catch (_) {}
    }
    if (trimmed.contains('://')) {
      return trimmed;
    }
    var normalized = p.normalize(trimmed);
    if (normalized.length > 1 && normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  static String _canonicalForCompare(String path) {
    final norm = normalize(path);
    if (norm.startsWith('/private/var/')) {
      return norm.substring('/private'.length);
    }
    return norm;
  }

  static bool _isWithinDir(String path, String dir) {
    final pCanon = _canonicalForCompare(path);
    final dCanon = _canonicalForCompare(dir);
    return pCanon == dCanon || pCanon.startsWith('$dCanon/');
  }

  static bool isWithinExternalRoots(String path) {
    if (path.isEmpty || _externalRoots.isEmpty) return false;
    final norm = _canonicalForCompare(path);
    for (final root in _externalRoots) {
      final rootCanon = _canonicalForCompare(root);
      if (norm == rootCanon || norm.startsWith('$rootCanon/')) {
        return true;
      }
    }
    return false;
  }

  static ApplePathKind classify(String rawPath) {
    if (rawPath.isEmpty) return ApplePathKind.externalFilesystem;
    if (rawPath.contains('://')) {
      return ApplePathKind.nonFileUri;
    }
    final path = normalize(rawPath);

    if (path.contains('/Containers/Shared/AppGroup/') &&
        path.contains('/File Provider Storage')) {
      return ApplePathKind.fileProviderStorage;
    }

    if (!isWithinExternalRoots(path) && _iosThumbRegex.hasMatch(path)) {
      return ApplePathKind.internalLibrary;
    }

    final doc = _currentDocDir;
    final lib = _currentLibDir;
    if (doc != null && _isWithinDir(path, doc)) {
      return ApplePathKind.internalDocuments;
    }
    if (lib != null && _isWithinDir(path, lib)) {
      return ApplePathKind.internalLibrary;
    }

    if (path == 'Documents' || path.startsWith('Documents/')) {
      return ApplePathKind.internalDocuments;
    }

    final match = _appContainerRegex.firstMatch(path);
    if (match != null) {
      final containerRoot = normalize(match.group(1)!);
      final currentRoot = _currentSandboxRoot;
      final containerUuid = p.basename(containerRoot);

      if (currentRoot != null &&
          (_canonicalForCompare(containerRoot) ==
                  _canonicalForCompare(currentRoot) ||
              containerUuid == p.basename(currentRoot))) {
        final type = match.group(2);
        return type == 'Documents'
            ? ApplePathKind.internalDocuments
            : ApplePathKind.internalLibrary;
      }

      if (_historicalSandboxUuids.contains(containerUuid)) {
        final type = match.group(2);
        return type == 'Documents'
            ? ApplePathKind.internalDocuments
            : ApplePathKind.internalLibrary;
      }

      if (isWithinExternalRoots(path)) {
        return ApplePathKind.externalAppContainer;
      }

      return ApplePathKind.externalAppContainer;
    }

    return ApplePathKind.externalFilesystem;
  }

  static bool isSandboxInternalPath(String path) {
    final kind = classify(path);
    return kind == ApplePathKind.internalDocuments ||
        kind == ApplePathKind.internalLibrary;
  }

  static String resolveSandboxPath(String path) {
    if (path.isEmpty) return path;

    final cached = _resolutionCache[path];
    if (cached != null) return cached;

    final trimmed = normalize(path);

    if (trimmed.contains('://')) {
      _putCache(path, trimmed);
      return trimmed;
    }

    final kind = classify(trimmed);

    if (kind == ApplePathKind.fileProviderStorage ||
        kind == ApplePathKind.externalAppContainer ||
        kind == ApplePathKind.externalFilesystem ||
        kind == ApplePathKind.nonFileUri) {
      _putCache(path, trimmed);
      return trimmed;
    }

    var result = trimmed;
    final docDir = _currentDocDir;
    final libDir = _currentLibDir;

    if (libDir != null && libDir.isNotEmpty) {
      final thumbMatch = _iosThumbRegex.firstMatch(trimmed);
      if (thumbMatch != null) {
        result = p.join(libDir, 'thumbnails', thumbMatch.group(1)!);
        _putCache(path, result);
        return result;
      }
    }

    if (trimmed == 'Documents' || trimmed.startsWith('Documents/')) {
      if (docDir != null && docDir.isNotEmpty) {
        final subPath = trimmed == 'Documents'
            ? ''
            : trimmed.substring('Documents/'.length);
        result = subPath.isEmpty ? docDir : p.join(docDir, subPath);
        _putCache(path, result);
        return result;
      }
    }

    final match = _appContainerRegex.firstMatch(trimmed);
    if (match != null) {
      final type = match.group(2);
      final subPath = match.group(3);

      if (type == 'Documents') {
        if (docDir != null && docDir.isNotEmpty) {
          result = (subPath == null || subPath.isEmpty)
              ? docDir
              : p.join(docDir, subPath);
        }
      } else {
        if (libDir != null && libDir.isNotEmpty) {
          result = (subPath == null || subPath.isEmpty)
              ? libDir
              : p.join(libDir, subPath);
        }
      }
    }

    _putCache(path, result);
    return result;
  }

  static void _putCache(String path, String result) {
    if (_resolutionCache.length > _maxCacheSize) {
      _resolutionCache.clear();
    }
    _resolutionCache[path] = result;
  }
}
