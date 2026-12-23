// SPDX-License-Identifier: MIT
// Adapted from OpenUsage (https://github.com/robinebers/openusage) at 4ce7887.
// Copyright (c) Robin Ebers and contributors. MIT License; see THIRD_PARTY_NOTICES.md.
// swift-format-ignore-file

import XCTest
@testable import TopdeckUsage

final class ProcessRunnerTests: XCTestCase {
    /// Regression: a child whose output exceeds the ~64KB OS pipe buffer must not deadlock. Before the
    /// pipes were drained concurrently, this blocked the child on write, so it never exited and tripped
    /// the timeout. (`ps -ax -o command=` — used by language-server discovery — is ~240KB.)
    func testLargeStdoutDoesNotDeadlock() throws {
        let runner = SystemProcessRunner()
        let result = try runner.run(
            executable: "/bin/sh",
            arguments: ["-c", "yes 0123456789 | head -c 200000"],
            environment: [:],
            timeout: 10
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.stdout.count, 200_000)
    }

    func testCapturesStdoutAndExitCode() throws {
        let runner = SystemProcessRunner()
        let result = try runner.run(executable: "/bin/echo", arguments: ["hello"], environment: [:], timeout: 5)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
    }

    /// Regression: a long scan starts thousands of processes in a row. The pipe descriptors must be
    /// closed before `run()` returns, not left to a later autorelease drain, or the process runs out
    /// of descriptors and the reads come back empty.
    func testManyRunsInARowKeepTheOpenDescriptorCountFlat() throws {
        let runner = SystemProcessRunner()
        for _ in 0..<5 {
            _ = try runner.run(executable: "/bin/echo", arguments: ["warm"], environment: [:], timeout: 5)
        }
        let before = try openDescriptorCount()
        for _ in 0..<300 {
            let result = try runner.run(executable: "/bin/echo", arguments: ["hello"], environment: [:], timeout: 5)
            XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
        }
        let after = try openDescriptorCount()
        XCTAssertLessThanOrEqual(after - before, 4, "300 runs left \(after - before) extra open descriptors")
    }

    /// The timeout path kills the child and throws, and must still close every pipe it opened.
    func testTimeoutsCloseTheirPipesToo() throws {
        let runner = SystemProcessRunner()
        let before = try openDescriptorCount()
        for _ in 0..<20 {
            XCTAssertThrowsError(
                try runner.run(executable: "/bin/sleep", arguments: ["5"], environment: [:], timeout: 0.05)
            ) { error in
                guard case ProcessRunnerError.timedOut = error else { return XCTFail("unexpected error \(error)") }
            }
        }
        let after = try openDescriptorCount()
        XCTAssertLessThanOrEqual(after - before, 4, "timeouts left \(after - before) extra open descriptors")
    }

    /// A pipe that cannot be created is an error, never a run with empty output.
    func testAPipeThatCannotBeCreatedIsAnError() {
        let runner = SystemProcessRunner(makePipe: { throw ProcessRunnerError.pipeFailed("too many open files") })
        XCTAssertThrowsError(try runner.run(executable: "/bin/echo", arguments: ["hi"], environment: [:], timeout: 5)) {
            error in
            guard case ProcessRunnerError.pipeFailed = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    /// When the second pipe cannot be created, the first one is closed rather than leaked.
    func testASecondPipeThatCannotBeCreatedClosesTheFirst() throws {
        final class FirstPipeOnly: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0

            func next() throws -> PipeEnds {
                lock.lock()
                defer { lock.unlock() }
                calls += 1
                guard calls == 1 else { throw ProcessRunnerError.pipeFailed("test") }
                return try PipeEnds.make()
            }
        }
        let factory = FirstPipeOnly()
        let runner = SystemProcessRunner(makePipe: { try factory.next() })
        let before = try openDescriptorCount()
        for _ in 0..<20 {
            XCTAssertThrowsError(try runner.run(executable: "/bin/echo", arguments: ["hi"], environment: [:], timeout: 5))
        }
        let after = try openDescriptorCount()
        XCTAssertLessThanOrEqual(after - before, 2, "failed pipe creation left \(after - before) extra descriptors")
    }

    /// A pipe that cannot be read is an error, never empty output that a caller takes for "no rows".
    func testAPipeThatCannotBeReadIsAnErrorNotEmptyOutput() {
        let runner = SystemProcessRunner(makePipe: {
            var ends = try PipeEnds.make()
            ends.closeRead()
            return ends
        })
        XCTAssertThrowsError(try runner.run(executable: "/usr/bin/true", arguments: [], environment: [:], timeout: 5)) {
            error in
            guard case ProcessRunnerError.readFailed = error else { return XCTFail("unexpected error \(error)") }
        }
    }
}

private func openDescriptorCount() throws -> Int {
    try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
}
