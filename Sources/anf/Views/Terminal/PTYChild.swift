import Foundation
import PTYHelper

/// The child process of one terminal: who may signal it, and until when.
///
/// Signalling and reaping share one lock, and the waiter observes the exit
/// WITHOUT reaping first (`pty_wait_exit`, WNOWAIT) — the zombie keeps the pid
/// reserved until we reap it under the lock. So a signal can never reach a pid
/// the OS has recycled for an unrelated process, including from the delayed
/// SIGKILL escalation and from a deinit on an arbitrary thread.
final class PTYChild: @unchecked Sendable {
    let pid: pid_t
    private let lock = NSLock()
    private var reaped = false

    init(pid: pid_t) {
        self.pid = pid
    }

    var hasExited: Bool {
        lock.lock(); defer { lock.unlock() }
        return reaped
    }

    /// Blocks until the child exits, reaps it and returns its exit code (-1 if
    /// it died from a signal). Call once, off the main thread.
    func waitAndReap() -> Int32 {
        pty_wait_exit(pid)
        lock.lock(); defer { lock.unlock() }
        let code = pty_reap(pid)
        reaped = true
        return code
    }

    /// Signal the child's process group (it called setsid(), so it leads a
    /// group named after its own pid) so same-group helpers die with it.
    /// No-op once reaped. Returns whether a signal was sent.
    @discardableResult
    func signal(_ sig: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !reaped else { return false }
        // The group doesn't exist in the instant between fork and the child's
        // setsid(); fall back to the bare pid so that window can't lose a kill.
        if Darwin.kill(-pid, sig) != 0 { _ = Darwin.kill(pid, sig) }
        return true
    }

    /// Hang up: SIGHUP — what a closing terminal conventionally sends, and
    /// unlike SIGTERM an interactive zsh/bash acts on it (forwarding it to its
    /// jobs). Anything still alive after `grace` is SIGKILLed so a child that
    /// ignores SIGHUP can't outlive its closed terminal. The timer holds only
    /// this object, so it works after the owning PTYProcess is gone.
    func hangUp(grace: TimeInterval) {
        guard signal(SIGHUP) else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) { [self] in
            signal(SIGKILL)
        }
    }
}
