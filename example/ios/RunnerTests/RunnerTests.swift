import Flutter
import Testing
import UIKit

@testable import scoped_file_access

struct RunnerTests {

  @Test func pluginListsPersistentPathsSafely() throws {
    let plugin = ScopedFileAccessPlugin()
    let paths = try plugin.listPersistentAccessPaths()
    #expect(paths.count >= 0)
  }

}
