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

class AndroidSafFileEntry {
  AndroidSafFileEntry({
    required this.relativePath,
    required this.size,
    required this.lastModifiedMs,
  });

  String relativePath;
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
  bool writeBytesToUri({
    required String uri,
    required Uint8List bytes,
  });

  @async
  bool saveFileFromPathToUri({
    required String uri,
    required String sourcePath,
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
  bool deleteUri(String uri);

  @async
  List<String> listFiles({
    required String treeUri,
    required String relativeSubPath,
    required bool recursive,
    List<String>? extensions,
  });

  @async
  List<AndroidSafFileEntry> listFileEntries({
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

  @async
  String? openReadStream(String uri);

  @async
  Uint8List? readStreamChunk({
    required String streamId,
    required int maxBytes,
  });

  @async
  void closeReadStream(String streamId);

  @async
  bool hasMediaReadPermission();

  /// 申请媒体库读权限，返回最终是否已授权（含用户拒绝/永久拒绝时为 false，
  /// 不抛异常）。SDK 版本阶梯（33+ READ_MEDIA_AUDIO / 以下
  /// READ_EXTERNAL_STORAGE）由 Kotlin 侧决定，Dart 侧不需要知道。
  ///
  /// 注意：Android 13+ 授予的是「媒体库可见性」，不等于文件系统全盘可读，
  /// 拿到 true 也不能绕过 SAF 直接 dart:io 访问外部存储。
  @async
  bool requestMediaReadPermission();

  @async
  Map<String, String?> requestWritePermissions(List<String> urisOrPaths);

  /// 取走「外部应用用 Vynody 打开」的待处理文件路径。
  ///
  /// 插件自己在 `onAttachedToActivity` / `onNewIntent` 里收 intent，解析成可读
  /// 路径后排队，所以调用方不需要（也不应该）自己处理 intent 或 content://。
  @async
  List<String> drainPendingOpenedFiles();
}

/// 新的外部打开文件到达时由原生推给 Dart。
@FlutterApi()
abstract class AndroidOpenedFilesFlutterApi {
  void onOpenedFiles(List<String> paths);
}
