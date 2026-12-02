import 'package:pigeon/pigeon.dart';

// This file is where you define the interface between Dart code and host
// platform code. After editing this file, run
//   dart run pigeon --input pigeon/messages.dart
// to re-generate all of the output files.
//
// If you add new platforms to your plugin, add the corresponding output
// options in the PigeonOptions below.
//
// To learn more about Pigeon, see https://pub.dev/packages/pigeon.

@ConfigurePigeon(
  PigeonOptions(
    dartPackageName: 'scoped_file_access',
    dartOut: 'lib/src/messages.g.dart',
    cppHeaderOut: 'windows/messages.g.h',
    cppSourceOut: 'windows/messages.g.cpp',
    cppOptions: CppOptions(namespace: 'scoped_file_access'),
    gobjectHeaderOut: 'linux/messages.g.h',
    gobjectSourceOut: 'linux/messages.g.cc',
    kotlinOut:
        'android/src/main/kotlin/com/example/scoped_file_access/Messages.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.example.scoped_file_access'),
    swiftOut: [
      'ios/scoped_file_access/Sources/scoped_file_access/Messages.g.swift',
      'macos/scoped_file_access/Sources/scoped_file_access/Messages.g.swift',
    ],
  ),
)
@HostApi()
abstract class ScopedFileAccessPluginApi {
  /// Returns the system version of the host platform.
  String getPlatformVersion();
}
