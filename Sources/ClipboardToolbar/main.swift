import AppKit
import Carbon
import Combine
import Foundation
import SwiftUI

private enum AppPaths {
    static let appSupportDirectory: URL = {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("ClipboardToolbar", isDirectory: true)
    }()
}

enum ClipboardPayload: Equatable {
    case text(String)
    case image(Data)
}

struct ClipboardEntry: Identifiable, Equatable {
    let id: UUID
    let payload: ClipboardPayload
    let capturedAt: Date

    init(id: UUID = UUID(), payload: ClipboardPayload, capturedAt: Date = Date()) {
        self.id = id
        self.payload = payload
        self.capturedAt = capturedAt
    }

    var menuTitle: String {
        switch payload {
        case .text(let text):
            let cleaned = text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = cleaned.isEmpty ? "(empty text)" : cleaned
            return String(preview.prefix(50))
        case .image:
            return "Image"
        }
    }

    var detailTitle: String {
        switch payload {
        case .text(let text):
            return text
        case .image:
            return "Image clipboard item"
        }
    }

    var image: NSImage? {
        guard case .image(let data) = payload else { return nil }
        return NSImage(data: data)
    }
}

private struct PersistedClipboardEntry: Codable {
    enum Kind: String, Codable {
        case text
        case image
    }

    let id: UUID
    let kind: Kind
    let text: String?
    let imageData: Data?
    let capturedAt: Date

    init(from entry: ClipboardEntry) {
        self.id = entry.id
        self.capturedAt = entry.capturedAt
        switch entry.payload {
        case .text(let text):
            self.kind = .text
            self.text = text
            self.imageData = nil
        case .image(let data):
            self.kind = .image
            self.text = nil
            self.imageData = data
        }
    }

    var clipboardEntry: ClipboardEntry? {
        switch kind {
        case .text:
            guard let text else { return nil }
            return ClipboardEntry(id: id, payload: .text(text), capturedAt: capturedAt)
        case .image:
            guard let imageData else { return nil }
            return ClipboardEntry(id: id, payload: .image(imageData), capturedAt: capturedAt)
        }
    }
}

private struct ClipboardHistoryPersistence {
    private let fileURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init() {
        self.fileURL = AppPaths.appSupportDirectory.appendingPathComponent("history.json", isDirectory: false)
        encoder.outputFormatting = [.prettyPrinted]
    }

    var storageURL: URL { fileURL }

    func load(maxItems: Int) -> [ClipboardEntry] {
        do {
            let data = try Data(contentsOf: fileURL)
            let persisted = try decoder.decode([PersistedClipboardEntry].self, from: data)
            return persisted.compactMap(\.clipboardEntry).prefix(maxItems).map { $0 }
        } catch {
            return []
        }
    }

    func save(_ items: [ClipboardEntry]) {
        do {
            let fm = FileManager.default
            let dir = fileURL.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let persisted = items.map(PersistedClipboardEntry.init(from:))
            let data = try encoder.encode(persisted)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            fputs("Failed to save clipboard history to \(fileURL.path): \(error)\n", stderr)
        }
    }
}

private struct ClipboardFilterRules: Codable {
    var excludedBundleIdentifiers: [String]
    var excludedSubstrings: [String]
    var excludedRegexes: [String]
    var ignoreImages: Bool
    var minTextLength: Int
    var ignoreLikelySensitiveText: Bool

    static let `default` = ClipboardFilterRules(
        excludedBundleIdentifiers: [],
        excludedSubstrings: [],
        excludedRegexes: [],
        ignoreImages: false,
        minTextLength: 1,
        ignoreLikelySensitiveText: true
    )

    func shouldExcludeApp(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return excludedBundleIdentifiers.contains(bundleIdentifier)
    }

    func shouldExcludeText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < max(0, minTextLength) { return true }

        if excludedSubstrings.contains(where: { !$0.isEmpty && text.localizedCaseInsensitiveContains($0) }) {
            return true
        }

        for pattern in excludedRegexes where !pattern.isEmpty {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                if regex.firstMatch(in: text, options: [], range: range) != nil {
                    return true
                }
            }
        }

        if ignoreLikelySensitiveText && looksSensitive(text) {
            return true
        }

        return false
    }

    private func looksSensitive(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("password") || lower.contains("passcode") || lower.contains("otp") {
            return true
        }
        // Long single-token values are commonly secrets, API keys, tokens, etc.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasWhitespace = trimmed.contains(where: \.isWhitespace)
        if !hasWhitespace, trimmed.count >= 24 {
            return true
        }
        return false
    }
}

private final class ClipboardFilterStore {
    private let fileURL = AppPaths.appSupportDirectory.appendingPathComponent("filters.json", isDirectory: false)
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init() {
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        ensureExists()
    }

    var configURL: URL { fileURL }

    func load() -> ClipboardFilterRules {
        ensureExists()
        do {
            let data = try Data(contentsOf: fileURL)
            return try decoder.decode(ClipboardFilterRules.self, from: data)
        } catch {
            fputs("Failed to load filters from \(fileURL.path): \(error)\n", stderr)
            return .default
        }
    }

    func ensureExists() {
        do {
            try FileManager.default.createDirectory(at: AppPaths.appSupportDirectory, withIntermediateDirectories: true)
            guard !FileManager.default.fileExists(atPath: fileURL.path) else { return }
            let data = try encoder.encode(ClipboardFilterRules.default)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            fputs("Failed to initialize filters file at \(fileURL.path): \(error)\n", stderr)
        }
    }
}

final class ClipboardStore: ObservableObject {
    @Published private(set) var items: [ClipboardEntry] = []

    private let maxItems: Int
    private let persistence = ClipboardHistoryPersistence()
    private let filterStore = ClipboardFilterStore()
    private var filters: ClipboardFilterRules
    private var timer: Timer?
    private var lastChangeCount: Int

    init(maxItems: Int = 10) {
        self.maxItems = maxItems
        self.filters = filterStore.load()
        self.lastChangeCount = NSPasteboard.general.changeCount
        self.items = deduplicated(persistence.load(maxItems: maxItems))
    }

    deinit {
        timer?.invalidate()
    }

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.pollPasteboard()
        }
        timer?.tolerance = 0.2
        pollPasteboard()
    }

    func copyToClipboard(_ entry: ClipboardEntry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        switch entry.payload {
        case .text(let text):
            pasteboard.setString(text, forType: .string)
        case .image(let data):
            if let image = NSImage(data: data) {
                pasteboard.writeObjects([image])
            }
        }

        lastChangeCount = pasteboard.changeCount
    }

    func reloadFilters() {
        filters = filterStore.load()
    }

    func openFiltersFile() {
        filterStore.ensureExists()
        NSWorkspace.shared.open(filterStore.configURL)
    }

    var filtersFilePath: String {
        filterStore.configURL.path
    }

    private func pollPasteboard() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != lastChangeCount else { return }
        lastChangeCount = pasteboard.changeCount
        let sourceBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        if filters.shouldExcludeApp(sourceBundleID) {
            return
        }

        if let text = pasteboard.string(forType: .string) {
            let normalized = text
            guard !normalized.isEmpty else { return }
            guard !filters.shouldExcludeText(normalized) else { return }
            push(.text(normalized))
            return
        }

        if let imageData = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            guard !filters.ignoreImages else { return }
            push(.image(imageData))
        }
    }

    private func push(_ payload: ClipboardPayload) {
        items.removeAll(where: { $0.payload == payload })
        items.insert(ClipboardEntry(payload: payload), at: 0)
        if items.count > maxItems {
            items.removeLast(items.count - maxItems)
        }
        persistence.save(items)
    }

    private func deduplicated(_ entries: [ClipboardEntry]) -> [ClipboardEntry] {
        var result: [ClipboardEntry] = []
        for entry in entries {
            if result.contains(where: { $0.payload == entry.payload }) {
                continue
            }
            result.append(entry)
            if result.count >= maxItems {
                break
            }
        }
        return result
    }
}

struct HistoryPanelView: View {
    @ObservedObject var store: ClipboardStore
    let onSelect: (ClipboardEntry) -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.95, green: 0.98, blue: 1.0), Color.white],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 12) {
                headerRow
                contentArea
                footerRow
            }
            .padding(14)
        }
        .frame(minWidth: 380, minHeight: 260)
    }

    private var headerRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Clipboard History")
                    .font(.system(size: 18, weight: .semibold))
                Text("\(store.items.count) item\(store.items.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Label("Option+V", systemImage: "keyboard")
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.9))
                .clipShape(Capsule())
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        Group {
            if store.items.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Nothing saved yet")
                        .font(.headline)
                    Text("Copy text or an image and it will appear here.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(14)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 10) {
                        ForEach(Array(store.items.enumerated()), id: \.element.id) { index, entry in
                            Button {
                                onSelect(entry)
                            } label: {
                                EntryRow(entry: entry, index: index + 1)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(NSColor.controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.black.opacity(0.06), lineWidth: 1)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footerRow: some View {
        HStack {
            Text("Click an item to copy it back to the clipboard")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Button("Close") { onClose() }
                .keyboardShortcut(.escape, modifiers: [])
        }
    }
}

struct EntryRow: View {
    let entry: ClipboardEntry
    let index: Int

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            preview
                .frame(width: 52, height: 52)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.black.opacity(0.08), lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 4) {
                switch entry.payload {
                case .text(let text):
                    Text(text.replacingOccurrences(of: "\n", with: " "))
                        .font(.system(size: 13))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Text("Text")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .image:
                    Text("Image")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    Text("Clipboard image")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text(entry.capturedAt, style: .time)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 0)

            Text("\(index)")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.9))
                .clipShape(Capsule())
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.white.opacity(0.85))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.black.opacity(0.05), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var preview: some View {
        switch entry.payload {
        case .text:
            Image(systemName: "text.alignleft")
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
        case .image:
            if let image = entry.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

final class ClipboardPanelController: NSWindowController {
    private let store: ClipboardStore
    private let hostingController: NSHostingController<AnyView>
    private var hasPositionedWindow = false

    init(store: ClipboardStore) {
        self.store = store
        self.hostingController = NSHostingController(rootView: AnyView(EmptyView()))

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 420),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 360, height: 240)
        panel.maxSize = NSSize(width: 900, height: 800)
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true

        panel.contentViewController = hostingController

        super.init(window: panel)
        refreshRootView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func toggle() {
        guard let window else { return }
        if window.isVisible {
            closePanel()
        } else {
            showPanel()
        }
    }

    func showPanel() {
        guard let window else { return }
        refreshRootView()
        if !hasPositionedWindow {
            positionWindow(window)
            hasPositionedWindow = true
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func closePanel() {
        window?.orderOut(nil)
    }

    private func refreshRootView() {
        hostingController.rootView = AnyView(makeRootView())
    }

    private func makeRootView() -> some View {
        HistoryPanelView(
            store: store,
            onSelect: { [weak self] entry in
                self?.store.copyToClipboard(entry)
                self?.closePanel()
            },
            onClose: { [weak self] in
                self?.closePanel()
            }
        )
    }

    private func positionWindow(_ window: NSWindow) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let size = window.frame.size
        let x = visible.maxX - size.width - 20
        let y = visible.maxY - size.height - 20
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store: ClipboardStore
    private let onTogglePanel: () -> Void

    init(store: ClipboardStore, onTogglePanel: @escaping () -> Void) {
        self.store = store
        self.onTogglePanel = onTogglePanel
        super.init()
        configure()
    }

    private func configure() {
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Clipboard Manager")
            button.image?.isTemplate = true
            button.toolTip = "Clipboard Manager"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuild(menu)
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()

        let show = NSMenuItem(title: "Show History (Option+V)", action: #selector(togglePanel), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        let openFilters = NSMenuItem(title: "Open Filters File", action: #selector(openFiltersFile), keyEquivalent: "")
        openFilters.target = self
        menu.addItem(openFilters)
        let reloadFilters = NSMenuItem(title: "Reload Filters", action: #selector(reloadFilters), keyEquivalent: "")
        reloadFilters.target = self
        menu.addItem(reloadFilters)
        menu.addItem(.separator())

        if store.items.isEmpty {
            let empty = NSMenuItem(title: "No clipboard history yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for (index, entry) in store.items.enumerated() {
                let item = NSMenuItem(title: "\(index + 1). \(entry.menuTitle)", action: #selector(selectHistoryItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.id.uuidString
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func togglePanel() {
        onTogglePanel()
    }

    @objc private func openFiltersFile() {
        store.openFiltersFile()
    }

    @objc private func reloadFilters() {
        store.reloadFilters()
    }

    @objc private func selectHistoryItem(_ sender: NSMenuItem) {
        guard
            let idString = sender.representedObject as? String,
            let id = UUID(uuidString: idString),
            let entry = store.items.first(where: { $0.id == id })
        else {
            return
        }
        store.copyToClipboard(entry)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

final class HotKeyManager {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let callback: () -> Void

    init(callback: @escaping () -> Void) {
        self.callback = callback
    }

    func registerOptionV() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData else { return noErr }
                let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                var hotKeyID = EventHotKeyID()
                let result = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                if result == noErr, hotKeyID.id == 1 {
                    manager.callback()
                }
                return noErr
            },
            1,
            &eventType,
            UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            &handlerRef
        )

        guard status == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x43424D47), id: 1) // 'CBMG'
        RegisterEventHotKey(
            UInt32(kVK_ANSI_V),
            UInt32(optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: ClipboardStore!
    private var panel: ClipboardPanelController!
    private var statusBar: StatusBarController!
    private var hotKey: HotKeyManager!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        store = ClipboardStore(maxItems: 10)
        panel = ClipboardPanelController(store: store)
        statusBar = StatusBarController(store: store) { [weak self] in
            self?.panel.toggle()
        }
        hotKey = HotKeyManager { [weak self] in
            DispatchQueue.main.async {
                self?.panel.toggle()
            }
        }

        hotKey.registerOptionV()
        store.start()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
