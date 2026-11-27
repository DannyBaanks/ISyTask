/* Single translation unit for every C API isytask uses (addTranslateC). */
/* Release builds define _FORTIFY_SOURCE; glibc's fortified fcntl2.h then uses
 * __attribute__((error)) checks that arocc evaluates and rejects. Only
 * declarations are translated here, so fortification buys nothing. */
#undef _FORTIFY_SOURCE
/* g_string_free() macro (2.76+) mistranslates; pin the min API to 2.74. */
#define GLIB_VERSION_MIN_REQUIRED GLIB_VERSION_2_74
#define GDK_DISABLE_DEPRECATION_WARNINGS 1
/* arocc (Zig's C translator) cannot parse _Pragma inside macro expansions,
 * which glib uses in G_DECLARE_*_TYPE. Neutralise those two macros. */
#define __GLIB_H_INSIDE__
#include <glibconfig.h>
#include <glib/gtypes.h>
#include <glib/glib-typeof.h>
#undef __GLIB_H_INSIDE__
#undef G_GNUC_BEGIN_IGNORE_DEPRECATIONS
#undef G_GNUC_END_IGNORE_DEPRECATIONS
#define G_GNUC_BEGIN_IGNORE_DEPRECATIONS
#define G_GNUC_END_IGNORE_DEPRECATIONS
/* typeof-based g_object_ref() etc. translate to untyped @ptrCast: use the plain functions. */
#undef glib_typeof
/* arocc re-reads files past "#pragma once", tripping gdkversionmacros.h guard. */
#define GTK_CSS_COMPILATION 1
#include <gtk/gtk.h>
#include <adwaita.h>
#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <X11/Xutil.h>
#include <gio/gdesktopappinfo.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <signal.h>
#include <sys/resource.h>
#include <unistd.h>
#include <fcntl.h>
