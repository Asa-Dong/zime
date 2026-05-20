#pragma once

#include <stddef.h>
#include <stdint.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <rime_api.h>

typedef int gboolean;
typedef unsigned int guint;
typedef uint32_t guint32;
typedef int gint;
typedef int64_t gint64;
typedef char gchar;
typedef void *gpointer;
typedef unsigned long gulong;
typedef unsigned int GConnectFlags;

typedef struct _GDBusConnection GDBusConnection;
typedef struct _IBusBus IBusBus;
typedef struct _IBusFactory IBusFactory;
typedef struct _IBusService IBusService;
typedef struct _IBusEngine IBusEngine;
typedef struct _IBusLookupTable IBusLookupTable;
typedef struct _IBusText IBusText;

typedef void (*GCallback)(void);
typedef void (*GClosureNotify)(gpointer data, void *closure);
typedef void (*GDestroyNotify)(gpointer data);
typedef gboolean (*GSourceFunc)(gpointer data);

enum {
  G_PRIORITY_DEFAULT = 0,
};

enum {
  G_CONNECT_AFTER = 1 << 0,
};

enum {
  IBUS_SHIFT_MASK = 1 << 0,
  IBUS_LOCK_MASK = 1 << 1,
  IBUS_CONTROL_MASK = 1 << 2,
  IBUS_MOD1_MASK = 1 << 3,
  IBUS_MOD4_MASK = 1 << 6,
  IBUS_SUPER_MASK = 1 << 26,
  IBUS_RELEASE_MASK = 1 << 30,
};

enum {
  IBUS_ORIENTATION_VERTICAL = 1,
};

enum {
  IBUS_KEY_Up = 0xff52,
  IBUS_KEY_Down = 0xff54,
  IBUS_KEY_Page_Up = 0xff55,
  IBUS_KEY_Page_Down = 0xff56,
  IBUS_KEY_Shift_L = 0xffe1,
  IBUS_KEY_Shift_R = 0xffe2,
  IBUS_KEY_Alt_L = 0xffe9,
  IBUS_KEY_Alt_R = 0xffea,
  IBUS_KEY_v = 0x076,
  IBUS_KEY_V = 0x056,
};

void ibus_init(void);
void ibus_main(void);
void ibus_quit(void);

IBusBus *ibus_bus_new(void);
gboolean ibus_bus_is_connected(IBusBus *bus);
GDBusConnection *ibus_bus_get_connection(IBusBus *bus);
guint32 ibus_bus_request_name(IBusBus *bus, const gchar *name, guint32 flags);

IBusFactory *ibus_factory_new(GDBusConnection *connection);
GDBusConnection *ibus_service_get_connection(IBusService *service);
IBusEngine *ibus_engine_new(const gchar *engine_name,
                            const gchar *object_path,
                            GDBusConnection *connection);

void ibus_engine_commit_text(IBusEngine *engine, IBusText *text);
void ibus_engine_update_preedit_text(IBusEngine *engine,
                                     IBusText *text,
                                     guint cursor_pos,
                                     gboolean visible);
void ibus_engine_hide_preedit_text(IBusEngine *engine);
void ibus_engine_hide_auxiliary_text(IBusEngine *engine);
void ibus_engine_update_auxiliary_text(IBusEngine *engine,
                                       IBusText *text,
                                       gboolean visible);
void ibus_engine_hide_lookup_table(IBusEngine *engine);
void ibus_engine_update_lookup_table(IBusEngine *engine,
                                     IBusLookupTable *lookup_table,
                                     gboolean visible);
void ibus_engine_get_surrounding_text(IBusEngine *engine,
                                      IBusText **text,
                                      guint *cursor_pos,
                                      guint *anchor_pos);

IBusLookupTable *ibus_lookup_table_new(guint page_size,
                                       guint cursor_pos,
                                       gboolean cursor_visible,
                                       gboolean round);
void ibus_lookup_table_clear(IBusLookupTable *table);
void ibus_lookup_table_set_page_size(IBusLookupTable *table, guint page_size);
void ibus_lookup_table_append_candidate(IBusLookupTable *table, IBusText *text);
void ibus_lookup_table_set_label(IBusLookupTable *table,
                                 guint index,
                                 IBusText *text);
void ibus_lookup_table_set_cursor_pos(IBusLookupTable *table, guint cursor_pos);
void ibus_lookup_table_set_orientation(IBusLookupTable *table,
                                       gint orientation);

IBusText *ibus_text_new_from_string(const gchar *text);
const gchar *ibus_text_get_text(IBusText *text);

gpointer g_object_ref(gpointer object);
gpointer g_object_ref_sink(gpointer object);
void g_object_unref(gpointer object);
void g_object_set_data_full(gpointer object,
                            const gchar *key,
                            gpointer data,
                            GDestroyNotify destroy);
gpointer g_object_get_data(gpointer object, const gchar *key);
gulong g_signal_connect_data(gpointer instance,
                             const gchar *detailed_signal,
                             GCallback c_handler,
                             gpointer data,
                             GClosureNotify destroy_data,
                             GConnectFlags connect_flags);
guint g_idle_add_full(gint priority,
                      GSourceFunc function,
                      gpointer data,
                      GDestroyNotify notify);
gint g_mkdir_with_parents(const gchar *pathname, gint mode);
gint64 g_get_monotonic_time(void);
