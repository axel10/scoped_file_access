#ifndef FLUTTER_PLUGIN_SCOPED_FILE_ACCESS_PLUGIN_H_
#define FLUTTER_PLUGIN_SCOPED_FILE_ACCESS_PLUGIN_H_

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>

#include <memory>

#include "messages.g.h"

namespace scoped_file_access {

class ScopedFileAccessPlugin : public flutter::Plugin, public ScopedFileAccessPluginApi {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows *registrar);

  ScopedFileAccessPlugin();

  virtual ~ScopedFileAccessPlugin();

  // Disallow copy and assign.
  ScopedFileAccessPlugin(const ScopedFileAccessPlugin&) = delete;
  ScopedFileAccessPlugin& operator=(const ScopedFileAccessPlugin&) = delete;

  ErrorOr<std::string> GetPlatformVersion() override;
};

}  // namespace scoped_file_access

#endif  // FLUTTER_PLUGIN_SCOPED_FILE_ACCESS_PLUGIN_H_
