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

    /// `zsh -lc <script>`, sortie découpée en lignes ; nil si le shell ne répond pas en 10 s.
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
        if done.wait(timeout: .now() + 10) == .timedOut {
            process.terminate()
            return nil
        }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }
}
#endif
