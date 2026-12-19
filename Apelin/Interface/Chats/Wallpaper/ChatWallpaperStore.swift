import Foundation
import ImageIO
import UniformTypeIdentifiers
import UIKit

/// Shared, app-wide chat wallpaper state. It deliberately stores data below
/// Application Support/Apelin/ChatWallpaper, never beside a conversation.
final class ChatWallpaperStore {
    enum BaseStyle: String, Codable, CaseIterable {
        case native
        case leather
    }

    enum StoreError: LocalizedError {
        case unsupportedImage
        case imageTooLarge
        case invalidImage
        case unableToCreateDirectory
        case unableToReadImage
        case unableToSave

        var errorDescription: String? {
            switch self {
            case .unsupportedImage: return String(localized: "This file is not a supported image.", defaultValue: "这不是支持的图片文件。")
            case .imageTooLarge: return String(localized: "The image is larger than 40 MB.", defaultValue: "图片超过 40 MB。")
            case .invalidImage: return String(localized: "The image could not be read.", defaultValue: "无法读取这张图片。")
            case .unableToCreateDirectory: return String(localized: "Unable to prepare wallpaper storage.", defaultValue: "无法准备壁纸存储空间。")
            case .unableToReadImage: return String(localized: "Unable to load the wallpaper.", defaultValue: "无法加载壁纸。")
            case .unableToSave: return String(localized: "Unable to save the wallpaper.", defaultValue: "无法保存壁纸。")
            }
        }
    }

    static let shared = ChatWallpaperStore()
    static let maximumOriginalBytes: Int64 = 40 * 1024 * 1024
    static let thumbnailMaximumPixelSize: Int = 2560

    /// Posted on the main queue after settings, original image, or thumbnail change.
    static let didChangeNotification = Notification.Name("wiki.qaq.apelin.chatWallpaperChanged")

    private struct Settings: Codable {
        var opacity: Double = 0.66
        var baseStyle: BaseStyle = .native
        var inputFollowsWallpaper = true
        var topFollowsWallpaper = true
        /// One image behind every page: chats, the sidebar and settings.
        var appliesToWholeApp = false
        /// How much of the page wallpaper the grouped panels in Settings let through.
        var cardOpacity: Double = 0.62

        init() {}

        /// Older settings files predate whole-app wallpapers, so each key falls back.
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Self()
            opacity = try container.decodeIfPresent(Double.self, forKey: .opacity) ?? defaults.opacity
            baseStyle = try container.decodeIfPresent(BaseStyle.self, forKey: .baseStyle) ?? defaults.baseStyle
            inputFollowsWallpaper = try container.decodeIfPresent(Bool.self, forKey: .inputFollowsWallpaper) ?? defaults.inputFollowsWallpaper
            topFollowsWallpaper = try container.decodeIfPresent(Bool.self, forKey: .topFollowsWallpaper) ?? defaults.topFollowsWallpaper
            appliesToWholeApp = try container.decodeIfPresent(Bool.self, forKey: .appliesToWholeApp) ?? defaults.appliesToWholeApp
            cardOpacity = try container.decodeIfPresent(Double.self, forKey: .cardOpacity) ?? defaults.cardOpacity
        }
    }

    private let fileManager: FileManager
    private let ioQueue = DispatchQueue(label: "wiki.qaq.apelin.chatWallpaper.io", qos: .utility)
    private let stateLock = NSLock()
    private let thumbnailCache = NSCache<NSString, UIImage>()
    private var settings = Settings()
    private var hasWallpaperValue = false

    // These are intentionally immutable, fixed child names. No caller-controlled
    // path is ever used to construct a store path.
    private let directory: URL
    private let originalFile: URL
    private let thumbnailFile: URL
    private let settingsFile: URL

    var opacity: CGFloat {
        get { stateLock.synchronized { CGFloat(settings.opacity.clamped(to: 0...1)) } }
        set {
            let value = min(max(newValue, 0), 1)
            mutateSettings { $0.opacity = Double(value) }
        }
    }

    var baseStyle: BaseStyle {
        get { stateLock.synchronized { settings.baseStyle } }
        set { mutateSettings { $0.baseStyle = newValue } }
    }

    var inputFollowsWallpaper: Bool {
        get { stateLock.synchronized { settings.inputFollowsWallpaper } }
        set { mutateSettings { $0.inputFollowsWallpaper = newValue } }
    }

    var topFollowsWallpaper: Bool {
        get { stateLock.synchronized { settings.topFollowsWallpaper } }
        set { mutateSettings { $0.topFollowsWallpaper = newValue } }
    }

    /// Shows the image behind every page of the app, not only the chat.
    var appliesToWholeApp: Bool {
        get { stateLock.synchronized { settings.appliesToWholeApp } }
        set { mutateSettings { $0.appliesToWholeApp = newValue } }
    }

    /// Fill opacity of the grouped panels that float on the page wallpaper.
    /// 1 is the plain system look; lower values let the image show through.
    var cardOpacity: CGFloat {
        get { stateLock.synchronized { CGFloat(settings.cardOpacity.clamped(to: Double(Self.minimumCardOpacity) ... 1)) } }
        set {
            let value = min(max(newValue, Self.minimumCardOpacity), 1)
            mutateSettings { $0.cardOpacity = Double(value) }
        }
    }

    static let defaultCardOpacity: CGFloat = 0.62
    static let minimumCardOpacity: CGFloat = 0.2

    /// Whether panels should be painted as translucent at all.
    var hasTranslucentPanels: Bool { cardOpacity < 0.999 }

    /// The fill for a grouped panel or card on the page wallpaper.
    func cardColor() -> UIColor {
        cardOpacity >= 0.999 ? .secondarySystemGroupedBackground : .secondarySystemGroupedBackground.withAlphaComponent(cardOpacity)
    }

    var hasWallpaper: Bool {
        stateLock.synchronized { hasWallpaperValue }
    }

    /// The original bytes are kept intact and are never replaced until a new
    /// image has passed all validation and its thumbnail has been generated.
    var originalImageURL: URL? { hasWallpaper ? originalFile : nil }
    var thumbnailImageURL: URL? { hasWallpaper ? thumbnailFile : nil }

    private init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        let appSupport = (try? fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        directory = appSupport.appendingPathComponent("Apelin", isDirectory: true).appendingPathComponent("ChatWallpaper", isDirectory: true)
        originalFile = directory.appendingPathComponent("original.image", isDirectory: false)
        thumbnailFile = directory.appendingPathComponent("thumbnail.jpg", isDirectory: false)
        settingsFile = directory.appendingPathComponent("settings.json", isDirectory: false)
        thumbnailCache.countLimit = 1
        thumbnailCache.totalCostLimit = 24 * 1024 * 1024
        loadState()
    }

    /// Loads the separately downsampled image off the calling thread.
    func loadThumbnail(completion: @escaping (UIImage?) -> Void) {
        if let cached = thumbnailCache.object(forKey: "thumbnail") {
            DispatchQueue.main.async { completion(cached) }
            return
        }
        let url = thumbnailImageURL
        ioQueue.async { [weak self] in
            guard let self, let url, let data = try? Data(contentsOf: url), let image = UIImage(data: data) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            self.thumbnailCache.setObject(image, forKey: "thumbnail", cost: data.count)
            DispatchQueue.main.async { completion(image) }
        }
    }

    /// Imports an NSItemProvider file representation. The source is copied to
    /// a private temporary file first, so a failed picker import cannot damage
    /// the currently active wallpaper.
    func installImage(from sourceURL: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        // PHPicker's file-representation URL is valid for this callback. Copy
        // immediately; all decoding and durable writes happen off-main later.
        let incoming = directory.appendingPathComponent(".incoming-\(UUID().uuidString)", isDirectory: false)
        do {
            let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { throw StoreError.unsupportedImage }
            guard let size = values.fileSize, Int64(size) <= Self.maximumOriginalBytes else { throw StoreError.imageTooLarge }
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fileManager.copyItem(at: sourceURL, to: incoming)
        } catch {
            DispatchQueue.main.async { completion(.failure(error)) }
            return
        }
        ioQueue.async { [weak self] in
            guard let self else { return }
            defer { try? self.fileManager.removeItem(at: incoming) }
            do {
                let result = try self.prepareImage(sourceURL: incoming)
                try self.commit(result)
                DispatchQueue.main.async {
                    self.stateLock.synchronized { self.hasWallpaperValue = true }
                    self.thumbnailCache.removeAllObjects()
                    NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
                    completion(.success(()))
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    /// Deletes only this feature's private directory and restores all defaults.
    func reset(completion: ((Result<Void, Error>) -> Void)? = nil) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            do {
                if self.fileManager.fileExists(atPath: self.directory.path) {
                    try self.fileManager.removeItem(at: self.directory)
                }
                DispatchQueue.main.async {
                    self.stateLock.synchronized {
                        self.settings = Settings()
                        self.hasWallpaperValue = false
                    }
                    self.thumbnailCache.removeAllObjects()
                    NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
                    completion?(.success(()))
                }
            } catch {
                DispatchQueue.main.async { completion?(.failure(error)) }
            }
        }
    }

    private func loadState() {
        if let data = try? Data(contentsOf: settingsFile), let decoded = try? JSONDecoder().decode(Settings.self, from: data) {
            settings = decoded
            settings.opacity = settings.opacity.clamped(to: 0...1)
        }
        var isDirectory: ObjCBool = false
        hasWallpaperValue = fileManager.fileExists(atPath: originalFile.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && fileManager.fileExists(atPath: thumbnailFile.path)
        if !hasWallpaperValue {
            // Do not treat a partial/corrupt install as an active image.
            try? fileManager.removeItem(at: originalFile)
            try? fileManager.removeItem(at: thumbnailFile)
        }
    }

    private func mutateSettings(_ change: (inout Settings) -> Void) {
        stateLock.synchronized { change(&settings) }
        let snapshot = stateLock.synchronized { settings }
        ioQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.fileManager.createDirectory(at: self.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: self.settingsFile, options: [.atomic, .completeFileProtection])
            } catch {
                // Settings are in-memory immediately; a future change retries persistence.
            }
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
    }

    private struct PreparedImage {
        let original: URL
        let thumbnail: URL
    }

    private func prepareImage(sourceURL: URL) throws -> PreparedImage {
        let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true else { throw StoreError.unsupportedImage }
        guard let size = values.fileSize, Int64(size) <= Self.maximumOriginalBytes else { throw StoreError.imageTooLarge }
        let sourceOptions: CFDictionary = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, sourceOptions),
              CGImageSourceGetCount(source) > 0,
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true
        else { throw StoreError.invalidImage }

        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let token = UUID().uuidString
        let tempOriginal = directory.appendingPathComponent(".original-\(token)", isDirectory: false)
        let tempThumbnail = directory.appendingPathComponent(".thumbnail-\(token).jpg", isDirectory: false)
        do {
            try fileManager.copyItem(at: sourceURL, to: tempOriginal)
            let thumbnailOptions: CFDictionary = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Self.thumbnailMaximumPixelSize,
                kCGImageSourceShouldCache: false,
            ] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions),
                  let destination = CGImageDestinationCreateWithURL(tempThumbnail as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw StoreError.unableToReadImage
            }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw StoreError.unableToSave }
            return PreparedImage(original: tempOriginal, thumbnail: tempThumbnail)
        } catch {
            try? fileManager.removeItem(at: tempOriginal)
            try? fileManager.removeItem(at: tempThumbnail)
            throw error
        }
    }

    private func commit(_ prepared: PreparedImage) throws {
        // Replace only after both files are complete. Existing files remain if
        // any operation fails before this point.
        let backupOriginal = directory.appendingPathComponent(".original-backup", isDirectory: false)
        let backupThumbnail = directory.appendingPathComponent(".thumbnail-backup", isDirectory: false)
        try? fileManager.removeItem(at: backupOriginal)
        try? fileManager.removeItem(at: backupThumbnail)
        if fileManager.fileExists(atPath: originalFile.path) { try fileManager.moveItem(at: originalFile, to: backupOriginal) }
        do {
            if fileManager.fileExists(atPath: thumbnailFile.path) { try fileManager.moveItem(at: thumbnailFile, to: backupThumbnail) }
            try fileManager.moveItem(at: prepared.original, to: originalFile)
            try fileManager.moveItem(at: prepared.thumbnail, to: thumbnailFile)
            try? fileManager.removeItem(at: backupOriginal)
            try? fileManager.removeItem(at: backupThumbnail)
        } catch {
            try? fileManager.removeItem(at: originalFile)
            try? fileManager.removeItem(at: thumbnailFile)
            if fileManager.fileExists(atPath: backupOriginal.path) { try? fileManager.moveItem(at: backupOriginal, to: originalFile) }
            if fileManager.fileExists(atPath: backupThumbnail.path) { try? fileManager.moveItem(at: backupThumbnail, to: thumbnailFile) }
            throw error
        }
    }
}

private extension NSLock {
    func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock(); defer { unlock() }
        return try body()
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double { min(max(self, range.lowerBound), range.upperBound) }
}
