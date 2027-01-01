import CGTKWebKit
import Foundation
import Glibc

/// `zigvee -cam -facedection -gui` or Tools > Cam: shows a camera, finds faces and reads expressions.
final class CameraWindow: @unchecked Sendable {
    nonisolated(unsafe) static var current: CameraWindow?

    private var window: UnsafeMutablePointer<GtkWidget>!
    private var picker: UnsafeMutablePointer<GtkWidget>!
    private var picture: UnsafeMutablePointer<GtkWidget>!
    private var faceButton: UnsafeMutablePointer<GtkWidget>!
    private var emotionButton: UnsafeMutablePointer<GtkWidget>!
    private var status: UnsafeMutablePointer<GtkWidget>!

    // Main thread only.
    private var devices: [CameraDevice] = []
    private var selected: CameraDevice?
    private var capture: CameraCapture?
    private var fillingPicker = false
    private var problem: String?

    // Shared with the camera and detection threads.
    private let lock = NSCondition()
    private var frame: CameraFrame?
    private var frameNumber = 0
    private var faces: [Face] = []
    private var wantsFaces = false
    private var wantsEmotions = false
    private var visionProblem: String?
    private var visionReady = false
    private var emotionsReady = false
    private var closing = false
    private var redrawQueued = false
    private var source = 0
    private var deviceTimer: guint = 0
    private var onClose: () -> Void = {}

    static func runIfRequested(_ arguments: [String]) -> Int32? {
        if let i = arguments.firstIndex(of: "--camera-check") { return CameraCheck.run(Array(arguments[(i + 1)...])) }
        guard arguments.contains("--camera") else { return nil }
        g_set_prgname("zigvee") // the taskbar finds the icon by this name
        guard gtk_init_check(nil, nil) != 0 else {
            FileHandle.standardError.write(Data("The camera window needs a desktop. Run this command on the computer itself, not over a remote connection.\n".utf8))
            return 1
        }
        let still = arguments.firstIndex(of: "--camera-picture").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        show(still: still) { gtk_main_quit() }
        gtk_main()
        return 0
    }

    /// One camera window at a time. `onClose` runs after the camera is free again.
    static func show(still: String? = nil, onClose: @escaping () -> Void) {
        let camera = CameraWindow()
        camera.onClose = onClose
        current = camera
        camera.open(still: still)
    }

    func present() { gtk_window_present(zv_as_window(window)) }

    private func open(still: String?) {
        window = gtk_window_new(GTK_WINDOW_TOPLEVEL)
        gtk_window_set_title(zv_as_window(window), "Zigvee Camera")
        zv_add_title_bar(window, "Zigvee Camera")
        gtk_window_set_default_size(zv_as_window(window), 960, 660)
        gtk_window_set_position(zv_as_window(window), GTK_WIN_POS_CENTER)
        let icon = ZigveeAppHost.shared.resolveSelfDirectory().appendingPathComponent("desktop/icon.png").path
        if FileManager.default.fileExists(atPath: icon) { gtk_window_set_icon_from_file(zv_as_window(window), icon, nil) }

        let column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        gtk_container_add(zv_as_container(window), column)
        let bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10)!
        gtk_container_set_border_width(zv_as_container(bar), 10)
        gtk_box_pack_start(zv_as_box(bar), gtk_label_new("Camera:"), 0, 0, 0)
        picker = gtk_combo_box_text_new()
        gtk_box_pack_start(zv_as_box(bar), picker, 1, 1, 0)
        faceButton = gtk_toggle_button_new_with_label("Face Detection")
        emotionButton = gtk_toggle_button_new_with_label("Emotion Detection")
        gtk_box_pack_start(zv_as_box(bar), faceButton, 0, 0, 0)
        gtk_box_pack_start(zv_as_box(bar), emotionButton, 0, 0, 0)
        gtk_box_pack_start(zv_as_box(column), bar, 0, 0, 0)
        picture = gtk_drawing_area_new()
        gtk_widget_set_size_request(picture, 480, 270)
        gtk_box_pack_start(zv_as_box(column), picture, 1, 1, 0)
        status = gtk_label_new("")
        gtk_label_set_line_wrap(zv_as_label(status), 1)
        gtk_widget_set_margin_top(status, 8)
        gtk_widget_set_margin_bottom(status, 8)
        gtk_box_pack_start(zv_as_box(column), status, 0, 0, 0)

        _ = zv_connect(window, "destroy", { _, _ in
            guard let camera = CameraWindow.current else { return }
            CameraWindow.current = nil
            camera.close()
            camera.onClose()
        }, nil)
        _ = zv_connect(picker, "changed", { _, _ in CameraWindow.current?.pickerChanged() }, nil)
        _ = zv_connect(faceButton, "toggled", { _, _ in CameraWindow.current?.buttonsChanged() }, nil)
        _ = zv_connect(emotionButton, "toggled", { _, _ in CameraWindow.current?.buttonsChanged() }, nil)
        _ = zv_connect_draw(picture, { widget, context, _ in
            if let widget, let context { CameraWindow.current?.draw(widget, context) }
            return 1
        }, nil)

        let detection = Thread { [self] in detect() }
        detection.stackSize = 8 << 20 // the vision engine needs more than the default
        detection.start()
        if let still {
            show(still: still)
        } else {
            refreshDevices()
            // Cameras can be plugged in and out while the window is open.
            deviceTimer = g_timeout_add(2000, { _ in CameraWindow.current?.refreshDevices(); return 1 }, nil)
        }
        gtk_widget_show_all(window)
        updateStatus()
    }

    private func close() {
        if deviceTimer != 0 { g_source_remove(deviceTimer) }
        lock.lock(); closing = true; lock.broadcast(); lock.unlock()
        capture?.stop()
    }

    // MARK: Cameras

    private func refreshDevices() {
        let now = CameraCapture.devices()
        guard now != devices || (selected == nil && !now.isEmpty) else {
            if capture == nil, let selected, now.contains(selected), problem?.contains("unplugged") == true { start(selected) }
            return
        }
        devices = now
        fillingPicker = true
        gtk_combo_box_text_remove_all(zv_as_combo_text(picker))
        for device in now { gtk_combo_box_text_append_text(zv_as_combo_text(picker), device.name) }
        // Keep the chosen camera; otherwise start with one that was plugged in over the built-in one.
        let choice = now.firstIndex { $0 == selected } ?? now.firstIndex { !$0.name.lowercased().contains("integrated") } ?? (now.isEmpty ? nil : 0)
        if let choice { gtk_combo_box_set_active(zv_as_combo(picker), Int32(choice)) }
        fillingPicker = false
        if let choice {
            if now[choice] != selected || capture == nil { start(now[choice]) }
        } else {
            stopCamera()
            selected = nil
            problem = nil
        }
        updateStatus()
    }

    private func pickerChanged() {
        let index = Int(gtk_combo_box_get_active(zv_as_combo(picker)))
        guard !fillingPicker, devices.indices.contains(index), devices[index] != selected || capture == nil else { return }
        start(devices[index])
    }

    private func stopCamera() {
        capture?.stop()
        capture = nil
        lock.lock(); source += 1; frame = nil; faces = []; lock.unlock()
        gtk_widget_queue_draw(picture)
    }

    private func start(_ device: CameraDevice) {
        stopCamera()
        selected = device
        problem = nil
        let camera = CameraCapture()
        capture = camera
        lock.lock(); let mine = source; lock.unlock()
        camera.start(device, onFrame: { [self] in received($0, from: mine) }, onEnd: { [self] message in
            guard let message else { return }
            onMain { [self] in
                guard capture === camera else { return }
                stopCamera()
                problem = message
                updateStatus()
            }
        })
        updateStatus()
    }

    private func show(still path: String) {
        guard let data = FileManager.default.contents(atPath: path), let frame = data.withUnsafeBytes({ JPEGDecoder()?.decode($0) }) else {
            problem = "That picture could not be opened."
            return
        }
        gtk_combo_box_text_append_text(zv_as_combo_text(picker), "Picture")
        gtk_combo_box_set_active(zv_as_combo(picker), 0)
        received(frame, from: 0)
    }

    private func received(_ new: CameraFrame, from camera: Int) {
        lock.lock()
        guard camera == source else { lock.unlock(); return }
        frame = new
        frameNumber += 1
        lock.broadcast()
        lock.unlock()
        redraw()
    }

    // MARK: Detection

    private func buttonsChanged() {
        lock.lock()
        wantsFaces = gtk_toggle_button_get_active(zv_as_toggle(faceButton)) != 0
        wantsEmotions = gtk_toggle_button_get_active(zv_as_toggle(emotionButton)) != 0
        visionProblem = nil
        if !wantsFaces && !wantsEmotions { faces = [] }
        if !wantsEmotions { for i in faces.indices { faces[i].feelings = [] } }
        lock.broadcast()
        lock.unlock()
        updateStatus()
        gtk_widget_queue_draw(picture)
    }

    /// Always works on the newest picture, so a slow computer skips pictures instead of falling behind.
    private func detect() {
        var vision: FaceVision?
        var done = (frame: 0, emotions: false)
        while true {
            lock.lock()
            while !closing && (!(wantsFaces || wantsEmotions) || frame == nil || visionProblem != nil || (done.frame == frameNumber && done.emotions == wantsEmotions && !(faces.isEmpty && done.frame == 0))) {
                if !(wantsFaces || wantsEmotions) { done = (0, false) }
                lock.wait()
            }
            guard !closing, let picture = frame else { lock.unlock(); return }
            let number = frameNumber, emotions = wantsEmotions, camera = source, before = faces
            lock.unlock()
            do {
                let model: FaceVision
                if let vision { model = vision } else { model = try FaceVision(); vision = model }
                var found = try model.faces(in: picture)
                if emotions {
                    for i in found.indices.prefix(8) {
                        let now = try model.feelings(of: found[i], in: picture)
                        // Blend with the last answer for the same face so the word does not flicker.
                        let last = before.first { !$0.feelings.isEmpty && $0.overlap(found[i]) > 0.3 }?.feelings
                        found[i].feelings = last.map { zip($0, now).map { $0 * 0.6 + $1 * 0.4 } } ?? now
                    }
                }
                lock.lock()
                if camera == source, wantsFaces || wantsEmotions { faces = found }
                visionReady = true
                if emotions { emotionsReady = true }
                lock.unlock()
            } catch {
                lock.lock(); visionProblem = (error as? CameraError)?.message ?? "\(error)"; faces = []; lock.unlock()
            }
            done = (number, emotions)
            onMain { [self] in updateStatus(); gtk_widget_queue_draw(self.picture) }
        }
    }

    // MARK: Window

    private func updateStatus() {
        lock.lock()
        let count = faces.count, looking = wantsFaces || wantsEmotions, trouble = visionProblem
        let preparing = looking && (!visionReady || (wantsEmotions && !emotionsReady)), hasPicture = frame != nil
        lock.unlock()
        let text: String
        if let problem { text = problem }
        else if !hasPicture { text = devices.isEmpty ? "No camera found. Plug one in." : "Starting the camera…" }
        else if let trouble { text = trouble }
        else if !looking { text = "Press a button to start." }
        else if preparing { text = "Getting ready…" }
        else { text = count == 0 ? "No face found" : count == 1 ? "1 face" : "\(count) faces" }
        if String(cString: gtk_label_get_text(zv_as_label(status))) != text { gtk_label_set_text(zv_as_label(status), text) }
    }

    private func draw(_ widget: UnsafeMutablePointer<GtkWidget>, _ cr: OpaquePointer) {
        let width = Double(gtk_widget_get_allocated_width(widget)), height = Double(gtk_widget_get_allocated_height(widget))
        cairo_set_source_rgb(cr, 0.07, 0.08, 0.1)
        cairo_paint(cr)
        lock.lock()
        let shown = frame, found = faces, emotions = wantsEmotions
        lock.unlock()
        guard let shown else { return }
        let scale = min(width / Double(shown.width), height / Double(shown.height))
        let left = (width - Double(shown.width) * scale) / 2, top = (height - Double(shown.height) * scale) / 2
        cairo_save(cr)
        cairo_translate(cr, left, top)
        cairo_scale(cr, scale, scale)
        shown.pixels.withUnsafeBufferPointer { pixels in
            // Cairo only reads from this surface.
            let surface = cairo_image_surface_create_for_data(UnsafeMutablePointer(mutating: pixels.baseAddress), CAIRO_FORMAT_RGB24, Int32(shown.width), Int32(shown.height), Int32(shown.width * 4))
            cairo_set_source_surface(cr, surface, 0, 0)
            cairo_paint(cr)
            cairo_set_source_rgb(cr, 0, 0, 0)
            cairo_surface_finish(surface)
            cairo_surface_destroy(surface)
        }
        cairo_restore(cr)
        cairo_select_font_face(cr, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
        cairo_set_font_size(cr, 16)
        for face in found {
            let x = left + face.x * scale, y = top + face.y * scale, w = face.width * scale, h = face.height * scale
            cairo_set_source_rgb(cr, 0.2, 0.85, 0.45)
            cairo_set_line_width(cr, 3)
            cairo_rectangle(cr, x, y, w, h)
            cairo_stroke(cr)
            guard let feeling = face.feeling, emotions else { continue }
            let label = "\(feeling.name) \(Int((feeling.share * 100).rounded()))%"
            var size = cairo_text_extents_t()
            cairo_text_extents(cr, label, &size)
            let boxWidth = size.x_advance + 16
            let labelX = max(0, min(x - 1.5, width - boxWidth)), labelY = y >= 28 ? y - 28 : min(y + h, height - 28)
            cairo_rectangle(cr, labelX, labelY, boxWidth, 28)
            cairo_fill(cr)
            cairo_set_source_rgb(cr, 0.03, 0.1, 0.05)
            cairo_move_to(cr, labelX + 8, labelY + 20)
            cairo_show_text(cr, label)
        }
    }

    private func redraw() {
        lock.lock()
        let waiting = redrawQueued
        redrawQueued = true
        lock.unlock()
        guard !waiting else { return }
        onMain { [self] in
            lock.lock(); redrawQueued = false; lock.unlock()
            gtk_widget_queue_draw(picture)
            updateStatus()
        }
    }

    private final class Work { let run: () -> Void; init(_ run: @escaping () -> Void) { self.run = run } }

    private func onMain(_ work: @escaping () -> Void) {
        // The window may be gone by the time the work is due.
        let run = { [self] in if CameraWindow.current === self { work() } }
        g_idle_add({ pointer in
            if let pointer { Unmanaged<Work>.fromOpaque(pointer).takeRetainedValue().run() }
            return 0
        }, Unmanaged.passRetained(Work(run)).toOpaque())
    }
}

/// `ZigveeApp --camera-check [picture.jpg …]`: tests the cameras, or the models on pictures, without a window.
enum CameraCheck {
    static func run(_ pictures: [String]) -> Int32 {
        do {
            if pictures.isEmpty {
                let devices = CameraCapture.devices()
                if devices.isEmpty { print("No camera found.") }
                for device in devices {
                    let camera = CameraCapture(), lock = NSLock()
                    var count = 0, size = "", first = Date(), last = Date(), light = 0
                    var trouble: String?
                    camera.start(device, onFrame: { frame in
                        lock.lock(); defer { lock.unlock() }
                        if count == 0 { first = Date() }
                        count += 1; last = Date(); size = "\(frame.width)x\(frame.height)"
                        light = stride(from: 1, to: frame.pixels.count, by: 4096).reduce(0) { $0 + Int(frame.pixels[$1]) } / max(1, frame.pixels.count / 4096)
                    }, onEnd: { message in lock.lock(); trouble = message; lock.unlock() })
                    Thread.sleep(forTimeInterval: 4)
                    camera.stop()
                    lock.lock()
                    let speed = count > 1 ? Double(count - 1) / last.timeIntervalSince(first) : 0
                    print("\(device.name) [\(device.path)]: " + (trouble ?? "\(size), \(String(format: "%.1f", speed)) pictures a second, brightness \(light) of 255"))
                    lock.unlock()
                }
                return 0
            }
            let vision = try FaceVision()
            for path in pictures {
                guard let data = FileManager.default.contents(atPath: path), let frame = data.withUnsafeBytes({ JPEGDecoder()?.decode($0) }) else { print("\(path): not a JPEG picture"); continue }
                let began = Date()
                let faces = try vision.faces(in: frame)
                print("\(path): \(faces.count) face(s), \(Int(Date().timeIntervalSince(began) * 1000)) ms")
                for face in faces {
                    let started = Date()
                    let feelings = try vision.feelings(of: face, in: frame)
                    let marks = face.points.map { String(format: "%.1f,%.1f", $0.x, $0.y) }.joined(separator: " ")
                    print(String(format: "  box %.1f %.1f %.1f %.1f score %.3f points %@", face.x, face.y, face.width, face.height, face.score, marks))
                    print("  " + zip(FaceVision.emotions, feelings).map { "\($0) \(Int(($1 * 100).rounded()))%" }.joined(separator: ", ") + " (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
                }
            }
            return 0
        } catch {
            print((error as? CameraError)?.message ?? "\(error)")
            return 1
        }
    }
}
