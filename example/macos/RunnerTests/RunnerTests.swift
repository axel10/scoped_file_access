import Cocoa
import FlutterMacOS
import Testing


@testable import scoped_file_access

// This demonstrates a simple unit test of the Swift portion of this plugin's implementation.
//
// See https://developer.apple.com/xcode/swift-testing/ for more information about using
// Swift Testing.

struct RunnerTests {

  @Test func getPlatformVersionSucceeds() throws {
    let plugin = ScopedFileAccessPlugin()

    let result = try plugin.getPlatformVersion()
    #expect(result == "macOS " + ProcessInfo.processInfo.operatingSystemVersionString)
  }

}
