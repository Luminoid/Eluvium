import EluviumCore
import EluviumNet
import EluviumUI
import LumiKitUI
import SnapKit
import UIKit

/// The record panel every record-presenting screen shows (Paste, the
/// examples browser, the pushed record page): the status line a resolve
/// writes to, the framework's record card, and the shared record actions,
/// stacked. Hosts start a resolve with `resolve`, empty it with
/// `clear()`, and wire two navigations: a tapped collection and the
/// resolved episode feed. Keeping the card wiring here means the image
/// loader and the collection tap can't drift between the three screens.
final class RecordPanelView: UIView {
    // MARK: - Properties

    /// A collection was tapped on the card: the presented record and the
    /// collection's name. Hosts push the item browser.
    var onBrowse: ((ELVRecord, String) -> Void)?

    /// "Load episodes" resolved the show's feed; hosts push its items.
    var onEpisodes: ((ELVRecord) -> Void)?

    /// Keeps a pushed page's title in step with the card.
    var onDisplay: ((ELVRecord) -> Void)?

    /// The record behind the visible card, nil while empty.
    private(set) var record: ELVRecord?
    private let resolver: ResolveFlow.Resolver

    /// One in-flight request per panel. Replacing it leaves the list usable.
    private(set) var resolveTask: Task<Void, Never>?
    let loadingView = LMKLoadingStateView(style: .init(indicatorStyle: .large, messageColor: LMKColor.textPrimary))

    /// Instructions, example verdicts, and failures. Hidden while fetching.
    let status = LMKStatusLabel()

    private let card = ELVRecordCardView()

    private lazy var actions: RecordActionsView = {
        let view = RecordActionsView()
        view.statusLabel = status
        view.onEpisodes = { [weak self] feed in
            self?.onEpisodes?(feed)
        }
        return view
    }()

    // MARK: - Init

    init(resolver: @escaping ResolveFlow.Resolver = ResolveFlow.resolve) {
        self.resolver = resolver
        super.init(frame: .zero)
        card.isHidden = true
        let stack = UIStackView(arrangedSubviews: [loadingView, status, card, actions])
        stack.axis = .vertical
        stack.spacing = LMKSpacing.medium
        addSubview(stack)
        stack.snp.makeConstraints { $0.edges.equalToSuperview() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        resolveTask?.cancel()
    }

    // MARK: - UI Updates

    /// Update the same visible card while the loading view reports progress.
    /// Only the final record enables actions that would start another resolve.
    func resolve(_ input: ResolveFlow.Input, completion: (@MainActor () -> Void)? = nil) {
        clear()
        let example: ELVExample? = if case let .url(_, example) = input { example } else { nil }
        resolveTask = ResolveFlow.run(input, status: status, messagePrefix: example?.input, loadingView: loadingView, resolver: resolver, onUpdate: { [weak self] record in
            self?.show(record, loadImages: true)
        }, onRecord: { [weak self] record in
            guard let self else { return }
            if let example { status.show(example.input, status: .neutral) }
            card.collectionTapHandler = { [weak self] name, _ in
                guard let self, let record = self.record else { return }
                onBrowse?(record, name)
            }
            show(record, loadImages: true, final: true)
            actions.configure(with: record)
        }, completion: { [weak self] _ in
            self?.resolveTask = nil
            completion?()
        })
    }

    /// Editing the paste box is strictly offline, including thumbnails.
    func preview(_ record: ELVRecord) {
        show(record, loadImages: false)
    }

    private func show(_ record: ELVRecord, loadImages: Bool, final: Bool = false) {
        guard record != self.record || (final && !record.collections.isEmpty) else { return }
        self.record = record
        if loadImages {
            card.imageLoader = { await RecordImageLoader.image(for: $0) }
        } else {
            card.imageLoader = nil
        }
        card.configure(with: record)
        card.isHidden = false
        onDisplay?(record)
    }

    /// Empties the panel. Called before every resolve so a failed run can
    /// never leave the previous record's browse affordances live.
    func clear() {
        resolveTask?.cancel()
        resolveTask = nil
        loadingView.stopLoading()
        status.clear()
        record = nil
        card.isHidden = true
        card.collectionTapHandler = nil
        actions.configure(with: nil)
    }
}
