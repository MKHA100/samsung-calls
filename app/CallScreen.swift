import SwiftUI

/// The main window's content during a call.
struct CallScreen: View {
    @ObservedObject var model: CallModel

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)
            if model.showKeys {
                heading(size: 22)
                Text(model.pressed.isEmpty ? " " : model.pressed).font(.title2.monospacedDigit()).lineLimit(1)
                    .truncationMode(.head).frame(maxWidth: 260).padding(.vertical, 10)
                KeyGrid(keys: ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"], size: 52) { model.press($0) }
            } else {
                Text(initials(model.callTitle)).font(.system(size: 42, weight: .medium)).foregroundStyle(.secondary)
                    .frame(width: 112, height: 112).background(Color.primary.opacity(0.08), in: Circle())
                    .accessibilityHidden(true).padding(.bottom, 18)
                heading(size: 30)
            }
            if model.micDenied {
                Text("Microphone access is off. Callers won't hear you.").font(.callout).foregroundStyle(.red).padding(.top, 10)
            }
            Spacer(minLength: 12)
            HStack(alignment: .top, spacing: 26) { buttons }.padding(.bottom, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Call")
    }

    private func heading(size: CGFloat) -> some View {
        VStack(spacing: 4) {
            Text(model.callTitle).font(.system(size: size, weight: .semibold)).lineLimit(1).padding(.horizontal, 24)
            if !model.name.isEmpty, !model.number.isEmpty {
                Text(model.number).foregroundStyle(.secondary)
            }
            CallStatus(model: model).font(.title3).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var buttons: some View {
        switch model.phase {
        case .ringing:
            RoundButton("Decline", "phone.down.fill", .red) { model.hangUp() }
            RoundButton("Answer", "phone.fill", .green) { model.answer() }
        case .active(onMac: true):
            RoundButton(model.muted ? "Unmute" : "Mute", model.muted ? "mic.slash.fill" : "mic.fill") { model.setMuted(!model.muted) }
            RoundButton(model.showKeys ? "Hide" : "Keypad", "circle.grid.3x3.fill") { model.showKeys.toggle() }
            RoundButton("Phone", "iphone") { model.moveToPhone() }
            RoundButton("End", "phone.down.fill", .red) { model.hangUp() }
        case .active(onMac: false):
            RoundButton("Use Mac", "laptopcomputer") { model.moveToMac() }
            RoundButton("End", "phone.down.fill", .red) { model.hangUp() }
        default:
            RoundButton("End", "phone.down.fill", .red) { model.hangUp() }
        }
    }
}

struct RoundButton: View {
    let title: String
    let icon: String
    let color: Color?
    let action: () -> Void

    init(_ title: String, _ icon: String, _ color: Color? = nil, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.color = color
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon).font(.title2).foregroundStyle(color == nil ? Color.primary : Color.white)
                    .frame(width: 62, height: 62).background(color ?? Color.primary.opacity(0.12), in: Circle())
                Text(title).font(.callout)
            }
            .frame(minWidth: 66)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
