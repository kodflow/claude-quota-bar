#if os(macOS)
import Foundation

/// PATH du shell de login : une app lancée par le Finder n'a pas le PATH de l'utilisateur, et
/// `op` peut être installé ailleurs que dans les emplacements habituels.
enum LoginShell {
    /// PATH du shell de login, nil en cas d'échec (10 s au plus).
    static func loginPath() async -> String? {
        await Task.detached { () -> String? in
            guard let lines = runLoginShell("printf '%s\\n' \"$PATH\""), let path = lines.last, path.contains("/") else {
                return nil
            }
            return path
        }.value
    }

    /// Délai unique pour la fin du shell ET la lecture complète de sa sortie.
    static let timeout: TimeInterval = 10

    /// `zsh -lc <script>`, sortie découpée en lignes ; nil si le shell ne répond pas, ou si sa
    /// sortie reste ouverte (enfant en arrière-plan qui l'a héritée), dans le délai.
    private static func runLoginShell(_ script: String) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        // Lecture en parallèle : une sortie abondante ne bloque pas le shell.
        let output = ShellOutput()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            output.set(pipe.fileHandleForReading.readDataToEndOfFile())
            readDone.signal()
        }
        let deadline = DispatchTime.now() + timeout
        guard done.wait(timeout: deadline) == .success else {
            process.terminate()
            return nil
        }
        guard readDone.wait(timeout: deadline) == .success else { return nil }
        let text = String(decoding: output.get(), as: UTF8.self)
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }
}

private final class ShellOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}
#endif
