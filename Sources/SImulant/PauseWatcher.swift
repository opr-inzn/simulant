import Foundation

// A second SImulant process that runs only while agents are paused. It waits for SImulant to be gone and then continues them,
// so a force quit or a crash, where SImulant cannot do that itself, leaves no agent stopped.
@MainActor
final class PauseWatcher {
    nonisolated private static let argument = "--continue-paused"
    private var process: Process?
    // The watcher reads from this pipe. macOS closes it however SImulant ends.
    private var pipe: Pipe?

    func start(_ list: URL) {
        guard process?.isRunning != true, let executable = Bundle.main.executableURL else { return }
        let process = Process(), pipe = Pipe()
        process.executableURL = executable
        process.arguments = [Self.argument, list.path]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        self.process = process
        self.pipe = pipe
    }

    // The list is gone by now, so the watcher finds nothing to continue and exits.
    func stop() {
        try? pipe?.fileHandleForWriting.close()
        pipe = nil
        process = nil
    }

    // True when this process was started as the watcher, after its work is done.
    nonisolated static func runIfAsked() -> Bool {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, arguments[1] == argument else { return false }
        // What ends SImulant by name reaches the watcher too, and it has to outlive SImulant.
        for name in [SIGTERM, SIGINT, SIGHUP] { signal(name, SIG_IGN) }
        _ = try? FileHandle.standardInput.readToEnd()
        // The list stays, and the next launch clears it.
        StoppedProc.continueAll(StoppedProc.load(URL(fileURLWithPath: arguments[2])))
        return true
    }
}
