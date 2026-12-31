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
