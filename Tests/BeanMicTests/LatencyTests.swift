// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import BeanMic

@Test func continuousLatePacketsCannotMaskLongRTT() throws {
    var stream = FollowHealth()
    var latency = FollowLatency()
    #expect(latency.probe(at: 0) == nil)
    latency.enable()
    let firstProbe = latency.probe(at: 0)
    let first = try #require(firstProbe)
    for i in 0...35 { stream.received(at: Double(i) * 0.1) }
    #expect(!stream.delayed(at: 3.5))
    #expect(latency.delayed(at: 3.5))
    #expect(latency.probe(at: 3.5) == nil)
    latency.echoed(first + 1, at: 3.5)
    #expect(!latency.hasFreshReply)
    latency.echoed(first, at: 3.6)
    #expect(latency.hasFreshReply)
    for i in 0...10 {
        let t = 4 + Double(i) * 0.5
        let idProbe = latency.probe(at: t)
        let id = try #require(idProbe)
        latency.echoed(id, at: t + 0.125)
        #expect(latency.delayed(at: t + 0.125) == (i < 10))
    }
}

@Test func onlyNewRoundTripCanReleaseLocalControl() throws {
    var latency = FollowLatency()
    latency.enable()
    let oldProbe = latency.probe(at: 10)
    let old = try #require(oldProbe)
    latency.requireFreshReply()
    latency.echoed(old, at: 10.2)
    #expect(!latency.hasFreshReply)
    let freshProbe = latency.probe(at: 10.5)
    let fresh = try #require(freshProbe)
    latency.echoed(fresh, at: 10.7)
    #expect(latency.hasFreshReply)
}

@Test func latencyPacketsAreFixedSizeAndValidated() {
    for role in [FollowRole.host, .receiver] {
        for packet in [TurnPacket.probe(UInt64.max), .echo(17)] {
            #expect(TurnPacket(packet.body, role: role) == packet)
            #expect(TurnPacket(packet.body.dropLast(), role: role) == nil)
            #expect(TurnPacket(packet.body + Data([1]), role: role) == nil)
            #expect(TurnPacket(packet.body, role: .standalone) == nil)
        }
        #expect(TurnPacket(Data([23, 2]) + Data(repeating: 0, count: 8), role: role) == nil)
    }
}

@Test func longPauseDoesNotCountAsHealthyRTT() throws {
    var link = FollowLatency()
    link.enable()
    for t in [0.0, 2, 12] {
        let probe = link.probe(at: t)
        let id = try #require(probe)
        link.echoed(id, at: t + (t == 0 ? 1 : 0.1))
    }
    #expect(link.delayed(at: 12.1))
}
