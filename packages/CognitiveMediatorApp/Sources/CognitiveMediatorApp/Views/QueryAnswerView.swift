import CognitiveMediatorCore
import CognitiveMediatorLogic
import SwiftUI

/// One question and the answer now standing for it.
struct QueryTurn: Identifiable {
    let question: ChatMessage
    var answer: ChatMessage?
    var id: UUID { question.id }
}

/// A later reply to the same question ("Try anyway") takes the earlier one's place.
func queryTurns(_ messages: [ChatMessage]) -> [QueryTurn] {
    var turns: [QueryTurn] = []
    for message in messages {
        if message.isUser {
            turns.append(QueryTurn(question: message, answer: nil))
        } else if !turns.isEmpty {
            turns[turns.count - 1].answer = message
        }
    }
    return turns
}

/// The open search, its answer, and what the answer rests on.
struct AnswerView: View {
    @ObservedObject var state: AppState
    @State private var showEarlier = false

    var body: some View {
        let turns = queryTurns(state.chatMessages)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if let turn = turns.last {
                        answer(turn)
                        sources
                        if turns.count > 1 { earlier(Array(turns.dropLast())) }
                    } else if let error = state.queryError {
                        ContentUnavailableView("No Answer", systemImage: "exclamationmark.triangle", description: Text(error))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .id("top")
            }
            .onChange(of: turns.last?.id) {
                showEarlier = false
                proxy.scrollTo("top", anchor: .top)
            }
        }
    }

    private func isWaiting(for turn: QueryTurn) -> Bool {
        state.isQuerying && (turn.answer == nil || state.canTryAnywayQuestion == nil)
            && turn.answer?.note?.hasPrefix("Deterministic Graph") != true
    }

    private func answer(_ turn: QueryTurn) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(turn.question.text)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                if let scope = turn.question.scopeTitle {
                    Text("In \(scope)").foregroundStyle(.secondary)
                }
            }
            if let answer = turn.answer {
                MarkdownText(source: answer.text)
                HStack(spacing: 8) {
                    if let note = answer.note {
                        Text(note.replacingOccurrences(of: "Deterministic Graph", with: "From your documents")).font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button(action: { state.copyTraceAsMarkdown() }) { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Copy as Markdown")
                        .accessibilityLabel("Copy answer as Markdown")
                }
            }
            if isWaiting(for: turn) { ProgressView().controlSize(.small) }
            if state.canTryAnywayQuestion != nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Local AI was not asked, because nothing in your documents matched well enough.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Ask Anyway") { state.tryAnywayWithLocalAI() }
                }
            }
        }
    }

    /// The passages, the path lit up in the graph, and how the search went, in that order.
    @ViewBuilder
    private var sources: some View {
        let question = state.chatMessages.last(where: \.isUser)?.text ?? ""
        let evidence = bestFirst(
            state.latestTrace.map { passages($0.tracePath, in: state.loadedDocuments) } ?? [], for: question, text: \.text)
        if state.latestSemanticExcerpts.isEmpty {
            PassageList(title: "Sources", passages: evidence).id(evidence)
        } else {
            PassageList(
                title: "Sources",
                passages: state.latestSemanticExcerpts.map { excerpt in
                    let short = quote(from: excerpt.text, for: question)
                    return Passage(
                        source: excerpt.source, text: excerpt.text, short: short.count < excerpt.text.count * 2 / 3 ? short : nil)
                }
            )
            .id(state.latestSemanticExcerpts.map(\.id))
        }
        if let trace = state.latestTrace, !trace.matchedTriples.isEmpty || !state.latestSemanticExcerpts.isEmpty && !evidence.isEmpty {
            DisclosureGroup("In the Graph", isExpanded: $state.showTraceDetails) {
                VStack(alignment: .leading, spacing: 20) {
                    connections(trace.matchedTriples)
                    if !state.latestSemanticExcerpts.isEmpty { PassageList(title: "Graph Passages", passages: evidence) }
                }
                .padding(.top, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.headline)
        }
        if let trace = state.latestRetrievalTrace {
            DisclosureGroup("Search Details", isExpanded: $state.showRetrievalTrace) {
                searchDetails(trace).padding(.top, 8)
            }
            .font(.headline)
        }
    }

    private func connections(_ triples: [MatchedTripleBridge]) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(triples.enumerated()), id: \.offset) { _, triple in
                NodeRow(title: triple.source, detail: "\(readableRelation(triple.relation)) → \(triple.target)") {
                    if let node = state.nodes.first(where: { $0.label == triple.source }) { state.jump(to: node) }
                }
            }
        }
        .font(.body)
    }

    private func searchDetails(_ trace: RetrievalTrace) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(
                "Excerpts: \(trace.excerptsKept) kept · best \(trace.topScore.map { String(format: "%.3f", $0) } ?? "n/a") · gate \(String(format: "%.2f", trace.gateThreshold)) \(trace.gatePassed ? "passed" : "not passed")"
            )
            Text("Embed: \(trace.embedStatus) (\(trace.embedMs) ms) · Chunks: \(trace.chunksEmbedded)/\(trace.chunksTotal)")
            Text("Router: \(trace.routerStatus)\(trace.routerScope.map { " → \($0)" } ?? "") (\(trace.routerMs) ms)")
            Text("Time: search \(trace.retrievalMs) ms · AI \(trace.llmMs) ms")
            ForEach(trace.topDocs) { doc in
                Text("\(doc.docTitle): best \(String(format: "%.3f", doc.topScore)), kept \(doc.keptCount)")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func earlier(_ turns: [QueryTurn]) -> some View {
        DisclosureGroup("Earlier Searches", isExpanded: $showEarlier) {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(turns) { turn in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(turn.question.text).font(.headline).textSelection(.enabled)
                        if let answer = turn.answer { MarkdownText(source: answer.text) }
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.headline)
    }
}

struct Passage: Identifiable, Hashable {
    let source: String
    let text: String
    /// The part to show first, if the text is long.
    var short: String? = nil
    var id: Self { self }
}

/// Each span with the sentence around it. Spans from one sentence are listed once.
func passages(_ spans: [SourceSpanBridge], in documents: [StoredDocument]) -> [Passage] {
    let byID = Dictionary(documents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var seen: Set<Passage> = []
    return spans.compactMap { span in
        let document = byID[span.docId]
        let context = document.flatMap {
            sourceContext(in: $0.graphText, start: Int(span.start), end: Int(span.end), line: Int(span.line), excerpt: span.excerpt)
        }
        var place = context?.page.map { "p. \($0)" } ?? "line \(span.line)"
        // It has no page or line in the document, so it is given neither.
        if document?.isModelText(start: Int(span.start)) == true { place = "AI summary, not document text" }
        let passage = Passage(source: "\(document?.title ?? span.docId) · \(place)", text: context?.sentence ?? span.excerpt)
        return seen.insert(passage).inserted ? passage : nil
    }
}

struct MarkdownText: View {
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(markdownBlocks(source).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    Text(inline(text)).font(level <= 2 ? .title3.weight(.semibold) : .headline)
                case .paragraph(let text):
                    Text(inline(text))
                case .item(let marker, let depth, let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker).foregroundStyle(.secondary)
                        Text(inline(text))
                    }
                    .padding(.leading, CGFloat(depth) * 16)
                case .code(let text):
                    Text(text)
                        .font(.callout.monospaced())
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .font(.body)
        .lineSpacing(3)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
