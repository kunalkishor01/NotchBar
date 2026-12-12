// NotchBar — a Dynamic-Island-style utility for the MacBook notch.
//
// Hover (or click) the notch to open a card with:
//   Home      now playing (Spotify / Apple Music) + controls, battery, clock, file shelf
//   Calendar  today's events
//   Clipboard clipboard history (click to copy back)
//   Timer     Pomodoro focus timer
//   Controls  volume + brightness sliders
//   plus a screenshot button, ⌥Space global shortcut, launch at login and a Settings window.
//
// Build with ./build.sh (needs Xcode Command Line Tools). macOS 13+.
// Note: written without @State so it compiles with plain swiftc (no macro plugins needed).

import Cocoa
import SwiftUI
import Combine
import CoreAudio
import IOKit.ps
import IOKit.pwr_mgt
import EventKit
import Carbon
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Entry point

@main
struct NotchBarMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory) // no Dock icon
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let state = NotchState()
    var panel: NotchPanel?
    var statusItem: NSStatusItem?
    var settingsWindow: NSWindow?
    var hotKey: HotKey?
    var subs = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
        let p = NotchPanel(screen: screen, state: state)
        panel = p
        p.orderFrontRegardless()
        setupStatusItem()
        state.openSettings = { [weak self] in self?.showSettings() }
        state.startPolling()
        state.clipboard.start()

        // Close the card when clicking anywhere outside it (no permissions needed for mouse events).
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, let panel = self.panel, self.state.expanded else { return }
            if !panel.frame.contains(NSEvent.mouseLocation) { self.state.setExpanded(false) }
        }

        // File drag near the top-centre of the screen → open the card as a big drop target.
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            guard let self = self, let panel = self.panel, !self.state.expanded else { return }
            let drag = NSPasteboard(name: .drag)
            guard drag.types?.contains(.fileURL) == true else { return }
            let m = NSEvent.mouseLocation
            let sf = panel.screenRef.frame
            if m.y > sf.maxY - 160, abs(m.x - sf.midX) < 320 {
                self.state.tab = .home
                self.state.dragOpened = true
                self.state.setExpanded(true)
            }
        }
        // Drag ended outside the card (or cancelled) → close it again.
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            guard let self = self, self.state.dragOpened else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                self.state.dragOpened = false
                if !(self.state.isMouseInside?() ?? false) && !self.state.dropTargeted { self.state.setExpanded(false) }
            }
        }

        // ⌥Space global shortcut (Carbon hot key — works without Accessibility permission).
        state.settings.$hotkeyEnabled.sink { [weak self] on in self?.setHotKey(on) }.store(in: &subs)
        // Resize the hover zone when its padding changes.
        state.settings.$hoverPadding.sink { [weak self] _ in self?.panel?.reposition(animated: false) }.store(in: &subs)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.panel?.reposition(animated: false) }
    }

    func setHotKey(_ on: Bool) {
        hotKey?.unregister()
        hotKey = nil
        guard on else { return }
        hotKey = HotKey { [weak self] in self?.state.setExpanded(!(self?.state.expanded ?? false)) }
    }

    func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "rectangle.topthird.inset.filled", accessibilityDescription: "NotchBar")
        let menu = NSMenu()
        menu.addItem(mi("Open card", #selector(openCard), "o"))
        menu.addItem(mi("Take screenshot", #selector(screenshot), "s"))
        menu.addItem(mi("Clear shelf", #selector(clearShelf), ""))
        menu.addItem(.separator())
        menu.addItem(mi("Settings…", #selector(showSettings), ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit NotchBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    private func mi(_ title: String, _ sel: Selector, _ key: String) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        m.target = self
        return m
    }

    @objc func openCard() { state.setExpanded(true) }
    @objc func screenshot() { state.takeScreenshot() }
    @objc func clearShelf() { state.shelf.removeAll() }

    @objc func showSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
                             styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "NotchBar Settings"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView(settings: state.settings))
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Global hot key (Carbon)

final class HotKey {
    private static var action: (() -> Void)?
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    init(_ action: @escaping () -> Void) {
        HotKey.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.action?() }
            return noErr
        }, 1, &spec, nil, &handler)
        let id = EventHotKeyID(signature: OSType(0x4E544348), id: 1) // "NTCH"
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &ref)
    }

    func unregister() {
        if let r = ref { UnregisterEventHotKey(r) }
        if let h = handler { RemoveEventHandler(h) }
        ref = nil
        handler = nil
    }
}

// MARK: - The floating panel that sits over the notch

final class HostView<Content: View>: NSHostingView<Content> {
    var onDropFiles: (([URL]) -> Void)?
    var onDragState: ((Bool) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    required init(rootView: Content) {
        super.init(rootView: rootView)
        registerForDraggedTypes([.fileURL])
    }
    @objc required dynamic init?(coder: NSCoder) { fatalError("not supported") }

    // AppKit drag destination: reliable in a non-activating panel (SwiftUI's onDrop is not).
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else { return [] }
        onDragState?(true)
        return .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func draggingExited(_ sender: NSDraggingInfo?) { onDragState?(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { onDragState?(false) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        onDropFiles?(urls)
        onDragState?(false)
        return !urls.isEmpty
    }
}

final class NotchPanel: NSPanel {
    let state: NotchState
    let screenRef: NSScreen
    static let expandedSize = CGSize(width: 580, height: 260)

    init(screen: NSScreen, state: NotchState) {
        self.state = state
        self.screenRef = screen
        super.init(contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isFloatingPanel = true
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
        computeNotch()
        let host = HostView(rootView: NotchView(state: state, settings: state.settings))
        host.onDropFiles = { [weak state] urls in
            state?.tab = .home
            state?.addFiles(urls)
        }
        host.onDragState = { [weak state] inside in
            if state?.dropTargeted != inside { state?.dropTargeted = inside }
        }
        contentView = host
        state.onExpandChange = { [weak self] in self?.reposition(animated: true) }
        state.isMouseInside = { [weak self] in
            guard let s = self else { return false }
            return s.frame.contains(NSEvent.mouseLocation)
        }
        reposition(animated: false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // macOS normally pushes windows below the menu bar; we must sit over the notch itself.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    func computeNotch() {
        let s = screenRef
        if s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            state.notchSize = CGSize(width: r.minX - l.maxX, height: s.safeAreaInsets.top)
        } else {
            state.notchSize = CGSize(width: 180, height: 32) // no physical notch: virtual one
        }
    }

    func reposition(animated: Bool) {
        computeNotch()
        let sf = screenRef.frame
        let target = state.expanded ? Self.expandedSize : state.collapsedSize
        let apply = { [weak self] in
            guard let self = self else { return }
            self.setFrame(NSRect(x: sf.midX - target.width / 2, y: sf.maxY - target.height,
                                 width: target.width, height: target.height), display: true)
        }
        if state.expanded || !animated {
            apply()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, !self.state.expanded else { return }
                apply()
            }
        }
    }
}

// MARK: - Settings (persisted in UserDefaults)

final class Settings: ObservableObject {
    private let d = UserDefaults.standard
    private static func flag(_ key: String, _ def: Bool) -> Bool {
        let d = UserDefaults.standard
        return d.object(forKey: key) == nil ? def : d.bool(forKey: key)
    }

    @Published var clickToOpen: Bool   { didSet { d.set(clickToOpen, forKey: "clickToOpen") } }
    @Published var hoverPadding: Double { didSet { d.set(hoverPadding, forKey: "hoverPadding") } }
    @Published var hotkeyEnabled: Bool { didSet { d.set(hotkeyEnabled, forKey: "hotkeyEnabled") } }
    @Published var launchAtLogin: Bool { didSet { d.set(launchAtLogin, forKey: "launchAtLogin"); LoginItem.set(launchAtLogin) } }
    @Published var showCalendar: Bool  { didSet { d.set(showCalendar, forKey: "showCalendar") } }
    @Published var showClipboard: Bool { didSet { d.set(showClipboard, forKey: "showClipboard") } }
    @Published var showTimer: Bool     { didSet { d.set(showTimer, forKey: "showTimer") } }
    @Published var showControls: Bool  { didSet { d.set(showControls, forKey: "showControls") } }
    @Published var showScreenshot: Bool { didSet { d.set(showScreenshot, forKey: "showScreenshot") } }
    @Published var graphite: Bool      { didSet { d.set(graphite, forKey: "graphite") } }
    @Published var accent: Int         { didSet { d.set(accent, forKey: "accent") } }
    @Published var showStats: Bool     { didSet { d.set(showStats, forKey: "showStats") } }
    @Published var showWeather: Bool   { didSet { d.set(showWeather, forKey: "showWeather") } }
    @Published var weatherCity: String { didSet { d.set(weatherCity, forKey: "weatherCity") } }
    @Published var liveHUD: Bool       { didSet { d.set(liveHUD, forKey: "liveHUD") } }

    init() {
        let d = UserDefaults.standard
        clickToOpen = Settings.flag("clickToOpen", false)
        hoverPadding = d.object(forKey: "hoverPadding") as? Double ?? 10
        hotkeyEnabled = Settings.flag("hotkeyEnabled", true)
        launchAtLogin = LoginItem.enabled
        showCalendar = Settings.flag("showCalendar", true)
        showClipboard = Settings.flag("showClipboard", true)
        showTimer = Settings.flag("showTimer", true)
        showControls = Settings.flag("showControls", true)
        showScreenshot = Settings.flag("showScreenshot", true)
        graphite = Settings.flag("graphite", false)
        accent = d.object(forKey: "accent") as? Int ?? 0
        showStats = Settings.flag("showStats", true)
        showWeather = Settings.flag("showWeather", true)
        weatherCity = d.string(forKey: "weatherCity") ?? "Gurgaon"
        liveHUD = Settings.flag("liveHUD", true)
    }

    static let accents: [(String, Color)] = [("Green", .green), ("Blue", .blue), ("Orange", .orange), ("Pink", .pink), ("White", .white)]
    var accentColor: Color { Settings.accents[min(max(accent, 0), Settings.accents.count - 1)].1 }
    var background: Color { graphite ? Color(white: 0.12) : .black }

    func bind<T>(_ kp: ReferenceWritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(get: { self[keyPath: kp] }, set: { self[keyPath: kp] = $0 })
    }
}

enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Launch at login failed: \(error)")
        }
    }
}

// MARK: - State

enum Tab: Int, CaseIterable {
    case home, calendar, clipboard, timer, controls, stats
    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .calendar: return "calendar"
        case .clipboard: return "doc.on.clipboard"
        case .timer: return "timer"
        case .controls: return "slider.horizontal.3"
        case .stats: return "gauge"
        }
    }
}

/// A short "live activity" shown in the notch wings: volume / brightness change, battery events.
struct HUD: Equatable {
    var symbol: String
    var text: String
    var value: Double?   // 0...1 → bar; nil → text only
    var tint: String     // "accent", "red", "green"
}

final class NotchState: ObservableObject {
    enum Player: String { case none = "", spotify = "Spotify", music = "Music", system = "System", browser = "Browser" }

    let settings = Settings()
    let pomodoro = Pomodoro()
    let clipboard = ClipboardHistory()
    let calendar = CalendarSource()

    @Published var expanded = false { didSet { if oldValue != expanded { onExpandChange?() } } }
    @Published var tab: Tab = .home
    @Published var notchSize = CGSize(width: 180, height: 32)
    @Published var track = ""
    @Published var artist = ""
    @Published var isPlaying = false
    @Published var player: Player = .none
    @Published var artwork: NSImage?
    @Published var shelf: [URL] = []
    @Published var battery = -1
    @Published var charging = false
    @Published var dropTargeted = false
    var dragOpened = false
    @Published var volume = 50
    @Published var brightness: Float = 0.5
    @Published var hud: HUD?
    @Published var weatherTemp = ""
    @Published var weatherDesc = ""
    @Published var weatherSymbol = ""
    @Published var cpu: Double = 0
    @Published var memUsed: Double = 0   // GB
    @Published var memTotal: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    @Published var diskFree: Double = 0  // GB
    @Published var diskTotal: Double = 0

    private var lastVolume = -1
    private var lastBrightness: Float = -1
    private var lastCharging: Bool?
    private var alertedLevels = Set<Int>()
    private var hudToken = 0
    private var weatherFetchedAt = Date.distantPast

    var onExpandChange: (() -> Void)?
    var isMouseInside: (() -> Bool)?
    var openSettings: (() -> Void)?
    private var timer: Timer?
    private var artworkURL = ""
    private var subs = Set<AnyCancellable>()

    init() {
        // The idle wings depend on the timer running; re-render the root when it changes.
        pomodoro.$running.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subs)
    }

    var hasMedia: Bool { player != .none && !track.isEmpty }
    var wide: Bool { hud != nil || (hasMedia && isPlaying) || pomodoro.running }

    func showHUD(_ h: HUD, seconds: Double = 1.6) {
        hudToken += 1
        let token = hudToken
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { hud = h }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self = self, self.hudToken == token else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { self.hud = nil }
        }
    }

    /// Volume / brightness changes and battery events → HUD in the notch wings.
    func checkLiveActivities() {
        guard settings.liveHUD else { return }
        let v = Volume.get()
        if lastVolume >= 0, v != lastVolume {
            showHUD(HUD(symbol: v == 0 ? "speaker.slash.fill" : v < 34 ? "speaker.wave.1.fill" : v < 67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill",
                        text: "\(v)%", value: Double(v) / 100, tint: "accent"))
        }
        lastVolume = v
        volume = v
        if Brightness.available {
            let b = Brightness.get()
            if lastBrightness >= 0, abs(b - lastBrightness) > 0.005 {
                showHUD(HUD(symbol: "sun.max.fill", text: "\(Int(b * 100))%", value: Double(b), tint: "accent"))
            }
            lastBrightness = b
            brightness = b
        }
        if let was = lastCharging, was != charging {
            showHUD(HUD(symbol: charging ? "bolt.fill" : "battery.50", text: charging ? "Charging" : "\(battery)% left",
                        value: nil, tint: charging ? "green" : "accent"), seconds: 2.5)
            if charging { alertedLevels.removeAll() }
        }
        lastCharging = charging
        if !charging, battery >= 0 {
            for level in [20, 10, 5] where battery <= level && !alertedLevels.contains(level) {
                alertedLevels.insert(level)
                showHUD(HUD(symbol: "battery.25", text: "Low · \(battery)%", value: nil, tint: "red"), seconds: 4)
                NSSound(named: "Funk")?.play()
            }
        }
    }

    func refreshWeather(force: Bool = false) {
        guard settings.showWeather, force || Date().timeIntervalSince(weatherFetchedAt) > 900 else { return }
        weatherFetchedAt = Date()
        Weather.fetch(city: settings.weatherCity) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, let r = result else { return }
                self.weatherTemp = "\(Int(r.temp.rounded()))°"
                self.weatherDesc = r.desc + " · " + r.city
                self.weatherSymbol = r.symbol
            }
        }
    }

    func refreshStats() {
        cpu = SystemStats.cpuUsage()
        memUsed = SystemStats.memoryUsedGB()
        let d = SystemStats.disk()
        diskFree = d.free
        diskTotal = d.total
    }
    var collapsedSize: CGSize {
        let pad = CGFloat(settings.hoverPadding)
        return CGSize(width: notchSize.width + 120 + pad * 2, height: notchSize.height + pad)
    }

    func setExpanded(_ on: Bool) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { expanded = on }
        if on {
            if settings.showCalendar { calendar.refresh() }
            refreshControls()
        }
    }

    func startPolling() {
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }

    private var tickCount = 0

    func tick() {
        // Ask the system first; apply as soon as the answer is in (no extra tick of delay).
        MediaRemote.refresh { [weak self] in self?.applyNowPlaying() }
        let b = Battery.read()
        battery = b.percent
        charging = b.charging
        checkLiveActivities()
        refreshWeather()
        if expanded && tab == .stats { refreshStats() }
        tickCount += 1
        if tickCount % 5 == 0 { writeDebug() }
    }

    /// ~/Desktop/NotchBar/debug.txt — what every source is reporting right now.
    func writeDebug() {
        var lines: [String] = []
        lines.append("time: \(Date())")
        lines.append("shown: player=\(player.rawValue) playing=\(isPlaying) track=\(track) artist=\(artist)")
        lines.append("accessibility trusted: \(AXIsProcessTrusted())")
        lines.append("mediaremote: \(MediaRemote.latest.map { "\($0.track) | \($0.artist) | playing=\($0.playing)" } ?? "nil") err=\(MediaRemote.lastError)")
        lines.append("applescript lastError: \(NowPlaying.lastError)")
        let pids = AudioActivity.activePIDs()
        let names = NSWorkspace.shared.runningApplications.filter { pids.contains($0.processIdentifier) }.compactMap { $0.localizedName }
        lines.append("coreaudio output apps: \(names)")
        lines.append("power assertions (\(PowerAssertions.lastDump.count)):")
        lines.append(contentsOf: PowerAssertions.lastDump)
        lines.append("ax dump (\(AXProbe.lastDump.count) lines):")
        lines.append(contentsOf: AXProbe.lastDump)
        let path = NSHomeDirectory() + "/Desktop/NotchBar/debug.txt"
        try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    func applyNowPlaying() {
        let info = NowPlaying.fetch()
        player = info.player
        isPlaying = info.playing
        track = info.track
        artist = info.artist
        if info.player == .system {
            // Artwork comes straight from the system now-playing info.
            if info.artworkURL != artworkURL { artworkURL = info.artworkURL; artwork = MediaRemote.latestArtwork }
            else if artwork == nil { artwork = MediaRemote.latestArtwork }
        } else if info.artworkURL != artworkURL {
            artworkURL = info.artworkURL
            artwork = nil
            if !info.artworkURL.isEmpty, let u = URL(string: info.artworkURL) {
                URLSession.shared.dataTask(with: u) { [weak self] data, _, _ in
                    guard let d = data, let img = NSImage(data: d) else { return }
                    DispatchQueue.main.async { if self?.artworkURL == info.artworkURL { self?.artwork = img } }
                }.resume()
            }
        }
    }

    func refreshControls() {
        volume = Volume.get()
        if Brightness.available { brightness = Brightness.get() }
    }

    func control(_ command: String) {
        NowPlaying.control(player, command)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.tick() }
    }

    func addFiles(_ urls: [URL]) {
        for u in urls where !shelf.contains(u) { shelf.append(u) }
    }

    /// Interactive screenshot (like ⇧⌘4); the file lands on the Desktop and in the shelf.
    func takeScreenshot() {
        setExpanded(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            let path = NSHomeDirectory() + "/Desktop/Screenshot \(f.string(from: Date())).png"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-i", path]
            p.terminationHandler = { _ in
                guard FileManager.default.fileExists(atPath: path) else { return }
                DispatchQueue.main.async { self?.addFiles([URL(fileURLWithPath: path)]) }
            }
            try? p.run()
        }
    }
}

// MARK: - Pomodoro timer

final class Pomodoro: ObservableObject {
    @Published var remaining = 25 * 60
    @Published var running = false
    @Published var onBreak = false
    @Published var workMinutes = 25 { didSet { if !running && !onBreak { remaining = workMinutes * 60 } } }
    @Published var breakMinutes = 5 { didSet { if !running && onBreak { remaining = breakMinutes * 60 } } }
    private var timer: Timer?

    var label: String { String(format: "%02d:%02d", remaining / 60, remaining % 60) }

    func toggle() { running ? pause() : start() }
    func start() {
        running = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }
    func pause() { running = false; timer?.invalidate() }
    func reset() { pause(); onBreak = false; remaining = workMinutes * 60 }

    private func tick() {
        if remaining > 0 { remaining -= 1 }
        if remaining == 0 {
            onBreak.toggle()
            remaining = (onBreak ? breakMinutes : workMinutes) * 60
            NSSound(named: "Glass")?.play()
        }
    }
}

// MARK: - Clipboard history

final class ClipboardHistory: ObservableObject {
    @Published var items: [String] = UserDefaults.standard.stringArray(forKey: "clipboard") ?? []
    private var lastCount = NSPasteboard.general.changeCount
    private var timer: Timer?

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.check() }
    }

    private func check() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastCount else { return }
        lastCount = pb.changeCount
        guard let s = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return }
        items.removeAll { $0 == s }
        items.insert(s, at: 0)
        if items.count > 25 { items.removeLast(items.count - 25) }
        save()
    }

    func copy(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        lastCount = pb.changeCount
    }

    func remove(_ s: String) { items.removeAll { $0 == s }; save() }
    func clear() { items.removeAll(); save() }
    private func save() { UserDefaults.standard.set(items, forKey: "clipboard") }
}

// MARK: - Calendar (EventKit)

final class CalendarSource: ObservableObject {
    @Published var events: [EKEvent] = []
    @Published var denied = false
    private let store = EKEventStore()

    func refresh() {
        let done: (Bool) -> Void = { ok in
            DispatchQueue.main.async {
                self.denied = !ok
                if ok { self.load() }
            }
        }
        if #available(macOS 14.0, *) {
            store.requestFullAccessToEvents { ok, _ in done(ok) }
        } else {
            store.requestAccess(to: .event) { ok, _ in done(ok) }
        }
    }

    private func load() {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        guard let end = cal.date(byAdding: .day, value: 1, to: start) else { return }
        let pred = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        events = store.events(matching: pred).sorted { $0.startDate < $1.startDate }
    }
}

// MARK: - Volume / brightness

enum Volume {
    static func get() -> Int {
        Int(NowPlaying.run("output volume of (get volume settings)") ?? "") ?? 50
    }
    static func set(_ v: Int) { _ = NowPlaying.run("set volume output volume \(v)") }
}

enum Brightness {
    private typealias GetFn = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (UInt32, Float) -> Int32
    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getFn: GetFn? = {
        guard let h = handle, let s = dlsym(h, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(s, to: GetFn.self)
    }()
    private static let setFn: SetFn? = {
        guard let h = handle, let s = dlsym(h, "DisplayServicesSetBrightness") else { return nil }
        return unsafeBitCast(s, to: SetFn.self)
    }()
    static var available: Bool { getFn != nil && setFn != nil }
    static func get() -> Float {
        var v: Float = 0.5
        _ = getFn?(CGMainDisplayID(), &v)
        return v
    }
    static func set(_ v: Float) { _ = setFn?(CGMainDisplayID(), v) }
}

// MARK: - System-wide now playing (MediaRemote private framework; same source as Control Center)

// Recent macOS refuses MediaRemote to third-party apps, so the query runs inside /usr/bin/perl
// (Apple-signed) via a tiny dylib in our Resources folder (mradapter.m). ~50 ms per call.
enum MediaRemote {
    static var latest: NowPlaying.Info?
    static var latestArtwork: NSImage?
    static var lastError = ""
    private static var busy = false
    private static var artworkKey = ""

    private static var dylib: String? { Bundle.main.path(forResource: "mradapter", ofType: "dylib") }

    static var available: Bool { dylib != nil }

    /// Runs the helper off the main thread; `done` is called on the main thread once the
    /// result is in (or at once if the helper isn't available / already running).
    static func refresh(_ done: @escaping () -> Void) {
        guard !busy, let lib = dylib else { done(); return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let data = runAdapter(lib, env: [:])
            DispatchQueue.main.async {
                busy = false
                parse(data)
                done()
            }
        }
    }

    static func sendCommand(_ code: Int) {
        guard let lib = dylib else { return }
        DispatchQueue.global(qos: .userInitiated).async { _ = runAdapter(lib, env: ["MR_CMD": "\(code)"]) }
    }

    private static func runAdapter(_ lib: String, env: [String: String]) -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", "require DynaLoader; DynaLoader::dl_load_file($ARGV[0], 1) or exit 1; sleep 3;", lib]
        var e = ProcessInfo.processInfo.environment
        env.forEach { e[$0.key] = $0.value }
        p.environment = e
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return Data() }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return out
    }

    private static func parse(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            lastError = data.isEmpty ? "helper gave no output" : "helper: bad output"
            latest = nil
            return
        }
        if let err = obj["error"] as? String { lastError = "helper: " + err; latest = nil; return }
        guard let title = obj["title"] as? String, !title.isEmpty else {
            lastError = ""
            latest = nil
            latestArtwork = nil
            return
        }
        let rate = (obj["rate"] as? NSNumber)?.doubleValue ?? 0
        let playing = (obj["playing"] as? Bool) ?? (rate > 0)
        let artist = obj["artist"] as? String ?? ""
        let key = "mr:" + title + "|" + artist
        if key != artworkKey || latestArtwork == nil {
            artworkKey = key
            if let b64 = obj["artwork"] as? String, let d = Data(base64Encoded: b64) { latestArtwork = NSImage(data: d) }
            else { latestArtwork = nil }
        }
        latest = NowPlaying.Info(player: .system, playing: playing, track: title, artist: artist, artworkURL: key)
        lastError = ""
    }
}

// MARK: - Which apps are really outputting audio right now (CoreAudio, macOS 14+)

enum AudioActivity {
    /// PIDs of processes currently running audio output, plus their ancestors (browser helpers
    /// play audio in a child process, so we map them back to the app).
    static func activePIDs() -> Set<pid_t> {
        guard #available(macOS 14.0, *) else { return [] }
        var result = Set<pid_t>()
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        for id in ids {
            var runAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var rs = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &runAddr, 0, nil, &rs, &running) == noErr, running != 0 else { continue }
            var pidAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var pid: pid_t = 0
            var ps = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(id, &pidAddr, 0, nil, &ps, &pid) == noErr, pid > 0 else { continue }
            var p = pid
            for _ in 0..<6 where p > 1 { // walk up to the owning app
                result.insert(p)
                p = parent(of: p)
            }
        }
        return result
    }

    static func parent(of pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }
}

// MARK: - Media power assertions (no permission needed)
// A browser playing video/audio holds a "Video Wake Lock" / "audio playing" power assertion and
// drops it the moment playback pauses. IOPMCopyAssertionsByProcess is public API.

enum PowerAssertions {
    static var lastDump: [String] = []

    /// PIDs (plus their ancestors) that currently hold a media-related power assertion.
    static func mediaPIDs() -> Set<pid_t>? {
        var ref: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&ref) == kIOReturnSuccess, let dict = ref?.takeRetainedValue() as NSDictionary? else { return nil }
        var result = Set<pid_t>()
        var dump: [String] = []
        for (key, value) in dict {
            guard let pid = (key as? NSNumber)?.int32Value, let list = value as? [[String: Any]] else { continue }
            for a in list {
                let name = (a[kIOPMAssertionNameKey as String] as? String) ?? (a["AssertName"] as? String) ?? ""
                let type = (a[kIOPMAssertionTypeKey as String] as? String) ?? (a["AssertType"] as? String) ?? ""
                let details = (a[kIOPMAssertionDetailsKey as String] as? String) ?? (a["Details"] as? String) ?? ""
                let text = (name + " " + details).lowercased()
                if dump.count < 40 { dump.append("pid \(pid): \(type) — \(name) \(details) [keys: \(a.keys.sorted().joined(separator: ","))]") }
                if text.contains("video") || text.contains("audio") || text.contains("playing") || text.contains("media") {
                    var p = pid
                    for _ in 0..<6 where p > 1 { result.insert(p); p = AudioActivity.parent(of: p) }
                }
            }
        }
        lastDump = dump
        return result
    }
}

// MARK: - Browser tab "Audio playing" indicator via Accessibility (exact; needs Accessibility permission once)

enum AXProbe {
    private static var promptedOnce = false

    static var trusted: Bool {
        if AXIsProcessTrusted() { return true }
        if !promptedOnce {
            promptedOnce = true
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        return false
    }

    static var lastDump: [String] = []

    /// true/false = a tab of this app is / is not currently marked "audio playing"; nil = can't tell.
    static func browserAudible(pid: pid_t) -> Bool? {
        guard trusted else { return nil }
        var dump: [String] = []
        defer { lastDump = dump }
        let app = AXUIElementCreateApplication(pid)
        var windows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
              let list = windows as? [AXUIElement] else { return nil }
        var sawTab = false
        var audible = false
        var visited = 0
        func str(_ el: AXUIElement, _ attr: String) -> String {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return "" }
            return (v as? String) ?? ""
        }
        func visit(_ el: AXUIElement, _ depth: Int) {
            if audible || depth > 14 || visited > 4000 { return }
            visited += 1
            let role = str(el, kAXRoleAttribute)
            if role == "AXWebArea" { return } // page content: too big, and not what we need
            let text = (str(el, kAXTitleAttribute) + " | " + str(el, kAXDescriptionAttribute) + " | " +
                        str(el, kAXHelpAttribute) + " | " + str(el, kAXValueAttribute))
            let lower = text.lowercased()
            if lower.contains("youtube") || lower.contains("audio") || lower.contains("playing") || lower.contains("mute") {
                if dump.count < 80 { dump.append("d\(depth) \(role) \(str(el, kAXSubroleAttribute)): \(text)") }
            }
            if lower.contains("youtube") { sawTab = true }
            if lower.contains("audio playing") || lower.contains("playing audio") || lower.contains("audio is playing") {
                audible = true
                return
            }
            var kids: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success,
                  let children = kids as? [AXUIElement] else { return }
            for c in children { visit(c, depth + 1) }
        }
        for w in list { visit(w, 0) }
        if audible { return true }
        return sawTab ? false : nil
    }
}

// MARK: - Media keys (work with any player: YouTube in a browser, Music, Spotify, VLC...)

enum MediaKey {
    static let playPause: Int32 = 16, next: Int32 = 17, previous: Int32 = 18

    static func press(_ key: Int32) {
        func post(_ down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = Int((key << 16) | ((down ? 0xa : 0xb) << 8))
            if let ev = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1) {
                ev.cgEvent?.post(tap: .cghidEventTap)
            }
        }
        post(true)
        post(false)
    }
}

// MARK: - Now playing via AppleScript (Spotify + Apple Music) with browser fallback

enum NowPlaying {
    struct Info {
        var player: NotchState.Player = .none
        var playing = false
        var track = ""
        var artist = ""
        var artworkURL = ""
    }

    private static var cache: [String: NSAppleScript] = [:]
    static var lastError = ""

    static func running(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    static func run(_ source: String) -> String? {
        let script: NSAppleScript
        if let c = cache[source] {
            script = c
        } else {
            guard let s = NSAppleScript(source: source) else { return nil }
            var compileError: NSDictionary?
            s.compileAndReturnError(&compileError)
            cache[source] = s
            script = s
        }
        var error: NSDictionary?
        let out = script.executeAndReturnError(&error)
        if let e = error {
            let num = e[NSAppleScript.errorNumber] as? Int ?? 0
            let msg = e[NSAppleScript.errorMessage] as? String ?? e[NSAppleScript.errorBriefMessage] as? String ?? "unknown"
            lastError = "AppleScript \(num): \(msg)"
            return nil
        }
        return out.stringValue
    }

    static let spotifyScript = """
    set playFlag to "0"
    set trackName to ""
    set artistName to ""
    set artURL to ""
    tell application "Spotify"
        if player state is playing then
            set playFlag to "1"
        end if
        try
            set trackName to name of current track
            set artistName to artist of current track
            set artURL to artwork url of current track
        end try
    end tell
    return playFlag & "||" & trackName & "||" & artistName & "||" & artURL
    """

    static let musicScript = """
    set playFlag to "0"
    set trackName to ""
    set artistName to ""
    tell application "Music"
        if player state is playing then
            set playFlag to "1"
        end if
        try
            set trackName to name of current track
            set artistName to artist of current track
        end try
    end tell
    return playFlag & "||" & trackName & "||" & artistName & "||"
    """

    // Browsers (by app name, matched against what's actually running): find a YouTube tab.
    // Chromium browsers (Chrome, Comet, Brave, Edge, Arc) share Chrome's AppleScript dictionary.
    static let browserNames = ["Comet", "Google Chrome", "Brave Browser", "Microsoft Edge", "Arc", "Safari"]

    // Returns "title||url" of the first YouTube tab (plain tab access only, works in every browser).
    static func browserScript(_ name: String) -> String {
        let titleWord = name == "Safari" ? "name" : "title"
        return """
        tell application "\(name)"
            repeat with w in windows
                repeat with t in tabs of w
                    set n to \(titleWord) of t
                    if n ends with " - YouTube" or n ends with " - YouTube Music" then return n & "||" & (URL of t)
                end repeat
            end repeat
        end tell
        return ""
        """
    }

    // Separate script: runs JavaScript in that tab. Fails (and is ignored) when the browser has no
    // such command or "Allow JavaScript from Apple Events" is off.
    static func browserJSScript(_ name: String, _ js: String) -> String {
        let safari = name == "Safari"
        let titleWord = safari ? "name" : "title"
        let exec = safari ? "do JavaScript \"\(js)\" in t" : "execute t javascript \"\(js)\""
        return """
        tell application "\(name)"
            repeat with w in windows
                repeat with t in tabs of w
                    set n to \(titleWord) of t
                    if n ends with " - YouTube" or n ends with " - YouTube Music" then return (\(exec)) as text
                end repeat
            end repeat
        end tell
        return ""
        """
    }

    // Browsers where the JS route failed, with the tick count at which to try again
    // (permission may be granted or the Developer option switched on later).
    private static var jsRetryAt: [String: Int] = [:]
    private static var ticks = 0
    private static var jsBroken: Set<String> { Set(jsRetryAt.filter { $0.value > ticks }.keys) }

    static func pageState(_ name: String) -> String {
        ticks += 1
        if let at = jsRetryAt[name], at > ticks { return "?" }
        let js = "(function(){var v=document.querySelector('video');return v?(v.paused?'0':'1'):'?';})()"
        let saved = lastError
        guard let out = run(browserJSScript(name, js)) else {
            jsRetryAt[name] = ticks + 15 // try again in ~15 s
            lastError = saved // not an error worth showing; the audio fallback covers it
            return "?"
        }
        jsRetryAt[name] = nil
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanTitle(_ raw: String) -> String {
        var title = raw
        for suffix in [" - YouTube Music", " - YouTube"] where title.hasSuffix(suffix) {
            title = String(title.dropLast(suffix.count))
        }
        // YouTube prefixes the tab title with the notification count: "(17) Song name".
        if let r = title.range(of: #"^\(\d+\)\s*"#, options: .regularExpression) { title.removeSubrange(r) }
        return title
    }

    /// A YouTube tab in a running browser. `playing` is true only when that browser is really
    /// outputting audio right now (CoreAudio), never guessed from the page title.
    static var lastBrowser = ""

    /// Drive the YouTube tab directly (play/pause/next/prev) via JavaScript; falls back to media keys.
    static func browserControl(_ command: String) {
        let js: String
        switch command {
        case "next track": js = "(function(){var b=document.querySelector('.ytp-next-button');if(b){b.click();return '1'}return '0'})()"
        case "previous track": js = "(function(){var b=document.querySelector('.ytp-prev-button');var v=document.querySelector('video');if(b&&!b.hasAttribute('aria-disabled')){b.click();return '1'}if(v){v.currentTime=0;return '1'}return '0'})()"
        default: js = "(function(){var v=document.querySelector('video');if(!v)return '0';if(v.paused){v.play()}else{v.pause()}return '1'})()"
        }
        let name = lastBrowser
        let saved = lastError
        let ok = !name.isEmpty && !jsBroken.contains(name) && run(browserJSScript(name, js)) == "1"
        lastError = saved
        if !ok {
            switch command {
            case "next track": MediaKey.press(MediaKey.next)
            case "previous track": MediaKey.press(MediaKey.previous)
            default: MediaKey.press(MediaKey.playPause)
            }
        }
    }

    static func browserInfo(activeAudio: Set<pid_t>) -> Info? {
        var paused: Info?
        for app in NSWorkspace.shared.runningApplications {
            guard let name = app.localizedName, browserNames.contains(name) else { continue }
            guard let out = run(browserScript(name)), !out.isEmpty else { continue }
            lastBrowser = name
            let parts = out.components(separatedBy: "||")
            let title = cleanTitle(parts[0])
            let url = parts.count > 1 ? parts[1] : ""
            let flag = pageState(name)
            var art = ""
            if let id = youtubeID(url) { art = "https://i.ytimg.com/vi/\(id)/mqdefault.jpg" }
            let playing: Bool
            let via: String
            switch flag {
            case "1": playing = true; via = "page"                      // exact, from the page itself
            case "0": playing = false; via = "page"
            default:
                if let wake = PowerAssertions.mediaPIDs() {
                    playing = wake.contains(app.processIdentifier); via = "wake" // video/audio wake lock held only while playing
                } else if let ax = AXProbe.browserAudible(pid: app.processIdentifier) {
                    playing = ax; via = "tab"                               // the tab's own "audio playing" indicator
                } else {
                    playing = activeAudio.contains(app.processIdentifier); via = "audio" // coarse fallback
                }
            }
            let info = Info(player: .browser, playing: playing, track: title,
                            artist: (parts[0].hasSuffix("Music") ? "YouTube Music" : "YouTube") + " · " + name + " · " + via,
                            artworkURL: art)
            if info.playing { return info }
            if paused == nil { paused = info }
        }
        return paused
    }

    static func youtubeID(_ url: String) -> String? {
        guard let u = URL(string: url), let host = u.host else { return nil }
        if host.contains("youtu.be") { return u.pathComponents.dropFirst().first }
        if let q = URLComponents(string: url)?.queryItems?.first(where: { $0.name == "v" })?.value { return q }
        if u.path.hasPrefix("/shorts/") || u.path.hasPrefix("/embed/") { return u.pathComponents.last }
        return nil
    }

    static func fetch() -> Info {
        // 1. System-wide now playing (YouTube in any browser, Music, Spotify, VLC, podcasts...).
        //    Its play state comes from the system itself, so nothing here is guessed.
        let sys = MediaRemote.latest
        if let s = sys, s.playing { return s }

        // 2. Spotify / Apple Music asked directly (used when the system reports nothing playing).
        let candidates: [(NotchState.Player, String, String)] = [
            (.spotify, "com.spotify.client", spotifyScript),
            (.music, "com.apple.Music", musicScript),
        ]
        var paused: Info?
        for (player, bundle, script) in candidates where running(bundle) {
            guard let out = run(script) else { continue }
            let parts = out.components(separatedBy: "||")
            guard parts.count >= 4 else { continue }
            let info = Info(player: player, playing: parts[0] == "1",
                            track: parts[1], artist: parts[2], artworkURL: parts[3])
            if info.playing { return info }
            if paused == nil, !info.track.isEmpty { paused = info }
        }

        // 3. YouTube in a browser that doesn't report to macOS (e.g. Comet): title from the tab,
        //    play state from whether that browser is really outputting audio.
        let browser = browserInfo(activeAudio: AudioActivity.activePIDs())
        if let b = browser, b.playing { return b }

        // 4. Nothing is playing: show the last known (paused) item, system first.
        return sys ?? paused ?? browser ?? Info()
    }

    static func control(_ player: NotchState.Player, _ command: String) {
        switch player {
        case .none:
            return
        case .spotify, .music:
            _ = run("tell application \"\(player.rawValue)\" to \(command)")
        case .system:
            switch command {
            case "next track": MediaRemote.sendCommand(4)
            case "previous track": MediaRemote.sendCommand(5)
            default: MediaRemote.sendCommand(2)
            }
        case .browser:
            browserControl(command)
        }
    }
}

// MARK: - Battery via IOKit

enum Battery {
    static func read() -> (percent: Int, charging: Bool) {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() else { return (-1, false) }
        for source in sources as NSArray {
            guard let desc = IOPSGetPowerSourceDescription(snapshot, source as CFTypeRef)?
                    .takeUnretainedValue() as? [String: Any] else { continue }
            let percent = desc[kIOPSCurrentCapacityKey] as? Int ?? -1
            let charging = desc[kIOPSIsChargingKey] as? Bool ?? false
            return (percent, charging)
        }
        return (-1, false)
    }
}

// MARK: - Weather (Open-Meteo, free, no key)

enum Weather {
    struct Result { var temp: Double; var desc: String; var symbol: String; var city: String }

    static func fetch(city: String, _ done: @escaping (Result?) -> Void) {
        let q = city.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? city
        guard let geo = URL(string: "https://geocoding-api.open-meteo.com/v1/search?name=\(q)&count=1&language=en") else { done(nil); return }
        URLSession.shared.dataTask(with: geo) { data, _, _ in
            guard let d = data, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let first = (obj["results"] as? [[String: Any]])?.first,
                  let lat = first["latitude"] as? Double, let lon = first["longitude"] as? Double else { done(nil); return }
            let name = first["name"] as? String ?? city
            guard let url = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=temperature_2m,weather_code") else { done(nil); return }
            URLSession.shared.dataTask(with: url) { data, _, _ in
                guard let d = data, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let cur = obj["current"] as? [String: Any],
                      let t = cur["temperature_2m"] as? Double else { done(nil); return }
                let code = cur["weather_code"] as? Int ?? 0
                let (desc, sym) = describe(code)
                done(Result(temp: t, desc: desc, symbol: sym, city: name))
            }.resume()
        }.resume()
    }

    static func describe(_ code: Int) -> (String, String) {
        switch code {
        case 0: return ("Clear", "sun.max.fill")
        case 1, 2: return ("Partly cloudy", "cloud.sun.fill")
        case 3: return ("Overcast", "cloud.fill")
        case 45, 48: return ("Fog", "cloud.fog.fill")
        case 51...57: return ("Drizzle", "cloud.drizzle.fill")
        case 61...67, 80...82: return ("Rain", "cloud.rain.fill")
        case 71...77, 85, 86: return ("Snow", "cloud.snow.fill")
        case 95...99: return ("Thunderstorm", "cloud.bolt.rain.fill")
        default: return ("Cloudy", "cloud.fill")
        }
    }
}

// MARK: - System stats (CPU, memory, disk)

enum SystemStats {
    private static var prevTicks: (UInt64, UInt64, UInt64, UInt64)?

    static func cpuUsage() -> Double {
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        var info = host_cpu_load_info()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return 0 }
        let t = (UInt64(info.cpu_ticks.0), UInt64(info.cpu_ticks.1), UInt64(info.cpu_ticks.2), UInt64(info.cpu_ticks.3))
        defer { prevTicks = t }
        guard let p = prevTicks else { return 0 }
        let user = Double(t.0 &- p.0), sys = Double(t.1 &- p.1), idle = Double(t.2 &- p.2), nice = Double(t.3 &- p.3)
        let total = user + sys + idle + nice
        return total > 0 ? (user + sys + nice) / total * 100 : 0
    }

    static func memoryUsedGB() -> Double {
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        var stats = vm_statistics64()
        let r = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard r == KERN_SUCCESS else { return 0 }
        let page = Double(vm_kernel_page_size)
        let used = (Double(stats.active_count) + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page
        return used / 1_073_741_824
    }

    static func disk() -> (free: Double, total: Double) {
        let url = URL(fileURLWithPath: "/")
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        let free = Double(v?.volumeAvailableCapacityForImportantUsage ?? 0) / 1_000_000_000
        let total = Double(v?.volumeTotalCapacity ?? 0) / 1_000_000_000
        return (free, total)
    }
}

// MARK: - Root view

struct NotchView: View {
    @ObservedObject var state: NotchState
    @ObservedObject var settings: Settings

    var cornerRadius: CGFloat {
        if state.expanded { return 20 }
        if state.wide { return state.notchSize.height / 2 }
        return 0
    }

    var hoverSize: CGSize { state.expanded ? NotchPanel.expandedSize : state.collapsedSize }

    /// The black island's size: this is what animates (stretch from notch → card and back).
    var shapeSize: CGSize {
        if state.expanded { return NotchPanel.expandedSize }
        let n = state.notchSize
        return CGSize(width: state.wide ? n.width + 120 : n.width, height: n.height)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                Color.black.opacity(0.001) // near-invisible hover zone, keeps the window hit-testable
                    .frame(width: hoverSize.width, height: hoverSize.height)
                ZStack(alignment: .top) {
                    settings.background
                    if state.expanded {
                        ExpandedView(state: state, settings: settings)
                            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                    } else {
                        CollapsedView(state: state, pomodoro: state.pomodoro, settings: settings)
                            .transition(.opacity)
                    }
                }
                .frame(width: shapeSize.width, height: shapeSize.height)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: cornerRadius,
                                                  bottomTrailingRadius: cornerRadius, topTrailingRadius: 0))
                .animation(.spring(response: 0.42, dampingFraction: 0.82), value: state.expanded)
                .animation(.spring(response: 0.32, dampingFraction: 0.8), value: state.wide)
            }
            .contentShape(Rectangle())
            .onHover { inside in
                if !settings.clickToOpen { state.setExpanded(inside) }
            }
            .onTapGesture {
                if settings.clickToOpen && !state.expanded { state.setExpanded(true) }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: state.dropTargeted) { targeted in
            if targeted {
                state.tab = .home
                state.setExpanded(true)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if !state.dropTargeted, !(state.isMouseInside?() ?? false) { state.setExpanded(false) }
                }
            }
        }
    }
}

// MARK: - Collapsed (idle) view

struct CollapsedView: View {
    @ObservedObject var state: NotchState
    @ObservedObject var pomodoro: Pomodoro
    @ObservedObject var settings: Settings

    func hudColor(_ h: HUD) -> Color {
        switch h.tint {
        case "red": return .red
        case "green": return .green
        default: return settings.accentColor
        }
    }

    var body: some View {
        let n = state.notchSize
        let music = state.hasMedia && state.isPlaying
        let wide = state.hud != nil || music || pomodoro.running
        HStack(spacing: 0) {
            if let h = state.hud {
                // Live activity: icon left of the notch, bar or text right of it.
                Image(systemName: h.symbol).font(.system(size: 13, weight: .semibold))
                    .foregroundColor(hudColor(h)).padding(.leading, 12)
                Spacer(minLength: 0)
                Color.clear.frame(width: n.width, height: n.height)
                Spacer(minLength: 0)
                if let v = h.value {
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule().fill(hudColor(h)).frame(width: 44 * max(0, min(1, v)))
                    }
                    .frame(width: 44, height: 5).padding(.trailing, 12)
                } else {
                    Text(h.text).font(.system(size: 10, weight: .semibold)).foregroundColor(hudColor(h))
                        .lineLimit(1).padding(.trailing, 10)
                }
            } else if wide {
                if music {
                    ArtworkView(image: state.artwork, size: n.height - 12).padding(.leading, 10)
                } else {
                    Image(systemName: "timer").font(.system(size: 12)).foregroundColor(settings.accentColor).padding(.leading, 12)
                }
                Spacer(minLength: 0)
                Color.clear.frame(width: n.width, height: n.height) // the physical notch
                Spacer(minLength: 0)
                if music {
                    EqualizerBars(color: settings.accentColor).frame(width: 20, height: n.height - 16).padding(.trailing, 12)
                } else {
                    Text(pomodoro.label).font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white).padding(.trailing, 10)
                }
            } else {
                Color.clear.frame(width: n.width, height: n.height) // the physical notch
            }
        }
        .frame(width: wide ? n.width + 120 : n.width, height: n.height)
    }
}

// MARK: - Expanded card

struct ExpandedView: View {
    @ObservedObject var state: NotchState
    @ObservedObject var settings: Settings

    var body: some View {
        VStack(spacing: 8) {
            Group {
                switch state.tab {
                case .home: HomeTab(state: state, settings: settings)
                case .calendar: CalendarTab(cal: state.calendar, settings: settings)
                case .clipboard: ClipboardTab(clip: state.clipboard, settings: settings)
                case .timer: TimerTab(pomodoro: state.pomodoro, settings: settings)
                case .controls: ControlsTab(state: state, settings: settings)
                case .stats: StatsTab(state: state, settings: settings)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            TabBar(state: state, settings: settings)
        }
        .padding(.horizontal, 16)
        .padding(.top, state.notchSize.height + 6)
        .padding(.bottom, 10)
        .frame(width: NotchPanel.expandedSize.width, height: NotchPanel.expandedSize.height)
        .foregroundColor(.white)
    }
}

struct TabBar: View {
    @ObservedObject var state: NotchState
    @ObservedObject var settings: Settings

    var tabs: [Tab] {
        Tab.allCases.filter {
            switch $0 {
            case .home: return true
            case .calendar: return settings.showCalendar
            case .clipboard: return settings.showClipboard
            case .timer: return settings.showTimer
            case .controls: return settings.showControls
            case .stats: return settings.showStats
            }
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(tabs, id: \.rawValue) { t in
                Button { state.tab = t } label: {
                    Image(systemName: t.icon)
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 34, height: 26)
                        .background(RoundedRectangle(cornerRadius: 8)
                            .fill(state.tab == t ? settings.accentColor.opacity(0.25) : Color.white.opacity(0.06)))
                        .foregroundColor(state.tab == t ? settings.accentColor : .white.opacity(0.8))
                }
                .buttonStyle(.plain)
            }
            Spacer()
            if settings.showScreenshot {
                iconButton("camera.viewfinder", help: "Screenshot") { state.takeScreenshot() }
            }
            iconButton("gearshape", help: "Settings") { state.openSettings?() }
        }
    }

    func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 34, height: 26)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
                .foregroundColor(.white.opacity(0.8))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: Home tab

struct HomeTab: View {
    @ObservedObject var state: NotchState
    @ObservedObject var settings: Settings

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                ArtworkView(image: state.artwork, size: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text(state.hasMedia ? state.track : "Nothing playing")
                        .font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(state.hasMedia ? state.artist : subtitleWhenIdle)
                        .font(.system(size: 12)).foregroundColor(.gray).lineLimit(2)
                    HStack(spacing: 20) {
                        control("backward.fill") { state.control("previous track") }
                        control(state.isPlaying ? "pause.fill" : "play.fill", size: 20) { state.control("playpause") }
                        control("forward.fill") { state.control("next track") }
                    }
                    .padding(.top, 2)
                    .opacity(state.player == .none ? 0.35 : 1)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    ClockView()
                    if state.battery >= 0 {
                        HStack(spacing: 4) {
                            Image(systemName: state.charging ? "battery.100.bolt" : batteryIcon)
                                .foregroundColor(state.battery <= 20 && !state.charging ? .red : .white)
                            Text("\(state.battery)%").font(.system(size: 12, weight: .medium))
                        }
                    }
                    if settings.showWeather, !state.weatherTemp.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: state.weatherSymbol).font(.system(size: 11)).foregroundColor(settings.accentColor)
                            Text(state.weatherTemp).font(.system(size: 12, weight: .semibold))
                        }
                        .help(state.weatherDesc)
                        Text(state.weatherDesc).font(.system(size: 10)).foregroundColor(.gray).lineLimit(1)
                    }
                }
            }
            ShelfView(state: state, settings: settings)
        }
    }

    var batteryIcon: String {
        state.battery > 75 ? "battery.100" : state.battery > 50 ? "battery.75" : state.battery > 25 ? "battery.50" : "battery.25"
    }

    var subtitleWhenIdle: String {
        let errs = [MediaRemote.lastError, NowPlaying.lastError].filter { !$0.isEmpty }
        return errs.isEmpty ? "Play something — Music, Spotify, YouTube…" : errs.joined(separator: " · ")
    }

    func control(_ symbol: String, size: CGFloat = 15, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size)).frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ShelfView: View {
    @ObservedObject var state: NotchState
    @ObservedObject var settings: Settings

    var body: some View {
        HStack(spacing: 10) {
            if state.shelf.isEmpty {
                Image(systemName: "tray.and.arrow.down").foregroundColor(.gray)
                Text(state.dropTargeted ? "Drop to keep it here" : "Drop files here — drag them out later")
                    .font(.system(size: 12)).foregroundColor(.gray)
                Spacer()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(state.shelf, id: \.self) { url in
                            VStack(spacing: 2) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                    .resizable().frame(width: 34, height: 34)
                                Text(url.lastPathComponent).font(.system(size: 9)).lineLimit(1).frame(width: 60)
                            }
                            .onDrag { NSItemProvider(object: url as NSURL) }
                            .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
                            .help(url.path)
                        }
                    }
                }
                Button { state.shelf.removeAll() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(.gray)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(height: 56)
        .padding(.horizontal, 10)
        .background(RoundedRectangle(cornerRadius: 12)
            .fill(state.dropTargeted ? settings.accentColor.opacity(0.25) : Color.white.opacity(0.08)))
    }
}

// MARK: Calendar tab

struct CalendarTab: View {
    @ObservedObject var cal: CalendarSource
    @ObservedObject var settings: Settings

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(Date(), format: .dateTime.weekday(.wide).day().month(.wide))
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { cal.refresh() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.plain)
            }
            if cal.denied {
                Text("Allow calendar access: System Settings → Privacy & Security → Calendars")
                    .font(.system(size: 12)).foregroundColor(.gray)
                Spacer()
            } else if cal.events.isEmpty {
                Text("No events today 🎉").font(.system(size: 12)).foregroundColor(.gray)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(cal.events, id: \.calendarItemIdentifier) { e in
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color(e.calendar?.color ?? .systemBlue)).frame(width: 3, height: 26)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(e.title ?? "Untitled").font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    Text(e.isAllDay ? "All day" : timeRange(e)).font(.system(size: 10)).foregroundColor(.gray)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 3).padding(.horizontal, 8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
                        }
                    }
                }
            }
        }
    }

    func timeRange(_ e: EKEvent) -> String {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return "\(f.string(from: e.startDate)) – \(f.string(from: e.endDate))"
    }
}

// MARK: Clipboard tab

struct ClipboardTab: View {
    @ObservedObject var clip: ClipboardHistory
    @ObservedObject var settings: Settings

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Clipboard history").font(.system(size: 13, weight: .semibold))
                Spacer()
                if !clip.items.isEmpty {
                    Button("Clear") { clip.clear() }.buttonStyle(.plain).font(.system(size: 11)).foregroundColor(.gray)
                }
            }
            if clip.items.isEmpty {
                Text("Copy something — it shows up here. Click an item to copy it back.")
                    .font(.system(size: 12)).foregroundColor(.gray)
                Spacer()
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 4) {
                        ForEach(clip.items, id: \.self) { s in
                            HStack {
                                Text(s.replacingOccurrences(of: "\n", with: " ⏎ "))
                                    .font(.system(size: 11)).lineLimit(1)
                                Spacer()
                                Button { clip.remove(s) } label: { Image(systemName: "xmark").font(.system(size: 9)) }
                                    .buttonStyle(.plain).foregroundColor(.gray)
                            }
                            .padding(.vertical, 5).padding(.horizontal, 8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.06)))
                            .contentShape(Rectangle())
                            .onTapGesture { clip.copy(s) }
                            .help("Click to copy")
                        }
                    }
                }
            }
        }
    }
}

// MARK: Timer tab

struct TimerTab: View {
    @ObservedObject var pomodoro: Pomodoro
    @ObservedObject var settings: Settings

    var body: some View {
        HStack(spacing: 24) {
            VStack(spacing: 4) {
                Text(pomodoro.onBreak ? "BREAK" : "FOCUS")
                    .font(.system(size: 10, weight: .bold)).foregroundColor(settings.accentColor)
                Text(pomodoro.label)
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .monospacedDigit()
                HStack(spacing: 12) {
                    Button { pomodoro.toggle() } label: {
                        Label(pomodoro.running ? "Pause" : "Start", systemImage: pomodoro.running ? "pause.fill" : "play.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 14).padding(.vertical, 6)
                            .background(Capsule().fill(settings.accentColor.opacity(0.3)))
                    }
                    .buttonStyle(.plain)
                    Button { pomodoro.reset() } label: {
                        Image(systemName: "arrow.counterclockwise").padding(8)
                            .background(Circle().fill(Color.white.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 10) {
                Stepper("Focus: \(pomodoro.workMinutes) min", value: Binding(
                    get: { pomodoro.workMinutes }, set: { pomodoro.workMinutes = $0 }), in: 5...90, step: 5)
                Stepper("Break: \(pomodoro.breakMinutes) min", value: Binding(
                    get: { pomodoro.breakMinutes }, set: { pomodoro.breakMinutes = $0 }), in: 1...30)
                Text("Plays a sound and switches phase automatically.")
                    .font(.system(size: 10)).foregroundColor(.gray)
            }
            .font(.system(size: 12))
            .frame(width: 190)
        }
    }
}

// MARK: Controls tab

struct ControlsTab: View {
    @ObservedObject var state: NotchState
    @ObservedObject var settings: Settings

    var body: some View {
        VStack(spacing: 18) {
            row("speaker.wave.2.fill", Binding(
                get: { Double(state.volume) },
                set: { state.volume = Int($0); Volume.set(Int($0)) }), range: 0...100, label: "\(state.volume)%")
            if Brightness.available {
                row("sun.max.fill", Binding(
                    get: { Double(state.brightness) },
                    set: { state.brightness = Float($0); Brightness.set(Float($0)) }), range: 0...1,
                    label: "\(Int(state.brightness * 100))%")
            } else {
                Text("Brightness control isn't available on this display.")
                    .font(.system(size: 11)).foregroundColor(.gray)
            }
            Spacer()
        }
        .padding(.top, 8)
        .onAppear { state.refreshControls() }
    }

    func row(_ symbol: String, _ value: Binding<Double>, range: ClosedRange<Double>, label: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).frame(width: 20)
            Slider(value: value, in: range).tint(settings.accentColor)
            Text(label).font(.system(size: 11)).monospacedDigit().frame(width: 40, alignment: .trailing)
        }
    }
}

// MARK: Stats tab

struct StatsTab: View {
    @ObservedObject var state: NotchState
    @ObservedObject var settings: Settings

    var body: some View {
        VStack(spacing: 12) {
            row("cpu", "CPU", String(format: "%.0f%%", state.cpu), state.cpu / 100)
            row("memorychip", "Memory", String(format: "%.1f / %.0f GB", state.memUsed, state.memTotal),
                state.memTotal > 0 ? state.memUsed / state.memTotal : 0)
            row("internaldrive", "Disk", String(format: "%.0f GB free of %.0f GB", state.diskFree, state.diskTotal),
                state.diskTotal > 0 ? 1 - state.diskFree / state.diskTotal : 0)
            HStack {
                Text("Uptime \(uptime)").font(.system(size: 11)).foregroundColor(.gray)
                Spacer()
                Text(ProcessInfo.processInfo.operatingSystemVersionString).font(.system(size: 11)).foregroundColor(.gray)
            }
            Spacer()
        }
        .padding(.top, 6)
        .onAppear { state.refreshStats(); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { state.refreshStats() } }
    }

    var uptime: String {
        let s = Int(ProcessInfo.processInfo.systemUptime)
        return s >= 86400 ? "\(s / 86400)d \(s % 86400 / 3600)h" : "\(s / 3600)h \(s % 3600 / 60)m"
    }

    func row(_ symbol: String, _ name: String, _ value: String, _ fraction: Double) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(name).font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text(value).font(.system(size: 11)).monospacedDigit().foregroundColor(.gray)
                }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.1))
                        Capsule().fill(fraction > 0.9 ? Color.red : settings.accentColor)
                            .frame(width: max(0, min(1, fraction)) * g.size.width)
                    }
                }
                .frame(height: 6)
            }
        }
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @ObservedObject var settings: Settings

    var body: some View {
        Form {
            Section("Opening") {
                Picker("Open the card", selection: settings.bind(\.clickToOpen)) {
                    Text("On hover").tag(false)
                    Text("On click").tag(true)
                }
                .pickerStyle(.segmented)
                HStack {
                    Text("Hover zone size")
                    Slider(value: settings.bind(\.hoverPadding), in: 0...40)
                    Text("\(Int(settings.hoverPadding)) pt").monospacedDigit().frame(width: 40)
                }
                Toggle("Keyboard shortcut  ⌥ Space", isOn: settings.bind(\.hotkeyEnabled))
                Text("Click anywhere outside the card to close it.").font(.caption).foregroundColor(.secondary)
            }
            Section("Show") {
                Toggle("Calendar", isOn: settings.bind(\.showCalendar))
                Toggle("Clipboard history", isOn: settings.bind(\.showClipboard))
                Toggle("Focus timer", isOn: settings.bind(\.showTimer))
                Toggle("Volume & brightness", isOn: settings.bind(\.showControls))
                Toggle("System stats (CPU, RAM, disk)", isOn: settings.bind(\.showStats))
                Toggle("Screenshot button", isOn: settings.bind(\.showScreenshot))
            }
            Section("Live activities & weather") {
                Toggle("Show volume / brightness / battery HUD in the notch", isOn: settings.bind(\.liveHUD))
                Toggle("Weather on the Home tab", isOn: settings.bind(\.showWeather))
                TextField("City", text: settings.bind(\.weatherCity))
            }
            Section("Look") {
                Picker("Theme", selection: settings.bind(\.graphite)) {
                    Text("Black").tag(false)
                    Text("Graphite").tag(true)
                }
                .pickerStyle(.segmented)
                Picker("Accent", selection: settings.bind(\.accent)) {
                    ForEach(0..<Settings.accents.count, id: \.self) { i in
                        Text(Settings.accents[i].0).tag(i)
                    }
                }
            }
            Section("System") {
                Toggle("Launch NotchBar at login", isOn: settings.bind(\.launchAtLogin))
                Text("Screenshots are saved to your Desktop and added to the shelf.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420, height: 640)
    }
}

// MARK: - Small pieces

struct ArtworkView: View {
    let image: NSImage?
    let size: CGFloat

    var body: some View {
        Group {
            if let img = image {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color(white: 0.18)
                    Image(systemName: "music.note").foregroundColor(.white.opacity(0.7))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
    }
}

final class BarPhase: ObservableObject {
    @Published var on = false
}

struct EqualizerBars: View {
    let color: Color
    @ObservedObject private var phase = BarPhase()
    private let high: [CGFloat] = [14, 8, 16, 10]
    private let low: [CGFloat] = [6, 14, 8, 12]

    init(color: Color) { self.color = color }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1).fill(color)
                    .frame(width: 3, height: phase.on ? high[i] : low[i])
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true)) { phase.on = true }
        }
    }
}

struct ClockView: View {
    var body: some View {
        TimelineView(.everyMinute) { ctx in
            Text(ctx.date, format: .dateTime.hour().minute())
                .font(.system(size: 13, weight: .semibold, design: .rounded))
        }
    }
}
