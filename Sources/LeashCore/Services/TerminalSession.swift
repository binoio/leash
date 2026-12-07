import Darwin
import Foundation

public final class NativeTerminalSession {
    public let sessionId: String
    public let mode: String // "rw" or "ro"
    public let title: String

    private var masterFd: Int32 = -1
    private var childPid: pid_t = -1
    private var readSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "io.binoio.leash.pty")
    private var scrollback = Data()
    private let maxScrollback = 32 * 1024
    private var pendingOut = Data()
    private var flushTimer: DispatchSourceTimer?
    private var stopped = false
    private var active = true
    private var hasActiveLeader = false
    private var startedAt: TimeInterval = 0
    private var headlessProbeReplies = 0
    private let oscScanner = TerminalOSCScanner()

    private let onOutput: (Data) -> Void
    private let onOSCEvent: (TerminalOSCEvent) -> Void
    private let onExit: (Int32) -> Void

    public init(
        sessionId: String = CollarCrypto.randomBase64URL(byteCount: 8),
        mode: String,
        title: String,
        onOutput: @escaping (Data) -> Void,
        onOSCEvent: @escaping (TerminalOSCEvent) -> Void = { _ in },
        onExit: @escaping (Int32) -> Void
    ) {
        self.sessionId = sessionId
        self.mode = mode
        self.title = title
        self.onOutput = onOutput
        self.onOSCEvent = onOSCEvent
        self.onExit = onExit
    }

    public func start(shellPath: String = "/bin/zsh", arguments: [String] = ["-i"], cols: UInt16 = 100, rows: UInt16 = 30) throws {
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        var master: Int32 = -1
        let pid = forkpty(&master, nil, nil, &ws)

        if pid < 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "forkpty() failed with errno \(errno)"
            ])
        }

        if pid == 0 {
            // Child process
            setenv("TERM", "xterm-256color", 1)
            setenv("COLORTERM", "truecolor", 1)
            if let home = getenv("HOME") {
                chdir(home)
            }
            let argvStrings = [shellPath] + arguments
            var cArgs = argvStrings.map { strdup($0) }
            cArgs.append(nil)
            execv(shellPath, &cArgs)
            _exit(127)
        }

        self.masterFd = master
        self.childPid = pid
        self.startedAt = Date().timeIntervalSince1970
        self.headlessProbeReplies = 0

        let flags = fcntl(master, F_GETFL)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)

        let src = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        src.setEventHandler { [weak self] in
            self?.handleReadable()
        }
        src.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.masterFd >= 0 {
                close(self.masterFd)
                self.masterFd = -1
            }
        }
        self.readSource = src
        src.resume()
    }

    public func writeInput(_ data: Data) {
        queue.async { [weak self] in
            guard let self, self.masterFd >= 0, !self.stopped else { return }
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                while offset < data.count {
                    let n = Darwin.write(self.masterFd, base.advanced(by: offset), data.count - offset)
                    if n <= 0 { break }
                    offset += n
                }
            }
        }
    }

    public func resize(cols: Int, rows: Int) {
        queue.async { [weak self] in
            guard let self, self.masterFd >= 0, !self.stopped else { return }
            let c = UInt16(max(20, min(400, cols)))
            let r = UInt16(max(5, min(200, rows)))
            var ws = winsize(ws_row: r, ws_col: c, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(self.masterFd, TIOCSWINSZ, &ws)
            if self.childPid > 0 {
                _ = killpg(self.childPid, SIGWINCH)
            }
        }
    }

    public func setActive(_ isActive: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.active = isActive
            if !isActive {
                self.flushTimer?.cancel()
                self.flushTimer = nil
                self.pendingOut.removeAll(keepingCapacity: true)
            }
        }
    }

    public func setHasActiveLeader(_ hasLeader: Bool) {
        queue.async { [weak self] in
            self?.hasActiveLeader = hasLeader
        }
    }

    public func flushNow() {
        queue.sync {
            flushPending()
        }
    }

    public func snapshotScrollback() -> Data {
        queue.sync {
            flushPending()
            return scrollback
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.teardown(sendTerminate: true)
        }
    }

    private func writeRawLocked(_ data: Data) {
        guard masterFd >= 0, !stopped else { return }
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(self.masterFd, base.advanced(by: offset), data.count - offset)
                if n <= 0 { break }
                offset += n
            }
        }
    }

    private func handleReadable() {
        guard masterFd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(masterFd, &buf, buf.count)
            if n > 0 {
                let chunk = Data(buf[0..<n])
                scrollback.append(chunk)
                if scrollback.count > maxScrollback {
                    scrollback = trimTerminalScrollback(scrollback, maxBytes: maxScrollback)
                }
                for ev in oscScanner.feed(chunk) {
                    onOSCEvent(ev)
                }
                if !hasActiveLeader && headlessProbeReplies < 3 && (Date().timeIntervalSince1970 - startedAt) <= 5.0 {
                    for reply in detectStatelessTerminalQueries(chunk) {
                        guard headlessProbeReplies < 3 else { break }
                        headlessProbeReplies += 1
                        writeRawLocked(reply)
                    }
                }
                guard active else { continue }
                pendingOut.append(chunk)
                // Batch output into ~8 frames/s at most: each frame costs an envelope, and a
                // full-screen redraw (top, vim) arrives as many small writes.
                if pendingOut.count >= 32 * 1024 {
                    flushPending()
                } else if flushTimer == nil {
                    let t = DispatchSource.makeTimerSource(queue: queue)
                    t.schedule(deadline: .now() + .milliseconds(120))
                    t.setEventHandler { [weak self] in self?.flushPending() }
                    t.resume()
                    flushTimer = t
                }
            } else if n == 0 {
                teardown(sendTerminate: false)
                break
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                teardown(sendTerminate: false)
                break
            }
        }
    }

    private func flushPending() {
        flushTimer?.cancel()
        flushTimer = nil
        guard !pendingOut.isEmpty else { return }
        let batch = pendingOut
        pendingOut = Data()
        onOutput(batch)
    }

    private func teardown(sendTerminate: Bool) {
        guard !stopped else { return }
        stopped = true
        flushPending()
        readSource?.cancel()
        readSource = nil

        var status: Int32 = 0
        if childPid > 0 {
            if sendTerminate {
                _ = killpg(childPid, SIGTERM)
            }
            _ = waitpid(childPid, &status, WNOHANG)
            childPid = -1
        }
        let exitCode: Int32 = (status & 0x7f) == 0 ? ((status >> 8) & 0xff) : 0
        onExit(exitCode)
    }
}
