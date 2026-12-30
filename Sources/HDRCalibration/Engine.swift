import Foundation

struct EngineEvent: Decodable {
    let event: String
    var message, path, stage: String?
    var count, total: Int?
    var nits, reference, ceiling, peak, black, median, maximum: Double?
    var rgb, xy: [Double]?
    var clipped: Bool?
}

/// A fresh worker owns the meter for one adjustment or measurement. Pipe
/// closure also stops the worker if the windowed app exits unexpectedly.
@MainActor
final class Engine {
    private let process = Process()
    private let input = Pipe()
    private var ended = false
    var onEvent: ((EngineEvent) -> Void)?
    var onExit: ((Int32, String) -> Void)?

    func start(arguments: [String]) throws {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Engine/ColorEngine")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw DisplayIssue("The measurement engine is missing. Reinstall HDR Calibration.")
        }
        let output = Pipe()
        process.executableURL = helper
        process.arguments = arguments
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(),
            "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8",
            "VECLIB_MAXIMUM_THREADS": "3", "OPENBLAS_NUM_THREADS": "2", "OMP_NUM_THREADS": "2"
        ]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let process = self.process
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            var last = ""
            let decoder = JSONDecoder()
            while true {
                let next = output.fileHandleForReading.availableData
                if next.isEmpty { break }
                buffer.append(next)
                while let end = buffer.firstIndex(of: 10) {
                    let row = buffer[..<end]
                    if let event = try? decoder.decode(EngineEvent.self, from: row) {
                        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
                    } else if !row.isEmpty {
                        last = String(decoding: row.suffix(400), as: UTF8.self)
                    }
                    buffer.removeSubrange(...end)
                }
            }
            process.waitUntilExit()
            let detail = last
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.ended = true
                try? self.input.fileHandleForWriting.close()
                self.onExit?(process.terminationStatus, detail)
            }
        }
    }

    func send(_ command: String) {
        guard !ended, process.isRunning else { return }
        try? input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
    }

    func cancel() {
        guard !ended, process.isRunning else { return }
        send("cancel")
        // Allow the normal worker exit path to close both the renderer and meter.
        let p = process
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if p.isRunning {
                let pid = p.processIdentifier
                if pid > 1 && getpgid(pid) == pid { kill(-pid, SIGTERM) }
                else { p.terminate() }
            }
        }
    }
}
