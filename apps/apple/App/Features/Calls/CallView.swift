import AppCore
import AVFoundation
import CallMedia
import SwiftUI

/// In-app call screen: audio or video, network and data pills, banners, controls.
struct CallView: View {
    @Bindable var model: AppModel
    /// One `.sheet(item:)` for both sheets. With two `.sheet` modifiers on this view, the call info sheet never
    /// appeared in the iPhone UI test while the data sheet did.
    @State private var sheet: CallSheet?
    @State private var voiceIsolationOn = CallView.isVoiceIsolationOn
    /// The ended call fades away just before it is taken off the screen.
    @State private var fadingOut = false
    /// Height of the info button's row at the top (button, its padding and the 6 pt above it) plus a gap: content
    /// that starts at the top of the stage must begin below it. Scales with Dynamic Type like the button's icon.
    @ScaledMetric(relativeTo: .title3) private var infoRowClearance: CGFloat = 64
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    private var video: CallVideo { CallVideo.shared }

    var body: some View {
        ZStack {
            if let call = model.activeCall {
                if !call.showsInCallControls {
                    ZStack {
                        CallBackground(isVideo: false)
                        IncomingCallView(call: call, accept: { model.calls.answer(video: call.isVideoCall) },
                                         decline: { model.calls.decline() },
                                         previewSession: video.session, previewVideoOn: call.isPreviewing && video.remoteVideoOn)
                            // Early video: the caller's picture may be shown only while this screen is up.
                            .onAppear { model.setPreviewSurface(visible: true) }
                            .onDisappear { model.setPreviewSurface(visible: false) }
                    }
                } else {
                    // Video shows when either side has it on; `isVideoCall` only says how the call began.
                    let showsVideo = call.isVideoOn || video.remoteVideoOn
                    CallBackground(isVideo: showsVideo)
                    if showsVideo {
                        VideoStageView(remote: video.remoteVideoOn, local: call.isVideoOn && !video.cameraDenied, avatarName: call.contact.displayName, colorKey: call.contact.id,
                                       session: video.session)
                    } else {
                        ScrollView {
                            AudioStage(call: call, modeText: modeText(call), hint: videoHint(call))
                                .padding(.bottom, 260)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    }
                    VStack(spacing: 0) {
                        if let banner = call.banner {
                            CallBannerView(banner: banner)
                                .padding(.top, 8)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        if video.cameraDenied {
                            CallPill { Text("Camera access is off. Turn it on in Settings.").multilineTextAlignment(.center) }
                                .foregroundStyle(.white)
                                .padding(.top, 8)
                                .accessibilityIdentifier("call.cameraoff")
                        }
                        if showsVideo, call.phase == .ringing || call.phase == .connecting {
                            VStack(spacing: 4) {
                                Text(call.contact.displayName).font(.title.weight(.semibold)).lineLimit(2).minimumScaleFactor(0.7)
                                Text(call.statusText).font(.title3)
                            }
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.5), radius: 4)
                            .multilineTextAlignment(.center)
                            .padding(.top, 48)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("call.ringing.title")
                        }
                        if showsVideo, let hint = videoHint(call) {
                            Text(hint.text)
                                .font(.subheadline)
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.5), radius: 4)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                // The info button sits at the top trailing edge in its own layer: start below its row.
                                // The column keeps the controls' 14 pt side insets, so the text wraps inside them.
                                .padding(.top, infoRowClearance)
                                .accessibilityLabel(Text(hint.text))
                                .accessibilityIdentifier("call.videohint")
                        }
                        Spacer()
                        #if DEBUG
                        if model.isSampleData { SimulateMenu(model: model).padding(.bottom, 8) }
                        #endif
                        if showsVoiceIsolationHint { VoiceIsolationHint().padding(.bottom, 8) }
                        CallControlsView(call: call, model: model, showData: { sheet = .data })
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                    .motion(Motion.standard, value: call.banner)
                    // Labelled on the button itself: after the full-screen frame, the element would span the
                    // screen and a tap on its centre would miss the button. The glass sits behind the button, not
                    // in its label: inside the label (iOS 26 glass effect) the tap never reached the button.
                    VStack {
                        HStack {
                            Spacer()
                            Button { sheet = .info } label: {
                                Image(systemName: "info.circle")
                                    .font(.title3)
                                    .padding(10)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .background { Color.clear.glassBackground(in: Circle()).allowsHitTesting(false) }
                            .foregroundStyle(.white)
                            .accessibilityLabel("Call info")
                            .accessibilityIdentifier("call.info")
                        }
                        Spacer()
                    }
                    .padding(.trailing, 14)
                    .padding(.top, 6)
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .opacity(fadingOut ? 0 : 1)
        .task {
            guard model.isSampleData, !model.isUITesting else { return }   // the sample engine needs a clock; the live one has its own
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                model.sampleCalls?.advance(by: 1)
            }
        }
        .onAppear { voiceIsolationOn = Self.isVoiceIsolationOn }
        // Voice Isolation is switched on in Control Center, outside the app: look again when the app comes back.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { voiceIsolationOn = Self.isVoiceIsolationOn }
        }
        .task(id: model.activeCall?.isEnded) {
            if model.activeCall?.isEnded == false { fadingOut = false }
            // UI tests keep the ended call on screen so they can read the final banner.
            guard model.activeCall?.isEnded == true, !model.isUITesting else { return }
            do { try await Task.sleep(for: .milliseconds(1750)) } catch { return }
            if reduceMotion { fadingOut = true } else { withAnimation(Motion.standard) { fadingOut = true } }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            model.dismissEndedCall()
        }
        .sheet(item: $sheet) { which in
            switch which {
            case .data:
                DataModeSheet(model: model)
                    .presentationDetents([.medium, .large])
            case .info:
                CallInfoSheet(model: model)
                    .presentationDetents([.medium])
            }
        }
    }

    /// Standard and Enhanced both gain from Apple's Voice Isolation; only the user can switch it on.
    private var showsVoiceIsolationHint: Bool {
        model.settings.noiseSuppression != .off && !voiceIsolationOn
    }

    private static var isVoiceIsolationOn: Bool { AVCaptureDevice.activeMicrophoneMode == .voiceIsolation }

    /// Why a video call has no video, from this device's own limit (the other side's does not count).
    private func videoHint(_ call: CallState) -> CallVideoHint? {
        let own = DataModePolicy.ceiling(server: model.server, settings: model.settings.call, network: model.network,
                                         inCall: call.inCallPreference)
        return CallVideoHint.hint(for: call, ownCeiling: own, network: model.network)
    }

    /// "Auto · Data saver" when automatic, otherwise the mode in use.
    private func modeText(_ call: CallState) -> String {
        let preference = call.inCallPreference ?? model.settings.call.callDataMode
        return preference == .auto ? "\(ModePreference.auto.title) · \(call.effectiveMode.title)" : call.effectiveMode.title
    }
}

private struct CallBackground: View {
    let isVideo: Bool

    var body: some View {
        Group {
            if isVideo {
                LinearGradient(colors: [Color(red: 0.36, green: 0.29, blue: 0.23), Color(red: 0.18, green: 0.23, blue: 0.31), Color(red: 0.1, green: 0.13, blue: 0.19)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            } else {
                RadialGradient(colors: [Color(red: 0.23, green: 0.29, blue: 0.48), Color(red: 0.11, green: 0.13, blue: 0.25), Color(red: 0.04, green: 0.05, blue: 0.11)],
                               center: .init(x: 0.5, y: 0.2), startRadius: 10, endRadius: 520)
            }
        }
        .ignoresSafeArea()
    }
}

private extension CallVideoHint {
    var text: String {
        switch self {
        case .savingMobileData: String(localized: "Video is off to save mobile data. Tap Video to turn it on.")
        case .savingData: String(localized: "Video is off to save data. Tap Video to turn it on.")
        case .tooSlow: String(localized: "Video paused: the connection is too slow.")
        }
    }
}

/// The line under the contact's name: calling, ringing, connecting, the running time or why the call ended.
private extension CallState {
    var statusText: String {
        switch phase {
        case .connecting: String(localized: "Connecting…")
        case .ringing: peerRinging ? String(localized: "Ringing…") : String(localized: "Calling…")
        case .incoming: isVideoCall ? String(localized: "Incoming video call") : String(localized: "Incoming call")
        case .active, .reconnecting: elapsedText
        case .ended(let reason):
            switch reason {
            case .hungUp: String(localized: "Call ended")
            case .connectionLost: String(localized: "Call ended: connection lost")
            case .declined: String(localized: "Call declined")
            case .missed: String(localized: "No answer")
            case .answeredElsewhere: String(localized: "Answered on another device")
            case .failed: String(localized: "Call failed")
            }
        }
    }
}

/// Ringing call, phone unlocked: only who is calling and the two answers. The caller's live video can later be
/// drawn behind it, so the background stays with the caller of this view.
struct IncomingCallView: View {
    let call: CallState
    let accept: () -> Void
    let decline: () -> Void
    /// Early video: the call's media session and whether the caller's picture is arriving. Without a picture the
    /// screen looks as it always did.
    var previewSession: WebRTCMediaSession?
    var previewVideoOn = false

    var body: some View {
        VStack(spacing: 6) {
            Spacer()
            if !previewVideoOn {
                Avatar(name: call.contact.displayName, colorKey: call.contact.id, size: 140)
                    .background { PulseRings(active: true, size: 140) }
                    .padding(.bottom, 8)
                    .accessibilityHidden(true)
            }
            Text(call.contact.displayName).font(.largeTitle.weight(.semibold)).lineLimit(2).minimumScaleFactor(0.7)
            Text(call.statusText).font(.title3)
                .foregroundStyle(previewVideoOn ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                .accessibilityIdentifier("call.incoming.subtitle")
            Spacer()
            HStack(spacing: 64) {
                answerButton("Decline", "phone.down.fill", tint: .red, id: "call.incoming.decline", action: decline)
                answerButton("Accept", call.isVideoCall ? "video.fill" : "phone.fill", tint: .green,
                             id: "call.incoming.accept", action: accept)
            }
            .padding(.bottom, 40)
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14)
        .background {
            if previewVideoOn { IncomingPreviewBackdrop(session: previewSession).ignoresSafeArea() }
        }
    }

    private func answerButton(_ title: LocalizedStringKey, _ symbol: String, tint: Color, id: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.title)
                    .foregroundStyle(.white)
                    .frame(width: 72, height: 72)
                    .background(tint, in: Circle())
                Text(title).font(.callout).foregroundStyle(.white)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier(id)
    }
}

private struct AudioStage: View {
    let call: CallState
    let modeText: String
    let hint: CallVideoHint?

    /// Rings go out from the photo while the call is ringing or connecting.
    private var pulsing: Bool {
        switch call.phase {
        case .connecting, .ringing, .incoming: true
        default: false
        }
    }

    private var statusText: String { call.statusText }

    /// Spoken form: "04:12" reads badly as digits.
    private var statusAccessibility: String {
        guard case .active = call.phase else { return statusText }
        let seconds = Int(call.elapsed)
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    var body: some View {
        VStack(spacing: 6) {
            Avatar(name: call.contact.displayName, colorKey: call.contact.id, size: 140)
                .background { PulseRings(active: pulsing, size: 140) }
                .padding(.bottom, 8)
                .accessibilityHidden(true)
            Text(call.contact.displayName).font(.largeTitle.weight(.semibold)).lineLimit(2).minimumScaleFactor(0.7)
            Text(statusText)
                .font(.title3.monospacedDigit())
                .foregroundStyle(call.isEnded ? AppColor.danger : Color.secondary)
                .contentTransition(.numericText())
                .motion(Motion.quick, value: statusText)
                .accessibilityLabel(Text(statusAccessibility))
            if let hint {
                Text(hint.text)
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 24)
                    .accessibilityLabel(Text(hint.text))
                    .accessibilityIdentifier("call.videohint")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { pills }
                VStack(spacing: 8) { pills }
            }
            .padding(.top, 14)
            CallPill { Text(call.dataUsedText) }
                .opacity(0.85)
                .accessibilityIdentifier("call.used")
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    @ViewBuilder private var pills: some View {
                CallPill {
                    Label {
                        Text(call.quality.title)
                    } icon: {
                        SignalBars(level: call.quality == .good ? 3 : 1)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Network \(call.quality.title)"))
                .accessibilityIdentifier("call.quality")
                CallPill { Text("● \(modeText)") }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(modeText))
                    .accessibilityIdentifier("call.mode")
    }
}

/// Three rings that grow out of the photo and fade, one after the other. Still under Reduce Motion and UI tests.
private struct PulseRings: View {
    let active: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var out = false

    private var animates: Bool { active && !reduceMotion && !Motion.isUITesting }

    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .stroke(Color.white.opacity(0.5), lineWidth: 2)
                    .frame(width: size, height: size)
                    .scaleEffect(animates && out ? 1.7 : 1)
                    .opacity(animates && !out ? 0.7 : 0)
                    .animation(animates ? Animation.easeOut(duration: 2.1).repeatForever(autoreverses: false).delay(Double(index) * 0.7) : nil, value: out)
            }
        }
        .allowsHitTesting(false)
        .onAppear { if animates { out = true } }
        .onChange(of: animates) { _, now in out = now }
    }
}

/// Opens the system microphone menu; the app cannot switch Voice Isolation on itself.
private struct VoiceIsolationHint: View {
    var body: some View {
        Button {
            AVCaptureDevice.showSystemUserInterface(.microphoneModes)
        } label: {
            Label("Turn on Voice Isolation", systemImage: "waveform.badge.mic")
                .font(.footnote)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .glassBackground(in: Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .accessibilityLabel("Turn on Voice Isolation")
        .accessibilityIdentifier("call.voiceisolation")
    }
}

struct CallPill<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .font(.footnote)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .glassBackground(in: Capsule())
    }
}

private struct SignalBars: View {
    let level: Int

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i < level ? Color.green : Color.white.opacity(0.3))
                    .frame(width: 3, height: CGFloat(4 + i * 3))
            }
        }
    }
}

#if DEBUG
/// Plays network conditions in the sample build.
private struct SimulateMenu: View {
    let model: AppModel

    var body: some View {
        Menu {
            Button("Good") { model.sampleCalls?.simulate(.good) }
            Button("Weak") { model.sampleCalls?.simulate(.weak) }
            Button("Very weak") { model.sampleCalls?.simulate(.veryWeak) }
            Button("Lost") { model.sampleCalls?.simulate(.lost) }
            Button("Advance 10 s") { model.sampleCalls?.advance(by: 10) }
        } label: {
            Label("Simulate", systemImage: "wand.and.stars")
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .glassBackground(in: Capsule())
        }
        .accessibilityIdentifier("call.simulate")
    }
}
#endif

#if os(macOS)
/// The Mac call window.
struct MacCallWindow: View {
    @Bindable var model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if model.activeCall != nil {
                CallView(model: model)
                    .frame(minWidth: 400, idealWidth: 440, minHeight: 640, idealHeight: 720)
            } else {
                ContentUnavailableView("No call", systemImage: "phone")
            }
        }
        .onChange(of: model.activeCall == nil) { _, noCall in
            if noCall { dismissWindow(id: "call") }
        }
        .onDisappear {
            if model.activeCall?.isEnded == false { model.calls.end() }
            model.dismissEndedCall()
        }
    }
}
#endif

/// The sheets the call screen can show.
private enum CallSheet: String, Identifiable {
    case data, info
    var id: String { rawValue }
}
