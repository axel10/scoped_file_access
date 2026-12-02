import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'scoped_file_access_pigeon.dart';

abstract class ScopedFileAccessPlatform extends PlatformInterface {
  /// Constructs a ScopedFileAccessPlatform.
  ScopedFileAccessPlatform() : super(token: _token);

  static final Object _token = Object();

  static ScopedFileAccessPlatform _instance = PigeonScopedFileAccess();

  /// The instance of [ScopedFileAccessPlatform] to use.
  ///
  /// Defaults to [PigeonScopedFileAccess].
  static ScopedFileAccessPlatform get instance => _instance;

  /// Platform-specific implementations should set this with their own
  /// platform-specific class that extends [ScopedFileAccessPlatform] when
  /// they register themselves.
  static set instance(ScopedFileAccessPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  Future<String?> getPlatformVersion() {
    throw UnimplementedError('platformVersion() has not been implemented.');
  }
}
