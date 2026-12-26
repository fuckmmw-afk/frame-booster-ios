import Foundation
import SmoothCore

struct VideoCandidate: Hashable {
    let url: URL
    let label: String

    init(_ item: [String: String]) throws {
        guard let raw = item["url"], raw.utf8.count <= 8192 else { throw VideoLink.Problem.invalid }
        url = try VideoLink.parse(raw)
        label = String((item["label"] ?? "").prefix(60))
    }

    var title: String {
        [label, url.host ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
