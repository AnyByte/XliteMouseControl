import Cocoa
import SwiftUI
import Combine

// MARK: - Macros sheet and editor

/// One row of the editor: an event with a stable identity for selection.
struct MacroStep: Identifiable, Equatable {
    let id = UUID()
    var event: MacroEvent
}

/// What the key recorder of the editor is waiting for.
enum MacroRecordMode { case press, down, up }

/// Lets the glass panel show through the list (macOS 13+; older systems keep the list's own background).
struct HiddenListBackground: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 13, *) { content.scrollContentBackground(.hidden) } else { content }
    }
}

struct MacrosSheet: View {
    @ObservedObject var m: SettingsModel
    var close: () -> Void

    private enum Mode: Equatable { case list, new, edit(Macro) }
    @State private var mode = Mode.list
    @State private var toDelete: Macro?
    @State private var deleteError: String?

    var body: some View {
        Group {
            switch mode {
            case .list: list
            case .new: MacroEditor(m: m, original: nil, close: { mode = .list })
            case .edit(let macro): MacroEditor(m: m, original: macro, close: { mode = .list })
            }
        }
        .frame(width: 640, height: 560)
        .background(WindowBackground())
        .confirmationDialog(L("Удалить макрос?", "Delete this macro?"), isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
                            presenting: toDelete) { macro in
            Button(L("Удалить", "Delete"), role: .destructive) {
                m.deleteMacro(id: macro.id) { r in if case .failure(let e) = r { deleteError = e.text } }
            }
            Button(L("Отмена", "Cancel"), role: .cancel) {}
        } message: { macro in
            Text(L("Макрос \"\(macro.name)\" будет удалён с мыши, а кнопки с ним вернутся к обычному действию во всех профилях.",
                   "Macro \"\(macro.name)\" will be removed from the mouse, and buttons using it go back to their normal action on all profiles."))
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L("Макросы", "Macros")).font(.title2.weight(.semibold))
                if m.macrosLoading || m.macroBusy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("Новый макрос", "New macro")) { mode = .new }
                    .modifier(GlassButton(prominent: true))
                    .disabled(m.macroBusy || !m.macrosLoaded || !m.macrosWritable)
                Button(L("Готово", "Done")) { close() }.modifier(GlassButton())
                    .disabled(m.macroBusy)   // a delete still running reports its error in this sheet
            }
            if !m.macrosWritable {
                Text(L("Макросы непроверенных мышей пока только для просмотра", "Macros on untested mice are view-only for now"))
                    .font(.callout).foregroundColor(.secondary)
            }
            if let e = deleteError ?? m.macroError {
                HStack(spacing: 10) {
                    Text(e).font(.callout).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                    if m.macroError != nil && !m.macrosLoaded {   // the list could not be read: the rows below are stale
                        Button(L("Повторить", "Retry")) { deleteError = nil; m.loadMacros() }.modifier(GlassButton())
                            .disabled(m.macrosLoading || m.macroBusy)
                    }
                }
            } else if let n = m.macroNotice {
                Text(n).font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(spacing: 0) {
                    if m.macros.isEmpty {
                        Text(m.macrosLoaded ? L("На мыши нет макросов", "No macros on the mouse") : L("Читаю мышь…", "Reading the mouse…"))
                            .foregroundColor(.secondary).frame(maxWidth: .infinity).padding(30)
                    }
                    ForEach(Array(m.macros.enumerated()), id: \.element.id) { i, macro in
                        if i > 0 { Divider() }
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(macro.name).font(.body.weight(.medium)).lineLimit(1)
                                Text(macroSummary(macro.events)).font(.caption).foregroundColor(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            // Two macros of one name (a copy a failed save left): the number tells them apart, as the messages name it.
                            let twin = m.macros.contains { $0.id != macro.id && $0.name == macro.name }
                            Text((twin ? L("№\(macro.id) · ", "#\(macro.id) · ") : "") + L("\(macro.events.count) шагов", "\(macro.events.count) steps"))
                                .font(.caption).foregroundColor(.secondary)
                            Button(L("Изменить", "Edit")) { deleteError = nil; mode = .edit(macro) }.modifier(GlassButton())
                                .disabled(macro.unreadable || !m.macrosWritable)
                            Button { deleteError = nil; toDelete = macro } label: { Image(systemName: "trash") }
                                .modifier(GlassButton())
                                .disabled(!m.macrosWritable)
                                .help(L("Удалить", "Delete"))
                        }
                        .padding(.vertical, 8).padding(.horizontal, 12)
                        .disabled(m.macroBusy || !m.macrosLoaded)   // a list whose re-read failed: the macro may have moved or gone
                    }
                }
            }
            .modifier(PanelBackground(radius: 16))
        }
        .padding(20)
    }
}

struct MacroEditor: View {
    @ObservedObject var m: SettingsModel
    let original: Macro?
    var close: () -> Void

    @State private var name: String
    @State private var steps: [MacroStep]
    @State private var selection = Set<UUID>()
    @State private var repeatN = 2
    @State private var recording: MacroRecordMode?
    @State private var monitor: Any?
    @State private var saving = false
    @State private var progress = 0.0
    @State private var saveError: String?

    init(m: SettingsModel, original: Macro?, close: @escaping () -> Void) {
        self.m = m
        self.original = original
        self.close = close
        _name = State(initialValue: original?.name ?? "")
        _steps = State(initialValue: (original?.events ?? []).map { MacroStep(event: $0) })
    }

    private var problem: String? {
        let others = macroNameOthers(m.nameCheckMacros(editing: original?.id), editing: original?.id)
        return macroProblem(name: name, events: steps.map { $0.event }, others: others)
    }
    /// Name problems show under the field; "no steps" is only shown by the disabled button.
    private var nameProblem: String? {
        guard !name.isEmpty || original != nil else { return nil }
        let others = macroNameOthers(m.nameCheckMacros(editing: original?.id), editing: original?.id)
        return macroProblem(name: name, events: [.wheel(up: true)], others: others)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(original == nil ? L("Новый макрос", "New macro") : L("Макрос", "Macro")).font(.title2.weight(.semibold))
                Spacer()
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L("Имя", "Name"))
                    TextField(L("Например, прокрутка", "For example, scroll"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .disabled(saving)
                    Text("\(name.utf16.count) / \(macroMaxName)").font(.caption).monospacedDigit()
                        .foregroundColor(name.utf16.count > macroMaxName ? .red : .secondary)
                }
                if let p = nameProblem { Text(p).font(.caption).foregroundColor(.red) }
            }
            toolbar
            List(selection: $selection) {
                ForEach(steps) { step in
                    stepRow(step)
                }
            }
            .listStyle(.inset)
            .modifier(HiddenListBackground())
            .modifier(PanelBackground(radius: 12))
            .frame(minHeight: 200)
            .disabled(saving)
            HStack {
                Text(L("\(steps.count) / \(macroMaxEvents) шагов", "\(steps.count) / \(macroMaxEvents) steps"))
                    .font(.callout).monospacedDigit().foregroundColor(steps.count > macroMaxEvents ? .red : .secondary)
                Spacer()
                Stepper(value: $repeatN, in: 2...100) { Text("×\(repeatN)").monospacedDigit() }.fixedSize()
                Button(L("Повторить выделенное", "Repeat selection")) { repeatSelection() }
                    .modifier(GlassButton())
                    .disabled(selection.isEmpty || saving)
            }
            if let e = saveError { Text(e).font(.callout).foregroundColor(.red).fixedSize(horizontal: false, vertical: true) }
            if saving { ProgressView(value: progress) }
            HStack {
                if recording != nil {
                    Text(L("Нажми клавишу или сочетание (Esc отменяет)…", "Press a key or shortcut (Esc cancels)…")).foregroundColor(.secondary)
                } else if let p = problem, nameProblem == nil {
                    Text(p).font(.callout).foregroundColor(.secondary)
                }
                Spacer()
                Button(L("Отмена", "Cancel")) { stopRecording(); close() }.modifier(GlassButton()).disabled(saving)
                Button(L("Сохранить на мышь", "Save to mouse")) { save() }
                    .modifier(GlassButton(prominent: true))
                    .disabled(problem != nil || saving)
            }
        }
        .padding(20)
        .onDisappear { stopRecording() }
    }

    // MARK: Rows

    @ViewBuilder private func stepRow(_ step: MacroStep) -> some View {
        HStack(spacing: 8) {
            switch step.event {
            case .delay(let ms):
                let id = step.id
                Image(systemName: "clock").foregroundColor(.secondary).frame(width: 18)
                Text(L("Пауза", "Delay"))
                Spacer()
                TextField("", value: Binding(get: { ms }, set: { v in
                    if let i = steps.firstIndex(where: { $0.id == id }) { steps[i].event = .delay(ms: min(max(v, 0), macroMaxDelay)) }
                }), format: .number.grouping(.never))
                    .multilineTextAlignment(.trailing).frame(width: 70).textFieldStyle(.roundedBorder)
                Text(L("мс", "ms")).foregroundColor(.secondary)
            case .unknown:
                Image(systemName: "waveform.path").foregroundColor(.secondary).frame(width: 18)
                Text(macroEventText(step.event)).foregroundColor(.secondary)
            default:
                Image(systemName: icon(step.event)).foregroundColor(.accentColor).frame(width: 18)
                Text(macroEventText(step.event))
            }
        }
    }

    private func icon(_ e: MacroEvent) -> String {
        switch e {
        case .mouse: return "computermouse"
        case .key, .modifier: return "keyboard"
        case .wheel(let up): return up ? "arrow.up" : "arrow.down"
        case .delay: return "clock"
        case .unknown: return "waveform.path"
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            Menu {
                Button(L("Клавиша (нажать и отпустить)…", "Key press…")) { startRecording(.press) }
                Button(L("Клавиша вниз…", "Key down…")) { startRecording(.down) }
                Button(L("Клавиша вверх…", "Key up…")) { startRecording(.up) }
                Divider()
                Menu(L("Клик мыши", "Mouse click")) {
                    ForEach(mouseButtonNames, id: \.mask) { b in
                        Button(L(b.ru, b.en)) { insert([.mouse(down: true, button: b.mask), .mouse(down: false, button: b.mask)]) }
                    }
                }
                Menu(L("Кнопка мыши вниз", "Mouse button down")) {
                    ForEach(mouseButtonNames, id: \.mask) { b in Button(L(b.ru, b.en)) { insert([.mouse(down: true, button: b.mask)]) } }
                }
                Menu(L("Кнопка мыши вверх", "Mouse button up")) {
                    ForEach(mouseButtonNames, id: \.mask) { b in Button(L(b.ru, b.en)) { insert([.mouse(down: false, button: b.mask)]) } }
                }
                Divider()
                Button(L("Прокрутка вверх", "Scroll up")) { insert([.wheel(up: true)]) }
                Button(L("Прокрутка вниз", "Scroll down")) { insert([.wheel(up: false)]) }
                Divider()
                Button(L("Пауза", "Delay")) { insert([.delay(ms: 50)]) }
            } label: {
                Label(L("Добавить шаг", "Add step"), systemImage: "plus")
            }
            .menuStyle(.borderlessButton).fixedSize()
            .disabled(saving)
            Button(L("↑ Прокрутка", "↑ Scroll")) { insert([.wheel(up: true)]) }
            Button(L("↓ Прокрутка", "↓ Scroll")) { insert([.wheel(up: false)]) }
            Button(L("Пауза", "Delay")) { insert([.delay(ms: 50)]) }
            Spacer()
            Button { move(-1) } label: { Image(systemName: "arrow.up") }.help(L("Выше", "Move up"))
            Button { move(1) } label: { Image(systemName: "arrow.down") }.help(L("Ниже", "Move down"))
            Button { duplicate() } label: { Image(systemName: "plus.square.on.square") }.help(L("Дублировать", "Duplicate"))
            Button { deleteSelected() } label: { Image(systemName: "trash") }.help(L("Удалить шаги", "Delete steps"))
        }
        .buttonStyle(.borderless)
        .disabled(saving)
    }

    // MARK: Editing

    private func insertIndex() -> Int {
        let idx = steps.indices.filter { selection.contains(steps[$0].id) }
        return (idx.max() ?? (steps.count - 1)) + 1
    }

    private func insert(_ events: [MacroEvent]) {
        guard steps.count + events.count <= macroMaxEvents else {
            saveError = L("Не больше \(macroMaxEvents) шагов", "At most \(macroMaxEvents) steps"); return
        }
        saveError = nil
        let new = events.map { MacroStep(event: $0) }
        steps.insert(contentsOf: new, at: insertIndex())
        selection = Set(new.map { $0.id })
    }

    private func move(_ d: Int) {
        let sel = steps.indices.filter { selection.contains(steps[$0].id) }
        for i in (d < 0 ? sel : sel.reversed()) {
            let j = i + d
            guard steps.indices.contains(j), !selection.contains(steps[j].id) else { continue }
            steps.swapAt(i, j)
        }
    }

    /// Runs `f` once a delay field being edited has handed its value to `steps` (see endTextEditing).
    private func afterEditing(_ f: @escaping () -> Void) {
        endTextEditing()
        DispatchQueue.main.async(execute: f)
    }

    private func duplicate() { afterEditing {
        let sel = steps.indices.filter { selection.contains(steps[$0].id) }
        guard !sel.isEmpty else { return }
        guard steps.count + sel.count <= macroMaxEvents else {
            saveError = L("Не больше \(macroMaxEvents) шагов", "At most \(macroMaxEvents) steps"); return
        }
        saveError = nil
        let copies = sel.map { MacroStep(event: steps[$0].event) }
        steps.insert(contentsOf: copies, at: sel.max()! + 1)
        selection = Set(copies.map { $0.id })
    } }

    private func deleteSelected() {
        steps.removeAll { selection.contains($0.id) }
        selection = []
    }

    private func repeatSelection() { afterEditing {
        let sel = steps.indices.filter { selection.contains(steps[$0].id) }
        guard !sel.isEmpty else { return }
        let extra = sel.count * (repeatN - 1)
        guard steps.count + extra <= macroMaxEvents else {
            saveError = L("Не больше \(macroMaxEvents) шагов", "At most \(macroMaxEvents) steps"); return
        }
        saveError = nil
        let block = sel.map { steps[$0].event }
        let copies = (1..<repeatN).flatMap { _ in block }.map { MacroStep(event: $0) }
        steps.insert(contentsOf: copies, at: sel.max()! + 1)
    } }

    // MARK: Key recorder

    private func startRecording(_ mode: MacroRecordMode) {
        stopRecording()
        recording = mode
        // As the button recorder: only this sheet's keys outside a text field (the name field, other windows keep theirs).
        let win = NSApp.keyWindow
        win?.makeFirstResponder(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard recording != nil, e.window === win, !(win?.firstResponder is NSText) else { return e }
            let mode = recording
            stopRecording()
            guard let mode else { return e }
            if e.keyCode == 53 { return nil }   // Esc cancels
            guard let usage = hidFromKeyCode[e.keyCode] else {
                saveError = L("Эту клавишу нельзя записать", "This key cannot be recorded"); return nil
            }
            let mods = hidModifiers(e.modifierFlags)
            let bits: [UInt8] = [0x01, 0x02, 0x04, 0x08].filter { mods & $0 != 0 }
            switch mode {
            case .press:
                insert(bits.map { .modifier(down: true, mask: $0) } + [.key(down: true, usage: usage), .key(down: false, usage: usage)]
                       + bits.reversed().map { .modifier(down: false, mask: $0) })
            case .down: insert([.key(down: true, usage: usage)])
            case .up: insert([.key(down: false, usage: usage)])
            }
            return nil
        }
    }

    private func stopRecording() {
        recording = nil
        if let mon = monitor { NSEvent.removeMonitor(mon); monitor = nil }
    }

    // MARK: Save

    private func save() {
        guard problem == nil, !saving else { return }
        stopRecording()
        saving = true
        saveError = nil
        progress = 0
        afterEditing { saveNow() }   // a delay typed without Return reaches `steps` first
    }

    private func saveNow() {
        guard problem == nil else { saving = false; return }
        let macro = Macro(id: original?.id ?? 0, name: name.trimmingCharacters(in: .whitespaces), events: steps.map { $0.event })
        m.saveMacro(macro, progress: { progress = $0 }) { r in
            saving = false
            switch r {
            case .success: close()
            // Buttons are split between the old id and the new copy, which holds these steps: a save from this editor
            // would move only the old id's buttons. The list shows both copies (with their numbers) and the message.
            case .failure(.macroBothCopies): close()
            case .failure(let e): saveError = e.text   // the version on the mouse is never dropped before the new one works
            }
        }
    }
}

/// The natural height of the settings content (a banner or a footer row makes it taller than the window).
struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Owns the window; created on first use, kept for reuse (closing it does not quit the app).
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let model: SettingsModel
    private var window: NSWindow?
    private var growth: AnyCancellable?

    init(model: SettingsModel) { self.model = model }

    /// A banner or the footer row made the content taller than the window: grow the window downward (as far as the
    /// screen allows) instead of showing a scroll bar.
    private func grow(by extra: CGFloat) {
        guard extra > 1, let w = window, w.isVisible, !w.isMiniaturized else { return }
        let visible = (w.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var f = w.frame
        let height = min(f.height + extra, visible.height)
        f.origin.y -= height - f.height
        f.size.height = height
        f.origin.y = max(f.origin.y, visible.minY)
        if f.maxY > visible.maxY { f.origin.y = visible.maxY - f.height }
        w.setFrame(f, display: true, animate: true)
    }

    func show() {
        // Already open (maybe behind other windows or in the Dock): bring it forward, keep its profile and choices.
        let open = window.map { $0.isVisible || $0.isMiniaturized } ?? false
        if window == nil {
            let host = NSHostingController(rootView: SettingsView(m: model))
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.setContentSize(NSSize(width: 1020, height: 600))
            w.contentMinSize = NSSize(width: 1000, height: 420)
            w.center()
            window = w
            growth = model.$overflow.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] in self?.grow(by: $0) }
        }
        retitle()
        if !open {
            model.clearMouseNotice()
            model.reload()
            model.startPolling()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func retitle() { window?.title = L("Настройки", "Settings") }

    func windowWillClose(_ notification: Notification) {
        model.stopPolling()
        model.stopRecording()
    }
}

