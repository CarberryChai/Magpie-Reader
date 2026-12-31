import MagpieCore
import SwiftUI

extension ReaderThemeID {
    var localizedName: LocalizedStringKey {
        switch self {
        case .paperWhite: "Paper White"
        case .warmSepia: "Warm Sepia"
        case .texturedPaper: "Textured Paper"
        case .sageEyeCare: "Sage"
        case .charcoalNight: "Charcoal Night"
        }
    }
}

extension ReaderFontDesign {
    var localizedName: LocalizedStringKey {
        switch self {
        case .serif: "Serif"
        case .sans: "Sans"
        }
    }
}

extension ReaderMeasure {
    var localizedName: LocalizedStringKey {
        switch self {
        case .compact: "Compact"
        case .standard: "Standard"
        case .wide: "Wide"
        }
    }
}

extension TTSRuntimeKind {
    var localizedDisplayName: LocalizedStringKey {
        switch self {
        case .system: "System Speech"
        case .neuTTS: "NeuTTS (GGUF)"
        }
    }
}

extension TTSComputeBackend {
    var localizedShortLabel: String {
        switch self {
        case .cpu: "CPU"
        case .loadingNeuralEngine: String(localized: "Loading ANE")
        case .neuralEngine: "ANE"
        }
    }
}

extension TTSModelDescriptor {
    var localizedName: String {
        if id == DefaultModelCatalog.systemSpeechID {
            return String(localized: "System Speech")
        }
        return name
    }

    var localizedSummary: String {
        switch id {
        case DefaultModelCatalog.systemSpeechID:
            String(localized: "Built-in Apple speech synthesis. Works offline with zero model download.")
        case DefaultModelCatalog.neuTTSMini1ID:
            String(localized: "Lightweight multilingual local TTS model (9 languages, 24 kHz streaming). Automatically enables Apple Neural Engine acceleration on supported Apple Silicon (~81 MB CPU + ~120 MB ANE).")
        default:
            summary
        }
    }

    var localizedLicenseSummary: String {
        switch licenseSummary {
        case "Included with OS":
            String(localized: "Included with OS")
        case "See repository license":
            String(localized: "See repository license")
        case "See Hugging Face model card":
            String(localized: "See Hugging Face model card")
        case "See mirror source":
            String(localized: "See mirror source")
        default:
            licenseSummary
        }
    }
}
