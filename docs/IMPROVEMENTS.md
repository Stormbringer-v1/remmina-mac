# Small Improvements Log (Post-0.9.1-beta)

This document catalogs a set of targeted security, reliability, UX, and build-hygiene improvements made on top of `v0.9.1-beta`. Every change preserves zero-warning compilation (`swift build -Xswiftc -warnings-as-errors`) and is covered by automated tests in `Tests/RemminaMacTests`.

---

## 1. Reconnect Credential Re-Seeding & Secret Hygiene (`SSH`, `VNC`, `RDP`)

### Problem
1. **Broken Reconnect on Password-Authenticated Sessions:** By design, `SSHSession`, `VNCSession`, and `RDPSession` drop their in-memory `password` reference after initial authentication so plaintext secrets do not sit in heap memory for the life of a session. However, `ConnectionManager.reconnectSession(_:)` simply called `session.reconnect()` without re-fetching the password from the active `CredentialStore`, and `SSHSession` / `RDPSession` never reset `passwordHandled` or `detector` on subsequent launches. Reconnecting any password-backed SSH, VNC, or RDP session therefore failed authentication.
2. **Unused Passwords Retained After Key/Agent Auth:** When an `SSHSession` or `RDPSession` had a stored password configured on the profile *and* succeeded without prompting (e.g., SSH authenticated via `ssh-agent` or an unencrypted key), `schedulePostSpawnGrace()` promoted the session to `.connected` without nilling `password`. In `RDPSession`, PTY output also continued to be scanned for `Password:` prompts after promotion to `.connected`.
3. **VNC `defer` Scope Across `messageLoop()`:** `VNCSession.performConnection()` previously cleared `password` via `defer { password = nil }` at the top of `performConnection()`, which kept the reference alive across `messageLoop()` when the server chose Security Type `1` (`None`) and risked racing a reconnect password when an older read thread exited.

### Changes
- **`Sources/RemminaMac/Protocols/SessionProtocol.swift`**: Added `setPasswordForReconnect(_ password: String?)` with a default no-op implementation.
- **`Sources/RemminaMac/Stores/ConnectionManager.swift`**: Updated `reconnectSession(_:)` to read the current password from `credentialStore` and pass it to `session.setPasswordForReconnect(_:)` before calling `session.reconnect()`. If reading the store fails (for example, `EncryptedStoreError.locked` or a Keychain error), reconnect aborts and logs the error rather than reconnecting unauthenticated.
- **`Sources/RemminaMac/Views/Session/RDPSessionView.swift`**: Routed the "Retry Connection" button through `connectionManager.reconnectSession(session)` so retries also re-fetch credentials.
- **`Sources/RemminaMac/Protocols/SSH/SSHSession.swift`**:
  - Guarded `password` with `OSAllocatedUnfairLock<String?>` for race-free cross-queue access.
  - Cleared `password = nil` inside `schedulePostSpawnGrace()` once `.connected` and in `deinit`.
  - Reset `passwordHandled = false`, `detector.reset()`, and `recentOutputLock` at the start of `startSSHProcess()` so reconnects start with clean prompt and diagnostic state.
- **`Sources/RemminaMac/Protocols/RDP/RDPSession.swift`**:
  - Guarded `password` with `OSAllocatedUnfairLock<String?>` and added `promptScanEnabled` (`OSAllocatedUnfairLock<Bool>`), matching `SSHSession`.
  - Disarmed `promptScanEnabled` and cleared `password = nil` in `schedulePostSpawnGrace()` and `deliverPassword()`, and disarmed `promptScanEnabled` in `cleanupAllResources()`.
  - Reset `passwordHandled = false`, `detector.reset()`, and `promptScanEnabled = true` on `startXFreerdp`.
  - Removed stale doc comments that pre-dated `ConnectionManager.defaultFactory` wiring `SecuritySettings` into `RDPSession`.
- **`Sources/RemminaMac/Protocols/VNC/VNCSession.swift`**:
  - Replaced `var password: String?` with `OSAllocatedUnfairLock<String?>` and atomically consumed + cleared it at the start of `performConnection()`, passing the local value only into `performHandshake(password:)` / `performVNCAuth(password:)`.

### Tests Added
- `ConnectionManagerTests.testReconnectSessionRefetchesPasswordAndAbortsOnLockedStore`
- `RDPArgumentsTests.testPromptScanDisarmsOnDisconnectAndRearmsOnReconnect`

---

## 2. IPv6 Validation Parity & Bracketed `host:port` Formatting

### Problem
1. **Validation Asymmetry:** `HostnameValidator` blocked IPv4 `0.0.0.0` (`.blockedZeroAddress`) and optionally RFC 1918 private ranges (`blockPrivateRanges: true`), but allowed the IPv6 unspecified zero address `::` and IPv6 Unique Local Addresses (`fc00::/7`, e.g., `fd00::1`).
2. **Unbracketed `host:port` Endpoints:** Joining raw IPv6 literals directly with `:\(port)` produced ambiguous strings such as `/v:2001:db8::1:3389` in FreeRDP arguments, `rdp://full%20address=s:2001:db8::1:3389` in Microsoft Remote Desktop URLs, and `ops@2001:db8::1:2222` in `ConnectionProfile.connectionString` and session logs.

### Changes
- **`Sources/RemminaMac/Utilities/HostnameValidator.swift`**:
  - Rejected `::` (all 16 octets zero) with `ValidationError.blockedZeroAddress`.
  - Rejected `fc00::/7` (`(rawValue[0] & 0xfe) == 0xfc`) with `ValidationError.blockedPrivateRange` when `blockPrivateRanges == true`.
  - Added `HostnameValidator.formatHostPort(host:port:)`, bracketing IPv6 literals (`[2001:db8::1]:3389`) while leaving IPv4 and DNS names unchanged.
- **`Sources/RemminaMac/Models/ConnectionProfile.swift`**: Updated `connectionString` to use `HostnameValidator.formatHostPort` whenever a non-default port is appended.
- **`Sources/RemminaMac/Protocols/RDP/RDPSession.swift`**, **`SSHSession.swift`**, **`VNCSession.swift`**: Updated `/v:` argument construction, `rdp://` fallback URL construction, and connection log descriptions to use `HostnameValidator.formatHostPort`.

### Tests Added
- `HostnameValidatorTests.testBlockIPv6ZeroAddress`
- `HostnameValidatorTests.testIPv6UniqueLocalRange`
- `HostnameValidatorTests.testFormatHostPortBracketsIPv6`
- `RDPArgumentsTests.testBuildArgumentsBracketsIPv6`

---

## 3. Unified Field Validation in `ProfileImportExport`

### Problem
`ProfileImportExport.ProfileDTO.toProfile(at:)` duplicated length and range checks manually instead of calling `ProfileValidator`. As a result, direct callers of `ProfileImportExport.importProfiles(from:)` accepted profiles containing control characters in `name`, link-local/cloud-metadata or shell-metacharacter `host` values (`169.254.169.254`, `example.com;id`), and leading-hyphen or shell-metacharacter `username` values (`-oProxyCommand=evil`).

### Changes
- **`Sources/RemminaMac/Utilities/ProfileImportExport.swift`**: Delegated validation of `name`, `host`, `port`, `username`, `domain`, `notes`, and `tags` inside `ProfileDTO.toProfile(at:)` directly to `ProfileValidator` (preserving `blockPrivateRanges: false, blockLocalhost: false` on import and mapping `ProfileValidator.ValidationError` to `ImportError.invalidProfileData(index:reason:)`).

### Tests Added
- `ImportValidationTests.testImportDirectlyRejectsUnsafeFields`

---

## 4. Profile Detail, Credential Refresh, and Session UX Fixes

### Problem
1. **Hidden Authentication Section:** `ProfileDetailView` only rendered `authSection` when `!profile.username.isEmpty || !profile.domain.isEmpty`. VNC profiles (which typically have neither username nor domain) and SSH profiles using the current local user hid both their password storage state and any configured `sshKeyPath`.
2. **Stale Password Status in `ProfileDetailView`:** Editing a profile's password in a sheet or unlocking/locking `EncryptedFileCredentialStore` in Settings did not re-run `refreshHasStoredPassword()` because `profile.id` and `credentialBackend` had not changed.
3. **Misleading Locked-Store Error on Edit:** Saving a password change in `MainView`'s edit-profile sheet while `EncryptedFileCredentialStore` was locked fell through to the generic Keychain error message (`"Check System Settings → Privacy & Security"`).
4. **Silent Session-Cap & Export Failures:** Reaching `ConnectionManager.maxSessions` (20) on Connect or failing to write an export file in `MainView` failed silently with no user feedback.

### Changes
- **`Sources/RemminaMac/Stores/EncryptedFileCredentialStore.swift`**: Defined `Notification.Name.credentialStoreStateDidChange` and posted it on `createStore`, `unlock`, `lock`, and `mutate` (`save`/`delete`/`deleteAll`).
- **`Sources/RemminaMac/Views/Detail/ProfileDetailView.swift`**:
  - Always rendered `authSection` so password status and SSH key paths remain visible regardless of whether `username`/`domain` are populated.
  - Added `credentialRevision` observation and `.onReceive` for `.credentialStoreStateDidChange` so `passwordStatus` updates live.
  - Reset `passwordStatus = .notSet` when `!credentialStore.persists`.
- **`Sources/RemminaMac/Views/MainView.swift`**:
  - Added explicit `catch EncryptedStoreError.locked` handling in the Edit Profile sheet with instructions to unlock in `Settings → Security`.
  - Incremented `credentialRevision` on password save/delete in Create and Edit sheets.
  - Surfaced user-visible alerts when `openSession` returns `.limitReached` (interactive and `autoConnectOnOpen`) and when `ProfileImportExport.exportToFile` fails.

### Tests Added
- `EncryptedFileCredentialStoreTests.testPostsStateDidChangeNotifications`

---

## 5. `Package.swift` Toolchain Alignment

### Problem
`README.md`, `CONTRIBUTING.md`, and `.github/workflows/build-test.yml` all require Swift `6.1+` (both for Swift Testing and for `SwiftTerm` 1.10.1's SE-0439 trailing-comma manifest syntax), while `Package.swift` still declared `// swift-tools-version: 5.9`.

### Changes
- **`Package.swift`**: Updated the manifest header to `// swift-tools-version: 6.1` with explicit `swiftLanguageModes: [.v5]` so SwiftPM enforces the true toolchain minimum up front without changing Swift 5 language-mode behavior.
- **`Tests/RemminaMacTests/StressTests.swift` & `VNCWireTests.swift`**: Cleaned up four remaining compiler warnings (`weak let` under SE-0481 and existential `NSView` casts for `SessionFocusable`), making `swift build --build-tests -Xswiftc -warnings-as-errors` completely warning-free as well.
