import 'package:flutter/foundation.dart';

import 'scoped_file_access_platform_interface.dart';
import 'src/messages.g.dart';

/// An implementation of [ScopedFileAccessPlatform] that uses Pigeon, for
/// non-web platforms.
class PigeonScopedFileAccess extends ScopedFileAccessPlatform {
  /// Creates a new plugin implementation instance.
  PigeonScopedFileAccess({@visibleForTesting ScopedFileAccessPluginApi? api})
    : _hostApi = api ?? ScopedFileAccessPluginApi();

  final ScopedFileAccessPluginApi _hostApi;

  @override
  Future<String?> getPlatformVersion() async {
    return _hostApi.getPlatformVersion();
  }
}
