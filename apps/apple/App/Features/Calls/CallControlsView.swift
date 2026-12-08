import AppCore
import SwiftUI

/// Speaker (Flip on video), Mute, Video, Data, End.
struct CallControlsView: View {
    let call: CallState
    let model: AppModel
    let showData: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 0) {
                firstRow
                control("End", "phone.down.fill", tint: AppColor.danger, id: "call.ctrl.end") { model.calls.end() }
            }
            Button(action: showData) {
                Label("Data", systemImage: "circle.lefthalf.filled")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .glassBackground(in: Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .accessibilityLabel("Data")
            .accessibilityIdentifier("call.ctrl.data")
        }
        .padding(.vertical, 8)
        .frame(maxWidth: 420)
        .tickWhen(call.phase == .active, .success)
        .tickWhen(call.isEnded)
    }

    @ViewBuilder private var firstRow: some View {
        if call.isVideoOn && CallVideo.shared.canFlip {
            control("Flip", "arrow.triangle.2.circlepath.camera", id: "call.ctrl.flip") { CallVideo.shared.flip() }
        } else {
            control("Speaker", "speaker.wave.2.fill", isOn: call.isSpeakerOn, id: "call.ctrl.speaker") {
                model.calls.setSpeaker(!call.isSpeakerOn)
            }
        }
        control(call.isMuted ? "Unmute" : "Mute", call.isMuted ? "mic.slash.fill" : "mic.fill", isOn: call.isMuted, id: "call.ctrl.mute") {
            model.calls.setMuted(!call.isMuted)
        }
        control("Video", call.isVideoOn ? "video.fill" : "video.slash.fill", isOn: call.isVideoOn, id: "call.ctrl.video") {
            model.calls.setVideo(!call.isVideoWanted)
        }
    }

    private func control(_ title: LocalizedStringKey, _ symbol: String, isOn: Bool = false, tint: Color? = nil,
                         id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.title2)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(tint ?? (isOn ? Color.white : Color.white.opacity(0.18))))
                    .foregroundStyle(isOn && tint == nil ? Color.black : Color.white)
                    .motion(Motion.quick, value: symbol)
                    .motion(Motion.quick, value: isOn)
                Text(title).font(.caption2).foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(PressScaleStyle())
        .tickOnChange(of: isOn)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(isOn && tint == nil ? "On" : ""))
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}
