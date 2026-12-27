import SwiftUI

struct DayLabel: View {
    let title: String
    var scale: CGFloat = 1

    var body: some View {
        Text(verbatim: title)
            .font(Theme.body(11 * scale, weight: .medium))
            .foregroundStyle(Theme.soft)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .accessibilityAddTraits(.isHeader)
    }
}
