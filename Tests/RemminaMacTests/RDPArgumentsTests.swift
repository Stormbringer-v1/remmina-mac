import Testing
import Foundation
@testable import RemminaMac


@Suite("RDP Argument Construction Tests", .serialized)
struct RDPArgumentsTests {

    @Test("RDP argv builder defaults to /cert:tofu and -clipboard")
    func testBuildArgumentsDefaults() {
        let args = RDPSession.buildArguments(
            host: "rdp.example.com",
            port: 3389,
            username: "testuser",
            domain: "CORP",
            size: (1920, 1080),
            ignoreCert: false,
            clipboard: false
        )

        #expect(args.contains("/v:rdp.example.com:3389"))
        #expect(args.contains("/u:testuser"))
        #expect(args.contains("/d:CORP"))
        #expect(args.contains("/f"), "default display mode is fullscreen")
        #expect(!args.contains(where: { $0.hasPrefix("/size:") }), "fullscreen must not pin a size")
        #expect(args.contains("/bpp:32"))
        #expect(args.contains("-clipboard"))
        #expect(!args.contains("+clipboard"))
        #expect(args.contains("/cert:tofu"))
        #expect(!args.contains("/cert:ignore"))
        #expect(args.contains("/log-level:WARN"))
    }

    @Test("RDP argv builder includes /cert:ignore when ignoreCert is true")
    func testBuildArgumentsIgnoreCert() {
        let args = RDPSession.buildArguments(
            host: "10.0.0.5",
            port: 3389,
            ignoreCert: true,
            clipboard: false
        )

        #expect(args.contains("/cert:ignore"))
        #expect(!args.contains("/cert:tofu"))
        #expect(args.contains("-clipboard"))
    }

    @Test("RDP argv builder includes +clipboard when clipboard is true")
    func testBuildArgumentsClipboardEnabled() {
        let args = RDPSession.buildArguments(
            host: "10.0.0.5",
            port: 3389,
            ignoreCert: false,
            clipboard: true
        )

        #expect(args.contains("+clipboard"))
        #expect(!args.contains("-clipboard"))
        #expect(args.contains("/cert:tofu"))
    }

    @Test("RDP argv builder handles empty username and domain cleanly")
    func testBuildArgumentsOmitEmptyUserAndDomain() {
        let args = RDPSession.buildArguments(
            host: "10.0.0.5",
            port: 3389,
            username: "",
            domain: "",
            size: (1280, 800),
            ignoreCert: false,
            clipboard: false
        )

        #expect(!args.contains { $0.hasPrefix("/u:") })
        #expect(!args.contains { $0.hasPrefix("/d:") })
        #expect(args.contains("/f"), "default display mode is fullscreen")
        #expect(!args.contains(where: { $0.hasPrefix("/size:") }), "fullscreen must not pin a size")
    }

    // MARK: - ISSUE-005: shared PasswordPromptDetector, gated on echoEnabled()

    @Test("RDPSession delivers the password only when the detector matches AND echo is off, never on a bare mid-line substring (ISSUE-005)")
    func testPasswordDeliveryGatedOnDetectorAndEcho() async throws {
        let profile = ConnectionProfile(name: "RDP005", protocolType: .rdp, host: "192.0.2.10", port: 3389)
        let session = RDPSession(profile: profile, password: "hunter2")

        try session.pty.launch(path: "/bin/sh",
                                args: ["-c", "stty -echo; sleep 3"],
                                env: [:],
                                onExit: { _ in },
                                onExitQueue: .global())
        defer {
            session.pty.terminate()
            session.pty.closeMaster()
        }

        // Poll (bounded) until the child has actually turned echo off. Without
        // this, echoEnabled() could still read `true` (or transiently succeed
        // for the wrong reason) and the assertions below wouldn't discriminate
        // between "gated correctly" and "gated shut for an unrelated reason."
        let echoDeadline = Date().addingTimeInterval(3.0 * ciDeadlineScale)
        var echoOff = false
        while Date() < echoDeadline {
            if session.pty.echoEnabled() == false { echoOff = true; break }
            usleep(20_000)
        }
        #expect(echoOff, "test setup: child must have disabled echo before proceeding")

        // Negative: "password:" appears mid-line but the chunk is newline-terminated,
        // so the end-anchored detector must not treat this as a real prompt — unlike
        // the old `lower.contains("password:")` check, which would have matched.
        let negativeChunk = Data("Welcome, enter your password: below\r\n".utf8)
        session.handlePossiblePasswordPrompt(in: negativeChunk, on: DispatchQueue.global())
        #expect(session.passwordHandled == false, "must not deliver on a bare substring match")
        #expect(session.password == "hunter2", "password must still be held; a write would have nilled it")

        // Positive: a real end-anchored prompt with echo confirmed off must deliver.
        // This is the load-bearing half — without it, "no write occurred" above is
        // indistinguishable from "no write can ever occur."
        let positiveChunk = Data("Password:".utf8)
        session.handlePossiblePasswordPrompt(in: positiveChunk, on: DispatchQueue.global())
        #expect(session.passwordHandled == true, "must deliver once the detector matches and echo is off")
        #expect(session.password == nil, "password must be nilled once delivered")
    }

    @Test("RDPSession withholds the password while the tty still echoes, even on a real end-anchored prompt (ISSUE-005)")
    func testNoPasswordDeliveryWhileEchoStillOn() async throws {
        // This is the actual ISSUE-005 vulnerability scenario: a real prompt
        // arrives, the detector matches it, but the tty has not switched off
        // echo yet — the fix must withhold delivery here. Deleting the
        // `pty.echoEnabled() == false` gate from the implementation would still
        // pass the detector-only cases above, so this case is required to prove
        // the echo half of the gate is actually wired in.
        let profile = ConnectionProfile(name: "RDP005b", protocolType: .rdp, host: "192.0.2.15", port: 3389)
        let session = RDPSession(profile: profile, password: "hunter2")

        // Echo deliberately left ON (no `stty -echo`).
        try session.pty.launch(path: "/bin/sh",
                                args: ["-c", "sleep 3"],
                                env: [:],
                                onExit: { _ in },
                                onExitQueue: .global())
        defer {
            session.pty.terminate()
            session.pty.closeMaster()
        }

        let echoOnDeadline = Date().addingTimeInterval(3.0 * ciDeadlineScale)
        var echoOn = false
        while Date() < echoOnDeadline {
            if session.pty.echoEnabled() == true { echoOn = true; break }
            usleep(20_000)
        }
        #expect(echoOn, "test setup: child's tty must still have echo on")

        session.handlePossiblePasswordPrompt(in: Data("Password:".utf8), on: DispatchQueue.global())
        #expect(session.passwordHandled == false, "must not deliver a matching prompt while echo is still on")
        #expect(session.password == "hunter2", "password must still be held while echo is on")

        // The 100ms re-check must also decline, since echo never turns off here.
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(session.passwordHandled == false, "the 100ms re-check must also decline while echo remains on")
        #expect(session.password == "hunter2")
    }

    // MARK: - ISSUE-009: bounded read-handler invocations after child exit

    @Test("RDPSession read handler runs bounded number of times after child exits, and the fd is actually closed (ISSUE-009)")
    func testRDPBoundedReadInvocationsOnEOF() async throws {
        let profile = ConnectionProfile(name: "RDP009", protocolType: .rdp, host: "192.0.2.11", port: 3389)
        let session = RDPSession(profile: profile, password: nil)

        let exited = InvocationCounter()
        let counter = InvocationCounter()

        // Emits actual output so a passing "<5 invocations" isn't satisfied
        // vacuously by zero invocations. The `sleep 1` is load-bearing: this
        // test arms the reader with the standalone startReading() *after*
        // launch (production arms it inside launch), and on macOS output
        // written before the slave closes is unreadable once it has closed.
        // A child that exits instantly can therefore beat the reader on a
        // loaded CI runner and deliver nothing; keeping it alive for a second
        // removes that race without changing what the test proves.
        try session.pty.launch(path: "/bin/sh",
                                args: ["-c", "echo hi; sleep 1; exit 0"],
                                env: [:],
                                onExit: { _ in exited.increment() },
                                onExitQueue: .global())

        session.onOutputReceived = { _ in counter.increment() }

        // Drives the same startReading() RDPSession.startXFreerdp uses, directly
        // against the manually-launched pty above, so this exercises RDPSession's
        // own reading path (not just PTYProcess in isolation).
        session.startReading()

        let exitDeadline = Date().addingTimeInterval(5.0 * ciDeadlineScale)
        while exited.value == 0 && Date() < exitDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // Wait (scaled for CI) for the queued onOutputReceived call to land on
        // the main queue rather than assuming a fixed 300 ms is enough.
        let outputDeadline = Date().addingTimeInterval(3.0 * ciDeadlineScale)
        while counter.value == 0 && Date() < outputDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(counter.value >= 1, "expected at least one onData invocation carrying the child's output")

        // Give the read source more time to observe EOF and cancel; invocations
        // must not keep accumulating (the original bug: a level-triggered source
        // spinning on a closed/reused fd).
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(counter.value < 5, "handler invocations must be bounded (< 5) after EOF; was \(counter.value)")

        // PTYProcess.startReading's cancel handler closes masterFD on EOF
        // (ISSUE-009); echoEnabled() returning nil confirms the fd is actually
        // closed, not merely that the read source stopped delivering.
        #expect(session.pty.echoEnabled() == nil, "masterFD should be closed after EOF")

        // Disconnecting after EOF must not double-close the fd or crash.
        session.disconnect()
    }

    // MARK: - ISSUE-010: fresh PTYProcess per attempt, no stale-callback races

    @Test("Reconnecting RDPSession replaces pty with a fresh instance and closes the previous run's descriptor (ISSUE-010)")
    func testReconnectReplacesPtyNoLeaks() async throws {
        let profile = ConnectionProfile(name: "RDP010", protocolType: .rdp, host: "192.0.2.13", port: 3389)
        let session = RDPSession(profile: profile, password: nil)
        // /usr/bin/yes tolerates arbitrary argv (it just echoes it forever), so
        // it stands in for a long-lived xfreerdp process without needing FreeRDP
        // installed.
        session.xfreerdpLocator = { "/usr/bin/yes" }

        func waitForLaunch() async -> Int32? {
            let deadline = Date().addingTimeInterval(6.0 * ciDeadlineScale)
            while Date() < deadline {
                let fd = session.pty.masterFD
                if fd >= 0 { return fd }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return nil
        }

        // Checked with a bound *shorter* than reconnect()'s 0.5s connect delay,
        // so this can never race against the next run's openpty() reusing the
        // same fd number (which would make a leaked fd look "closed").
        func waitForClose(_ fd: Int32, timeout: TimeInterval) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if fcntl(fd, F_GETFD) == -1 { return true }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return fcntl(fd, F_GETFD) == -1
        }

        session.connect()
        guard let fd1 = await waitForLaunch() else {
            Issue.record("test setup: first launch should produce a live masterFD")
            return
        }
        let ptyA = session.pty
        let firstPty = ObjectIdentifier(ptyA)

        session.reconnect() // disconnect() (synchronous teardown) then connect() after a 0.5s delay
        #expect(await waitForClose(fd1, timeout: 0.4 * ciDeadlineScale),
                "run 1's masterFD (\(fd1)) must be closed by disconnect(), not left open across reconnect")

        guard let fd2 = await waitForLaunch() else {
            Issue.record("test setup: reconnect should produce a live masterFD")
            return
        }
        let secondPty = ObjectIdentifier(session.pty)
        #expect(firstPty != secondPty, "reconnect must assign a fresh PTYProcess, not reuse the old one")

        // ISSUE-010 criterion: "reconnecting leaves exactly one child process."
        // `disconnect()`'s `pty.terminate()` resets `pid` to -1 synchronously
        // (before sending SIGKILL asynchronously later), so this confirms run
        // 1's child was signaled before run 2 was ever launched.
        #expect(ptyA.pid <= 0, "run 1's child must have been terminated before/at reconnect, not left running alongside run 2")

        // ISSUE-010 criterion: "a late handleProcessExit from a previous run
        // cannot close the current run's master." Simulate exactly that: a
        // stale exit callback from run 1 arriving after run 2 is already live.
        let statusBeforeStaleExit = session.status
        session.handleProcessExit(1, for: ptyA)
        #expect(session.pty.masterFD >= 0, "a stale exit callback from run 1 must not close run 2's masterFD")
        #expect(session.status == statusBeforeStaleExit, "a stale exit callback from a superseded run must not change current status")

        session.reconnect()
        #expect(await waitForClose(fd2, timeout: 0.4 * ciDeadlineScale),
                "run 2's masterFD (\(fd2)) must be closed by disconnect(), not left open across reconnect")

        guard let fd3 = await waitForLaunch() else {
            Issue.record("test setup: second reconnect should produce a live masterFD")
            return
        }
        let thirdPty = ObjectIdentifier(session.pty)
        #expect(secondPty != thirdPty, "each reconnect must assign a fresh PTYProcess")

        session.disconnect()
        #expect(await waitForClose(fd3, timeout: 3.0 * ciDeadlineScale), "final run's masterFD should be closed after disconnect")
    }

    // MARK: - ISSUE-032: connect() must not assume main-thread isolation

    @Test("RDPSession.connect() does not crash when invoked from a background thread (ISSUE-032)")
    func testConnectFromBackgroundThreadDoesNotCrash() {
        let profile = ConnectionProfile(name: "RDP032", protocolType: .rdp, host: "192.0.2.14", port: 3389)
        let session = RDPSession(profile: profile, password: nil)
        session.xfreerdpLocator = { nil }
        session.msrdAvailable = { _ in false }

        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            // Prior to the ISSUE-032 fix this hit `MainActor.assumeIsolated`
            // inside connect() and trapped the process when not already on main.
            session.connect()
            sem.signal()
        }

        #expect(sem.wait(timeout: guardDeadline(2)) == .success, "connect() must return without trapping when called off-main")
    }

    // MARK: - ISSUE-006: injectable xfreerdp lookup, no unbounded blocking

    // Note: PROBLEMS.md's acceptance criterion is "reaches .error within 1s".
    // With the injected locator this reliably lands in 15-30ms when run alone
    // (no subprocess spawn, no filesystem probing). Under `swift test`'s full
    // 220-test parallel run this same assertion occasionally exceeded 1s purely
    // from scheduler contention across suites, not from any delay in RDPSession
    // itself — so the bound here is loosened to 4s to stay meaningful (proving
    // there is no unbounded/indefinite block, which is what ISSUE-006 was about)
    // without being a flaky proxy for CI scheduling noise. The literal "setup
    // screen appears within 1s" criterion is a manual GUI check and remains
    // outstanding, as PROBLEMS.md notes.
    @Test("RDPSession reaches .error quickly (not unbounded) when the xfreerdp locator returns nil (ISSUE-006)")
    func testMissingXfreerdpReachesErrorQuickly() async throws {
        let profile = ConnectionProfile(name: "RDP006", protocolType: .rdp, host: "192.0.2.12", port: 3389)
        let session = RDPSession(profile: profile, password: nil)
        session.xfreerdpLocator = { nil }
        // Force "no rdp:// handler either" regardless of whether Microsoft
        // Remote Desktop happens to be installed on the machine running this test.
        session.msrdAvailable = { _ in false }

        let start = DispatchTime.now()
        session.connect()

        var reachedError = false
        let boundNanos = UInt64(4_000_000_000 * ciDeadlineScale)
        while DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds < boundNanos {
            if case .error = session.status {
                reachedError = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(reachedError, "status must reach .error quickly (no unbounded which() block) when no RDP client is found")
    }

    /// Every other test injects `xfreerdpLocator`, so without this the bounded
    /// `/usr/bin/which` fallback added for ISSUE-006 — the actual shipping fix
    /// for "blocks on unbounded waitUntilExit()" — is never exercised. This
    /// calls the real, uninjected implementation directly.
    @Test("RDPSession.defaultLocator() returns promptly even when it falls through to the bounded which() lookup (ISSUE-006)")
    func testDefaultLocatorDoesNotBlockUnboundedly() {
        let start = DispatchTime.now()
        _ = RDPSession.defaultLocator()
        let elapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000
        #expect(elapsedSeconds < 3.0 * ciDeadlineScale, "defaultLocator() must not block unboundedly; took \(elapsedSeconds)s")
    }

    // MARK: - Display modes

    @Test("Display mode fullscreen passes /f and no fixed size (ISSUE: no fullscreen)")
    func testFullscreenMode() {
        let args = RDPSession.buildArguments(host: "h", port: 3389, displayMode: .fullscreen)
        #expect(args.contains("/f"))
        #expect(!args.contains(where: { $0.hasPrefix("/size:") }))
        #expect(args.contains("+dynamic-resolution"))
    }

    @Test("Display mode fitWindow scales into the window")
    func testFitWindowMode() {
        let args = RDPSession.buildArguments(host: "h", port: 3389,
                                             size: (1440, 900), displayMode: .fitWindow)
        #expect(args.contains("/size:1440x900"))
        #expect(args.contains("/smart-sizing"))
        #expect(!args.contains("/f"))
        #expect(args.contains("+dynamic-resolution"))
    }

    @Test("Display mode fixedWindow pins a size and does not scale")
    func testFixedWindowMode() {
        let args = RDPSession.buildArguments(host: "h", port: 3389,
                                             size: (1024, 768), displayMode: .fixedWindow)
        #expect(args.contains("/size:1024x768"))
        #expect(!args.contains("/smart-sizing"))
        #expect(!args.contains("/f"))
    }

    @Test("RDP argv builder brackets IPv6 literals in /v: endpoint")
    func testBuildArgumentsBracketsIPv6() {
        let args = RDPSession.buildArguments(host: "2001:db8::42", port: 3389)
        #expect(args.contains("/v:[2001:db8::42]:3389"))
    }

    @Test("RDPSession disarms prompt scanning on disconnect and re-arms on setPasswordForReconnect")
    func testPromptScanDisarmsOnDisconnectAndRearmsOnReconnect() {
        let profile = ConnectionProfile(name: "RDPDisarm", protocolType: .rdp, host: "192.0.2.20", port: 3389)
        let session = RDPSession(profile: profile, password: "initial-secret")
        #expect(session.isPromptScanArmed == true)

        session.disconnect()
        #expect(session.isPromptScanArmed == false)

        session.setPasswordForReconnect("rotated-secret")
        #expect(session.isPromptScanArmed == true)
        #expect(session.password == "rotated-secret")
    }

    @Test("RDPSession still answers a password prompt that arrives after post-spawn grace promotes status to .connected")
    func testLatePasswordPromptDeliveredAfterPostSpawnGrace() throws {
        let profile = ConnectionProfile(name: "RDPLatePrompt", protocolType: .rdp, host: "192.0.2.21", port: 3389)
        let session = RDPSession(profile: profile, password: "late-secret")

        try session.pty.launch(path: "/bin/sh",
                                args: ["-c", "stty -echo; sleep 3"],
                                env: [:],
                                onExit: { _ in },
                                onExitQueue: .global())
        defer {
            session.pty.terminate()
            session.pty.closeMaster()
        }

        let echoDeadline = Date().addingTimeInterval(3.0 * ciDeadlineScale)
        var echoOff = false
        while Date() < echoDeadline {
            if session.pty.echoEnabled() == false { echoOff = true; break }
            usleep(20_000)
        }
        #expect(echoOff, "test setup: child must have disabled echo before proceeding")

        // Simulate the 1.5s post-spawn grace window promoting the session to
        // .connected before xfreerdp finishes XQuartz/TCP/TLS setup and prompts.
        session.markConnectingForTesting()
        #expect(session.status == .connecting)
        session.promoteAfterPostSpawnGraceIfConnecting()
        #expect(session.status == .connected)
        #expect(session.isPromptScanArmed == true, "prompt scanning must remain armed after grace promotion")
        #expect(session.password == "late-secret", "password reference must still be held for a late prompt")

        // Late prompt arrives after promotion to .connected: must still deliver
        // the password, then disarm scanning and drop the password reference.
        session.handlePossiblePasswordPrompt(in: Data("Password:".utf8), on: DispatchQueue.global())
        #expect(session.passwordHandled == true, "must deliver when a prompt arrives after grace promotion")
        #expect(session.password == nil, "password reference must be dropped once delivered")
        #expect(session.isPromptScanArmed == false, "prompt scanning must disarm once delivered")
    }
}

/// Thread-safe invocation counter for the ISSUE-009 test above.
private final class InvocationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
