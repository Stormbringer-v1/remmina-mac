# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added
- `HostnameValidator.formatHostPort(host:port:)` helper to format endpoints cleanly and bracket IPv6 literals (`[2001:db8::1]:3389`).
- `Notification.Name.credentialStoreStateDidChange`, posted by `EncryptedFileCredentialStore` on create, save, delete, lock, and unlock so views can refresh credential availability immediately.

### Changed
- `Package.swift` now declares `swift-tools-version: 6.1` (with `swiftLanguageModes: [.v5]`) to match the actual toolchain floor enforced by CI and documented in `README.md` / `CONTRIBUTING.md`.
- `ProfileImportExport` now delegates field validation (`name`, `host`, `port`, `username`, `domain`, `notes`, `tags`) directly to `ProfileValidator`, removing duplicated checks and enforcing identical security rules on direct `importProfiles(from:)` calls.
- Cleaned up stale `RDPSession` doc comments that still described `ConnectionManager.defaultFactory` before `SecuritySettings` wiring landed.

### Fixed
- **Reconnect with stored passwords and error feedback (SSH, VNC, RDP):** `ConnectionManager.reconnectSession(_:)` (used by the menu command, window toolbar, session toolbar, and `RDPSessionView`'s "Retry Connection" button) now re-fetches the profile's stored password via `setPasswordForReconnect(_:)` before reconnecting, surfaces an alert in `MainView` (via `ReconnectResult` and `reconnectFailureMessage`) when the encrypted credential store is locked or Keychain access fails, and `SSHSession` / `RDPSession` reset prompt-detection state on each launch. Previously, because sessions drop their in-memory password reference after initial authentication, reconnecting any password-authenticated session failed, and locked-store reconnects gave no user feedback.
- **IPv6 endpoint formatting:** `RDPSession` (`/v:[host]:port` and `rdp://full%20address=s:[host]:port`), `ConnectionProfile.connectionString`, and `SSHSession` connection logs now bracket IPv6 literals when appending a port.
- **Profile Detail authentication visibility:** `ProfileDetailView` now always renders the Authentication section even when `username` and `domain` are empty, so VNC profiles and default-user SSH profiles still show their password storage state and configured SSH key.
- **Live credential status refresh:** `ProfileDetailView` now updates its password status immediately after editing a profile's password in a sheet or locking/unlocking the encrypted credential store in Settings.
- **Locked encrypted store message on profile edit:** Editing a profile's password while the encrypted file store is locked now instructs the user to unlock it in `Settings → Security` (matching profile creation) instead of pointing to `System Settings → Privacy & Security`.
- **Session limit & export error feedback:** `MainView` now shows an alert when opening a session hits `ConnectionManager.maxSessions` (20) or when exporting profiles to disk fails, instead of failing silently.

### Security
- **IPv6 validation parity:** `HostnameValidator` now blocks the IPv6 unspecified zero address (`::`, matching IPv4 `0.0.0.0`) and blocks IPv6 Unique Local Addresses (`fc00::/7`, matching RFC 1918) when `blockPrivateRanges` is enabled.
- **Password reference lifetime & RDP prompt disarming:** `SSHSession` and `RDPSession` now guard in-memory passwords with `OSAllocatedUnfairLock`. `SSHSession` drops the in-memory reference to any unused password (for example, when SSH authenticates via key/agent) once the post-spawn grace window promotes the session to `.connected`. `RDPSession` keeps its password reference and PTY prompt scanning armed across the grace promotion (so late `xfreerdp` prompts after XQuartz/TCP/TLS startup are still answered) and disarms scanning once the password is delivered or the session tears down.
- **VNC handshake password scoping:** `VNCSession` now atomically consumes its stored password and drops the in-memory reference at the start of `performConnection()` rather than retaining it in a `defer` across the entire `messageLoop()`.

### Tests
- Eliminated the remaining 4 compiler warnings in `RemminaMacTests` (`StressTests`, `VNCWireTests`), using a `WeakRef` test helper instead of `weak let` so deallocation checks compile cleanly on both Swift 6.1 and Swift 6.2+ under `-warnings-as-errors`.
- Added unit tests covering IPv6 `::` and `fc00::/7` validation, `formatHostPort` / `connectionString` / RDP `/v:` IPv6 bracketing, `ConnectionManager.reconnectSession` credential re-fetching, `ReconnectResult` / `reconnectFailureMessage` reporting on locked-store and Keychain errors (and clearing on recovery), `RDPSession` late password-prompt delivery after post-spawn grace promotion, `RDPSession` prompt-scan disarming on disconnect and re-arming on `setPasswordForReconnect`, direct `ProfileImportExport.importProfiles` rejection of unsafe hosts/usernames/control-char names, and `EncryptedFileCredentialStore` state notifications.

## [0.9.1-beta] - 2026-09-21

### Added
- First-launch hint: when credential storage is set to None, the welcome screen and the profile editor explain that passwords aren't saved yet and offer an "Open Security Settings…" link.
- Screenshots in the README (first launch, main window, SSH session, Settings → Security).

### Fixed
- Idle VNC sessions no longer drop after 30 seconds — a periodic liveness probe plus TCP keepalive keep the connection classified as alive.
- The Reconnect button is enabled again after a session error instead of staying disabled.
- Opening a second VNC tab no longer steals keyboard focus from the tab you were using.
- The fit-to-window toggle and window resize now repaint the VNC canvas instead of leaving stale framebuffer content on screen.
- Clearing the password field no longer deletes the stored password; removing a saved password now requires the explicit "Remove saved password" toggle.
- Deleting a profile closes its live sessions first and only removes stored credentials after the profile deletion itself succeeds.
- Store-corruption recovery now converges: the old, unreadable store is moved aside and a fresh store is created at the original location, with banner text that accurately describes what happened.
- Re-importing a previously exported file no longer duplicates profiles — exports carry stable ids, and the importer reports how many profiles were imported versus skipped.
- Tags containing commas no longer get split into multiple tags.
- A passphrase-protected SSH key now stops the connection with an `ssh-add --apple-use-keychain` instruction instead of a bare "Permission denied".
- An SSH key path rejected by validation fails fast with a clear message instead of proceeding to a confusing connection failure.
- SSH exit output is now mapped to specific errors — permission denied, host key changed, DNS failure, connection refused, timeout, host unreachable — instead of one generic failure message.
- Selecting a profile no longer reads the stored password just to check whether one exists; it uses a Keychain attributes-only query, so it no longer triggers an access-control prompt.
- Unlocking the encrypted credential store no longer freezes the UI while it works.

- With the encrypted-file backend locked, the profile detail now says "Encrypted store locked — unlock it in Settings → Security" instead of "Keychain access denied".
- Settings → Security now refreshes the encrypted store's Locked/Unlocked row after Create, Unlock, and Lock instead of showing stale state.

### Changed
- README and ROADMAP now describe the credential backends and hostname-validation rules as actually implemented.
- Added a root `LICENSE` file.

### Tests
- No test touches the real login keychain.
- Flaky or vacuous tests were fixed or removed.
- Added coverage for prompt classification, SSH diagnostics, the VNC liveness probe, credential existence checks, profile id round-tripping, and session hosting.
- Process-spawning and socket-based suites are serialized and their wait deadlines scale under CI, and the VNC suite is serialized, to harden against slow CI runners.

## [0.9.0-beta] - 2026-09-10

First public beta: SSH/VNC/RDP profiles, PTY password delivery, opt-in credential backends.

[0.9.1-beta]: https://github.com/Stormbringer-v1/remmina-mac/compare/v0.9.0-beta...v0.9.1-beta
[0.9.0-beta]: https://github.com/Stormbringer-v1/remmina-mac/releases/tag/v0.9.0-beta
