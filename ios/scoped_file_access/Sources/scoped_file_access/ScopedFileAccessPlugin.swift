import Flutter
import UIKit

public class ScopedFileAccessPlugin: NSObject, FlutterPlugin, ScopedFileAccessPluginApi {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = ScopedFileAccessPlugin()
    ScopedFileAccessPluginApiSetup.setUp(binaryMessenger: registrar.messenger(), api: instance)
  }

  public func getPlatformVersion() throws -> String {
    return "iOS " + UIDevice.current.systemVersion
  }
}
