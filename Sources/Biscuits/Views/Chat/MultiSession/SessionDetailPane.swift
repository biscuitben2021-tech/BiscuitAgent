import Foundation

enum SessionDetailPane: String, CaseIterable, Identifiable {
    case transcript = "Transcript"
    case audit = "Audit"

    var id: String { rawValue }
}
