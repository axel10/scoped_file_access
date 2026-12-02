#include "include/scoped_file_access/scoped_file_access_plugin_c_api.h"

#include <flutter/plugin_registrar_windows.h>

#include "scoped_file_access_plugin.h"

void ScopedFileAccessPluginCApiRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  scoped_file_access::ScopedFileAccessPlugin::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
