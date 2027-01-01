import CCamera
import Foundation
import Glibc

/// One picture from a camera: 4 bytes a pixel in blue, green, red, unused order, which both the window and the models read.
struct CameraFrame {
    let width: Int
    let height: Int
    let pixels: [UInt8]
}

struct CameraDevice: Equatable {
    let path: String
    let name: String
}

struct CameraError: Error {
    let message: String
}

/// Reads a camera through the kernel's video interface (V4L2).
final class CameraCapture: @unchecked Sendable {
    private static let pollMilliseconds: Int32 = 500
    private let lock = NSLock()
    private var stopRequested = false
    private let finished = DispatchSemaphore(value: 0)

    /// Cameras that can send video. Each one also has nodes for other data, which are left out.
    static func devices() -> [CameraDevice] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []).filter { $0.hasPrefix("video") }
        let found: [CameraDevice] = names.sorted { $0.compare($1, options: .numeric) == .orderedAscending }.compactMap { node in
            let path = "/dev/" + node
            let fd = open(path, O_RDWR | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var capability = v4l2_capability()
            guard ioctl(fd, zv_VIDIOC_QUERYCAP, &capability) == 0 else { return nil }
            let abilities = capability.capabilities & UInt32(V4L2_CAP_DEVICE_CAPS) != 0 ? capability.device_caps : capability.capabilities
            guard abilities & UInt32(V4L2_CAP_VIDEO_CAPTURE) != 0, abilities & UInt32(V4L2_CAP_STREAMING) != 0, !formats(fd).isEmpty else { return nil }
            let raw = withUnsafeBytes(of: capability.card) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            // Many cameras report "Name: Name".
            let half = raw.components(separatedBy: ": ")
            let name = half.count == 2 && half[0].hasPrefix(half[1]) ? half[0] : raw
            return CameraDevice(path: path, name: name)
        }
        return found.map { device in
            let twins = found.filter { $0.name == device.name }.count
            return twins > 1 ? CameraDevice(path: device.path, name: "\(device.name) (\(device.path))") : device
        }
    }

    private static func formats(_ fd: Int32) -> [UInt32] {
        var out: [UInt32] = []
        for index in 0..<32 {
            var format = v4l2_fmtdesc()
            format.index = UInt32(index)
            format.type = V4L2_BUF_TYPE_VIDEO_CAPTURE.rawValue
            guard ioctl(fd, zv_VIDIOC_ENUM_FMT, &format) == 0 else { break }
            if format.pixelformat == zv_MJPEG || format.pixelformat == zv_YUYV { out.append(format.pixelformat) }
        }
        return out
    }

    /// Starts on its own thread. `onEnd` gets a message if the camera stopped by itself, or nil after `stop()`.
    func start(_ device: CameraDevice, onFrame: @escaping (CameraFrame) -> Void, onEnd: @escaping (String?) -> Void) {
        let thread = Thread { [self] in
            var message: String?
            do { try run(device, onFrame: onFrame) } catch { message = (error as? CameraError)?.message ?? "\(error)" }
            finished.signal()
            onEnd(isStopping ? nil : message)
        }
        thread.name = "camera"
        thread.start()
    }

    /// Waits until the camera is free again, so another one (or the same one) can be opened.
    func stop() {
        lock.lock(); stopRequested = true; lock.unlock()
        _ = finished.wait(timeout: .now() + 3)
        finished.signal()
    }

    private var isStopping: Bool { lock.lock(); defer { lock.unlock() }; return stopRequested }

    private func run(_ device: CameraDevice, onFrame: (CameraFrame) -> Void) throws {
        func failure(_ what: String) -> CameraError {
            switch errno {
            case EBUSY: return CameraError(message: "\(device.name) is being used by another program.")
            case EACCES, EPERM: return CameraError(message: "You do not have permission to use \(device.name).")
            case ENODEV, ENOENT, ENXIO: return CameraError(message: "\(device.name) was unplugged.")
            default: return CameraError(message: "\(device.name) \(what): \(String(cString: strerror(errno)))")
            }
        }
        let fd = open(device.path, O_RDWR | O_NONBLOCK)
        guard fd >= 0 else { throw failure("could not be opened") }
        defer { close(fd) }

        let jpeg = JPEGDecoder()
        let offered = Self.formats(fd)
        // JPEG keeps USB cameras fast at this size. Without a decoder, a smaller plain picture is the fastest.
        let wanted = jpeg != nil && offered.contains(zv_MJPEG) ? zv_MJPEG : zv_YUYV
        guard offered.contains(wanted) else { throw CameraError(message: "\(device.name) needs JPEG support: install libturbojpeg.") }
        let video = V4L2_BUF_TYPE_VIDEO_CAPTURE.rawValue
        var format = v4l2_format()
        format.type = video
        format.fmt.pix.width = wanted == zv_MJPEG ? 1280 : 640
        format.fmt.pix.height = wanted == zv_MJPEG ? 720 : 480
        format.fmt.pix.pixelformat = wanted
        format.fmt.pix.field = V4L2_FIELD_ANY.rawValue
        guard ioctl(fd, zv_VIDIOC_S_FMT, &format) == 0 else { throw failure("did not accept the picture size") }
        guard format.fmt.pix.pixelformat == wanted else { throw CameraError(message: "\(device.name) changed its picture format.") }
        let width = Int(format.fmt.pix.width), height = Int(format.fmt.pix.height), stride = Int(format.fmt.pix.bytesperline)

        var rate = v4l2_streamparm()
        rate.type = video
        rate.parm.capture.timeperframe = v4l2_fract(numerator: 1, denominator: 30)
        _ = ioctl(fd, zv_VIDIOC_S_PARM, &rate) // a camera without this setting uses its own speed

        var request = v4l2_requestbuffers()
        request.count = 4
        request.type = video
        request.memory = V4L2_MEMORY_MMAP.rawValue
        guard ioctl(fd, zv_VIDIOC_REQBUFS, &request) == 0, request.count > 0 else { throw failure("could not start") }
        func blank(_ index: UInt32 = 0) -> v4l2_buffer {
            var buffer = v4l2_buffer()
            buffer.type = video
            buffer.memory = V4L2_MEMORY_MMAP.rawValue
            buffer.index = index
            return buffer
        }
        var maps: [UnsafeMutableRawBufferPointer] = []
        defer { for map in maps { munmap(map.baseAddress, map.count) } }
        for index in 0..<request.count {
            var buffer = blank(index)
            guard ioctl(fd, zv_VIDIOC_QUERYBUF, &buffer) == 0 else { throw failure("could not start") }
            guard let base = mmap(nil, Int(buffer.length), PROT_READ | PROT_WRITE, MAP_SHARED, fd, off_t(buffer.m.offset)), base != MAP_FAILED else { throw failure("could not start") }
            maps.append(UnsafeMutableRawBufferPointer(start: base, count: Int(buffer.length)))
            guard ioctl(fd, zv_VIDIOC_QBUF, &buffer) == 0 else { throw failure("could not start") }
        }
        var type = Int32(video)
        guard ioctl(fd, zv_VIDIOC_STREAMON, &type) == 0 else { throw failure("could not start") }
        defer { _ = ioctl(fd, zv_VIDIOC_STREAMOFF, &type) }

        var lastPicture = Date()
        while !isStopping {
            var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&waiting, 1, Self.pollMilliseconds)
            if ready < 0 && errno != EINTR { throw failure("stopped") }
            if ready > 0, waiting.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0, waiting.revents & Int16(POLLIN) == 0 {
                throw CameraError(message: "\(device.name) was unplugged.")
            }
            if ready <= 0 {
                if Date().timeIntervalSince(lastPicture) > 8 { throw CameraError(message: "\(device.name) is not sending pictures. Unplug it and plug it in again.") }
                continue
            }
            var buffer = blank()
            if ioctl(fd, zv_VIDIOC_DQBUF, &buffer) != 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw failure("stopped")
            }
            let index = Int(buffer.index)
            if index < maps.count, buffer.flags & UInt32(V4L2_BUF_FLAG_ERROR) == 0 {
                let bytes = UnsafeRawBufferPointer(rebasing: maps[index].prefix(Int(buffer.bytesused)))
                // Broken pictures happen now and then on USB; the next one replaces them.
                let frame = wanted == zv_MJPEG ? jpeg?.decode(bytes) : Self.fromYUYV(bytes, width: width, height: height, stride: max(stride, width * 2))
                if let frame { lastPicture = Date(); onFrame(frame) }
            }
            guard ioctl(fd, zv_VIDIOC_QBUF, &buffer) == 0 else { throw failure("stopped") }
        }
    }

    static func fromYUYV(_ bytes: UnsafeRawBufferPointer, width: Int, height: Int, stride: Int) -> CameraFrame? {
        guard width > 1, height > 0, bytes.count >= stride * (height - 1) + width * 2 else { return nil }
        func clamp(_ value: Int) -> UInt8 { UInt8(max(0, min(255, value))) }
        let pixels = [UInt8](unsafeUninitializedCapacity: width * height * 4) { out, count in
            for y in 0..<height {
                for x in 0..<width {
                    let pair = y * stride + (x / 2) * 4
                    let luma = (Int(bytes[pair + (x & 1) * 2]) - 16) * 298
                    let u = Int(bytes[pair + 1]) - 128, v = Int(bytes[pair + 3]) - 128
                    let o = (y * width + x) * 4
                    out[o] = clamp((luma + 516 * u + 128) >> 8)
                    out[o + 1] = clamp((luma - 100 * u - 208 * v + 128) >> 8)
                    out[o + 2] = clamp((luma + 409 * v + 128) >> 8)
                    out[o + 3] = 255
                }
            }
            count = width * height * 4
        }
        return CameraFrame(width: width, height: height, pixels: pixels)
    }
}

/// JPEG pictures through libturbojpeg, if this computer has it.
final class JPEGDecoder {
    private typealias Create = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias Header = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, UInt, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> Int32
    private typealias Decode = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, UInt, UnsafeMutablePointer<UInt8>?, Int32, Int32, Int32, Int32, Int32) -> Int32
    private typealias Destroy = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private static let blueGreenRedUnused: Int32 = 3 // TJPF_BGRX
    private let handle: UnsafeMutableRawPointer
    private let header: Header, decoder: Decode, destroy: Destroy

    init?() {
        guard let library = dlopen("libturbojpeg.so.0", RTLD_NOW) ?? dlopen("libturbojpeg.so", RTLD_NOW),
              let create = dlsym(library, "tjInitDecompress"), let header = dlsym(library, "tjDecompressHeader3"),
              let decode = dlsym(library, "tjDecompress2"), let destroy = dlsym(library, "tjDestroy"),
              let handle = unsafeBitCast(create, to: Create.self)() else { return nil }
        self.handle = handle
        self.header = unsafeBitCast(header, to: Header.self)
        decoder = unsafeBitCast(decode, to: Decode.self)
        self.destroy = unsafeBitCast(destroy, to: Destroy.self)
    }

    deinit { _ = destroy(handle) }

    func decode(_ bytes: UnsafeRawBufferPointer) -> CameraFrame? {
        guard let source = bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count > 4 else { return nil }
        var width: Int32 = 0, height: Int32 = 0, sampling: Int32 = 0, colors: Int32 = 0
        guard header(handle, source, UInt(bytes.count), &width, &height, &sampling, &colors) == 0,
              (1...8192).contains(width), (1...8192).contains(height) else { return nil }
        let size = Int(width) * Int(height) * 4
        var ok = false
        let pixels = [UInt8](unsafeUninitializedCapacity: size) { out, count in
            ok = decoder(handle, source, UInt(bytes.count), out.baseAddress, width, 0, height, Self.blueGreenRedUnused, 0) == 0
            if !ok { out.baseAddress!.initialize(repeating: 0, count: size) }
            count = size
        }
        return ok ? CameraFrame(width: Int(width), height: Int(height), pixels: pixels) : nil
    }
}
