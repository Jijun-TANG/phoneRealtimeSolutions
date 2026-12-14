//  AppModel+History.swift — the History tab: past sessions, one session's asks, search over past
//  questions, the photo of a question.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// What the History tab shows. The words for its empty and failed states are here, so the screen
/// only shows them.
struct HistoryState: Equatable, Sendable {
    /// The sessions in which at least one question was asked, newest first.
    var sessions: [SessionSummary] = []
    var isLoading = false
    var isLoaded = false  // a load has finished: an empty list now means "nothing yet"
    var failure: Notice?
    /// The relay has no history routes (the iPad relay): only the session in progress can be shown.
    var currentSessionOnly = false
    var current: SessionDetail?
    /// The sessions opened so far, by id.
    var details: [UUID: SessionDetail] = [:]
    var detailFailures: [UUID: Notice] = [:]

    var query = ""
    var hits: [SearchHit] = []
    var isSearching = false
    var hasSearched = false  // a search for `query` has finished
    var searchFailure: Notice?

    /// In place of the list: why it could not be loaded, or that there is nothing yet. nil while loading and when there
    /// are rows.
    var message: String? {
        if let failure { return failure.text }
        guard isLoaded, !isLoading else { return nil }
        if currentSessionOnly {
            return current?.asks.isEmpty == false
                ? nil
                : "This relay keeps no history. The questions of the current session appear here after your first photo."
        }
        return sessions.isEmpty ? "No questions yet. Your sessions appear here after your first photo." : nil
    }

    /// Under the search field: why the search failed, or that nothing matched.
    var searchMessage: String? {
        if let searchFailure { return searchFailure.text }
        return hasSearched && hits.isEmpty && !isSearching
            ? "No match. A new question can be searched about a minute after it was answered." : nil
    }
}

extension SearchHit {
    /// The hit as a question the review card can show. A hit carries no choices: the answer is written out the way a
    /// fill-in answer is ("B. Canberra").
    var review: Question {
        let written = answerText.isEmpty || answerText == answer ? answer : "\(answer). \(answerText)"
        return Question(
            id: id, index: 1, kind: "blank", lang: lang, questionText: questionText, choices: [], answer: answer,
            answerText: kind == "mcq" ? written : (answerText.isEmpty ? answer : answerText), accepted: [],
            explanation: explanation, confidence: 1)
    }
}

extension AppModel {
    /// Loads the list of sessions (pull to refresh awaits `.value`).
    ///
    /// The request runs in the model's own task: a refresh closure that SwiftUI cancels does not cancel it. A new load
    /// replaces the one still running.
    ///
    /// - Returns: `Task<Void, Never>`, ends when the rows or the reason for none are in `history`.
    @discardableResult
    func reloadHistory() -> Task<Void, Never> {
        historyTask?.cancel()
        history.isLoading = true
        let task = Task {
            do {
                let sessions = try await authorized { try await $0.sessions() }
                if Task.isCancelled { return }
                // A relay that was not updated still lists sessions nobody asked anything in.
                history.sessions = sessions.filter { $0.asks > 0 }.sorted { $0.startedAt > $1.startedAt }
                history.currentSessionOnly = false
                history.failure = nil
            } catch {
                if isCancellation(error) { return }  // a newer load owns the state
                if [404, 405].contains((error as? RelayError)?.status ?? 0) {
                    await loadCurrentSession()
                    if Task.isCancelled { return }
                } else if !(error is AlreadyNoticed) {
                    history.failure = Self.historyNotice(error)
                }
            }
            history.isLoaded = true
            history.isLoading = false
        }
        historyTask = task
        return task
    }

    /// Shows the session in progress in place of the list: on the iPad relay `GET /v1/sessions/{id}` is all the history
    /// there is.
    private func loadCurrentSession() async {
        history.currentSessionOnly = true
        history.sessions = []
        history.failure = nil
        guard let sessionID else {
            history.current = nil
            return
        }
        do {
            let detail = try await authorized { try await $0.sessionDetail(sessionID) }
            if !Task.isCancelled { history.current = detail }
        } catch {
            if isCancellation(error) { return }
            if !(error is AlreadyNoticed) { history.failure = Self.historyNotice(error) }
        }
    }

    /// Fetches one session's asks with their question reviews, into `history.details[id]`.
    ///
    /// - Parameter id: `UUID`, the session.
    /// - Returns: `Task<Void, Never>`, ends when they are there, or the reason in `history.detailFailures[id]`.
    @discardableResult
    func loadSession(_ id: UUID) -> Task<Void, Never> {
        history.detailFailures[id] = nil
        return Task {
            do {
                history.details[id] = try await authorized { try await $0.sessionDetail(id) }
            } catch {
                if isCancellation(error) { return }
                if !(error is AlreadyNoticed) { history.detailFailures[id] = Self.historyNotice(error) }
            }
        }
    }

    /// Searches past questions by meaning. A new search cancels the one still running; an empty query clears the
    /// results without a request.
    ///
    /// - Parameter query: `String`, as typed.
    /// - Returns: `Task<Void, Never>`, ends when the hits or the reason for none are in `history`.
    @discardableResult
    func search(_ query: String) -> Task<Void, Never> {
        searchTask?.cancel()
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        history.query = query
        history.searchFailure = nil
        history.hasSearched = false
        guard !query.isEmpty else {
            history.hits = []
            history.isSearching = false
            return Self.nothing
        }
        history.isSearching = true
        let task = Task {
            do {
                let hits = try await authorized { try await $0.search(query) }
                if Task.isCancelled { return }
                history.hits = hits
            } catch {
                if isCancellation(error) { return }  // the newer search owns the state
                history.hits = []
                if !(error is AlreadyNoticed) { history.searchFailure = Self.historyNotice(error) }
            }
            history.hasSearched = true
            history.isSearching = false
        }
        searchTask = task
        return task
    }

    /// Fetches the photo of a past question (the first page of its ask). The route needs the token, so the screen
    /// cannot load it by URL.
    ///
    /// - Parameter questionID: `UUID`
    /// - Returns: `Data?`, JPEG, nil when it could not be loaded.
    func photo(for questionID: UUID) async -> Data? {
        try? await authorized { try await $0.questionImage(questionID) }
    }

    /// Says why history or search failed.
    ///
    /// Both live in the Python relay: when the front door answers for it (a 5xx without a `code`), the notice says that
    /// answers still work.
    ///
    /// - Parameter error: `any Error`, what the call threw.
    /// - Returns: `Notice`
    private static func historyNotice(_ error: any Error) -> Notice {
        if case .http(let status, _)? = error as? RelayError, status >= 500 { return .historyNeedsPython }
        return Notice(error)
    }
}
