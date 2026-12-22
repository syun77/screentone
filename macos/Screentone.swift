import AppKit
import Foundation
import UniformTypeIdentifiers

struct RegionSource: Codable {
    let sha256: String
    let width: Int
    let height: Int
}

private func encodeDocument<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try encoder.encode(value)
}

struct Regions: Codable {
    var version: Int
    let source: RegionSource
    var threshold: Int
    var seeds: [[Int]]
    var tones: [String]
    var selections: [RegionSelection?]?

    var library: ToneLibrary?
}

struct ExtractionSettings: Codable, Equatable {
    let method: String
    let threshold: Int
    let radius: Int
}

struct RegionSelection: Codable {
    struct Mask: Codable {
        let bounds: [Int]
        let png: String
    }
    let settings: ExtractionSettings
    let mask: Mask
}

struct ToneLibrary: Codable, Equatable {
    var version: Int
    var name: String
    var defaultToneId: String
    var tones: [TonePreset]
}

struct TonePreset: Codable, Equatable {
    let id: String
    var number: Int
    var label: String
    var color: String
    var pattern: String
    var density: Double
    var lpi: Double
    var angle: Double

    func rendersLike(_ other: TonePreset) -> Bool {
        pattern == other.pattern && density == other.density && lpi == other.lpi && angle == other.angle
    }

    var description: String { "\(label) · \((density * 100).formatted())% / \(lpi.formatted()) lpi" }
    var title: String { "\(number).  \(description)" }
    func coloredTitle(suffix: String = "") -> NSAttributedString {
        let title = NSMutableAttributedString(string: " \(number) ", attributes: [
            .foregroundColor: NSColor.white, .backgroundColor: tint,
        ])
        title.append(NSAttributedString(string: "  " + description + suffix))
        return title
    }

    var tint: NSColor {
        let rgb = UInt32(color.dropFirst(), radix: 16) ?? 0
        return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                       green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

struct Page: Decodable {
    let regions: Regions
    let dpi: Double
}

struct ToneSamples {
    let images: [String: Data]
    let issues: [String: String]
}

struct OverlayAsset {
    let frame: NSRect
    let png: Data
}

struct HoverAsset {
    let overlay: OverlayAsset
    let mask: Data

    func contains(_ point: [Int]) -> Bool {
        let frame = overlay.frame
        let x = point[0] - Int(frame.minX)
        let y = point[1] - Int(frame.minY)
        guard x >= 0, y >= 0, x < Int(frame.width), y < Int(frame.height) else { return false }
        return mask[y * Int(frame.width) + x] != 0
    }
}

struct CandidatePreview {
    let hover: HoverAsset?
    let selection: RegionSelection?
    let issue: String?
}

struct Preview {
    let selections: [RegionSelection]
    let overlays: [Int: OverlayAsset]
    let owners: Data
    let tone: Data
    let pixels: Int
}

struct EditorError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct Renderer {
    private static func run<T>(
        source: URL? = nil, regions: Regions? = nil, library: ToneLibrary? = nil,
        extra: [String] = [], read: (URL) throws -> T
    ) throws -> T {
        guard let resources = Bundle.main.resourceURL else {
            throw EditorError(message: "アプリのリソースを開けません。")
        }
        let executable = try String(contentsOf: resources.appendingPathComponent("python-path.txt"),
                                    encoding: .utf8).trimmingCharacters(in: .newlines)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let inputSource: URL
        if let source {
            inputSource = source
        } else if let library {
            inputSource = directory.appendingPathComponent("definition.json")
            try encodeDocument(library).write(to: inputSource)
        } else {
            throw EditorError(message: "入力ファイルがありません。")
        }
        var arguments = [
            "-B", resources.appendingPathComponent("region_editor.py").path,
            inputSource.path, directory.path,
        ] + extra
        if let regions {
            let input = directory.appendingPathComponent("regions.json")
            try encodeDocument(regions).write(to: input)
            arguments += ["--regions", input.path]
        }

        let task = Process()
        let errors = Pipe()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardError = errors
        try task.run()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            let details = String(decoding: errorData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw EditorError(message: details.isEmpty ? "画像処理に失敗しました。" : details)
        }
        return try read(directory)
    }

    static func defaultLibrary() throws -> ToneLibrary {
        guard let url = Bundle.main.url(forResource: "default.tones", withExtension: "json") else {
            throw EditorError(message: "標準トーン定義がありません。")
        }
        return try JSONDecoder().decode(ToneLibrary.self, from: Data(contentsOf: url))
    }

    private static func readSamples(in directory: URL, for library: ToneLibrary) throws -> ToneSamples {
        let issues = try JSONDecoder().decode([String: String].self,
            from: Data(contentsOf: directory.appendingPathComponent("issues.json")))
        var images: [String: Data] = [:]
        for tone in library.tones where issues[tone.id] == nil {
            images[tone.id] = try Data(contentsOf: directory.appendingPathComponent("sample-\(tone.id).png"))
        }
        return ToneSamples(images: images, issues: issues)
    }

    static func samples(_ library: ToneLibrary, dpi: Double) throws -> ToneSamples {
        try run(library: library, extra: ["--library", String(dpi)]) {
            try readSamples(in: $0, for: library)
        }
    }

    static func open(_ source: URL) throws -> (Page, Data, ToneSamples) {
        try run(source: source) { directory in
            let page = try Data(contentsOf: directory.appendingPathComponent("page.json"))
            let artwork = try Data(contentsOf: directory.appendingPathComponent("artwork.png"))
            let metadata = try JSONDecoder().decode(Page.self, from: page)
            guard let library = metadata.regions.library else {
                throw EditorError(message: "原稿のトーン定義がありません。")
            }
            return (metadata, artwork, try readSamples(in: directory, for: library))
        }
    }

    static func candidate(_ source: URL, point: [Int], settings: ExtractionSettings,
                          stroke: Int) throws -> CandidatePreview {
        let options = ["--hover", String(point[0]), String(point[1]), settings.method,
                       String(settings.threshold), String(settings.radius), String(stroke)]
        return try run(source: source, extra: options) { directory in
            let issuePath = directory.appendingPathComponent("issue.json")
            let issue = FileManager.default.fileExists(atPath: issuePath.path)
                ? try JSONDecoder().decode(String.self, from: Data(contentsOf: issuePath)) : nil
            let path = directory.appendingPathComponent("selection.json")
            guard FileManager.default.fileExists(atPath: path.path) else {
                return CandidatePreview(hover: nil, selection: nil, issue: issue)
            }
            let selection = try JSONDecoder().decode(RegionSelection.self, from: Data(contentsOf: path))
            let box = selection.mask.bounds
            let frame = NSRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1])
            let png = try Data(contentsOf: directory.appendingPathComponent("hover.png"))
            let mask = try Data(contentsOf: directory.appendingPathComponent("hover.raw"))
            let hover = HoverAsset(overlay: OverlayAsset(frame: frame, png: png), mask: mask)
            return CandidatePreview(hover: hover, selection: selection, issue: issue)
        }
    }

    static func preview(_ source: URL, _ regions: Regions) throws -> Preview {
        try run(source: source, regions: regions) { directory in
            let layout = try Data(contentsOf: directory.appendingPathComponent("overlays.json"))
            let bounds = try JSONDecoder().decode([Int: [Int]].self, from: layout)
            let overlays = try bounds.mapValues { box -> NSRect in
                guard box.count == 4 else { throw EditorError(message: "範囲の表示データが壊れています。") }
                return NSRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1])
            }
            var assets: [Int: OverlayAsset] = [:]
            for (id, frame) in overlays {
                let png = try Data(contentsOf: directory.appendingPathComponent("overlay-\(id).png"))
                assets[id - 1] = OverlayAsset(frame: frame, png: png)
            }
            let owners = try Data(contentsOf: directory.appendingPathComponent("owners.raw"))
            guard owners.count == regions.source.width * regions.source.height * MemoryLayout<UInt32>.size else {
                throw EditorError(message: "範囲の座標データが壊れています。")
            }
            let tone = try Data(contentsOf: directory.appendingPathComponent("tone.png"))
            let pixels = try Data(contentsOf: directory.appendingPathComponent("pixels.json"))
            let selections = try JSONDecoder().decode([RegionSelection].self,
                from: Data(contentsOf: directory.appendingPathComponent("selections.json")))
            return Preview(selections: selections, overlays: assets, owners: owners, tone: tone,
                           pixels: try JSONDecoder().decode(Int.self, from: pixels))
        }
    }
}

enum DisplayMode: Int {
    case regions, tone, original
}

final class CanvasView: NSView {
    var artwork: NSImage?
    var overlays: [Int: (image: NSImage, frame: NSRect)] = [:]
    var owners = Data()
    var tone: NSImage?
    var pixelSize = NSSize.zero
    var imageScale: CGFloat = 1
    var markers: [(seed: [Int], preset: TonePreset)] = []
    var mode: DisplayMode = .regions
    var selectedRegion: Int?
    var hoverOutline: (image: NSImage, frame: NSRect)? {
        didSet { needsDisplay = true }
    }
    var onHover: (([Int]?) -> Void)?
    var onSelect: (([Int], Int?) -> Void)?
    var onContextMenu: ((Int, NSEvent) -> Void)?
    private var flashTimer: Timer?
    private var flashingRegions: Set<Int> = []
    private var flashPhase = 0
    private var reduceMotion = false

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited,
            .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { onHover?(pixel(at: event)) }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { onHover?(nil) }

    fileprivate var imageRect: NSRect {
        let size = NSSize(width: pixelSize.width * imageScale, height: pixelSize.height * imageScale)
        return NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
        guard let artwork else { return }
        let rect = imageRect
        drawImage(artwork, in: rect)
        if mode == .tone { drawImage(tone, in: rect) }
        guard mode == .regions else { return }
        for (index, overlay) in overlays {
            let dimmed = flashingRegions.contains(index) && flashPhase.isMultiple(of: 2)
            drawImage(overlay.image, in: scaledRect(overlay.frame),
                      opacity: dimmed ? (reduceMotion ? 0.55 : 0.15) : 1)
        }

        if let hoverOutline { drawImage(hoverOutline.image, in: scaledRect(hoverOutline.frame)) }

        for (index, marker) in markers.enumerated() {
            let x = rect.minX + (CGFloat(marker.seed[0]) + 0.5) * imageScale
            let y = rect.minY + (CGFloat(marker.seed[1]) + 0.5) * imageScale
            let badge = NSBezierPath(ovalIn: NSRect(x: x - 10, y: y - 10, width: 20, height: 20))
            marker.preset.tint.setFill()
            badge.fill()
            if index == selectedRegion {
                NSColor.white.setStroke()
                badge.lineWidth = 2
                badge.stroke()
            }
            let label = NSAttributedString(string: String(marker.preset.number), attributes: [
                .font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.white,
            ])
            label.draw(at: NSPoint(x: x - label.size().width / 2, y: y - label.size().height / 2))
        }
    }

    private func scaledRect(_ frame: NSRect) -> NSRect {
        let rect = imageRect
        return NSRect(x: rect.minX + frame.minX * imageScale, y: rect.minY + frame.minY * imageScale,
                      width: frame.width * imageScale, height: frame.height * imageScale)
    }

    private func drawImage(_ image: NSImage?, in rect: NSRect, opacity: CGFloat = 1) {
        image?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: opacity,
                    respectFlipped: true, hints: nil)
    }

    private func pixel(at event: NSEvent) -> [Int]? {
        let point = convert(event.locationInWindow, from: nil)
        let rect = imageRect
        guard artwork != nil, rect.contains(point) else { return nil }
        return [min(Int(pixelSize.width) - 1, Int((point.x - rect.minX) / imageScale)),
                min(Int(pixelSize.height) - 1, Int((point.y - rect.minY) / imageScale))]
    }

    private func region(at pixel: [Int]) -> Int? {
        let offset = (pixel[1] * Int(pixelSize.width) + pixel[0]) * MemoryLayout<UInt32>.size
        guard offset >= 0, offset + MemoryLayout<UInt32>.size <= owners.count else { return nil }
        let id = owners.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        return id == 0 ? nil : Int(id) - 1
    }

    func overlapsExistingRegion(_ candidate: HoverAsset, excluding index: Int?) -> Bool {
        let canvasWidth = Int(pixelSize.width)
        guard owners.count == canvasWidth * Int(pixelSize.height) * MemoryLayout<UInt32>.size else {
            return false
        }
        let box = candidate.overlay.frame
        let width = Int(box.width)
        let left = Int(box.minX)
        let top = Int(box.minY)
        return owners.withUnsafeBytes { pixels in
            candidate.mask.withUnsafeBytes { (mask: UnsafeRawBufferPointer) in
                for y in 0..<Int(box.height) {
                    for x in 0..<width where mask[y * width + x] != 0 {
                        let offset = ((top + y) * canvasWidth + left + x) * MemoryLayout<UInt32>.size
                        let owner = pixels.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                        if owner != 0 && Int(owner) - 1 != index { return true }
                    }
                }
                return false
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
        } else if let pixel = pixel(at: event) {
            onHover?(pixel)
            onSelect?(pixel, region(at: pixel))
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if let pixel = pixel(at: event), let index = region(at: pixel) {
            onContextMenu?(index, event)
        }
    }

    func flash(_ indices: Set<Int>) {
        guard !indices.isEmpty, flashingRegions != indices else { return }
        stopFlash()
        flashingRegions = indices
        reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        flashPhase = 0
        needsDisplay = true
        flashTimer = Timer.scheduledTimer(withTimeInterval: reduceMotion ? 1.2 : 0.18,
                                          repeats: !reduceMotion) { [weak self] _ in
            guard let self else { return }
            self.flashPhase += 1
            if reduceMotion || self.flashPhase == 7 {
                self.stopFlash()
            } else {
                self.needsDisplay = true
            }
        }
    }

    func stopFlash() {
        flashTimer?.invalidate()
        flashTimer = nil
        flashingRegions.removeAll()
        needsDisplay = true
    }
}

final class CanvasScrollView: NSScrollView {
    var onWheelZoom: ((CGFloat) -> Void)?
    private var canvas: CanvasView? { documentView as? CanvasView }
    private var targetScale: CGFloat?
    private var zoomAnchor = NSPoint.zero
    private var zoomTimer: Timer?
    private var eventMonitor: Any?
    private var spaceHeld = false
    private var panPosition: NSPoint?
    private var resizingCanvas = false
    private let padding: CGFloat = 32

    deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        zoomTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        endPan()

        guard let window else { return }
        window.acceptsMouseMovedEvents = true
        NotificationCenter.default.addObserver(self, selector: #selector(endPan),
                                               name: NSWindow.didResignKeyNotification, object: window)
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp, .rightMouseDown]
        ) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return self.handleNavigation(event)
        }
    }

    var fitScale: CGFloat {
        guard let canvas, canvas.artwork != nil else { return 1 }
        let size = contentView.bounds.size
        return min(1, max(1, size.width - padding) / canvas.pixelSize.width,
                   max(1, size.height - padding) / canvas.pixelSize.height)
    }

    private var viewportCenter: NSPoint {
        NSPoint(x: contentView.bounds.width / 2, y: contentView.bounds.height / 2)
    }

    func resizeCanvas(to presetScale: CGFloat? = nil) {
        guard !resizingCanvas, let canvas, canvas.artwork != nil else { return }
        if let presetScale {
            stopZoom()
            applyScale(presetScale, at: viewportCenter)
        } else {
            applyScale(canvas.imageScale, at: viewportCenter)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let canvas, canvas.artwork != nil, event.scrollingDeltaY != 0 else {
            super.scrollWheel(with: event)
            return
        }
        guard event.momentumPhase.isEmpty, !spaceHeld else { return }
        let point = contentView.convert(event.locationInWindow, from: nil)
        let bounds = contentView.bounds
        guard bounds.contains(point) else { return }
        zoomAnchor = NSPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)

        let currentTarget = targetScale ?? canvas.imageScale
        let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 0.003 : 0.08
        let step = max(-0.45, min(0.45, event.scrollingDeltaY * sensitivity))
        targetScale = max(min(0.05, fitScale), min(8, currentTarget * exp(step)))
        if zoomTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                self?.animateZoom()
            }
            zoomTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            animateZoom()
        }
    }

    private func animateZoom() {
        guard let canvas, let targetScale else { return }
        let difference = log(targetScale / canvas.imageScale)
        let arrived = abs(difference) < 0.001
        let scale = arrived ? targetScale : canvas.imageScale * exp(difference * 0.27)
        applyScale(scale, at: zoomAnchor)
        onWheelZoom?(scale)
        if arrived { stopZoom() }
    }

    private func stopZoom() {
        targetScale = nil
        zoomTimer?.invalidate()
        zoomTimer = nil
    }

    private func applyScale(_ scale: CGFloat, at anchor: NSPoint) {
        guard let canvas, !resizingCanvas else { return }
        resizingCanvas = true
        defer { resizingCanvas = false }

        let oldRect = canvas.imageRect
        let origin = contentView.bounds.origin
        let imagePoint = NSPoint(x: (origin.x + anchor.x - oldRect.minX) / canvas.imageScale,
                                 y: (origin.y + anchor.y - oldRect.minY) / canvas.imageScale)

        let visible = contentView.bounds.size
        canvas.imageScale = scale
        canvas.setFrameSize(NSSize(width: max(visible.width, canvas.pixelSize.width * scale + padding),
                                   height: max(visible.height, canvas.pixelSize.height * scale + padding)))
        let newRect = canvas.imageRect
        scroll(to: NSPoint(x: newRect.minX + imagePoint.x * scale - anchor.x,
                           y: newRect.minY + imagePoint.y * scale - anchor.y))
        canvas.needsDisplay = true
    }

    private func scroll(to origin: NSPoint) {
        let clip = contentView
        let constrained = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size))
        clip.scroll(to: constrained.origin)
        reflectScrolledClipView(clip)
    }

    private func handleNavigation(_ event: NSEvent) -> NSEvent? {
        guard let window else { return event }
        switch event.type {
        case .keyDown where event.keyCode == 49:
            if spaceHeld { return nil }
            let point = window.mouseLocationOutsideOfEventStream
            let viewportPoint = contentView.convert(point, from: nil)
            let typing = window.firstResponder is NSTextView
            let editingModifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard !event.isARepeat, !typing, editingModifiers.isEmpty, canvas?.artwork != nil,
                  window.attachedSheet == nil, contentView.bounds.contains(viewportPoint) else { return event }
            stopZoom()
            spaceHeld = true
            canvas?.onHover?(nil)
            NSCursor.openHand.set()
            return nil
        case .keyUp where event.keyCode == 49:
            guard spaceHeld else { return event }
            endPan()
            return nil
        case .mouseMoved where spaceHeld:
            NSCursor.openHand.set()
            return nil
        case .leftMouseDown where spaceHeld:
            let point = event.locationInWindow
            guard contentView.bounds.contains(contentView.convert(point, from: nil)) else { return nil }
            panPosition = point
            NSCursor.closedHand.set()
            return nil
        case .leftMouseDragged:
            guard let previous = panPosition else { return event }
            pan(from: previous, to: event.locationInWindow)
            return nil
        case .leftMouseUp where spaceHeld:
            panPosition = nil
            NSCursor.openHand.set()
            return nil
        case .rightMouseDown where spaceHeld:
            return nil
        default:
            return event
        }
    }

    private func pan(from previous: NSPoint, to point: NSPoint) {
        panPosition = point
        let start = contentView.convert(previous, from: nil)
        let end = contentView.convert(point, from: nil)
        let origin = contentView.bounds.origin
        scroll(to: NSPoint(x: origin.x + start.x - end.x, y: origin.y + start.y - end.y))
    }

    @objc private func endPan() {
        guard spaceHeld else { return }
        spaceHeld = false
        panPosition = nil
        NSCursor.arrow.set()
    }
}

final class RegionItem: NSObject {
    let preset: TonePreset
    let title: String
    let index: Int?
    var children: [RegionItem] = []

    init(preset: TonePreset, title: String, index: Int? = nil) {
        self.preset = preset
        self.title = title
        self.index = index
    }
}

struct RecentFiles: Codable {
    struct Assignment: Codable {
        let url: URL
        let psd: URL
    }

    private static let limit = 12
    private static let storageKey = "recentFiles"
    private(set) var psds: [URL] = []
    private(set) var assignments: [Assignment] = []

    init(defaults: UserDefaults) {
        if let data = defaults.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode(Self.self, from: data) {
            self = stored
        }
    }

    func persist(in defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    mutating func recordPSD(_ url: URL) {
        psds.removeAll { $0 == url }
        psds.insert(url, at: 0)
        psds = Array(psds.prefix(Self.limit))
    }

    mutating func recordAssignment(_ url: URL, for psd: URL) {
        assignments.removeAll { $0.url == url }
        assignments.insert(Assignment(url: url, psd: psd), at: 0)
        assignments = Array(assignments.prefix(Self.limit))
    }

    func lastAssignment(for psd: URL) -> URL? {
        assignments.first { $0.psd == psd }?.url
    }
}

final class Editor: NSObject, NSApplicationDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
    private let defaults = UserDefaults.standard
    private static let reopenKey = "reopenLastFiles"
    private lazy var recentFiles = RecentFiles(defaults: defaults)
    private let recentPSDsMenu = NSMenu(title: "最近使ったPSD")
    private let recentAssignmentsMenu = NSMenu(title: "最近使った範囲JSON")
    private var settingsWindow: NSWindow?
    private var tracksHistory = true
    private let canvas = CanvasView()
    private let canvasScroll = CanvasScrollView()
    private let regionList = NSOutlineView()
    private var groups: [RegionItem] = []
    private var refreshingList = false
    private let selectedTone = NSPopUpButton()
    private lazy var removeSelected = button("範囲を解除", #selector(removeSelectedRegion))
    private let status = NSTextField(wrappingLabelWithString: "クリスタで保存したPSDを開いてください。")
    private lazy var tonePreview = NSButton(checkboxWithTitle: "トーンプレビュー", target: self,
                                            action: #selector(toggleTonePreview))
    private let zoom = NSPopUpButton()
    private var wheelScaleItem: NSMenuItem?
    private let newTone = NSPopUpButton()
    private let toneSample = NSImageView()
    private var samples: [String: NSImage] = [:]
    private var hoverPoint: [Int]?
    private var hoveredArea: HoverAsset?
    private var hoverLookup: Timer?
    private var hoverRunning = false
    private var lastHoverPoint: [Int]?
    private let threshold = NSTextField(string: "220")
    private let thresholdSlider = NSSlider(value: 220, minValue: 1, maxValue: 255, target: nil, action: nil)
    private lazy var openPSD = button("PSDを開く…", #selector(choosePSD))
    private lazy var openRegions = button("範囲を開く…", #selector(chooseRegions))
    private lazy var saveRegions = button("範囲を保存…", #selector(saveAssignments))
    private lazy var exportPNG = button("トーンPNGを書き出す…", #selector(exportTone))
    private let extractionMethod = NSPopUpButton()
    private let radius = NSTextField(string: "3")
    private let radiusSlider = NSSlider(value: 3, minValue: 1, maxValue: 32, target: nil, action: nil)
    private lazy var previewRegionButton = button("輪郭を確認", #selector(previewExtraction))
    private lazy var confirmRegionButton = button("領域を確定", #selector(confirmExtraction))
    private lazy var cancelRegionButton = button("取消", #selector(cancelExtraction))
    private var candidatePoint: [Int]?
    private var candidateIndex: Int?
    private var candidateSelection: RegionSelection?
    private var candidateToken = UUID()

    private var source: URL?
    private var regions: Regions?
    private var presets: [String: TonePreset] = [:]
    private var presetIDs: [String] = []
    private var pageDPI: Double?
    private var libraryEditor: ToneLibraryEditor?
    private lazy var editLibraryButton = button("トーン定義を編集…", #selector(editToneLibrary))
    private var artworkData: Data?
    private var toneData: Data?
    private var revision = 0
    private var busy = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let filename = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
           let url = Bundle.main.url(forResource: filename, withExtension: nil),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
        makeMenu()
        makeWindow()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--mcp" {
            tracksHistory = false
            arguments.removeFirst()
            startMCPBridge()
        }
        if let path = arguments.first {
            loadPSD(URL(fileURLWithPath: path))
        } else if tracksHistory, defaults.bool(forKey: Self.reopenKey), let psd = recentFiles.psds.first {
            loadPSD(psd, usingHistory: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private struct Candidate: Codable {
        let x: Int
        let y: Int
        let toneNumber: Int
    }

    private struct Command: Decodable {
        let name: String
        var revision: Int?
        var candidates: [Candidate]?
        var display: String?
    }

    private struct Snapshot: Encodable {
        let filename: String?
        let width: Int?
        let height: Int?
        let revision: Int
        let busy: Bool
        let display: String
        let presets: [TonePreset]
        let candidates: [Candidate]
    }

    private struct Reply: Encodable {
        var state: Snapshot?
        var image: Data?
        var error: String?
    }

    private var displayNames: [String] { ["regions", "tone", "original"] }

    private func snapshot() -> Snapshot {
        let candidates = canvas.markers.map { seed, preset in
            Candidate(x: seed[0], y: seed[1], toneNumber: preset.number)
        }
        return Snapshot(filename: source?.lastPathComponent, width: regions?.source.width,
                        height: regions?.source.height, revision: revision, busy: busy,
                        display: displayNames[canvas.mode.rawValue],
                        presets: presetIDs.compactMap { presets[$0] }, candidates: candidates)
    }

    private func startMCPBridge() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let line = readLine() {
                DispatchQueue.main.async {
                    guard let self else { return }
                    do {
                        let command = try JSONDecoder().decode(Command.self, from: Data(line.utf8))
                        self.handle(command)
                    } catch {
                        self.respond(Reply(error: "Invalid editor command."))
                    }
                }
            }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private func respond(_ reply: Reply) {
        do {
            var data = try JSONEncoder().encode(reply)
            data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        } catch {
            NSApp.terminate(nil)
        }
    }

    private func handle(_ command: Command) {
        switch command.name {
        case "get_state":
            respond(Reply(state: snapshot()))
        case "get_preview":
            guard let image = artworkData else {
                respond(Reply(error: "Open a PSD in the editor first."))
                return
            }
            respond(Reply(state: snapshot(), image: image))
        case "set_display":
            guard let display = command.display, let index = displayNames.firstIndex(of: display) else {
                respond(Reply(error: "Unknown display mode."))
                return
            }
            if let displayMode = DisplayMode(rawValue: index) { changeDisplay(displayMode) }
            respond(Reply(state: snapshot()))
        case "set_regions":
            guard !busy, var next = regions else {
                respond(Reply(error: "The editor is busy or has no PSD open."))
                return
            }
            guard command.revision == revision, let candidates = command.candidates else {
                respond(Reply(error: "Read get_state again before replacing the candidates."))
                return
            }
            let toneIDs = Dictionary(uniqueKeysWithValues: presets.map { ($0.value.number, $0.key) })
            let tones = candidates.compactMap { toneIDs[$0.toneNumber] }
            guard tones.count == candidates.count else {
                respond(Reply(error: "Unknown tone number. Use a number from the legend."))
                return
            }
            let seeds = candidates.map { [$0.x, $0.y] }
            next.selections = seeds.map { seed in
                next.seeds.firstIndex(of: seed).flatMap { next.selections?[$0] }
            }
            next.seeds = seeds
            next.tones = tones
            update(next) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.respond(Reply(error: error))
                } else {
                    self.showStatus("MCPで \(candidates.count) 範囲を更新しました。")
                    self.respond(Reply(state: self.snapshot()))
                }
            }
        default:
            respond(Reply(error: "Unknown editor command."))
        }
    }

    @objc private func editToneLibrary() {
        if let libraryEditor {
            libraryEditor.show()
            return
        }
        do {
            let bundled = try Renderer.defaultLibrary()
            let editor = ToneLibraryEditor(library: regions?.library ?? bundled, bundled: bundled)
            editor.currentDPI = { [weak self] in self?.pageDPI }
            editor.onApply = { [weak self] library, dpi, completion in
                self?.applyToneLibrary(library, checkedDPI: dpi, completion: completion)
            }
            libraryEditor = editor
            editor.show()
        } catch {
            showStatus(error.localizedDescription, error: true)
        }
    }

    private func applyToneLibrary(_ library: ToneLibrary, checkedDPI: Double,
                                  completion: @escaping (String?) -> Void) {
        guard !busy, pageDPI == checkedDPI, var next = regions else {
            completion("原稿が変更されたか、処理中です。見本を確認してから再試行してください。")
            return
        }
        let originalRevision = revision
        let newTones = Dictionary(uniqueKeysWithValues: library.tones.map { ($0.id, $0) })
        let missing = Set(next.tones.filter { newTones[$0] == nil }).sorted()
        let choices = library.tones.sorted { $0.number < $1.number }
        var replacements: [String: String] = [:]
        for id in missing {
            let dialog = NSAlert()
            let previous = presets[id]?.title ?? id
            dialog.messageText = "「\(previous)」を使用している範囲"
            dialog.informativeText = "代替トーンを選ぶか、該当する範囲の割り当てを解除します。"
            let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
            picker.addItems(withTitles: choices.map(\.title) + ["割り当てを解除"])
            dialog.accessoryView = picker
            dialog.addButton(withTitle: "続ける")
            dialog.addButton(withTitle: "キャンセル")
            guard dialog.runModal() == .alertFirstButtonReturn else {
                completion("適用をキャンセルしました。")
                return
            }
            if choices.indices.contains(picker.indexOfSelectedItem) {
                replacements[id] = choices[picker.indexOfSelectedItem].id
            }
        }

        var seeds: [[Int]] = []
        var tones: [String] = []
        var selections: [RegionSelection?] = []
        var affected = 0
        var changedInk = 0
        for (index, seed) in next.seeds.enumerated() {
            let id = next.tones[index]
            let replacement = newTones[id] ?? replacements[id].flatMap { newTones[$0] }
            if replacement != presets[id] { affected += 1 }
            if let replacement {
                if presets[id]?.rendersLike(replacement) != true { changedInk += 1 }
                seeds.append(seed)
                tones.append(replacement.id)
                selections.append(next.selections?[index])
            }
        }
        let confirmation = NSAlert()
        confirmation.messageText = "「\(library.name)」を原稿に適用しますか？"
        confirmation.informativeText = "影響する範囲 \(affected) 件。網点の変更 \(changedInk) 件、割り当て解除 \(next.seeds.count - seeds.count) 件。"
        confirmation.addButton(withTitle: "適用")
        confirmation.addButton(withTitle: "キャンセル")
        guard confirmation.runModal() == .alertFirstButtonReturn else {
            completion("適用をキャンセルしました。")
            return
        }
        guard !busy, revision == originalRevision else {
            completion("確認中に原稿が変更されました。もう一度適用してください。")
            return
        }
        next.seeds = seeds
        next.tones = tones
        next.selections = selections
        next.library = library
        update(next, completion: completion)
    }

    private func makeMenu() {
        let main = NSMenu()
        let app = NSMenuItem()
        let file = NSMenuItem()
        main.addItem(app)
        main.addItem(file)
        app.submenu = NSMenu()
        let settings = NSMenuItem(title: "設定…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        app.submenu?.addItem(settings)
        app.submenu?.addItem(.separator())
        app.submenu?.addItem(withTitle: "Screentoneを終了", action: #selector(NSApplication.terminate(_:)),
                             keyEquivalent: "q")
        file.submenu = NSMenu(title: "ファイル")
        let open = NSMenuItem(title: "PSDを開く…", action: #selector(choosePSD), keyEquivalent: "o")
        open.target = self
        file.submenu?.addItem(open)
        let openRange = NSMenuItem(title: "範囲を開く…", action: #selector(chooseRegions), keyEquivalent: "")
        openRange.target = self
        file.submenu?.addItem(openRange)
        for recent in [recentPSDsMenu, recentAssignmentsMenu] {
            let item = NSMenuItem(title: recent.title, action: nil, keyEquivalent: "")
            item.submenu = recent
            file.submenu?.addItem(item)
        }
        refreshRecentMenus()
        let edit = NSMenuItem(title: "トーン定義を編集…", action: #selector(editToneLibrary), keyEquivalent: "")
        edit.target = self
        file.submenu?.addItem(edit)
        let editing = NSMenuItem()
        let editMenu = NSMenu(title: "編集")
        for (title, action, key) in [("切り取り", #selector(NSText.cut(_:)), "x"),
                                     ("コピー", #selector(NSText.copy(_:)), "c"),
                                     ("貼り付け", #selector(NSText.paste(_:)), "v"),
                                     ("すべて選択", #selector(NSText.selectAll(_:)), "a")] {
            editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        editing.submenu = editMenu
        main.addItem(editing)
        let view = NSMenuItem()
        view.submenu = NSMenu(title: "表示")
        let original = NSMenuItem(title: "原稿のみ表示", action: #selector(showOriginal), keyEquivalent: "")
        original.target = self
        view.submenu?.addItem(original)
        main.addItem(view)
        NSApp.mainMenu = main
    }

    @objc private func showSettings() {
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }

        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 430, height: 126),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Screentoneの設定"
        panel.isReleasedWhenClosed = false
        let restore = NSButton(checkboxWithTitle: "最後に開いたファイルを自動で開く",
                               target: self, action: #selector(changeReopenSetting(_:)))
        restore.state = defaults.bool(forKey: Self.reopenKey) ? .on : .off
        let description = NSTextField(wrappingLabelWithString:
            "起動時に前回のPSDを開きます。対応する範囲JSONが履歴にあれば、一緒に読み込みます。")
        description.textColor = .secondaryLabelColor
        let content = stack([restore, description], vertical: true)
        content.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        panel.contentView = content
        description.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -36).isActive = true
        panel.center()
        settingsWindow = panel
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func changeReopenSetting(_ sender: NSButton) {
        defaults.set(sender.state == .on, forKey: Self.reopenKey)
    }

    private func refreshRecentMenus() {
        func addItem(to menu: NSMenu, url: URL, action: Selector, value: Any) {
            let folder = url.deletingLastPathComponent().lastPathComponent
            let item = NSMenuItem(title: "\(url.lastPathComponent) — \(folder)", action: action, keyEquivalent: "")
            item.target = self
            item.toolTip = url.path
            item.representedObject = value
            menu.addItem(item)
        }

        recentPSDsMenu.removeAllItems()
        recentAssignmentsMenu.removeAllItems()
        for url in recentFiles.psds {
            addItem(to: recentPSDsMenu, url: url, action: #selector(openRecentPSD(_:)), value: url)
        }
        for entry in recentFiles.assignments {
            addItem(to: recentAssignmentsMenu, url: entry.url, action: #selector(openRecentAssignment(_:)),
                    value: entry)
        }
        for menu in [recentPSDsMenu, recentAssignmentsMenu] where menu.items.isEmpty {
            menu.addItem(NSMenuItem(title: "履歴なし", action: nil, keyEquivalent: ""))
        }
    }

    private func recordRecentPSD(_ url: URL) {
        guard tracksHistory else { return }
        recentFiles.recordPSD(url)
        recentFiles.persist(in: defaults)
        refreshRecentMenus()
    }

    private func recordRecentAssignment(_ url: URL, for psd: URL) {
        guard tracksHistory else { return }
        recentFiles.recordAssignment(url.standardizedFileURL, for: psd)
        recentFiles.persist(in: defaults)
        refreshRecentMenus()
    }

    @objc private func openRecentPSD(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        loadPSD(url)
    }

    @objc private func openRecentAssignment(_ sender: NSMenuItem) {
        guard !busy, let entry = sender.representedObject as? RecentFiles.Assignment else { return }
        if source == entry.psd {
            loadAssignments(entry.url)
        } else if FileManager.default.isReadableFile(atPath: entry.url.path) {
            loadPSD(entry.psd, restoring: entry.url)
        } else {
            showStatus("範囲JSONが見つからないか、読み取れません。 \(entry.url.lastPathComponent)", error: true)
        }
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    private func stack(_ views: [NSView], vertical: Bool = false) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = vertical ? .vertical : .horizontal
        stack.alignment = vertical ? .leading : .centerY
        stack.spacing = 8
        return stack
    }

    private func makeWindow() {
        window.title = "スクリーントーン編集"
        window.minSize = NSSize(width: 960, height: 540)
        window.center()

        zoom.addItems(withTitles: ["全体", "50%", "100%", "200%"])
        zoom.target = self
        zoom.action = #selector(changeZoom)
        zoom.setAccessibilityLabel("倍率")
        canvasScroll.onWheelZoom = { [weak self] scale in
            self?.updateHover(nil)
            self?.updateWheelZoomLabel(scale)
        }
        newTone.setAccessibilityLabel("追加するトーン")
        newTone.target = self
        newTone.action = #selector(updateToneSample)
        toneSample.imageScaling = .scaleProportionallyUpOrDown
        toneSample.setAccessibilityLabel("追加するトーンの見本")
        toneSample.widthAnchor.constraint(equalToConstant: 260).isActive = true
        toneSample.heightAnchor.constraint(equalToConstant: 42).isActive = true
        threshold.setAccessibilityLabel("線のしきい値")
        threshold.target = self
        threshold.action = #selector(previewExtraction)
        radius.setAccessibilityLabel("球の半径（原寸px）")
        radius.target = self
        radius.action = #selector(previewExtraction)
        extractionMethod.addItems(withTitles: ["通常の塗りつぶし", "Trapped Ball"])
        extractionMethod.setAccessibilityLabel("領域アルゴリズム")
        extractionMethod.target = self
        extractionMethod.action = #selector(previewExtraction)
        for (field, slider, label) in [(threshold, thresholdSlider, "線のしきい値"),
                                       (radius, radiusSlider, "球の半径（原寸px）")] {
            field.widthAnchor.constraint(equalToConstant: 55).isActive = true
            slider.widthAnchor.constraint(equalToConstant: 245).isActive = true
            slider.setAccessibilityLabel(label)
            slider.isContinuous = true
            slider.target = self
            slider.action = #selector(extractionSliderChanged(_:))
            NotificationCenter.default.addObserver(self, selector: #selector(extractionNumberEdited(_:)),
                name: NSControl.textDidChangeNotification, object: field)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let toolbar = stack([openPSD, openRegions, saveRegions, exportPNG, editLibraryButton, spacer,
                             tonePreview,
                             NSTextField(labelWithString: "倍率"), zoom])
        toolbar.edgeInsets = NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 12)

        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.image)
        canvas.setAccessibilityLabel("原稿プレビュー")
        canvas.onHover = { [weak self] point in self?.updateHover(point) }
        canvas.onSelect = { [weak self] point, index in
            guard let self, !self.busy else { return }
            if let index {
                self.selectRegion(index)
            } else if let tone = self.newTone.selectedItem?.representedObject as? String {
                self.startExtraction(at: point, index: nil, commitTone: tone)
            }
        }
        canvas.onContextMenu = { [weak self] index, event in self?.showRegionMenu(index, event: event) }
        canvasScroll.documentView = canvas
        canvasScroll.hasVerticalScroller = true
        canvasScroll.hasHorizontalScroller = true
        canvasScroll.autohidesScrollers = true
        canvasScroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(resizeViewport),
            name: NSView.frameDidChangeNotification, object: canvasScroll.contentView)

        let listScroll = NSScrollView()
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.drawsBackground = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("regions"))
        column.width = 270
        column.resizingMask = .autoresizingMask
        regionList.addTableColumn(column)
        regionList.outlineTableColumn = column
        regionList.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        regionList.headerView = nil
        regionList.rowHeight = 26
        regionList.dataSource = self
        regionList.delegate = self
        regionList.target = self
        regionList.action = #selector(flashSelectedItem)
        regionList.setAccessibilityLabel("トーン番号別の適用範囲")
        listScroll.documentView = regionList

        selectedTone.target = self
        selectedTone.action = #selector(changeSelectedTone)
        selectedTone.setAccessibilityLabel("選択範囲のトーン")
        selectedTone.widthAnchor.constraint(equalToConstant: 179).isActive = true

        let heading = NSTextField(labelWithString: "トーン番号別の適用範囲")
        heading.font = .boldSystemFont(ofSize: 15)
        let extractionBox = NSBox()
        extractionBox.title = "領域アルゴリズム"
        let controls = stack([extractionMethod,
            stack([stack([NSTextField(labelWithString: "線のしきい値"), threshold]), thresholdSlider], vertical: true),
            stack([stack([NSTextField(labelWithString: "球の半径（原寸px）"), radius]), radiusSlider], vertical: true),
            stack([previewRegionButton, confirmRegionButton, cancelRegionButton])], vertical: true)
        extractionBox.contentView = controls
        extractionBox.widthAnchor.constraint(equalToConstant: 271).isActive = true
        extractionBox.heightAnchor.constraint(equalToConstant: 206).isActive = true
        let sidebar = stack([heading, NSTextField(labelWithString: "領域内をクリックしてトーンを割り当てます。"),
            toneSample, stack([NSTextField(labelWithString: "追加するトーン"), newTone]),
            extractionBox, listScroll, stack([selectedTone, removeSelected]), status], vertical: true)
        sidebar.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        sidebar.widthAnchor.constraint(equalToConstant: 295).isActive = true
        listScroll.widthAnchor.constraint(equalToConstant: 271).isActive = true
        status.widthAnchor.constraint(equalToConstant: 271).isActive = true
        status.setContentCompressionResistancePriority(.required, for: .vertical)

        let workspace = stack([canvasScroll, sidebar])
        workspace.alignment = .top
        workspace.spacing = 0
        workspace.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        for pane in [canvasScroll, sidebar] {
            pane.heightAnchor.constraint(equalTo: workspace.heightAnchor).isActive = true
            pane.topAnchor.constraint(equalTo: workspace.topAnchor).isActive = true
        }
        let root = stack([toolbar, workspace], vertical: true)
        root.spacing = 0
        window.contentView = root
        toolbar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        workspace.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        refreshControls()
    }

    private func showStatus(_ message: String, error: Bool = false) {
        status.stringValue = message
        status.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func refreshControls() {
        let loaded = regions != nil
        openPSD.isEnabled = !busy
        openRegions.isEnabled = loaded && !busy
        let hasRegions = !(regions?.seeds.isEmpty ?? true)
        saveRegions.isEnabled = loaded && !busy
        exportPNG.isEnabled = hasRegions && !busy
        threshold.isEnabled = loaded && !busy
        thresholdSlider.isEnabled = threshold.isEnabled
        extractionMethod.isEnabled = loaded && !busy
        radius.isEnabled = loaded && !busy && extractionMethod.indexOfSelectedItem == 1
        radiusSlider.isEnabled = radius.isEnabled
        previewRegionButton.isEnabled = !busy && (candidatePoint != nil || selectedItem?.index != nil)
        confirmRegionButton.isEnabled = !busy && candidateSelection != nil
        cancelRegionButton.isEnabled = !busy && candidatePoint != nil
        newTone.isEnabled = loaded && !busy
        tonePreview.isEnabled = loaded
        let selectionIsEditable = selectedItem?.index != nil && !busy
        selectedTone.isEnabled = selectionIsEditable
        removeSelected.isEnabled = selectionIsEditable
    }

    private func setBusy(_ value: Bool) {
        busy = value
        if value { clearCandidate(); updateHover(nil) }
        refreshControls()
    }

    @objc private func toggleTonePreview() {
        changeDisplay(tonePreview.state == .on ? .tone : .regions)
    }

    @objc private func showOriginal() {
        changeDisplay(.original)
    }

    private func changeDisplay(_ display: DisplayMode) {
        canvas.stopFlash()
        canvas.mode = display
        clearCandidate()
        updateHover(nil)
        tonePreview.state = display == .tone ? .on : .off
        canvas.needsDisplay = true
    }

    @objc private func changeZoom() {
        let scales = [canvasScroll.fitScale, 0.5, 1, 2]
        let index = zoom.indexOfSelectedItem
        guard scales.indices.contains(index) else { return }
        canvasScroll.resizeCanvas(to: scales[index])
        if let item = wheelScaleItem {
            zoom.menu?.removeItem(item)
            wheelScaleItem = nil
        }
    }

    @objc private func resizeViewport() {
        canvasScroll.resizeCanvas(to: zoom.indexOfSelectedItem == 0 ? canvasScroll.fitScale : nil)
    }

    private func updateWheelZoomLabel(_ scale: CGFloat) {
        let title = "\(Int((scale * 100).rounded()))%（ホイール）"
        if let item = wheelScaleItem {
            if item.title != title { item.title = title }
            zoom.select(item)
        } else {
            zoom.addItem(withTitle: title)
            wheelScaleItem = zoom.lastItem
            zoom.select(wheelScaleItem)
        }
    }

    private func chooseFile(extension fileExtension: String, didChoose: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: fileExtension) ?? .data]
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url { didChoose(url) }
        }
    }

    @objc private func choosePSD() {
        guard !busy else { return }
        chooseFile(extension: "psd") { [weak self] url in self?.loadPSD(url) }
    }

    private func companionAssignments(for psd: URL) -> URL {
        psd.deletingPathExtension().appendingPathExtension("regions.json")
    }

    private func loadPSD(_ path: URL, restoring assignments: URL? = nil, usingHistory: Bool = false) {
        guard !busy else { return }
        let url = path.standardizedFileURL
        setBusy(true)
        showStatus("PSDを読み込み中…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Renderer.open(url) }
            DispatchQueue.main.async {
                guard let self else { return }
                do {
                    let (page, artwork, samples) = try result.get()
                    guard let image = NSImage(data: artwork) else {
                        throw EditorError(message: "原稿プレビューを開けません。")
                    }
                    self.source = url
                    self.regions = page.regions
                    self.revision += 1
                    self.artworkData = artwork
                    self.pageDPI = page.dpi
                    self.libraryEditor?.refreshPage()
                    if let library = page.regions.library { self.installLibrary(library, samples: samples) }
                    self.canvas.artwork = image
                    self.canvas.pixelSize = NSSize(width: page.regions.source.width,
                                                   height: page.regions.source.height)
                    self.canvas.stopFlash()
                    self.canvas.overlays = [:]
                    self.canvas.owners = Data()
                    self.groups = []
                    self.regionList.deselectAll(nil)
                    self.canvas.tone = nil
                    self.toneData = nil
                    self.window.title = "スクリーントーン編集 — \(url.lastPathComponent)"
                    self.refreshRegions()
                    self.zoom.selectItem(at: 0)
                    self.changeZoom()
                    self.showStatus("0 範囲")
                    self.recordRecentPSD(url)
                    self.setBusy(false)
                    let companion = self.companionAssignments(for: url)
                    let automatic = FileManager.default.fileExists(atPath: companion.path) ? companion : nil
                    let history = usingHistory ? self.recentFiles.lastAssignment(for: url) : nil
                    if let assignment = assignments ?? automatic ?? history {
                        self.loadAssignments(assignment)
                    }
                } catch {
                    self.setBusy(false)
                    self.showStatus("PSDを開けませんでした。 \(url.lastPathComponent)\n\(error.localizedDescription)",
                                    error: true)
                }
            }
        }
    }

    private func installLibrary(_ library: ToneLibrary, samples: ToneSamples) {
        presets = Dictionary(uniqueKeysWithValues: library.tones.map { ($0.id, $0) })
        presetIDs = library.tones.sorted { $0.number < $1.number }.map(\.id)
        self.samples = samples.images.compactMapValues { NSImage(data: $0) }
        populate(newTone, selected: library.defaultToneId)
        updateToneSample()
    }

    private func populate(_ popup: NSPopUpButton, selected: String) {
        popup.removeAllItems()
        for id in presetIDs {
            guard let preset = presets[id] else { continue }
            popup.addItem(withTitle: preset.title)
            popup.lastItem?.representedObject = id
            popup.lastItem?.attributedTitle = preset.coloredTitle()
        }
        if let index = presetIDs.firstIndex(of: selected) { popup.selectItem(at: index) }
    }

    @objc private func updateToneSample() {
        let id = newTone.selectedItem?.representedObject as? String
        toneSample.image = id.flatMap { samples[$0] }
    }

    private func selectTone(from item: RegionItem) {
        guard let index = presetIDs.firstIndex(where: { presets[$0]?.number == item.preset.number }) else { return }
        newTone.selectItem(at: index)
        updateToneSample()
    }

    private func updateHover(_ point: [Int]?) {
        guard candidatePoint == nil else { return }
        hoverPoint = canvas.mode == .regions && !busy ? point : nil
        if let hoverPoint, hoveredArea?.contains(hoverPoint) == true { return }
        canvas.hoverOutline = nil
        hoveredArea = nil
        guard hoverPoint != nil else {
            lastHoverPoint = nil
            hoverLookup?.invalidate()
            hoverLookup = nil
            return
        }
        guard !hoverRunning, hoverPoint != lastHoverPoint else { return }
        hoverLookup?.invalidate()
        hoverLookup = Timer.scheduledTimer(withTimeInterval: 0.075, repeats: false) { [weak self] _ in
            self?.loadHover()
        }
    }

    private func loadHover() {
        guard let point = hoverPoint, let source, let settings = extractionSettings(), !hoverRunning else { return }
        hoverRunning = true
        lastHoverPoint = point
        let expectedRevision = revision
        let stroke = min(12, max(1, Int(ceil(1.5 / canvas.imageScale))))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = try? Renderer.candidate(source, point: point, settings: settings, stroke: stroke).hover
            DispatchQueue.main.async {
                guard let self else { return }
                self.hoverRunning = false
                if self.revision == expectedRevision, self.candidatePoint == nil,
                   self.extractionSettings() == settings, let current = self.hoverPoint,
                   let result, result.contains(current), let image = NSImage(data: result.overlay.png) {
                    self.hoveredArea = result
                    self.canvas.hoverOutline = (image, result.overlay.frame)
                } else {
                    self.updateHover(self.hoverPoint)
                }
            }
        }
    }

    private var selectedItem: RegionItem? {
        let row = regionList.selectedRow
        return row < 0 ? nil : regionList.item(atRow: row) as? RegionItem
    }

    private func refreshRegions(selectedSeed: [Int]? = nil) {
        guard let regions else { return }
        let selectedGroup = selectedItem?.index == nil ? selectedItem?.preset.id : nil
        let collapsed = Set(groups.filter { !$0.children.isEmpty && !regionList.isItemExpanded($0) }
            .map { $0.preset.id })
        canvas.markers = zip(regions.seeds, regions.tones).compactMap { seed, id in
            presets[id].map { (seed, $0) }
        }
        canvas.stopFlash()

        let children = Dictionary(grouping: canvas.markers.enumerated(), by: { $0.element.preset.number })
        refreshingList = true
        groups = presetIDs.compactMap { id in
            guard let preset = presets[id] else { return nil }
            let group = RegionItem(preset: preset, title: preset.description)
            group.children = (children[preset.number] ?? []).map { index, marker in
                RegionItem(preset: preset, title: "範囲 \(index + 1)  (\(marker.seed[0]), \(marker.seed[1]))",
                           index: index)
            }
            return group
        }
        regionList.reloadData()
        for group in groups where !collapsed.contains(group.preset.id) {
            regionList.expandItem(group)
        }
        if let selectedSeed, let index = regions.seeds.firstIndex(of: selectedSeed) {
            selectRegion(index, focus: false)
        } else if let selectedGroup, let group = groups.first(where: { $0.preset.id == selectedGroup }) {
            regionList.selectRowIndexes(IndexSet(integer: regionList.row(forItem: group)),
                                        byExtendingSelection: false)
        } else {
            regionList.deselectAll(nil)
        }
        refreshingList = false
        syncSelection(flash: false)
    }

    private func selectRegion(_ index: Int, focus: Bool = true) {
        guard let group = groups.first(where: { $0.children.contains { $0.index == index } }),
              let item = group.children.first(where: { $0.index == index }) else { return }
        regionList.expandItem(group)
        let row = regionList.row(forItem: item)
        guard row >= 0 else { return }
        let wasRefreshing = refreshingList
        refreshingList = true
        regionList.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        refreshingList = wasRefreshing
        regionList.scrollRowToVisible(row)
        if !refreshingList { syncSelection(flash: false) }
        if focus { window.makeFirstResponder(regionList) }
    }

    private func syncSelection(flash: Bool) {
        clearCandidate()
        canvas.selectedRegion = selectedItem?.index
        canvas.stopFlash()
        if let index = selectedItem?.index, let settings = regions?.selections?[index]?.settings {
            extractionMethod.selectItem(at: settings.method == "trapped-ball" ? 1 : 0)
            threshold.integerValue = settings.threshold
            radius.integerValue = settings.radius
            syncExtractionSliders()
        }
        if let item = selectedItem {
            selectTone(from: item)
            if let index = item.index, let regions {
                populate(selectedTone, selected: regions.tones[index])
            }
            if flash { highlight(item) }
        }
        refreshControls()
    }

    private func highlight(_ item: RegionItem) {
        let indices = item.index.map { [$0] } ?? item.children.compactMap(\.index)
        guard !indices.isEmpty else { return }
        if canvas.mode != .regions { changeDisplay(.regions) }
        canvas.flash(Set(indices))
    }

    @objc private func flashSelectedItem() {
        if let item = selectedItem {
            selectTone(from: item)
            highlight(item)
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        if !refreshingList { syncSelection(flash: true) }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? RegionItem)?.children.count ?? groups.count
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? RegionItem else { return false }
        return !item.children.isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? RegionItem)?.children ?? groups)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?,
                     item: Any) -> NSView? {
        guard let item = item as? RegionItem else { return nil }
        let title = NSTextField(labelWithString: item.title)
        title.lineBreakMode = .byTruncatingTail
        guard item.index == nil else { return title }
        let badge = NSTextField(labelWithString: String(item.preset.number))
        badge.alignment = .center
        badge.textColor = .white
        badge.font = .boldSystemFont(ofSize: 11)
        badge.drawsBackground = true
        badge.backgroundColor = item.preset.tint
        badge.widthAnchor.constraint(equalToConstant: 20).isActive = true
        badge.heightAnchor.constraint(equalToConstant: 16).isActive = true
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 4
        badge.layer?.masksToBounds = true
        return stack([badge, title])
    }

    private func extractionSettings() -> ExtractionSettings? {
        guard let cutoff = Int(threshold.stringValue), (1...255).contains(cutoff) else { return nil }
        let trapped = extractionMethod.indexOfSelectedItem == 1
        let size = trapped ? Int(radius.stringValue) : (Int(radius.stringValue) ?? 3)
        guard let size, !trapped || (1...32).contains(size) else { return nil }
        return ExtractionSettings(method: trapped ? "trapped-ball" : "flood",
                                  threshold: cutoff, radius: (1...32).contains(size) ? size : 3)
    }

    private func clearCandidate() {
        candidateToken = UUID()
        candidatePoint = nil
        candidateIndex = nil
        candidateSelection = nil
        canvas.hoverOutline = nil
        hoveredArea = nil
        lastHoverPoint = nil
    }

    private func syncExtractionSliders() {
        for (field, slider) in [(threshold, thresholdSlider), (radius, radiusSlider)] {
            if let value = Int(field.stringValue),
               Double(value) >= slider.minValue, Double(value) <= slider.maxValue {
                slider.integerValue = value
            }
        }
    }

    @objc private func extractionNumberEdited(_ notification: Notification) {
        syncExtractionSliders()
        extractionFieldEdited()
    }

    @objc private func extractionSliderChanged(_ slider: NSSlider) {
        let field = slider === thresholdSlider ? threshold : radius
        let value = Int(slider.doubleValue.rounded())
        slider.integerValue = value
        field.integerValue = value
        extractionFieldEdited()
    }

    private func extractionFieldEdited() {
        candidateToken = UUID()
        candidateSelection = nil
        canvas.hoverOutline = nil
        hoveredArea = nil
        lastHoverPoint = nil
        refreshControls()
    }

    @objc private func previewExtraction() {
        if let point = candidatePoint {
            startExtraction(at: point, index: candidateIndex)
        } else if let index = selectedItem?.index, let regions {
            startExtraction(at: regions.seeds[index], index: index)
        } else {
            extractionFieldEdited()
        }
    }

    private func startExtraction(at point: [Int], index: Int?, commitTone: String? = nil) {
        guard !busy, let source else { return }
        if canvas.mode != .regions { changeDisplay(.regions) }
        updateHover(nil)
        candidatePoint = point
        candidateIndex = index
        extractionFieldEdited()
        guard let settings = extractionSettings() else {
            showStatus("線のしきい値は1〜255、球半径は1〜32の整数を指定してください。", error: true)
            return
        }
        let token = candidateToken
        let expectedRevision = revision
        let stroke = min(12, max(1, Int(ceil(1.5 / canvas.imageScale))))
        showStatus("領域候補を抽出中…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Renderer.candidate(source, point: point, settings: settings, stroke: stroke) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.candidateToken == token, self.revision == expectedRevision else { return }
                do {
                    let preview = try result.get()
                    if let hover = preview.hover, let image = NSImage(data: hover.overlay.png) {
                        self.canvas.hoverOutline = (image, hover.overlay.frame)
                    }
                    if let issue = preview.issue {
                        self.showStatus(issue, error: true)
                    } else if let hover = preview.hover, self.canvas.overlapsExistingRegion(hover, excluding: index) {
                        self.showStatus("候補が設定済みの別の範囲と重なっています。", error: true)
                    } else {
                        self.candidateSelection = preview.selection
                        if let commitTone {
                            self.commitExtraction(tone: commitTone)
                        } else {
                            self.showStatus("赤い輪郭を確認し、「領域を確定」を押してください。")
                        }
                    }
                } catch {
                    self.showStatus(error.localizedDescription, error: true)
                }
                self.refreshControls()
            }
        }
    }

    @objc private func cancelExtraction() {
        syncSelection(flash: false)
        showStatus("領域候補を取り消しました。")
    }

    @objc private func confirmExtraction() {
        commitExtraction(tone: newTone.selectedItem?.representedObject as? String)
    }

    private func commitExtraction(tone: String?) {
        guard var next = regions, let point = candidatePoint, let selection = candidateSelection,
              extractionSettings() == selection.settings else { return }
        var selections = next.selections ?? Array(repeating: nil, count: next.seeds.count)
        if let index = candidateIndex {
            selections[index] = selection
        } else {
            guard let tone else { return }
            next.seeds.append(point)
            next.tones.append(tone)
            selections.append(selection)
        }
        next.selections = selections
        update(next, selecting: point)
    }

    private struct RegionMenuTarget {
        let revision: Int
        let index: Int
        var tone: String?
    }

    private func showRegionMenu(_ index: Int, event: NSEvent) {
        guard !busy, let regions, regions.seeds.indices.contains(index) else { return }
        selectRegion(index)
        let menu = NSMenu()
        let remove = NSMenuItem(title: "範囲を解除", action: #selector(removeFromMenu(_:)), keyEquivalent: "")
        remove.target = self
        remove.representedObject = RegionMenuTarget(revision: revision, index: index)
        menu.addItem(remove)
        let change = NSMenuItem(title: "番号変更", action: nil, keyEquivalent: "")
        let choices = NSMenu()
        for id in presetIDs {
            guard let preset = presets[id] else { continue }
            let item = NSMenuItem(title: preset.title, action: #selector(changeFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = RegionMenuTarget(revision: revision, index: index, tone: id)
            item.state = id == regions.tones[index] ? .on : .off
            choices.addItem(item)
        }
        change.submenu = choices
        menu.addItem(change)
        NSMenu.popUpContextMenu(menu, with: event, for: canvas)
    }

    @objc private func changeSelectedTone() {
        if let index = selectedItem?.index, let id = selectedTone.selectedItem?.representedObject as? String {
            changeTone(at: index, to: id)
        }
    }

    @objc private func changeFromMenu(_ item: NSMenuItem) {
        if let target = item.representedObject as? RegionMenuTarget, target.revision == revision,
           let id = target.tone {
            changeTone(at: target.index, to: id)
        }
    }

    private func changeTone(at index: Int, to id: String) {
        guard var next = regions, next.tones.indices.contains(index), next.tones[index] != id else { return }
        next.tones[index] = id
        update(next, selecting: next.seeds[index])
    }

    @objc private func removeSelectedRegion() {
        if let index = selectedItem?.index { removeRegion(at: index) }
    }

    @objc private func removeFromMenu(_ item: NSMenuItem) {
        if let target = item.representedObject as? RegionMenuTarget, target.revision == revision {
            removeRegion(at: target.index)
        }
    }

    private func removeRegion(at index: Int) {
        guard var next = regions, next.seeds.indices.contains(index) else { return }
        next.seeds.remove(at: index)
        next.tones.remove(at: index)
        next.selections?.remove(at: index)
        update(next)
    }

    private func update(_ input: Regions, selecting seed: [Int]? = nil,
                        completion: ((String?) -> Void)? = nil) {
        guard !busy, let source, let pageDPI else {
            completion?("原稿を開くか、処理の完了を待ってください。")
            return
        }
        var normalized = input
        if normalized.version < 3 {
            normalized.version = 3
            normalized.selections = Array(repeating: nil, count: input.seeds.count)
        }
        let next = normalized
        let changedLibrary = next.library != regions?.library
        let previousSelection = selectedItem?.index.flatMap { regions?.seeds[$0] }
        setBusy(true)
        showStatus("プレビューを更新中…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                let preview = try Renderer.preview(source, next)
                let samples = try changedLibrary ? next.library.map { try Renderer.samples($0, dpi: pageDPI) } : nil
                return (preview, samples)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                var failure: String?
                do {
                    let (preview, samples) = try result.get()
                    guard let tone = NSImage(data: preview.tone) else {
                        throw EditorError(message: "トーンプレビューを開けません。")
                    }
                    let overlays = try preview.overlays.mapValues { asset in
                        guard let image = NSImage(data: asset.png) else {
                            throw EditorError(message: "範囲プレビューを開けません。")
                        }
                        return (image, asset.frame)
                    }
                    var stored = next
                    stored.selections = preview.selections.map { Optional($0) }
                    self.regions = stored
                    if let library = next.library, let samples { self.installLibrary(library, samples: samples) }
                    self.revision += 1
                    self.canvas.overlays = overlays
                    self.canvas.owners = preview.owners
                    self.canvas.tone = tone
                    self.toneData = preview.tone
                    self.showStatus("\(next.seeds.count) 範囲 · \(preview.pixels.formatted()) px")
                } catch {
                    failure = error.localizedDescription
                    self.showStatus(error.localizedDescription, error: true)
                }
                self.refreshRegions(selectedSeed: failure == nil ? seed ?? previousSelection : previousSelection)
                self.setBusy(false)
                completion?(failure)
            }
        }
    }

    @objc private func chooseRegions() {
        guard !busy, source != nil else { return }
        chooseFile(extension: "json") { [weak self] url in self?.loadAssignments(url) }
    }

    private func loadAssignments(_ url: URL) {
        guard !busy, let source else { return }
        do {
            let data = try Data(contentsOf: url)
            var next = try JSONDecoder().decode(Regions.self, from: data)
            if next.version == 1 {
                next.library = try Renderer.defaultLibrary()
                next.version = 2
            }
            if next.version == 3,
               next.selections?.count != next.seeds.count || next.selections?.contains(where: { $0 == nil }) == true {
                throw EditorError(message: "確定済みの領域マスクが欠けています。")
            }
            update(next) { [weak self] error in
                guard let self else { return }
                if let error {
                    self.showStatus("範囲JSONを開けませんでした。 \(url.lastPathComponent)\n\(error)", error: true)
                } else {
                    self.recordRecentAssignment(url, for: source)
                    self.showStatus("\(url.lastPathComponent) を読み込みました。 \(self.regions?.seeds.count ?? 0) 範囲")
                }
            }
        } catch {
            showStatus("範囲JSONを開けませんでした。 \(url.lastPathComponent)\n\(error.localizedDescription)", error: true)
        }
    }

    private func save(_ data: Data, filename: String, type: UTType,
                      onSaved: ((URL) -> Void)? = nil) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = filename
        panel.directoryURL = source?.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] result in
            guard let self, result == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
                onSaved?(url)
                self.showStatus("\(url.lastPathComponent) を保存しました。")
            } catch {
                self.showStatus(error.localizedDescription, error: true)
            }
        }
    }

    @objc private func saveAssignments() {
        guard let regions, let source else { return }
        do {
            save(try encodeDocument(regions), filename: companionAssignments(for: source).lastPathComponent,
                 type: .json) { [weak self] url in
                self?.recordRecentAssignment(url, for: source)
            }
        } catch {
            showStatus(error.localizedDescription, error: true)
        }
    }

    @objc private func exportTone() {
        guard let toneData, let source else { return }
        save(toneData, filename: source.deletingPathExtension().lastPathComponent + "-tone.png", type: .png)
    }
}

final class ToneLibraryEditor: NSObject, NSTableViewDataSource, NSTableViewDelegate,
                               NSTextFieldDelegate, NSWindowDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 595),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private let table = NSTableView()
    private let name = NSTextField()
    private let number = NSTextField()
    private let label = NSTextField()
    private let color = NSTextField()
    private let density = NSTextField()
    private let lpi = NSTextField()
    private let angle = NSTextField()
    private let densitySlider = NSSlider(value: 20, minValue: 0.1, maxValue: 50, target: nil, action: nil)
    private let lpiSlider = NSSlider(value: 12, minValue: 0.1, maxValue: 150, target: nil, action: nil)
    private let angleSlider = NSSlider(value: 45, minValue: 0, maxValue: 179.9, target: nil, action: nil)
    private var parameterControls: [(NSSlider, NSTextField)] {
        [(densitySlider, density), (lpiSlider, lpi), (angleSlider, angle)]
    }
    private let patterns = [
        (id: "round-dot", title: "丸網"),
        (id: "line", title: "万線"),
        (id: "square-dot", title: "四角網"),
        (id: "diamond-dot", title: "菱形網"),
    ]
    private let pattern = NSPopUpButton()
    private let id = NSTextField(labelWithString: "")
    private let sample = NSImageView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private lazy var saveButton = button("保存", #selector(saveDefinition))
    private lazy var saveAsButton = button("別名で保存…", #selector(saveDefinitionAs))
    private lazy var applyButton = button("この原稿に適用…", #selector(applyDefinition))
    private let bundled: ToneLibrary
    private let queue = DispatchQueue(label: "screentone.tone-samples", qos: .userInitiated)
    private var draft: ToneLibrary
    private var saved: ToneLibrary
    private var file: URL?
    private var selected = 0
    private var reloading = false
    private var fieldsValid = true
    private var work: DispatchWorkItem?
    private var report: ToneSamples?
    private var applying = false
    private var readingFile = false
    var currentDPI: () -> Double? = { nil }
    var onApply: ((ToneLibrary, Double, @escaping (String?) -> Void) -> Void)?

    init(library: ToneLibrary, bundled: ToneLibrary) {
        draft = library
        saved = library
        self.bundled = bundled
        super.init()
        makeWindow()
        reload()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        validateDraft()
    }

    func refreshPage() {
        if window.isVisible { validateDraft() }
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let view = NSStackView(views: views)
        view.spacing = 8
        view.alignment = .centerY
        return view
    }

    private func column(_ views: [NSView]) -> NSStackView {
        let view = NSStackView(views: views)
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 9
        return view
    }

    private func field(_ title: String, _ control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.widthAnchor.constraint(equalToConstant: 115).isActive = true
        control.widthAnchor.constraint(equalToConstant: 270).isActive = true
        control.setAccessibilityLabel(title)
        return row([label, control])
    }

    private func parameterField(_ title: String, _ slider: NSSlider, _ input: NSTextField) -> NSStackView {
        slider.target = self
        slider.action = #selector(parameterSliderChanged(_:))
        slider.isContinuous = true
        slider.setAccessibilityLabel(title)
        input.widthAnchor.constraint(equalToConstant: 72).isActive = true
        input.setAccessibilityLabel(title + "の入力値")
        return field(title, row([slider, input]))
    }

    @objc private func parameterSliderChanged(_ slider: NSSlider) {
        guard let (_, input) = parameterControls.first(where: { $0.0 === slider }) else { return }
        let value = (slider.doubleValue * 10).rounded() / 10
        if window.firstResponder is NSTextView, !window.makeFirstResponder(nil) { return }
        input.stringValue = String(value)
        commitFields()
    }

    private func syncParameterSliders(dpi: Double) {
        let maxLPI = (dpi / 4 * 10).rounded(.down) / 10
        lpiSlider.maxValue = max(0.1, maxLPI)
        lpiSlider.isEnabled = maxLPI >= lpiSlider.minValue
        for (slider, input) in parameterControls {
            guard let value = Double(input.stringValue), value.isFinite else { continue }
            slider.doubleValue = min(max(value, slider.minValue), slider.maxValue)
        }
    }

    private func makeWindow() {
        window.title = "トーン定義"
        window.minSize = NSSize(width: 730, height: 550)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        let toolbar = row([button("新規", #selector(newDefinition)), button("定義を開く…", #selector(openDefinition)),
                           saveButton, saveAsButton, applyButton])

        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tones")))
        table.headerView = nil
        table.rowHeight = 24
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = self
        table.dataSource = self
        table.setAccessibilityLabel("定義済みトーン")
        let list = NSScrollView()
        list.documentView = table
        list.hasVerticalScroller = true
        list.widthAnchor.constraint(equalToConstant: 230).isActive = true
        list.heightAnchor.constraint(greaterThanOrEqualToConstant: 285).isActive = true
        let left = column([list, row([button("追加", #selector(addTone)), button("複製", #selector(duplicateTone)),
                                      button("削除", #selector(deleteTone))])])
        let inputs = [name, number, label, color, density, lpi, angle]
        for input in inputs {
            input.delegate = self
            input.target = self
            input.action = #selector(commitFields)
        }
        pattern.addItems(withTitles: patterns.map(\.title))
        pattern.target = self
        pattern.action = #selector(commitFields)
        sample.imageScaling = .scaleProportionallyUpOrDown
        sample.setAccessibilityLabel("トーンの見本")
        sample.widthAnchor.constraint(equalToConstant: 270).isActive = true
        sample.heightAnchor.constraint(equalToConstant: 70).isActive = true
        let right = column([field("固定ID", id), field("トーン番号", number), field("名称", label),
                            field("表示色", color), field("パターン", pattern),
                            parameterField("濃度（%）", densitySlider, density),
                            parameterField("線数（lpi）", lpiSlider, lpi),
                            parameterField("角度（°）", angleSlider, angle),
                            field("トーン見本", sample), button("このトーンを既定にする", #selector(makeDefault))])
        let body = row([left, right])
        body.alignment = .top
        let root = column([toolbar, field("定義名", name), body, status])
        root.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        window.contentView = root
        status.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28).isActive = true
    }

    private func reload() {
        reloading = true
        fieldsValid = true
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        name.stringValue = draft.name
        let tone = draft.tones[selected]
        id.stringValue = tone.id
        number.stringValue = String(tone.number)
        label.stringValue = tone.label
        color.stringValue = tone.color
        pattern.selectItem(at: patterns.firstIndex { $0.id == tone.pattern } ?? -1)
        density.stringValue = String(tone.density * 100)
        lpi.stringValue = String(tone.lpi)
        angle.stringValue = String(tone.angle)
        reloading = false
        validateDraft()
    }

    private func readFields() -> Bool {
        guard patterns.indices.contains(pattern.indexOfSelectedItem),
              let numberValue = Int(number.stringValue), let densityValue = Double(density.stringValue),
              let lpiValue = Double(lpi.stringValue), let angleValue = Double(angle.stringValue),
              [densityValue, lpiValue, angleValue].allSatisfy(\.isFinite) else { return false }
        draft.name = name.stringValue
        draft.tones[selected].number = numberValue
        draft.tones[selected].label = label.stringValue
        draft.tones[selected].color = color.stringValue
        draft.tones[selected].pattern = patterns[pattern.indexOfSelectedItem].id
        if densityValue != draft.tones[selected].density * 100 {
            draft.tones[selected].density = densityValue / 100
        }
        draft.tones[selected].lpi = lpiValue
        draft.tones[selected].angle = angleValue
        return true
    }

    @objc private func commitFields() {
        guard !reloading else { return }
        fieldsValid = readFields()
        if fieldsValid { refreshToneRow() }
        validateDraft()
    }

    func controlTextDidChange(_ obj: Notification) { commitFields() }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard fieldsValid, !reloading else { return }
        let key = draft.tones[selected].id
        let ordered = draft.tones.sorted { $0.number < $1.number }
        if ordered != draft.tones {
            draft.tones = ordered
            selected = ordered.firstIndex { $0.id == key } ?? selected
            reload()
        }
    }

    private func refreshToneRow() {
        let columns = IndexSet(integersIn: 0..<table.numberOfColumns)
        table.reloadData(forRowIndexes: IndexSet(integer: selected), columnIndexes: columns)
    }

    private func validateDraft() {
        let dpi = currentDPI() ?? 600
        syncParameterSliders(dpi: dpi)
        work?.cancel()
        report = nil
        sample.image = nil
        updateButtons()
        guard fieldsValid else {
            status.stringValue = "番号、濃度、線数、角度を数値で入力してください。"
            return
        }
        status.stringValue = "定義を検証中…"
        let snapshot = draft
        let task = DispatchWorkItem { [weak self] in
            let result = Result { try Renderer.samples(snapshot, dpi: dpi) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.fieldsValid, self.draft == snapshot,
                      (self.currentDPI() ?? 600) == dpi else { return }
                switch result {
                case .success(let report):
                    self.report = report
                    self.sample.image = report.images[self.draft.tones[self.selected].id].flatMap { NSImage(data: $0) }
                    let errors = report.issues.values.sorted().joined(separator: "\n")
                    self.status.stringValue = errors.isEmpty ? "見本  \(dpi.formatted()) dpi" : errors
                case .failure(let error):
                    self.status.stringValue = error.localizedDescription
                }
                self.updateButtons()
            }
        }
        work = task
        queue.asyncAfter(deadline: .now() + 0.12, execute: task)
    }

    private func updateButtons() {
        saveButton.isEnabled = report != nil && !applying && !readingFile
        saveAsButton.isEnabled = saveButton.isEnabled
        applyButton.isEnabled = report?.issues.isEmpty == true && currentDPI() != nil && !applying && !readingFile
        window.isDocumentEdited = draft != saved || !fieldsValid
    }

    func numberOfRows(in tableView: NSTableView) -> Int { draft.tones.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
        let tone = draft.tones[index]
        let suffix = tone.id == draft.defaultToneId ? "（既定）" : ""
        let field = NSTextField(labelWithString: "")
        field.attributedStringValue = tone.coloredTitle(suffix: suffix)
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    func selectionShouldChange(in tableView: NSTableView) -> Bool { fieldsValid && !readingFile }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !reloading, draft.tones.indices.contains(table.selectedRow) else { return }
        selected = table.selectedRow
        reload()
    }

    private func insertTone(_ original: TonePreset?) {
        guard fieldsValid, !readingFile else { return }
        let used = Set(draft.tones.map(\.number))
        guard let freeNumber = (1...999).first(where: { !used.contains($0) }) else { return }
        let tone = TonePreset(id: UUID().uuidString.lowercased(), number: freeNumber,
                             label: original.map { $0.label + " のコピー" } ?? "新しいトーン",
                             color: original?.color ?? "#007C91", pattern: original?.pattern ?? "round-dot",
                             density: original?.density ?? 0.20, lpi: original?.lpi ?? 12,
                             angle: original?.angle ?? 45)
        draft.tones.append(tone)
        draft.tones.sort { $0.number < $1.number }
        selected = draft.tones.firstIndex { $0.id == tone.id } ?? 0
        reload()
        table.scrollRowToVisible(selected)
    }

    @objc private func addTone() { insertTone(nil) }
    @objc private func duplicateTone() { insertTone(draft.tones[selected]) }

    @objc private func deleteTone() {
        guard !readingFile, draft.tones.count > 1 else {
            status.stringValue = "定義には少なくとも1種類のトーンが必要です。"
            return
        }
        let removed = draft.tones.remove(at: selected)
        selected = min(selected, draft.tones.count - 1)
        if removed.id == draft.defaultToneId { draft.defaultToneId = draft.tones[selected].id }
        reload()
    }

    @objc private func makeDefault() {
        guard fieldsValid, !readingFile else { return }
        draft.defaultToneId = draft.tones[selected].id
        reload()
    }

    private func discardChanges() -> Bool {
        guard draft != saved || !fieldsValid else { return true }
        let alert = NSAlert()
        alert.messageText = "未保存の変更を破棄しますか？"
        alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: "破棄")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !applying, !readingFile, discardChanges() else { return false }
        draft = saved
        selected = 0
        reload()
        return true
    }

    private func replace(with library: ToneLibrary, file: URL?) {
        draft = library
        draft.tones.sort { $0.number < $1.number }
        saved = draft
        self.file = file
        selected = 0
        window.title = file.map { "トーン定義 — \($0.lastPathComponent)" } ?? "トーン定義"
        reload()
    }

    @objc private func newDefinition() {
        guard !readingFile, !applying, discardChanges() else { return }
        replace(with: bundled, file: nil)
    }

    @objc private func openDefinition() {
        guard !readingFile, !applying, discardChanges() else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.readingFile = true
            self.updateButtons()
            let dpi = self.currentDPI() ?? 600
            self.queue.async { [weak self] in
                let result = Result {
                    let library = try JSONDecoder().decode(ToneLibrary.self, from: Data(contentsOf: url))
                    _ = try Renderer.samples(library, dpi: dpi)
                    return library
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.readingFile = false
                    do { self.replace(with: try result.get(), file: url) }
                    catch { self.status.stringValue = error.localizedDescription }
                    self.updateButtons()
                }
            }
        }
    }

    @objc private func saveDefinition() {
        if let file { writeDefinition(to: file) } else { saveDefinitionAs() }
    }

    @objc private func saveDefinitionAs() {
        guard report != nil else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = file?.lastPathComponent ?? "トーン定義.tones.json"
        panel.beginSheetModal(for: window) { [weak self] result in
            if result == .OK, let url = panel.url { self?.writeDefinition(to: url) }
        }
    }

    private func writeDefinition(to url: URL) {
        guard report != nil else { return }
        do {
            var library = draft
            library.tones.sort { $0.number < $1.number }
            try encodeDocument(library).write(to: url, options: .atomic)
            saved = draft
            file = url
            window.title = "トーン定義 — \(url.lastPathComponent)"
            status.stringValue = "\(url.lastPathComponent) を保存しました。"
            updateButtons()
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func applyDefinition() {
        guard !applying, let dpi = currentDPI(), let onApply else { return }
        // Revalidate if the active page or draft changed since the displayed sample.
        let library = draft
        applying = true
        updateButtons()
        queue.async { [weak self] in
            let result = Result { try Renderer.samples(library, dpi: dpi) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                do {
                    let report = try result.get()
                    guard self.fieldsValid, self.draft == library else {
                        throw EditorError(message: "定義が変更されました。見本を確認して再度適用してください。")
                    }
                    guard report.issues.isEmpty else {
                        throw EditorError(message: report.issues.values.sorted().joined(separator: "\n"))
                    }
                    onApply(library, dpi) { [weak self] error in
                        self?.finishApply(error)
                    }
                } catch {
                    self.finishApply(error.localizedDescription)
                }
            }
        }
    }

    private func finishApply(_ error: String?) {
        applying = false
        status.stringValue = error ?? "原稿に適用しました。"
        updateButtons()
    }
}

let application = NSApplication.shared
let editor = Editor()
application.setActivationPolicy(.regular)
application.delegate = editor
application.run()
