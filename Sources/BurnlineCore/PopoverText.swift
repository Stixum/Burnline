import CoreText
import Foundation

/// The popover's plain row as it renders, so a row's words can be fitted to
/// it in Core: `PopoverView.row(_:_:)` draws the label in the 11.5pt system
/// face and the value in the same face with monospaced digits.
///
/// Measured with CoreText, which gives the same widths as the AppKit fonts
/// the tests' `RowWidth` uses (`coresWidthsMatchAppKits`), so Core needs no
/// AppKit.
public enum PopoverText {
    /// The 300pt panel, minus 14pt padding each side, two 8pt stack gaps,
    /// and the `Spacer`'s 8pt minimum. Mirrors `RowWidth.plainRowBudget`.
    public static let plainRowBudget: Double = 300 - 2 * 14 - 2 * 8 - 8

    public static let fontSize: CGFloat = 11.5

    /// The label's width plus the value's, as `row(_:_:)` lays them out.
    public static func rowWidth(_ label: String, _ value: String) -> Double {
        width(label, digits: false) + width(value, digits: true)
    }

    public static func width(_ text: String, digits: Bool) -> Double {
        // Built per call: CoreText fonts are not `Sendable`.
        var font = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        if digits {
            let monospaced: [CFString: Any] = [
                kCTFontFeatureTypeIdentifierKey: kNumberSpacingType,
                kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector,
            ]
            let descriptor = CTFontDescriptorCreateWithAttributes(
                [kCTFontFeatureSettingsAttribute: [monospaced]] as CFDictionary)
            font = CTFontCreateCopyWithAttributes(font, fontSize, nil, descriptor)
        }
        let attributed = NSAttributedString(
            string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed), nil, nil, nil)
    }
}
