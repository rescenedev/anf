import Foundation
import PTYHelper

/// Manages a POSIX pseudo-terminal running a child process.
/// Uses a C helper for fork/exec so Swift's fork() restriction is bypassed.
///
/// Threading: this class is a main-thread facade. The master fd lives in
/// `PTYChannel` (its own serial queue — nothing here ever touches the fd) and
/// the pid in `PTYChild` (lock-protected), so no call below can block the main
/// thread on a child that stopped reading or race a close.
final class PTYProcess {
    /// One coalesced chunk of child output, on main. Call `ack` once the chunk
    /// has been consumed; the next chunk — and, under load, further reading
    /// from the pty — waits for it (backpressure, see `PTYOutputFlow`).
    var onOutput: ((_ data: Data, _ ack: @escaping () -> Void) -> Void)?
    var onExit: ((Int32) -> Void)?
    /// Input was dropped because the child hasn't read megabytes of earlier
    /// input (`PTYWriteBuffer.defaultCapacity`). Called on main.
    var onInputRefused: (() -> Void)?

    /// How long a hung-up child gets to exit before SIGKILL.
    var killGrace: TimeInterval = 2

    private var channel: PTYChannel?
    private var child: PTYChild?

    /// The child's pid while it may still be alive, else nil.
    var runningPID: pid_t? {
        guard let child, !child.hasExited else { return nil }
        return child.pid
    }

    deinit {
        // Safety net for a terminal dropped without kill() (its view simply
        // deallocated): never leave the shell running with its master open.
        // Both objects outlive us for as long as their queued work needs.
        child?.hangUp(grace: killGrace)
        channel?.close()
    }

    // MARK: - Spawn

    /// Returns false when the pty or the fork could not be created.
    @discardableResult
    func spawn(executable: String, args: [String], environment: [String: String]? = nil,
               cwd: String? = nil, cols: Int = 80, rows: Int = 24) -> Bool {
        guard channel == nil else { return false }   // one child per instance
        // Build env: inherit current process environment, then layer extras.
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        if let extra = environment { extra.forEach { env[$0] = $1 } }

        let envList = env.map { "\($0)=\($1)" }
        let allArgs = [executable] + args
        var cArgv: [UnsafeMutablePointer<CChar>?] = allArgs.map { strdup($0) } + [nil]
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envList.map { strdup($0) } + [nil]
        let cExe = strdup(executable)!
        var childPid: pid_t = -1

        // Invoke pty_spawn, bridging optional cwd to UnsafePointer<CChar>?
        func doSpawn(cwdPtr: UnsafePointer<CChar>?) -> Int32 {
            cArgv.withUnsafeMutableBufferPointer { av in
                cEnvp.withUnsafeMutableBufferPointer { ev in
                    pty_spawn(cExe, av.baseAddress!, ev.baseAddress!, cwdPtr,
                              UInt16(cols), UInt16(rows), &childPid)
                }
            }
        }
        let master: Int32
        if let cwdStr = cwd {
            master = cwdStr.withCString { doSpawn(cwdPtr: $0) }
        } else {
            master = doSpawn(cwdPtr: nil)
        }

        free(cExe)
        cArgv.forEach { if let p = $0 { free(p) } }
        cEnvp.forEach { if let p = $0 { free(p) } }

        guard master >= 0 else { return false }
        let channel = PTYChannel(fd: master)
        let child = PTYChild(pid: childPid)
        self.channel = channel
        self.child = child
        channel.start(
            deliver: { [weak self] data, ack in
                // No consumer (terminal already gone): ack so the channel
                // doesn't hold the chunk — and the paused pty — forever.
                guard let self, let onOutput = self.onOutput else { ack(); return }
                onOutput(data, ack)
            },
            onInputRefused: { [weak self] in self?.onInputRefused?() })
        watchExit(of: child)
        return true
    }

    // MARK: - I/O

    /// Queue input for the child. Returns immediately: the bytes are written by
    /// the channel as the child reads, in order (see `PTYWriteBuffer`).
    func write(_ data: Data) {
        channel?.write(data)
    }

    func write(_ string: String) {
        write(Data(string.utf8))
    }

    func resize(cols: Int, rows: Int) {
        channel?.resize(cols: cols, rows: rows)
    }

    /// End the session: hang up the child (SIGHUP to its process group, SIGKILL
    /// after `killGrace` if it is still alive) and close the master. Idempotent.
    func kill() {
        child?.hangUp(grace: killGrace)
        channel?.close()
    }

    // MARK: - Internals

    private func watchExit(of child: PTYChild) {
        // A dedicated thread, not a GCD worker: waitpid parks for the whole
        // life of the shell, and a pool thread blocked that long per terminal
        // starves the global queue the rest of the app shares.
        let waiter = Thread { [weak self] in
            let code = child.waitAndReap()
            DispatchQueue.main.async {
                // `child` is already marked reaped (under its lock, before the
                // pid could be recycled), so a later kill() is a no-op.
                self?.onExit?(code)
            }
        }
        waiter.name = "com.anf.pty.wait"
        waiter.start()
    }
}
