// SPDX-License-Identifier: Apache-2.0
import AppKit
import AVFoundation
import Testing
import Carbon
@testable import BeanMic

private func ready(_ click: UInt32, _ focused: Bool = true, mic: Bool = false) -> Presence {
    Presence(idle: 0, click: click, focus: focused, ready: true, listening: mic)
}

@Test func turnWireRolesAndValidation() {
    let requests: [TurnPacket] = [.localControl, .presence(ready(123)), .request(42,91), .space(75), .result(21,.failed),
                                  .builtInAvailable(true), .builtInAvailable(false), .bluetooth(.networkOnly), .bluetooth(.smart), .bluetooth(.direct)]
    let replies: [TurnPacket] = [.state(5,.host),.state(4,nil),.finish(88),.grant(UInt64.max),.grantBuiltIn(11),.switchToRecorder(11)]
    for packet in requests + replies {
        let role: FollowRole = requests.contains(packet) ? .host : .receiver
        let payload = FollowPacket.turn(packet).wire.dropFirst(2)
        #expect(FollowPacket(payload:payload,for:role) == .turn(packet))
        #expect(FollowPacket(payload:payload,for:role == .host ? .receiver : .host) == nil)
        #expect(FollowPacket(payload:payload.dropLast(),for:role) == nil)
        #expect(FollowPacket(payload:payload + Data([0]),for:role) == nil)
    }
    #expect(TurnPacket(Data([10,2,1,3,0,99]),role:.host) == nil)
    #expect(TurnPacket(Data([19,2]),role:.host) == nil)
    #expect(TurnPacket(Data([18,3]),role:.host) == nil)
    #expect(TurnPacket(Data([17,0])+Data(repeating:0,count:8),role:.host) == nil)
}

@Test func presetIsLocalTaggedAndBalanced() throws {
    let source = try #require(CGEventSource(stateID:.privateState))
    for t in [InternalTrigger.nine,.eight] {
        let events = t.events(source:source,base:.maskAlphaShift,provider:.weType)
        #expect(events.map(\.type) == [.flagsChanged,.flagsChanged,.keyDown,.keyUp,.flagsChanged,.flagsChanged])
        #expect(events.last?.flags == .maskAlphaShift)
        #expect(events.allSatisfy { !$0.flags.contains(.maskAlternate) && !$0.flags.contains(.maskCommand) &&
            $0.getIntegerValueField(.eventSourceUserData) == HotkeyManager.syntheticTag })
        #expect(events[2].getIntegerValueField(.keyboardEventKeycode) == Int64(t.key(for: .weType)))
    }
}

@Test func recentClickBeatsDuplicatedKeyboardActivity() {
    for ms: UInt32 in [0,100,300,500] {
        #expect(Presence.choose(ready(3000),ready(ms),last:.host).0 == .receiver)
        #expect(Presence.choose(ready(ms),ready(3000),last:.receiver).0 == .host)
    }
    #expect(Presence.choose(ready(12,false),ready(12),last:.host).0 == .receiver)
    #expect(Presence.choose(ready(12),ready(12),last:.receiver).0 == .receiver)
    #expect(Presence.choose(ready(12),ready(12,mic:true),last:.host).0 == nil)
}

@MainActor private final class Pair {
    var time: Double = 10
    var select: Owner = .receiver
    var hostMic = false, guestMic = false
    var hostEvents = 0, guestEvents = 0
    var downstream = [TurnPacket](), upstream = [TurnPacket]()
    lazy var host = DictationCoordinator(role:.host,preset:.nine,
        local: { [unowned self] in ready(self.select == .host ? 2 : 4000, mic:self.hostMic) },
        mic: { [unowned self] in self.hostMic }, toggle: { [unowned self] _ in self.hostEvents += 1; self.hostMic.toggle(); return true })
    lazy var guest = DictationCoordinator(role:.receiver,preset:.eight,
        local: { [unowned self] in ready(self.select == .receiver ? 2 : 4000, mic:self.guestMic) },
        mic: { [unowned self] in self.guestMic }, toggle: { [unowned self] _ in self.guestEvents += 1; self.guestMic.toggle(); return true })
    func start() {
        host.clock = { [unowned self] in self.time }
        guest.clock = host.clock
        host.send = { [unowned self] in self.downstream.append($0) }
        guest.send = { [unowned self] in self.upstream.append($0) }
        host.sourceOpen = true
        host.connect(supported:true)
        guest.connect(supported:true)
        pump()
    }
    var forwardAudio = true
    func pump() {
        while !upstream.isEmpty || !downstream.isEmpty {
            while !upstream.isEmpty { host.packet(upstream.removeFirst()) }
            while !downstream.isEmpty {
                guest.packet(downstream.removeFirst())
                if forwardAudio { guest.receivedRecorderFrame() }
            }
        }
    }
    func advance(_ seconds: Double = 0.2) {
        time += seconds
        guest.tick()
        pump()
        host.tick()
        pump()
        guest.tick()
        pump()
    }
}

@Test @MainActor func alternatingSharedGesturesLockOneOwner() {
    let p = Pair()
    p.start()
    for i in 0..<10 {
        let destination: Owner = i.isMultiple(of:2) ? .receiver : .host
        p.select = destination
        p.host.request()
        p.guest.request()
        let old = p.upstream
        p.pump()
        p.advance()
        #expect(p.host.owner == destination)
        #expect(p.host.phase == .active)
        #expect(p.hostMic != p.guestMic)
        #expect(p.hostEvents+p.guestEvents == 2*i+1)
        p.select = destination == .host ? .receiver : .host
        p.advance(1)
        old.forEach { p.host.packet($0) }
        #expect(p.host.owner == destination)
        p.host.space()
        p.guest.space()
        p.pump()
        p.advance()
        #expect(!p.hostMic && !p.guestMic)
        #expect(p.host.owner == nil)
        #expect(p.hostEvents+p.guestEvents == 2*i+2)
        p.advance(1)
    }
}

@Test @MainActor func receiverOnlyShortcutAndToggleFromOtherScreen() {
    let p = Pair()
    p.start()
    p.guest.request()
    p.pump()
    p.advance()
    p.advance(1)
    #expect(p.guestMic)
    p.select = .host
    p.host.request()
    p.guest.request()
    p.pump()
    p.advance()
    #expect(!p.guestMic && !p.hostMic)
    #expect(p.hostEvents == 0 && p.guestEvents == 2)
}

@Test @MainActor func lostAckDoesNotStartSecondTarget() {
    let p = Pair()
    p.start()
    p.host.request()
    p.time += 0.2
    p.guest.tick()
    p.pump()
    p.host.tick()
    let replay = p.downstream
    p.pump()
    p.guest.tick()
    p.upstream.removeAll()
    replay.forEach { p.guest.packet($0) }
    p.time += 3
    p.host.tick()
    #expect(p.host.phase == .starting)
    p.time += 1.1
    p.host.tick()
    #expect(p.host.phase == .blocked)
    p.host.request()
    p.pump()
    p.advance()
    replay.forEach { p.guest.packet($0) }
    #expect(p.hostEvents == 0)
    #expect(p.guestEvents == 2)
    #expect(!p.guestMic)
}

@Test @MainActor func partitionAndStandaloneRequireRecorderOwnership() {
    let p = Pair()
    p.start()
    p.guest.request()
    p.pump()
    p.advance()
    p.guest.disconnect()
    p.host.disconnect()
    #expect(!p.guestMic)
    p.guest.request()
    p.advance(10)
    #expect(!p.guestMic)
    p.guest.setDirect(true)
    p.guest.sourceOpen = true
    p.advance(1)
    p.guest.request()
    p.advance()
    #expect(p.guestMic)
    p.guest.space()
    p.advance()
    #expect(!p.guestMic)
}

@Test @MainActor func incompatiblePeersAndTimeoutFailClosed() {
    let p = Pair()
    p.host.clock = { [unowned p] in p.time }
    p.host.sourceOpen = true
    p.host.connect(supported:false)
    p.host.request()
    p.advance()
    p.host.packet(.hello(InternalTrigger.nine.rawValue))
    p.host.request()
    p.advance()
    #expect(p.hostEvents == 0)
    p.host.disconnect()
    p.host.connect(supported:true)
    p.host.packet(.hello(InternalTrigger.eight.rawValue))
    p.host.request()
    p.time += 2
    p.host.tick()
    #expect(!p.host.busy && p.hostEvents == 0)
}

@Test @MainActor func delayedActivationAfterTransportLossIsClosedOnce() {
    let p = Pair()
    p.start()
    p.guest.toggle = { [unowned p] _ in
        p.guestEvents += 1
        if p.guestEvents > 1 { p.guestMic = false }
        return true
    }
    p.host.request()
    p.advance()
    #expect(p.guestEvents == 1)
    p.guest.disconnect()
    p.host.disconnect()
    p.guestMic = true
    p.advance()
    p.advance()
    #expect(p.guestEvents == 2 && !p.guestMic && !p.hostMic)
}

@Test func sharedModifierCombinationsRemainUntouched() {
    for key in [kVK_Escape, kVK_ANSI_C, kVK_ANSI_V, kVK_Tab, kVK_Space, kVK_ANSI_9] {
        var g = DictationGesture()
        func step(_ type: CGEventType, _ k: Int, _ flags: CGEventFlags) -> DictationGesture.Action {
            g.handle(type,key:CGKeyCode(k),flags:flags,repeatKey:false,listening:true,preferRemote:{ false })
        }
        #expect(step(.flagsChanged,kVK_Option,.maskAlternate) == .pass)
        #expect(step(.flagsChanged,kVK_Command,[.maskAlternate,.maskCommand]) == .pass)
        #expect(step(.keyDown,key,[.maskAlternate,.maskCommand]) == .pass)
        #expect(step(.keyUp,key,[.maskAlternate,.maskCommand]) == .pass)
        #expect(step(.flagsChanged,kVK_Option,.maskCommand) == .pass)
        #expect(step(.flagsChanged,kVK_Command,[]) == .pass)
    }
}

@Test @MainActor func pendingBluetoothReleaseAllowsOnlyFinishingTheCurrentTurn() {
    var mic = false, time = 0.0, posts = 0
    let host = DictationCoordinator(role: .host, preset: .nine, local: { ready(0) },
        mic: { mic }, toggle: { _ in posts += 1; mic.toggle(); return true })
    host.clock = { time }
    host.sourceOpen = true
    host.request()
    host.tick()
    #expect(mic && host.busy && posts == 1)
    host.deferStart = { true }
    time = 2
    host.request()
    host.tick()
    #expect(!mic && !host.busy && posts == 2)
    time = 3
    host.request()
    host.tick()
    #expect(!mic && !host.busy && posts == 2)
}

@Test func builtInExcludesVirtualAndExternalDevices() {
    for transport in [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeUSB,
                      kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeAggregate] {
        #expect(!BuiltInMicrophone.eligible(transport: Int32(transport), connected: true))
    }
    let physical = Int32(kAudioDeviceTransportTypeBuiltIn)
    #expect(BuiltInMicrophone.eligible(transport: physical, connected: true))
    #expect(!BuiltInMicrophone.eligible(transport: physical, connected: false))
}

@Test @MainActor func idleBuiltInOnlyForSelectedReceiver() throws {
    let p = Pair()
    p.start()
    p.host.sourceOpen = false
    var frame: (() -> Bool)?
    var stops = 0
    p.guest.builtInEnabled = true
    p.guest.startBuiltIn = { frame = $0; return true }
    p.guest.stopBuiltIn = { stops += 1 }
    p.host.request()
    p.advance()
    #expect(frame == nil && !p.host.busy)
    p.host.packet(.builtInAvailable(true))
    p.select = .host
    p.host.request()
    p.advance()
    #expect(frame == nil && !p.host.busy)
    p.select = .receiver
    p.guest.request()
    p.host.request()
    p.advance()
    let first = try #require(frame)
    #expect(!p.guestMic && p.guest.usingBuiltIn && !p.hostMic)
    #expect(first())
    p.advance()
    #expect(p.guestMic && p.host.remoteActive)
    p.host.space()
    p.guest.space()
    p.advance()
    #expect(!p.guestMic && !first() && stops == 1 && p.hostEvents == 0 && p.guestEvents == 2)
    p.advance(1)
    p.guest.request()
    p.pump()
    p.advance()
    #expect(!first() && !p.guestMic)
    p.advance(3)
    #expect(!p.guest.busy && !p.host.busy && stops == 2 && !p.guestMic)
}

@Test @MainActor func directBuiltInSwitchesWithoutRetoggling() throws {
    let p = Pair()
    let g = p.guest
    g.clock = { [unowned p] in p.time }
    g.setDirect(true)
    g.builtInEnabled = true
    var frame: (() -> Bool)?
    var stops = 0
    g.startBuiltIn = { frame = $0; return true }
    g.stopBuiltIn = { stops += 1 }
    p.advance(1)
    g.request()
    p.advance()
    try #require(frame?() == true)
    p.advance()
    #expect(p.guestMic && g.usingBuiltIn)
    g.sourceOpen = true
    #expect(g.recorderStarted())
    #expect(!g.usingBuiltIn && stops == 1 && frame?() == false)
    p.advance(2)
    #expect(p.guestMic && p.guestEvents == 1)
    g.space()
    p.advance()
    #expect(!p.guestMic && p.guestEvents == 2)
}

@Test @MainActor func captureUnavailableOrLostClosesOnlyOwnedTurn() {
    let p = Pair()
    let g = p.guest
    g.clock = { [unowned p] in p.time }
    g.setDirect(true)
    g.builtInEnabled = true
    p.advance(1)
    g.request()
    p.advance()
    #expect(!g.busy && p.guestEvents == 0)
    g.startBuiltIn = { $0() }
    p.advance(1)
    g.request()
    p.advance()
    #expect(p.guestMic)
    p.advance(2)
    #expect(!p.guestMic && !g.busy && p.guestEvents == 2)
}

@Test func unreadableSerialCannotBeSelected() {
    for invalid in ["", "abcdef", "invalid-serial01", "abcdefghijklmn!?", "0123456789abcdef00"] {
        #expect(RecorderIdentity(id: UUID(), serial: invalid) == nil)
    }
}

@Test func captureCopiesRealMonoSamplesAndRejectsWrongRate() throws {
    for rate: Double in [48000, 44100] {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
        audio.frameLength = 128
        audio.floatChannelData?[0][42] = 0.375
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(allocator: kCFAllocatorDefault,
            dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format.formatDescription, sampleCount: 128, presentationTimeStamp: .zero,
            packetDescriptions: nil, sampleBufferOut: &sample)
        try #require(status == noErr)
        let buffer = try #require(sample)
        let attached = CMSampleBufferSetDataBufferFromAudioBufferList(buffer, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: audio.audioBufferList)
        try #require(attached == noErr)
        try #require(CMSampleBufferSetDataReady(buffer) == noErr)
        let output = BuiltInMicrophone.convert(buffer)
        if rate == 48000 {
            #expect(output?.frameLength == 128)
            #expect(output?.floatChannelData?[0][42] == 0.375)
        } else { #expect(output == nil) }
    }
}

@Test @MainActor func latePresenceAndDelayedAckDoNotReplayShortcut() {
    let p = Pair()
    p.start()
    p.host.request()
    p.time += 1.3
    p.host.tick()
    #expect(p.host.busy && p.hostEvents == 0)
    p.guest.tick()
    p.pump()
    p.host.tick()
    p.pump()
    p.guest.tick()
    p.time += 2.8
    p.host.tick()
    p.pump()
    #expect(p.host.phase == .active && p.guestMic && p.hostEvents == 0)
    p.guest.space()
    p.advance()
    #expect(!p.guestMic && p.guestEvents == 2)
}

@Test @MainActor func delayedLinkUsesBuiltInOnlyForNewReceiverTurn() {
    let p = Pair()
    p.start()
    p.guest.builtInEnabled = true
    p.host.packet(.builtInAvailable(true))
    p.host.linkDelayed = { true }
    p.guest.startBuiltIn = { $0() }
    p.host.request()
    p.advance()
    #expect(p.guestMic && p.guest.usingBuiltIn && p.host.usingBuiltIn)
    p.host.linkDelayed = { false }
    p.advance()
    #expect(p.guest.usingBuiltIn && p.guestEvents == 1)
    p.guest.space()
    p.advance()
    p.advance(1)
    p.host.request()
    p.advance()
    #expect(p.guestMic && !p.guest.usingBuiltIn && p.hostEvents == 0)
    p.guest.space()
    p.advance()
    #expect(!p.guestMic && p.guestEvents == 4)
}

@Test @MainActor func splitSharedGestureNeedsFreshClickAndNeverReplays() {
    let p = Pair()
    p.start()
    p.host.packet(.bluetooth(.smart))
    p.host.disconnect()
    p.guest.disconnect()
    p.guest.setDirect(true)
    p.guest.builtInEnabled = true
    p.guest.startBuiltIn = { $0() }
    p.advance(3.5)
    p.host.request()
    p.guest.request()
    p.advance()
    #expect(p.guestMic && p.hostEvents == 0)
    p.guest.space()
    p.advance()
    #expect(!p.guest.busy && p.guestEvents == 2)
}

@Test @MainActor func lateCapabilityNegotiatesOnlyOncePerConnection() {
    let p = Pair()
    p.guest.send = { [unowned p] in p.upstream.append($0) }
    p.guest.connect(supported: false)
    #expect(p.upstream.isEmpty)
    p.guest.connect(supported: true)
    p.guest.connect(supported: true)
    #expect(p.upstream.count == 1)
    p.guest.disconnect()
    p.guest.connect(supported: true)
    #expect(p.upstream.count == 2)
}

@Test @MainActor func highLatencyStartsReceiverWithoutWaitingOrRetoggling() throws {
    let p = Pair()
    p.start()
    p.host.packet(.bluetooth(.smart))
    p.host.hasLatencyPeer = { true }
    p.host.packet(.builtInAvailable(true))
    p.host.linkDelayed = { true }
    p.guest.builtInEnabled = true
    p.guest.linkDelayed = { true }
    p.guest.localFallback = { true }
    p.guest.hasLatencyPeer = { true }
    p.guest.startBuiltIn = { $0() }
    p.host.request()
    p.guest.request()
    p.guest.tick()
    #expect(p.guest.direct && p.guest.usingBuiltIn && p.guestMic)
    #expect(p.upstream.first == .localControl && !p.upstream.contains(.bluetooth(.direct)))
    #expect(p.hostEvents == 0 && p.guestEvents == 1)
    p.guest.packet(.state(55, .receiver))
    p.guest.packet(.grant(55))
    p.guest.packet(.grantBuiltIn(55))
    p.guest.packet(.finish(55))
    p.guest.packet(.switchToRecorder(55))
    p.guest.disconnect()
    p.guest.tick()
    #expect(p.guestMic && p.guestEvents == 1)
    p.guest.space()
    p.guest.tick()
    #expect(!p.guestMic && !p.guest.busy && p.guestEvents == 2)
}

@Test @MainActor func congestedLocalTurnNeedsNoNetworkGrant() {
    let p = Pair()
    p.start()
    p.host.sourceOpen = false
    p.guest.builtInEnabled = true
    p.guest.localFallback = { true }
    p.guest.startBuiltIn = { $0() }
    p.guest.request()
    p.guest.tick()
    #expect(p.guestMic && p.guest.usingBuiltIn && p.upstream.first == .localControl)
    p.guest.space()
    p.guest.tick()
    #expect(!p.guestMic && p.guestEvents == 2)
}

@Test @MainActor func receiverIgnoresKeyboardEchoWithoutLocalClickDuringCongestion() {
    let p = Pair()
    p.start()
    p.select = .host
    p.guest.builtInEnabled = true
    p.guest.linkDelayed = { true }
    p.guest.localFallback = { true }
    p.guest.startBuiltIn = { $0() }
    p.guest.request()
    p.guest.tick()
    #expect(!p.guest.busy && !p.guest.direct && p.guestEvents == 0)
    #expect(p.upstream == [.presence(ready(4000))])
}

@Test @MainActor func crossedGrantIsRetiredAndNextHealthyTurnWorks() throws {
    let p = Pair()
    p.start()
    p.host.request()
    p.time += 0.2
    p.guest.tick()
    p.pump()
    p.host.tick()
    let crossed = p.downstream
    p.downstream = []
    try #require(p.host.owner == .receiver && p.host.phase == .starting)
    p.guest.builtInEnabled = true
    p.guest.localFallback = { true }
    p.guest.startBuiltIn = { $0() }
    p.guest.request()
    p.guest.tick()
    crossed.forEach { p.guest.packet($0) }
    p.pump()
    #expect(!p.host.busy && p.guestMic && p.guestEvents == 1)
    p.guest.space()
    p.guest.tick()
    p.guest.setDirect(false)
    p.guest.localFallback = { false }
    p.host.packet(.bluetooth(.smart))
    p.advance(1)
    p.guest.request()
    p.pump()
    p.advance()
    #expect(p.guestMic && p.host.remoteActive && !p.guest.usingBuiltIn)
    p.guest.space()
    p.advance()
    #expect(!p.guestMic && p.hostEvents == 0)
}

@Test @MainActor func grantWithoutAudioCannotOpenIME() throws {
    for cancel in [false, true] {
        let p = Pair()
        p.forwardAudio = false
        p.start()
        p.host.request(hardware: true)
        p.advance()
        try #require(p.guest.phase == .starting && !p.guestMic)
        #expect(p.guest.interceptSpace)
        if cancel { p.guest.space() }
        p.advance(1.6)
        p.guest.receivedRecorderFrame()
        p.advance()
        #expect(!p.host.busy && !p.guest.busy && p.guestEvents == 0)
    }
}

@Test @MainActor func congestionBeforeFirstFrameRejectsDelayedStart() throws {
    let p = Pair()
    p.forwardAudio = false
    p.start()
    p.guest.hasLatencyPeer = { true }
    p.host.request(hardware: true)
    p.advance()
    try #require(p.guest.phase == .starting && !p.guestMic)
    p.guest.linkDelayed = { true }
    p.guest.builtInEnabled = true
    p.guest.localFallback = { true }
    p.guest.receivedRecorderFrame()
    p.advance()
    #expect(!p.host.busy && !p.guest.busy && p.guestEvents == 0)
}

@Test @MainActor func staleActivityCannotRaceIndependentNoticeOnSharedGesture() {
    let p = Pair()
    p.start()
    p.select = .host
    var fresh = true
    p.host.packet(.bluetooth(.smart))
    p.host.hasLatencyPeer = { true }
    p.host.packet(.builtInAvailable(true))
    p.host.requestFreshReply = { fresh = false }
    p.host.hasFreshReply = { fresh }
    p.host.request()
    p.advance(0.3)
    #expect(p.host.busy && !fresh && p.hostEvents == 0)
    p.host.packet(.localControl)
    fresh = true
    p.advance(0.4)
    #expect(!p.host.busy && p.hostEvents == 0 && p.guestEvents == 0)
    p.host.packet(.bluetooth(.smart))
    p.host.request()
    fresh = true
    p.advance(0.3)
    #expect(p.hostMic && p.hostEvents == 1)
}

@Test @MainActor func staleEditableFocusDoesNotBypassHealthyArbitration() {
    let p = Pair()
    p.start()
    p.select = .host
    p.guest.localFallback = { false }
    p.guest.builtInEnabled = true
    p.guest.startBuiltIn = { $0() }
    p.guest.request()
    p.pump()
    p.advance()
    #expect(!p.guest.direct && !p.guestMic && p.hostMic)
}

@Test @MainActor func repeatedWeakLinkSentenceDoesNotNeedAnotherClick() throws {
    let p = Pair()
    p.start()
    p.guest.builtInEnabled = true
    p.guest.localFallback = { true }
    p.guest.linkDelayed = { true }
    p.guest.startBuiltIn = { $0() }
    p.guest.request()
    p.advance()
    try #require(p.guestMic)
    p.guest.local = { [unowned p] in ready(6200, mic: p.guestMic) }
    p.guest.space()
    p.advance()
    p.advance(0.5)
    p.guest.request()
    p.advance()
    #expect(p.guestMic && p.guestEvents == 3 && p.hostEvents == 0)
    p.guest.space()
    p.advance()
    p.advance(16)
    p.guest.request()
    p.advance()
    #expect(!p.guestMic && p.guestEvents == 4)
}

@Test @MainActor func delayedFallbackOptOutStillUsesCoordinatedGrant() {
    for builtIn in [true, false] {
        let p = Pair()
        p.start()
        p.host.packet(.bluetooth(builtIn ? .networkOnly : .smart))
        p.host.packet(.builtInAvailable(builtIn))
        p.guest.builtInEnabled = builtIn
        p.host.hasLatencyPeer = { true }
        p.guest.hasLatencyPeer = { true }
        p.host.linkDelayed = { true }
        p.guest.linkDelayed = { true }
        p.guest.startBuiltIn = { $0() }
        p.guest.request()
        p.pump()
        p.advance()
        #expect(p.guestMic && p.guest.usingBuiltIn == builtIn && !p.guest.direct)
    }
}

@Test @MainActor func waitingGrantDoesNotBlockNewSlowLinkShortcut() {
    let p = Pair()
    p.start()
    p.forwardAudio = false
    p.host.request()
    p.advance()
    p.guest.builtInEnabled = true
    p.guest.localFallback = { true }
    p.guest.startBuiltIn = { $0() }
    p.guest.request()
    p.advance()
    p.guest.receivedRecorderFrame()
    #expect(p.guestMic && p.guest.usingBuiltIn && !p.host.busy && p.guestEvents == 1)
}
