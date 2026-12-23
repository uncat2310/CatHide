import MosaicCore
import SwiftUI

/// Manual and suggested masks use the same order and hit targets.
struct MaskEffectControls: View {
    let state: MosaicDocumentState

    var body: some View {
        HStack(spacing: 6) {
            LiquidGlassSegmentedControl(
                options: [MosaicEffectStyle.mosaic, .blur, .solid],
                selection: Binding(get: { state.effectStyle }, set: { state.setEffectStyle($0) })
            ) { style in
                Image(systemName: style.systemImage)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 34, height: 32)
                    .contentShape(Rectangle())
                    .accessibilityLabel(style.title)
                    .help(style.title)
            }
            .frame(width: 108)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("打码类型")

            LiquidGlassSegmentedControl(
                options: MosaicGranularity.allCases,
                selection: Binding(get: { state.granularity }, set: { state.setGranularity($0) })
            ) { item in
                Text(item.title(for: state.effectStyle))
            }
            .frame(width: 100)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(state.effectStyle == .solid ? "遮挡颜色" : "打码强度")
            .help(state.effectStyle == .solid ? "遮挡颜色" : "打码强度")
        }
    }
}
