import Foundation
import os

/// SSH session that runs `/usr/bin/ssh` on a pseudo-terminal.
///
/// Security: the stored password is never written to disk, never passed as a
/// process argument (so it never appears in `ps aux`), and no askpass helper is
/// used. Instead the child ssh is given the PTY slave as its **controlling
/// terminal** (see `PTYProcess`), so ssh prints its normal `Password:` prompt on
/// the terminal; we detect that prompt in the PTY output and write the password
/// to the PTY in-memory, exactly once. The password reference is dropped
/// immediately afterwards.
final class SSHSession: SessionProtocol {
    let id = UUID()
    let profileId: UUID
    let profileName: String
    let protocolType: ProtocolType = .ssh
    weak var delegate: SessionDelegate?

    private(set) var status: SessionStatus = .disconnected {
        didSet {
            delegate?.sessionDidChangeStatus(self, status: status)
        }
    }

    private var pty = PTYProcess()
    private var timeoutWorkItem: DispatchWorkItem?
    private var connectedWorkItem: DispatchWorkItem?

    private let host: String
    private let port: Int
    private let username: String
    /// Held only until written to the PTY in response to ssh's password prompt
    /// or until the session promotes to `.connected` (e.g. via SSH key/agent),
    /// then nilled so unused credentials do not remain in memory. Lock-guarded
    /// because it is read on the PTY read queue, cleared on the main queue
    /// after the post-spawn grace window, and re-seeded on reconnect.
    private let passwordLock: OSAllocatedUnfairLock<String?>
    private var password: String? {
        get { passwordLock.withLock { $0 } }
        set { passwordLock.withLock { $0 = newValue } }
    }
    let effectiveKeyPath: String
    /// Set at construction when `SSHKeyValidator` rejects the profile's
    /// configured key (bad permissions, path traversal, missing file, …).
    /// `connect()` checks this before spawning ssh so a rejected key fails
    /// fast and visibly instead of silently falling back to the agent.
    private let keyValidationError: String?

    /// Direct byte feed handler for SwiftTerm — bypasses string conversion.
    var terminalFeedHandler: ((Data) -> Void)?

    /// Overall connection timeout in seconds.
    private static let connectionTimeoutSeconds: Double = 15
    /// Delay after spawn before we declare `.connected`, giving auth a chance to
    /// fail (and the exit handler to surface a real error) first.
    private static let postSpawnGraceSeconds: Double = 1.5

    /// Password prompt detector with end-anchored matching.
    private var detector = PasswordPromptDetector()
    /// True once the password has been written, or once we've decided no prompt
    /// will be answered. Touched only on the read queue.
    private var passwordHandled = false

    /// Whether PTY output is still scanned for password/passphrase prompts.
    /// Armed just before ssh is spawned and cleared once the session is
    /// promoted to `.connected` or torn down: ssh only prompts before
    /// authentication, and scanning an interactive shell afterwards would
    /// misfire on remote programs that print their own "passphrase:"
    /// prompts (ssh-keygen, gpg). Lock-protected because it is cleared on
    /// the main queue and read on the read queue.
    private let promptScanEnabled = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// Bounded ring of the most recent PTY output, used only to classify a
    /// non-zero exit via `diagnose(...)` — never shown to the user verbatim.
    /// Appended from the read queue, read from the main-queue exit handler,
    /// hence the lock (VNCSession uses the same primitive for state that
    /// crosses those two threads).
    private let recentOutputLock = OSAllocatedUnfairLock<String>(initialState: "")
    private static let recentOutputMaxChars = 4096

    init(profile: ConnectionProfile, password: String?) {
        self.profileId = profile.id
        self.profileName = profile.name
        self.host = profile.host
        self.port = profile.port
        self.username = profile.username
        self.passwordLock = OSAllocatedUnfairLock(initialState: password)

        if !profile.sshKeyPath.isEmpty {
            do {
                self.effectiveKeyPath = try SSHKeyValidator.validate(profile.sshKeyPath, isUserSelected: true)
                self.keyValidationError = nil
            } catch {
                AppLogger.shared.log("SSH key validation failed: \(error.localizedDescription)", level: .warning, profileId: profile.id, component: "SSHSession")
                self.effectiveKeyPath = ""
                self.keyValidationError = "SSH key \(profile.sshKeyPath) can't be used: \(error.localizedDescription)"
            }
        } else {
            self.effectiveKeyPath = ""
            self.keyValidationError = nil
        }
    }

    deinit {
        password = nil
        cleanupAllResources()
    }

    func connect() {
        guard status != .connected && status != .connecting else { return }
        if let keyValidationError {
            status = .error(keyValidationError)
            AppLogger.shared.log("SSH: \(keyValidationError)", level: .error, sessionId: id, profileId: profileId, component: "SSHSession")
            return
        }
        status = .connecting
        AppLogger.shared.log("SSH: Connecting to \(hostDescription)", sessionId: id, profileId: profileId, component: "SSHSession")
        startConnectionTimeout()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.startSSHProcess()
        }
    }

    func disconnect() {
        AppLogger.shared.log("SSH: Disconnecting from \(host)", sessionId: id, profileId: profileId, component: "SSHSession")
        cleanupAllResources()
        DispatchQueue.main.async { [weak self] in
            self?.status = .disconnected
        }
    }

    func reconnect() {
        disconnect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.connect()
        }
    }

    func setPasswordForReconnect(_ password: String?) {
        self.password = password
    }

    func sendInput(_ data: Data) {
        pty.write(data)
    }

    func resize(cols: Int, rows: Int) {
        pty.resize(cols: cols, rows: rows)
    }

    // MARK: - Sleep/wake health probe (ISSUE-027c, additive only)

    /// Read-only liveness signal for `ConnectionManager.probeSessionHealth()`.
    /// True while the child ssh process still exists (`kill(pid, 0)`
    /// succeeds); false when it was never launched or has been terminated.
    /// This only proves the process is alive, not that the TCP connection
    /// survived sleep — a live-but-broken connection is still caught by
    /// ssh's own keepalive (`ServerAliveInterval=30`) and the EOF handler.
    var isProcessAlive: Bool {
        let childPid = pty.pid
        guard childPid > 0 else { return false }
        return kill(childPid, 0) == 0
    }

    /// Marks a `.connected` session whose child died across sleep as lost.
    /// Tears down the PTY, then surfaces `.error` (instead of a silent
    /// `.disconnected`) so the tab shows what happened. No-op unless the
    /// session is `.connected`. Call on the main thread:
    /// `ConnectionManager.probeSessionHealth()` runs there via the wake
    /// handler in `RemminaMacApp.AppDelegate`, matching every other direct
    /// `status` assignment on this type.
    func markConnectionLost() {
        guard status == .connected else { return }
        cleanupAllResources()
        status = .error("Connection lost during sleep")
    }

    // MARK: - Arguments Builder (ISSUE-001 & ISSUE-022)

    /// Pure function to build the command-line arguments for `/usr/bin/ssh`.
    static func buildArguments(
        host: String,
        port: Int,
        username: String,
        sshKeyPath: String
    ) -> [String] {
        var args: [String] = [
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-o", "NumberOfPasswordPrompts=1",
        ]

        if !sshKeyPath.isEmpty && FileManager.default.fileExists(atPath: sshKeyPath) {
            args.append(contentsOf: ["-i", sshKeyPath])
        }

        if port != 22 {
            args.append(contentsOf: ["-p", "\(port)"])
        }

        // Option terminator before destination to prevent option injection (ISSUE-022)
        args.append("--")

        let destination = username.isEmpty ? host : "\(username)@\(host)"
        args.append(destination)

        return args
    }

    // MARK: - Private

    private var hostDescription: String {
        let user = username.isEmpty ? "" : "\(username)@"
        return "\(user)\(HostnameValidator.formatHostPort(host: host, port: port))"
    }

    // MARK: - Timers

    private func startConnectionTimeout() {
        timeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if self.status == .connecting {
                    self.status = .error("Connection timed out after \(Int(SSHSession.connectionTimeoutSeconds))s — check host and network")
                    AppLogger.shared.log("SSH: Connection timeout for \(self.host)", level: .error, sessionId: self.id, profileId: self.profileId, component: "SSHSession")
                    self.cleanupAllResources()
                }
            }
        }
        timeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + SSHSession.connectionTimeoutSeconds, execute: work)
    }

    private func cancelConnectionTimeout() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
    }

    /// After a short grace window, if we're still `.connecting` promote to
    /// `.connected`. If the process exited first (auth failure, unreachable
    /// host) the exit handler will have set an error instead.
    private func schedulePostSpawnGrace() {
        connectedWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard self.status == .connecting else { return }
                self.cancelConnectionTimeout()
                // Authentication is behind us: any later "password:" or
                // "passphrase:" text is the remote shell's business, and any
                // unused stored password (e.g. when key/agent auth succeeded)
                // should no longer remain in memory.
                self.promptScanEnabled.withLock { $0 = false }
                self.password = nil
                self.status = .connected
                AppLogger.shared.log("SSH: Connected to \(self.host)", sessionId: self.id, profileId: self.profileId, component: "SSHSession")
            }
        }
        connectedWorkItem = work
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + SSHSession.postSpawnGraceSeconds, execute: work)
    }

    // MARK: - Cleanup

    /// Cancels timers and terminates the child, and closes the PTY (ISSUE-009 / ISSUE-010).
    private func cleanupAllResources() {
        cancelConnectionTimeout()
        connectedWorkItem?.cancel()
        connectedWorkItem = nil
        promptScanEnabled.withLock { $0 = false }
        pty.terminate()
        pty.closeMaster()
    }

    // MARK: - Process launch

    private func startSSHProcess() {
        let path = "/usr/bin/ssh"

        // Ensure previous pty is cleanly terminated/closed and create a fresh instance (ISSUE-010)
        pty.terminate()
        pty.closeMaster()
        pty = PTYProcess()

        let args = Self.buildArguments(
            host: host,
            port: port,
            username: username,
            sshKeyPath: effectiveKeyPath
        )

        if !effectiveKeyPath.isEmpty && FileManager.default.fileExists(atPath: effectiveKeyPath) {
            AppLogger.shared.log("SSH: Using key authentication", sessionId: id, profileId: profileId, component: "SSHSession")
        }

        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env.removeValue(forKey: "SSH_ASKPASS")
        env.removeValue(forKey: "SSH_ASKPASS_REQUIRE")
        env.removeValue(forKey: "DISPLAY")

        AppLogger.shared.log("SSH: Connecting to \(hostDescription)", sessionId: id, profileId: profileId, component: "SSHSession")

        passwordHandled = false
        detector.reset()
        recentOutputLock.withLock { $0 = "" }
        promptScanEnabled.withLock { $0 = true }

        do {
            let readQueue = DispatchQueue.global(qos: .userInteractive)
            try pty.launch(path: path, args: args, env: env, onExit: { [weak self] code in
                self?.handleProcessExit(code)
            }, readQueue: readQueue, onData: { [weak self] data in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    self.terminalFeedHandler?(data)
                }
                self.recordRecentOutput(data)
                self.handlePossiblePasswordPrompt(in: data, on: readQueue)
            }, onEOF: { [weak self] in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    if self.status == .connected {
                        self.status = .disconnected
                        AppLogger.shared.log("SSH: Connection lost to \(self.host)", sessionId: self.id, profileId: self.profileId, component: "SSHSession")
                        self.cleanupAllResources()
                    }
                }
            })
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.cancelConnectionTimeout()
                self.status = .error("Failed to start SSH — \(error.localizedDescription)")
                AppLogger.shared.log("SSH: Failed to start process: \(error.localizedDescription)", level: .error, sessionId: self.id, profileId: self.profileId, component: "SSHSession")
            }
            return
        }

        schedulePostSpawnGrace()
    }

    /// Invoked on the main queue when the ssh process exits (already reaped).
    private func handleProcessExit(_ exitCode: Int32) {
        cancelConnectionTimeout()
        connectedWorkItem?.cancel()
        let statusBeforeExit = status
        if statusBeforeExit != .disconnected {
            if case .error = statusBeforeExit {
                // A more specific error (e.g. a passphrase-protected key,
                // surfaced by handlePassphrasePrompt) already won; don't
                // clobber it with a generic exit-code message. Mirrors
                // VNCSession.fail(_:), which never overwrites an existing
                // .error.
            } else if exitCode != 0 {
                let recentOutput = recentOutputLock.withLock { $0 }
                status = .error(Self.diagnose(exitCode: exitCode, recentOutput: recentOutput, wasConnecting: statusBeforeExit == .connecting))
            } else {
                status = .disconnected
            }
            AppLogger.shared.log("SSH: Process terminated for \(host) (exit \(exitCode))", sessionId: id, profileId: profileId, component: "SSHSession")
        }
        pty.closeMaster()
    }

    // MARK: - PTY reading + password-prompt detection

    /// Detects ssh's password and passphrase prompts. A password prompt gets
    /// the stored password written back only when the detector matches AND
    /// echoEnabled == false (ISSUE-005). A passphrase prompt (key-based auth
    /// with no passphrase support) is fatal — see `handlePassphrasePrompt()`.
    private func handlePossiblePasswordPrompt(in chunk: Data, on queue: DispatchQueue) {
        guard !passwordHandled, promptScanEnabled.withLock({ $0 }) else { return }

        detector.append(chunk)

        if detector.classify() == .passphrase {
            passwordHandled = true
            handlePassphrasePrompt()
            return
        }

        // No stored password: there is nothing to answer a password prompt
        // with, but keep scanning — a passphrase prompt (handled above) can
        // still arrive after banner or known_hosts lines. Marking the prompt
        // handled here would stop scanning after the very first chunk.
        guard let pwd = password, !pwd.isEmpty else { return }

        guard detector.matches() else { return }

        // Check echo status
        if pty.echoEnabled() == false {
            deliverPassword(pwd)
        } else {
            // Prompt matched but echo might still be switching; schedule a 100ms re-check (ISSUE-005)
            queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self = self, !self.passwordHandled, let p = self.password else { return }
                if self.pty.echoEnabled() == false && self.detector.matches() {
                    self.deliverPassword(p)
                }
            }
        }
    }

    private func deliverPassword(_ pwd: String) {
        passwordHandled = true
        pty.write(Data((pwd + "\n").utf8))
        self.password = nil
        detector.reset()
    }

    /// A configured key needs a passphrase to unlock it, and this app has no
    /// passphrase support yet. Left alone, ssh just sits at the prompt until
    /// it eventually gives up and the user sees a bare "Permission denied
    /// (publickey)" with no indication why. Terminate now and say exactly
    /// what's wrong and how to fix it.
    private func handlePassphrasePrompt() {
        let keyPath: String
        if !effectiveKeyPath.isEmpty {
            keyPath = effectiveKeyPath
        } else if let extracted = Self.extractQuotedKeyPath(from: detector.window) {
            keyPath = extracted
        } else {
            keyPath = "the SSH key"
        }
        let message = "Key \(keyPath) is passphrase-protected and not loaded in ssh-agent. Run: ssh-add --apple-use-keychain \(keyPath)"

        cleanupAllResources()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.status = .error(message)
            AppLogger.shared.log("SSH: \(message)", level: .error, sessionId: self.id, profileId: self.profileId, component: "SSHSession")
        }
    }

    /// Extracts the single-quoted path from ssh's passphrase prompt, e.g.
    /// `Enter passphrase for key '/Users/x/.ssh/id_ed25519':` -> the text
    /// between the quotes. Returns nil if no quoted path is present.
    private static func extractQuotedKeyPath(from window: Data) -> String? {
        guard let text = String(data: window, encoding: .utf8) else { return nil }
        // Only the trailing line is the prompt. Earlier output in the window
        // (banners, "user's password:" from a previous attempt) may contain
        // quotes of its own.
        let line = text
            .split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" })
            .last
            .map(String.init) ?? text
        guard let firstQuote = line.firstIndex(of: "'") else { return nil }
        let afterFirst = line.index(after: firstQuote)
        guard let secondQuote = line[afterFirst...].firstIndex(of: "'") else { return nil }
        let path = String(line[afterFirst..<secondQuote])
        return path.isEmpty ? nil : path
    }

    // MARK: - Exit diagnostics

    /// Appends to the bounded recent-output ring (read only by `diagnose`
    /// via `handleProcessExit`), trimming from the front once it exceeds
    /// `recentOutputMaxChars`. Called from the read queue.
    private func recordRecentOutput(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        recentOutputLock.withLock { buffer in
            buffer += text
            if buffer.count > Self.recentOutputMaxChars {
                buffer.removeFirst(buffer.count - Self.recentOutputMaxChars)
            }
        }
    }

    /// Maps a non-zero ssh exit code and the most recent PTY output to an
    /// actionable diagnosis. Pure and side-effect free, so it's fully
    /// testable without spawning a process. Matching is a case-insensitive
    /// substring check against known ssh/OpenSSH failure phrasing; the raw
    /// `recentOutput` buffer is never included in the returned message —
    /// only the fixed wording below.
    static func diagnose(exitCode: Int32, recentOutput: String, wasConnecting: Bool) -> String {
        let lower = recentOutput.lowercased()

        let reason: String?
        if lower.contains("permission denied") {
            reason = "authentication failed — check username, password, or key"
        } else if lower.contains("host key verification failed") || lower.contains("remote host identification has changed") {
            reason = "host key problem: the server's key changed or is untrusted; check ~/.ssh/known_hosts"
        } else if lower.contains("could not resolve hostname") {
            reason = "DNS lookup failed"
        } else if lower.contains("connection refused") {
            reason = "nothing is listening on that port"
        } else if lower.contains("connection timed out") || lower.contains("operation timed out") {
            reason = "network timeout"
        } else if lower.contains("no route to host") || lower.contains("network is unreachable") {
            reason = "network unreachable"
        } else {
            reason = nil
        }

        if let reason {
            return "SSH exited with code \(exitCode) — \(reason)"
        }

        return wasConnecting
            ? "SSH exited with code \(exitCode) before authenticating — verify credentials, host, and network"
            : "SSH session ended (exit code \(exitCode))"
    }
}
