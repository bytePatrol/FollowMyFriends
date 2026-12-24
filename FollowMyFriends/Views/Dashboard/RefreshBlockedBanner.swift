import SwiftUI

/// Shown when an open Find My has prevented scheduled refreshes for a while.
struct RefreshBlockedBanner: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Color.accentAmber)
            Text("Locations are not being refreshed because Find My is open. Quit Find My to resume.")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.accentAmber)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(Color.accentAmber.opacity(0.08))
        .overlay(alignment: .bottom) {
            Divider()
                .background(Color.accentAmber.opacity(0.2))
        }
    }
}
