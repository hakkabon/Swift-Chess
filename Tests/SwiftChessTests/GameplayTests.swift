import Testing
import Foundation
import SwiftChess
@testable import ChessUIKit

@Suite struct EngineFeatureTests {

    private func cells(_ game: ChessGame) -> [UInt8: CellState] {
        Dictionary(uniqueKeysWithValues: game.getCells().map { ($0.square, $0) })
    }

    @Test func undoRestoresCapturedPiece() throws {
        let game = ChessGame()

        // 1. e4 d5 2. exd5
        _ = try game.makeMove(fromSquare: 12, toSquare: 28, promotion: nil) // e2-e4
        _ = try game.makeMove(fromSquare: 51, toSquare: 35, promotion: nil) // d7-d5
        #expect(game.moves() == ["e4", "d5"])

        _ = try game.makeMove(fromSquare: 28, toSquare: 35, promotion: nil) // exd5

        var board = cells(game)
        #expect(board[35]?.side == .white)
        #expect(board[35]?.kind == .pawn)
        #expect(board[28] == nil)
        #expect(game.getState().turn == .black)

        // Undo must restore both the mover and the captured pawn.
        _ = try game.undoMove()

        board = cells(game)
        #expect(board[35]?.side == .black)
        #expect(board[35]?.kind == .pawn)
        #expect(board[28]?.side == .white)
        #expect(board[28]?.kind == .pawn)
        #expect(game.getState().turn == .white)
        #expect(game.moves() == ["e4", "d5"])
    }

    @Test func undoWithNoHistoryThrowsNothingToUndo() {
        let game = ChessGame()
        do {
            _ = try game.undoMove()
            Issue.record("Expected undoMove to throw on a fresh game")
        } catch let error as ChessError {
            #expect(error == .NothingToUndo)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func suggestionsAreLegalSortedAndCapped() {
        let game = ChessGame()
        let legal = game.legalMoves()

        let suggestions = game.suggestMoves(maxDepth: 3, timeMs: 500, maxSuggestions: 5)

        #expect(!suggestions.isEmpty)
        #expect(suggestions.count <= 5)
        for suggestion in suggestions {
            #expect(legal.contains(suggestion.mv))
            #expect(suggestion.depth <= 3)
        }
        for (better, worse) in zip(suggestions, suggestions.dropFirst()) {
            #expect(better.evaluationCp >= worse.evaluationCp)
        }
    }

    @Test func suggestionsAreEmptyWhenGameIsOver() throws {
        let game = ChessGame()
        // Fool's mate: white is checkmated.
        try game.loadFen(fen: "rnb1kbnr/pppp1ppp/8/4p3/6Pq/5P2/PPPPP2P/RNBQKBNR w KQkq - 1 3")
        #expect(game.getState().isCheckmate)
        #expect(game.suggestMoves(maxDepth: 3, timeMs: 200, maxSuggestions: 5).isEmpty)
    }
}

@MainActor
@Suite struct ViewModelFeatureTests {

    @Test func humanVsHumanRevertRestoresBoard() {
        let vm = ChessViewModel()
        vm.mode = .humanVsHuman
        vm.reload()

        vm.squareTapped(12) // e2
        vm.squareTapped(28) // e4
        #expect(vm.moveHistory == ["e4"])
        #expect(vm.board[28]?.0 == .white)
        #expect(vm.state?.turn == .black)

        vm.revertLastMove()

        #expect(vm.moveHistory.isEmpty)
        #expect(vm.state?.turn == .white)
        #expect(vm.board[28] == nil)
        #expect(vm.board[12]?.0 == .white)
        #expect(vm.lastFrom == nil)
        #expect(vm.lastTo == nil)
    }

    @Test func humanVsAIRevertUndoesEngineReplyToo() async throws {
        let vm = ChessViewModel()
        vm.mode = .humanVsAI
        vm.humanColor = .white
        vm.reload()

        vm.squareTapped(12) // e2
        vm.squareTapped(28) // e4
        #expect(vm.thinking)

        try await waitUntil { !vm.thinking }

        #expect(vm.moveHistory.count == 2)
        #expect(vm.state?.turn == .white)
        #expect(vm.canRevert)

        vm.revertLastMove()

        // Both the engine's reply and the human's move are taken back.
        #expect(vm.moveHistory.isEmpty)
        #expect(vm.state?.turn == .white)
        #expect(vm.board[12]?.0 == .white)
        #expect(vm.board[28] == nil)
    }

    @Test func selectingSuggestionPlaysTheMove() async throws {
        let vm = ChessViewModel()
        vm.mode = .humanVsHuman
        vm.reload()

        vm.requestSuggestions()
        try await waitUntil { !vm.suggesting }

        #expect(!vm.suggestions.isEmpty)
        let suggestion = try #require(vm.suggestions.first)

        vm.playSuggestion(suggestion)

        #expect(vm.moveHistory == [suggestion.mv.san])
        #expect(vm.suggestions.isEmpty)
    }

    @Test func moveGradesReflectEvaluationLoss() {
        #expect(MoveGrade(lossCp: 0, isBest: true) == .best)
        #expect(MoveGrade(lossCp: 0, isBest: false) == .excellent)
        #expect(MoveGrade(lossCp: 24, isBest: false) == .excellent)
        #expect(MoveGrade(lossCp: 40, isBest: false) == .good)
        #expect(MoveGrade(lossCp: 100, isBest: false) == .inaccuracy)
        #expect(MoveGrade(lossCp: 200, isBest: false) == .mistake)
        #expect(MoveGrade(lossCp: 500, isBest: false) == .blunder)
    }

    private func waitUntil(
        timeout: TimeInterval = 10,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(condition(), "Timed out waiting for an asynchronous update")
    }
}
