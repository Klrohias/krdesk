import SwiftUI

struct DetailTitleToolbar<Actions: View>: ToolbarContent {
    let title: String
    var online = false
    @ViewBuilder let actions: Actions

    var body: some ToolbarContent {
        let item = ToolbarItem(placement: .navigation) {
            HStack(spacing: 6) {
                if online {
                    Text("在线")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DeskStyle.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(DeskStyle.accent.opacity(0.13), in: .capsule)
                }
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .frame(maxWidth: 280, alignment: .leading)
                    .help(title)
                    .accessibilityAddTraits(.isHeader)
                actions
            }
            .fixedSize(horizontal: true, vertical: false)
            // The navigation toolbar slot already provides a small leading inset.
            .padding(.leading, DeskStyle.pageInset - 4)
        }
        if #available(macOS 26.0, *) {
            item.sharedBackgroundVisibility(.hidden)
        } else {
            item
        }
    }
}
