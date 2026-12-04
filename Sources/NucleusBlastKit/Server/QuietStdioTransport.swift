import Darwin
import Foundation
import Logging
import MCP

/// L'entrée et la sortie du serveur, sans attente active (11/11/2026).
///
/// Le transport de la bibliothèque MCP met l'entrée en mode non bloquant et la relit toutes les 10 ms : 100 réveils par
/// seconde, 0,2 s de calcul toutes les 30 s (mesuré) pour un serveur qui ne fait rien. Or chaque session d'un agent lance son
/// propre serveur, qu'elle se serve de Logic ou non. Principe : un serveur qui ne sert pas ne doit rien consommer,
/// sur aucun Mac. Ici, un fil à part attend en lecture BLOQUANTE : aucun réveil entre deux messages.
actor QuietStdioTransport: Transport {
    nonisolated let logger = Logger(label: "nucleus.transport.stdio", factory: { _ in SwiftLogNoOpLogHandler() })

    private let stream: AsyncThrowingStream<Data, Swift.Error>
    private let continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    private var connected = false

    init() {
        var made: AsyncThrowingStream<Data, Swift.Error>.Continuation!
        stream = AsyncThrowingStream { made = $0 }
        continuation = made
    }

    func connect() async throws {
        guard !connected else { return }
        QuietStdioTransport.makeBlocking(STDIN_FILENO)
        QuietStdioTransport.makeBlocking(STDOUT_FILENO)
        connected = true
        let continuation = self.continuation
        let reader = Thread {
            var pending = Data()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
                if count == 0 { continuation.finish(); return }                     // fin de l'entrée : le client est parti
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN { QuietStdioTransport.makeBlocking(STDIN_FILENO); continue }
                    continuation.finish(throwing: MCPError.internalError("stdin read failed (errno \(errno))"))
                    return
                }
                pending.append(contentsOf: buffer[0..<count])
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = pending[pending.startIndex..<newline]
                    pending = Data(pending[pending.index(after: newline)...])
                    if !line.isEmpty { continuation.yield(Data(line)) }
                }
            }
        }
        reader.name = "nucleus-blast.stdin"
        reader.start()
    }

    func disconnect() async {
        guard connected else { return }
        connected = false
        continuation.finish()
    }

    func send(_ data: Data) async throws {
        guard connected else { throw MCPError.internalError("transport not connected") }
        var message = data
        message.append(0x0A)
        try message.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(STDOUT_FILENO, base + offset, raw.count - offset)
                if written > 0 { offset += written; continue }
                if written < 0, errno == EINTR { continue }
                if written < 0, errno == EAGAIN { QuietStdioTransport.makeBlocking(STDOUT_FILENO); continue }
                throw MCPError.internalError("stdout write failed (errno \(errno))")
            }
        }
    }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> { stream }

    /// Retire le mode non bloquant s'il a été hérité : la lecture doit dormir tant que rien n'arrive.
    static func makeBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0, flags & O_NONBLOCK != 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
    }
}
