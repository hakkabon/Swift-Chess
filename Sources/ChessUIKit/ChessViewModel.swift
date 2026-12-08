import SwiftUI
import SwiftChess

enum GameMode: String, CaseIterable, Identifiable {
    case humanVsAI = "Human vs AI"
    case humanVsHuman = "Human vs Human"
    case computerVsComputer = "Computer vs Computer"
    var id: String { rawValue }
}

enum BoardSize: String, CaseIterable, Identifiable {
    case small = "Small"
    case medium = "Medium"
    case large = "Large"
    var id: String { rawValue }
    var cell: CGFloat {
        switch self {
        case .small: return 40
        case .medium: return 52
        case .large: return 68
        }
    }
    var font: CGFloat {
        switch self {
        case .small: return 26
        case .medium: return 34
        case .large: return 44
        }
    }
}

@MainActor
class ChessViewModel: ObservableObject {
    @Published var board: [UInt8: (Side, PieceKind)] = [:]
    @Published var state: GameState?
    @Published var selected: UInt8?
    @Published var legalTargets: [MoveData] = []
    @Published var moveHistory: [String] = []
    @Published var statusText: String = ""
    @Published var thinking: Bool = false
    @Published var gameOver: Bool = false
    @Published var lastFrom: UInt8?
    @Published var lastTo: UInt8?

    /// Engine-generated candidate moves for the current position, best first.
    @Published private(set) var suggestions: [MoveSuggestion] = []
    @Published private(set) var suggesting: Bool = false

    @Published var mode: GameMode = .humanVsAI
    @Published var humanColor: Side = .white
    @Published var depth: UInt8 = 3
    @Published var boardSize: BoardSize = .medium
    @Published var showCoordinates: Bool = true

    // Transient state while a piece is being dragged.
    @Published var dragPiece: (Side, PieceKind)?
    @Published var dragPoint: CGPoint = .zero

    // Squares in top-left -> bottom-right display order.
    let displayOrder: [UInt8]

    private let game = ChessGame()

    /// Incremented whenever an in-flight engine move should no longer be
    /// published (new game, FEN load, etc.).
    private var aiGeneration = 0
    /// Incremented whenever in-flight suggestion results become stale.
    private var suggestionGeneration = 0
    /// Number of moves the human has made (used to decide what a take-back
    /// should undo in Human vs AI).
    private var humanMovesPlayed = 0

    init() {
        var order: [UInt8] = []
        for r in 0..<8 {
            let rank = 7 - r
            for c in 0..<8 {
                order.append(UInt8(rank * 8 + c))
            }
        }
        displayOrder = order
        reload()
    }

    // MARK: - Game lifecycle

    func reload() {
        aiGeneration += 1
        humanMovesPlayed = 0
        game.reset()
        selected = nil
        legalTargets = []
        lastFrom = nil
        lastTo = nil
        thinking = false
        refresh()
        maybeAIMove()
    }

    func loadFen(_ fen: String) {
        aiGeneration += 1
        humanMovesPlayed = 0
        try? game.loadFen(fen: fen)
        selected = nil
        legalTargets = []
        lastFrom = nil
        lastTo = nil
        thinking = false
        refresh()
        maybeAIMove()
    }

    private func refresh() {
        var map: [UInt8: (Side, PieceKind)] = [:]
        for cell in game.getCells() {
            if let side = cell.side, let kind = cell.kind {
                map[cell.square] = (side, kind)
            }
        }
        board = map
        state = game.getState()
        moveHistory = game.moves()
        invalidateSuggestions()
        updateStatus()
    }

    private func updateStatus() {
        guard let s = state else { return }
        if s.isCheckmate {
            statusText = "Checkmate — \(s.turn == .white ? "Black" : "White") wins"
            gameOver = true
        } else if s.isStalemate {
            statusText = "Stalemate — draw"
            gameOver = true
        } else if s.isDraw {
            statusText = "Draw"
            gameOver = true
        } else if s.isInCheck {
            statusText = "\(s.turn == .white ? "White" : "Black") to move — CHECK"
            gameOver = false
        } else {
            statusText = "\(s.turn == .white ? "White" : "Black") to move"
            gameOver = false
        }
    }

    // MARK: - Interaction

    /// Whether the user may currently pick up and play a piece on the board.
    /// Also false while the engine is analyzing suggestions, because the
    /// engine holds its lock for the duration of that search.
    private var canPlayManually: Bool {
        guard !thinking, !suggesting, !gameOver, let s = state else { return false }
        switch mode {
        case .humanVsHuman:
            return true
        case .humanVsAI:
            return s.turn == humanColor
        case .computerVsComputer:
            return false
        }
    }

    func squareTapped(_ sq: UInt8) {
        guard canPlayManually else { return }

        if let sel = selected {
            if sel == sq {
                selected = nil
                legalTargets = []
                return
            }
            if let target = legalTargets.first(where: { $0.toSquare == sq }) {
                if target.promotion != nil {
                    // Promotion: surface a chooser with all promotion options.
                    legalTargets = legalTargets.filter { $0.toSquare == sq }
                    return
                }
                performMove(target)
                return
            }
            selectIfOwn(sq)
        } else {
            selectIfOwn(sq)
        }
    }

    private func selectIfOwn(_ sq: UInt8) {
        let moves = game.legalMoves()
        if moves.contains(where: { $0.fromSquare == sq }) {
            selected = sq
            legalTargets = moves.filter { $0.fromSquare == sq }
        } else {
            selected = nil
            legalTargets = []
        }
    }

    func choosePromotion(_ kind: PieceKind) {
        guard let target = legalTargets.first(where: { $0.promotion == kind }) else { return }
        performMove(target)
    }

    func cancelPromotion() {
        selected = nil
        legalTargets = []
    }

    var isPromoting: Bool {
        !legalTargets.isEmpty && legalTargets.allSatisfy { $0.promotion != nil }
    }

    var canRequestAI: Bool {
        if gameOver { return false }
        if thinking || suggesting { return false }
        if mode == .humanVsHuman { return true }
        if mode == .computerVsComputer { return true }
        return state?.turn != humanColor
    }

    // MARK: - Revert / take back

    var canRevert: Bool {
        guard !moveHistory.isEmpty, !thinking, !suggesting else { return false }
        if mode == .humanVsAI {
            // Only offer a take-back once the human has actually moved.
            return humanMovesPlayed > 0
        }
        return true
    }

    /// Undoes the last move. In Human vs AI the engine's reply is undone as
    /// well, so the board returns to the human player's previous turn. The
    /// engine restores the full previous position, including captured pieces.
    func revertLastMove() {
        guard canRevert else { return }

        selected = nil
        legalTargets = []
        lastFrom = nil
        lastTo = nil

        switch mode {
        case .humanVsHuman:
            _ = try? game.undoMove()
        case .computerVsComputer:
            // Pause the self-play loop; the user can resume with "AI Move".
            _ = try? game.undoMove()
        case .humanVsAI:
            // If the engine has already replied, remove its reply first so
            // that undoing the human's move leaves the human on move.
            if state?.turn == humanColor {
                _ = try? game.undoMove()
            }
            _ = try? game.undoMove()
            humanMovesPlayed = max(0, humanMovesPlayed - 1)
        }

        refresh()
    }

    // MARK: - Drag & drop

    /// Whether the given side's piece may be picked up and dragged by the user.
    func canDrag(_ side: Side) -> Bool {
        guard canPlayManually, let s = state else { return false }
        return side == s.turn
    }

    func beginDrag(from: UInt8, piece: (Side, PieceKind), at point: CGPoint) {
        guard canDrag(piece.0) else { return }
        selected = from
        legalTargets = []
        dragPiece = piece
        dragPoint = point
    }

    func endDrag(to: UInt8) {
        let from = selected
        dragPiece = nil
        selected = nil
        legalTargets = []
        guard let from = from else { return }
        if to != from {
            tryMove(from: from, to: to)
        }
    }

    /// Attempt a move from `from` to `to` (used by drag & drop). Illegal or
    /// non-feasible moves are ignored; promotions surface the chooser.
    func tryMove(from: UInt8, to: UInt8) {
        guard canPlayManually, let s = state else { return }
        guard let piece = board[from], piece.0 == s.turn else { return }
        guard let target = game.legalMoves()
            .first(where: { $0.fromSquare == from && $0.toSquare == to })
        else { return }

        selected = nil
        legalTargets = []
        if target.promotion != nil {
            // Defer to the promotion sheet for the destination square.
            selected = from
            legalTargets = game.legalMoves()
                .filter { $0.fromSquare == from && $0.toSquare == to }
        } else {
            performMove(target)
        }
    }

    private func performMove(_ move: MoveData) {
        guard canPlayManually else { return }
        do {
            _ = try game.makeMove(
                fromSquare: move.fromSquare,
                toSquare: move.toSquare,
                promotion: move.promotion
            )
            humanMovesPlayed += 1
            lastFrom = move.fromSquare
            lastTo = move.toSquare
            selected = nil
            legalTargets = []
            refresh()
            maybeAIMove()
        } catch {
            // Move was illegal; ignore.
        }
    }

    // MARK: - Suggested moves

    /// Whether the user can ask the engine for suggestions right now.
    var canSuggest: Bool {
        guard !gameOver, !thinking, !suggesting, let s = state else { return false }
        switch mode {
        case .humanVsHuman:
            return true
        case .humanVsAI:
            return s.turn == humanColor
        case .computerVsComputer:
            return false
        }
    }

    /// A short explanation for the empty state in the suggestions panel.
    var suggestionHint: String {
        if gameOver { return "The game is over — there are no moves to suggest." }
        if thinking { return "Waiting for the engine to move…" }
        if mode == .computerVsComputer {
            return "Suggestions are available when a human is playing."
        }
        if mode == .humanVsAI, state?.turn != humanColor {
            return "Suggestions are available on your turn."
        }
        if suggesting { return "Searching for the best candidate moves…" }
        return "Tap Suggest to see the engine's best candidate moves for this position."
    }

    /// Asks the engine for a handful of candidate moves for the current
    /// position. Runs off the main thread; results are discarded if the
    /// position changes before the search finishes.
    func requestSuggestions() {
        guard canSuggest, let fen = state?.fen else { return }

        suggestionGeneration += 1
        let generation = suggestionGeneration
        suggestions = []
        suggesting = true

        let game = self.game
        let depth = self.depth
        Task.detached(priority: .userInitiated) { [game, depth] in
            let result = game.suggestMoves(
                maxDepth: depth,
                timeMs: 1000,
                maxSuggestions: 5
            )
            await MainActor.run {
                guard generation == self.suggestionGeneration else { return }
                self.suggesting = false
                guard self.state?.fen == fen else { return }
                self.suggestions = result
            }
        }
    }

    /// Plays one of the suggested moves (including any promotion choice).
    func playSuggestion(_ suggestion: MoveSuggestion) {
        guard canPlayManually, !suggesting else { return }
        guard suggestions.contains(where: { $0.mv == suggestion.mv }) else { return }
        performMove(suggestion.mv)
    }

    private func invalidateSuggestions() {
        suggestionGeneration += 1
        suggestions = []
        suggesting = false
    }

    // MARK: - AI

    func requestAIMove() {
        maybeAIMove(force: true)
    }

    private func maybeAIMove(force: Bool = false) {
        guard !gameOver else { return }
        if mode == .humanVsHuman, !force { return }
        guard let s = state else { return }
        let aiToMove: Bool
        switch mode {
        case .humanVsHuman:
            aiToMove = force
        case .humanVsAI:
            aiToMove = s.turn != humanColor
        case .computerVsComputer:
            aiToMove = true
        }
        guard aiToMove else { return }

        aiGeneration += 1
        let generation = aiGeneration
        thinking = true
        let game = self.game
        let depth = self.depth
        let isCvC = (mode == .computerVsComputer)
        Task.detached(priority: .userInitiated) { [game, depth, isCvC] in
            // In Computer vs Computer give the viewer a beat between plies.
            if isCvC {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
            let mv = try? game.aiMove(depth: depth)
            await MainActor.run {
                guard generation == self.aiGeneration else { return }
                self.thinking = false
                if let mv = mv {
                    self.lastFrom = mv.fromSquare
                    self.lastTo = mv.toSquare
                    self.refresh()
                    self.maybeAIMove()
                }
            }
        }
    }

    // MARK: - Display helpers

    func evalText() -> String {
        guard let s = state else { return "0.00" }
        let cp = s.evaluationCp
        let pawns = Double(cp) / 100.0
        if cp >= 0 {
            return String(format: "+%.2f", pawns)
        } else {
            return String(format: "%.2f", pawns)
        }
    }
}
