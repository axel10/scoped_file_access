import 'package:flutter_test/flutter_test.dart';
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

void main() {
  group('AndroidSafGrantStore', () {
    late _InMemoryGrantStorage storage;
    late AndroidSafGrantStore store;

    setUp(() {
      storage = _InMemoryGrantStorage();
      store = AndroidSafGrantStore(storage: storage);
    });

    test('matches longest directory boundary without sibling false positive', () async {
      await store.saveMapping(
        '/storage/emulated/0/Music',
        'content://com.android.externalstorage.documents/tree/primary%3AMusic',
      );
      await store.saveMapping(
        '/storage/emulated/0/Music/Lossless',
        'content://com.android.externalstorage.documents/tree/primary%3AMusic%2FLossless',
      );

      // Sibling prefix "/Music2" must NOT match "/Music".
      final sibling = await store.findBestMapping(
        '/storage/emulated/0/Music2/song.flac',
      );
      expect(sibling, isNull);

      // Nested folder picks the longest matching root.
      final nested = await store.findBestMapping(
        '/storage/emulated/0/Music/Lossless/Album/track.flac',
      );
      expect(nested?.key, '/storage/emulated/0/Music/Lossless');

      final rel = AndroidSafGrantStore.relativePath(
        nested!.key,
        '/storage/emulated/0/Music/Lossless/Album/track.flac',
      );
      expect(rel, 'Album/track.flac');
    });

    test('resolves physical path to SAF document content URI', () async {
      await store.saveMapping(
        '/storage/emulated/0/Music',
        'content://com.android.externalstorage.documents/tree/primary%3AMusic',
      );
      final mappings = await store.getMappings();
      final uri = AndroidSafGrantStore.resolvePhysicalPathToSafUri(
        '/storage/emulated/0/Music/Rock/song.mp3',
        mappings,
      );
      expect(
        uri,
        'content://com.android.externalstorage.documents/tree/primary%3AMusic/document/primary%3AMusic%2FRock%2Fsong.mp3',
      );
    });

    test('removeMapping removes case-insensitively', () async {
      await store.saveMapping(
        '/storage/emulated/0/Music',
        'content://tree/1',
      );
      await store.removeMapping('/storage/emulated/0/music/');
      expect(await store.getMappings(), isEmpty);
    });
  });
}
