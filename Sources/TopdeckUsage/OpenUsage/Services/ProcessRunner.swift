// SPDX-License-Identifier: MIT
// Adapted from OpenUsage (https://github.com/robinebers/openusage) at 4ce7887.
// Copyright (c) Robin Ebers and contributors. MIT License; see THIRD_PARTY_NOTICES.md.
// swift-format-ignore-file

import Foundation
import Darwin

struct ProcessResult: Sendable, Equatable {
    var exitCode: Int32
    var stdout: String
    var stderr: String

    var succeeded: Bool { exitCode == 0 }
}

protocol ProcessRunning: Sendable {
    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult
}

struct SystemProcessRunner: ProcessRunning {
    /// Creates the read/write descriptor pair for one captured stream. Injected so tests can make a
    /// pipe that cannot be created or read.
    private let makePipe: @Sendable () throws -> PipeEnds

    init(makePipe: @escaping @Sendable () throws -> PipeEnds = { try PipeEnds.make() }) {
        self.makePipe = makePipe
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult {
        var stdoutPipe = try makePipe()
        var stderrPipe: PipeEnds
        do {
            stderrPipe = try makePipe()
        } catch {
            stdoutPipe.close()
            throw error
        }
        // Every path out of this function — a failed launch, a timeout, or a normal exit — closes
        // both pipes here. Leaving the descriptors to a later autorelease drain leaked them on long
        // scans that start a sqlite3 process per query, until the process ran out of descriptors and
        // reads came back empty.
        defer {
            stdoutPipe.close()
            stderrPipe.close()
        }

        let process = Process()
        if executable.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executable] + arguments
        }
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }

        // Debug-only, basename + arg count only: arg *values* can carry paths/identifiers, so they
        // are never logged here.
        AppLog.debug(.subprocess, "launch \((executable as NSString).lastPathComponent) (\(arguments.count) args)")

        process.standardOutput = FileHandle(fileDescriptor: stdoutPipe.writeFD, closeOnDealloc: false)
        process.standardError = FileHandle(fileDescriptor: stderrPipe.writeFD, closeOnDealloc: false)

        // Drain both pipes on background queues, started BEFORE the child runs. A child that writes
        // more than the OS pipe buffer (~64KB) would otherwise block on write, never exit, and trip the
        // timeout below — reading only after exit deadlocks. (`ps -ax -o command=` alone is ~240KB.)
        let output = SubprocessOutput()
        let drained = DispatchGroup()
        drain(fd: stdoutPipe.readFD, into: output, isStdout: true, group: drained)
        drain(fd: stderrPipe.readFD, into: output, isStdout: false, group: drained)

        // One kernel-level wait instead of a 50ms poll loop: the termination handler trips the
        // group (registered before `run()` so an instantly-exiting child can't race it), and
        // `wait` blocks this thread exactly once until exit or the deadline.
        let exited = DispatchGroup()
        exited.enter()
        process.terminationHandler = { _ in exited.leave() }

        do {
            try process.run()
        } catch {
            // Nothing was launched, so the drains only reach EOF once our write ends are closed.
            stdoutPipe.closeWrite()
            stderrPipe.closeWrite()
            drained.wait()
            throw error
        }
        // The child has its own copies of the write ends. Closing ours now lets the drains hit EOF
        // when it exits instead of holding the pipe open.
        stdoutPipe.closeWrite()
        stderrPipe.closeWrite()

        if exited.wait(timeout: .now() + timeout) == .timedOut {
            terminateProcessTree(rootPID: process.processIdentifier)
            process.terminate()
            _ = exited.wait(timeout: .now() + 0.1)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            drained.wait() // the killed child closed its pipes, so the drains hit EOF and finish
            throw ProcessRunnerError.timedOut(executable: executable, timeout: timeout)
        }

        process.waitUntilExit()
        drained.wait()
        // A pipe that could not be read is an error, never empty output.
        if let failure = output.readFailure { throw failure }
        AppLog.debug(.subprocess, "exit \(process.terminationStatus)")
        return ProcessResult(exitCode: process.terminationStatus, stdout: output.stdoutString, stderr: output.stderrString)
    }

    /// Read a pipe to EOF on a background queue, accumulating into `output`. Started before the child
    /// runs so the pipe is continuously drained and can never fill (EOF arrives when the child exits and
    /// closes its write end).
    private func drain(fd: Int32, into output: SubprocessOutput, isStdout: Bool, group: DispatchGroup) {
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            switch Self.readAll(from: fd) {
            case .success(let data):
                if isStdout { output.setStdout(data) } else { output.setStderr(data) }
            case .failure(let error):
                output.setReadFailure(error)
            }
            group.leave()
        }
    }

    /// Reads up to EOF. A read that fails is reported as an error, not as a short or empty string.
    private static func readAll(from descriptor: Int32) -> Result<Data, ProcessRunnerError> {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
            } else if count == 0 {
                return .success(data)
            } else if errno == EINTR {
                continue
            } else {
                return .failure(.readFailed(String(cString: strerror(errno))))
            }
        }
    }

    private func terminateProcessTree(rootPID: Int32) {
        let children = childPIDs(of: rootPID)
        for child in children {
            terminateProcessTree(rootPID: child)
        }
        kill(rootPID, SIGTERM)
        for child in children {
            kill(child, SIGKILL)
        }
    }

    private func childPIDs(of pid: Int32) -> [Int32] {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-P", String(pid)]
        pgrep.standardError = FileHandle.nullDevice
        var pipe: PipeEnds
        do {
            pipe = try makePipe()
        } catch {
            return []
        }
        defer { pipe.close() }
        pgrep.standardOutput = FileHandle(fileDescriptor: pipe.writeFD, closeOnDealloc: false)
        do {
            try pgrep.run()
        } catch {
            return []
        }
        // pgrep writes a few short lines, so the pipe cannot fill; closing our write end first lets
        // the read below end at EOF.
        pipe.closeWrite()
        pgrep.waitUntilExit()
        guard case .success(let data) = Self.readAll(from: pipe.readFD) else { return [] }
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

/// The two ends of one pipe. Each end is closed explicitly and once, so no descriptor waits for an
/// autorelease drain after a run returns or throws.
struct PipeEnds: Sendable {
    private(set) var readFD: Int32
    private(set) var writeFD: Int32

    init(readFD: Int32, writeFD: Int32) {
        self.readFD = readFD
        self.writeFD = writeFD
    }

    /// A new pipe with close-on-exec on both ends, so a child launched at the same time does not
    /// inherit them. A pipe that cannot be created throws instead of yielding an unusable stream.
    static func make() throws -> PipeEnds {
        var descriptors: [Int32] = [-1, -1]
        guard pipe(&descriptors) == 0 else {
            throw ProcessRunnerError.pipeFailed(String(cString: strerror(errno)))
        }
        for descriptor in descriptors {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        return PipeEnds(readFD: descriptors[0], writeFD: descriptors[1])
    }

    mutating func closeRead() {
        guard readFD >= 0 else { return }
        _ = Darwin.close(readFD)
        readFD = -1
    }

    mutating func closeWrite() {
        guard writeFD >= 0 else { return }
        _ = Darwin.close(writeFD)
        writeFD = -1
    }

    mutating func close() {
        closeWrite()
        closeRead()
    }
}

enum ProcessRunnerError: Error, LocalizedError, Equatable {
    case timedOut(executable: String, timeout: TimeInterval)
    case pipeFailed(String)
    case readFailed(String)

    var errorDescription: String? {
        switch self {
        case .timedOut(let executable, let timeout):
            return "\(executable) timed out after \(Int(timeout))s."
        case .pipeFailed(let reason):
            return "Could not create a pipe: \(reason)"
        case .readFailed(let reason):
            return "Could not read the process output: \(reason)"
        }
    }
}

/// Lock-guarded accumulator for the two concurrently-drained pipes, and the first read failure
/// either drain reports.
private final class SubprocessOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()
    private var failure: ProcessRunnerError?

    func setStdout(_ data: Data) { lock.lock(); stdout = data; lock.unlock() }
    func setStderr(_ data: Data) { lock.lock(); stderr = data; lock.unlock() }
    func setReadFailure(_ error: ProcessRunnerError) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
    }

    var readFailure: ProcessRunnerError? { lock.lock(); defer { lock.unlock() }; return failure }
    var stdoutString: String { lock.lock(); defer { lock.unlock() }; return String(data: stdout, encoding: .utf8) ?? "" }
    var stderrString: String { lock.lock(); defer { lock.unlock() }; return String(data: stderr, encoding: .utf8) ?? "" }
}

