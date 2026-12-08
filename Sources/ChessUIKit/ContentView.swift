import SwiftUI
import ChessEngineKit

public struct ContentView: View {
    @StateObject private var vm = ChessViewModel()

    public init() {}

    public var body: some View {
        HStack(alignment: .top, spacing: 16) {
            BoardView(vm: vm)
            SidePanel(vm: vm)
        }
        .padding()
        .frame(minWidth: 720, minHeight: 600)
        .sheet(
            isPresented: Binding(
                get: { vm.isPromoting },
                set: { if !$0 { vm.cancelPromotion() } }
            )
        ) {
            PromotionChooser(vm: vm)
        }
    }
}

private enum SidePanelTab: String, CaseIterable, Identifiable {
    case moves = "Moves"
    case suggestions = "Suggestions"
    var id: String { rawValue }
}

struct SidePanel: View {
    @ObservedObject var vm: ChessViewModel
    @State private var tab: SidePanelTab = .moves

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(vm.statusText)
                .font(.headline)
                .lineLimit(2)

            HStack {
                Text("Eval:").font(.subheadline)
                Text(vm.evalText())
                    .font(.system(.body, design: .monospaced))
            }

            Divider()

            Picker("Mode", selection: $vm.mode) {
                ForEach(GameMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .onChange(of: vm.mode) { _ in vm.reload() }

            if vm.mode == .humanVsAI {
                Picker("Play as", selection: $vm.humanColor) {
                    Text("White").tag(Side.white)
                    Text("Black").tag(Side.black)
                }
                .onChange(of: vm.humanColor) { _ in vm.reload() }
            }

            VStack(alignment: .leading) {
                Text("Depth: \(vm.depth)").font(.subheadline)
                Slider(
                    value: Binding(
                        get: { Double(vm.depth) },
                        set: { vm.depth = UInt8($0) }
                    ),
                    in: 1...6,
                    step: 1
                )
            }

            Divider()

            Picker("Board size", selection: $vm.boardSize) {
                ForEach(BoardSize.allCases) { s in
                    Text(s.rawValue).tag(s)
                }
            }

            Toggle("Show coordinates", isOn: $vm.showCoordinates)

            HStack(spacing: 8) {
                Button("New Game") { vm.reload() }
                Button("Revert") { vm.revertLastMove() }
                    .disabled(!vm.canRevert)
                    .help("Take back the last move and restore captured pieces")
                    .keyboardShortcut("z", modifiers: .command)
                Spacer(minLength: 0)
                Button(vm.thinking ? "Thinking…" : "AI Move") {
                    vm.requestAIMove()
                }
                .disabled(vm.thinking || !vm.canRequestAI)
            }

            Divider()

            Picker("", selection: $tab) {
                ForEach(SidePanelTab.allCases) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch tab {
            case .moves:
                moveList
            case .suggestions:
                suggestionsPanel
            }

            if vm.thinking {
                ProgressView()
            }
        }
        .frame(width: 260)
    }

    private var moveList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(Array(vm.moveHistory.enumerated()), id: \.offset) { i, san in
                    Text("\(i + 1). \(san)")
                        .font(.system(.caption, design: .monospaced))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 240)
    }

    private var suggestionsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Suggested moves").font(.subheadline)
                Spacer()
                Button(vm.suggesting ? "Analyzing…" : "Suggest") {
                    vm.requestSuggestions()
                }
                .disabled(!vm.canSuggest)
            }

            if vm.suggesting {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(vm.suggestionHint)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 16)
            } else if vm.suggestions.isEmpty {
                Text(vm.suggestionHint)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(Array(vm.suggestions.enumerated()), id: \.offset) { index, suggestion in
                            SuggestionRow(
                                suggestion: suggestion,
                                bestEvaluation: vm.suggestions[0].evaluationCp,
                                isBest: index == 0,
                                turn: vm.state?.turn ?? .white,
                                enabled: vm.canSuggest
                            ) {
                                vm.playSuggestion(suggestion)
                            }
                        }
                    }
                }
                .frame(maxHeight: 210)

                Text("Evals are from White's perspective; grades compare each move with the best one.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A rough quality label for a suggested move, based on how much evaluation
/// it gives up compared with the best suggestion.
enum MoveGrade: String {
    case best = "Best"
    case excellent = "Excellent"
    case good = "Good"
    case inaccuracy = "Inaccuracy"
    case mistake = "Mistake"
    case blunder = "Blunder"

    init(lossCp: Int32, isBest: Bool) {
        if isBest {
            self = .best
            return
        }
        switch lossCp {
        case ..<25: self = .excellent
        case ..<60: self = .good
        case ..<120: self = .inaccuracy
        case ..<250: self = .mistake
        default: self = .blunder
        }
    }

    var color: Color {
        switch self {
        case .best, .excellent: return .green
        case .good: return .blue
        case .inaccuracy: return .orange
        case .mistake: return .red
        case .blunder: return Color(red: 0.65, green: 0.05, blue: 0.05)
        }
    }
}

struct SuggestionRow: View {
    let suggestion: MoveSuggestion
    let bestEvaluation: Int32
    let isBest: Bool
    let turn: Side
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(suggestion.mv.san)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .lineLimit(1)

                Text(grade.rawValue)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(grade.color)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(grade.color.opacity(0.18)))

                Spacer(minLength: 2)

                VStack(alignment: .trailing, spacing: 0) {
                    Text(Self.evalText(whiteEvaluation))
                        .font(.system(.caption, design: .monospaced))
                    Text("d\(suggestion.depth)")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.55)
    }

    /// Engine evaluations are from the side-to-move's perspective; show them
    /// from White's perspective to match the panel's Eval readout.
    private var whiteEvaluation: Int32 {
        turn == .white ? suggestion.evaluationCp : -suggestion.evaluationCp
    }

    private var grade: MoveGrade {
        MoveGrade(lossCp: max(0, bestEvaluation - suggestion.evaluationCp), isBest: isBest)
    }

    static func evalText(_ cp: Int32) -> String {
        if abs(cp) >= 90_000 {
            let pliesToMate = 100_000 - Int(abs(cp))
            let movesToMate = max(1, (pliesToMate + 1) / 2)
            return (cp > 0 ? "M" : "-M") + "\(movesToMate)"
        }
        let pawns = Double(cp) / 100.0
        return cp >= 0 ? String(format: "+%.2f", pawns) : String(format: "%.2f", pawns)
    }
}

struct PromotionChooser: View {
    @ObservedObject var vm: ChessViewModel

    var body: some View {
        VStack(spacing: 16) {
            Text("Promote to").font(.headline)
            HStack(spacing: 24) {
                PromotionButton(vm: vm, kind: .queen)
                PromotionButton(vm: vm, kind: .rook)
                PromotionButton(vm: vm, kind: .bishop)
                PromotionButton(vm: vm, kind: .knight)
            }
            Button("Cancel", action: vm.cancelPromotion)
        }
        .padding(24)
    }
}

struct PromotionButton: View {
    @ObservedObject var vm: ChessViewModel
    let kind: PieceKind

    var body: some View {
        Button(action: { vm.choosePromotion(kind) }) {
            let side = vm.state?.turn ?? .white
            PieceSymbol(kind: kind, side: side, size: 44)
        }
        .buttonStyle(PlainButtonStyle())
    }
}
