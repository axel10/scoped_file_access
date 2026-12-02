
import 'scoped_file_access_platform_interface.dart';

class ScopedFileAccess {
  Future<String?> getPlatformVersion() {
    return ScopedFileAccessPlatform.instance.getPlatformVersion();
  }
}
