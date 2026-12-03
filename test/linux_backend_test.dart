import 'package:flutter_test/flutter_test.dart';
import 'package:linux_directory_access/linux_directory_access.dart';
import 'package:linux_directory_access/linux_directory_access_platform_interface.dart';
import 'package:scoped_file_access/scoped_file_access.dart';

class _InMemoryGrantStorage implements GrantKeyValueStorage {
  final Map<String, String> data = <String, String>{};

  @override
  Future<String?> getString(String key) async => data[key];

  @override
  Future<void> setString(String key, String value) async {
    data[key] = value;
  }
}

class _FakeLinuxDirectoryAccess extends LinuxDirectoryAccess {
  bool flatpak = true;
  DirectoryAccessGrant? nextPick;
  final Map<String, DirectoryAccessGrant> restoreResults = {};
  final List<String> revokedIds = [];

  @override
  Future<bool> get isFlatpak async => flatpak;

  @override
  Future<DirectoryAccessGrant?> pickDirectory() async => nextPick;

  @override
  Future<DirectoryAccessGrant?> restoreDirectory(String documentId) async =>
      restoreResults[documentId];

  @override
  Future<bool> revokeDirectory(String documentId) async {
    revokedIds.add(documentId);
    return true;
  }
}

void main() {
  group('LinuxScopedFileAccessBackend', () {
    late _FakeLinuxDirectoryAccess portal;
    late _InMemoryGrantStorage storage;
    late LinuxScopedFileAccessBackend backend;

    setUp(() {
      portal = _FakeLinuxDirectoryAccess();
      storage = _InMemoryGrantStorage();
      backend = LinuxScopedFileAccessBackend(
        portalAccess: portal,
        storage: storage,
      );
    });

    test('persists documentId on pick, restores migrated path, and revokes', () async {
      portal.nextPick = const DirectoryAccessGrant(
        path: '/run/user/1000/doc/abc123/Music',
        documentId: 'abc123',
      );
      final picked = await backend.pickDirectory();
      expect(picked.path, '/run/user/1000/doc/abc123/Music');
      expect(
        await backend.hasPersistentGrant('/run/user/1000/doc/abc123/Music/a.flac'),
        isTrue,
      );

      // Simulate Flatpak restart migrating mount path for the same documentId.
      portal.restoreResults['abc123'] = const DirectoryAccessGrant(
        path: '/run/user/1000/doc/xyz999/Music',
        documentId: 'abc123',
      );
      final freshBackend = LinuxScopedFileAccessBackend(
        portalAccess: portal,
        storage: storage,
      );
      final migrated = await freshBackend.restoreAllGrants();
      expect(migrated, {
        '/run/user/1000/doc/abc123/Music': '/run/user/1000/doc/xyz999/Music',
      });

      await freshBackend.revokeGrant('/run/user/1000/doc/xyz999/Music');
      expect(portal.revokedIds, ['abc123']);
      expect(await freshBackend.listGrantedRoots(), isEmpty);
    });
  });
}
