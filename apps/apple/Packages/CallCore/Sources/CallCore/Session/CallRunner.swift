import Foundation
import AppCore

/// Runs one call: owns its `CallSessionMachine`, executes the machine's effects in order on a serial task chain,
/// and feeds back media events, opened server payloads, stats (every 2 s) and ticks (every 0.5 s).
/// No platform code: media comes from the `makeMedia` factory (WebRTC arrives with lane M), signaling and sealing
/// are injected, so the whole flow runs on Linux against the fakes. `LiveCallEngine` creates one per call.
@MainActor
public final class CallRunner {
    public let callID: String
    public let contactID: String

    private var machine: CallSessionMachine
    private let signaling: CallSignaling
    private let sealer: CallSignalSealer
    private let clock: Clock
    private let makeMedia: @MainActor () -> MediaSession
    private let publish: @MainActor (CallState?) -> Void
    private let record: @MainActor (CallSummary, String, Bool, Date) -> Void
    private let onStats: @MainActor (MediaStats) -> Void
    /// Called once when the call ends, with its quality record (a call that never connected has one too).
    private let onQuality: @MainActor (CallQualityRecord) -> Void
    private var quality: CallQualityRecorder?
    private var tapDate: Date?
    /// The device is on wired Ethernet at the start of the call (for the quality record only).
    private let wired: Bool
    private let log: @Sendable (String) -> Void
    private let tickInterval: Duration
    private let statsEveryTicks: Int
    private let hangupRetry: HangupRetry
    private let signalRetry: HangupRetry
    private let shutdownLimit: Duration

    private var media: MediaSession?
    /// Early video, caller: one preview connection per ringing callee device, with the task that feeds its events in.
    private var previews: [String: (session: MediaSession, events: Task<Void, Never>)] = [:]
    private var iceConfig: (servers: [IceServer], policy: IceTransportPolicy)?
    private var tail: Task<Void, Never>?
    /// Batches queued on `tail` that have not started: a local hang-up prunes them (`HangupOrdering`).
    private final class Batch { var effects: [CallEffect]; init(_ e: [CallEffect]) { effects = e } }
    private var unstarted: [Batch] = []
    /// The hang-up goes out beside the queue, not behind it.
    private var hangupTask: Task<Void, Never>?
    /// Set when `shutdown` or `finishHangup` has already waited for the hang-up and cancelled it.
    private var hangupAbandoned = false
    /// Called when a hang-up starts to be sent and when it has been sent or given up (the iPhone holds a background
    /// task between the two so the app is not suspended with the hang-up unsent).
    public var hangupStarted: (@MainActor () -> Void)?
    public var hangupSettled: (@MainActor () -> Void)?
    private var lastInput: CallInput?
    private var endLogged = false
    /// The ring goes out beside the media setup, not behind it; later signals to the peer wait for it.
    private var inviteTask: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var mediaEvents: Task<Void, Never>?
    private var generation = 0
    private var phases: CallPhaseTimer
    /// Awaited by the invite just before it is sealed, never by the media setup: the app uses it to finish the callee's
    /// device reconcile, which the ring's encryption needs, while the camera and the peer connection already start.
    public var beforeInvite: (@Sendable () async -> Void)?
    /// The TURN servers, fetched in the background from the moment the call's media is opened (the tap), retried once.
    private var turnTask: Task<Result<[IceServer], Error>, Never>?
    /// The call's relay policy, known from its `configureMedia`: a relay-only call with no TURN server cannot connect.
    private var relayOnly = false

    public init(context: CallContext, callID: String, contactID: String,
                signaling: CallSignaling, sealer: CallSignalSealer, clock: Clock,
                makeMedia: @escaping @MainActor () -> MediaSession,
                tickInterval: Duration = .milliseconds(500), statsEveryTicks: Int = 4, hangupRetry: HangupRetry = .standard, signalRetry: HangupRetry = .signal,
                shutdownLimit: Duration = .seconds(2),
                publish: @escaping @MainActor (CallState?) -> Void,
                record: @escaping @MainActor (CallSummary, String, Bool, Date) -> Void,
                onStats: @escaping @MainActor (MediaStats) -> Void = { _ in },
                onQuality: @escaping @MainActor (CallQualityRecord) -> Void = { _ in },
                wired: Bool = false,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.machine = CallSessionMachine(context: context, clock: clock)
        self.phases = CallPhaseTimer(callID: callID, caller: true, clock: clock)
        self.callID = callID; self.contactID = contactID
        self.signaling = signaling; self.sealer = sealer; self.clock = clock
        self.makeMedia = makeMedia; self.publish = publish; self.record = record
        self.onStats = onStats; self.onQuality = onQuality; self.wired = wired; self.log = log
        self.hangupRetry = hangupRetry; self.signalRetry = signalRetry; self.shutdownLimit = shutdownLimit
        self.tickInterval = tickInterval; self.statsEveryTicks = max(1, statsEveryTicks)
    }

    public var state: CallState? { machine.state }
    public var isFinished: Bool { machine.state?.isEnded ?? false }

    // MARK: - Inputs

    /// Feeds the machine and runs what it asks for. State changes and history go out at once; I/O is queued in order.
    public func handle(_ input: CallInput) {
        lastInput = input
        notePhase(for: input)
        noteQuality(for: input)
        process(machine.handle(input))
        firePendingRestart()
    }

    /// A handover that arrived before the call could restart (ringing, connecting) is carried out once, when the
    /// call first becomes active; it is dropped when the call ends.
    private var pendingRestart = false

    private func firePendingRestart() {
        guard pendingRestart else { return }
        if isFinished { pendingRestart = false; return }
        guard canRestart else { return }
        pendingRestart = false
        process(machine.handle(.pathChanged))
    }

    // MARK: - Call quality record

    /// Feeds the call's quality recorder from what the call is told (never from payloads, only from their kind).
    private func noteQuality(for input: CallInput) {
        switch input {
        case .start(_, let video, _): quality = CallQualityRecorder(role: .caller, startedAt: tapDate ?? clock.now, video: video)
        case .incoming: quality = CallQualityRecorder(role: .callee, startedAt: clock.now, video: false)
        case .answer: quality?.noteAnswered(at: clock.now)
        case .hangup, .decline: quality?.noteLocalEnd()
        case .localFailure: quality?.noteLocalFailure()
        case .server(.ended(_, let reason)): quality?.noteRemoteEnd(reason: reason)
        case .media(.iceState(let s)): quality?.noteIce(s)
        case .previewMedia(let device, .iceState(let s)) where previewPromoted[device] != nil: quality?.noteIce(s)
        case .stats(let s): quality?.noteStats(s, at: clock.now)
        default: break
        }
    }

    /// After each state change: the start context, the phase, and the record when the call has ended.
    private func noteQualityState() {
        guard let s = machine.state, quality != nil else { return }
        quality?.noteContext(network: s.network, mode: s.effectiveMode, wired: wired)
        quality?.noteState(phase: s.phase, video: s.isVideoCall || s.isVideoOn, at: clock.now)
        if case .ended(let reason) = s.phase, let record = quality?.finish(reason: reason, at: clock.now) {
            onQuality(record)
        }
    }

    private func phase(_ name: String) {
        if let line = phases.mark(name) { log(line) }
    }

    private func notePhase(for input: CallInput) {
        switch input {
        case .start: phase("call.tap")
        case .incoming:
            phases = CallPhaseTimer(callID: callID, caller: false, clock: clock)
            phase("ring.received")
        case .answer: phase("answer.tapped")
        case .localOffer: phase("offer.ready")
        case .media(.iceState(.checking)): phase("ice.checking")
        case .media(.iceState(.connected)), .media(.iceState(.completed)): phase("ice.connected")
        case .media(.remoteVideo(true)): phase("remote.first_frame")
        default: break
        }
    }

    /// The call's moment of origin is the button press, which came before the runner did: `call.tap` is logged at t=0 for
    /// that moment and every later phase is measured from it.
    public func noteTap(at date: Date) {
        tapDate = date
        if let line = phases.mark("call.tap", at: date) { log(line) }
    }

    /// Opens the media session at once, before the queue reaches `configureMedia`, so the camera (the effects after the
    /// invite) starts without waiting for the TURN fetch, which runs beside it.
    private func openMediaEarly() {
        guard media == nil, turnTask == nil else { return }
        let m = makeMedia()
        media = m
        mediaEvents?.cancel()
        mediaEvents = Task { [weak self] in
            for await e in m.events { self?.handle(.media(e)) }
        }
        m.setFirstLocalFrameHandler { [weak self] in
            Task { @MainActor in self?.phase("camera.first_local_frame") }
        }
        let signaling = self.signaling
        turnTask = Task { await Self.fetchTurn(signaling, log: log) }
    }

    /// The ICE servers: one try, one retry on a shorter limit. A server that is down does not end the call: the last servers
    /// fetched are used, even near expiry (they carry the TURN relay); with none, the call goes on with no servers at all,
    /// which reaches only a peer on the same network, and ICE decides. Only "calls are off" and "suspended" are answers,
    /// and they end the call as before.
    private static func fetchTurn(_ signaling: CallSignaling, log: @Sendable (String) -> Void) async -> Result<[IceServer], Error> {
        for limit in [Duration.seconds(2), .milliseconds(1_500)] {
            do {
                return .success(try await withLimit(limit) { try await signaling.iceServers() })
            } catch let e as CallError where e == .disabled || e == .suspended {
                return .failure(e)
            } catch {
                log("call: ice servers not fetched (\(type(of: error))), retrying")
            }
        }
        if let cached = await signaling.cachedIceServers(), !cached.isEmpty {
            log("call: ice servers not fetched, using the last ones")
            return .success(cached)
        }
        log("call: going on without ice servers")
        return .success([])
    }

    private struct TimedOut: Error {}

    private static func withLimit<T: Sendable>(_ limit: Duration, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await op() }
            group.addTask { try await Task.sleep(for: limit); return nil }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let value = first else { throw TimedOut() }
            return value
        }
    }

    private func process(_ effects: [CallEffect]) {
        for case .configureMedia(let policy, _) in effects { relayOnly = policy == .relay }
        if effects.contains(where: { if case .configureMedia = $0 { true } else { false } }) { openMediaEarly() }
        var queued: [CallEffect] = []
        var publishState = false
        for effect in effects {
            switch effect {
            case .publish: publishState = true
            case .recordHistory(let summary, let outgoing): record(summary, contactID, outgoing, clock.now)
            default: queued.append(effect)
            }
        }
        if publishState { publish(machine.state); noteQualityState() }
        logEndOnce()
        if !queued.isEmpty { enqueue(queued) }
        if machine.state != nil, !isFinished { startTicker() }
    }

    /// `calls.end ok reason=<reason> by=<local|remote|timeout>`, once per call. No call ID, no peer.
    private func logEndOnce() {
        guard !endLogged, case .ended(let reason)? = machine.state?.phase else { return }
        endLogged = true
        let by = CallEndLog.by(reason: reason, input: lastInput ?? .tick)
        AppEvent.log(.calls, "end", .ok, .reason(CallEndLog.reason(reason)), .by(by))
        if reason == .connectionLost { AppEvent.log(.calls, "reconnect", .fail, .reason("timeout")) }
    }

    /// A server event for this call. Payloads are opened (by the contact's account) before the machine sees them,
    /// in arrival order. Rings are the engine's business and are ignored here.
    public func ingest(_ event: CallServerEvent) async {
        switch event {
        case .ring: return
        case .ended(let id, _), .ringing(let id):
            guard sameCall(id) else { return }
            handle(.server(event))
        case .answered(let id, let device, let payload):
            guard sameCall(id) else { return }
            phase("answered.received")
            handle(.server(event))
            await open(payload, from: device)
        case .signal(let id, let device, let payload):
            guard sameCall(id) else { return }
            await open(payload, from: device)
        }
    }

    public func pathChanged() { handle(.pathChanged) }

    public func update(context: CallContext) { handle(.contextChanged(context)) }

    /// True while a restart makes sense: only an active or reconnecting call has a media path to restart. A ringing or
    /// connecting call that restarts leaves have-local-offer and then fails.
    public var canRestart: Bool { machine.state?.phase == .active || machine.state?.phase == .reconnecting }

    /// The device's network changed while the call runs. `NetworkChange.action` decides. "No connection" is only
    /// recorded; a call that cannot restart yet (ringing, connecting) just gets its new context.
    public func networkChanged(from old: NetworkType, to new: NetworkType, meaningful: Bool, context: CallContext) {
        if old != new { CallDiagnostics.log(CallDiagnostics.networkLine(from: old.diagnosticName, to: new.diagnosticName)) }
        switch NetworkChange.action(from: old, to: new, meaningful: meaningful) {
        case .nothing, .record: return
        case .contextOnly: update(context: context)
        case .pathOnly: if canRestart { pathChanged() } else { pendingRestart = true }
        case .restart:
            if canRestart { restartOnNewNetwork(context: context) } else { update(context: context); pendingRestart = !isFinished }
        }
    }

    /// A new data ceiling asks for a mode-change offer; on a path change that offer must BE the ICE restart
    /// (same new profile, sent at once). A plain offer would be outstanding when the restart is asked for, and the
    /// machine would drop the restart, leaving audio dead on the new path for several seconds. The path change is
    /// delivered afterwards either way; while our offer is outstanding it adds nothing. When the rewrite sent a
    /// restart offer, the callee's separate "please restart" request and the `modeChange` signal are left out.
    private func restartOnNewNetwork(context: CallContext) {
        var restarted = false
        var effects = machine.handle(.contextChanged(context)).map { effect -> CallEffect in
            guard case .makeOffer(let receive, _) = effect else { return effect }
            restarted = true
            return .makeOffer(receive: receive, iceRestart: true)
        }
        var path = machine.handle(.pathChanged)
        if restarted {
            // The restart offer already carries our ceiling, and the receiver applies it before choosing its send profile.
            // A `modeChange` sent ahead of it would make the peer send its own plain offer first, and that offer would win
            // the glare and cancel our restart.
            effects.removeAll { effect in
                if case .sendSignal(let p) = effect { return p.kind == .modeChange }
                return false
            }
            path.removeAll { effect in
                if case .sendSignal(let p) = effect { return p.kind == .renegotiate && p.sdp == nil }
                return false
            }
        }
        effects += path
        process(effects)
    }

    /// Waits until every queued effect (and the inputs they cause) has run.
    public func settled() async {
        while true {
            let t = tail, i = inviteTask, h = hangupTask
            guard t != nil || i != nil || h != nil else { return }
            await t?.value
            await i?.value
            await h?.value
            if tail == t, inviteTask == i, hangupTask == h { return }
        }
    }

    /// Sign-out or wipe: hangs up a live call (the hangup goes out while signaling is still up), closes the media,
    /// and returns once every effect has run. Call it before the connection is stopped.
    public func shutdown() async {
        if !isFinished { handle(.hangup) }
        // A hang-up that cannot get out (no network) must not hold up sign-out.
        await bounded { await self.settled() }
        hangupTask?.cancel()
        hangupAbandoned = true
    }

    /// Before the connection is stopped without a sign-out: gives a pending hang-up up to the shutdown limit to get out,
    /// then makes it give up at once, so it never retries against a connection that is gone.
    public func finishHangup() async {
        guard hangupTask != nil, !hangupAbandoned else { return }   // `shutdown` already used the wait
        await bounded { await self.hangupTask?.value }
        hangupTask?.cancel()
        hangupAbandoned = true
    }

    private func bounded(_ work: @escaping @MainActor () async -> Void) async {
        let gate = Gate()
        let limit = shutdownLimit
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Task { await work(); gate.open(cont) }
            Task { try? await Task.sleep(for: limit); gate.open(cont) }
        }
    }

    /// Resumes a continuation once, from whichever of two tasks gets there first.
    @MainActor private final class Gate {
        private var done = false
        func open(_ cont: CheckedContinuation<Void, Never>) { if !done { done = true; cont.resume() } }
    }

    private func sameCall(_ id: String) -> Bool { id == callID }

    private func open(_ sealed: Data, from device: String) async {
        // The credential device goes with the payload; the machine drops it when it differs from `device`.
        handle(await sealer.openInput(sealed, from: contactID, fromDeviceID: device))
    }

    // MARK: - Effects

    private func enqueue(_ effectsIn: [CallEffect]) {
        var effects = effectsIn
        let gen = generation
        if let i = effects.firstIndex(where: { if case .sendInvite = $0 { true } else { false } }) {
            let invite = effects.remove(at: i)
            inviteTask = Task { [weak self] in
                guard let self else { return }
                await self.run([invite], generation: gen)
            }
            if effects.isEmpty { return }
        }
        let split = HangupOrdering.split(effects)
        if split.hangup {
            // The call ended here: queued offers, candidates and restarts no longer matter, and the hang-up must not wait
            // behind them.
            for b in unstarted { b.effects = HangupOrdering.pruned(b.effects) }
            startHangup()
            effects = split.rest
            if effects.isEmpty { return }
        }
        let batch = Batch(effects)
        unstarted.append(batch)
        let previous = tail
        tail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            self.unstarted.removeAll { $0 === batch }
            await self.run(batch.effects, generation: gen)
        }
    }

    /// Sends the hang-up after the ring (the server must know the call), again whenever the send fails because the
    /// socket is down or silent, until `hangupRetry.budget` is used up. A server answer ends it: a hang-up for a call
    /// the server already ended is answered "not found" or "bad request" and sends nothing to the peer.
    private func startHangup() {
        let previous = hangupTask
        hangupStarted?()
        // The runner may be released before this task starts; `started` must still be balanced by `settled`.
        let settled = hangupSettled
        hangupTask = Task { [weak self] in
            await Self.wait(for: previous)
            guard let self else { settled?(); return }
            await self.deliverHangup()
            self.hangupSettled?()
        }
    }

    private func deliverHangup() async {
        await Self.wait(for: inviteTask)
        let clock = ContinuousClock()
        let started = clock.now
        var attempt = 0
        while true {
            if Task.isCancelled { return }
            attempt += 1
            let elapsed = clock.now - started
            do {
                let signaling = self.signaling, id = callID
                try await Self.withLimit(hangupRetry.limit(elapsed: elapsed)) { try await signaling.hangup(callID: id) }
                AppEvent.log(.calls, "hangup", .ok, .ms(Self.ms(clock.now - started)), .attempt(attempt))
                return
            } catch is CancellationError {
                return
            } catch {
                let now = clock.now - started
                let wait = (error is TimedOut || HangupRetry.shouldRetry(error)) ? hangupRetry.wait(elapsed: now) : nil
                if let wait {
                    // No reply at all: the socket may be dead without knowing it. Connect afresh before the next try.
                    if error is TimedOut { await signaling.reconnect() }
                    AppEvent.log(.calls, "hangup", .retry, .attempt(attempt), .err(error))
                    try? await Task.sleep(for: wait)
                    if Task.isCancelled { return }
                    continue
                }
                if error as? CallError == .notFound {
                    // The server answered: it no longer knows the call, so the peer is not waiting for this hang-up.
                    AppEvent.log(.calls, "hangup", .ok, .ms(Self.ms(now)), .attempt(attempt), .kind("call_gone"))
                } else {
                    AppEvent.log(.calls, "hangup", .fail, .attempt(attempt), .err(error))
                }
                return
            }
        }
    }

    /// Waits for a task, but returns at once when the waiting task is cancelled (a task's `value` cannot be cancelled).
    private static func wait(for task: Task<Void, Never>?) async {
        guard let task else { return }
        let shot = OneShot()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                shot.set(c)
                Task { await task.value; shot.fire() }
            }
        } onCancel: { shot.fire() }
    }

    private final class OneShot: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<Void, Never>?
        private var fired = false
        func set(_ c: CheckedContinuation<Void, Never>) {
            lock.lock()
            if fired { lock.unlock(); c.resume() } else { cont = c; lock.unlock() }
        }
        func fire() {
            lock.lock()
            let c = cont; cont = nil; fired = true
            lock.unlock()
            c?.resume()
        }
    }

    private static func ms(_ d: Duration) -> Int {
        let c = d.components
        return max(0, Int(c.seconds * 1000 + c.attoseconds / 1_000_000_000_000_000))
    }

    private func run(_ effects: [CallEffect], generation gen: Int) async {
        for effect in effects {
            guard gen == generation else { return }
            do {
                try await perform(effect)
            } catch {
                log("call effect failed: \(type(of: error))")
                if isCritical(effect) {
                    // The rest of this batch no longer makes sense (no invite without media, no answer without an SDP).
                    handle(.localFailure)
                    return
                }
            }
        }
    }

    /// A signal sent while the socket is reconnecting fails at once; during a live call it is tried again every 100 ms for
    /// up to 5 s (`signalRetry`) instead of being lost (the ICE restart offer after a network change must not be).
    private func sendSignalWaiting(_ sealed: Data) async throws {
        let clock = ContinuousClock()
        let started = clock.now
        while true {
            do { return try await signaling.signal(callID: callID, payload: sealed) }
            catch {
                guard HangupRetry.shouldRetry(error), !isFinished,
                      let wait = signalRetry.wait(elapsed: clock.now - started) else { throw error }
                try await Task.sleep(for: wait)
            }
        }
    }

    private func isCritical(_ e: CallEffect) -> Bool {
        switch e {
        case .configureMedia, .makeOffer, .acceptOffer, .acceptAnswer, .sendInvite, .sendAnswer, .previewPromote: true
        default: false
        }
    }

    private func perform(_ effect: CallEffect) async throws {
        switch effect {
        case .publish, .recordHistory: break   // handled in `handle`
        case .configureMedia(let policy, let video):
            let servers = try await (turnTask?.value ?? .success([])).get()
            phase("turn.fetched")
            if policy == .relay, !MediaLogic.hasTurn(servers) { throw RunnerError.noRelay }
            iceConfig = (servers, policy)
            guard let m = media else { throw RunnerError.noMedia }
            try await m.configure(iceServers: servers, policy: policy, video: video, caller: machine.isOutgoing)
            phase("pc.configured")
            handle(.relayAvailable(policy == .all && MediaLogic.hasTurn(servers)))
        case .sendInvite(let p):
            await beforeInvite?()
            guard !isFinished else { return }   // hung up while the device reconcile ran: the callee is not rung
            if relayOnly {
                // A relay-only call (IP hiding, or a stranger) cannot connect without a TURN server: fail before the ring.
                let servers = try await (turnTask?.value ?? .success([])).get()
                guard MediaLogic.hasTurn(servers) else { throw RunnerError.noRelay }
            }
            try await signaling.invite(callID: callID, to: contactID, video: p.video ?? false,
                                       payload: try await sealer.seal(p, to: contactID))
            phase("invite.sent")
        case .sendAnswer(let p):
            await inviteTask?.value
            try await signaling.answer(callID: callID, payload: try await sealer.seal(p, to: contactID))
            phase("answer.sent")
        case .sendSignal(let p):
            await inviteTask?.value
            let sealed = try await sealer.seal(p, to: contactID)
            try await sendSignalWaiting(sealed)
        case .sendDecline: await inviteTask?.value; try await signaling.decline(callID: callID)
        case .sendHangup: break   // sent by `startHangup`, outside the queue
        case .makeOffer(let receive, let restart):
            guard let m = media else { throw RunnerError.noMedia }
            handle(.localOffer(try await m.makeOffer(receive: receive, iceRestart: restart)))
        case .acceptOffer(let sdp, let send, let receive):
            guard let m = media else { throw RunnerError.noMedia }
            handle(.localAnswer(try await m.acceptOffer(sdp, send: send, receive: receive)))
        case .acceptAnswer(let sdp, let send):
            guard let m = media else { throw RunnerError.noMedia }
            try await m.acceptAnswer(sdp, send: send)
        case .rollback: try await media?.rollback()
        case .addCandidate(let c): try await media?.add(c)
        case .setAudioMaxBitrate(let bps): await media?.setAudioMaxBitrate(bps)
        case .setVideo(let tier, let ceiling):
            quality?.noteVideo(tier: tier, ceiling: ceiling)
            await media?.setVideo(tier, ceiling: ceiling)
        case .setRelayOnly(let attempt):
            let done = await media?.setRelayOnly() ?? false
            AppEvent.log(.calls, "reconnect", done ? .ok : .fail, .kind("relayOnly"), .attempt(attempt))
        case .setMuted(let on): await media?.setMuted(on)
        case .setNoiseSuppression(let mode): await media?.setNoiseSuppression(mode)
        case .closeMedia:
            turnTask?.cancel(); turnTask = nil
            ticker?.cancel(); ticker = nil
            mediaEvents?.cancel(); mediaEvents = nil
            for task in previewPromoted.values { task.cancel() }
            previewPromoted = [:]
            let m = media
            media = nil
            await closeAllPreviews()
            await m?.close()
        case .openAudio:
            await media?.setAudioOpen(true)
            phase("audio.activated")
        case .previewAccept(let device, let sdp): try await previewAccept(device, sdp)
        case .previewAddCandidate(let device, let c): try? await previews[device]?.session.add(c)
        case .previewVideo(let device, let on):
            // 180p is the lowest tier; the caller already decided that video may start (`VideoLadder.startsOff`).
            await previews[device]?.session.setVideo(on ? .p180 : nil, ceiling: .high)
        case .previewClose(let device): await closePreview(device)
        case .previewPromote(let device): try await previewPromote(device)
        }
    }

    // MARK: - Early video

    /// A new connection for one callee device: answers its `previewOffer` and sends nothing but video.
    private func previewAccept(_ device: String, _ sdp: String) async throws {
        guard previews[device] == nil, let primary = media, let config = iceConfig,
              let p = await primary.makePreviewSession() else {
            handle(.previewFailed(device: device))   // that device takes the normal path if it answers
            return
        }
        let events = Task { [weak self] in
            for await e in p.events { self?.handle(.previewMedia(device: device, e)) }
        }
        previews[device] = (p, events)
        do {
            try await p.configure(iceServers: config.servers, policy: config.policy, video: true)
            let profile = AudioProfile.for(.balanced)
            handle(.previewLocalAnswer(device: device, try await p.acceptOffer(sdp, send: profile, receive: profile)))
        } catch {
            // A preview that cannot start never fails the call: that device just shows the avatar.
            log("preview connection failed: \(type(of: error))")
            await closePreview(device)
            handle(.previewFailed(device: device))
        }
    }

    private func closePreview(_ device: String) async {
        guard let entry = previews.removeValue(forKey: device) else { return }
        entry.events.cancel()
        await entry.session.close()
    }

    private func closeAllPreviews() async {
        for device in previews.keys.sorted() { await closePreview(device) }
    }

    /// The answering device's preview connection becomes the call's media. It takes the camera first, so closing the
    /// session it replaces does not stop the capture. Its events keep arriving as `.previewMedia` (the machine treats
    /// the promoted device's events as the call's own).
    private func previewPromote(_ device: String) async throws {
        guard let entry = previews.removeValue(forKey: device), let old = media else { throw RunnerError.noMedia }
        mediaEvents?.cancel(); mediaEvents = nil
        media = entry.session
        previewPromoted[device] = entry.events
        await entry.session.adoptCamera(from: old)
        await old.close()
    }
    private var previewPromoted: [String: Task<Void, Never>] = [:]

    enum RunnerError: Error { case noMedia, noRelay }

    // MARK: - Timers

    private func startTicker() {
        guard ticker == nil else { return }
        let every = tickInterval, statsEvery = statsEveryTicks
        // The task never holds the runner across an `await`: a strong reference parked inside `stats()` would keep a
        // runner alive after its owner let it go, and the callbacks would then reach an owner that no longer exists.
        ticker = Task { [weak self] in
            var count = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: every)
                guard !Task.isCancelled else { return }
                count += 1
                switch self?.tick(statsDue: count % statsEvery == 0) ?? .stop {
                case .stop: return
                case .next: continue
                case .sample(let m):
                    let s = await m.stats()
                    guard !Task.isCancelled else { return }
                    self?.stats(s)
                }
            }
        }
    }

    private enum TickResult { case stop, next, sample(MediaSession) }

    /// One timer tick: feeds the machine, and says what the ticker does next.
    private func tick(statsDue: Bool) -> TickResult {
        guard !isFinished else { return .stop }
        handle(.tick)
        if statsDue, let m = media { return .sample(m) }
        return .next
    }

    private func stats(_ s: MediaStats) {
        guard !isFinished else { return }
        log("audio codec \(s.audioCodec ?? "unknown"), available \(Int(s.availableOutgoingBitrate ?? 0)) bps")
        if s.bytesReceived > 0 { phase("audio.first_packet") }
        onStats(s)
        handle(.stats(s))
    }
}

private extension NetworkType {
    var diagnosticName: String {
        switch self {
        case .wifi: "wifi"
        case .mobile: "cellular"
        case .offline: "offline"
        }
    }
}
