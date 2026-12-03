import 'dart:convert';

import 'package:linux_directory_access/linux_directory_access.dart';
import 'package:path/path.dart' as p;

import '../models/access_types.dart';
import '../store/android_saf_grant_store.dart';
import 'desktop_backend.dart';

/// Linux backend extending [DesktopScopedFileAccessBackend] with Flatpak
/// XDG Portal persistent directory grants (`linux_directory_access`).
class LinuxScopedFileAccessBackend extends DesktopScopedFileAccessBackend {
  LinuxScopedFileAccessBackend({
    LinuxDirectoryAccess? portalAccess,
    GrantKeyValueStorage? storage,
  }) : _portalAccess = portalAccess ?? LinuxDirectoryAccess(),
       _storage = storage ?? const SharedPreferencesGrantStorage();

  static const String _prefKey = 'linux_portal_document_ids';

  final LinuxDirectoryAccess _portalAccess;
  final GrantKeyValueStorage _storage;

  /// Linux 的持久访问靠 XDG Portal 的 documentId 恢复，虽然不涉及
  /// security-scoped 租约，但与 Apple 一样需要启动时做一次恢复动作。
  @override
  bool get supportsPersistentGrants => true;

  bool? _isFlatpakCached;
  Map<String, String>? _documentIds;

  Future<bool> _isFlatpak() async {
    return _isFlatpakCached ??= await _portalAccess.isFlatpak;
  }

  Future<Map<String, String>> _loadDocumentIds() async {
    if (_documentIds != null) return _documentIds!;
    final loaded = <String, String>{};
    try {
      final raw = await _storage.getString(_prefKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            loaded[_normalize(entry.key.toString())] = entry.value.toString();
          }
        }
      }
    } catch (_) {}
    return _documentIds = loaded;
  }

  Future<void> _saveDocumentIds() async {
    final map = _documentIds;
    if (map == null) return;
    await _storage.setString(_prefKey, jsonEncode(map));
  }

  static String _normalize(String path) => p.normalize(path.trim());

  @override
  Future<DirectoryPickResult> pickDirectory({String? initialDir}) async {
    if (await _isFlatpak()) {
      final grant = await _portalAccess.pickDirectory();
      if (grant == null || grant.path.isEmpty) {
        return const DirectoryPickResult.cancelled();
      }
      final normalized = _normalize(grant.path);
      if (grant.documentId != null && grant.documentId!.isNotEmpty) {
        final map = await _loadDocumentIds();
        map[normalized] = grant.documentId!;
        await _saveDocumentIds();
      }
      return DirectoryPickResult.picked(normalized);
    }
    return super.pickDirectory(initialDir: initialDir);
  }

  @override
  Future<Map<String, String>> restoreAllGrants() async {
    if (!await _isFlatpak()) return const <String, String>{};

    final map = await _loadDocumentIds();
    if (map.isEmpty) return const <String, String>{};

    final migrated = <String, String>{};
    final updated = <String, String>{};

    for (final entry in map.entries) {
      final oldPath = entry.key;
      final docId = entry.value;
      try {
        final grant = await _portalAccess.restoreDirectory(docId);
        if (grant == null || grant.path.isEmpty) continue;
        final restoredPath = _normalize(grant.path);
        updated[restoredPath] = docId;
        if (restoredPath != oldPath) {
          migrated[oldPath] = restoredPath;
        }
      } catch (_) {}
    }

    _documentIds = updated;
    await _saveDocumentIds();
    return migrated;
  }

  @override
  Future<bool> hasPersistentGrant(String path) async {
    if (!await _isFlatpak()) return true;
    final map = await _loadDocumentIds();
    final normalized = _normalize(path);
    return map.keys.any(
      (root) => p.equals(root, normalized) || p.isWithin(root, normalized),
    );
  }

  @override
  Future<void> revokeGrant(String path) async {
    if (!await _isFlatpak()) return;
    final map = await _loadDocumentIds();
    final documentId = map.remove(_normalize(path));
    if (documentId != null) {
      await _saveDocumentIds();
      try {
        await _portalAccess.revokeDirectory(documentId);
      } catch (_) {}
    }
  }

  @override
  Future<List<String>> listGrantedRoots() async {
    if (!await _isFlatpak()) return const <String>[];
    final map = await _loadDocumentIds();
    return map.keys.toList(growable: false);
  }
}
