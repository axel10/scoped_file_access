import 'package:flutter_test/flutter_test.dart';
import 'package:scoped_file_access/scoped_file_access.dart';
import 'package:scoped_file_access/scoped_file_access_pigeon.dart';
import 'package:scoped_file_access/scoped_file_access_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class MockScopedFileAccessPlatform
    with MockPlatformInterfaceMixin
    implements ScopedFileAccessPlatform {
  @override
  Future<String?> getPlatformVersion() => Future.value('42');
}

void main() {
  final initialPlatform = ScopedFileAccessPlatform.instance;

  test('PigeonScopedFileAccess is the default instance', () {
    expect(initialPlatform, isInstanceOf<PigeonScopedFileAccess>());
  });

  test('getPlatformVersion', () async {
    ScopedFileAccess scopedFileAccessPlugin = ScopedFileAccess();
    MockScopedFileAccessPlatform fakePlatform = MockScopedFileAccessPlatform();
    ScopedFileAccessPlatform.instance = fakePlatform;

    expect(await scopedFileAccessPlugin.getPlatformVersion(), '42');
  });
}
