import Foundation

struct DownloadableModel: Identifiable, Equatable {
    var id: String { filename }
    let name: String
    let provider: String
    let filename: String
    let sizeLabel: String
    let description: String
    let downloadURL: URL

    static let catalog: [DownloadableModel] = [
        DownloadableModel(
            name: "Qwen 3.5 4B (Q4_K_M)",
            provider: "Alibaba / Unsloth",
            filename: "Qwen3.5-4B-Q4_K_M.gguf",
            sizeLabel: "2.6 GB",
            description: "Best all-around for tool calling, reasoning/thinking mode, and Markdown memory.",
            downloadURL: URL(string: "https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main/Qwen3.5-4B-Q4_K_M.gguf")!
        ),
        DownloadableModel(
            name: "Qwen 2.5 Coder 7B Instruct (Q4_K_M)",
            provider: "Alibaba / Bartowski",
            filename: "Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf",
            sizeLabel: "4.7 GB",
            description: "High-accuracy 4-bit local coding & Swift/SQLite agent model for Zigvee AutoLoop on 8 GB+ Apple Silicon.",
            downloadURL: URL(string: "https://huggingface.co/bartowski/Qwen2.5-Coder-7B-Instruct-GGUF/resolve/main/Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf")!
        ),
        DownloadableModel(
            name: "Qwen 2.5 Coder 7B Instruct (Q3_K_M)",
            provider: "Alibaba / Bartowski",
            filename: "Qwen2.5-Coder-7B-Instruct-Q3_K_M.gguf",
            sizeLabel: "3.6 GB",
            description: "Strong local coding & SQLite/Swift agent model tuned to fit 8 GB Apple Silicon Macs.",
            downloadURL: URL(string: "https://huggingface.co/bartowski/Qwen2.5-Coder-7B-Instruct-GGUF/resolve/main/Qwen2.5-Coder-7B-Instruct-Q3_K_M.gguf")!
        ),
        DownloadableModel(
            name: "Microsoft Phi-4-mini 3.8B (Q4_K_M)",
            provider: "Microsoft / Unsloth",
            filename: "Phi-4-mini-instruct-Q4_K_M.gguf",
            sizeLabel: "2.3 GB",
            description: "Fast, sharp coding, math, and concise instruction following.",
            downloadURL: URL(string: "https://huggingface.co/unsloth/Phi-4-mini-instruct-GGUF/resolve/main/Phi-4-mini-instruct-Q4_K_M.gguf")!
        ),
        DownloadableModel(
            name: "Google Gemma 3n E2B (Q4_K_M)",
            provider: "Google / Unsloth",
            filename: "gemma-3n-E2B-it-Q4_K_M.gguf",
            sizeLabel: "2.8 GB",
            description: "Google's mobile/edge Gemma 3n — very fast and light on 8 GB Apple Silicon.",
            downloadURL: URL(string: "https://huggingface.co/unsloth/gemma-3n-E2B-it-GGUF/resolve/main/gemma-3n-E2B-it-Q4_K_M.gguf")!
        ),
        DownloadableModel(
            name: "Google Gemma 3n E4B (Q4_K_M)",
            provider: "Google / Unsloth",
            filename: "gemma-3n-E4B-it-Q4_K_M.gguf",
            sizeLabel: "4.2 GB",
            description: "Higher-capacity Gemma 3n for richer knowledge & writing (fits 8 GB Macs).",
            downloadURL: URL(string: "https://huggingface.co/unsloth/gemma-3n-E4B-it-GGUF/resolve/main/gemma-3n-E4B-it-Q4_K_M.gguf")!
        ),
        DownloadableModel(
            name: "Google Gemma 3 4B Instruct (Q4_K_M)",
            provider: "Google / Bartowski",
            filename: "google_gemma-3-4b-it-Q4_K_M.gguf",
            sizeLabel: "2.5 GB",
            description: "Classic Gemma 3 4B Instruct with clean prose and low memory footprint.",
            downloadURL: URL(string: "https://huggingface.co/bartowski/google_gemma-3-4b-it-GGUF/resolve/main/google_gemma-3-4b-it-Q4_K_M.gguf")!
        ),
        DownloadableModel(
            name: "Meta Llama 3.2 3B Instruct (Q4_K_M)",
            provider: "Meta / Bartowski",
            filename: "Llama-3.2-3B-Instruct-Q4_K_M.gguf",
            sizeLabel: "2.0 GB",
            description: "Lightweight, snappy Llama 3.2 chat & summarization model.",
            downloadURL: URL(string: "https://huggingface.co/bartowski/Llama-3.2-3B-Instruct-GGUF/resolve/main/Llama-3.2-3B-Instruct-Q4_K_M.gguf")!
        )
    ]
}

struct ActiveModelDownload: Equatable {
    let filename: String
    var bytesWritten: Int64
    var totalBytes: Int64

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesWritten) / Double(totalBytes)))
    }

    var progressLabel: String {
        let writtenMB = Double(bytesWritten) / (1024 * 1024)
        if totalBytes > 0 {
            let totalMB = Double(totalBytes) / (1024 * 1024)
            return String(format: "%.0f / %.0f MB (%.0f%%)", writtenMB, totalMB, fraction * 100)
        }
        return String(format: "%.0f MB…", writtenMB)
    }
}

/// Manages background Hugging Face `.gguf` model downloads with live progress inside `Zigvee.app`.
@MainActor
final class ModelDownloadManager: NSObject, ObservableObject {
    @Published var activeDownloads: [String: ActiveModelDownload] = [:]
    @Published var lastError: String?
    @Published var lastCompletedFilename: String?

    var modelsDir: URL
    var onModelsChanged: (() -> Void)?

    private var tasksByFilename: [String: URLSessionDownloadTask] = [:]
    private var filenameByTaskID: [Int: String] = [:]
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 7200
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    init(modelsDir: URL) {
        self.modelsDir = modelsDir
        super.init()
    }

    func isInstalled(filename: String) -> Bool {
        FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent(filename).path)
    }

    func startDownload(model: DownloadableModel) {
        startDownload(url: model.downloadURL, filename: model.filename)
    }

    func startCustomDownload(urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            lastError = "Enter a valid https:// URL to a .gguf file."
            return
        }
        let filename = url.lastPathComponent
        guard filename.lowercased().hasSuffix(".gguf") else {
            lastError = "URL must point directly to a .gguf file (ending in .gguf)."
            return
        }
        startDownload(url: url, filename: filename)
    }

    func startDownload(url: URL, filename: String) {
        guard tasksByFilename[filename] == nil else { return }
        lastError = nil
        try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)

        var req = URLRequest(url: url)
        req.setValue("LocalAI-macOS/1.0", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)
        tasksByFilename[filename] = task
        filenameByTaskID[task.taskIdentifier] = filename
        activeDownloads[filename] = ActiveModelDownload(filename: filename, bytesWritten: 0, totalBytes: 0)
        task.resume()
    }

    func cancelDownload(filename: String) {
        if let task = tasksByFilename.removeValue(forKey: filename) {
            filenameByTaskID.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
        activeDownloads.removeValue(forKey: filename)
    }

    func deleteModel(filename: String) throws {
        let target = modelsDir.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        onModelsChanged?()
    }
}

extension ModelDownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor [weak self] in
            guard let self, let fname = self.filenameByTaskID[taskID] else { return }
            self.activeDownloads[fname] = ActiveModelDownload(
                filename: fname,
                bytesWritten: totalBytesWritten,
                totalBytes: totalBytesExpectedToWrite
            )
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = downloadTask.taskIdentifier
        let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200

        // Move out of temporary URLSession location synchronously before delegate returns!
        let tempStage = FileManager.default.temporaryDirectory.appendingPathComponent("localai-stage-\(UUID().uuidString).gguf")
        var stageError: String?
        if statusCode >= 400 {
            stageError = "Download failed (HTTP \(statusCode))."
        } else {
            do {
                try FileManager.default.moveItem(at: location, to: tempStage)
            } catch {
                stageError = error.localizedDescription
            }
        }

        Task { @MainActor [weak self] in
            guard let self, let fname = self.filenameByTaskID.removeValue(forKey: taskID) else {
                try? FileManager.default.removeItem(at: tempStage)
                return
            }
            self.tasksByFilename.removeValue(forKey: fname)
            self.activeDownloads.removeValue(forKey: fname)

            if let stageError {
                self.lastError = "\(fname): \(stageError)"
                try? FileManager.default.removeItem(at: tempStage)
                return
            }

            let dest = self.modelsDir.appendingPathComponent(fname)
            do {
                try FileManager.default.createDirectory(at: self.modelsDir, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.moveItem(at: tempStage, to: dest)
                self.lastCompletedFilename = fname
                self.onModelsChanged?()
            } catch {
                self.lastError = "Failed saving \(fname): \(error.localizedDescription)"
                try? FileManager.default.removeItem(at: tempStage)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError
        let isCancelled = nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
        let taskID = task.taskIdentifier
        Task { @MainActor [weak self] in
            guard let self, let fname = self.filenameByTaskID.removeValue(forKey: taskID) else { return }
            self.tasksByFilename.removeValue(forKey: fname)
            self.activeDownloads.removeValue(forKey: fname)
            if !isCancelled {
                self.lastError = "\(fname): \(error.localizedDescription)"
            }
        }
    }
}
