#ifndef FLUTTER_PLUGIN_SCOPED_FILE_ACCESS_PLUGIN_H_
#define FLUTTER_PLUGIN_SCOPED_FILE_ACCESS_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>

G_BEGIN_DECLS

#ifdef FLUTTER_PLUGIN_IMPL
#define FLUTTER_PLUGIN_EXPORT __attribute__((visibility("default")))
#else
#define FLUTTER_PLUGIN_EXPORT
#endif

typedef struct _ScopedFileAccessPlugin ScopedFileAccessPlugin;
typedef struct {
  GObjectClass parent_class;
} ScopedFileAccessPluginClass;

FLUTTER_PLUGIN_EXPORT GType scoped_file_access_plugin_get_type();

FLUTTER_PLUGIN_EXPORT void scoped_file_access_plugin_register_with_registrar(
    FlPluginRegistrar* registrar);

G_END_DECLS

#endif  // FLUTTER_PLUGIN_SCOPED_FILE_ACCESS_PLUGIN_H_
