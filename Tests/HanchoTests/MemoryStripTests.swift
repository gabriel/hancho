import FritzChatCore
import FritzChatUI
import SwiftUI
import XCTest
@testable import Hancho

@MainActor final class MemoryStripTests: XCTestCase {
    func testMigratesTheOldDefaultAndRespectsCustomLayouts() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func upgrade(_ options: MemoryOptions, layout: MemoryLayoutChoice = .init()) throws -> MemoryPreferences {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(try JSONEncoder().encode(options), forKey: "memoryMenu.options.v1")
            defaults.set(try JSONEncoder().encode(layout), forKey: "memoryMenu.layout.v1")
            return MemoryPreferences(defaults: defaults)
        }

        XCTAssertEqual(MemoryPreferences(defaults: defaults).options.stripStyle, .stacked)
        let original = MemoryOptions(theme: .dark, stripStyle: .pairs, warning: 45, notify: [.pressure])
        let migrated = try upgrade(original)
        XCTAssertEqual(migrated.options.stripStyle, .stacked)
        XCTAssertEqual(migrated.options.warning, 45)
        XCTAssertEqual(migrated.options.theme, .dark)
        XCTAssertEqual(migrated.options.notify, [.pressure])
        let layout = MemoryLayoutChoice(pins: [.swap, .ram], hidden: [.host])
        XCTAssertEqual(try upgrade(original, layout: layout).options.stripStyle, .pairs)
        XCTAssertEqual(try upgrade(MemoryOptions(stripStyle: .labels)).options.stripStyle, .labels)
        XCTAssertEqual(try upgrade(MemoryOptions(maxSources: 1, stripStyle: .pairs)).options.maxSources, 1)
        let icon = try upgrade(MemoryOptions(maxSources: 0, stripStyle: .pairs), layout: layout)
        XCTAssertEqual(icon.options.stripStyle, .icon)
        XCTAssertGreaterThan(icon.options.maxSources, 0)
        for style in MemoryOptions.StripStyle.allCases {
            icon.options.stripStyle = style
            let restored = MemoryPreferences(defaults: defaults)
            XCTAssertEqual(restored.options.stripStyle, style)
            XCTAssertEqual(restored.layout, layout)
        }
    }

    func testDefaultStacksThreePinsAndCompactKeepsTheOthersOnHover() throws {
        let sample = MemorySample(system: MemoryFixture.system, model: try MemoryFixture.glimmer())
        var layout = MemoryLayoutChoice()
        var options = MemoryOptions()
        func board() -> MemoryBoard { MemoryBoard(sample: sample, options: options, layout: layout) }
        func strip() -> MemoryStrip { MemoryStrip(board(), width: 380) }

        let stacked = strip()
        let ram = try XCTUnwrap(board().rows.first?.compact)
        XCTAssertEqual(stacked.groups.count, 1)
        XCTAssertEqual(stacked.groups.first?.columns, [[ram], [MemoryReading.bytes(14_206_761_984, compact: true), "32K"]])
        options.stripStyle = .compact
        let compact = strip()
        XCTAssertEqual(compact.groups.count, 1)
        XCTAssertEqual(compact.groups.first?.columns, [[ram]])
        XCTAssertTrue(compact.spoken.contains("Model buffers"))
        XCTAssertTrue(compact.spoken.contains("Window"))
        XCTAssertEqual(board().chatStrip.groups.count, 3)
        XCTAssertEqual(stacked.spoken, compact.spoken)
        options.stripStyle = .icon
        XCTAssertTrue(strip().groups.isEmpty)
        XCTAssertEqual(strip().spoken, compact.spoken)
        options.stripStyle = .compact
        layout.move(.context, to: .system)
        XCTAssertEqual(strip().groups.first?.columns, [["32K"]])
        layout.hidden.insert(.window)
        XCTAssertFalse(strip().spoken.contains("Window"))
        options.priorityOnly = true
        XCTAssertEqual(strip().groups, compact.groups)
        layout.pins.remove(.ram)
        XCTAssertTrue(strip().groups.isEmpty)
        XCTAssertTrue(layout.pins.contains(.window))
    }

    func testLoadingPressureAndPrivacyPrecedence() throws {
        var sample = MemorySample(system: MemoryFixture.system, model: LocalModelStatus(
            id: "private", name: "Private Model", phase: .starting, loadProgress: 0.52))
        var options = MemoryOptions()
        var layout = MemoryLayoutChoice()
        func strip() -> MemoryStrip {
            MemoryStrip(MemoryBoard(sample: sample, options: options, layout: layout), width: 200, update: true)
        }

        XCTAssertEqual(strip().icon, "arrow.down.circle")
        XCTAssertEqual(strip().groups.first?.columns, [["52%"]])
        XCTAssertTrue(strip().update)
        layout.hidden.insert(.buffers)
        XCTAssertFalse(strip().groups.contains { $0.columns.contains(["52%"]) })
        layout.hidden.remove(.buffers)
        options.stripStyle = .pairs
        for combined in [false, true] {
            options.combineModel = combined
            XCTAssertEqual(strip().groups.map(\.symbol), ["memorychip", "arrow.down.circle"])
            XCTAssertEqual(strip().groups.last?.columns, [["52%"]])
            XCTAssertTrue(layout.pins.contains(.window))
        }
        options.stripStyle = .compact
        sample.model?.loadProgress = 1
        XCTAssertEqual(strip().icon, "hourglass")
        XCTAssertTrue(strip().spoken.contains("Preparing context"))
        sample.system.pressure = .warning
        XCTAssertEqual(strip().icon, "exclamationmark.triangle.fill")
        XCTAssertTrue(strip().spoken.contains("Warning"))
        sample.system.pressure = .critical
        XCTAssertEqual(strip().icon, "exclamationmark.octagon.fill")
        layout.hidden.insert(.pressure)
        XCTAssertEqual(strip().icon, "hourglass")
        XCTAssertFalse(strip().spoken.contains("Critical"))
        layout.hidden.remove(.pressure)
        options.privacy = true
        for style in MemoryOptions.StripStyle.allCases {
            options.stripStyle = style
            XCTAssertTrue(strip().groups.isEmpty)
            XCTAssertEqual(strip().icon, "memorychip")
            XCTAssertFalse(strip().update)
            XCTAssertEqual(strip().spoken, "Hancho")
        }
    }

    func testDrawingFitsTheBudgetAndPrioritizesValuesOverNames() throws {
        var sample = MemorySample(system: MemoryFixture.system, model: try MemoryFixture.glimmer())
        sample.system.pressure = .warning
        var options = MemoryOptions(stripStyle: .pairs, showName: true)
        var layout = MemoryLayoutChoice()
        func strip(_ width: CGFloat) -> MemoryStrip {
            MemoryStrip(MemoryBoard(sample: sample, options: options, layout: layout), width: width, update: true)
        }
        XCTAssertEqual(strip(380).groups[1].name, "Muse Glimmer")
        let narrow = strip(180)
        XCTAssertEqual(narrow.groups.count, 3)
        XCTAssertNil(narrow.groups[1].name)
        layout.pins = Set(MemoryMetric.allCases)
        options.maxSources = MemorySource.allCases.count
        for style in MemoryOptions.StripStyle.allCases {
            options.stripStyle = style
            for width: CGFloat in [20, 24, 42, 53, 78, 100, 136, 175, 220, 265, 380] {
                let drawing = strip(width)
                let image = try XCTUnwrap(drawing.image())
                XCTAssertTrue(image.isTemplate)
                XCTAssertEqual(image.size.height, 20)
                XCTAssertLessThanOrEqual(image.size.width, width, "\(style), \(drawing.groups)")
                XCTAssertEqual(drawing.icon, "exclamationmark.triangle.fill")
                XCTAssertTrue(drawing.update)
            }
        }
    }

    func testMenuBarStylesAndStates() throws {
        for style in MemoryOptions.StripStyle.allCases {
            let loaded = try XCTUnwrap(MemoryStripExample.loaded.strip(style).image())
            let update = try XCTUnwrap(MemoryStripExample.update.strip(style).image())
            XCTAssertEqual(loaded.size.width, update.size.width)
            for example in MemoryStripExample.allCases {
                let strip = example.strip(style)
                XCTAssertNotNil(NSImage(systemSymbolName: strip.icon, accessibilityDescription: nil), strip.icon)
                let image = try XCTUnwrap(strip.image())
                XCTAssertEqual(image.size.height, 20)
                let limit: CGFloat = switch style {
                case .icon: 20
                case .compact: 55
                case .stacked: 90
                case .pairs: 165
                case .labels: 195
                }
                XCTAssertLessThanOrEqual(image.size.width, limit, "\(style) · \(example)")
            }
            let combined = MemoryStripExample.warningUpdate.strip(style)
            XCTAssertEqual(combined.icon, "exclamationmark.triangle.fill")
            XCTAssertTrue(combined.update)
            XCTAssertEqual(try XCTUnwrap(combined.image()).size.width, loaded.size.width)
            let generating = MemoryStripExample.running.strip(style)
            XCTAssertTrue(generating.icon == "waveform" || generating.groups.contains { $0.symbol == "waveform" })
            print("Hancho \(style.title) · pressure + update · \(loaded.size.width) pt")
        }

        guard let path = ProcessInfo.processInfo.environment["HANCHO_SNAPSHOTS"] else { return }
        let directory = URL(filePath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for scheme in [ColorScheme.light, .dark] {
            let renderer = ImageRenderer(content: StripGallery().environment(\.colorScheme, scheme))
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: directory.appending(path: scheme == .dark ? "menu-strips-dark.png" : "menu-strips.png"))
        }
    }
}

private struct StripGallery: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let styles = MemoryOptions.StripStyle.allCases
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("Menu bar").frame(width: 148, alignment: .leading)
                ForEach(styles, id: \.self) { style in
                    Text(style.title).frame(width: width(style))
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .frame(height: 44)
            ForEach(MemoryStripExample.allCases, id: \.self) { example in
                let highlight = example == .warningUpdate
                Divider()
                HStack(spacing: 0) {
                    Text(example.rawValue).frame(width: 148, alignment: .leading)
                    ForEach(styles, id: \.self) { style in
                        MemoryStripView(strip: example.strip(style)).frame(width: width(style))
                    }
                }
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 16)
                .frame(height: 38)
                .foregroundStyle(highlight ? Color.white : .primary)
                .background(highlight ? Color(red: 0.08, green: 0.04, blue: 0.54) : Color.clear)
            }
        }
        .fixedSize()
        .background(scheme == .dark ? Color(white: 0.12) : .white)
    }

    private func width(_ style: MemoryOptions.StripStyle) -> CGFloat {
        switch style {
        case .icon: 84
        case .compact: 98
        case .stacked: 112
        case .pairs: 188
        case .labels: 210
        }
    }
}
