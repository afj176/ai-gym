import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Child processes that die with AI Gym, as OwnedModelProcess.cs's kill-on-close job makes them on Windows. macOS has
/// no job objects and no parent-death signal, so every model server, training run, runtime install and probe is started
/// through a small /bin/sh watchdog:
///
/// - the wrapper starts the program in the background and waits for it, exiting with its status;
/// - SIGTERM, SIGINT or SIGHUP sent to the wrapper (Process.terminate/interrupt) is passed on to the program;
/// - a watcher, which ignores those signals, checks once a second that AI Gym is alive and that the wrapper is still the
///   program's parent (a killed wrapper may linger unreaped, so `ps` is asked rather than `kill -0` alone). When either is
///   gone (AI Gym quit, crashed or was force-quit, or the wrapper was SIGKILLed) it sends SIGTERM to the program, waits
///   up to five seconds and then sends SIGKILL.
///
/// Once the program has started (with the caller's streams) the wrapper silences its own standard error: macOS's /bin/sh is
/// bash 3.2, which would otherwise report the killed watcher after the program's last line.
///
/// When the wrapper leads its own process group (Foundation starts children that way) the signals go to the whole group,
/// so helpers the program started (pip, data loader workers) stop with it; otherwise to the program alone.
public enum OwnedProcess {
    static let script = """
    app=$1; shift
    wrapper=$$
    stop() {
      if kill -0 "-$wrapper" 2>/dev/null; then kill "-$1" "-$wrapper" 2>/dev/null; else kill "-$1" "$child" 2>/dev/null; fi
    }
    "$@" &
    child=$!
    exec 2>/dev/null
    (
      trap '' TERM INT HUP
      owned() {
        kill -0 "$app" 2>/dev/null && kill -0 "$wrapper" 2>/dev/null && kill -0 "$child" 2>/dev/null || return 1
        set -- $(ps -o ppid= -p "$child" 2>/dev/null)
        [ $# -eq 0 ] || [ "$1" = "$wrapper" ]
      }
      while owned; do sleep 1; done
      if kill -0 "$child" 2>/dev/null; then
        stop TERM
        n=0
        while [ $n -lt 10 ] && kill -0 "$child" 2>/dev/null; do sleep 0.5; n=$((n+1)); done
        stop KILL
      fi
    ) </dev/null >/dev/null 2>&1 &
    watcher=$!
    stopping=
    forward() { if [ -z "$stopping" ]; then stopping=1; stop "$1"; fi; }
    trap 'forward TERM' TERM
    trap 'forward INT' INT
    trap 'forward HUP' HUP
    while :; do
      wait "$child"; status=$?
      kill -0 "$child" 2>/dev/null || break
    done
    kill -9 "$watcher" 2>/dev/null
    exit $status
    """

    public static let shell = "/bin/sh"

    /// A Process that runs `executable` with `arguments` under the watchdog, ready for its directory, environment and
    /// standard streams to be set and for `run()`. `parent` is the process whose exit ends the program (AI Gym itself;
    /// checks pass a stand-in). Throws when the executable does not exist, as Process.run() would.
    public static func make(_ executable: String, _ arguments: [String], parent: Int32 = ProcessInfo.processInfo.processIdentifier) throws -> Process {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: executable, NSLocalizedDescriptionKey: "\(executable) is not an executable file."])
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-c", script, "aigym-owned", String(parent), executable] + arguments
        return process
    }

    /// SIGKILL for a program started by `make`: the wrapper's whole process group when it leads one, otherwise the
    /// wrapper, whose watcher then stops the program.
    public static func forceKill(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 0, process.isRunning else { return }
        if getpgid(pid) == pid { _ = kill(-pid, SIGKILL) } else { _ = kill(pid, SIGKILL) }
    }
}
