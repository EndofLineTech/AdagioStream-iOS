import SwiftUI

struct CustomPlaylistEntryRowView: View {
    let entry: CustomPlaylistEntry
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                if let logoURL = entry.logoURL {
                    RetryableAsyncImage(url: logoURL, width: 40, height: 40, cornerRadius: 8)
                } else {
                    Image(systemName: "radio")
                        .frame(width: 40, height: 40)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                    // ihg0: the host alone; the full address can carry the user name and password.
                    // uxd.4: visual-only context, not part of the row's accessible name.
                    if let host = entry.streamURL.displayHost {
                        Text(host)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .accessibilityHidden(true)
                    }
                }

                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.name)
        .accessibilityHint("Double tap to play")
    }
}
