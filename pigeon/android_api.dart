import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartPackageName: 'scoped_file_access',
    dartOut: 'lib/src/android_api.g.dart',
    kotlinOut:
        'android/src/main/kotlin/com/axel10/scoped_file_access/AndroidApi.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.axel10.scoped_file_access'),
  ),
)
class AndroidSafDirectoryPickResult {
  AndroidSafDirectoryPickResult({
    required this.treeUri,
    required this.displayPath,
  });

  String treeUri;
  String displayPath;
}

class AndroidSafSaveResult {
  AndroidSafSaveResult({
    required this.savedUri,
    required this.displayPath,
  });

  String savedUri;
  String displayPath;
}

class AndroidSafStatResult {
  AndroidSafStatResult({
    required this.exists,
    required this.isDirectory,
    required this.size,
    required this.lastModifiedMs,
  });

  bool exists;
  bool isDirectory;
  int size;
  int lastModifiedMs;
}

@HostApi()
abstract class AndroidSafHostApi {
  @async
  AndroidSafDirectoryPickResult? pickDirectory({String? initialPath});

  @async
  AndroidSafSaveResult saveFileFromPath({
    required String treeUri,
    required String sourcePath,
    required String relativePath,
    required bool overwrite,
  });

  @async
  AndroidSafSaveResult saveBytes({
    required String treeUri,
    required Uint8List bytes,
    required String relativePath,
    required bool overwrite,
  });

  @async
  Uint8List? readBytes({
    required String treeUri,
    required String relativePath,
  });

  @async
  Uint8List? readBytesFromUri(String uri);

  @async
  bool fileExists({
    required String treeUri,
    required String relativePath,
  });

  @async
  bool directoryExists({
    required String treeUri,
    String? relativePath,
  });

  @async
  AndroidSafStatResult? stat({
    required String treeUri,
    required String relativePath,
  });

  @async
  AndroidSafStatResult? statUri(String uri);

  @async
  bool deleteFile({
    required String treeUri,
    required String relativePath,
  });

  @async
  List<String> listFiles({
    required String treeUri,
    required String relativeSubPath,
    required bool recursive,
    List<String>? extensions,
  });

  @async
  int? openFileDescriptor({
    required String uri,
    required String mode,
  });
}
