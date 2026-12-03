import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// Persistence abstraction for key-value grant stores (allows in-memory unit tests).
abstract interface class GrantKeyValueStorage {
  Future<String?> getString(String key);
  Future<void> setString(String key, String value);
}

class SharedPreferencesGrantStorage implements GrantKeyValueStorage {
  const SharedPreferencesGrantStorage();

  @override
  Future<String?> getString(String key) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(key);
  }

  @override
  Future<void> setString(String key, String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, value);
  }
}

/// Stores and resolves Android SAF `displayPath -> treeUri` mappings.
///
/// Uses the legacy `'saf_tree_mappings_v1'` preference key so existing users
/// keep their previously granted folders across upgrades.
class AndroidSafGrantStore {
  AndroidSafGrantStore({
    GrantKeyValueStorage? storage,
  }) : _storage = storage ?? const SharedPreferencesGrantStorage();

  static const String prefKey = 'saf_tree_mappings_v1';

  final GrantKeyValueStorage _storage;

  Future<Map<String, String>> getMappings() async {
    try {
      final raw = await _storage.getString(prefKey);
      if (raw == null || raw.isEmpty) return <String, String>{};
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map(
          (key, value) => MapEntry(key.toString(), value.toString()),
        );
      }
    } catch (_) {}
    return <String, String>{};
  }

  Future<void> saveMapping(String displayPath, String treeUri) async {
    final normalizedDisplay = _normalizeForStorage(displayPath);
    if (normalizedDisplay.isEmpty || treeUri.trim().isEmpty) return;
    final current = await getMappings();
    current[normalizedDisplay] = treeUri.trim();
    await _storage.setString(prefKey, jsonEncode(current));
  }

  Future<void> removeMapping(String displayPath) async {
    final current = await getMappings();
    if (current.isEmpty) return;
    final targetNorm = _normalizeForCompare(displayPath);
    current.removeWhere(
      (key, _) => _normalizeForCompare(key) == targetNorm,
    );
    await _storage.setString(prefKey, jsonEncode(current));
  }

  Future<MapEntry<String, String>?> findBestMapping(String filePath) async {
    final mappings = await getMappings();
    return findBestMappingIn(filePath, mappings);
  }

  static MapEntry<String, String>? findBestMappingIn(
    String filePath,
    Map<String, String> mappings,
  ) {
    if (mappings.isEmpty || filePath.trim().isEmpty) return null;
    final normalizedFile = _normalizeForCompare(filePath);

    MapEntry<String, String>? bestMatch;
    var bestLength = -1;

    for (final entry in mappings.entries) {
      final normalizedRoot = _normalizeForCompare(entry.key);
      if (normalizedRoot.isEmpty) continue;
      final matches =
          _posix.equals(normalizedFile, normalizedRoot) ||
          _posix.isWithin(normalizedRoot, normalizedFile);
      if (matches && normalizedRoot.length > bestLength) {
        bestLength = normalizedRoot.length;
        bestMatch = entry;
      }
    }
    return bestMatch;
  }

  /// Returns the relative POSIX path of [targetPath] under [mappingRoot].
  static String relativePath(String mappingRoot, String targetPath) {
    final normRoot = _normalizeForStorage(mappingRoot);
    final normTarget = _normalizeForStorage(targetPath);
    if (_posix.equals(normRoot.toLowerCase(), normTarget.toLowerCase())) {
      return '';
    }
    final rel = _posix.relative(normTarget, from: normRoot);
    return rel == '.' ? '' : rel.replaceAll('\\', '/');
  }

  static String? resolvePhysicalPathToSafUri(
    String physicalPath,
    Map<String, String> mappings,
  ) {
    final match = findBestMappingIn(physicalPath, mappings);
    if (match == null) return null;

    final relative = relativePath(match.key, physicalPath);
    final treeUri = Uri.tryParse(match.value);
    if (treeUri == null ||
        treeUri.pathSegments.length < 2 ||
        treeUri.pathSegments[0] != 'tree') {
      return null;
    }

    final treeId = treeUri.pathSegments[1];
    final childDocumentId = relative.isEmpty ? treeId : '$treeId/$relative';
    final authority = treeUri.authority;
    final encodedTreeId = Uri.encodeComponent(treeId);
    final encodedChildDocId = Uri.encodeComponent(childDocumentId);
    return 'content://$authority/tree/$encodedTreeId/document/$encodedChildDocId';
  }

  static final p.Context _posix = p.Context(style: p.Style.posix);

  static String _normalizeForStorage(String path) {
    final slashFixed = path.trim().replaceAll('\\', '/');
    if (slashFixed.isEmpty) return slashFixed;
    return _posix.normalize(slashFixed);
  }

  static String _normalizeForCompare(String path) {
    return _normalizeForStorage(path).toLowerCase();
  }
}
