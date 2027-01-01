import SwiftUI

struct PhoneWindow: View {
    @ObservedObject var model: CallModel
    @State private var search = ""

    var body: some View {
        Group {
            if model.callInWindow, model.phase.inCall {
                CallScreen(model: model)
            } else {
                browser
            }
        }
        .frame(minWidth: 560, minHeight: 500)
    }

    private var browser: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.section }, set: { if let section = $0 { model.section = section } })) {
                ForEach(CallModel.Section.allCases, id: \.self) { section in
                    Label(section.rawValue, systemImage: icon(section)).tag(section)
                }
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 220)
            .safeAreaInset(edge: .bottom) { connection }
        } detail: {
            switch model.section {
            case .recents: RecentsView(model: model, search: search).searchable(text: $search, prompt: "Name or number")
            case .contacts: ContactsView(model: model, search: search).searchable(text: $search, prompt: "Name or number")
            case .keypad: KeypadView(model: model)
            }
        }
        .navigationTitle(model.section.rawValue)
    }

    private func icon(_ section: CallModel.Section) -> String {
        switch section {
        case .recents: "clock"
        case .contacts: "person.crop.circle"
        case .keypad: "circle.grid.3x3"
        }
    }

    private var connection: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if case .disconnected(let reason) = model.phase {
                Circle().fill(.orange).frame(width: 7, height: 7)
                Text(reason).lineLimit(3)
            } else {
                Circle().fill(.green).frame(width: 7, height: 7)
                Text(model.isPrivate ? "Private link" : "Phone connected")
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(12)
    }
}

struct RecentsView: View {
    @ObservedObject var model: CallModel
    let search: String
    @State private var missedOnly = false

    private var calls: [CallModel.Recent] {
        model.recents.filter { call in
            (!missedOnly || call.missed) && (search.isEmpty
                || model.displayName(call).localizedCaseInsensitiveContains(search) || call.number.contains(search))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Show", selection: $missedOnly) {
                Text("All").tag(false)
                Text("Missed").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)
            .padding(.vertical, 10)
            List {
                ForEach(days, id: \.day) { group in
                    Section(title(group.day)) {
                        ForEach(group.calls) { call in row(call) }
                    }
                }
            }
            .overlay {
                if calls.isEmpty {
                    Text(model.loadingRecents ? "Loading calls…" : missedOnly ? "No missed calls" : "No calls to show").foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Calls grouped by day, newest first.
    private var days: [(day: Date, calls: [CallModel.Recent])] {
        Dictionary(grouping: calls) { Calendar.current.startOfDay(for: $0.date) }
            .sorted { $0.key > $1.key }
            .map { (day: $0.key, calls: $0.value.sorted { $0.date > $1.date }) }
    }

    private func row(_ call: CallModel.Recent) -> some View {
        PersonRow(model: model, title: model.displayName(call), number: call.number, titleColor: call.missed ? .red : .primary) {
            Image(systemName: icon(call)).foregroundStyle(.secondary).accessibilityLabel(label(call))
            Text(detail(call))
        } trailing: {
            Text(call.date.formatted(date: .omitted, time: .shortened))
        }
    }

    private func icon(_ call: CallModel.Recent) -> String {
        switch call.type {
        case 2: "phone.arrow.up.right"
        case 5, 6: "phone.down"
        default: "phone.arrow.down.left"
        }
    }

    private func label(_ call: CallModel.Recent) -> String {
        switch call.type {
        case 1: "Incoming"
        case 2: "Outgoing"
        case 3: "Missed"
        case 5: "Declined"
        case 6: "Blocked"
        default: "Call"
        }
    }

    private func detail(_ call: CallModel.Recent) -> String {
        guard call.seconds > 0 else { return label(call) }
        let length = Duration.seconds(call.seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
        return "\(label(call)), \(length)"
    }

    private func title(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        let age = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: Date())).day ?? 0
        if (0..<7).contains(age) { return day.formatted(.dateTime.weekday(.wide)) }
        if calendar.isDate(day, equalTo: Date(), toGranularity: .year) { return day.formatted(.dateTime.weekday(.wide).day().month(.wide)) }
        return day.formatted(.dateTime.day().month(.wide).year())
    }
}

struct ContactsView: View {
    @ObservedObject var model: CallModel
    let search: String

    var body: some View {
        let groups = groups
        ScrollViewReader { scroller in
            HStack(spacing: 0) {
                List {
                    ForEach(groups, id: \.letter) { group in
                        Section(group.letter) {
                            ForEach(group.contacts, id: \.self) { contact in
                                PersonRow(model: model, title: contact.name, number: contact.number, titleColor: .primary) {
                                    Text(contact.number)
                                } trailing: {
                                    EmptyView()
                                }
                            }
                        }
                        .id(group.letter)
                    }
                }
                if groups.count > 1 {
                    VStack(spacing: 0) {
                        ForEach(groups, id: \.letter) { group in
                            Button { scroller.scrollTo(group.contacts[0], anchor: .top) } label: {
                                Text(group.letter).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                                    .frame(width: 22).frame(maxHeight: 18).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Jump to \(group.letter)")
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
        .overlay {
            if groups.isEmpty {
                Text(model.loadingContacts ? "Loading contacts…" : "No contacts to show").foregroundStyle(.secondary)
            }
        }
    }

    /// Contacts grouped by first letter, with names that start with a number or symbol last under "#".
    private var groups: [(letter: String, contacts: [CallModel.Contact])] {
        Dictionary(grouping: model.matches(search)) { contact -> String in
            let name = contact.name.trimmingCharacters(in: .whitespaces).folding(options: .diacriticInsensitive, locale: .current)
            guard let first = name.first, first.isLetter else { return "#" }
            return first.uppercased()
        }
        .sorted { a, b in
            if (a.key == "#") != (b.key == "#") { return b.key == "#" }
            return a.key.localizedCompare(b.key) == .orderedAscending
        }
        .map { (letter: $0.key, contacts: $0.value) }
    }
}

struct PersonRow<Detail: View, Trailing: View>: View {
    @ObservedObject var model: CallModel
    let title: String
    let number: String
    let titleColor: Color
    @ViewBuilder let detail: Detail
    @ViewBuilder let trailing: Trailing

    var body: some View {
        let callable = CallModel.dialable(number)
        HStack(spacing: 10) {
            Text(initials(title)).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                .frame(width: 34, height: 34).background(Color.primary.opacity(0.08), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(titleColor).lineLimit(1)
                HStack(spacing: 4) { detail }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            trailing.font(.callout).foregroundStyle(.secondary)
            Button {
                if let callable { model.call(.init(name: title == number ? "" : title, number: callable)) }
            } label: {
                Image(systemName: "phone.fill").foregroundStyle(callable != nil && model.phase == .ready ? Color.green : Color.secondary)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(callable == nil || model.phase != .ready)
            .help("Call \(title)")
            .accessibilityLabel("Call \(title)")
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button("Copy Number") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(number, forType: .string)
            }
        }
    }
}

func initials(_ name: String) -> String {
    let letters = name.split(separator: " ").prefix(2).compactMap(\.first).filter(\.isLetter)
    return letters.isEmpty ? "#" : String(letters).uppercased()
}

struct KeypadView: View {
    @ObservedObject var model: CallModel
    @FocusState private var focused: Bool

    var body: some View {
        let number = CallModel.dialable(model.dialText)
        VStack(spacing: 14) {
            VStack(spacing: 2) {
                TextField("Enter a number", text: $model.dialText)
                    .textFieldStyle(.plain).font(.system(size: 28)).multilineTextAlignment(.center)
                    .focused($focused).onSubmit(call)
                Text(model.name(for: model.dialText) ?? " ").font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: 320)
            KeyGrid(keys: ["1", "2", "3", "4", "5", "6", "7", "8", "9", "+", "0", ""], size: 60) { model.dialText += $0 }
            HStack(spacing: 20) {
                Color.clear.frame(width: 60, height: 60)
                Button(action: call) {
                    Image(systemName: "phone.fill").font(.title2).foregroundStyle(.white)
                        .frame(width: 60, height: 60)
                        .background(Color.green.opacity(number != nil && model.phase == .ready ? 1 : 0.35), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(number == nil || model.phase != .ready)
                .accessibilityLabel("Call")
                Button { model.dialText = String(model.dialText.dropLast()) } label: {
                    Image(systemName: "delete.left").font(.title2).frame(width: 60, height: 60).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(model.dialText.isEmpty ? 0 : 1)
                .disabled(model.dialText.isEmpty)
                .accessibilityLabel("Delete")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focused = true }
    }

    private func call() {
        guard model.phase == .ready, let number = CallModel.dialable(model.dialText) else { return }
        model.call(.init(name: model.name(for: number) ?? "", number: number))
        model.dialText = ""
    }
}
