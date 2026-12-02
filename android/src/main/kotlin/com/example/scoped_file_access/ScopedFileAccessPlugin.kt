package com.example.scoped_file_access

import io.flutter.embedding.engine.plugins.FlutterPlugin

/** ScopedFileAccessPlugin */
class ScopedFileAccessPlugin :
    FlutterPlugin,
    ScopedFileAccessPluginApi {
    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        ScopedFileAccessPluginApi.setUp(flutterPluginBinding.binaryMessenger, this)
    }

    override fun getPlatformVersion(): String = "Android ${android.os.Build.VERSION.RELEASE}"

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        ScopedFileAccessPluginApi.setUp(binding.binaryMessenger, null)
    }
}
