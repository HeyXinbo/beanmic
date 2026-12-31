// SPDX-License-Identifier: Apache-2.0
import Foundation

/// One host revision covers exactly one start and its eventual stop.
/// Receiver requests cite the revision visible BEFORE the physical gesture.
/// TLS/TCP ordering bounds the replay memory to two high-water marks.
@MainActor
final class DictationCoordinator {
    enum Phase: String { case idle = "待机", starting = "等待麦克风", active = "听写中", stopping = "等待结束", blocked = "等待对端确认" }
    let role: FollowRole
    let preset: InternalTrigger
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var send: (TurnPacket) -> Void = { _ in }
    var changed: () -> Void = {}
    var local: () -> Presence
    var route: (Owner?) -> Bool = { _ in true }
    var toggle: (DictationRoute.Intent) -> Bool
    var mic: () -> Bool?
    private(set) var direct = false
    // Local IME authority during congestion does not transfer Bluetooth.
    private(set) var localControl = false
    private var peerLocalControl = false
    private var lastLocalEnd = -TimeInterval.infinity
    private var peerCanFallback: Bool { smartPeer && peerBuiltIn && hasLatencyPeer() }
    private func confirmedHere(_ sample: Presence) -> Bool {
        sample.click < 4000 || (last == here && sample.focus && clock() - lastLocalEnd < 15)
    }
    private var pairedRevision: UInt64 = 0
    func setDirect(_ value: Bool) {
        localControl = false
        guard value != direct else { return }
        interrupt()
        direct = value
        if !value { epoch = pairedRevision }
        cooldown = max(cooldown, clock()+0.35)
    }
    var remoteActive: Bool { owner != nil && owner != here && phase == .active }
    var interceptSpace: Bool { remoteActive || waitingForAudio }
    var sourceOpen = false
    var builtInEnabled = false
    var startBuiltIn: (@escaping () -> Bool) -> Bool = { _ in false }
    var stopBuiltIn: () -> Void = {}
    private var peerBuiltIn = false
    private(set) var usingBuiltIn = false
    private var frameDeadline = Double.infinity
    private var waitingForAudio = false
    private var localBuiltIn: Bool { usingBuiltIn && owner == here }
    var deferStart: () -> Bool = { false }
    var linkDelayed: () -> Bool = { false }
    var localFallback: () -> Bool = { false }
    var hasLatencyPeer: () -> Bool = { false }
    var requestFreshReply: () -> Void = {}
    var hasFreshReply: () -> Bool = { true }
    private var splitAt: TimeInterval?
    private var smartPeer = false
    private var peerPreset: UInt8?
    private var peer: (Presence,TimeInterval)?
    private var online = false
    private var sentHello = false
    private var lastPresence = -Double.infinity
    private var epoch: UInt64 = 0
    private var sequence: UInt64 = 0
    private var lastRequest: UInt64 = 0
    private var lastGrant: UInt64 = 0
    private var pending: (at:TimeInterval, source:String, localHardware:Bool)?
    private var cooldown = -Double.infinity
    private var deadline = Double.infinity
    private var postedStop = false
    private var ownsTrigger = false
    private var cancelStart = false
    private var orphanUntil: TimeInterval = 0
    private(set) var phase: Phase = .idle
    private(set) var owner: Owner?
    private(set) var last: Owner?
    private(set) var lastEvent = "等待请求"
    var busy: Bool { owner != nil || pending != nil }
    var leader: Bool { role == .host || direct }
    private var here: Owner { role == .host ? .host : .receiver }
    var compatible: Bool { peerPreset != nil && peerPreset != 0 && peerPreset != preset.rawValue }
    var peerStatus: String {
        if !online { return "离线" }
        guard let peerPreset else { return "未协商 · 请两端升级并开启接管" }
        return "v2 · " + (compatible ? "兼容" : peerPreset == 0 ? "对端未开启" : "内部键冲突")
    }
    var expected: String {
        guard leader else { return "由主机决定" }
        if direct { return here.title }
        if online && !compatible { return "等待配套版本" }
        return Presence.choose(local(), remotePresence, last:last).0?.title ?? "暂不可用"
    }
    private var remotePresence: Presence? {
        guard let (sample,t) = peer, clock()-t < 1.2 else { return nil }
        return sample.aged(clock()-t)
    }

    init(role: FollowRole, preset: InternalTrigger, local: @escaping () -> Presence,
         mic: @escaping () -> Bool? = { DictationShortcut.isListening },
         toggle: @escaping (DictationRoute.Intent) -> Bool = { DictationShortcut.commit(plainKeyFlags: [], intent: $0) }) {
        self.role = role
        if role == .host { epoch = UInt64.random(in: 1..<(1 << 48)) }
        self.preset = preset
        self.local = local
        self.mic = mic
        self.toggle = toggle
    }

    private func log(_ message: String) {
        lastEvent = message
        Log.write("听写 #\(epoch) \(message)")
        changed()
    }

    func connect(supported: Bool) {
        online = true
        // Bonjour metadata can arrive after TLS is ready during rediscovery.
        if role == .receiver && supported && !sentHello {
            sentHello = true
            send(.hello(preset.rawValue))
        }
    }

    func disconnect() {
        if compatible && (smartPeer || role == .receiver) { splitAt = clock() }
        smartPeer = false
        peerLocalControl = false
        localControl = false
        online = false
        sentHello = false
        peerPreset = nil
        peerBuiltIn = false
        peer = nil
        lastGrant = 0
        lastRequest = 0
        if !direct { pending = nil }
        if !direct && (owner == .receiver || role == .receiver) {
            interrupt()
            cooldown = clock() + 3
        }
        pairedRevision = 0
        if role == .receiver && !direct { epoch = 0 }
    }

    func interrupt() {
        pending = nil
        if owner == here && ownsTrigger && !postedStop {
            if mic() == true { _ = toggle(.finish) }
            else if phase == .starting || cancelStart {
                // An asynchronously posted chord may complete after a transport loss.
                orphanUntil = clock()+2
            }
        }
        if owner == .receiver && role == .host && online { send(.finish(epoch)) }
        if owner == .receiver && !leader && online { send(.result(epoch,.failed)) }
        if owner != nil { reset("中断，禁止自动改投") }
    }

    func request(hardware: Bool = false) {
        // A local shortcut is the only entry point. No delayed packet may
        // start a fallback. Announce ownership before capturing the first frame.
        let unstarted = owner == here && phase == .starting && !ownsTrigger && !usingBuiltIn
        if !hardware, role == .receiver, online, compatible, (!busy || unstarted),
           (!direct || localControl), builtInEnabled, localFallback() {
            let sample = local()
            guard sample.ready, !sample.listening, clock() >= cooldown, clock() >= orphanUntil else { return }
            guard confirmedHere(sample) else { log("网络延迟，请先点本机输入框"); return }
            if unstarted {
                // A stale state or grant may have arrived before the key.
                // Retire only a decoder that has never triggered the IME.
                _ = route(nil)
                waitingForAudio = false
                owner = nil
                phase = .idle
            }
            direct = true
            localControl = true
            send(.localControl)
            requestFreshReply()
            log("本机快捷键直接使用内置麦克风")
            receiveIntent(here.title)
            return
        }
        if !leader {
            guard online, compatible, epoch > 0 else { log("等待兼容主机"); return }
            sequence &+= 1
            send(.presence(local()))
            send(.request(sequence,epoch))
            log("接收端请求 \(sequence)")
            return
        }
        // A shared keyboard can echo modifiers on both Macs during a split.
        // Require a fresh local click for new shortcuts in the recovery window.
        let slowHost = role == .host && online && peerCanFallback && linkDelayed()
        if owner == nil && (slowHost || (online && direct && linkDelayed() && !hardware && !sourceOpen)) {
            guard confirmedHere(local()) else { log("网络延迟，请先点本机输入框"); return }
        }
        if !hardware, owner == nil, !online, let splitAt {
            let age = clock() - splitAt
            if age < 120 && Double(local().click) >= min(age, 4) * 1000 {
                log("网络中断，请先点本机输入框")
                return
            }
        }
        receiveIntent(hardware ? "录音豆" : here.title, localHardware: hardware && slowHost)
    }

    private func receiveIntent(_ source: String, localHardware: Bool = false) {
        guard clock() >= orphanUntil else { log("等待前一次触发收尾"); return }
        guard clock() >= cooldown, pending == nil else { log("合并重复请求 · " + source); return }
        if owner != nil {
            if phase == .active { finish() }
            else { log("忽略重复请求 · " + source) }
            return
        }
        guard sourceOpen || (direct ? builtInEnabled : peerBuiltIn) else { log("请先开启录音豆"); return }
        guard !deferStart() else { log("等待主机让出蓝牙，暂不启动新听写"); return }
        guard direct || !online || compatible else { log("双机接管未就绪，禁止触发"); return }
        // The shared gesture can arrive here before the receiver's local
        // ownership notice. A new round trip fences stale queued activity.
        if online && role == .host && peerCanFallback && !localHardware { requestFreshReply() }
        pending = (clock(),source,localHardware)
        log("收到请求 · " + source)
    }

    func space() {
        guard owner != nil else { return }
        if !leader && owner == .host { send(.space(epoch)); return }
        finish()
    }

    func finish() {
        pending = nil
        guard let owner, phase == .active || phase == .starting else { return }
        if waitingForAudio || (localBuiltIn && !ownsTrigger) { complete(.failed); return }
        let starting = phase == .starting
        phase = .stopping
        deadline = clock()+2
        if owner == here {
            cancelStart = starting
            stopLocal()
        } else if leader {
            send(.finish(epoch))
        }
        log("请求结束 · " + owner.title)
    }

    private func stopLocal() {
        guard !postedStop, ownsTrigger, mic() == true else { return }
        postedStop = true
        _ = toggle(.finish)
    }

    func packet(_ p: TurnPacket) {
        guard online else { return }
        if case .hello(let code) = p {
            guard peerPreset == nil else { return }
            peerPreset = code
            if role == .host {
                send(.hello(preset.rawValue))
                if compatible && (owner != .host || phase == .active) { send(.state(epoch,owner)) }
            }
            log(peerStatus)
            return
        }
        guard compatible else { return }
        if case .state(let n,_) = p { pairedRevision = n }
        if direct { return }
        // The old request must never fire after the receiver switches to local control.
        if role == .host, peerLocalControl || (peerCanFallback && linkDelayed()), case .request = p { return }
        switch p {
        case .localControl where role == .host:
            peerLocalControl = true
            retireRemoteGrant()
        case .bluetooth(let mode) where role == .host:
            peerLocalControl = false
            smartPeer = mode != .networkOnly
            if mode == .direct { retireRemoteGrant() }
        case .builtInAvailable(let enabled) where role == .host: peerBuiltIn = enabled
        case .presence(let value) where leader: peer = (value,clock())
        case .request(let n,let seen) where leader:
            guard n > lastRequest else { log("重复请求 \(n)"); return }
            lastRequest = n
            guard seen == epoch else { log("丢弃过期请求 \(n)"); return }
            receiveIntent("接收端 \(n)")
        case .space(let id) where leader && id == epoch && owner == .host: finish()
        case .state(let n,let target) where !leader && n >= epoch:
            guard n != epoch || owner == target || epoch == 0 else { return }
            if n == epoch && owner != nil { return }
            if (ownsTrigger || localBuiltIn || waitingForAudio) && n > epoch { interrupt() }
            epoch = n
            owner = target
            phase = target == nil ? .idle : .starting
            if target == .host { phase = .active; last = target }
            changed()
        case .grant(let n) where !leader && n == epoch && n > lastGrant && owner == .receiver:
            lastGrant = n
            if builtInEnabled && localFallback() { complete(.failed); return }
            execute()
        case .grantBuiltIn(let n) where !leader && n == epoch && n > lastGrant && owner == .receiver:
            lastGrant = n
            if builtInEnabled && localFallback() { complete(.failed); return }
            usingBuiltIn = true
            execute()
        case .switchToRecorder(let n) where !leader && n == epoch:
            _ = recorderStarted()
        case .finish(let n) where !leader && n == epoch && owner == .receiver: finish()
        case .result(let id,let result) where leader && id == epoch && owner == .receiver:
            switch result {
            case .listening:
                guard phase == .starting else { return }
                phase = .active
                last = owner
                log("接收端已确认麦克风")
            case .ended,.failed: reset(result == .ended ? "接收端结束" : "接收端启动失败")
            }
        default: break
        }
    }

    private func retireRemoteGrant() {
        if pending?.localHardware != true { pending = nil }
        if owner == .receiver { reset("接收端已独立，撤回旧请求") }
    }

    private func decide() {
        guard let intent = pending else { return }
        let age = clock()-intent.at
        if online && !direct && !intent.localHardware {
            guard compatible, let (_,seen) = peer, seen >= intent.at, age >= 0.12,
                  !peerCanFallback || hasFreshReply() else {
                if age > 1.9 { pending = nil; log("未收到最新活动，放弃本次请求") }
                return
            }
        }
        pending = nil
        let localOnly = direct || intent.localHardware
        guard !deferStart(), age < 2, localOnly || !online || remotePresence != nil else { return }
        let choice = localOnly ? (Optional(here),"本机模式") : Presence.choose(local(),remotePresence,last:last)
        guard let selected = choice.0 else { log(choice.1); return }
        if selected == .receiver && !direct && (peerLocalControl || (peerCanFallback && linkDelayed())) {
            log("网络延迟，请在接收端本机听写")
            return
        }
        if !direct && selected == .receiver && peerBuiltIn && linkDelayed() {
            usingBuiltIn = true
            log("网络延迟，接收端本次使用内置麦克风")
        } else if !sourceOpen {
            guard selected == .receiver, direct ? builtInEnabled : peerBuiltIn else {
                log("请先开启录音豆")
                return
            }
            usingBuiltIn = true
        }
        epoch &+= 1
        owner = selected
        cooldown = clock()+0.55
        deadline = clock() + (usingBuiltIn ? 5 : 4)
        phase = .starting
        log("\(intent.source) → \(selected.title) · \(choice.1)")
        if online && compatible && !direct && selected == .receiver { send(.state(epoch,selected)) }
        if selected == here { execute() }
        else if usingBuiltIn { send(.grantBuiltIn(epoch)) }
        else if route(.receiver) { send(.grant(epoch)) }
        else { reset("远端音频未就绪") }
    }

    private func execute() {
        guard clock() >= orphanUntil, local().ready, mic() == false else { complete(.failed); return }
        if usingBuiltIn {
            let id = epoch
            frameDeadline = clock() + 2.5
            guard builtInEnabled, startBuiltIn({ [weak self] in
                guard let self, self.epoch == id, self.localBuiltIn, self.clock() < self.frameDeadline else { return false }
                self.frameDeadline = self.clock() + 1.5
                if !self.ownsTrigger {
                    guard self.phase == .starting, self.local().ready, self.mic() == false else {
                        self.complete(.failed)
                        return false
                    }
                    self.trigger()
                }
                return self.ownsTrigger && self.localBuiltIn
            }) else { complete(.failed); return }
            return
        }
        guard route(here) else { complete(.failed); return }
        if !leader {
            // A grant sets up the decoder. Only actual audio can open the IME.
            waitingForAudio = true
            frameDeadline = clock() + 1.5
            return
        }
        trigger()
    }

    func receivedRecorderFrame() {
        guard waitingForAudio, phase == .starting, !leader, owner == here else { return }
        guard clock() < frameDeadline, !(builtInEnabled && localFallback()),
              local().ready, mic() == false else { complete(.failed); return }
        waitingForAudio = false
        log("已收到录音豆首帧")
        trigger()
    }

    /// Preserve the existing dictation turn when the recorder starts mid-sentence.
    func recorderStarted() -> Bool {
        guard usingBuiltIn, owner == .receiver else { return false }
        guard phase == .active || phase == .starting else { return true }
        if localBuiltIn { stopBuiltIn() }
        usingBuiltIn = false
        if owner == here && !ownsTrigger { execute() }
        else if !route(.receiver) { interrupt() }
        else if owner != here { send(.switchToRecorder(epoch)) }
        changed()
        return true
    }

    private func trigger() {
        guard toggle(.start) else { complete(.failed); return }
        ownsTrigger = true
        deadline = clock()+1.6
        log("本机触发一次，等待输入法收音")
    }

    func tick() {
        if clock() < orphanUntil && mic() == true {
            orphanUntil = 0
            _ = toggle(.finish)
            log("中断后收到迟到的麦克风开启，已请求结束")
        }
        if role == .receiver && (!direct || localControl) && compatible && clock()-lastPresence >= 0.095 {
            lastPresence = clock()
            send(.presence(local()))
        }
        if leader { decide() }
        guard let owner else { return }
        if waitingForAudio && (clock() >= frameDeadline || (builtInEnabled && localFallback())) {
            complete(.failed)
            return
        }
        if localBuiltIn && (clock() >= frameDeadline || !builtInEnabled ||
                            phase == .blocked || (phase == .stopping && clock() > deadline)) {
            interrupt()
            return
        }
        if owner == here && ownsTrigger {
            let value = mic()
            if phase == .starting && value == true {
                phase = .active
                last = here
                if !leader { send(.result(epoch,.listening)) }
                else if online && compatible && !direct { send(.state(epoch,here)) }
                log("本机麦克风已确认")
            } else if phase == .stopping && value == true { stopLocal() }
            if value == false && (phase == .active || (phase == .stopping && (!cancelStart || postedStop))) {
                complete(.ended)
            } else if clock() > deadline && phase != .active && phase != .blocked {
                if value == false { complete(.failed) }
                else { phase = .blocked; log("麦克风状态未确认，禁止重发") }
            } else if phase == .blocked && value == false { complete(.ended) }
        } else if leader && clock() > deadline && (phase == .starting || phase == .stopping) {
            phase = .blocked
            send(.finish(epoch))
            log("对端确认超时，禁止改投")
        }
    }

    private func complete(_ result: TurnResult) {
        if result == .ended && owner == here && ownsTrigger { lastLocalEnd = clock() }
        if !leader && online { send(.result(epoch,result)) }
        reset(result == .ended ? "麦克风已关闭" : "执行未确认，不重试")
    }

    private func reset(_ message: String) {
        if localBuiltIn { stopBuiltIn() }
        waitingForAudio = false
        usingBuiltIn = false
        let wasLocal = ownsTrigger || leader || owner == here
        ownsTrigger = false
        cancelStart = false
        postedStop = false
        owner = nil
        phase = .idle
        pending = nil
        cooldown = clock()+0.25
        if wasLocal { _ = route(nil) }
        if leader {
            epoch &+= 1
            if online && compatible && !direct { send(.state(epoch,nil)) }
        }
        log(message)
    }
}
