/*
 * ZigveeApp — Native Linux Desktop Application (GTK3 + WebKit2GTK)
 *
 * Compiles into a standalone native ELF executable (`ZigveeApp`) with its own
 * GTK3 window, app icon, menu bar, and embedded WebKit2GTK view — no external
 * web browser (Chrome/Chromium/Firefox) is launched.
 *
 * Spawns the sibling `zigvee --gui --gui-no-open` backend on 127.0.0.1, reads
 * its authenticated loopback URL, renders the full Zigvee workspace inside the
 * native GTK3 window, and terminates the backend cleanly on exit.
 */

#define _DEFAULT_SOURCE
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include <gtk/gtk.h>
#include <webkit2/webkit2.h>

static pid_t g_backend_pid = -1;
static char g_app_url[512] = {0};
static char g_self_dir[PATH_MAX] = {0};
static int g_window_count = 0;

static void stop_backend(void) {
    if (g_backend_pid > 0) {
        kill(g_backend_pid, SIGTERM);
        for (int i = 0; i < 20; i++) {
            int st = 0;
            if (waitpid(g_backend_pid, &st, WNOHANG) == g_backend_pid) {
                g_backend_pid = -1;
                return;
            }
            usleep(50000);
        }
        kill(g_backend_pid, SIGKILL);
        waitpid(g_backend_pid, NULL, 0);
        g_backend_pid = -1;
    }
}

static void on_signal(int sig) {
    (void)sig;
    stop_backend();
    _exit(0);
}

static bool file_exists(const char *path) {
    struct stat st;
    return stat(path, &st) == 0;
}

static void resolve_self_dir(void) {
    char exe[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
    if (n > 0) {
        exe[n] = '\0';
        char *slash = strrchr(exe, '/');
        if (slash) {
            *slash = '\0';
            snprintf(g_self_dir, sizeof(g_self_dir), "%s", exe);
            return;
        }
    }
    if (!getcwd(g_self_dir, sizeof(g_self_dir))) {
        snprintf(g_self_dir, sizeof(g_self_dir), ".");
    }
}

static bool find_backend_and_desktop(char *zigvee_out, size_t zsz, char *desktop_out, size_t dsz) {
    const char *z_candidates[] = {
        NULL,
        "/opt/zigvee/zigvee",
        "/usr/local/bin/zigvee",
        NULL
    };
    char local_z[PATH_MAX + 32];
    snprintf(local_z, sizeof(local_z), "%s/zigvee", g_self_dir);
    z_candidates[0] = local_z;

    bool found_z = false;
    for (int i = 0; z_candidates[i]; i++) {
        if (access(z_candidates[i], X_OK) == 0) {
            snprintf(zigvee_out, zsz, "%s", z_candidates[i]);
            found_z = true;
            break;
        }
    }
    if (!found_z) return false;

    char d1[PATH_MAX + 32], d2[PATH_MAX + 32], d3[PATH_MAX + 32];
    snprintf(d1, sizeof(d1), "%s/desktop", g_self_dir);
    snprintf(d2, sizeof(d2), "%s/../desktop", g_self_dir);
    snprintf(d3, sizeof(d3), "%s/../../desktop", g_self_dir);
    const char *d_candidates[] = {
        d1,
        "/opt/zigvee/desktop",
        "/usr/share/zigvee/desktop",
        d2,
        d3,
        "./desktop",
        NULL
    };
    for (int i = 0; d_candidates[i]; i++) {
        char idx[PATH_MAX + 64];
        snprintf(idx, sizeof(idx), "%s/index.html", d_candidates[i]);
        if (file_exists(idx)) {
            snprintf(desktop_out, dsz, "%s", d_candidates[i]);
            return true;
        }
    }
    return false;
}

static bool start_backend(const char *zigvee_bin, const char *desktop_dir) {
    int pipefd[2];
    if (pipe(pipefd) != 0) return false;

    pid_t pid = fork();
    if (pid < 0) {
        close(pipefd[0]);
        close(pipefd[1]);
        return false;
    }

    if (pid == 0) {
        close(pipefd[0]);
        dup2(pipefd[1], STDOUT_FILENO);
        dup2(pipefd[1], STDERR_FILENO);
        close(pipefd[1]);
        execl(zigvee_bin, zigvee_bin, "--gui", "--gui-no-open", "--gui-root", desktop_dir, (char *)NULL);
        _exit(127);
    }

    close(pipefd[1]);
    g_backend_pid = pid;

    FILE *fp = fdopen(pipefd[0], "r");
    if (!fp) {
        close(pipefd[0]);
        stop_backend();
        return false;
    }

    char line[1024];
    bool got_url = false;
    while (fgets(line, sizeof(line), fp)) {
        const char *hit = strstr(line, "http://127.0.0.1:");
        if (hit) {
            size_t len = strcspn(hit, " \r\n\t");
            if (len > 0 && len < sizeof(g_app_url)) {
                memcpy(g_app_url, hit, len);
                g_app_url[len] = '\0';
                got_url = true;
                break;
            }
        }
    }
    fclose(fp);
    if (!got_url) {
        stop_backend();
        return false;
    }
    return true;
}

static GtkWidget *create_zigvee_window(const char *icon_path);

static void on_new_window(GtkMenuItem *item, gpointer user_data) {
    (void)item;
    const char *icon_path = (const char *)user_data;
    GtkWidget *win = create_zigvee_window(icon_path);
    gtk_widget_show_all(win);
}

static void on_reload(GtkMenuItem *item, gpointer user_data) {
    (void)item;
    webkit_web_view_reload(WEBKIT_WEB_VIEW(user_data));
}

static void on_toggle_fullscreen(GtkMenuItem *item, gpointer user_data) {
    (void)item;
    GtkWindow *win = GTK_WINDOW(user_data);
    GdkWindow *gdk_win = gtk_widget_get_window(GTK_WIDGET(win));
    if (gdk_win && (gdk_window_get_state(gdk_win) & GDK_WINDOW_STATE_FULLSCREEN)) {
        gtk_window_unfullscreen(win);
    } else {
        gtk_window_fullscreen(win);
    }
}

static void on_about(GtkMenuItem *item, gpointer user_data) {
    (void)item;
    GtkWidget *dialog = gtk_message_dialog_new(
        GTK_WINDOW(user_data),
        GTK_DIALOG_MODAL | GTK_DIALOG_DESTROY_WITH_PARENT,
        GTK_MESSAGE_INFO,
        GTK_BUTTONS_OK,
        "Zigvee Desktop (Native Linux App)"
    );
    gtk_message_dialog_format_secondary_text(
        GTK_MESSAGE_DIALOG(dialog),
        "Native Swift + GTK3/WebKit2GTK AI Workspace\n"
        "Local LLMs, Cloud APIs, MCP Servers, Picture / Video / Music Studios & Markdown Memory.\n"
        "Copyright © 2026 Zigvee LLC — Brandon McClain (m3573rn3rd@gmail.com)\n"
        "https://zigvee.com"
    );
    gtk_dialog_run(GTK_DIALOG(dialog));
    gtk_widget_destroy(dialog);
}

static void on_window_destroy(GtkWidget *widget, gpointer user_data) {
    (void)widget;
    (void)user_data;
    g_window_count--;
    if (g_window_count <= 0) {
        gtk_main_quit();
    }
}

static gboolean on_decide_policy(WebKitWebView *web_view, WebKitPolicyDecision *decision,
                                 WebKitPolicyDecisionType decision_type, gpointer user_data) {
    (void)web_view;
    const char *icon_path = (const char *)user_data;
    if (decision_type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
        WebKitNavigationPolicyDecision *nav = WEBKIT_NAVIGATION_POLICY_DECISION(decision);
        WebKitNavigationAction *action = webkit_navigation_policy_decision_get_navigation_action(nav);
        WebKitURIRequest *req = webkit_navigation_action_get_request(action);
        const char *uri = webkit_uri_request_get_uri(req);
        if (uri && strncmp(uri, "http://127.0.0.1:", 17) == 0) {
            GtkWidget *win = create_zigvee_window(icon_path);
            gtk_widget_show_all(win);
        } else if (uri) {
            gtk_show_uri_on_window(NULL, uri, GDK_CURRENT_TIME, NULL);
        }
        webkit_policy_decision_ignore(decision);
        return TRUE;
    }
    return FALSE;
}

static GtkWidget *create_zigvee_window(const char *icon_path) {
    g_window_count++;

    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(window), "Zigvee");
    gtk_window_set_default_size(GTK_WINDOW(window), 1360, 860);
    gtk_window_set_position(GTK_WINDOW(window), GTK_WIN_POS_CENTER);
    if (icon_path && file_exists(icon_path)) {
        gtk_window_set_icon_from_file(GTK_WINDOW(window), icon_path, NULL);
    }

    GtkWidget *vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_container_add(GTK_CONTAINER(window), vbox);

    WebKitWebView *webview = WEBKIT_WEB_VIEW(webkit_web_view_new());
    WebKitSettings *settings = webkit_web_view_get_settings(webview);
    webkit_settings_set_enable_javascript(settings, TRUE);
    webkit_settings_set_enable_html5_local_storage(settings, TRUE);
    webkit_settings_set_enable_developer_extras(settings, TRUE);
    webkit_settings_set_javascript_can_open_windows_automatically(settings, TRUE);

    /* Native GTK Menu Bar */
    GtkWidget *menubar = gtk_menu_bar_new();

    GtkWidget *file_item = gtk_menu_item_new_with_mnemonic("_File");
    GtkWidget *file_menu = gtk_menu_new();
    GtkWidget *new_win = gtk_menu_item_new_with_label("New Window");
    GtkWidget *quit_item = gtk_menu_item_new_with_label("Quit Zigvee");
    g_signal_connect(new_win, "activate", G_CALLBACK(on_new_window), (gpointer)icon_path);
    g_signal_connect(quit_item, "activate", G_CALLBACK(gtk_main_quit), NULL);
    gtk_menu_shell_append(GTK_MENU_SHELL(file_menu), new_win);
    gtk_menu_shell_append(GTK_MENU_SHELL(file_menu), gtk_separator_menu_item_new());
    gtk_menu_shell_append(GTK_MENU_SHELL(file_menu), quit_item);
    gtk_menu_item_set_submenu(GTK_MENU_ITEM(file_item), file_menu);

    GtkWidget *view_item = gtk_menu_item_new_with_mnemonic("_View");
    GtkWidget *view_menu = gtk_menu_new();
    GtkWidget *reload_item = gtk_menu_item_new_with_label("Reload");
    GtkWidget *fs_item = gtk_menu_item_new_with_label("Toggle Fullscreen");
    g_signal_connect(reload_item, "activate", G_CALLBACK(on_reload), webview);
    g_signal_connect(fs_item, "activate", G_CALLBACK(on_toggle_fullscreen), window);
    gtk_menu_shell_append(GTK_MENU_SHELL(view_menu), reload_item);
    gtk_menu_shell_append(GTK_MENU_SHELL(view_menu), fs_item);
    gtk_menu_item_set_submenu(GTK_MENU_ITEM(view_item), view_menu);

    GtkWidget *help_item = gtk_menu_item_new_with_mnemonic("_Help");
    GtkWidget *help_menu = gtk_menu_new();
    GtkWidget *about_item = gtk_menu_item_new_with_label("About Zigvee");
    g_signal_connect(about_item, "activate", G_CALLBACK(on_about), window);
    gtk_menu_shell_append(GTK_MENU_SHELL(help_menu), about_item);
    gtk_menu_item_set_submenu(GTK_MENU_ITEM(help_item), help_menu);

    gtk_menu_shell_append(GTK_MENU_SHELL(menubar), file_item);
    gtk_menu_shell_append(GTK_MENU_SHELL(menubar), view_item);
    gtk_menu_shell_append(GTK_MENU_SHELL(menubar), help_item);

    gtk_box_pack_start(GTK_BOX(vbox), menubar, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(vbox), GTK_WIDGET(webview), TRUE, TRUE, 0);

    g_signal_connect(window, "destroy", G_CALLBACK(on_window_destroy), NULL);
    g_signal_connect(webview, "decide-policy", G_CALLBACK(on_decide_policy), (gpointer)icon_path);

    webkit_web_view_load_uri(webview, g_app_url);
    return window;
}

int main(int argc, char *argv[]) {
    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    atexit(stop_backend);

    resolve_self_dir();
    gtk_init(&argc, &argv);

    char zigvee_bin[PATH_MAX] = {0};
    char desktop_dir[PATH_MAX] = {0};
    if (!find_backend_and_desktop(zigvee_bin, sizeof(zigvee_bin), desktop_dir, sizeof(desktop_dir))) {
        GtkWidget *err = gtk_message_dialog_new(
            NULL, GTK_DIALOG_MODAL, GTK_MESSAGE_ERROR, GTK_BUTTONS_OK,
            "Zigvee backend or desktop assets not found."
        );
        gtk_message_dialog_format_secondary_text(
            GTK_MESSAGE_DIALOG(err),
            "Expected 'zigvee' and 'desktop/index.html' next to ZigveeApp or in /opt/zigvee."
        );
        gtk_dialog_run(GTK_DIALOG(err));
        gtk_widget_destroy(err);
        return 1;
    }

    if (!start_backend(zigvee_bin, desktop_dir)) {
        GtkWidget *err = gtk_message_dialog_new(
            NULL, GTK_DIALOG_MODAL, GTK_MESSAGE_ERROR, GTK_BUTTONS_OK,
            "Failed to start the Zigvee backend."
        );
        gtk_dialog_run(GTK_DIALOG(err));
        gtk_widget_destroy(err);
        return 1;
    }

    static char icon_path[PATH_MAX] = {0};
    snprintf(icon_path, sizeof(icon_path), "%s/icon.png", desktop_dir);

    GtkWidget *win = create_zigvee_window(icon_path);
    gtk_widget_show_all(win);
    gtk_main();

    stop_backend();
    return 0;
}
