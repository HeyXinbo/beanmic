// SPDX-License-Identifier: Apache-2.0
import Foundation

/// All times are local uptime. Keep a usable control stream through brief
/// stalls, but avoid starting another audio stream until traffic settles.
struct FollowHealth {
    static let stall: TimeInterval = 1.5
    static let timeout: TimeInterval = 6
    private var last: TimeInterval?
    private var recoverUntil = -TimeInterval.infinity

    mutating func received(at now: TimeInterval) {
        if let last, now - last >= Self.stall { recoverUntil = now + 4 }
        last = now
    }

    func delayed(at now: TimeInterval) -> Bool {
        guard let last else { return false }
        return now - last >= Self.stall || now < recoverUntil
    }

    func expired(at now: TimeInterval) -> Bool {
        guard let last else { return false }
        return now - last >= Self.timeout
    }

    // Control (including stop) can use the reserved tail. Never queue a
    // backlog of old audio or periodic activity behind a blocked socket.
    enum Action { case send, skip, close }
    static func action(for packet: FollowPacket, queued: Int) -> Action {
        switch packet {
        case .heartbeat, .turn(.presence): if queued >= 4 { return .skip }
        case .activity(let age): if age != .max && queued >= 4 { return .skip }
        case .opus: if queued >= 12 { return .skip }
        default: break
        }
        return queued < 25 ? .send : .close
    }
}

/// Receiving a continuous stream of old packets can hide a multi-second RTT.
/// One in-flight probe per direction bounds the queue; peer clocks are never used.
struct FollowLatency {
    static let limit: TimeInterval = 0.8
    static let recovery: TimeInterval = 5
    private var nextID: UInt64 = 0
    private var pending: (id: UInt64, sent: TimeInterval)?
    private var nextProbe = -TimeInterval.infinity
    private var barrier: UInt64 = 0
    private(set) var hasFreshReply = false
    // A response to a probe sent after the ownership notice is also a
    // fence for all earlier grants on this ordered connection.
    mutating func requireFreshReply() {
        barrier = nextID
        nextProbe = -TimeInterval.infinity
        hasFreshReply = false
    }
    private var healthySince: TimeInterval?
    private var lastHealthy: TimeInterval?
    private var impaired = false
    private(set) var enabled = false

    mutating func enable() { enabled = true }

    mutating func probe(at now: TimeInterval) -> UInt64? {
        guard enabled, pending == nil, now >= nextProbe else { return nil }
        nextID &+= 1
        pending = (nextID, now)
        nextProbe = now + 0.4
        return nextID
    }

    func delayed(at now: TimeInterval) -> Bool {
        impaired || pending.map { now - $0.sent >= Self.limit } == true
    }

    mutating func echoed(_ id: UInt64, at now: TimeInterval) {
        guard let pending, pending.id == id, now >= pending.sent else { return }
        self.pending = nil
        if id > barrier { hasFreshReply = true }
        if now - pending.sent >= Self.limit {
            impaired = true
            healthySince = nil
        } else if impaired {
            // A paused run loop or a gap in sampling is not evidence of recovery.
            if healthySince == nil || now - (lastHealthy ?? now) > 1.5 { healthySince = now }
            lastHealthy = now
            if let healthySince, now - healthySince >= Self.recovery { impaired = false }
        }
    }
}
