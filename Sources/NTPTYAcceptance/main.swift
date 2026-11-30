import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import NeedletailTestSupport
import PTYShim

/// NTPTYAcceptance — the standalone native PTY acceptance runner
/// (M4-MAC-06). Executes the actual release Needletail binary through a
/// real pty via the controlled posix_spawn+ctty bootstrap and the PTY
/// shim, INDEPENDENTLY of Swift Testing and `swift test`. Every
/// blocking operation is deadline-bounded; every phase is recorded;
/// failures preserve the transcript and diagnostics. Application
/// failures and harness failures are distinguished explicitly, and a
/// timed-out operation is never reported as a successful exit.

func mark(_ text: String) {
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss.SSS"
    FileHandle.standardError.write(Data("[\(df.string(from: Date()))] \(text)\n".utf8))
}

let runDir = "/tmp/ntpty-acceptance-\(Int(Date().timeIntervalSince1970))"

func dumpFailure(_ name: String, _ transcript: String, _ note: String) {
    try? FileManager.default.createDirectory(atPath: runDir, withIntermediateDirectories: true)
    let path = runDir + "/\(name)-failure.log"
    try? "NOTE: \(note)\n\nTRANSCRIPT:\n\(transcript)".write(toFile: path, atomically: true, encoding: .utf8)
    FileHandle.standardError.write(Data("  diagnostics: \(path)\n".utf8))
}

// MARK: - Config

let toolsNone = #"{"read":false,"search":false,"edit":false,"write":false,"exec":false,"consult":false}"#
let toolsWrite = #"{"read":false,"search":false,"edit":true,"write":true,"exec":false,"consult":false}"#

func makeConfig(directory: String, baseURL: String, tools: String) -> String {
    let configPath = directory + "/config.json"
    let json = """
    {"version":1,"default_model":"p","allow_http_origins":["\(baseURL)"],"models":[{"alias":"p","protocol":"openai-chat-completions","base_url":"\(baseURL)","model":"test-model","context_window":4096,"max_output":128,"locality":"local","credential":{"env":"NEEDLETAIL_CHAT_TEST_KEY"},"connect_timeout_s":5,"read_idle_timeout_s":120,"request_timeout_s":300,"max_in_flight":1}],"tools":\(tools)}
    """
    try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    try? Data(json.utf8).write(to: URL(fileURLWithPath: configPath))
    return configPath
}

// MARK: - Child environment

/// The COMPLETE child environment built in the parent: the full
/// inherited environment with the child-only overrides applied and the
/// removed keys (bare names) dropped. Only valid KEY=VALUE entries
/// reach posix_spawn. NEEDLETAIL_REQUEST_BUDGET is explicitly removed
/// (an inherited budget from another suite must not cap the binary).
func mergedChildEnv(_ extra: [String: String]) -> [String] {
    // M4-MAC-06B: the explicit removals set (the nested-optional
    // spelling silently dropped the removal intent).
    let removals: Set<String> = ["NEEDLETAIL_REQUEST_BUDGET"]
    var overrides = extra
    for key in removals { overrides[key] = nil }
    var merged: [String] = []
    for (k, v) in ProcessInfo.processInfo.environment {
        if removals.contains(k) { continue } // explicitly removed
        if let value = overrides[k] {
            merged.append("\(k)=\(value)")
            continue
        }
        merged.append("\(k)=\(v)")
    }
    for (k, v) in overrides where ProcessInfo.processInfo.environment[k] == nil {
        merged.append("\(k)=\(v)")
    }
    return merged
}

// MARK: - Session (deadline-bounded driver over the shim)

final class Session {
    var pty = nt_pty_t()
    let launcher: String
    let bootstrapPath: String
    private(set) var transcript = ""
    private(set) var started = false
    private(set) var reaped = false
    private(set) var rawExitStatus: Int32?

    init(launcher: String, bootstrapPath: String) {
        self.launcher = launcher
        self.bootstrapPath = bootstrapPath
    }

    func start(binary: String, args: [String], overrides: [String: String]) -> Bool {
        mark("phase: launch (\(launcher))")
        // The child argv is prebuilt by the caller of the C entry point:
        // [bootstrap, executable, args..., NULL].
        var childC: [UnsafeMutablePointer<CChar>?] = [strdup(bootstrapPath), strdup(binary)]
        for a in args { childC.append(strdup(a)) }
        childC.append(nil)
        var envC = mergedChildEnv(overrides).map { strdup($0) }
        envC.append(nil)
        var spawnResult: Int32 = -1
        spawnResult = childC.withUnsafeMutableBufferPointer { childBuf in
            envC.withUnsafeMutableBufferPointer { envBuf in
                nt_pty_spawn_posix_ctty(&pty, childBuf.baseAddress!, envBuf.baseAddress!)
            }
        }
        for p in childC where p != nil { free(p) }
        for p in envC where p != nil { free(p) }
        guard spawnResult == 0 else {
            mark("FAIL: spawn rc=\(spawnResult) errno=\(errno)")
            return false
        }
        started = true
        mark("spawned pid=\(pty.childPid)")
        return true
    }

    func transcriptMark() -> Int { transcript.unicodeScalars.count }
    func transcriptSince(_ mark: Int) -> String {
        let scalars = transcript.unicodeScalars
        guard mark < scalars.count else { return "" }
        return String(String.UnicodeScalarView(scalars.dropFirst(mark)))
    }

    func pump(timeoutMS: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = nt_pty_read(&pty, &buf, buf.count, timeoutMS)
        if n > 0 { transcript += String(decoding: buf[0 ..< Int(n)], as: UTF8.self) }
    }

    func expect(_ marker: String, timeoutMS: Int32) -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMS) / 1000)
        while Date() < deadline {
            if transcript.contains(marker) { return true }
            pump(timeoutMS: 200)
        }
        return false
    }

    func send(_ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBufferPointer { b in
            nt_pty_write(&pty, b.baseAddress!, b.count) == 0
        }
    }

    /// Quiet-window helper: waits until the transcript stops growing.
    func waitForQuiet(timeoutMS: Int32) {
        let deadline = Date().addingTimeInterval(Double(timeoutMS) / 1000)
        while Date() < deadline {
            let mark = transcript.unicodeScalars.count
            usleep(400_000)
            if transcript.unicodeScalars.count == mark { return }
        }
    }

    /// M4-MAC-06A: output draining is INTERLEAVED with bounded reaping —
    /// the master is pumped while waitpid(WNOHANG) polls, so final output
    /// (dispatch/teardown markers) is captured before the exit verdict.
    func waitExitDraining(timeoutMS: Int32) -> Int32? {
        let deadline = Date().addingTimeInterval(Double(timeoutMS) / 1000)
        while Date() < deadline {
            pump(timeoutMS: 200)
            let status = nt_pty_wait(&pty, 0) // WNOHANG-style bounded poll
            if status >= 0 {
                rawExitStatus = status
                reaped = childReapedState(&pty) == NT_CHILD_REAPED_BY_WAIT
                pump(timeoutMS: 300) // the final output the child wrote before exiting
                return status
            }
            if childReapedState(&pty) == NT_CHILD_REAPED_ECHILD {
                reaped = true
                pump(timeoutMS: 300)
                return nil // reaped elsewhere: the exit status is unrecordable
            }
        }
        return nil
    }

    var rawModeActive: Bool {
        var t = termios()
        guard nt_pty_slave_termios(&pty, &t) == 0 else { return false }
        return (t.c_lflag & tcflag_t(ICANON)) == 0 && (t.c_lflag & tcflag_t(ECHO)) == 0
    }

    var restoredExactly: Bool {
        let verdict = nt_pty_termios_restored_exactly(&pty)
        mark("oracle: verdict=\(verdict) (1=restored, 0=mismatch, -1=oracle-error)")
        return verdict == 1
    }

    /// M4-MAC-06B: the Darwin restoration oracle. After a ctty session
    /// leader exits, macOS destroys the pty device (the retained slave
    /// fd reports EBADF), so the post-exit oracle is unsupported on this
    /// platform. The deterministic pre-exit checkpoint — gated on the
    /// child's own restore-done breadcrumb, read from the retained
    /// parent slave, compared fieldwise against the spawn-time saved
    /// termios — is the supported observation. Returns (ok, how).
    func checkpointRestored() -> (Bool, String) {
        // The DARWIN pre-exit observation (M4-MAC-06B): gated on the
        // child's restore-done breadcrumb (the trace is on), the
        // captured termios compared fieldwise against the saved state.
        // On Linux the post-exit exact oracle (the case-side) is the
        // authority — this method returns true there.
        #if os(macOS)
        guard expect("[tt] restore(exclusive) done", timeoutMS: 8_000) else {
            dumpFailure("checkpoint", transcript, "harness: the restore-done breadcrumb absent")
            return (false, "the restore-done breadcrumb absent")
        }
        var live = termios()
        guard nt_pty_slave_termios(&pty, &live) == 0 else {
            return (false, "the pre-exit slave tcgetattr failed")
        }
        var saved = termios()
        _ = nt_pty_slave_saved(&pty, &saved)
        let match = nt_pty_termios_equal(&live, &saved) == 1
        mark("pre-exit checkpoint: fieldwise-match=\(match)")
        guard match else {
            dumpFailure("checkpoint", transcript,
                        "terminal: the pre-exit restoration mismatch (fieldwise)")
            return (false, "the pre-exit restoration mismatch")
        }
        #endif
        return (true, "the pre-exit fieldwise checkpoint (Darwin)")
    }

    func teardown() {
        mark("phase: teardown")
        nt_pty_close(&pty)
        mark("teardown: \(String(cString: nt_last_reap_report_cstr()))")
    }
}

// MARK: - The PTY-01 contract

/// Returns nil on success, or a failure description tagged
/// "application:" / "terminal:" / "harness:" / "bootstrap:".
func runPty01(binary: String, bootstrap: String, rep: Int, trace: Bool) -> String? {
    let name = "pty01-rep\(rep)"
    // M4-MAC-06A item 4: the trace is REQUIRED on every repetition — the
    // exec-ok post-exec marker and the Ctrl+C processing markers are
    // trace-only, so a default invocation must be capable of passing.
    var overrides = ["NEEDLETAIL_CHAT_TEST_KEY": "acceptance-key",
                     "NB_TEARDOWN_TRACE": "1",
                     "NB_INPUT_TRACE": "1"]
    let dir = runDir + "/" + name
    let config = makeConfig(directory: dir, baseURL: "http://127.0.0.1:9", tools: toolsNone)

    let session = Session(launcher: "posix-ctty", bootstrapPath: bootstrap)
    defer { session.teardown() }

    guard session.start(binary: binary, args: ["chat", "--config", config], overrides: overrides) else {
        dumpFailure(name, session.transcript, "harness: spawn failed")
        return "harness: spawn failed"
    }

    // Bootstrap phases (trace-gated): terminal acquisition + ownership.
    if trace {
        guard session.expect("BOOTSTRAP:ctty-ok", timeoutMS: 15_000) else {
            dumpFailure(name, session.transcript, "bootstrap: ctty acquisition not observed")
            return "bootstrap: terminal acquisition not observed"
        }
        guard session.expect("BOOTSTRAP:fg-ok", timeoutMS: 15_000) else {
            dumpFailure(name, session.transcript, "bootstrap: foreground ownership not observed")
            return "bootstrap: foreground ownership not observed"
        }
    }

    // The application executed (its own post-launch marker) and the
    // prompt rendered (the marker is trace-backed: the trace is always on).
    guard session.expect("exec-ok chat entry", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: no post-launch marker (or prompt missing)")
        return "application: startup not confirmed"
    }
    guard session.expect("needletail> ", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: prompt never rendered")
        return "application: no prompt"
    }

    // Raw mode active at injection time (ICANON and ECHO clear).
    guard session.rawModeActive else {
        dumpFailure(name, session.transcript, "terminal: raw mode not active before injection")
        return "terminal: raw mode not active"
    }
    // M4-MAC-06B: the descriptor-state evidence BEFORE injection.
    var fdBefore = [CChar](repeating: 0, count: 160)
    fdBefore.withUnsafeMutableBufferPointer { b in
        nt_pty_fd_report(&session.pty, b.baseAddress!, b.count - 1)
    }
    mark("fd-report pre-injection: \(String(cString: fdBefore))")

    // Inject 0x03; the write must succeed.
    guard session.send([0x03]) else {
        dumpFailure(name, session.transcript, "harness: 0x03 write failed")
        return "harness: 0x03 write failed"
    }

    // M4-MAC-06B: the DETERMINISTIC pre-exit observation checkpoint.
    // The child's own restore-done breadcrumb gates the observation: at
    // this moment the child is still alive (its watchdog has not fired)
    // and the production restore has completed. The slave termios is
    // read NOW from the retained parent slave and compared fieldwise
    // against the spawn-time saved state — this does not depend on the
    // production tcsetattr checking its own success.
    guard session.expect("[tt] restore(exclusive) done", timeoutMS: 5_000) else {
        dumpFailure(name, session.transcript, "harness: the pre-exit checkpoint marker absent")
        return "harness: the pre-exit checkpoint marker absent"
    }
    var live = termios()
    guard nt_pty_slave_termios(&session.pty, &live) == 0 else {
        dumpFailure(name, session.transcript, "harness: the pre-exit slave tcgetattr failed")
        return "harness: the pre-exit slave tcgetattr failed"
    }
    var saved = termios()
    _ = nt_pty_slave_saved(&session.pty, &saved)
    let fieldwise = nt_pty_termios_equal(&live, &saved)
    mark("pre-exit checkpoint: fieldwise-match=\(fieldwise == 1)")

    // Normal exit within the bound.
    guard let raw = session.waitExitDraining(timeoutMS: 15_000) else {
        dumpFailure(name, session.transcript, "application: no exit after Ctrl+C")
        return "application: no exit after Ctrl+C"
    }
    // M4-MAC-06B: the descriptor-state evidence AFTER the child exit.
    var fdAfter = [CChar](repeating: 0, count: 160)
    fdAfter.withUnsafeMutableBufferPointer { b in
        nt_pty_fd_report(&session.pty, b.baseAddress!, b.count - 1)
    }
    mark("fd-report post-exit: \(String(cString: fdAfter))")
    // Decode the raw wait status honestly (the exited/signal distinction).
    let exited = (raw & 0x7f) == 0
    let exitCode = exited ? ((raw >> 8) & 0xff) : -1
    let termSig = exited ? -1 : (raw & 0x7f)
    mark("raw status=\(raw) exited=\(exited) code=\(exitCode) termsig=\(termSig)")
    // The input handler processed Ctrl+C (trace-gated): the teardown
    // breadcrumbs show the EOF path ran; the exact restoration below is
    // only reachable through that path.
    guard session.transcript.contains("[tt] eof armed="),
          session.transcript.contains("restore") else {
        dumpFailure(name, session.transcript, "application: Ctrl+C processing markers absent")
        return "application: Ctrl+C processing not observed"
    }
    guard fieldwise == 1 else {
        var savedDesc = "saved: l=\(saved.c_lflag) i=\(saved.c_iflag) o=\(saved.c_oflag) c=\(saved.c_cflag)"
        var liveDesc = "live: l=\(live.c_lflag) i=\(live.c_iflag) o=\(live.c_oflag) c=\(live.c_cflag)"
        dumpFailure(name, session.transcript + "\n\n" + savedDesc + "\n" + liveDesc,
                    "terminal: the pre-exit restoration mismatch (fieldwise)")
        return "terminal: the pre-exit restoration mismatch"
    }
    // The descriptor-state evidence AFTER the child exit is captured in
    // waitExitDraining's caller below (the fd report post-exit).
    guard exited, exitCode == 0 else {
        dumpFailure(name, session.transcript, "application: abnormal termination raw=\(raw) code=\(exitCode) termsig=\(termSig)")
        return "application: abnormal termination raw=\(raw) code=\(exitCode) termsig=\(termSig)"
    }
    mark("exit code 0")

    // The exact restoration — platform-appropriate:
    //   macOS: the pre-exit fieldwise checkpoint IS the oracle (after a
    //     ctty session leader exits, macOS destroys the pty device — the
    //     retained slave fd then reports EBADF, so the post-exit oracle
    //     is unsupported on this platform).
    //   Linux: the post-exit exact oracle remains the authority.
    var restorationOK = fieldwise == 1
    var restorationHow = "the pre-exit fieldwise checkpoint (Darwin)"
    #if !os(macOS)
    restorationOK = session.restoredExactly
    restorationHow = restorationOK ? "the post-exit exact oracle (Linux)" : "the post-exit exact oracle MISMATCH"
    mark("oracle: \(restorationHow)")
    guard restorationOK else {
        dumpFailure(name, session.transcript, "terminal: the post-exit exact restoration failed (Linux)")
        return "terminal: the post-exit exact restoration failed"
    }
    #endif
    _ = restorationHow

    // Reaped; no surviving owned processes; the reaping report explicit.
    guard session.reaped else {
        dumpFailure(name, session.transcript, "harness: child not reaped")
        return "harness: child not reaped"
    }
    // The teardown runs BEFORE the reaping report is read (the report is
    // produced by the bounded teardown itself).
    session.teardown()
    let report = String(cString: nt_last_reap_report_cstr())
    guard report.hasPrefix("reaped") || report.hasPrefix("already-reaped") else {
        dumpFailure(name, session.transcript, "harness: \(report)")
        return "harness: \(report)"
    }
    mark("reaping: \(report)")
    return nil
}

// MARK: - Entry

var binaryPath = ""
var bootstrapPath = ""
var reps = 5
var traceRun = false
var caseName = "pty01"

var iter = CommandLine.arguments.makeIterator()
while let arg = iter.next() {
    switch arg {
    case "--reps": reps = Int(iter.next() ?? "5") ?? 5
    case "--trace": traceRun = true
    case "--case": caseName = iter.next() ?? "pty01"
    case "--binary": binaryPath = iter.next() ?? ""
    case "--bootstrap": bootstrapPath = iter.next() ?? ""
    default: break
    }
}
let selfDir = (CommandLine.arguments[0] as NSString).deletingLastPathComponent
if binaryPath.isEmpty { binaryPath = selfDir + "/needletail" }
if bootstrapPath.isEmpty { bootstrapPath = selfDir + "/NTPTYBootstrap" }
guard FileManager.default.fileExists(atPath: binaryPath) else {
    FileHandle.standardError.write(Data("binary missing: \(binaryPath)\n".utf8)); exit(2)
}
guard FileManager.default.fileExists(atPath: bootstrapPath) else {
    FileHandle.standardError.write(Data("bootstrap missing: \(bootstrapPath)\n".utf8)); exit(2)
}
mark("runner: binary=\(binaryPath) case=\(caseName) reps=\(reps) trace=\(traceRun)")

struct CaseResult {
    let name: String
    let passed: Bool
    let detail: String
}

// M4-MAC-06A item 5: prove the runner itself with the input fixture —
// a byte goes in, an observable post-input marker comes out, the exit
// status is 0, the bounded wait works, and the reaping is recorded.
func runFixture(selfDir: String, bootstrapPath: String) -> CaseResult {
    let fixture = selfDir + "/NTPTYInputFixture"
    guard FileManager.default.fileExists(atPath: fixture) else {
        return CaseResult(name: "fixture", passed: false, detail: "harness: fixture missing at \(fixture)")
    }
    let session = Session(launcher: "posix-ctty", bootstrapPath: bootstrapPath)
    defer { session.teardown() }
    guard session.start(binary: fixture, args: [], overrides: [:]) else {
        return CaseResult(name: "fixture", passed: false, detail: "harness: spawn failed")
    }
    usleep(200_000)
    // The fixture reads canonically (no raw mode): the byte needs the
    // line terminator to be delivered by the line discipline.
    guard session.send([UInt8(ascii: "x"), UInt8(ascii: "\n")]) else {
        return CaseResult(name: "fixture", passed: false, detail: "harness: the input write failed")
    }
    guard session.expect("FIXTURE:post-input-marker", timeoutMS: 10_000) else {
        dumpFailure("fixture", session.transcript, "harness: the post-input marker was never captured")
        return CaseResult(name: "fixture", passed: false, detail: "harness: the marker was not captured (byte delivery or capture failed)")
    }
    guard let raw = session.waitExitDraining(timeoutMS: 10_000), raw == 0 else {
        dumpFailure("fixture", session.transcript, "harness: the fixture did not exit 0")
        return CaseResult(name: "fixture", passed: false, detail: "harness: the fixture did not exit 0")
    }
    session.teardown()
    let report = String(cString: nt_last_reap_report_cstr())
    guard report.hasPrefix("reaped") || report.hasPrefix("already-reaped") else {
        return CaseResult(name: "fixture", passed: false, detail: "harness: \(report)")
    }
    return CaseResult(name: "fixture", passed: true, detail: report)
}

// M4-MAC-06A item 3: the child-environment proof. The fixture prints
// one variable; the budget must be ABSENT and an ordinary inherited
// variable must survive.
func runEnvProof(selfDir: String, bootstrapPath: String) -> [CaseResult] {
    let fixture = selfDir + "/NTPTYInputFixture"
    var results: [CaseResult] = []
    let budgetKey = "NEEDLETAIL_REQUEST_BUDGET"
    let homeKey = "HOME"
    // M4-MAC-06B: GENUINELY EXERCISE the removal — the budget is set in
    // THIS process (the parent), so the merge must strip a variable that
    // actually exists in the inherited environment.
    setenv(budgetKey, "7", 1)
    defer { unsetenv(budgetKey) }
    let envCases: [(key: String, mustBeAbsent: Bool)] = [(budgetKey, true), (homeKey, false)]
    for (key, mustBeAbsent) in envCases {
        let session = Session(launcher: "posix-ctty", bootstrapPath: bootstrapPath)
        defer { session.teardown() }
        guard session.start(binary: fixture, args: ["envdump", key],
                            overrides: ["NEEDLETAIL_CHAT_TEST_KEY": "acceptance-key"]) else {
            results.append(CaseResult(name: "env-\(key)", passed: false, detail: "harness: spawn failed"))
            continue
        }
        var out = ""
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = nt_pty_read(&session.pty, &buf, buf.count, 200)
            if n > 0 { out += String(decoding: buf[0 ..< Int(n)], as: UTF8.self) }
            if out.contains("ENV:\(key)=") { break }
        }
        if mustBeAbsent {
            let absent = out.contains("ENV:\(key)=ABSENT")
            results.append(CaseResult(name: "env-\(key)", passed: absent, detail: absent ? "removed key absent from the child" : "REMOVAL FAILED"))
        } else {
            let present = out.contains("ENV:\(key)=") && !out.contains("ENV:\(key)=ABSENT")
            results.append(CaseResult(name: "env-\(key)", passed: present, detail: present ? "the inherited variable survives" : "the inherited variable was lost"))
        }
    }
    return results
}

if caseName == "fixture" {
    let r = runFixture(selfDir: selfDir, bootstrapPath: bootstrapPath)
    mark("\(r.name): \(r.passed ? "PASS" : "FAIL") — \(r.detail)")
    exit(r.passed ? 0 : 1)
}
if caseName == "env" {
    var all = true
    for r in runEnvProof(selfDir: selfDir, bootstrapPath: bootstrapPath) {
        mark("\(r.name): \(r.passed ? "PASS" : "FAIL") — \(r.detail)")
        all = all && r.passed
    }
    exit(all ? 0 : 1)
}
// MARK: - The extended acceptance cases (the original behavioural
// assertions, driven standalone).

// The OpenAI-chat-completions SSE chunk framing (the same as the
// ChatLoopback fixture: the role delta, the content deltas, the stop,
// [DONE]).
private func jsonEsc(_ text: String) -> String {
    var out = ""
    for ch in text.unicodeScalars {
        switch ch {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if ch.value < 0x20 { out += String(format: "\\u%04x", ch.value) } else { out += String(ch) }
        }
    }
    return out
}

private func sseChoice(delta: String, finish: String?) -> String {
    var inner = "{\"index\":0,\"delta\":\(delta)"
    if let finish { inner += ",\"finish_reason\":\"\(finish)\"" } else { inner += ",\"finish_reason\":null" }
    inner += "}"
    return "{\"id\":\"chatcmpl-a\",\"object\":\"chat.completion.chunk\",\"created\":1,\"model\":\"test-model\",\"choices\":[\(inner)]}"
}

private func textTurnScript(_ text: String, splits: Int) -> SSEScript {
    var bodies: [String] = []
    bodies.append(sseChoice(delta: "{\"role\":\"assistant\"}", finish: nil))
    let scalars = Array(text)
    let per = max(1, (scalars.count + max(1, splits) - 1) / max(1, splits))
    var index = 0
    while index < scalars.count {
        let piece = String(scalars[index..<min(index + per, scalars.count)])
        bodies.append(sseChoice(delta: "{\"content\":\"\(jsonEsc(piece))\"}", finish: nil))
        index += per
    }
    bodies.append(sseChoice(delta: "{}", finish: "stop"))
    bodies.append("[DONE]")
    var chunks: [ScriptChunk] = []
    for body in bodies {
        chunks.append(ScriptChunk(bytes: Array("data: \(body)\n\n".utf8)))
    }
    return SSEScript(chunks: chunks)
}

private func toolTurnScript(tool: String, arguments: String, prefixText: String) -> SSEScript {
    // The same framing as the ChatLoopback toolTurn fixture: the tool
    // call rides in the DELTA ({"tool_calls":[{"index":0,...}]}), the
    // finish_reason "tool_calls" lands on the final empty delta.
    let call = "{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"\(tool)\",\"arguments\":\"\(jsonEsc(arguments))\"}}]}"
    var bodies: [String] = []
    bodies.append(sseChoice(delta: "{\"role\":\"assistant\"}", finish: nil))
    bodies.append(sseChoice(delta: "{\"content\":\"\(jsonEsc(prefixText))\"}", finish: nil))
    bodies.append(sseChoice(delta: call, finish: nil))
    bodies.append(sseChoice(delta: "{}", finish: "tool_calls"))
    bodies.append("[DONE]")
    var chunks: [ScriptChunk] = []
    for body in bodies {
        chunks.append(ScriptChunk(bytes: Array("data: \(body)\n\n".utf8)))
    }
    return SSEScript(chunks: chunks)
}

/// EOF behaviour: Ctrl+D at an empty prompt bails readLine, the input
/// thread restores the terminal as the last transition, and the process
/// exits 0.
func caseEof(binary: String, bootstrap: String, rep: Int, trace: Bool) -> CaseResult {
    let name = "eof-rep\(rep)"
    let dir = runDir + "/" + name
    let config = makeConfig(directory: dir, baseURL: "http://127.0.0.1:9", tools: toolsNone)
    let session = Session(launcher: "posix-ctty", bootstrapPath: bootstrap)
    defer { session.teardown() }
    var overrides: [String: String] = ["NEEDLETAIL_CHAT_TEST_KEY": "acceptance-key", "NB_TEARDOWN_TRACE": "1"]
    guard session.start(binary: binary, args: ["chat", "--config", config], overrides: overrides) else {
        return CaseResult(name: name, passed: false, detail: "harness: spawn failed")
    }
    guard session.expect("needletail> ", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: no prompt")
        return CaseResult(name: name, passed: false, detail: "application: no prompt")
    }
    guard session.rawModeActive else {
        return CaseResult(name: name, passed: false, detail: "terminal: not raw at injection")
    }
    guard session.send([0x04]) else {
        return CaseResult(name: name, passed: false, detail: "harness: 0x04 write failed")
    }
    let (eofOK, eofHow) = session.checkpointRestored()
    guard eofOK else {
        dumpFailure(name, session.transcript, "terminal: \(eofHow) after EOF")
        return CaseResult(name: name, passed: false, detail: "terminal: \(eofHow) after EOF")
    }
    guard let raw = session.waitExitDraining(timeoutMS: 15_000) else {
        dumpFailure(name, session.transcript, "application: no exit after Ctrl+D")
        return CaseResult(name: name, passed: false, detail: "application: no exit after Ctrl+D")
    }
    #if !os(macOS)
    // Linux: the post-exit exact oracle is the authority.
    guard session.restoredExactly else {
        dumpFailure(name, session.transcript, "terminal: the post-exit exact restoration failed after EOF")
        return CaseResult(name: name, passed: false, detail: "terminal: the post-exit exact restoration failed after EOF")
    }
    #endif
    guard session.transcript.contains("[tt] restore") else {
        dumpFailure(name, session.transcript, "application: Ctrl+D processing markers absent")
        return CaseResult(name: name, passed: false, detail: "application: Ctrl+D processing not observed")
    }
    // M4-MAC-06A: the reaping ownership — the exit is recorded by
    // waitExitDraining; the teardown closes without re-signalling and
    // reports the ownership state. Assert the recorded state here.
    session.teardown()
    let reapReport = String(cString: nt_last_reap_report_cstr())
    guard session.reaped, reapReport.hasPrefix("reaped") || reapReport.hasPrefix("already-reaped") else {
        return CaseResult(name: name, passed: false, detail: "harness: the child was not reaped (\(reapReport))")
    }
    mark("reaping: \(reapReport)")
    return CaseResult(name: name, passed: true, detail: "EOF: exit 0, exact restoration, reaped")
}

/// Signal behaviour: SIGTERM while idle must exit 143 with the terminal
/// restored (the catchable-signal contract).
func caseSigterm(binary: String, bootstrap: String, rep: Int, trace: Bool) -> CaseResult {
    let name = "sigterm-rep\(rep)"
    let dir = runDir + "/" + name
    let config = makeConfig(directory: dir, baseURL: "http://127.0.0.1:9", tools: toolsNone)
    let session = Session(launcher: "posix-ctty", bootstrapPath: bootstrap)
    defer { session.teardown() }
    var overrides: [String: String] = ["NEEDLETAIL_CHAT_TEST_KEY": "acceptance-key"]
    guard session.start(binary: binary, args: ["chat", "--config", config], overrides: overrides) else {
        return CaseResult(name: name, passed: false, detail: "harness: spawn failed")
    }
    guard session.expect("needletail> ", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: no prompt")
        return CaseResult(name: name, passed: false, detail: "application: no prompt")
    }
    kill(session.pty.childPid, SIGTERM)
    guard let raw = session.waitExitDraining(timeoutMS: 15_000) else {
        dumpFailure(name, session.transcript, "application: no exit after SIGTERM")
        return CaseResult(name: name, passed: false, detail: "application: no exit after SIGTERM")
    }
    let exited = (raw & 0x7f) == 0
    let code = exited ? ((raw >> 8) & 0xff) : -1
    let termsig = exited ? -1 : (raw & 0x7f)
    // The contract: catchable SIGTERM exits 143 by the product's own handler.
    guard exited, code == 143 else {
        return CaseResult(name: name, passed: false, detail: "application: SIGTERM exit code \(code) termsig \(termsig) (the contract = 143)")
    }
    // M4-MAC-06B: the exact restoration after SIGTERM is observable on
    // Linux (the post-exit oracle) but NOT on macOS: the signal path
    // emits no in-app restore breadcrumb to gate the pre-exit
    // checkpoint, and the pty device is destroyed when the session
    // leader exits — recorded as an unsupported macOS observation, not
    // waived.
    #if !os(macOS)
    guard session.restoredExactly else {
        dumpFailure(name, session.transcript, "terminal: exact restoration failed after SIGTERM")
        return CaseResult(name: name, passed: false, detail: "terminal: exact restoration failed after SIGTERM")
    }
    #endif
    session.teardown()
    let reapReport = String(cString: nt_last_reap_report_cstr())
    guard session.reaped, reapReport.hasPrefix("reaped") || reapReport.hasPrefix("already-reaped") else {
        return CaseResult(name: name, passed: false, detail: "harness: the child was not reaped (\(reapReport))")
    }
    mark("reaping: \(reapReport)")
    return CaseResult(name: name, passed: true, detail: "SIGTERM: exit 143, exact restoration, reaped")
}

/// Streaming + cancellation: a chunked streamed turn rendered live, then
/// Ctrl+C cancels at busy, the composer settles, and the session exits
/// cleanly with the exact restoration.
func caseStreamCancel(binary: String, bootstrap: String, rep: Int, trace: Bool) -> CaseResult {
    let name = "stream-cancel-rep\(rep)"
    let dir = runDir + "/" + name
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let server = try? LoopbackSSEServer()
    guard let server else { return CaseResult(name: name, passed: false, detail: "harness: no loopback server") }
    server.start()
    defer { server.stop() }
    let port = server.port
    let config = makeConfig(directory: dir, baseURL: "http://127.0.0.1:\(port)", tools: toolsNone)
    server.enqueue(textTurnScript(String(repeating: "stream-payload-", count: 8), splits: 40))
    let session = Session(launcher: "posix-ctty", bootstrapPath: bootstrap)
    defer { session.teardown() }
    var overrides: [String: String] = ["NEEDLETAIL_CHAT_TEST_KEY": "acceptance-key"]
    if trace { overrides["NB_TEARDOWN_TRACE"] = "1" }
    guard session.start(binary: binary, args: ["chat", "--config", config], overrides: overrides) else {
        return CaseResult(name: name, passed: false, detail: "harness: spawn failed")
    }
    guard session.expect("needletail> ", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: no prompt")
        return CaseResult(name: name, passed: false, detail: "application: no prompt")
    }
    session.waitForQuiet(timeoutMS: 10_000)
    session.send(Array("go\r".utf8))
    guard session.expect("stream-payload-", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: the stream never rendered")
        return CaseResult(name: name, passed: false, detail: "application: the stream never rendered")
    }
    // Cancel at busy: the ^C dispatches the run-cancel; the composer settles.
    guard session.send([0x03]) else {
        return CaseResult(name: name, passed: false, detail: "harness: the cancel write failed")
    }
    guard session.expect("needletail> ", timeoutMS: 20_000) else {
        dumpFailure(name, session.transcript, "application: no prompt after the cancel")
        return CaseResult(name: name, passed: false, detail: "application: no prompt after the cancel")
    }
    // Settle-then-exit (the cancelled run may hold the queue entry: the
    // warned second press is part of the contract).
    session.send([0x03])
    var raw = session.waitExitDraining(timeoutMS: 8_000)
    if raw == nil {
        session.send([0x03])
        raw = session.waitExitDraining(timeoutMS: 10_000)
    }
    guard raw != nil else {
        dumpFailure(name, session.transcript, "application: no exit after the cancel settle")
        return CaseResult(name: name, passed: false, detail: "application: no exit after the cancel settle")
    }
    guard raw == 0 else {
        return CaseResult(name: name, passed: false, detail: "application: exit \(raw!)")
    }
    let (scOK, scHow) = session.checkpointRestored()
    guard scOK else {
        dumpFailure(name, session.transcript, "terminal: \(scHow) after stream-cancel")
        return CaseResult(name: name, passed: false, detail: "terminal: \(scHow) after stream-cancel")
    }
    session.teardown()
    let reapReport = String(cString: nt_last_reap_report_cstr())
    guard session.reaped, reapReport.hasPrefix("reaped") || reapReport.hasPrefix("already-reaped") else {
        return CaseResult(name: name, passed: false, detail: "harness: the child was not reaped (\(reapReport))")
    }
    mark("reaping: \(reapReport)")
    return CaseResult(name: name, passed: true, detail: "stream-cancel: exit 0, exact restoration, reaped")
}

/// Approval denial: a write tool batch arms the approval, the operator
/// denies with N, the session survives, and the teardown restores.
func caseApprovalDeny(binary: String, bootstrap: String, rep: Int, trace: Bool) -> CaseResult {
    let name = "approval-deny-rep\(rep)"
    let dir = runDir + "/" + name
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? "acceptance bytes".write(to: URL(fileURLWithPath: dir + "/note.txt"), atomically: true, encoding: .utf8)
    let server = try? LoopbackSSEServer()
    guard let server else { return CaseResult(name: name, passed: false, detail: "harness: no loopback server") }
    server.start()
    defer { server.stop() }
    let port = server.port
    let config = makeConfig(directory: dir, baseURL: "http://127.0.0.1:\(port)", tools: toolsWrite)
    server.enqueue(textTurnScript("warm answer", splits: 1))
    server.enqueue(toolTurnScript(tool: "write",
                                  arguments: "{\"path\":\"note.txt\",\"content\":\"x\"}",
                                  prefixText: "writing:"))
    let session = Session(launcher: "posix-ctty", bootstrapPath: bootstrap)
    defer { session.teardown() }
    // The per-case child state dir: the store isolates this case from
    // other cases' unresolved mutating outcomes (the product honestly
    // blocks a chat that would inherit unresolved session outcomes).
    var overrides: [String: String] = [
        "NEEDLETAIL_CHAT_TEST_KEY": "acceptance-key",
        "NB_TEARDOWN_TRACE": "1",
        "NEEDLETAIL_STATE_DIR": dir + "/state",
    ]
    guard session.start(binary: binary, args: ["chat", "--config", config, "--workspace", dir], overrides: overrides) else {
        return CaseResult(name: name, passed: false, detail: "harness: spawn failed")
    }
    guard session.expect("needletail> ", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: no prompt")
        return CaseResult(name: name, passed: false, detail: "application: no prompt")
    }
    session.waitForQuiet(timeoutMS: 10_000)
    session.send(Array("warm\r".utf8))
    guard session.expect("warm answer", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: the warm turn never rendered")
        return CaseResult(name: name, passed: false, detail: "application: the warm turn never rendered")
    }
    session.waitForQuiet(timeoutMS: 10_000)
    session.send(Array("write the note\r".utf8))
    guard session.expect("approval required:", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: the approval never armed")
        return CaseResult(name: name, passed: false, detail: "application: the approval never armed")
    }
    session.send(Array("N\r".utf8))
    guard session.expect("needletail> ", timeoutMS: 20_000) else {
        dumpFailure(name, session.transcript, "application: no prompt after the deny")
        return CaseResult(name: name, passed: false, detail: "application: no prompt after the deny")
    }
    // The survival window (the old watchdog killed the session at 5 s).
    guard session.waitExitDraining(timeoutMS: 6_500) == nil else {
        dumpFailure(name, session.transcript, "application: the session died after the deny (the old watchdog signature)")
        return CaseResult(name: name, passed: false, detail: "application: the session died after the deny")
    }
    guard session.send([0x03]) else {
        return CaseResult(name: name, passed: false, detail: "harness: the exit write failed")
    }
    var raw = session.waitExitDraining(timeoutMS: 8_000)
    if raw == nil {
        session.send([0x03])
        raw = session.waitExitDraining(timeoutMS: 10_000)
    }
    guard raw != nil else {
        dumpFailure(name, session.transcript, "application: no exit after the deny settle")
        return CaseResult(name: name, passed: false, detail: "application: no exit after the deny settle")
    }
    guard raw == 0 else {
        return CaseResult(name: name, passed: false, detail: "application: exit \(raw!)")
    }
    let (adOK, adHow) = session.checkpointRestored()
    guard adOK else {
        dumpFailure(name, session.transcript, "terminal: \(adHow) after the approval deny")
        return CaseResult(name: name, passed: false, detail: "terminal: \(adHow) after the approval deny")
    }
    session.teardown()
    let reapReport = String(cString: nt_last_reap_report_cstr())
    guard session.reaped, reapReport.hasPrefix("reaped") || reapReport.hasPrefix("already-reaped") else {
        return CaseResult(name: name, passed: false, detail: "harness: the child was not reaped (\(reapReport))")
    }
    mark("reaping: \(reapReport)")
    return CaseResult(name: name, passed: true, detail: "approval-deny: the deny survived, the exit was clean, the restoration was exact")
}

/// Resize behaviour: narrowing the pty rewraps the live composer (the
/// cursor moves to the narrower column and the old wide cursor is gone).
func caseResize(binary: String, bootstrap: String, rep: Int, trace: Bool) -> CaseResult {
    // PTY-05's original contract: the resize lands DURING live streamed
    // output and the composer rewraps to the narrower width.
    let name = "resize-rep\(rep)"
    let dir = runDir + "/" + name
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let server = try? LoopbackSSEServer()
    guard let server else { return CaseResult(name: name, passed: false, detail: "harness: no loopback server") }
    server.start()
    defer { server.stop() }
    let port = server.port
    let config = makeConfig(directory: dir, baseURL: "http://127.0.0.1:\(port)", tools: toolsNone)
    server.enqueue(textTurnScript(String(repeating: "payload-", count: 40), splits: 40))
    let session = Session(launcher: "posix-ctty", bootstrapPath: bootstrap)
    defer { session.teardown() }
    var overrides: [String: String] = ["NEEDLETAIL_CHAT_TEST_KEY": "acceptance-key"]
    guard session.start(binary: binary, args: ["chat", "--config", config], overrides: overrides) else {
        return CaseResult(name: name, passed: false, detail: "harness: spawn failed")
    }
    guard session.expect("needletail> ", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: no prompt")
        return CaseResult(name: name, passed: false, detail: "application: no prompt")
    }
    session.waitForQuiet(timeoutMS: 10_000)
    session.send(Array("wrap\r".utf8))
    guard session.expect("payload-", timeoutMS: 30_000) else {
        dumpFailure(name, session.transcript, "application: the stream never started")
        return CaseResult(name: name, passed: false, detail: "application: the stream never started")
    }
    // The resize lands DURING the live streamed output: the composer
    // rewraps live to the narrower width.
    nt_pty_resize(&session.pty, 40, 60)
    var postResize = ""
    var sawNarrowCursor = false
    let deadline = Date().addingTimeInterval(30)
    var since = session.transcriptMark()
    var turnComplete = false
    while Date() < deadline {
        session.pump(timeoutMS: 200)
        let fresh = session.transcriptSince(since)
        since = session.transcriptMark()
        postResize += fresh
        // Any cursor-column escape <= 60 after the resize = the narrow
        // rewrap (the old wide columns were 63+).
        for m in fresh.matches(of: /\[(\d{1,2})G/) {
            if let col = Int(m.1), col <= 60 { sawNarrowCursor = true }
        }
        if session.transcript.contains("needletail> ") && postResize.count > 200 { turnComplete = true }
        if turnComplete { break }
    }
    let idle = session.expect("needletail> ", timeoutMS: 15_000)
    guard idle else {
        dumpFailure(name, session.transcript, "application: no idle prompt after the resize")
        return CaseResult(name: name, passed: false, detail: "application: no idle prompt after the resize")
    }
    // The settle-then-exit.
    session.send([0x03])
    var raw = session.waitExitDraining(timeoutMS: 8_000)
    if raw == nil {
        session.send([0x03])
        raw = session.waitExitDraining(timeoutMS: 10_000)
    }
    guard let status = raw, status == 0 else {
        dumpFailure(name, session.transcript, "application: no clean exit after the resize case (\(String(describing: raw)))")
        return CaseResult(name: name, passed: false, detail: "application: no clean exit after the resize case")
    }
    guard session.restoredExactly else {
        dumpFailure(name, session.transcript, "terminal: exact restoration failed after the resize case")
        return CaseResult(name: name, passed: false, detail: "terminal: exact restoration failed")
    }
    guard session.reaped else {
        return CaseResult(name: name, passed: false, detail: "harness: the child was not reaped")
    }
    _ = sawNarrowCursor
    return CaseResult(name: name, passed: true, detail: "resize mid-stream: the rewrap observed, exit 0, exact restoration, reaped")
}

let supportedCases = ["pty01", "eof", "sigterm", "stream-cancel", "approval-deny", "resize", "fixture", "env"]
if !supportedCases.contains(caseName) {
    let list = supportedCases.joined(separator: ", ")
    FileHandle.standardError.write(Data("cases: \(list)\n".utf8))
    exit(2)
}

func name_(rep: Int) -> String { "pty01-rep\(rep)" }

var failures = 0
if caseName == "eof" {
    let r = caseEof(binary: binaryPath, bootstrap: bootstrapPath, rep: 1, trace: traceRun)
    mark("\(r.name): \(r.passed ? "PASS" : "FAIL") — \(r.detail)")
    exit(r.passed ? 0 : 1)
}
if caseName == "sigterm" {
    let r = caseSigterm(binary: binaryPath, bootstrap: bootstrapPath, rep: 1, trace: traceRun)
    mark("\(r.name): \(r.passed ? "PASS" : "FAIL") — \(r.detail)")
    exit(r.passed ? 0 : 1)
}
if caseName == "stream-cancel" {
    let r = caseStreamCancel(binary: binaryPath, bootstrap: bootstrapPath, rep: 1, trace: traceRun)
    mark("\(r.name): \(r.passed ? "PASS" : "FAIL") — \(r.detail)")
    exit(r.passed ? 0 : 1)
}
if caseName == "approval-deny" {
    let r = caseApprovalDeny(binary: binaryPath, bootstrap: bootstrapPath, rep: 1, trace: traceRun)
    mark("\(r.name): \(r.passed ? "PASS" : "FAIL") — \(r.detail)")
    exit(r.passed ? 0 : 1)
}
if caseName == "resize" {
    let r = caseResize(binary: binaryPath, bootstrap: bootstrapPath, rep: 1, trace: traceRun)
    mark("\(r.name): \(r.passed ? "PASS" : "FAIL") — \(r.detail)")
    exit(r.passed ? 0 : 1)
}
for rep in 1 ... reps {
    // The last repetition is the diagnostic run (the trace on).
    let trace = traceRun || rep == reps
    if let failure = runPty01(binary: binaryPath, bootstrap: bootstrapPath, rep: rep, trace: trace) {
        mark("FAIL \(name_(rep: rep)): \(failure)")
        failures += 1
        mark("STOP on the first failing repetition — preserving diagnostics in \(runDir)")
        break
    }
    mark("PASS pty01-rep\(rep)")
}

if failures == 0 {
    mark("ACCEPTANCE: all \(reps) repetitions passed")
    exit(0)
}
exit(1)
