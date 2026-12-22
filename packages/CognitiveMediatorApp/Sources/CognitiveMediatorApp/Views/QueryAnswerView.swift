import SwiftUI
import CognitiveMediatorCore
import CognitiveMediatorLogic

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

struct QueryTraceDetailView: View {
    @ObservedObject var state: AppState
    @State private var showEarlier = false

    var body: some View {
        let turns = queryTurns(state.chatMessages)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let turn = turns.last {
                        answerView(turn)
                        sources
                        if turns.count > 1 { earlier(Array(turns.dropLast())) }
                    } else if let error = state.queryError {
                        placeholder("exclamationmark.triangle", "Query Failed", error)
                    } else {
                        placeholder("magnifyingglass", "No Active Query", "Ask a question in the search bar above.")
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(24)
                .id("top")
            }
            .onChange(of: turns.last?.id) {
                showEarlier = false
                proxy.scrollTo("top", anchor: .top)
            }
        }
    }

    @ViewBuilder
    private func answerView(_ turn: QueryTurn) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(turn.question.text)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: { state.copyTraceAsMarkdown() }) {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Copy Markdown")
                .accessibilityLabel("Copy Markdown")
            }
            if let scope = turn.question.scopeTitle {
                Text("In \(scope)").font(.caption).foregroundStyle(.secondary)
            }
            if let answer = turn.answer {
                MarkdownText(source: answer.text)
                if let note = answer.note {
                    Text(note).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            if state.isQuerying && (turn.answer == nil || state.canTryAnywayQuestion == nil) && turn.answer?.note?.hasPrefix("Deterministic Graph") != true {
                ProgressView().controlSize(.small)
            }
            if state.canTryAnywayQuestion != nil {
                HStack(spacing: 8) {
                    Text("The model was not asked, to avoid guessing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Try anyway") { state.tryAnywayWithLocalAI() }
                        .controlSize(.small)
                }
            }
        }
    }

    /// Excerpts, graph evidence and the retrieval trace, in that order.
    @ViewBuilder
    private var sources: some View {
        if !state.latestSemanticExcerpts.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Source Excerpts (\(state.latestSemanticExcerpts.count))")
                ForEach(state.latestSemanticExcerpts) { excerpt in
                    ExcerptRow(source: excerpt.page.map { "\(excerpt.docTitle) · p. \($0)" } ?? excerpt.docTitle,
                               text: excerpt.text, lineLimit: 4)
                }
            }
        }
        if let trace = state.latestTrace {
            Divider()
            if state.useAIExtract {
                DisclosureGroup("Graph Evidence · \(trace.matchedTriples.count) triples · \(trace.tracePath.count) spans",
                                isExpanded: $state.showTraceDetails) {
                    evidence(trace).padding(.top, 10)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            } else {
                evidence(trace)
            }
        }
        if let trace = state.latestRetrievalTrace {
            DisclosureGroup(
                "Retrieval Trace · \(trace.excerptsKept) excerpts · gate \(trace.gatePassed ? "PASS" : "FAIL") (\(trace.topScore.map { String(format: "%.3f", $0) } ?? "n/a"))",
                isExpanded: $state.showRetrievalTrace
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Embed: \(trace.embedStatus) (\(trace.embedMs) ms) · Chunks: \(trace.chunksEmbedded)/\(trace.chunksTotal)")
                    Text("Router: \(trace.routerStatus)\(trace.routerScope.map { " -> \($0)" } ?? "") (\(trace.routerMs) ms) · Gate: \(String(format: "%.2f", trace.gateThreshold))")
                    Text("Timings: retrieval \(trace.retrievalMs) ms · llm \(trace.llmMs) ms")
                    ForEach(trace.topDocs) { d in
                        Text("  • \(d.docTitle): top \(String(format: "%.3f", d.topScore)), kept \(d.keptCount)")
                    }
                }
                .font(.caption.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func evidence(_ trace: QueryTraceBridge) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if !trace.matchedTriples.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    sectionTitle("Matched Triples (\(trace.matchedTriples.count))")
                    ForEach(Array(trace.matchedTriples.enumerated()), id: \.offset) { _, triple in
                        Text("\(Text(triple.source).bold())  \(Text(triple.relation).foregroundStyle(.secondary))  \(Text(triple.target).bold())")
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                }
            }
            if !trace.tracePath.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    let passages = passages(trace.tracePath, in: state.loadedDocuments)
                    sectionTitle("Evidence (\(passages.count))")
                    ForEach(passages) { passage in
                        ExcerptRow(source: passage.source, text: passage.text, lineLimit: nil)
                    }
                }
            }
        }
    }

    private func earlier(_ turns: [QueryTurn]) -> some View {
        DisclosureGroup("Earlier in this thread (\(turns.count))", isExpanded: $showEarlier) {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(turns) { turn in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(turn.question.text).font(.headline).foregroundStyle(.primary).textSelection(.enabled)
                        if let answer = turn.answer { MarkdownText(source: answer.text).foregroundStyle(.primary) }
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func placeholder(_ symbol: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }
}

struct Passage: Identifiable, Hashable {
    let source: String
    let text: String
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

/// A quoted passage behind a thin rule, with where it came from.
struct ExcerptRow: View {
    let source: String
    let text: String
    let lineLimit: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(source).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(lineLimit)
                .textSelection(.enabled)
        }
        .padding(.leading, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) { Rectangle().fill(Color.secondary.opacity(0.25)).frame(width: 2) }
    }
}

struct MarkdownText: View {
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(markdownBlocks(source).enumerated()), id: \.offset) { _, block in
                switch block {
                case let .heading(level, text):
                    Text(inline(text)).font(level <= 2 ? .title3.weight(.semibold) : .headline)
                case let .paragraph(text):
                    Text(inline(text))
                case let .item(marker, depth, text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker).foregroundStyle(.secondary)
                        Text(inline(text))
                    }
                    .padding(.leading, CGFloat(depth) * 16)
                case let .code(text):
                    Text(text)
                        .font(.callout.monospaced())
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .font(.body)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
