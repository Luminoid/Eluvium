import EluviumCore
import LumiKitUI
import UIKit

/// A pushed record page: the drill-through target for list entries and
/// feed posts (tap an Oscars entry, land on its IMDb record). Resolves a
/// URL through the store funnel and carries the same browse affordances as
/// the Paste screen: tappable collections and the shared record actions
/// (episodes, play). The shared panel keeps the available details visible
/// during lookup and on failure, with an inline retry.
final class RecordCardViewController: LMKScrollStackViewController {
    // MARK: - Properties

    private let url: URL
    /// Set when the page runs a corpus example (the examples browser's
    /// page mode): the resolve logs with the expectation verdict and unmet
    /// expectations surface on the status line, exactly like the panel.
    private let example: ELVExample?

    private lazy var bar: LMKNavigationBar = {
        let bar = LMKNavigationBar()
        bar.title = "Record"
        bar.showsBackButton = true
        return bar
    }()

    override var navigationBar: LMKNavigationBar? { bar }

    /// Status line, record card, and record actions: the shared panel.
    private lazy var recordPanel: RecordPanelView = {
        let panel = RecordPanelView()
        panel.onDisplay = { [weak self] record in
            self?.bar.title = record.displayTitle ?? record.kind
        }
        panel.onBrowse = { [weak self] record, name in
            self?.pushItems(of: record, collection: name)
        }
        panel.onEpisodes = { [weak self] feed in
            self?.pushItems(of: feed, collection: "items")
        }
        return panel
    }()

    private lazy var retryButton = LMKButton(title: "Try again", style: .outlined(.primary), target: self, action: #selector(resolve))

    // MARK: - Init

    init(url: URL, example: ELVExample? = nil) {
        self.url = url
        self.example = example
        super.init(style: RecordPageStyle.scrollStack())
        hidesBottomBarWhenPushed = true
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        resolve()
    }

    // MARK: - Setup

    override func setupStackContent() {
        stackView.addArrangedSubview(recordPanel)
        stackView.addArrangedSubview(retryButton)
    }

    // MARK: - Actions

    @objc private func resolve() {
        retryButton.isHidden = true
        recordPanel.resolve(.url(url, example: example)) { [weak self] in
            guard let self else { return }
            let status = recordPanel.status.status
            retryButton.isHidden = status != .warning && status != .error
        }
    }
}
