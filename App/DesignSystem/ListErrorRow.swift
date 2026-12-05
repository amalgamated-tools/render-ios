import SwiftUI

/// An error shown as a row in a list that still has rows. A failed refresh or page load isn't a
/// takeover: the rows that did load are still the ones the user came for.
struct ListErrorRow: View {
    let message: String
    let retry: () async -> Void

    var body: some View {
        VStack(spacing: 6) {
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Try Again") { Task { await retry() } }
                .font(.caption)
        }
        .frame(maxWidth: .infinity)
        .listRowSeparator(.hidden)
    }
}
