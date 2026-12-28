import SwiftUI

/// The foot of a grid: how much there is.
@MainActor
final class GridFootModel: ObservableObject { @Published var text = "" }

struct GridFoot: View {
    @ObservedObject var model: GridFootModel
    var body: some View {
        Text(model.text).font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .accessibilityIdentifier("gridFoot")
    }
}
