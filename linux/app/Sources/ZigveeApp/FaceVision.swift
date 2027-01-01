import CCamera
import CGTKWebKit
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Glibc

struct Face {
    var x: Double, y: Double, width: Double, height: Double
    var score: Double
    /// Eye on the left of the picture, eye on the right, nose, mouth left, mouth right.
    var points: [(x: Double, y: Double)]
    /// One share for each of `FaceVision.emotions`, or empty if emotions were not asked for.
    var feelings: [Double] = []

    func overlap(_ other: Face) -> Double {
        let w = min(x + width, other.x + other.width) - max(x, other.x)
        let h = min(y + height, other.y + other.height) - max(y, other.y)
        guard w > 0, h > 0 else { return 0 }
        return w * h / (width * height + other.width * other.height - w * h)
    }

    /// The strongest look on the face and its share.
    var feeling: (name: String, share: Double)? {
        guard let best = feelings.indices.max(by: { feelings[$0] < feelings[$1] }) else { return nil }
        return (FaceVision.emotions[best], feelings[best])
    }
}

/// Finds faces and reads facial expressions. Everything runs on this computer; pictures are never saved or sent.
final class FaceVision: @unchecked Sendable {
    static let emotions = ["Angry", "Disgusted", "Afraid", "Happy", "Neutral", "Sad", "Surprised"]
    private static let side = 640
    private static let faceSide = 112
    private let engine: VisionEngine
    private let finder: VisionEngine.Model
    private var reader: VisionEngine.Model?

    init() throws {
        engine = try VisionEngine()
        finder = try engine.load(VisionModel.faces.ready())
    }

    /// Faces in the picture, largest first.
    func faces(in frame: CameraFrame) throws -> [Face] {
        let side = Self.side
        let scale = min(Double(side) / Double(frame.width), Double(side) / Double(frame.height))
        var input = [Float](repeating: 0, count: 3 * side * side)
        let width = min(side, Int(Double(frame.width) * scale)), height = min(side, Int(Double(frame.height) * scale))
        input.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                for x in 0..<width {
                    let color = Self.sample(frame, (Double(x) + 0.5) / scale - 0.5, (Double(y) + 0.5) / scale - 0.5)
                    let o = y * side + x
                    out[o] = color.0; out[side * side + o] = color.1; out[2 * side * side + o] = color.2
                }
            }
        }
        let strides = [8, 16, 32]
        let names = ["cls", "obj", "bbox", "kps"].flatMap { kind in strides.map { "\(kind)_\($0)" } }
        let out = try engine.run(finder, input: "input", data: &input, shape: [1, 3, side, side], outputs: names)
        var found: [Face] = []
        for (level, stride) in strides.enumerated() {
            let cls = out[level], obj = out[3 + level], box = out[6 + level], points = out[9 + level]
            let columns = side / stride, step = Double(stride)
            guard cls.count == columns * columns, obj.count == cls.count, box.count == cls.count * 4, points.count == cls.count * 10 else {
                throw CameraError(message: "The face model gave an unexpected answer.")
            }
            for i in cls.indices {
                let score = Double(max(0, min(1, cls[i])) * max(0, min(1, obj[i]))).squareRoot()
                guard score >= 0.7 else { continue }
                let column = Double(i % columns), row = Double(i / columns)
                let w = exp(Double(box[i * 4 + 2])) * step, h = exp(Double(box[i * 4 + 3])) * step
                let x = (column + Double(box[i * 4])) * step - w / 2, y = (row + Double(box[i * 4 + 1])) * step - h / 2
                let marks = (0..<5).map { ((column + Double(points[i * 10 + $0 * 2])) * step / scale, (row + Double(points[i * 10 + $0 * 2 + 1])) * step / scale) }
                found.append(Face(x: x / scale, y: y / scale, width: w / scale, height: h / scale, score: score, points: marks))
            }
        }
        var kept: [Face] = []
        for face in found.sorted(by: { $0.score > $1.score }) where !kept.contains(where: { $0.overlap(face) > 0.3 }) { kept.append(face) }
        return kept.sorted { $0.width * $0.height > $1.width * $1.height }
    }

    /// The share of each emotion for one face, after turning it upright by its eyes, nose and mouth.
    func feelings(of face: Face, in frame: CameraFrame) throws -> [Double] {
        if reader == nil { reader = try engine.load(VisionModel.emotions.ready()) }
        let side = Self.faceSide
        // Where the model expects the five points. Solves u = a*x - b*y + c, v = b*x + a*y + d (least squares) to go from there to the picture.
        let wanted = [(38.2946, 51.6963), (73.5318, 51.5014), (56.0252, 71.7366), (41.5493, 92.3655), (70.7299, 92.2041)]
        let n = 5.0
        let mx = wanted.map(\.0).reduce(0, +) / n, my = wanted.map(\.1).reduce(0, +) / n
        let mu = face.points.map(\.x).reduce(0, +) / n, mv = face.points.map(\.y).reduce(0, +) / n
        var a = 0.0, b = 0.0, size = 0.0
        for (from, to) in zip(wanted, face.points) {
            let x = from.0 - mx, y = from.1 - my, u = to.x - mu, v = to.y - mv
            a += x * u + y * v; b += x * v - y * u; size += x * x + y * y
        }
        a /= size; b /= size
        var input = [Float](repeating: 0, count: 3 * side * side)
        for y in 0..<side {
            for x in 0..<side {
                let dx = Double(x) - mx, dy = Double(y) - my
                let color = Self.sample(frame, a * dx - b * dy + mu, b * dx + a * dy + mv)
                let o = y * side + x
                input[o] = color.2 / 127.5 - 1; input[side * side + o] = color.1 / 127.5 - 1; input[2 * side * side + o] = color.0 / 127.5 - 1
            }
        }
        let scores = try engine.run(reader!, input: "data", data: &input, shape: [1, 3, side, side], outputs: ["label"])[0].map(Double.init)
        guard scores.count == Self.emotions.count, let top = scores.max() else { throw CameraError(message: "The emotion model gave an unexpected answer.") }
        let shares = scores.map { exp($0 - top) }, total = shares.reduce(0, +)
        return shares.map { $0 / total }
    }

    /// Blue, green and red at a point between pixels. Black outside the picture.
    @inline(__always)
    private static func sample(_ frame: CameraFrame, _ x: Double, _ y: Double) -> (Float, Float, Float) {
        guard x > -1, y > -1, x < Double(frame.width), y < Double(frame.height) else { return (0, 0, 0) }
        let left = Int(x.rounded(.down)), top = Int(y.rounded(.down))
        let fx = Float(x - Double(left)), fy = Float(y - Double(top))
        let x0 = max(0, left), x1 = min(frame.width - 1, left + 1), y0 = max(0, top), y1 = min(frame.height - 1, top + 1)
        return frame.pixels.withUnsafeBufferPointer { p in
            let a = (y0 * frame.width + x0) * 4, b = (y0 * frame.width + x1) * 4, c = (y1 * frame.width + x0) * 4, d = (y1 * frame.width + x1) * 4
            func mix(_ k: Int) -> Float {
                (Float(p[a + k]) * (1 - fx) + Float(p[b + k]) * fx) * (1 - fy) + (Float(p[c + k]) * (1 - fx) + Float(p[d + k]) * fx) * fy
            }
            return (mix(0), mix(1), mix(2))
        }
    }
}

/// A model file: looked for on this computer, and downloaded once if it is missing.
struct VisionModel {
    let file: String
    let sha256: String
    let address: String

    private static let source = "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/"
    /// YuNet face detector, MIT License, Shiqi Yu.
    static let faces = VisionModel(
        file: "face_detection_yunet_2023mar.onnx", sha256: "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4",
        address: source + "face_detection_yunet/face_detection_yunet_2023mar.onnx")
    /// Progressive Teacher expression model, Apache License 2.0, Jing Jiang.
    static let emotions = VisionModel(
        file: "facial_expression_recognition_mobilefacenet_2022july.onnx", sha256: "4f61307602fc089ce20488a31d4e4614e3c9753a7d6c41578c854858b183e1a9",
        address: source + "facial_expression_recognition/facial_expression_recognition_mobilefacenet_2022july.onnx")

    private func isGood(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let sum = g_compute_checksum_for_data(G_CHECKSUM_SHA256, bytes.bindMemory(to: UInt8.self).baseAddress, gsize(bytes.count)) else { return false }
            defer { g_free(sum) }
            return String(cString: sum) == sha256
        }
    }

    func ready() throws -> String {
        let own = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Zigvee/models/camera")
        for folder in [own, URL(fileURLWithPath: "/opt/zigvee/models")] {
            let url = folder.appendingPathComponent(file)
            if let data = try? Data(contentsOf: url), isGood(data) { return url.path }
        }
        guard let url = URL(string: address), let data = try? Data(contentsOf: url), isGood(data) else {
            throw CameraError(message: "A small model could not be downloaded. Check your internet connection and press the button again.")
        }
        let target = own.appendingPathComponent(file)
        do {
            try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
        } catch { throw CameraError(message: "The model could not be saved: \(error.localizedDescription)") }
        return target.path
    }
}

/// Runs the models with ONNX Runtime, which is loaded only when a button is pressed.
final class VisionEngine {
    final class Model {
        fileprivate let session: OpaquePointer
        fileprivate init(_ session: OpaquePointer) { self.session = session }
    }

    private let api: UnsafePointer<OrtApi>
    private var environment: OpaquePointer?
    private var options: OpaquePointer?
    private var memory: OpaquePointer?

    init() throws {
        typealias Base = @convention(c) () -> UnsafePointer<OrtApiBase>?
        guard let library = dlopen("libonnxruntime.so.1.\(ORT_API_VERSION)", RTLD_NOW) ?? dlopen("libonnxruntime.so", RTLD_NOW) ?? dlopen("libonnxruntime.so.1", RTLD_NOW),
              let symbol = dlsym(library, "OrtGetApiBase"),
              let api = unsafeBitCast(symbol, to: Base.self)()?.pointee.GetApi(UInt32(ORT_API_VERSION)) else {
            throw CameraError(message: "Face detection needs ONNX Runtime. Install the libonnxruntime package.")
        }
        self.api = api
        let created = api.pointee.CreateEnv(ORT_LOGGING_LEVEL_ERROR, "zigvee", &environment)
        try check(created)
        try check(api.pointee.CreateSessionOptions(&options))
        try check(api.pointee.SetIntraOpNumThreads(options, 2)) // leaves room for the chat model
        try check(api.pointee.SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL))
        try check(api.pointee.CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memory))
    }

    private func check(_ status: OpaquePointer?) throws {
        guard let status else { return }
        let text = api.pointee.GetErrorMessage(status).map { String(cString: $0) } ?? "unknown error"
        api.pointee.ReleaseStatus(status)
        throw CameraError(message: "The vision engine failed: \(text.prefix(200))")
    }

    /// Ubuntu's package prints hundreds of harmless "Schema error" lines when it opens its first model.
    private func quietly<T>(_ work: () -> T) -> T {
        let errors = dup(2), nowhere = open("/dev/null", O_WRONLY)
        if errors >= 0, nowhere >= 0 { dup2(nowhere, 2) }
        defer {
            if errors >= 0 { dup2(errors, 2); close(errors) }
            if nowhere >= 0 { close(nowhere) }
        }
        return work()
    }

    func load(_ path: String) throws -> Model {
        var session: OpaquePointer?
        let status = quietly { api.pointee.CreateSession(environment, path, options, &session) }
        try check(status)
        guard let session else { throw CameraError(message: "The model could not be opened.") }
        return Model(session)
    }

    func run(_ model: Model, input: String, data: inout [Float], shape: [Int], outputs: [String]) throws -> [[Float]] {
        let inputName = strdup(input), outputNames = outputs.map { strdup($0) }
        defer { free(inputName); outputNames.forEach { free($0) } }
        var results = [OpaquePointer?](repeating: nil, count: outputs.count)
        defer { for value in results where value != nil { api.pointee.ReleaseValue(value) } }
        try data.withUnsafeMutableBytes { bytes in
            var tensor: OpaquePointer?
            try check(api.pointee.CreateTensorWithDataAsOrtValue(memory, bytes.baseAddress, bytes.count, shape.map(Int64.init), shape.count, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &tensor))
            defer { api.pointee.ReleaseValue(tensor) }
            let inputNames: [UnsafePointer<CChar>?] = [UnsafePointer(inputName)]
            let names: [UnsafePointer<CChar>?] = outputNames.map { UnsafePointer($0) }
            let tensors: [OpaquePointer?] = [tensor]
            try check(api.pointee.Run(model.session, nil, inputNames, tensors, 1, names, outputs.count, &results))
        }
        return try results.map { value in
            var info: OpaquePointer?, count = 0, raw: UnsafeMutableRawPointer?
            try check(api.pointee.GetTensorTypeAndShape(value, &info))
            defer { api.pointee.ReleaseTensorTypeAndShapeInfo(info) }
            try check(api.pointee.GetTensorShapeElementCount(info, &count))
            try check(api.pointee.GetTensorMutableData(value, &raw))
            guard let raw else { return [] }
            return Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Float.self), count: count))
        }
    }
}
