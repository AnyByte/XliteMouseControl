import Cocoa
import SwiftUI
import Combine

// MARK: - Settings window views

/// Liquid Glass panel on macOS 26+, a regular material on older systems.
struct PanelBackground: ViewModifier {
    var radius: CGFloat = 20
    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

/// Glass button (prominent = tinted) or its bordered fallback.
struct GlassButton: ViewModifier {
    var prominent = false
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            if prominent { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
        }
    }
}

struct Card<Content: View>: View {
    let title: String
    var trailing: AnyView? = nil
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if let trailing { trailing }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .modifier(PanelBackground())
    }
}

/// Label on the left, control on the right.
struct Row<Content: View>: View {
    let label: String
    var detail: String? = nil
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(label).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                if let detail { Text(detail).font(.caption).foregroundColor(.secondary) }
            }
            Spacer(minLength: 12)
            content
        }
        .frame(minHeight: 26)
    }
}

/// Calm blue/indigo/teal wash behind the glass (the icon's blue): a 3x3 mesh gradient on macOS 15+,
/// a linear gradient before; deep and desaturated in dark mode, pastel in light mode.
struct WindowBackground: View {
    @Environment(\.colorScheme) private var scheme

    private var palette: [Color] {
        let rows: [[Double]] = scheme == .dark
            ? [[0.05, 0.10, 0.22], [0.08, 0.15, 0.33], [0.12, 0.11, 0.31],
               [0.06, 0.14, 0.30], [0.10, 0.23, 0.41], [0.15, 0.17, 0.39],
               [0.04, 0.12, 0.23], [0.06, 0.21, 0.33], [0.10, 0.15, 0.29]]
            : [[0.80, 0.89, 1.00], [0.76, 0.86, 1.00], [0.85, 0.84, 1.00],
               [0.78, 0.90, 1.00], [0.70, 0.86, 0.98], [0.81, 0.83, 0.98],
               [0.83, 0.93, 0.99], [0.74, 0.92, 0.96], [0.82, 0.87, 0.99]]
        return rows.map { Color(red: $0[0], green: $0[1], blue: $0[2]) }
    }

    var body: some View {
        ZStack {
            gradient
            // Two large blurred blobs give the glass something to refract.
            GeometryReader { g in
                Circle().fill(scheme == .dark ? Color.teal.opacity(0.22) : Color.cyan.opacity(0.30))
                    .frame(width: g.size.width * 0.45).blur(radius: 90)
                    .position(x: g.size.width * 0.82, y: g.size.height * 0.88)
                Circle().fill(scheme == .dark ? Color.indigo.opacity(0.30) : Color.purple.opacity(0.16))
                    .frame(width: g.size.width * 0.40).blur(radius: 90)
                    .position(x: g.size.width * 0.12, y: g.size.height * 0.10)
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder private var gradient: some View {
        if #available(macOS 15, *) {
            Rectangle().fill(MeshGradient(width: 3, height: 3,
                points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.55, 0.45], [1, 0.5], [0, 1], [0.5, 1], [1, 1]],
                colors: palette))
        } else {
            LinearGradient(colors: [palette[0], palette[4], palette[8]], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

/// The "i" next to an untested mouse's notice: the full explanation in a popover.
struct UntestedInfoButton: View {
    @State private var shown = false
    var body: some View {
        Button { shown.toggle() } label: { Image(systemName: "info.circle") }
            .buttonStyle(.borderless)
            .help(L("Подробнее", "Details"))
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Fusion использует те же команды, но изменение всё равно может пойти не так. Приложение сначала сохранит текущие настройки, и их можно будет вернуть кнопкой \"Вернуть сохранённые настройки\".",
                           "Fusion uses the same commands, but a change could still go wrong. The app saves your current settings first, so you can restore them with \"Restore saved settings\"."))
                    Text(L("Работает? Отправьте диагностику из окна \"О программе\".", "Works for you? Send diagnostics from the About window."))
                        .foregroundColor(.secondary)
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 320, alignment: .leading)
                .padding(16)
            }
    }
}

struct SettingsView: View {
    @ObservedObject var m: SettingsModel
    @State private var showMacros = CommandLine.arguments.contains("--macros-sheet")   // test aid: open the sheet at launch

    private let buttonRows: [(id: UInt8, ru: String, en: String)] = [
        (0x03, "Нажатие колеса", "Wheel click"), (0x04, "Боковая задняя", "Side rear"),
        (0x05, "Боковая передняя", "Side front"),
        (0x06, "Правая боковая задняя", "Right side rear"), (0x07, "Правая боковая передняя", "Right side front"),
        (0x0B, "Кнопка DPI", "DPI button"),
    ]

    var body: some View {
        ZStack {
            WindowBackground()
            content
        }
        .frame(minWidth: 1000, idealWidth: 1020, minHeight: 420, idealHeight: 600)
        .sheet(isPresented: $showMacros) {
            // The shortcut recorder's app-wide key monitor would take the sheet's typing: stop it first.
            MacrosSheet(m: m, close: { showMacros = false }).onAppear { m.stopRecording() }
        }
    }

    private var content: some View {
        GeometryReader { g in
        ScrollView(.vertical) {
            VStack(spacing: 16) {
                topBar
                if let e = m.error { banner(e) }
                if m.loadedOK, let l = m.link, m.viewOnly {
                    if let model = l.model {
                        infoBanner(L("\(model.name) ещё не проверялась с этим приложением: настройки только для просмотра.",
                                     "\(model.name) hasn't been tested with this app yet: settings are view-only."),
                                   button: (L("Понимаю риски, разрешить изменения", "I understand the risks, allow changes"), { m.allowUntested = true }),
                                   details: true)
                    } else {
                        infoBanner(L("Модель мыши не распознана, настройки только для просмотра", "Unknown mouse model, settings are view-only"))
                    }
                }
                if let n = m.notice { infoBanner(n) }
                if m.loadedOK, let s = m.current {
                    HStack(alignment: .top, spacing: 16) {
                        buttonsCard(s).frame(minWidth: 330, maxWidth: .infinity)
                        dpiCard(s).frame(width: 258)
                        globalCard.frame(width: 258)
                    }
                    .disabled(!m.canWrite)
                    ledStrip(s).disabled(!m.canWrite)
                } else if m.loading {
                    ProgressView().padding(40)
                }
            }
            .padding(20)
            .background(GeometryReader { p in Color.clear.preference(key: ContentHeightKey.self, value: p.size.height) })
            .frame(minHeight: g.size.height)
        }
        .onPreferenceChange(ContentHeightKey.self) { h in m.overflow = max(0, h - g.size.height) }
        }
    }

    // MARK: Top bar: mouse, profile chips

    private var topBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(m.battery?.name ?? m.mouseName ?? "Pulsar").font(.title3.weight(.semibold))
                HStack(spacing: 14) {
                    if let b = m.battery {
                        if let pct = b.percent {
                            Label("\(pct) %" + (b.charging ? " · " + L("заряжается", "charging") : ""),
                                  systemImage: b.charging ? "bolt.fill" : "battery.100")
                        }
                    }
                    if !m.connection.isEmpty { Label(m.connection, systemImage: m.battery?.wired == true ? "cable.connector" : "dot.radiowaves.left.and.right") }
                }
                .font(.callout).foregroundColor(.secondary)
                if m.link?.model?.tested == false && !m.viewOnly {   // consent given: the banner is gone, the hint stays small
                    HStack(spacing: 4) {
                        Text(L("Непроверенная мышь: диагностика в окне \"О программе\"", "Untested mouse: send diagnostics from About"))
                            .font(.caption).foregroundColor(.secondary)
                        UntestedInfoButton()
                    }
                }
            }
            if m.loading { ProgressView().controlSize(.small) }
            Spacer(minLength: 16)
            if m.active != 0 && m.selected != m.active {
                Button(L("Сделать активным", "Make active")) { m.makeActive() }
                    .modifier(GlassButton(prominent: true))
                    .disabled(!m.canWrite)
            }
            if m.link?.model?.tested == false && m.hasSnapshot {
                Button(L("Вернуть сохранённые настройки", "Restore saved settings")) {
                    m.notice = nil
                    m.restore { failed, err in
                        if let err { m.notice = err.text }
                        else if let f = failed, !f.isEmpty { m.notice = L("Не вернулось: ", "Still differs: ") + f.joined(separator: ", ") }
                        else { m.notice = L("Настройки восстановлены", "Settings restored") }
                    }
                }
                .modifier(GlassButton())
                .disabled(!m.canWrite)
            }
            Button { m.stopRecording(); showMacros = true } label: { Label(L("Макросы…", "Macros…"), systemImage: "list.bullet.rectangle") }
                .modifier(GlassButton())
                .disabled(m.loadedOK == false)
            Text(L("Профиль", "Profile")).foregroundColor(.secondary)
            chipRow
        }
    }

    @ViewBuilder private var chipRow: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 8) { chipButtons }
        } else {
            chipButtons
        }
    }

    private var chipButtons: some View {
        HStack(spacing: 6) {
            ForEach(1...max(1, m.globals.profileCount), id: \.self) { i in
                let n = UInt8(i)
                Button { m.select(n) } label: {
                    HStack(spacing: 5) {
                        Text("\(i)").font(.body.weight(.medium)).monospacedDigit()
                        if n == m.active {
                            Image(systemName: "circle.fill").font(.system(size: 6)).foregroundColor(m.selected == n ? .white : .green)
                        }
                    }
                    .frame(minWidth: 22)
                }
                .modifier(GlassButton(prominent: n == m.selected))
                .help(n == m.active ? L("Активный профиль", "Active profile") : L("Профиль", "Profile") + " \(i)")
            }
        }
    }

    /// A remark in the banner's look, with no Retry: the mouse answered, the window is just view-only.
    private func infoBanner(_ text: String, button: (title: String, action: () -> Void)? = nil, details: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundColor(.yellow)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            if details { UntestedInfoButton() }
            Spacer()
            if let button { Button(button.title, action: button.action).modifier(GlassButton()) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PanelBackground(radius: 16))
    }

    private func banner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(L("Повторить", "Retry")) { m.error = nil; m.reload(keepSelected: true) }.modifier(GlassButton())
            // Nothing loaded yet: closing the banner would leave an empty window with no way to retry.
            if m.loadedOK { Button { m.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PanelBackground(radius: 16))
    }

    // MARK: Buttons

    private func buttonsCard(_ s: Settings) -> some View {
        Card(title: L("Кнопки", "Buttons")) {
            VStack(spacing: 8) {
                ForEach(Array([(UInt8(1), L("Левая кнопка", "Left button")), (2, L("Правая кнопка", "Right button"))].enumerated()), id: \.offset) { _, r in
                    Row(label: r.1) {
                        Label(L("Не меняется", "Fixed"), systemImage: "lock.fill").font(.callout).foregroundColor(.secondary)
                    }
                    if r.0 == 1 { Divider() }
                }
                ForEach(Array(buttonRows.filter { (m.link?.buttonIDs ?? [0x01, 0x02, 0x03, 0x04, 0x05, 0x0B]).contains($0.id) }.enumerated()), id: \.offset) { _, r in
                    Divider()
                    buttonRow(r.id, L(r.ru, r.en), s.buttons[r.id] ?? ButtonBinding(type: 0, a1: 0, a2: 0))
                }
            }
        }
    }

    private func buttonRow(_ id: UInt8, _ name: String, _ b: ButtonBinding) -> some View {
        let macroNames = Dictionary(m.macros.map { ($0.id, m.macroLabel($0)) }, uniquingKeysWith: { a, _ in a })
        let runID = m.pendingRun[id]
        let sel = m.pendingKey.contains(id) ? "key" : runID.map { "runN:\($0)" } ?? actionID(b)
        let isMacro = sel.hasPrefix("macro:")
        // A list whose re-read failed may name a macro that is gone; during a save or delete a pick would be queued
        // behind it and could bind an id it moves or deletes.
        let listed = m.macrosLoaded && !m.macroBusy ? m.macros : []
        return VStack(spacing: 6) {
            Row(label: name) {
                Picker("", selection: Binding(get: { sel }, set: { m.chooseAction(id, $0) })) {
                    ForEach(Array(buttonActionGroups.enumerated()), id: \.offset) { gi, group in
                        if gi > 0 { Divider() }
                        ForEach(group, id: \.id) { Text($0.title).tag($0.id) }
                    }
                    Divider()
                    Text(L("Клавиша или сочетание", "Keyboard shortcut")).tag("key")
                    if !listed.isEmpty {
                        Divider()
                        ForEach(listed, id: \.id) { mac in
                            Text("\(m.macroLabel(mac)) — " + macroModeText(5)).tag(macroTag(5, Int(mac.id)))
                            Text("\(m.macroLabel(mac)) — " + macroModeText(6)).tag(macroTag(6, Int(mac.id)))
                            Text("\(m.macroLabel(mac)) — " + L("запуск N раз…", "run N times…")).tag("runN:\(mac.id)")
                        }
                    }
                    // A binding to a macro that is not in the list above (deleted, unread) or a count of its own.
                    if isMacro && !(listed.contains { macroTag(5, Int($0.id)) == sel || macroTag(6, Int($0.id)) == sel }) {
                        Text(macroText(b, names: macroNames)).tag(sel)
                    }
                    // A "run N times" still waiting for Assign while the list is not shown: the picker needs its tag.
                    if let rid = runID, sel == "runN:\(rid)", !listed.contains(where: { $0.id == rid }) {
                        Text((macroNames[rid] ?? L("Макрос", "Macro") + " \(rid)") + " — " + L("запуск N раз…", "run N times…")).tag(sel)
                    }
                    if sel == "custom" { Text(customText(b)).tag("custom") }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            if sel == "key" {
                HStack(spacing: 10) {
                    Spacer()
                    Text(m.recording == id ? L("Нажми сочетание…", "Press a shortcut…")
                         : (b.type == 2 && !m.pendingKey.contains(id) ? shortcutText(b) : L("Не задано", "Not set")))
                        .font(.system(.body, design: .rounded).weight(.medium))
                        .foregroundColor(m.recording == id || m.pendingKey.contains(id) ? .secondary : .primary)
                    Button(m.recording == id ? L("Отмена", "Cancel") : L("Записать…", "Record…")) { m.toggleRecording(id) }
                        .modifier(GlassButton(prominent: m.recording == id))
                }
            }
            if let mid = runID ?? (b.type == 4 && isMacro ? UInt16(b.a1) | UInt16(b.a2) << 8 : nil) {
                let count = Binding(get: { m.runCount[id] ?? max(Int(b.a3), 1) }, set: { m.runCount[id] = min(max($0, 1), 255) })
                HStack(spacing: 10) {
                    Spacer()
                    Text(L("Раз за нажатие", "Times per press"))
                    Text("\(count.wrappedValue)").monospacedDigit().frame(minWidth: 28, alignment: .trailing)
                    Stepper("", value: count, in: 1...255).labelsHidden()
                    Button(L("Назначить", "Assign")) { m.chooseAction(id, macroTag(4, Int(mid), count: count.wrappedValue)) }
                        .modifier(GlassButton(prominent: runID != nil))
                        .disabled(m.macroBusy)   // a save or delete may move or remove this id
                }
            }
        }
    }

    // MARK: DPI, lift-off, LED

    private func dpiCard(_ s: Settings) -> some View {
        let steps = s.steps
        return Card(title: L("Ступени DPI", "DPI steps")) {
            VStack(spacing: 8) {
                ForEach(Array(steps.enumerated()), id: \.offset) { i, v in
                    HStack(spacing: 8) {
                        Button { endTextEditing(); m.setSteps(m.current?.steps ?? steps, active: i + 1) } label: {
                            Image(systemName: s.activeStage == i + 1 ? "largecircle.fill.circle" : "circle").font(.title3)
                        }
                        .buttonStyle(.borderless)
                        .foregroundColor(s.activeStage == i + 1 ? .accentColor : .secondary)
                        .help(L("Сделать ступень активной", "Make this step active"))
                        Text("\(L("Ступень", "Step")) \(i + 1)").lineLimit(1).fixedSize()
                        Spacer(minLength: 4)
                        // Rows are keyed by position: a value committed after the table or the profile changed would land
                        // in another step or profile, so it is dropped (the actions above end editing first).
                        // The setter runs on every keystroke: the write waits for a pause in typing (each keystroke
                        // replaces it), Return sends it at once, and the step actions send the table with it right away.
                        TextField("", value: Binding(get: { v }, set: { if m.selected == s.profile && m.current?.steps == steps { setStep(steps, i, $0, delay: 1.5) } }),
                                  format: .number.grouping(.never))
                            .onSubmit { m.flushPending() }
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                            .textFieldStyle(.roundedBorder)
                        Stepper("", value: Binding(get: { v }, set: { setStep(steps, i, $0, delay: 0.5) }),
                                in: dpiMin...m.dpiMax, step: 100)
                            .labelsHidden()
                        Button { m.removeStep(i, of: steps.count) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .disabled(steps.count <= 1)
                            .help(L("Убрать ступень", "Remove step"))
                    }
                    if i < steps.count - 1 { Divider() }
                }
                if steps.count < 6 {
                    HStack {
                        Button { m.addStep() } label: { Label(L("Добавить ступень", "Add step"), systemImage: "plus") }
                            .modifier(GlassButton())
                        Spacer()
                    }
                    .padding(.top, 2)
                }
                Divider()
                Row(label: L("Высота отрыва", "Lift-off distance")) {
                    Picker("", selection: m.profileValue(\.lodTenths, 10, key: "lod", { Change.lod($0) })) {
                        ForEach(m.liftOffOptions(current: s.lodTenths), id: \.self) { Text(fmtLOD($0)).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
            }
        }
    }

    private func setStep(_ steps: [Int], _ i: Int, _ raw: Int, delay: TimeInterval) {
        var v = steps
        v[i] = clampDPI(raw, max: m.dpiMax, step: m.dpiStep)   // clamped first: no overflow
        guard v != steps else { return }   // the field also hands back the shown value (on focus, editing end): no write
        m.setSteps(v, active: nil, delay: delay)
    }

    private func ledStrip(_ s: Settings) -> some View {
        let names = [L("Выкл.", "Off"), L("Горит", "Steady"), L("Дышит", "Breathing")]
        let effect = m.profileValue(\.ledEffect, 0, key: "led", { Change.ledEffect($0) })
        let brightness = Binding<Double>(
            get: { Double(s.ledBrightness) / 255 * 100 },
            set: { pct in
                let raw = UInt8(min(max((pct * 2.55).rounded(), 1), 255))
                m.profileValue(\.ledBrightness, 0, key: "bright", delay: 0.4, { Change.ledBrightness($0) }).wrappedValue = raw
            })
        return HStack(spacing: 18) {
            Text(L("Подсветка", "LED")).font(.headline)
            Picker("", selection: effect) {
                ForEach(0..<3, id: \.self) { Text(names[$0]).tag(UInt8($0)) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
            if s.ledEffect != 0 {
                Text(L("Яркость", "Brightness"))
                Slider(value: brightness, in: 0...100).frame(minWidth: 120)
                Text("\(Int(brightness.wrappedValue.rounded())) %").monospacedDigit().frame(width: 44, alignment: .trailing)
            }
            Spacer(minLength: 12)
            if m.link?.hasBattery ?? true {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(L("Цвет по заряду", "Colour shows charge"))
                    Text(L("Для активного профиля", "For the active profile")).font(.caption).foregroundColor(.secondary)
                }
                Toggle("", isOn: Binding(get: { m.colorByCharge }, set: { m.setColorByCharge($0) }))
                    .labelsHidden().toggleStyle(.switch)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PanelBackground())
    }

    // MARK: All profiles

    private var globalCard: some View {
        let g = m.globals
        func menuList(_ base: [Int], _ cur: Int) -> [Int] { base.contains(cur) ? base : (base + [cur]).sorted() }
        return Card(title: L("Все профили", "All profiles")) {
            VStack(spacing: 8) {
                Row(label: L("Частота опроса", "Polling rate")) {
                    Picker("", selection: m.globalValue(\.polling, key: "polling", { Change.polling($0) })) {
                        ForEach(m.link.map { pollingChoices($0, current: g.polling) } ?? pollingRates(for: nil).map { $0.code }, id: \.self) { Text(fmtPolling($0)).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                Divider()
                if m.link?.dongle == .k8LED, let led = g.dongleLED {
                    Row(label: L("Индикатор донгла", "Dongle LED")) {
                        Picker("", selection: Binding(get: { led }, set: { v in
                            m.globals.dongleLED = v
                            m.commit("global.dongleled", profile: m.selected, .dongleLED(v))
                        })) {
                            ForEach(menuList([1, 2], Int(led)), id: \.self) { v in
                                Text(v == 1 ? L("Состояние связи", "Connection status") : v == 2 ? L("Только низкий заряд", "Battery warning only") : String(format: "0x%02x", v)).tag(UInt8(v))
                            }
                        }.labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                    Divider()
                }
                Row(label: "Motion sync") { Toggle("", isOn: m.globalValue(\.motionSync, key: "msync", { Change.motionSync($0) })).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row(label: "Angle snapping") { Toggle("", isOn: m.globalValue(\.angleSnap, key: "snap", { Change.angleSnap($0) })).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row(label: "Ripple control") { Toggle("", isOn: m.globalValue(\.ripple, key: "ripple", { Change.ripple($0) })).labelsHidden().toggleStyle(.switch) }
                Divider()
                Row(label: "Debounce") {
                    Picker("", selection: m.globalValue(\.debounce, key: "debounce", { Change.debounce($0) })) {
                        ForEach(menuList(debounceChoices(m.link), Int(g.debounce)), id: \.self) { Text("\($0) \(L("мс", "ms"))").tag(UInt8($0)) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                if m.link?.hasBattery ?? true {
                Divider()
                Row(label: L("Сон через", "Sleep after")) {
                    Picker("", selection: m.globalValue(\.sleepSeconds, key: "sleep", { Change.sleep($0) })) {
                        ForEach(menuList([30, 60, 120, 180, 300, 600, 900], g.sleepSeconds), id: \.self) { Text(fmtSleep($0)).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                Divider()
                Row(label: L("Экономия при", "Power saving at")) {
                    Picker("", selection: m.globalValue(\.lowPower, key: "lowpower", { Change.lowPower($0) })) {
                        ForEach(menuList([5, 10, 15, 20, 25, 30], Int(g.lowPower)), id: \.self) { Text("\($0) %").tag(UInt8($0)) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                }
            }
        }
    }
}

