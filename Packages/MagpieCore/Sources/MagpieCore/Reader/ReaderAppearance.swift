import Foundation
import Observation

public enum ReaderThemeID: String, Codable, CaseIterable, Identifiable, Sendable {
    case paperWhite
    case warmSepia
    case texturedPaper
    case sageEyeCare
    case charcoalNight

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .paperWhite: "Paper White"
        case .warmSepia: "Warm Sepia"
        case .texturedPaper: "Textured Paper"
        case .sageEyeCare: "Sage"
        case .charcoalNight: "Charcoal Night"
        }
    }

    public var hasPaperGrain: Bool {
        self == .texturedPaper
    }

    public var isDarkPolarity: Bool {
        self == .charcoalNight
    }
}

public enum ReaderFontDesign: String, Codable, CaseIterable, Identifiable, Sendable {
    case serif
    case sans

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .serif: "Serif"
        case .sans: "Sans"
        }
    }
}

public enum ReaderMeasure: String, Codable, CaseIterable, Identifiable, Sendable {
    case compact
    case standard
    case wide

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .compact: "Compact"
        case .standard: "Standard"
        case .wide: "Wide"
        }
    }

    public func maxWidth(forFontSize fontSize: Double) -> Double {
        let raw: Double = switch self {
        case .compact: fontSize * 30
        case .standard: fontSize * 36
        case .wide: fontSize * 44
        }
        return min(max(raw, 320), 920)
    }
}

public struct ReaderAppearance: Codable, Equatable, Sendable {
    public static let minFontSize: Double = 14
    public static let maxFontSize: Double = 28
    public static let minLineHeightMultiple: Double = 1.35
    public static let maxLineHeightMultiple: Double = 2.1

    public var fontSize: Double {
        didSet { fontSize = Self.clampFontSize(fontSize) }
    }
    public var lineHeightMultiple: Double {
        didSet { lineHeightMultiple = Self.clampLineHeight(lineHeightMultiple) }
    }
    public var themeID: ReaderThemeID
    public var fontDesign: ReaderFontDesign
    public var measure: ReaderMeasure

    public init(
        fontSize: Double = 18,
        lineHeightMultiple: Double = 1.65,
        themeID: ReaderThemeID = .warmSepia,
        fontDesign: ReaderFontDesign = .serif,
        measure: ReaderMeasure = .standard
    ) {
        self.fontSize = Self.clampFontSize(fontSize)
        self.lineHeightMultiple = Self.clampLineHeight(lineHeightMultiple)
        self.themeID = themeID
        self.fontDesign = fontDesign
        self.measure = measure
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawFontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? 18
        let rawLineHeight = try container.decodeIfPresent(Double.self, forKey: .lineHeightMultiple) ?? 1.65
        let themeID = try container.decodeIfPresent(ReaderThemeID.self, forKey: .themeID) ?? .warmSepia
        let fontDesign = try container.decodeIfPresent(ReaderFontDesign.self, forKey: .fontDesign) ?? .serif
        let measure = try container.decodeIfPresent(ReaderMeasure.self, forKey: .measure) ?? .standard
        self.init(
            fontSize: rawFontSize,
            lineHeightMultiple: rawLineHeight,
            themeID: themeID,
            fontDesign: fontDesign,
            measure: measure
        )
    }

    public var headingFontSize: Double {
        (fontSize * 1.32).rounded()
    }

    public var lineSpacing: Double {
        max(2, fontSize * (lineHeightMultiple - 1.0))
    }

    public var paragraphSpacing: Double {
        fontSize * 0.65 + lineSpacing * 0.35
    }

    public var maxContentWidth: Double {
        measure.maxWidth(forFontSize: fontSize)
    }

    private static func clampFontSize(_ value: Double) -> Double {
        min(max(value, minFontSize), maxFontSize)
    }

    private static func clampLineHeight(_ value: Double) -> Double {
        min(max(value, minLineHeightMultiple), maxLineHeightMultiple)
    }
}

public enum ReaderNumberFormatting {
    /// Formats a decimal multiplier (such as playback speed or line height) with up to
    /// 2 fractional digits while trimming trailing zeros (e.g. 1.25 -> "1.25", 1.4 -> "1.4", 2.0 -> "2").
    public static func formatMultiplier(_ value: Double, suffix: String = "") -> String {
        let normalized = abs(value) < 0.005 ? 0 : value
        var formatted = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), normalized)
        if formatted.contains(".") {
            while formatted.last == "0" {
                formatted.removeLast()
            }
            if formatted.last == "." {
                formatted.removeLast()
            }
        }
        return formatted + suffix
    }
}

@Observable
@MainActor
public final class ReaderAppearanceStore {
    public static let defaultSaveDebounceNanoseconds: UInt64 = 250_000_000

    public var appearance: ReaderAppearance {
        didSet {
            guard appearance != oldValue else { return }
            scheduleSave()
        }
    }

    public let storageDirectory: URL
    private let fileURL: URL
    private let saveDebounceNanoseconds: UInt64
    private var pendingSaveTask: Task<Void, Never>?
    private var hasPendingSave = false

    public init(
        storageDirectory: URL = LibraryStore.defaultStorageDirectory,
        saveDebounceNanoseconds: UInt64 = ReaderAppearanceStore.defaultSaveDebounceNanoseconds
    ) {
        self.storageDirectory = storageDirectory
        self.fileURL = storageDirectory.appendingPathComponent("reader_appearance.json")
        self.saveDebounceNanoseconds = saveDebounceNanoseconds
        self.appearance = Self.load(from: storageDirectory.appendingPathComponent("reader_appearance.json"))
    }

    public func increaseFontSize() {
        appearance.fontSize = min(ReaderAppearance.maxFontSize, appearance.fontSize + 1)
    }

    public func decreaseFontSize() {
        appearance.fontSize = max(ReaderAppearance.minFontSize, appearance.fontSize - 1)
    }

    public func resetDefaults() {
        appearance = ReaderAppearance()
    }

    /// Immediately persists any debounced appearance changes to disk.
    public func flushPendingSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        guard hasPendingSave else { return }
        saveNow()
    }

    private static func load(from url: URL) -> ReaderAppearance {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ReaderAppearance.self, from: data) else {
            return ReaderAppearance()
        }
        return decoded
    }

    private func scheduleSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        hasPendingSave = true

        if saveDebounceNanoseconds == 0 {
            saveNow()
            return
        }

        let delay = saveDebounceNanoseconds
        pendingSaveTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.pendingSaveTask = nil
            self.saveNow()
        }
    }

    private func saveNow() {
        hasPendingSave = false
        do {
            try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(appearance)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Non-fatal preference persistence failure.
        }
    }
}
