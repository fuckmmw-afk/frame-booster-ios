import UIKit
import UniformTypeIdentifiers

final class ActionViewController: UITableViewController {
    private var videos: [VideoCandidate] = []
    private var hint = "Ищу видео…"

    override func viewDidLoad() {
        super.viewDidLoad()
        let bar = UINavigationBar()
        let item = UINavigationItem(title: "Smooth")
        item.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(finish))
        bar.items = [item]
        bar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 48)
        tableView.tableHeaderView = bar
        let type = UTType.propertyList.identifier
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        guard let provider = items.flatMap({ $0.attachments ?? [] }).first(where: { $0.hasItemConformingToTypeIdentifier(type) }) else {
            show([])
            return
        }
        provider.loadItem(forTypeIdentifier: type, options: nil) { [weak self] result, _ in
            let dict = result as? [String: Any]
            let data = dict?[NSExtensionJavaScriptPreprocessingResultsKey] as? [String: Any]
            let links = data?["items"] as? [[String: String]] ?? []
            DispatchQueue.main.async { self?.show(links) }
        }
    }

    private func show(_ links: [[String: String]]) {
        videos = links.compactMap { try? VideoCandidate($0) }
        hint = videos.isEmpty
            ? "Нет прямых ссылок. Запустите видео в Safari и повторите. Встроенный плеер с другого сайта нужно открыть отдельно."
            : "Нажмите на видео, чтобы скопировать ссылку. Затем вставьте её в Smooth → По ссылке. Если это страница плеера, откройте её в Safari и повторите поиск."
        tableView.reloadData()
    }

    @objc private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { hint }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { videos.count }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let video = videos[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.text = video.title
        cell.detailTextLabel?.text = video.url.path
        cell.detailTextLabel?.lineBreakMode = .byTruncatingMiddle
        cell.imageView?.image = UIImage(systemName: "doc.on.doc")
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: videos[indexPath.row].url.absoluteString]],
                                     options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
        finish()
    }
}
