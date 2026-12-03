import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartPackageName: 'scoped_file_access',
    dartOut: 'lib/src/apple_api.g.dart',
    swiftOut: [
      'ios/scoped_file_access/Sources/scoped_file_access/AppleApi.g.swift',
      'macos/scoped_file_access/Sources/scoped_file_access/AppleApi.g.swift',
    ],
  ),
)
class AppleDirectoryPickResult {
  AppleDirectoryPickResult({
    this.path,
    this.denied = false,
  });

  String? path;
  bool denied;
}

@HostApi()
abstract class AppleFileAccessHostApi {
  @async
  AppleDirectoryPickResult pickAndAuthorizeDirectory();

  @async
  List<String>? pickAndAuthorizeFiles({
    List<String>? extensions,
    required bool allowMultiple,
  });

  bool registerPersistentAccess(String path);

  void forgetPersistentAccess(String path);

  bool hasPersistentAccess(String path);

  List<String> listPersistentAccessPaths();

  String? resolveBookmarkPath(String path);

  bool beginScopedAccess(String path, String holder);

  void endScopedAccess(String path, String holder);

  String? getDirectoryDisplayName(String path);

  List<String> drainPendingOpenedFiles();
}

@FlutterApi()
abstract class AppleOpenedFilesFlutterApi {
  void onOpenedFiles(List<String> paths);
}
