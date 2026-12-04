import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartPackageName: 'scoped_file_access',
    dartOut: 'lib/src/apple_api.g.dart',
    swiftOut:
        'darwin/scoped_file_access/Sources/scoped_file_access/AppleApi.g.swift',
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

/// Holder identity shared by Dart and Apple native code.
///
/// Pigeon generates the matching Swift enum, so adding or renaming a holder
/// breaks compilation on both sides instead of silently breaking lease
/// accounting. Keep the wire values in sync with [ScopedAccessHolder.id].
enum AppleAccessHolder {
  scanner,
  playback,
  sharing,
  writer,
  reader,
  fallback,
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

  bool beginScopedAccess(String path, AppleAccessHolder holder);

  void endScopedAccess(String path, AppleAccessHolder holder);

  List<String> syncHolderPaths(
    AppleAccessHolder holder,
    List<String> paths,
    int generation,
  );

  List<String> refreshActiveScopes();

  bool forceRefreshScope(String path);

  String? getDirectoryDisplayName(String path);

  List<String> drainPendingOpenedFiles();
}

@FlutterApi()
abstract class AppleOpenedFilesFlutterApi {
  void onOpenedFiles(List<String> paths);
}
