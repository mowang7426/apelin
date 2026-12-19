import SnapKit
import UIKit

/// Which chat surface should follow the wallpaper image.
enum ChatWallpaperSurface {
    case chat
    case composer
    case top
    /// A whole page behind a table, such as Settings or the sidebar.
    case page
}

/// Reusable wallpaper-only backdrop. Insert as the first/background subview of
/// a chat or settings preview; it never intercepts interaction.
final class ChatWallpaperView: UIView {
    private let imageView = UIImageView()
    private let store: ChatWallpaperStore
    private let surface: ChatWallpaperSurface
    private var loadGeneration = UUID()

    init(store: ChatWallpaperStore = .shared, surface: ChatWallpaperSurface = .chat) {
        self.store = store
        self.surface = surface
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        addSubview(imageView)
        imageView.snp.makeConstraints { $0.edges.equalToSuperview() }
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: ChatWallpaperStore.didChangeNotification, object: nil)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(store:surface:)") }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// Convenience for existing ChatController surfaces. Call once after the
    /// container is created; the view then tracks all future changes itself.
    @discardableResult
    static func attach(to container: UIView, surface: ChatWallpaperSurface, store: ChatWallpaperStore = .shared) -> ChatWallpaperView {
        let wallpaper = ChatWallpaperView(store: store, surface: surface)
        container.insertSubview(wallpaper, at: 0)
        wallpaper.snp.makeConstraints { $0.edges.equalToSuperview() }
        return wallpaper
    }

    @objc private dynamic func settingsChanged() { updateAppearance() }

    private func updateAppearance() {
        let style = store.baseStyle
        backgroundColor = style == .leather ? UIColor(red: 0.31, green: 0.20, blue: 0.14, alpha: 1) : .pageBackground
        let followsImage: Bool
        switch surface {
        case .chat: followsImage = true
        case .composer: followsImage = store.inputFollowsWallpaper
        case .top: followsImage = store.topFollowsWallpaper
        case .page: followsImage = store.appliesToWholeApp
        }
        imageView.alpha = followsImage && store.hasWallpaper ? store.opacity : 0
        let generation = UUID()
        loadGeneration = generation
        guard followsImage, store.hasWallpaper else { imageView.image = nil; return }
        store.loadThumbnail { [weak self] image in
            guard let self, self.loadGeneration == generation else { return }
            imageView.image = image
        }
    }
}

extension ChatWallpaperStore {
    /// Use this for a non-image surface that should still honor the selected
    /// native/leather base color (for example a composer card when disabled).
    var baseColor: UIColor {
        baseStyle == .leather ? UIColor(red: 0.31, green: 0.20, blue: 0.14, alpha: 1) : .pageBackground
    }
}


extension ChatWallpaperStore {
    /// Container color for integration points that already own a background
    /// view (composerBackground/topBlur). Set that view to this color whenever
    /// `didChangeNotification` fires. WallpaperView itself handles this when
    /// used as a backdrop.
    func backgroundColor(for surface: ChatWallpaperSurface) -> UIColor {
        imageEnabled(for: surface) ? .clear : baseColor
    }

    func imageEnabled(for surface: ChatWallpaperSurface) -> Bool {
        guard hasWallpaper else { return false }
        switch surface {
        case .chat: return true
        case .composer: return inputFollowsWallpaper
        case .top: return topFollowsWallpaper
        case .page: return appliesToWholeApp
        }
    }
}
