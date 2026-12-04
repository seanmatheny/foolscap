import SwiftUI
import FoolscapCore
import FoolscapUI

/// A folder as the shelf draws it: a shallow card box, the size of a cover, holding
/// the covers of the first four notes in it (an empty one shows a faint folder). The
/// rim takes the accent colour while a note is held over it.
struct FolderBox: View {
    @Environment(\.notebookTheme) private var theme

    struct Mini: Identifiable {
        let id: String
        let cover: ResolvedCover
        let title: String
    }

    let minis: [Mini]
    var width: CGFloat = 112
    var targeted = false

    private var height: CGFloat { (width * 4 / 3).rounded() }

    var body: some View {
        let radius = max(3, width / 16)
        let pad = (width * 0.085).rounded(), gap = (width * 0.07).rounded()
        let mini = floor((width - 2 * pad - gap) / 2)
        // Greyboard: the page's own colour, a shade towards its ink.
        let board = theme.page.paperColor.mixed(with: theme.ink, fraction: theme.isDark ? 0.16 : 0.13)
        ZStack {
            RoundedRectangle(cornerRadius: radius).fill(board.color)
            if !theme.flat {
                // The box's floor lies a little below its rim: shaded under the top edge.
                RoundedRectangle(cornerRadius: radius)
                    .fill(LinearGradient(colors: [.black.opacity(0.12), .clear, .white.opacity(0.06)], startPoint: .top, endPoint: .bottom))
            }
            if minis.isEmpty {
                Image(systemName: "folder").font(.system(size: width * 0.26, weight: .light))
                    .foregroundStyle(theme.ink.color.opacity(0.28))
            } else {
                VStack(alignment: .leading, spacing: gap) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: gap) {
                            ForEach(0..<2, id: \.self) { column in
                                let index = row * 2 + column
                                if index < minis.count {
                                    NoteCover(cover: minis[index].cover, title: minis[index].title, width: mini, showsLabel: false)
                                        .shadow(color: .black.opacity(theme.flat ? 0.12 : 0.3), radius: 1.2, y: 1)
                                } else {
                                    Color.clear.frame(width: mini, height: (mini * 4 / 3).rounded())
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(width: width, height: height)
        .overlay(RoundedRectangle(cornerRadius: radius)
            .strokeBorder(targeted ? theme.accent.color : theme.ink.color.opacity(0.22), lineWidth: targeted ? 2 : 0.5))
    }
}
