import ApelinProtocol
import UIKit

/// Lists model IDs the provider reported for unsaved endpoint values, so the
/// editor can fill the model ID from the real catalogue instead of guessing.
final class ModelChoiceController: FormTableController, UISearchResultsUpdating {
    var onSelect: ((String) -> Void)?
    var onManual: (() -> Void)?
    private let models: [String]
    @objc private dynamic var query = ""

    init(models: [String]) {
        self.models = models
        super.init()
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(models:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Models")
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Add Custom Model"),
            primaryAction: UIAction { [weak self] _ in self?.onManual?() },
        )
        installSearch(placeholder: String(localized: "Search Models"), updater: self)
        updateRows()
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        query = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        updateRows()
    }

    @objc private dynamic func updateRows() {
        let visible = models.filter { query.isEmpty || $0.localizedStandardContains(query) }
        apply([FormSection(
            "models", header: String(localized: "Models"),
            footer: String(localized: "Choose the model this endpoint should use. You can change it later in Model Providers."),
            rows: visible.map { model in
                .checkmark(model, title: model, selected: false) { [weak self] in self?.onSelect?(model) }
            },
        )])
    }
}