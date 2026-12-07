import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

struct PhoneRecoveryKitFile: Transferable {
  let contents: @MainActor @Sendable () throws -> Data

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: .plainText) { try await $0.contents() }
  }
}

struct PhoneRecoveryKitReview: View {
  let text: String
  let current: @MainActor @Sendable () -> Bool
  let finish: (Bool) -> Void
  @State private var choosingFile = false
  @State private var status: String?

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Text("Keep a private copy somewhere you can reach if you lose this phone.")
          Text(verbatim: text)
            .font(.system(.callout, design: .monospaced))
            .privacySensitive()
          Button("Save to Files") {
            guard current() else { return }
            status = nil
            choosingFile = true
          }
          if let status { Text(status).font(.footnote) }
          Button("I saved the kit") { if current() { finish(true) } }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
      }
      .navigationTitle("Save your Recovery Kit")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Later") { finish(false) } }
      }
      .fileExporter(isPresented: $choosingFile, item: PhoneRecoveryKitFile {
        guard current() else { throw CancellationError() }
        return Data(text.utf8)
      }, contentTypes: [.plainText], defaultFilename: "Astation Recovery Kit.txt") { result in
        guard current() else { return }
        switch result {
        case .success: status = "Recovery Kit saved to Files."
        case .failure: status = "Could not save the file. Choose a location and try again."
        }
      }
    }
  }
}
