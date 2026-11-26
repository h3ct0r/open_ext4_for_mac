//
//  Ext4Executor.swift
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import Foundation

/// Serialises every call into the ext4 core.
///
/// lwext4 keeps global mount-point state and its block cache has no internal
/// locking, so concurrent entry is undefined behaviour. FSKit, by contrast,
/// issues volume operations concurrently. This type is the boundary between
/// the two: one serial queue that all core access funnels through. That is a
/// correctness requirement, and nothing here relaxes it -- exactly one core
/// call runs at a time.
///
/// File data comes through here too. Kernel-offloaded I/O is out of the build
/// (see `Ext4Volume.vendsKernelOffloadedIO`), so every read and write of a
/// file's bytes is a core call like any other -- and a copy keeps a queue of
/// them waiting. A lookup that joined the back of that queue waited for all of
/// it: Finder's listing of another folder, a `stat`, an open, each sat behind
/// megabytes of somebody else's copy.
///
/// So there are two lanes, and what decides the order is the moment a call is
/// picked, not the moment it arrived. `bulk` is file data (and what must stay
/// ordered after it); everything else is `interactive` and goes first. Only
/// calls that are waiting at the same time are reordered -- calls FSKit had in
/// flight together, with no order between them to keep. A bulk call is never
/// passed over more than `maxPassedOver` times in a row, so a stream of small
/// requests cannot stall a copy outright.
final class Ext4Executor: @unchecked Sendable {

    enum Lane {
        /// Lookups, attributes, listings, namespace changes: short, and what
        /// a person is waiting on.
        case interactive
        /// File data and the calls that must not overtake it.
        case bulk
    }

    private let queue = DispatchQueue(label: "dev.h3ct0r.ext4.core",
                                      qos: .userInitiated)

    private let lock = NSLock()
    private var interactive: [() -> Void] = []
    private var bulk: [() -> Void] = []
    private var passedOver = 0
    private let maxPassedOver = 8

    /// Run a core operation, suspending the calling task rather than blocking it.
    func run<T>(_ lane: Lane = .interactive,
                _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            enqueue(lane) { continuation.resume(with: Result { try body() }) }
        }
    }

    /// Run a core operation synchronously. Used on paths that are already
    /// serialised, such as mount and unmount.
    func runSync<T>(_ body: () throws -> T) rethrows -> T {
        try queue.sync(execute: body)
    }

    /// One job in, one block on the serial queue. Each block runs exactly one
    /// job -- whichever `next()` picks when the block's turn comes -- so the
    /// queue still runs one at a time and every job runs once.
    private func enqueue(_ lane: Lane, _ job: @escaping () -> Void) {
        lock.lock()
        switch lane {
        case .interactive: interactive.append(job)
        case .bulk:        bulk.append(job)
        }
        lock.unlock()
        queue.async { [self] in next()() }
    }

    private func next() -> () -> Void {
        lock.lock()
        defer { lock.unlock() }
        if !interactive.isEmpty && (bulk.isEmpty || passedOver < maxPassedOver) {
            if !bulk.isEmpty { passedOver += 1 }
            return interactive.removeFirst()
        }
        passedOver = 0
        return bulk.removeFirst()
    }
}
