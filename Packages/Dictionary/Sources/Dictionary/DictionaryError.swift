import Foundation

public enum DictionaryError: Error, Equatable, LocalizedError {
    case importFailed(String)
    /// The zip has no entries (only its index), as a broken release can be.
    case empty
    case alreadyInstalled(title: String, revision: String?)
    case notFound
    /// Made by a newer hoshidicts than the app's (`DictionaryFormat.newer`).
    case newerFormat
    /// The device hasn't room for the import (`DictionaryLibrary.spaceNeeded`).
    case notEnoughSpace(neededBytes: Int64)
    /// An update had files it couldn't read, so the complete installed version was kept.
    case unreadableFiles(Int)

    public var errorDescription: String? {
        switch self {
        case .importFailed(let reason): "Couldn't import the dictionary. \(reason)"
        case .empty: "The dictionary has no entries."
        case .alreadyInstalled(let title, let revision):
            "\(title) \(revision.map { "(\($0)) " } ?? "")is already installed."
        case .notFound: "That dictionary isn't installed."
        case .newerFormat: "This dictionary was made by a newer version of hoshidicts. Update the app to use it."
        case .unreadableFiles(let count):
            "The new version has \(count == 1 ? "a file" : "\(count) files") that couldn't be read, so the installed one is kept."
        case .notEnoughSpace(let needed):
            "There isn't enough free space to install the dictionary (it needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file))). Free some space and try again."
        }
    }
}
