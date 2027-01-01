// ZigveeApp — 100% Swift Native Linux Desktop Application (GTK3 + WebKit2GTK)
// Copyright © 2026 Zigvee LLC — Brandon McClain (m3573rn3rd@gmail.com) — zigvee.com

import CGTKWebKit
import Foundation
import Glibc

final class ZigveeAppHost {
    static let shared = ZigveeAppHost()

    private var backendProcess: Process?
    private var appURL: String = ""
    private var iconPath: String = ""
    private var windowCount: Int = 0

    func resolveSelfDirectory() -> URL {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = readlink("/proc/self/exe", &buf, buf.count - 1)
        if n > 0 {
            let exePath = String(cString: buf)
            return URL(fileURLWithPath: exePath).deletingLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }

    func locateBackendAndDesktop() -> (zigvee: URL, desktop: URL)? {
        let fm = FileManager.default
        let selfDir = resolveSelfDirectory()

        let zigveeCandidates = [
            selfDir.appendingPathComponent("zigvee"),
            URL(fileURLWithPath: "/opt/zigvee/zigvee"),
            URL(fileURLWithPath: "/usr/local/bin/zigvee")
        ]
        guard let zigveeBin = zigveeCandidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            return nil
        }

        let desktopCandidates = [
            selfDir.appendingPathComponent("desktop"),
            URL(fileURLWithPath: "/opt/zigvee/desktop"),
            URL(fileURLWithPath: "/usr/share/zigvee/desktop"),
            selfDir.deletingLastPathComponent().appendingPathComponent("desktop"),
            selfDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("desktop"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("desktop")
        ]
        guard let desktopDir = desktopCandidates.first(where: {
            fm.fileExists(atPath: $0.appendingPathComponent("index.html").path)
        }) else {
            return nil
        }

        return (zigveeBin, desktopDir)
    }

    func startBackend(zigvee: URL, desktop: URL) -> Bool {
        let pipe = Pipe()
        let proc = Process()
        proc.executableURL = zigvee
        proc.arguments = ["--gui", "--gui-no-open", "--gui-root", desktop.path]
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return false
        }
        backendProcess = proc

        // Read lines until the backend prints its authenticated loopback URL
        let handle = pipe.fileHandleForReading
        var buffer = Data()
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            if let text = String(data: buffer, encoding: .utf8),
               let range = text.range(of: #"http://127\.0\.0\.1:\d+/#key=[a-fA-F0-9]+"#, options: .regularExpression) {
                appURL = String(text[range])
                // Drain remaining output asynchronously so the pipe never blocks the backend
                DispatchQueue.global(qos: .utility).async {
                    while true {
                        if handle.availableData.isEmpty { break }
                    }
                }
                return true
            }
        }
        stopBackend()
        return false
    }

    func stopBackend() {
        guard let proc = backendProcess else { return }
        backendProcess = nil
        if proc.isRunning {
            proc.terminate()
            let limit = Date().addingTimeInterval(1.5)
            while proc.isRunning && Date() < limit {
                usleep(50_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
    }

    /// The console of the MCP server on this computer: live AutoLoop output, approvals and pause.
    static let autoLoopURL = "http://127.0.0.1:8090/"

    /// Opens the workspace, or `url` if one is given.
    func createWindow(url: String? = nil) -> UnsafeMutablePointer<GtkWidget> {
        windowCount += 1

        let window = gtk_window_new(GTK_WINDOW_TOPLEVEL)!
        let gtkWin = zv_as_window(window)
        let title = url == nil ? "Zigvee" : "Zigvee AutoLoop"
        gtk_window_set_title(gtkWin, title)
        zv_add_title_bar(window, title)
        gtk_window_set_default_size(gtkWin, 1360, 860)
        gtk_window_set_position(gtkWin, GTK_WIN_POS_CENTER)
        if !iconPath.isEmpty && FileManager.default.fileExists(atPath: iconPath) {
            gtk_window_set_icon_from_file(gtkWin, iconPath, nil)
        }

        let vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        gtk_container_add(zv_as_container(window), vbox)

        let webWidget = webkit_web_view_new()!
        let webview = zv_as_webview(webWidget)!
        let settings = webkit_web_view_get_settings(webview)
        webkit_settings_set_enable_javascript(settings, 1)
        webkit_settings_set_enable_html5_local_storage(settings, 1)
        webkit_settings_set_enable_developer_extras(settings, 1)
        webkit_settings_set_javascript_can_open_windows_automatically(settings, 1)

        // Native GTK3 Menu Bar
        let menubar = gtk_menu_bar_new()!

        let fileItem = gtk_menu_item_new_with_mnemonic("_File")!
        let fileMenu = gtk_menu_new()!
        let newWinItem = gtk_menu_item_new_with_label("New Window")!
        let quitItem = gtk_menu_item_new_with_label("Quit Zigvee")!
        _ = zv_connect(newWinItem, "activate", { _, _ in
            let w = ZigveeAppHost.shared.createWindow()
            gtk_widget_show_all(w)
        }, nil)
        _ = zv_connect(quitItem, "activate", { _, _ in
            gtk_main_quit()
        }, nil)
        gtk_menu_shell_append(zv_as_menu_shell(fileMenu), newWinItem)
        gtk_menu_shell_append(zv_as_menu_shell(fileMenu), gtk_separator_menu_item_new())
        gtk_menu_shell_append(zv_as_menu_shell(fileMenu), quitItem)
        gtk_menu_item_set_submenu(zv_as_menu_item(fileItem), fileMenu)

        let viewItem = gtk_menu_item_new_with_mnemonic("_View")!
        let viewMenu = gtk_menu_new()!
        let reloadItem = gtk_menu_item_new_with_label("Reload")!
        let fsItem = gtk_menu_item_new_with_label("Toggle Fullscreen")!
        _ = zv_connect(reloadItem, "activate", { _, ptr in
            if let ptr {
                webkit_web_view_reload(zv_as_webview(ptr.assumingMemoryBound(to: GtkWidget.self)))
            }
        }, webWidget)
        _ = zv_connect(fsItem, "activate", { _, ptr in
            if let ptr {
                let w = ptr.assumingMemoryBound(to: GtkWidget.self)
                if zv_window_is_fullscreen(w) != 0 {
                    gtk_window_unfullscreen(zv_as_window(w))
                } else {
                    gtk_window_fullscreen(zv_as_window(w))
                }
            }
        }, window)
        gtk_menu_shell_append(zv_as_menu_shell(viewMenu), reloadItem)
        gtk_menu_shell_append(zv_as_menu_shell(viewMenu), fsItem)
        gtk_menu_item_set_submenu(zv_as_menu_item(viewItem), viewMenu)

        let toolsItem = gtk_menu_item_new_with_mnemonic("_Tools")!
        let toolsMenu = gtk_menu_new()!
        let autoLoopItem = gtk_menu_item_new_with_label("AutoLoop")!
        _ = zv_connect(autoLoopItem, "activate", { _, _ in
            gtk_widget_show_all(ZigveeAppHost.shared.createWindow(url: ZigveeAppHost.autoLoopURL))
        }, nil)
        gtk_menu_shell_append(zv_as_menu_shell(toolsMenu), autoLoopItem)
        let cameraItem = gtk_menu_item_new_with_label("Cam")!
        _ = zv_connect(cameraItem, "activate", { _, _ in ZigveeAppHost.shared.openCamera() }, nil)
        gtk_menu_shell_append(zv_as_menu_shell(toolsMenu), cameraItem)
        gtk_menu_item_set_submenu(zv_as_menu_item(toolsItem), toolsMenu)

        let helpItem = gtk_menu_item_new_with_mnemonic("_Help")!
        let helpMenu = gtk_menu_new()!
        let aboutItem = gtk_menu_item_new_with_label("About Zigvee")!
        _ = zv_connect(aboutItem, "activate", { _, ptr in
            let parent = ptr?.assumingMemoryBound(to: GtkWidget.self)
            zv_show_dialog(
                parent,
                GTK_MESSAGE_INFO,
                "Zigvee Desktop (Native Swift Linux App)",
                "100% Swift + GTK3/WebKit2GTK AI Workspace\nLocal LLMs, Cloud APIs, MCP Servers, Picture / Video / Music Studios & Markdown Memory.\nCopyright © 2026 Zigvee LLC — Brandon McClain (m3573rn3rd@gmail.com)\nhttps://zigvee.com"
            )
        }, window)
        gtk_menu_shell_append(zv_as_menu_shell(helpMenu), aboutItem)
        gtk_menu_item_set_submenu(zv_as_menu_item(helpItem), helpMenu)

        gtk_menu_shell_append(zv_as_menu_shell(menubar), fileItem)
        gtk_menu_shell_append(zv_as_menu_shell(menubar), viewItem)
        gtk_menu_shell_append(zv_as_menu_shell(menubar), toolsItem)
        gtk_menu_shell_append(zv_as_menu_shell(menubar), helpItem)

        gtk_box_pack_start(zv_as_box(vbox), menubar, 0, 0, 0)
        gtk_box_pack_start(zv_as_box(vbox), webWidget, 1, 1, 0)

        _ = zv_connect(window, "destroy", { _, _ in
            ZigveeAppHost.shared.windowClosed()
        }, nil)

        _ = zv_connect_policy(webview, { _, decision, decisionType, _ in
            if decisionType == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION, let decision {
                if let nav = zv_as_nav_decision(decision),
                   let action = webkit_navigation_policy_decision_get_navigation_action(nav),
                   let req = webkit_navigation_action_get_request(action),
                   let cURI = webkit_uri_request_get_uri(req) {
                    let uri = String(cString: cURI)
                    if uri.hasPrefix("http://127.0.0.1:") {
                        // Console pages open as themselves; workspace links open a new workspace.
                        let isConsole = uri.hasPrefix(ZigveeAppHost.autoLoopURL)
                        let w = ZigveeAppHost.shared.createWindow(url: isConsole ? uri : nil)
                        gtk_widget_show_all(w)
                    } else {
                        gtk_show_uri_on_window(nil, uri, UInt32(GDK_CURRENT_TIME), nil)
                    }
                }
                webkit_policy_decision_ignore(decision)
                return 1
            }
            return 0
        }, nil)

        webkit_web_view_load_uri(webview, url ?? appURL)
        return window
    }

    private func windowClosed() {
        windowCount -= 1
        if windowCount <= 0 { gtk_main_quit() }
    }

    /// Opens the camera window, or brings it to the front if it is already open.
    private func openCamera() {
        guard CameraWindow.current == nil else { CameraWindow.current?.present(); return }
        windowCount += 1
        CameraWindow.show { ZigveeAppHost.shared.windowClosed() }
    }

    func run() -> Int32 {
        signal(SIGINT) { _ in
            ZigveeAppHost.shared.stopBackend()
            _exit(0)
        }
        signal(SIGTERM) { _ in
            ZigveeAppHost.shared.stopBackend()
            _exit(0)
        }

        // The taskbar finds the icon by this name: it must match zigvee.desktop or zigvee-mcp.desktop.
        g_set_prgname(CommandLine.arguments.contains("--autoloop") ? "zigvee-mcp" : "zigvee")
        zv_gtk_init()

        guard let found = locateBackendAndDesktop() else {
            zv_show_dialog(
                nil,
                GTK_MESSAGE_ERROR,
                "Zigvee backend or desktop assets not found.",
                "Expected 'zigvee' and 'desktop/index.html' next to ZigveeApp or in /opt/zigvee."
            )
            return 1
        }

        guard startBackend(zigvee: found.zigvee, desktop: found.desktop) else {
            zv_show_dialog(
                nil,
                GTK_MESSAGE_ERROR,
                "Failed to start the Zigvee backend.",
                "Check that '\(found.zigvee.path)' is executable."
            )
            return 1
        }

        iconPath = found.desktop.appendingPathComponent("icon.png").path
        let win = createWindow(url: CommandLine.arguments.contains("--autoloop") ? Self.autoLoopURL : nil)
        gtk_widget_show_all(win)
        gtk_main()

        stopBackend()
        return 0
    }
}

if let status = CameraWindow.runIfRequested(CommandLine.arguments) { exit(status) }
exit(ZigveeAppHost.shared.run())
