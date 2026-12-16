import Foundation
import SwiftUI

@MainActor
final class BrowserTabManager: ObservableObject {
    @Published var tabs: [BrowserViewModel] = []
    @Published var activeTabID: UUID
    @Published var bookmarks: [BookmarkItem] = []

    private let bookmarksKey = "IDMiOS.Bookmarks.v1"

    var activeTab: BrowserViewModel {
        tabs.first(where: { $0.id == activeTabID }) ?? tabs[0]
    }

    init() {
        let initial = BrowserViewModel()
        self.tabs = [initial]
        self.activeTabID = initial.id
        loadBookmarks()
    }

    func addTab(urlString: String? = nil, isPrivate: Bool = false) {
        let tab = BrowserViewModel(initialURLString: urlString, isPrivate: isPrivate)
        tabs.append(tab)
        activeTabID = tab.id
    }

    func selectTab(_ id: UUID) {
        if tabs.contains(where: { $0.id == id }) {
            activeTabID = id
        }
    }

    func closeTab(_ id: UUID) {
        guard tabs.count > 1 else {
            let fresh = BrowserViewModel()
            tabs = [fresh]
            activeTabID = fresh.id
            return
        }
        if let idx = tabs.firstIndex(where: { $0.id == id }) {
            tabs.remove(at: idx)
            if activeTabID == id {
                let nextIdx = max(0, idx - 1)
                activeTabID = tabs[nextIdx].id
            }
        }
    }

    func refreshAllTabSettings() {
        for tab in tabs {
            tab.refreshAdBlockerState()
            tab.applyUserAgent()
        }
    }

    func isBookmarked(_ urlString: String) -> Bool {
        bookmarks.contains { $0.urlString.caseInsensitiveCompare(urlString) == .orderedSame }
    }

    func toggleBookmark(title: String, urlString: String) {
        if let idx = bookmarks.firstIndex(where: { $0.urlString.caseInsensitiveCompare(urlString) == .orderedSame }) {
            bookmarks.remove(at: idx)
        } else {
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let item = BookmarkItem(title: cleanTitle.isEmpty ? urlString : cleanTitle, urlString: urlString)
            bookmarks.insert(item, at: 0)
        }
        saveBookmarks()
    }

    func removeBookmark(_ id: UUID) {
        bookmarks.removeAll { $0.id == id }
        saveBookmarks()
    }

    private func saveBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            UserDefaults.standard.set(data, forKey: bookmarksKey)
        }
    }

    private func loadBookmarks() {
        guard let data = UserDefaults.standard.data(forKey: bookmarksKey),
              let decoded = try? JSONDecoder().decode([BookmarkItem].self, from: data) else {
            bookmarks = [
                BookmarkItem(title: "Google", urlString: "https://www.google.com"),
                BookmarkItem(title: "GitHub", urlString: "https://github.com")
            ]
            return
        }
        bookmarks = decoded
    }
}
