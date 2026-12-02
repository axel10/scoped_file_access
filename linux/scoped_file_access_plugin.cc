#include "include/scoped_file_access/scoped_file_access_plugin.h"

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>
#include <sys/utsname.h>

#include <cstring>

#include "messages.g.h"
#include "scoped_file_access_plugin_private.h"

#define SCOPED_FILE_ACCESS_PLUGIN(obj) \
  (G_TYPE_CHECK_INSTANCE_CAST((obj), scoped_file_access_plugin_get_type(), \
                              ScopedFileAccessPlugin))

struct _ScopedFileAccessPlugin {
  GObject parent_instance;
};

G_DEFINE_TYPE(ScopedFileAccessPlugin, scoped_file_access_plugin, g_object_get_type())

gchar* scoped_file_access_plugin_get_platform_version() {
  struct utsname uname_data = {};
  uname(&uname_data);
  return g_strdup_printf("Linux %s", uname_data.version);
}

static ScopedFileAccessScopedFileAccessPluginApiGetPlatformVersionResponse *handle_get_platform_version(gpointer user_data) {
  // The plugin instance is unused in this simple example, but more complex
  // plugins may have plugin state to access here.
  // ScopedFileAccessPlugin* self = SCOPED_FILE_ACCESS_PLUGIN(user_data);

  g_autofree gchar *version = scoped_file_access_plugin_get_platform_version();
  return scoped_file_access_scoped_file_access_plugin_api_get_platform_version_response_new(version);
}

static void scoped_file_access_plugin_dispose(GObject* object) {
  G_OBJECT_CLASS(scoped_file_access_plugin_parent_class)->dispose(object);
}

static void scoped_file_access_plugin_class_init(ScopedFileAccessPluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = scoped_file_access_plugin_dispose;
}

static void scoped_file_access_plugin_init(ScopedFileAccessPlugin* self) {}

void scoped_file_access_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
  ScopedFileAccessPlugin* plugin = SCOPED_FILE_ACCESS_PLUGIN(
      g_object_new(scoped_file_access_plugin_get_type(), nullptr));

  static ScopedFileAccessScopedFileAccessPluginApiVTable api_vtable = {
    .get_platform_version = handle_get_platform_version
  };
  scoped_file_access_scoped_file_access_plugin_api_set_method_handlers(
    fl_plugin_registrar_get_messenger(registrar), nullptr,
    &api_vtable, g_object_ref(plugin), g_object_unref);

  g_object_unref(plugin);
}
