import SwiftUI

/// Two or three lines under "At this rate" while a dated offer makes that rate
/// a poor guide to the rest of the week. The words are `Snapshot.offerNote`.
struct OfferNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radiusRow))
            .overlay(RoundedRectangle(cornerRadius: Theme.radiusRow).stroke(Theme.hairline))
            .padding(.vertical, 3)
    }
}
