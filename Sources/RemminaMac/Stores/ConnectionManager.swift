import Foundation
import AppKit

/// Manages active remote sessions (tab state).
///
/// Enterprise features:
/// - Dock badge showing active connection count
/// - Sleep/wake health checking
/// - Duplicate session prevention
@Observable
final class ConnectionManager: SessionDelegate {
    private(set) var sessions: [any SessionProtocol] = []
    var activeSessionId: UUID?

    /// Observable mirror of each session's status. The session classes are
    /// reference types but not @Observable, so views that want to redraw
    /// on status changes must observe this dictionary instead of reading
    /// `session.status` directly.
    private(set) var sessionStatuses: [UUID: SessionStatus] = [:]

    /// User-facing error message set when `reconnectSession(_:)` cannot read
    /// stored credentials (e.g. locked encrypted store or Keychain failure).
    /// Presented once as an alert in `MainView` and cleared on dismissal or on
    /// the next successful reconnect.
    var reconnectFailureMessage: String?

    /// Tracks which sessions need health checks after system wake
    private var needsHealthCheck = false

    var activeSession: (any SessionProtocol)? {
        sessions.first { $0.id == activeSessionId }
    }

    /// Number of active (connected/connecting) sessions
    var activeCount: Int {
        sessions.filter { (sessionStatuses[$0.id] ?? $0.status).isActive }.count
    }

    /// Observable accessor for a session's status. Falls back to the session's
    /// own status if the mirror hasn't been populated yet (which happens on
    /// the synchronous path before the delegate callback fires).
    func status(for sessionId: UUID) -> SessionStatus {
        sessionStatuses[sessionId] ?? sessions.first(where: { $0.id == sessionId })?.status ?? .disconnected
    }

    // MARK: - Factory & Lifecycle

    /// `@MainActor`-isolated (PROBLEMS.md regression fix, ex-ISSUE-032
    /// follow-up): the default factory reads `SecuritySettings.shared`,
    /// which is itself `@MainActor`. Without this annotation the factory
    /// type would let a caller read that main-actor-isolated state from an
    /// unenforced context — exactly the isolation trap ISSUE-032 removed
    /// from `RDPSession.connect()`. `SessionProtocol.connect()` itself stays
    /// un-isolated (RDPArgumentsTests exercises it from a background
    /// thread), so only the factory and `openSession` (which invokes it)
    /// are marked `@MainActor`, not the whole session type hierarchy.
    typealias SessionFactory = @MainActor (ConnectionProfile, String?) -> any SessionProtocol

    static let defaultFactory: SessionFactory = { profile, password in
        switch profile.protocolType {
        case .ssh:
            return SSHSession(profile: profile, password: password)
        case .vnc:
            return VNCSession(profile: profile, password: password)
        case .rdp:
            // Regression fix: previously called RDPSession(profile:password:)
            // with ignoreCert/clipboard left at their defaults (false/false),
            // so RDP always verified certificates and always disabled
            // clipboard regardless of what the user configured in Security
            // settings. Fails safe, but the toggles did nothing.
            return RDPSession(
                profile: profile,
                password: password,
                ignoreCert: SecuritySettings.shared.rdpIgnoreCertificate,
                clipboard: SecuritySettings.shared.allowRemoteClipboard || SecuritySettings.shared.sendLocalClipboard,
                displayMode: SecuritySettings.shared.rdpDisplayMode
            )
        }
    }

    private let sessionFactory: SessionFactory

    /// Where per-profile passwords are read from before opening a session.
    /// Defaults to `ActiveCredentialStore.shared`, which resolves whichever
    /// backend is selected in Settings → Security → Credential Storage
    /// (default: none — see `SecuritySettings.CredentialBackend`).
    private let credentialStore: CredentialStore

    init(
        sessionFactory: @escaping SessionFactory = ConnectionManager.defaultFactory,
        credentialStore: CredentialStore = ActiveCredentialStore.shared
    ) {
        self.sessionFactory = sessionFactory
        self.credentialStore = credentialStore
    }

    // MARK: - Session Management

    /// Maximum concurrent sessions to prevent resource exhaustion
    static let maxSessions = 20

    /// Result of an `openSession` attempt (PROBLEMS.md ISSUE-016). Replaces
    /// a bare `Bool`, which could not distinguish "no password stored" from
    /// "Keychain read failed" — the latter must never fall through to
    /// connecting with no credential.
    enum OpenResult: Equatable {
        case opened
        case duplicate
        case limitReached
        case hostInvalid(String)
        case keychainFailed(OSStatus)
        /// VNC/RDP need a stored password for their own auth (DES challenge /
        /// NLA); SSH does not (keys / ssh-agent cover it). This fires when no
        /// secret is available AND the active `CredentialStore` intentionally
        /// persists nothing — surfaced here rather than failing obscurely
        /// deep inside `VNCSession`/`RDPSession`. A per-session password
        /// prompt is a planned follow-up, not implemented yet.
        case credentialUnavailable(String)
        /// The active `CredentialStore` is `EncryptedFileCredentialStore`
        /// and it is locked (no passphrase entered this run). Distinct from
        /// `.credentialUnavailable`: here a secret may well be saved, the
        /// user just needs to unlock the store — telling them "no password
        /// saved" (the credentialUnavailable message) would be actively
        /// wrong.
        case storeLocked(String)
    }

    /// Opens a new session for the given profile.
    ///
    /// `@MainActor` because it invokes `sessionFactory`, which for the
    /// default factory reads `SecuritySettings.shared` synchronously
    /// (see `defaultFactory`'s doc comment).
    @discardableResult
    @MainActor
    func openSession(for profile: ConnectionProfile) -> OpenResult {
        // Re-validate host at connect time. Mutated/imported profiles might have bypassed UI validation.
        do {
            _ = try ProfileValidator.validateHost(profile.host)
        } catch {
            AppLogger.shared.log("Connection aborted: Host validation failed for \(profile.name) — \(error.localizedDescription)", level: .error)
            return .hostInvalid(error.localizedDescription)
        }

        // Prevent duplicate sessions to the same profile
        if let existing = sessions.first(where: { $0.profileId == profile.id && $0.status.isActive }) {
            activeSessionId = existing.id
            AppLogger.shared.log("Session already active for: \(profile.name) — switched to existing tab")
            return .duplicate
        }

        // Prevent resource exhaustion: enforce maximum session count
        if sessions.count >= Self.maxSessions {
            AppLogger.shared.log("Session limit reached (\(Self.maxSessions)) — cannot open new session for: \(profile.name)", level: .warning)
            return .limitReached
        }

        // A denied Keychain prompt, a locked keychain, or a missing
        // entitlement must abort the connection rather than silently
        // proceeding with no credential (PROBLEMS.md ISSUE-016) — that was
        // indistinguishable from "no password stored" under the old
        // non-throwing accessor (since removed).
        let password: String?
        do {
            password = try credentialStore.secret(.password, for: profile.id)
        } catch KeychainError.unexpectedStatus(let status) {
            AppLogger.shared.log("Connection aborted: Keychain read failed for \(profile.name) — status \(status)", level: .error)
            return .keychainFailed(status)
        } catch EncryptedStoreError.locked {
            let message = "Credential storage (Encrypted file) is locked. Unlock it in Settings → Security, then try again."
            AppLogger.shared.log("Connection aborted: \(profile.name) needs the encrypted credential store unlocked first", level: .error)
            return .storeLocked(message)
        } catch {
            AppLogger.shared.log("Connection aborted: Keychain read failed for \(profile.name) — \(error.localizedDescription)", level: .error)
            return .keychainFailed(errSecIO)
        }

        // VNC and RDP require a password for their own protocol-level auth;
        // SSH does not, since keys/ssh-agent cover it. With no secret
        // available and a store that intentionally persists nothing, abort
        // clearly instead of connecting with no credential and failing
        // obscurely inside the session itself.
        if password == nil, !credentialStore.persists,
           profile.protocolType == .vnc || profile.protocolType == .rdp {
            let message = "\(profile.protocolType.displayName) needs a saved password, but credential storage is set to None. Enable Keychain in Settings → Security, then try again."
            AppLogger.shared.log("Connection aborted: \(profile.name) needs a stored credential but credential storage is disabled (Settings → Security)", level: .error)
            return .credentialUnavailable(message)
        }

        let session = sessionFactory(profile, password)

        session.delegate = self
        sessions.append(session)
        // Seed the observable status mirror with the initial status so views
        // don't briefly show "Disconnected" before the delegate fires.
        sessionStatuses[session.id] = session.status
        activeSessionId = session.id
        session.connect()

        updateDockBadge()
        AppLogger.shared.log("Session opened for profile: \(profile.name)")
        return .opened
    }

    func closeSession(_ session: any SessionProtocol) {
        session.delegate = nil
        session.disconnect()
        sessions.removeAll { $0.id == session.id }
        sessionStatuses.removeValue(forKey: session.id)

        if activeSessionId == session.id {
            activeSessionId = sessions.last?.id
        }

        updateDockBadge()
        AppLogger.shared.log("Session closed: \(session.profileName)")
    }

    func closeSession(byId sessionId: UUID) {
        guard let session = sessions.first(where: { $0.id == sessionId }) else { return }
        closeSession(session)
    }

    func closeAll() {
        for session in sessions {
            session.delegate = nil
            session.disconnect()
        }
        sessions.removeAll()
        sessionStatuses.removeAll()
        activeSessionId = nil
        updateDockBadge()
    }

    /// Result of a `reconnectSession` attempt, mirroring `openSession`'s
    /// credential-read failure branches so callers and tests can distinguish
    /// a locked encrypted store from a Keychain error.
    enum ReconnectResult: Equatable {
        case reconnecting
        case storeLocked(String)
        case keychainFailed(OSStatus)
    }

    @discardableResult
    func reconnectSession(_ session: any SessionProtocol) -> ReconnectResult {
        // Sessions drop their in-memory password reference after initial auth
        // (or post-spawn grace for SSH), so re-read the profile's stored
        // credential before reconnecting. If reading fails (e.g. locked store
        // or denied keychain prompt), surface the failure and abort rather
        // than reconnecting without credentials.
        let password: String?
        do {
            password = try credentialStore.secret(.password, for: session.profileId)
        } catch KeychainError.unexpectedStatus(let status) {
            reconnectFailureMessage = KeychainError.unexpectedStatus(status).localizedDescription
            AppLogger.shared.log(
                "Reconnect aborted: Keychain read failed for \(session.profileName) — status \(status)",
                level: .error,
                sessionId: session.id,
                profileId: session.profileId
            )
            return .keychainFailed(status)
        } catch EncryptedStoreError.locked {
            let message = "Credential storage (Encrypted file) is locked. Unlock it in Settings → Security, then try again."
            reconnectFailureMessage = message
            AppLogger.shared.log(
                "Reconnect aborted: \(session.profileName) needs the encrypted credential store unlocked first",
                level: .error,
                sessionId: session.id,
                profileId: session.profileId
            )
            return .storeLocked(message)
        } catch {
            reconnectFailureMessage = KeychainError.unexpectedStatus(errSecIO).localizedDescription
            AppLogger.shared.log(
                "Reconnect aborted: Keychain read failed for \(session.profileName) — \(error.localizedDescription)",
                level: .error,
                sessionId: session.id,
                profileId: session.profileId
            )
            return .keychainFailed(errSecIO)
        }

        reconnectFailureMessage = nil
        session.setPasswordForReconnect(password)
        session.reconnect()
        return .reconnecting
    }

    // MARK: - Sleep/Wake Health Check

    /// Marks all sessions for health check (called before system sleep)
    func markAllForHealthCheck() {
        needsHealthCheck = true
    }

    /// Probes all sessions that were `.connected` across a sleep/wake cycle.
    ///
    /// Per-protocol liveness (ISSUE-027c):
    /// - SSH/RDP: the child (`ssh`/`xfreerdp`) may have died while the
    ///   machine slept. `isProcessAlive` (`kill(pid, 0)`) detects that;
    ///   dead sessions are torn down and marked
    ///   `.error("Connection lost during sleep")` so the tab says what
    ///   happened instead of silently going stale. A child that survived
    ///   sleep with a broken TCP connection underneath is still caught by
    ///   ssh's keepalive (`ServerAliveInterval=30`) and the PTY EOF/exit
    ///   handlers.
    /// - VNC: owns no child process, so there is nothing synchronous to
    ///   probe from here. The session's own `status` is the running flag
    ///   we read; a still-`.connected` VNC session is left for its read
    ///   loop, which fails stuck connections via its read deadline.
    ///
    /// Sessions whose concrete type exposes no liveness signal (e.g. test
    /// doubles) are left alone: without an observable signal, marking
    /// them would be guessing.
    func probeSessionHealth() {
        guard needsHealthCheck else { return }
        needsHealthCheck = false

        for session in sessions {
            guard session.status == .connected else { continue }
            switch session.protocolType {
            case .ssh:
                guard let ssh = session as? SSHSession else { continue }
                if ssh.isProcessAlive {
                    AppLogger.shared.log("SSH: Health check passed for \(session.profileName) — process alive")
                } else {
                    ssh.markConnectionLost()
                    AppLogger.shared.log("SSH: Health check failed for \(session.profileName) — marked as lost", level: .error)
                }
            case .rdp:
                guard let rdp = session as? RDPSession else { continue }
                if rdp.isProcessAlive {
                    AppLogger.shared.log("RDP: Health check passed for \(session.profileName) — process alive")
                } else {
                    rdp.markConnectionLost()
                    AppLogger.shared.log("RDP: Health check failed for \(session.profileName) — marked as lost", level: .error)
                }
            case .vnc:
                AppLogger.shared.log("VNC: Health check for \(session.profileName) — still connected; read loop detects dead connections")
            }
        }
        updateDockBadge()
    }

    // MARK: - Dock Badge

    private func updateDockBadge() {
        let count = activeCount
        NSApp?.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
    }

    // MARK: - SessionDelegate

    func sessionDidChangeStatus(_ session: any SessionProtocol, status: SessionStatus) {
        // Late status callbacks must not re-insert closed sessions (PROBLEMS.md ISSUE-015)
        guard sessions.contains(where: { $0.id == session.id }) else { return }

        // Mirror the status into the observable dictionary so views that
        // observe `connectionManager.sessionStatuses[id]` will redraw when
        // the underlying session changes state.
        sessionStatuses[session.id] = status
        AppLogger.shared.log("Session \(session.profileName) status: \(status.displayName)")
        updateDockBadge()
    }
}
