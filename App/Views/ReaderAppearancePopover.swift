import MagpieCore
import SwiftUI

struct ReaderAppearancePopover: View {
    @Environment(ReaderAppearanceStore.self) private var appearanceStore

    private let lineHeightPresets: [Double] = [1.4, 1.65, 1.85, 2.0]

    var body: some View {
        @Bindable var store = appearanceStore
        let appearance = store.appearance

        VStack(alignment: .leading, spacing: 18) {
            // Font size
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Font Size")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text("\(Int(appearance.fontSize)) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 10) {
                    Button {
                        store.decreaseFontSize()
                    } label: {
                        Text(verbatim: "A-")
                            .font(.subheadline.weight(.medium))
                            .frame(minWidth: 36)
                    }
                    .buttonStyle(.bordered)
                    .disabled(appearance.fontSize <= ReaderAppearance.minFontSize)

                    Slider(
                        value: $store.appearance.fontSize,
                        in: ReaderAppearance.minFontSize...ReaderAppearance.maxFontSize,
                        step: 1
                    )

                    Button {
                        store.increaseFontSize()
                    } label: {
                        Text(verbatim: "A+")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 36)
                    }
                    .buttonStyle(.bordered)
                    .disabled(appearance.fontSize >= ReaderAppearance.maxFontSize)
                }
            }

            // Line height ratio (CLReq-friendly unitless multiplier)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Line Spacing")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Text(String(format: "%.2f×", appearance.lineHeightMultiple))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    ForEach(lineHeightPresets, id: \.self) { preset in
                        let isSelected = abs(appearance.lineHeightMultiple - preset) < 0.04
                        Button {
                            store.appearance.lineHeightMultiple = preset
                        } label: {
                            Text(ReaderNumberFormatting.formatMultiplier(preset, suffix: "×"))
                                .font(.caption.monospacedDigit().weight(isSelected ? .semibold : .regular))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(isSelected ? Color.accentColor : nil)
                    }
                }

                Slider(
                    value: $store.appearance.lineHeightMultiple,
                    in: ReaderAppearance.minLineHeightMultiple...ReaderAppearance.maxLineHeightMultiple,
                    step: 0.05
                )
            }

            // Font design & Measure
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Font")
                        .font(.subheadline.weight(.medium))
                    Picker("Font", selection: $store.appearance.fontDesign) {
                        ForEach(ReaderFontDesign.allCases) { design in
                            Text(design.localizedName).tag(design)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Line Width")
                        .font(.subheadline.weight(.medium))
                    Picker("Line Width", selection: $store.appearance.measure) {
                        ForEach(ReaderMeasure.allCases) { measure in
                            Text(measure.localizedName).tag(measure)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            // Reading surface themes
            VStack(alignment: .leading, spacing: 8) {
                Text("Background Theme")
                    .font(.subheadline.weight(.medium))

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 8) {
                    ForEach(ReaderThemeID.allCases) { themeID in
                        let style = ReaderThemeStyle.style(for: themeID)
                        let isSelected = appearance.themeID == themeID
                        Button {
                            store.appearance.themeID = themeID
                        } label: {
                            VStack(spacing: 4) {
                                ZStack(alignment: .topTrailing) {
                                    PaperBackgroundView(theme: style)
                                        .frame(height: 44)
                                        .overlay {
                                            Text(verbatim: "Aa")
                                                .font(.system(size: 16, weight: .medium, design: appearance.fontDesign.swiftUIDesign))
                                                .foregroundStyle(style.ink)
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(
                                                    isSelected ? Color.accentColor : Color.primary.opacity(0.18),
                                                    lineWidth: isSelected ? 2 : 0.75
                                                )
                                        )

                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.caption2)
                                            .foregroundStyle(Color.accentColor)
                                            .background(Circle().fill(style.surface))
                                            .padding(3)
                                    }
                                }

                                Text(themeID.localizedName)
                                    .font(.caption2)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack {
                Spacer()
                Button("Reset Defaults") {
                    store.resetDefaults()
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
        }
        .padding(18)
        .frame(minWidth: 320)
        .onDisappear {
            appearanceStore.flushPendingSave()
        }
    }
}
