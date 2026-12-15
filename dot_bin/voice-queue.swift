// voice-queue: a small floating glass panel at the top of the screen that shows what the
// voice-mode agent skill is saying and what waits behind it, with buttons to
// pause, skip and clear.
//
// It owns no state. The skill's speak.py keeps the queue in
// ~/.cache/voice-mode, and this app reads and changes the same files:
//
//   queue/<time>-<pid>.json   one text: {"text", "lang", "label"}. The first
//                             by name is being spoken; deleting a file drops
//                             its text.
//   paused                    exists while playback is paused
//   player.pid                the process that plays the current text
//
// The panel is only on screen while something is queued or playback is
// paused, on the display that has the focused window. Its background is
// Liquid Glass, so it needs macOS 26 or newer. Built into voice-queue.app and run as a LaunchAgent by dot-services.

import AppKit
import SwiftUI

let stateDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".cache/voice-mode")
let queueDir = stateDir.appendingPathComponent("queue")
let pausedFile = stateDir.appendingPathComponent("paused")
let playerPidFile = stateDir.appendingPathComponent("player.pid")

struct Ticket: Identifiable, Equatable {
    let id: String  // file name
    let text: String
    let label: String
}

@MainActor
final class QueueModel: ObservableObject {
    @Published var tickets: [Ticket] = []
    @Published var paused = false

    var visible: Bool { !tickets.isEmpty || paused }

    func refresh() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: queueDir.path)) ?? []
        let read: [Ticket] = names.filter { $0.hasSuffix(".json") }.sorted().compactMap { name in
            guard let data = try? Data(contentsOf: queueDir.appendingPathComponent(name)),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let text = json["text"] as? String
            else { return nil }
            return Ticket(id: name, text: text, label: json["label"] as? String ?? "")
        }
        let isPaused = FileManager.default.fileExists(atPath: pausedFile.path)
        if read != tickets { tickets = read }
        if isPaused != paused { paused = isPaused }
    }

    func togglePause() {
        if paused {
            try? FileManager.default.removeItem(at: pausedFile)
        } else {
            try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: pausedFile.path, contents: nil)
        }
        refresh()
    }

    func skip() {
        if let first = tickets.first { remove(first) }
        killPlayer()
        refresh()
    }

    func remove(_ ticket: Ticket) {
        try? FileManager.default.removeItem(at: queueDir.appendingPathComponent(ticket.id))
        refresh()
    }

    func clear() {
        for ticket in tickets {
            try? FileManager.default.removeItem(at: queueDir.appendingPathComponent(ticket.id))
        }
        killPlayer()
        refresh()
    }

    private func killPlayer() {
        guard let content = try? String(contentsOf: playerPidFile, encoding: .utf8),
            let pid = Int32(content.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1
        else { return }
        kill(pid, SIGTERM)
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 26, height: 26)
                .background(Circle().fill(.primary.opacity(hovered ? 0.22 : 0.1)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
    }
}

struct QueueView: View {
    @ObservedObject var model: QueueModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: model.paused ? "pause.fill" : "waveform")
                    .symbolEffect(.variableColor.iterative, isActive: !model.paused && !model.tickets.isEmpty)
                    .frame(width: 18)
                Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                IconButton(
                    symbol: model.paused ? "play.fill" : "pause.fill",
                    help: model.paused ? "Weiter" : "Pause", action: model.togglePause)
                if !model.tickets.isEmpty {
                    IconButton(symbol: "forward.end.fill", help: "Überspringen", action: model.skip)
                    IconButton(symbol: "xmark", help: "Alles verwerfen", action: model.clear)
                }
            }
            if let current = model.tickets.first {
                Text(current.text)
                    .font(.system(size: 13))
                    .lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let waiting = model.tickets.dropFirst()
            if !waiting.isEmpty {
                Divider()
                ForEach(waiting.prefix(4)) { ticket in
                    HStack(spacing: 6) {
                        Text(ticket.label).font(.system(size: 11, weight: .semibold))
                        Text(ticket.text).font(.system(size: 11)).lineLimit(1)
                        Spacer(minLength: 4)
                        Button(action: { model.remove(ticket) }) {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        }
                        .buttonStyle(.plain)
                        .help("Diesen Text verwerfen")
                    }
                    .opacity(0.65)
                }
                if waiting.count > 4 {
                    Text("und \(waiting.count - 4) weitere").font(.system(size: 11)).opacity(0.5)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(width: 440, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(glassMargin)  // room for the shadow the glass draws around itself
    }

    private var title: String {
        guard let current = model.tickets.first else { return "Pausiert" }
        let label = current.label.isEmpty ? "Sprachausgabe" : current.label
        return model.paused ? "\(label) (pausiert)" : label
    }
}

let glassMargin: CGFloat = 14

// Borderless panels refuse to become key, and a view in a window that can't
// become key doesn't get its buttons clicked.
final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = QueueModel()
    var panel: Panel!
    var hosting: NSHostingView<QueueView>!

    func applicationDidFinishLaunching(_ notification: Notification) {
        hosting = NSHostingView(rootView: QueueView(model: model))
        panel = Panel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.contentView = hosting
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false  // the glass brings its own
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func tick() {
        model.refresh()
        guard model.visible else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        place()
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    // Top centre of the display with the focused window (which is what
    // NSScreen.main means), just below the strip the menu bar or SketchyBar
    // and, on the built-in display, the notch take up.
    func place() {
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let strip = max(screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY, barHeight)
        let frame = NSRect(
            x: screen.frame.midX - size.width / 2,
            y: screen.frame.maxY - strip - 6 + glassMargin - size.height,
            width: size.width, height: size.height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }
}

// Height of the strip to stay clear of on a display that reports neither a
// notch nor a visible menu bar (the menu bar is hidden behind SketchyBar).
let barHeight: CGFloat = 40

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
