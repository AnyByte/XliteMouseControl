import Cocoa
import SwiftUI
import Combine

// MARK: - About window

let issuesURL = URL(string: "https://github.com/AnyByte/XliteMouseControl/issues/new")!
let projectURL = URL(string: "https://github.com/AnyByte/XliteMouseControl")!

final class AboutModel: ObservableObject {
    @Published var mouse: (name: String, dongle: Bool, pid: Int)?
    @Published var notice: String?
    @Published var busy = false
    let queue: DispatchQueue
    init(queue: DispatchQueue) { self.queue = queue }

    /// Which mouse answers: read on the HID queue, never on the main thread; no answer, no line.
    func load() {
        queue.async(group: hidJobs) {
            let r = connectedMouseSummary()
            DispatchQueue.main.async { self.mouse = r }
        }
    }

    /// The diagnostics text goes to the clipboard only (never into a URL); `then` runs once it is there.
    func copy(then: (() -> Void)? = nil) {
        guard !busy else { return }
        busy = true
        notice = nil
        queue.async(group: hidJobs) {
            let text = collectDiagnostics()
            DispatchQueue.main.async {
                copyToPasteboard(text)
                self.busy = false
                self.notice = then == nil ? L("Диагностика скопирована", "Diagnostics copied")
                    : L("Диагностика скопирована: вставьте её в обращение", "Diagnostics copied: paste it into the issue")
                then?()
            }
        }
    }

    func report() { copy { NSWorkspace.shared.open(issuesURL) } }
}

struct AboutView: View {
    @ObservedObject var m: AboutModel

    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }

    private func connected(_ r: (name: String, dongle: Bool, pid: Int)) -> String {
        let how = (r.dongle ? L("ключ ", "dongle ") : L("кабель ", "cable ")) + String(format: "%04x", r.pid)
        return L("Подключено: ", "Connected: ") + "\(r.name) (\(how))"
    }

    var body: some View {
        ZStack {
            WindowBackground()
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84)
                Text("XliteMouseControl").font(.title2.weight(.semibold))
                Text(L("Версия ", "Version ") + version).font(.callout).foregroundColor(.secondary)
                if let r = m.mouse {
                    Text(connected(r)).font(.callout).multilineTextAlignment(.center).padding(.top, 4)
                }
                HStack(spacing: 10) {
                    Button(L("Скопировать диагностику", "Copy diagnostics")) { m.copy() }.modifier(GlassButton())
                    Button(L("Сообщить о проблеме", "Report an issue")) { m.report() }.modifier(GlassButton(prominent: true))
                }
                .disabled(m.busy)
                .padding(.top, 12)
                Text(m.notice ?? " ").font(.caption).foregroundColor(.secondary).frame(height: 16)
                SwiftUI.Link("GitHub", destination: projectURL).font(.callout)
                VStack(spacing: 2) {
                    Text(L("Лицензия MIT", "MIT License"))
                    Text(L("Не связано с Pulsar Gaming Gears.", "Not affiliated with Pulsar Gaming Gears."))
                }
                .font(.caption).foregroundColor(.secondary).padding(.top, 6)
            }
            .padding(.horizontal, 28).padding(.top, 34).padding(.bottom, 22)
        }
        .frame(width: 460)
    }
}

/// Closes on Esc as well as on Cmd-W.
final class AboutWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

/// One About window, created on first use and brought forward when it is already open.
final class AboutWindowController: NSObject {
    private let model: AboutModel
    private var window: NSWindow?

    init(queue: DispatchQueue) { model = AboutModel(queue: queue) }

    func show() {
        if window == nil {
            let w = AboutWindow(contentViewController: NSHostingController(rootView: AboutView(m: model)))
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        relocalize()
        if !(window?.isVisible ?? false) { model.notice = nil; model.mouse = nil }
        model.load()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func relocalize() {
        window?.title = L("О программе", "About")
        model.objectWillChange.send()
    }
}

