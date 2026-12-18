import Foundation

public struct JJXiangqiMove: Equatable, Sendable {
    public let from: Int
    public let to: Int

    public init(from: Int, to: Int) {
        self.from = from
        self.to = to
    }
}

/// Small, self-contained rules verifier used only when the visual reader
/// catches up after more than one real ply. A replay is accepted only when
/// every skipped ply is uniquely represented by a legal board transition.
public enum JJXiangqiRules {
    private static func inside(_ file: Int, _ rank: Int) -> Bool {
        (0..<9).contains(file) && (0..<10).contains(rank)
    }

    private static func side(of piece: String?) -> String? {
        guard let piece, let first = piece.first else { return nil }
        return first.isUppercase ? "red" : "black"
    }

    private static func kind(of piece: String?) -> Character? {
        piece?.uppercased().first
    }

    private static func index(_ file: Int, _ rank: Int) -> Int {
        rank * 9 + file
    }

    private static func palace(_ side: String, _ file: Int, _ rank: Int) -> Bool {
        guard (3...5).contains(file) else { return false }
        return side == "red" ? (7...9).contains(rank) : (0...2).contains(rank)
    }

    private static func pseudoMoves(_ board: [String?], side movingSide: String) -> [JJXiangqiMove] {
        guard board.count == 90 else { return [] }
        var moves: [JJXiangqiMove] = []
        func add(_ from: Int, _ file: Int, _ rank: Int) -> Bool {
            guard inside(file, rank) else { return false }
            let to = index(file, rank)
            guard Self.side(of: board[to]) != movingSide else { return false }
            moves.append(JJXiangqiMove(from: from, to: to))
            return true
        }

        for from in 0..<90 {
            let piece = board[from]
            guard Self.side(of: piece) == movingSide,
                  let kind = Self.kind(of: piece) else { continue }
            let file = from % 9
            let rank = from / 9

            if kind == "R" || kind == "C" {
                for (df, dr) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    var x = file + df
                    var y = rank + dr
                    var jumped = false
                    while inside(x, y) {
                        let to = index(x, y)
                        if kind == "R" {
                            if let target = board[to] {
                                if Self.side(of: target) != movingSide {
                                    moves.append(JJXiangqiMove(from: from, to: to))
                                }
                                break
                            }
                            moves.append(JJXiangqiMove(from: from, to: to))
                        } else if !jumped {
                            if board[to] != nil {
                                jumped = true
                            } else {
                                moves.append(JJXiangqiMove(from: from, to: to))
                            }
                        } else if let target = board[to] {
                            if Self.side(of: target) != movingSide {
                                moves.append(JJXiangqiMove(from: from, to: to))
                            }
                            break
                        }
                        x += df
                        y += dr
                    }
                }
            } else if kind == "H" {
                for (df, dr, lf, lr) in [
                    (1, 2, 0, 1), (-1, 2, 0, 1), (1, -2, 0, -1), (-1, -2, 0, -1),
                    (2, 1, 1, 0), (2, -1, 1, 0), (-2, 1, -1, 0), (-2, -1, -1, 0),
                ] where inside(file + lf, rank + lr)
                    && board[index(file + lf, rank + lr)] == nil {
                    _ = add(from, file + df, rank + dr)
                }
            } else if kind == "E" {
                for (df, dr) in [(2, 2), (-2, 2), (2, -2), (-2, -2)] {
                    let eyeFile = file + df / 2
                    let eyeRank = rank + dr / 2
                    let targetRank = rank + dr
                    let staysHome = movingSide == "red" ? targetRank >= 5 : targetRank <= 4
                    if staysHome, inside(file + df, targetRank), board[index(eyeFile, eyeRank)] == nil {
                        _ = add(from, file + df, targetRank)
                    }
                }
            } else if kind == "A" {
                for (df, dr) in [(1, 1), (-1, 1), (1, -1), (-1, -1)]
                    where palace(movingSide, file + df, rank + dr) {
                    _ = add(from, file + df, rank + dr)
                }
            } else if kind == "K" {
                for (df, dr) in [(1, 0), (-1, 0), (0, 1), (0, -1)]
                    where palace(movingSide, file + df, rank + dr) {
                    _ = add(from, file + df, rank + dr)
                }
                if let enemyKing = board.firstIndex(where: {
                    Self.kind(of: $0) == "K" && Self.side(of: $0) != movingSide
                }), enemyKing % 9 == file {
                    let enemyRank = enemyKing / 9
                    let step = (enemyRank - rank).signum()
                    if step != 0 {
                        var clear = true
                        var y = rank + step
                        while y != enemyRank {
                            if board[index(file, y)] != nil { clear = false; break }
                            y += step
                        }
                        if clear { moves.append(JJXiangqiMove(from: from, to: enemyKing)) }
                    }
                }
            } else if kind == "P" {
                let forward = movingSide == "red" ? -1 : 1
                _ = add(from, file, rank + forward)
                let crossed = movingSide == "red" ? rank <= 4 : rank >= 5
                if crossed {
                    _ = add(from, file - 1, rank)
                    _ = add(from, file + 1, rank)
                }
            }
        }
        return moves
    }

    public static func apply(_ move: JJXiangqiMove, to board: [String?]) -> [String?] {
        guard board.count == 90, (0..<90).contains(move.from), (0..<90).contains(move.to) else {
            return board
        }
        var next = board
        next[move.to] = next[move.from]
        next[move.from] = nil
        return next
    }

    public static func isLegal(_ move: JJXiangqiMove, on board: [String?], side movingSide: String) -> Bool {
        guard board.count == 90, movingSide == "red" || movingSide == "black",
              (0..<90).contains(move.from), (0..<90).contains(move.to), move.from != move.to,
              side(of: board[move.from]) == movingSide,
              kind(of: board[move.to]) != "K",
              pseudoMoves(board, side: movingSide).contains(move) else { return false }
        return !isInCheck(apply(move, to: board), side: movingSide)
    }

    public static func inferSingleMove(
        from previousBoard: [String?],
        to currentBoard: [String?],
        side movingSide: String
    ) -> JJXiangqiMove? {
        guard previousBoard.count == 90, currentBoard.count == 90 else { return nil }
        let changed = (0..<90).filter { previousBoard[$0] != currentBoard[$0] }
        guard changed.count == 2 else { return nil }
        let sources = changed.filter { previousBoard[$0] != nil && currentBoard[$0] == nil }
        let targets = changed.filter { currentBoard[$0] != nil && currentBoard[$0] != previousBoard[$0] }
        guard sources.count == 1, targets.count == 1,
              let source = sources.first, let target = targets.first,
              previousBoard[target] == nil || side(of: previousBoard[target]) != movingSide else {
            return nil
        }
        let move = JJXiangqiMove(from: source, to: target)
        guard isLegal(move, on: previousBoard, side: movingSide),
              apply(move, to: previousBoard) == currentBoard else { return nil }
        return move
    }

    private static func isInCheck(_ board: [String?], side checkedSide: String) -> Bool {
        guard let king = board.firstIndex(where: {
            kind(of: $0) == "K" && side(of: $0) == checkedSide
        }) else { return true }
        return pseudoMoves(board, side: checkedSide == "red" ? "black" : "red")
            .contains(where: { $0.to == king })
    }
}
