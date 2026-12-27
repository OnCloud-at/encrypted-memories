import MLSearchCore
import PhotosCore
import SwiftUI

public struct SmartSearchSuggestionItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let query: String

    public init(id: String, title: String, query: String) {
        self.id = id
        self.title = title
        self.query = query
    }
}

/// Shared native toolbar-search presentation. Semantic search tabs attach `.searchable` to the search tab's
/// own navigation content and reuse only `smartSearchScopes`; the owning `TabView` keeps the semantic role.
public extension View {
    func smartSearchToolbar(
        text: Binding<String>,
        scope: Binding<MLSearchScope>,
        availableScopes: [MLSearchScope],
        isEnabled: Bool,
        isVisible: Bool = true,
        placement: SearchFieldPlacement = .automatic,
        prompt: Text,
        recentSearches: [String] = [],
        suggestions: [SmartSearchSuggestionItem] = [],
        isUpdatingSuggestions: Bool = false,
        onClearRecentSearches: @escaping () -> Void = {},
        peopleTokens: Binding<[PeopleSearchToken]> = .constant([]),
        peopleSearch: MLSmartSearchController? = nil,
        peopleThumbnail: @escaping PeopleThumbnail = { _ in nil }
    ) -> some View {
        modifier(
            SmartSearchToolbarModifier(
                text: text,
                scope: scope,
                availableScopes: availableScopes,
                isEnabled: isEnabled,
                isVisible: isVisible,
                placement: placement,
                prompt: prompt,
                recentSearches: recentSearches,
                suggestions: suggestions,
                isUpdatingSuggestions: isUpdatingSuggestions,
                onClearRecentSearches: onClearRecentSearches,
                peopleTokens: peopleTokens, peopleSearch: peopleSearch, peopleThumbnail: peopleThumbnail
            ))
    }

    func smartSearchScopes(
        scope: Binding<MLSearchScope>,
        availableScopes: [MLSearchScope],
        isEnabled: Bool
    ) -> some View {
        modifier(
            SmartSearchScopesModifier(
                scope: scope,
                availableScopes: availableScopes,
                isEnabled: isEnabled
            ))
    }
}

private struct SmartSearchToolbarModifier: ViewModifier {
    @Binding var text: String
    @Binding var scope: MLSearchScope
    @State private var isPresented = false
    let availableScopes: [MLSearchScope]
    let isEnabled: Bool
    let isVisible: Bool
    let placement: SearchFieldPlacement
    let prompt: Text
    let recentSearches: [String]
    let suggestions: [SmartSearchSuggestionItem]
    let isUpdatingSuggestions: Bool
    let onClearRecentSearches: () -> Void
    @Binding var peopleTokens: [PeopleSearchToken]
    let peopleSearch: MLSmartSearchController?
    let peopleThumbnail: PeopleThumbnail
    @State private var peopleSuggestions = PeopleSearchSuggestions()

    func body(content: Content) -> some View {
        #if os(iOS)
            searchableContent(content)
                .searchToolbarBehavior(.minimize)
                .toolbar(removing: isVisible ? nil : .search)
        #else
            searchableContent(content)
                .toolbar(removing: isVisible ? nil : .search)
        #endif
    }

    private func searchableContent(_ content: Content) -> some View {
        content
            .searchable(
                text: $text,
                tokens: $peopleTokens,
                isPresented: $isPresented,
                placement: placement,
                prompt: prompt
            ) { person in
                Label(peopleSuggestions.label(for: person, search: peopleSearch), systemImage: "person.crop.circle")
            }
            .task(id: peopleRequest) { await peopleSuggestions.follow(peopleRequest, search: peopleSearch) }
            .smartSearchScopes(
                scope: $scope,
                availableScopes: availableScopes,
                isEnabled: isEnabled
            )
            .searchSuggestions {
                if peopleTokens.isEmpty {
                    PeopleSearchChoices(
                        peopleSuggestions.matching(text, search: peopleSearch), thumbnail: peopleThumbnail
                    ) { person in
                        peopleTokens = [person]
                        text = ""
                    }
                }
                if isUpdatingSuggestions {
                    Text(L10n.string("search.suggestions_loading"))
                }
                if !recentSearches.isEmpty {
                    Section(L10n.string("search.recent")) {
                        ForEach(recentSearches, id: \.self) { query in
                            Button {
                                commitSuggestion(query)
                            } label: {
                                Label(query, systemImage: "clock.arrow.circlepath")
                            }
                        }
                        Button(L10n.string("search.clear"), action: onClearRecentSearches)
                    }
                }
                if !suggestions.isEmpty {
                    Section(L10n.string("search.suggestions")) {
                        ForEach(suggestions) { suggestion in
                            Button {
                                commitSuggestion(suggestion.query)
                            } label: {
                                Label(suggestion.title, systemImage: "magnifyingglass")
                            }
                        }
                    }
                }
            }
            .onChange(of: text) { oldQuery, newQuery in
                reconcileSearchQueryChange(from: oldQuery, to: newQuery)
            }
    }

    private var peopleRequest: PeopleSearchSuggestions.Request? {
        .init(text, selected: peopleTokens.first?.id, search: isPresented || !peopleTokens.isEmpty ? peopleSearch : nil)
    }

    private func commitSuggestion(_ query: String) {
        peopleTokens = []
        text = query
    }

    private func reconcileSearchQueryChange(from oldQuery: String, to newQuery: String) {
        guard peopleTokens.isEmpty else { return }
        apply(
            SmartSearchToolbarPresentationPolicy.queryChangeAction(
                oldQuery: oldQuery,
                newQuery: newQuery
            ))
    }

    private func apply(_ action: SmartSearchToolbarPresentationAction) {
        switch action {
        case .retain:
            break
        case .dismiss(let clearText):
            if clearText, !text.isEmpty {
                text = ""
            }
            isPresented = false
            resetSearchScopes()
        }
    }

    private func resetSearchScopes() {
        scope = .all
    }
}

private struct SmartSearchScopesModifier: ViewModifier {
    @Binding var scope: MLSearchScope
    let availableScopes: [MLSearchScope]
    let isEnabled: Bool

    func body(content: Content) -> some View {
        content
            // Search scopes are the system's visible refinement control. On-text-entry activation
            // keeps the broad search field quiet until it is used, then presents the native
            // platform scope bar without relying on a deletable token or a late AppKit mutation.
            .searchScopes($scope, activation: .onTextEntry) {
                if availableScopes.count > 1 {
                    ForEach(availableScopes, id: \.self) { option in
                        Text(option.localizedTitle).tag(option)
                    }
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    scope = .all
                }
            }
            .onChange(of: availableScopes) { _, scopes in
                scope = SmartSearchToolbarPresentationPolicy.scopeFallback(
                    scope, availableScopes: scopes)
            }
            .onChange(of: scope) { _, selectedScope in
                scope = SmartSearchToolbarPresentationPolicy.scopeFallback(
                    selectedScope, availableScopes: availableScopes)
            }
    }
}

enum SmartSearchToolbarPresentationAction: Equatable {
    case retain
    case dismiss(clearText: Bool)
}

enum SmartSearchToolbarPresentationPolicy {
    static func queryChangeAction(
        oldQuery: String,
        newQuery: String
    ) -> SmartSearchToolbarPresentationAction {
        let hadQuery = !oldQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasQuery = !newQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hadQuery && !hasQuery ? .dismiss(clearText: false) : .retain
    }

    /// A scope that leaves the available list (for example the OCR scope when the text index is
    /// rebuilt empty) never stays selected. The search falls back to the widest scope.
    static func scopeFallback(
        _ scope: MLSearchScope,
        availableScopes: [MLSearchScope]
    ) -> MLSearchScope {
        availableScopes.contains(scope) ? scope : .all
    }
}

private extension MLSearchScope {
    var localizedTitle: String {
        switch self {
        case .all: MLSmartSearchPresentation.productName
        case .semantic: L10n.string("mlsearch.scope_semantic")
        case .text: L10n.string("mlsearch.scope_text")
        case .documents: L10n.string("mlsearch.scope_documents")
        case .barcodes: L10n.string("mlsearch.scope_barcodes")
        case .similar: L10n.string("mlsearch.scope_similar")
        }
    }
}
