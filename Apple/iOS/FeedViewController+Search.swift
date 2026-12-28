import UIKit
import SwiftUI

/// The search tab's page: the field (condition capsules and the words typed beside them), the list of
/// suggestions under it, and exporting what a search found. 浏览's pages hand what would search
/// there to it (`handOff`).
extension FeedViewController {
    // MARK: Between pages

    /// Hands a search to the search tab when this is 浏览 without a search of its own.
    func handOff(_ action: @escaping (FeedViewController) -> Void) -> Bool {
        guard role == .browse, searchElsewhere, let searchHandoff else { return false }
        // from a card's menu: once it has closed (leaving the tab sooner crashes its animation)
        if cardMenuOpen { afterCardMenu.append { searchHandoff(action) } } else { searchHandoff(action) }
        return true
    }

    /// The capsules of the search.
    var tokenKeys: [String] { searchField.tokens.compactMap { $0.representedObject as? String } }
    /// The whole search as keys, the words as "t:" keys (to carry it to another layout).
    var searchKeys: [String] { TokenQuery.keys(tokenKeys, text: searchField.text ?? "") }

    /// Replaces the search with these keys (conditions become capsules, words text).
    func setSearch(keys: [String]) {
        loadViewIfNeeded()
        let (conds, words) = TokenQuery.separate(keys)
        searchField.tokens = conds.map(makeToken)
        searchField.text = TokenQuery.appending(words, to: "")
        applyTokens()
    }

    /// The search tab was chosen: with nothing searched yet, the field is ready to type.
    func activateSearch() {
        guard role == .search else { return }
        loadViewIfNeeded()
        // (after this turn: a search handed over with the tab, a tag tapped, fills it first)
        DispatchQueue.main.async { if self.searchKeys.isEmpty { self.searchField.becomeFirstResponder() } }
    }

    // MARK: Search chips

    func textFieldShouldReturn(_ tf: UITextField) -> Bool {
        // the list closes and the cards of the search show (the search tab's page keeps the
        // suggestions while nothing is searched for)
        commitTypedText()
        exitSearch()
        return true
    }

    func textFieldDidBeginEditing(_ tf: UITextField) { enterSearch(); updateGoButton() }
    func textFieldDidEndEditing(_ tf: UITextField) { updateGoButton() }

    /// Editing begins or ends: Export shows only once the results are looked at.
    func updateGoButton() { updateExitButton() }

    /// The header, then the round buttons shown, 8 apart, the last at the edge (switched as a whole:
    /// the old constraints off before the new ones on, never two required ones at odds).
    func chainTrailingButtons(export: Bool, exit: Bool) {
        NSLayoutConstraint.deactivate(trailingChain)
        var row: [UIView] = [header]
        if export { row.append(exportButton) }
        if exit { row.append(exitButton) }
        var c = zip(row, row.dropFirst()).map { $0.trailingAnchor.constraint(equalTo: $1.leadingAnchor, constant: -8) }
        c.append(row.last!.trailingAnchor.constraint(equalTo: searchChrome.trailingAnchor))
        for b in [exportButton, exitButton] where !row.contains(b) {
            c.append(b.trailingAnchor.constraint(equalTo: searchChrome.trailingAnchor))
        }
        trailingChain = c
        NSLayoutConstraint.activate(c)
    }

    /// The field's clear button: the whole search goes, capsules too, and the list comes back.
    func textFieldShouldClear(_ tf: UITextField) -> Bool {
        searchField.tokens = []
        searchField.text = nil
        applyTokens()
        if suggestionsShown { rebuildSuggestions() }
        return false
    }

    /// A term to search for: a word in the field's text.
    func addTerm(_ t: String) {
        if handOff({ $0.addTerm(t) }) { return }
        let t = t.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return }
        SearchHistory.add(t)
        searchField.text = TokenQuery.appending([t], to: searchField.text ?? "")
        applyTokens()
    }

    func clearTerms() {
        searchField.tokens = searchField.tokens.filter { !(($0.representedObject as? String)?.hasPrefix("t:") ?? false) }
        searchField.text = nil
        query = TokenQuery(keys: tokenKeys)
        updateExitButton()
    }

    /// The × beside the bar: the whole search goes (capsules and text) and the list closes.
    func clearSearch() {
        let wasEmpty = searchField.tokens.isEmpty && (searchField.text ?? "").isEmpty
        // closed with results on screen: they cross-fade into 浏览's cards
        if !isUnfiltered { crossfadeNextResult = true }
        searchField.tokens = []
        searchField.text = nil
        if role == .search {
            // the search tab's page stays: × empties the field, and a second × puts the keyboard away
            applyTokens()
            if wasEmpty { exitSearch() } else { rebuildSuggestions() }
            return
        }
        if searching {
            exitSearch()
        } else {
            applyTokens()
        }
    }

    /// A tag was renamed: the search follows the new name.
    func replaceTerm(_ old: String, with new: String) {
        guard let text = TokenQuery.renaming(old, to: new, in: searchField.text ?? "") else { return }
        searchField.text = text
        query = TokenQuery(keys: tokenKeys, text: text)
    }

    /// Once something is searched for, the mascot mode's search icon.
    func updateSearchIcon() {
        if plainSearchIcon == nil { plainSearchIcon = searchField.leftView }
        searchField.leftView = Mascot.isOn && !terms.isEmpty ? UIImageView(image: Mascot.icon("search", side: 24)) : plainSearchIcon
    }

    // MARK: Search mode

    /// Tapping the field: the list of suggestions (or filters) opens under it.
    func enterSearch() {
        guard !searching else { return }
        searching = true
        detachInline()   // (not just paused: a paused video layer can go black)
        loadSuggestionSources()
        view.layoutIfNeeded()   // the field's final place before the list is placed under it
        showSuggestions(true, animated: true)
        updateExitButton()
    }

    /// The tags and folders the suggestions offer, fresh each time the list opens.
    func loadSuggestionSources() {
        Task { [weak self] in
            let (tags, folders) = await Task.detached { (Core.allTags(), Core.folders()) }.value
            guard let self, self.searching || self.role == .search else { return }
            self.tagCache = tags
            self.folderCache = folders
            self.rebuildSuggestions()
        }
        rebuildSuggestions()
    }

    func showSuggestions(_ show: Bool, animated: Bool) {
        let show = show || (role == .search && searchKeys.isEmpty)
        if show {
            if !suggestionsShown { suggestions.scrollToTop() }
            suggestionsShown = true
            suggestions.isHidden = false
            suggestions.superview?.bringSubviewToFront(suggestions)
            searchChrome.superview?.bringSubviewToFront(searchChrome)
            searchChrome.bringSubviewToFront(exitButton)
            searchChrome.bringSubviewToFront(exportButton)
            let appear = { self.suggestions.alpha = 1 }
            // quickly: the page is there as the field grows
            if animated { UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .beginFromCurrentState], animations: appear) } else { appear() }
            return
        }
        guard suggestionsShown else { return }
        suggestionsShown = false
        let hide = { self.suggestions.alpha = 0 }
        let done = {
            if !self.suggestionsShown { self.suggestions.isHidden = true }
            self.view.bringSubviewToFront(self.activityPanel)
            self.view.bringSubviewToFront(self.toast)
            self.updateInlinePlayback()
        }
        if animated {
            UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, animations: hide) { _ in done() }
        } else { hide(); done() }
    }

    /// Return or another tab: the list closes; the search itself stays.
    func exitSearch() {
        searchField.resignFirstResponder()
        guard searching else { return }
        searching = false
        commitTypedText()
        updateExitButton()
        showSuggestions(false, animated: true)
    }

    @objc func searchTextChanged() {
        if searchField.markedTextRange == nil {
            // a condition followed by a space becomes a capsule; words to search for stay text
            splitTypedText(searchField.text ?? "")
            applyTokens()
        }
        if suggestionsShown { rebuildSuggestions() }
    }

    /// The finished condition words of `text` as capsules (a folder named as it is, in any
    /// case), the rest as the field's text. Nothing changes when no word is a condition.
    func splitTypedText(_ text: String) {
        guard let (keys, rest) = TokenQuery.split(text, existing: tokenKeys) else { return }
        searchField.tokens = keys.map { makeToken(knownFolderCase($0)) }
        searchField.text = rest
    }

    /// A folder capsule named as the folder is (a typed name matches it in any case).
    func knownFolderCase(_ key: String) -> String {
        let negative = key.hasPrefix(TokenQuery.minus)
        let bare = negative ? String(key.dropFirst()) : key
        guard bare.hasPrefix("d:") else { return key }
        let typed = String(bare.dropFirst(2))
        let name = folderCache.first { $0.name.lowercased() == typed.lowercased() }?.name ?? typed
        return (negative ? TokenQuery.minus : "") + TokenQuery.folderKey(name)
    }

    /// When the search closes, a last condition typed without a space after it becomes a capsule
    /// too (or the folder's name after 文件夹); the words stay, and go into the recent searches.
    func commitTypedText() {
        let text = searchField.text ?? ""
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { splitTypedText(text + " ") }
        TokenQuery.words(searchField.text ?? "").filter { TokenQuery.negated($0) == nil }.map(TokenQuery.term).forEach(SearchHistory.add)
        // a L("place.folders") capsule still waiting for a name means nothing: it goes
        if let last = tokenKeys.last, last == TokenQuery.pendingFolder || last == TokenQuery.minus + TokenQuery.pendingFolder { searchField.removeToken(at: searchField.tokens.count - 1) }
        applyTokens()
    }

    /// What a capsule reads (VoiceOver: with "排除" for a minus capsule).
    func tokenTitle(_ key: String) -> String { TokenQuery.spoken(key) }

    /// A capsule: its symbol (a minus capsule a ⊖) and title.
    func makeToken(_ key: String) -> UISearchToken {
        let icon = TokenQuery.symbol(key).flatMap { UIImage(systemName: $0) }
        let token = UISearchToken(icon: TokenQuery.isExcluded(key) ? icon?.withTintColor(.systemRed, renderingMode: .alwaysOriginal) : icon, text: TokenQuery.title(key))
        token.representedObject = key
        return token
    }

    func insertToken(key: String) {
        searchField.insertToken(makeToken(key), at: searchField.tokens.count)
    }

    /// The capsules and the words beside them decide the search (all must match; the word being
    /// typed too, so the results follow the typing).
    func applyTokens() {
        let q = TokenQuery(keys: tokenKeys, text: searchField.text ?? "")
        let changed = q != query
        query = q
        updateExitButton()
        guard changed else { return }
        updateSearchIcon()
        // the search tab's page: the suggestions while nothing is searched for, else the cards
        if role == .search && !searching { showSuggestions(false, animated: true) }
        reload()
    }

    /// The × shows while searching and while a search is in effect; it also says (to VoiceOver)
    /// what the search is.
    func updateExitButton() {
        let words = searchField.tokens.compactMap { ($0.representedObject as? String).map(tokenTitle) } + [searchField.text ?? ""].filter { !$0.isEmpty }
        syncSearchFold(animated: true)
        // the search tab's page has no × to leave by (another tab leaves it); the field's own
        // clear button empties it
        let show = role == .browse && (searching || !words.isEmpty)
        // exporting is offered on the results (a search or a filter in effect), not while typing:
        // the field keeps its width (one button beside it at most, the ×); there is no search
        // button either (the field's magnifying glass, the keyboard's Search key and the list's
        // 查看 N 条结果 row do that)
        let showExport = !searchField.isFirstResponder && (!words.isEmpty || !currentFilter.isEmpty)
        // These buttons are siblings of the header, so hiding the header cannot hide them.
        exitButton.isHidden = !show
        exportButton.isHidden = !showExport
        exitButton.accessibilityValue = words.joined(separator: L("list.separator"))
        // (the search tab's page has no ×: its export button says what the search is)
        exportButton.accessibilityValue = exitButton.accessibilityValue
        guard show != exitShown || showExport != exportShown else { return }
        exitShown = show; exportShown = showExport
        chainTrailingButtons(export: showExport, exit: show)
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            for (b, on) in [(self.exitButton, show), (self.exportButton, showExport)] {
                b.alpha = on ? 1 : 0
                b.transform = on ? .identity : CGAffineTransform(scaleX: 0.6, y: 0.6)
            }
            self.view.layoutIfNeeded()
        } completion: { _ in
            if !self.exitShown && self.exitButton.alpha == 0 { self.exitButton.isHidden = true }
            if !self.exportShown && self.exportButton.alpha == 0 { self.exportButton.isHidden = true }
        }
    }

    // MARK: Export of a search

    /// The export button: a small popover (the switches, then 导出) for exactly the media the
    /// search shows now.
    func showExport() {
        searchField.resignFirstResponder()
        guard shownGeneration == reloadGeneration else { return alert(L("search.busy.title"), L("search.busy.message")) }
        let ids = allItems.map(\.mediaId)
        let host = UIHostingController(rootView: SearchExportView(count: ids.count) { [weak self] in
            self?.dismiss(animated: true) {
                let options = SearchExportPrefs.options
                self?.exportAndShare(fileName: SearchExportPrefs.fileName(terms: self?.query.terms ?? []), ids: ids) { out in try Core.exportMedia(ids, options: options, to: out) }
            }
        })
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .popover
        host.sizingOptions = .preferredContentSize
        if let pop = host.popoverPresentationController {
            let anchor = exportButton
            pop.sourceView = anchor
            pop.sourceRect = anchor.bounds
            pop.permittedArrowDirections = [.up, .down]
            pop.delegate = self
        }
        present(host, animated: true)
    }

    /// A real popover on the iPhone too (not a full sheet).
    func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle { .none }

    func updatePlaceholder() {
        searchField.placeholder = L("search.placeholder")
    }

    func updateSuggestionFooter() {
        let stats = ActivityCenter.shared.statsLine
        suggestions.setFooter((stats.isEmpty ? "" : stats + "\n") + SearchHighlight.guide)
    }

    func rebuildSuggestions() {
        suggestions.sections = tokenSuggestions(searchField.text ?? "")
        updateSuggestionFooter()
    }

    /// The shared list (conditions, words, tags, folders, recent searches; with a minus typed,
    /// the same as exclusions) as system list rows.
    func tokenSuggestions(_ text: String) -> [SearchSuggestionsView.Section] {
        // first, while something is searched for: 查看 N 条结果, straight to the cards (after
        // picking capsules the keyboard need not come up for it)
        let searched = !tokenKeys.isEmpty || !text.trimmingCharacters(in: .whitespaces).isEmpty
        let results: [SearchSuggestionsView.Section] = searched ? [.init(title: nil, rows: [
            SearchSuggestionsView.Row(id: "results", title: L("search.resultsBar", allItems.count), subtitle: nil, symbol: "arrow.right.circle.fill", tint: .tintColor, destructive: false,
                                      action: { [weak self] in self?.exitSearch() }),
        ])] : []
        return results + SearchSuggestions.sections(text: text, keys: tokenKeys, tags: tagCache, folders: folderCache).map { sec in
            .init(title: sec.title, rows: sec.rows.map { r in
                let tint: UIColor = switch r.tint { case .accent: .tintColor; case .folder: .systemTeal; case .secondary: .secondaryLabel; case .exclude: .systemRed }
                return SearchSuggestionsView.Row(id: r.id, title: r.title, subtitle: r.subtitle, symbol: r.symbol, tint: tint, destructive: r.destructive,
                                                 action: r.action.map { a in { [weak self] in self?.perform(a) } })
            })
        }
    }

    func perform(_ a: SearchSuggestion.Action) {
        // the other words stay; the one being typed gives way to what was picked
        let text = searchField.text ?? ""
        let others = TokenQuery.appending([], to: String(text.dropLast(TokenQuery.typedWord(text).count)))
        switch a {
        case .key(let k):
            searchField.text = others
            if !tokenKeys.contains(k) { insertToken(key: k) }
            applyTokens()
        case .word(let w):
            if TokenQuery.negated(w) == nil { SearchHistory.add(w) }
            searchField.text = TokenQuery.replacingTyped(text, with: w)
            applyTokens()
        case .folder(let name, let excluded):
            searchField.text = others
            var keys = tokenKeys
            // the pending L("place.folders") capsule gives way to the folder; one folder to look in
            if let last = keys.last, last == TokenQuery.pendingFolder || last == TokenQuery.minus + TokenQuery.pendingFolder { keys.removeLast() }
            if !excluded { keys.removeAll { $0.hasPrefix("d:") } }
            let k = (excluded ? TokenQuery.minus : "") + TokenQuery.folderKey(name)
            if !keys.contains(k) { keys.append(k) }
            searchField.tokens = keys.map(makeToken)
            applyTokens()
        case .clearHistory:
            SearchHistory.clear()
        }
        rebuildSuggestions()
    }
}
