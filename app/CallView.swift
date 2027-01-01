import SwiftUI

struct CallView: View {
    @ObservedObject var model: CallModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "phone.fill")
                    .font(.title2)
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(Color.green, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.callTitle).font(.headline).lineLimit(1)
                    if !model.name.isEmpty, !model.number.isEmpty {
                        Text(model.number).font(.caption).foregroundStyle(.secondary)
                    }
                    CallStatus(model: model).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if model.micDenied {
                Text("Microphone access is off. Callers won't hear you.").font(.caption).foregroundStyle(.red)
            }
            if model.showKeys {
                Text(model.pressed.isEmpty ? " " : model.pressed).font(.title3.monospacedDigit()).lineLimit(1)
                    .truncationMode(.head).frame(maxWidth: .infinity)
                KeyGrid(keys: ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"], size: 48) { model.press($0) }
                    .frame(maxWidth: .infinity)
            }
            HStack(spacing: 8) { buttons }
        }
        .padding(16)
        .frame(width: 320)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(0.12)))
    }

    @ViewBuilder private var buttons: some View {
        switch model.phase {
        case .ringing:
            CallButton("Decline", "phone.down.fill", .red) { model.hangUp() }
            CallButton("Answer", "phone.fill", .green) { model.answer() }
        case .active(let onMac):
            if onMac {
                CallButton(model.muted ? "Unmute" : "Mute", model.muted ? "mic.slash.fill" : "mic.fill", .gray, stacked: true) {
                    model.setMuted(!model.muted)
                }
                CallButton("Keypad", "circle.grid.3x3.fill", .gray, stacked: true) { model.showKeys.toggle() }
                CallButton("Phone", "iphone", .gray, stacked: true) { model.moveToPhone() }
                CallButton("End", "phone.down.fill", .red, stacked: true) { model.hangUp() }
            } else {
                CallButton("Use Mac", "laptopcomputer", .gray) { model.moveToMac() }
                CallButton("End", "phone.down.fill", .red) { model.hangUp() }
            }
        default:
            CallButton("End", "phone.down.fill", .red) { model.hangUp() }
        }
    }
}

struct CallStatus: View {
    @ObservedObject var model: CallModel

    var body: some View {
        switch model.phase {
        case .ringing: Text("Incoming call")
        case .answering: Text("Answering…")
        case .dialing: Text("Calling…")
        case .active(let onMac):
            HStack(spacing: 4) {
                Text(onMac ? "On this Mac" : "On your phone")
                Text(model.startedAt, style: .timer).monospacedDigit()
            }
        default: Text("")
        }
    }
}

struct CallButton: View {
    let title: String
    let icon: String
    let color: Color
    let stacked: Bool
    let action: () -> Void

    init(_ title: String, _ icon: String, _ color: Color, stacked: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.color = color
        self.stacked = stacked
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Group {
                if stacked {
                    VStack(spacing: 4) {
                        Image(systemName: icon).font(.body.weight(.semibold)).frame(height: 18)
                        Text(title).font(.caption.weight(.medium))
                    }
                } else {
                    Label(title, systemImage: icon).font(.callout.weight(.semibold))
                }
            }
            .lineLimit(1)
            .foregroundStyle(color == .gray ? Color.primary : Color.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(color == .gray ? Color.primary.opacity(0.12) : color, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
    }
}

/// Round telephone keys, three to a row. An empty string leaves a gap.
struct KeyGrid: View {
    let keys: [String]
    let size: CGFloat
    let action: (String) -> Void

    var body: some View {
        VStack(spacing: size / 5) {
            ForEach(Array(stride(from: 0, to: keys.count, by: 3)), id: \.self) { start in
                HStack(spacing: size / 3) {
                    ForEach(start..<start + 3, id: \.self) { index in
                        if keys[index].isEmpty {
                            Color.clear.frame(width: size, height: size)
                        } else {
                            Button { action(keys[index]) } label: {
                                Text(keys[index]).font(.system(size: size * 0.42)).frame(width: size, height: size)
                                    .background(Color.primary.opacity(0.1), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }
}
