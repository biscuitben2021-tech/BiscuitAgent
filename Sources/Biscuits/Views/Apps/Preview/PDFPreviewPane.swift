import SwiftUI
import PDFKit
import AppKit

/// Wraps PDFKit's `PDFView` so we get continuous scroll, search, and pagination
/// for free. PDFView reads its own bytes lazily so we just hand it the URL —
/// no need to slurp the whole file into memory.
///
/// Hardened against corrupt or misnamed PDFs: `PDFDocument(url:)` returns nil
/// for any file PDFKit can't parse, and assigning nil to `PDFView.document`
/// crashed the app. We now nil-check the document and swap in a placeholder
/// when the file isn't a real PDF.
struct PDFPreviewPane: View {
    let url: URL

    @State private var document: PDFDocument?
    @State private var loadFailed: Bool = false

    var body: some View {
        Group {
            if loadFailed {
                errorState
            } else if let document {
                PDFKitRepresented(document: document)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            await loadDocument()
        }
    }

    private func loadDocument() async {
        document = nil
        loadFailed = false
        // Load off the main thread — PDFDocument's init reads bytes.
        let doc: PDFDocument? = await Task.detached(priority: .userInitiated) {
            PDFDocument(url: url)
        }.value
        if let doc, doc.pageCount > 0 {
            document = doc
        } else {
            loadFailed = true
        }
    }

    private var errorState: some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 36))
                .foregroundColor(.secondary.opacity(0.5))
            Text("Could not open PDF")
                .font(.system(size: 13, weight: .medium))
            Text(url.lastPathComponent)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// NSViewRepresentable isolated so the outer SwiftUI view can own the nil
/// handling. This makes the parent pane safe to instantiate even when the
/// PDF document is invalid — the representable only runs with a real doc.
private struct PDFKitRepresented: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displayDirection = .vertical
        v.backgroundColor = .underPageBackgroundColor
        v.document = document
        return v
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document !== document {
            nsView.document = document
        }
    }
}
