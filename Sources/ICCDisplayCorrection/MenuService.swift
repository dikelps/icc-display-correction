import AppKit
import Darwin

@MainActor
final class MenuService {
    typealias Handler = @MainActor (UUID, CalibrationCommand) throws -> Void
    private let listener: DispatchSourceRead
    private let handler: Handler
    private var connections: [UUID: CalibrationChannel] = [:]

    init(handler: @escaping Handler) throws {
        self.handler = handler
        let fd = try CalibrationLink.open(pid: getpid(), server: true)
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        listener.setEventHandler { [weak self] in self?.accept(fd) }
        listener.setCancelHandler { Darwin.close(fd) }
        listener.resume()
    }

    func stop() {
        listener.cancel()
        unlink(CalibrationLink.endpoint(pid: getpid()))
        for channel in Array(connections.values) { channel.close() }
    }

    private func accept(_ listenerFD: Int32) {
        let fd = Darwin.accept(listenerFD, nil, nil)
        guard fd >= 0 else { return }
        guard let channel = CalibrationChannel(fd, peer: CalibrationLink.companionID) else { return }
        let id = UUID()
        connections[id] = channel
        channel.onMessage = { [weak self, weak channel] row in
            guard let self, let channel else { return }
            guard let command = try? JSONDecoder().decode(CalibrationCommand.self, from: row) else {
                channel.close()
                return
            }
            do {
                try self.handler(id, command)
                channel.send("")
            } catch { channel.send(error.localizedDescription) }
        }
        channel.onClose = { [weak self] in
            self?.connections[id] = nil
            try? self?.handler(id, .cancel)
        }
    }
}
