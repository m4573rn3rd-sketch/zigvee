#pragma once
#include <gtk/gtk.h>
#include <webkit2/webkit2.h>

typedef void (*zv_void_cb)(gpointer object, gpointer user_data);
typedef gboolean (*zv_policy_cb)(WebKitWebView *view, WebKitPolicyDecision *decision,
                                 WebKitPolicyDecisionType decision_type, gpointer user_data);

static inline void zv_gtk_init(void) {
    gtk_init(NULL, NULL);
}

static inline gulong zv_connect(gpointer instance, const gchar *signal_name, zv_void_cb cb, gpointer user_data) {
    return g_signal_connect_data(instance, signal_name, G_CALLBACK(cb), user_data, NULL, (GConnectFlags)0);
}

static inline gulong zv_connect_policy(WebKitWebView *view, zv_policy_cb cb, gpointer user_data) {
    return g_signal_connect_data(view, "decide-policy", G_CALLBACK(cb), user_data, NULL, (GConnectFlags)0);
}

typedef gboolean (*zv_draw_cb)(GtkWidget *widget, cairo_t *cr, gpointer user_data);

static inline gulong zv_connect_draw(GtkWidget *widget, zv_draw_cb cb, gpointer user_data) {
    return g_signal_connect_data(widget, "draw", G_CALLBACK(cb), user_data, NULL, (GConnectFlags)0);
}

static inline GtkWindow *zv_as_window(GtkWidget *w) { return GTK_WINDOW(w); }
static inline GtkContainer *zv_as_container(GtkWidget *w) { return GTK_CONTAINER(w); }
static inline GtkBox *zv_as_box(GtkWidget *w) { return GTK_BOX(w); }
static inline GtkLabel *zv_as_label(GtkWidget *w) { return GTK_LABEL(w); }
static inline GtkComboBox *zv_as_combo(GtkWidget *w) { return GTK_COMBO_BOX(w); }
static inline GtkComboBoxText *zv_as_combo_text(GtkWidget *w) { return GTK_COMBO_BOX_TEXT(w); }
static inline GtkToggleButton *zv_as_toggle(GtkWidget *w) { return GTK_TOGGLE_BUTTON(w); }
static inline GtkMenuItem *zv_as_menu_item(GtkWidget *w) { return GTK_MENU_ITEM(w); }
static inline GtkMenuShell *zv_as_menu_shell(GtkWidget *w) { return GTK_MENU_SHELL(w); }
static inline WebKitWebView *zv_as_webview(GtkWidget *w) { return WEBKIT_WEB_VIEW(w); }
static inline WebKitNavigationPolicyDecision *zv_as_nav_decision(WebKitPolicyDecision *d) {
    return WEBKIT_NAVIGATION_POLICY_DECISION(d);
}

/// Desktops can hide the minimize and maximize buttons (Ubuntu's GNOME may show only "close"), so the window brings its own.
static inline void zv_add_title_bar(GtkWidget *window, const char *title) {
    GtkWidget *bar = gtk_header_bar_new();
    gtk_header_bar_set_title(GTK_HEADER_BAR(bar), title);
    gtk_header_bar_set_show_close_button(GTK_HEADER_BAR(bar), TRUE);
    gtk_header_bar_set_decoration_layout(GTK_HEADER_BAR(bar), ":minimize,maximize,close");
    gtk_window_set_titlebar(GTK_WINDOW(window), bar);
}

static inline gboolean zv_window_is_fullscreen(GtkWidget *w) {
    GdkWindow *gw = gtk_widget_get_window(w);
    return (gw != NULL && (gdk_window_get_state(gw) & GDK_WINDOW_STATE_FULLSCREEN)) ? TRUE : FALSE;
}

static inline void zv_show_dialog(GtkWidget *parent, GtkMessageType kind, const char *title, const char *detail) {
    GtkWidget *dlg = gtk_message_dialog_new(
        parent ? GTK_WINDOW(parent) : NULL,
        GTK_DIALOG_MODAL,
        kind,
        GTK_BUTTONS_OK,
        "%s",
        title
    );
    if (detail && detail[0] != '\0') {
        gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(dlg), "%s", detail);
    }
    gtk_dialog_run(GTK_DIALOG(dlg));
    gtk_widget_destroy(dlg);
}
