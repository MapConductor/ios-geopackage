import Foundation

// Just enough of SQLite's CREATE TABLE and CREATE INDEX to read rows: column
// names and order, the column that is the rowid, and which columns each index
// is built on. Constraints the reader has no use for -- CHECK, REFERENCES,
// GENERATED, ON CONFLICT -- are skipped, not checked.
//
// js-sdk-core's `SqliteSchema.ts` and android-geopackage's `SqliteSchema.kt`
// are the same code.

/// A column as its table declares it.
public struct SqliteColumn: Equatable, Sendable {
    public let name: String
    /// The declared type as written, `""` when there is none.
    public let type: String
    /// The DEFAULT, when it is a literal; rows written before ALTER TABLE ADD COLUMN take it.
    public let defaultValue: SqliteValue
}

/// A column of an index, in key order.
public struct SqliteIndexColumn: Equatable, Sendable {
    public let name: String
    public let descending: Bool
}

struct ParsedTable {
    let columns: [SqliteColumn]
    /// The INTEGER PRIMARY KEY column, which the record stores as NULL; nil when there is none.
    let rowidColumn: String?
    let withoutRowid: Bool
    /// The column lists behind `sqlite_autoindex_<table>_1`, `_2`, ... in that order.
    let autoIndexes: [[SqliteIndexColumn]]
}

struct ParsedIndex {
    let columns: [SqliteIndexColumn]
    /// The index has a WHERE clause: it holds only some rows, so a lookup through it would miss the others.
    let partial: Bool
}

private enum Kind { case word, quoted, string, number, punct }

private struct Token {
    let kind: Kind
    let text: String

    func isWord(_ word: String) -> Bool {
        kind == .word && text.uppercased() == word
    }

    func isPunct(_ value: String) -> Bool {
        kind == .punct && text == value
    }
}

private extension Optional where Wrapped == Token {
    func isWord(_ word: String) -> Bool { self?.isWord(word) ?? false }
    func isPunct(_ value: String) -> Bool { self?.isPunct(value) ?? false }
}

private extension Array where Element == Token {
    func at(_ index: Int) -> Token? { index >= 0 && index < count ? self[index] : nil }
}

private func isIdentifierStart(_ c: Character) -> Bool {
    c.isLetter || c == "_" || !c.isASCII
}

private func isIdentifierPart(_ c: Character) -> Bool {
    c.isLetter || c.isNumber || c == "_" || c == "$" || !c.isASCII
}

private func tokenize(_ sql: String) -> [Token] {
    let chars = Array(sql)
    var tokens: [Token] = []
    var i = 0
    func at(_ index: Int) -> Character? { index < chars.count ? chars[index] : nil }
    while i < chars.count {
        let c = chars[i]
        if c.isWhitespace {
            i += 1
        } else if c == "-", at(i + 1) == "-" {
            while i < chars.count, chars[i] != "\n" { i += 1 }
        } else if c == "/", at(i + 1) == "*" {
            i += 2
            while i < chars.count, !(chars[i] == "*" && at(i + 1) == "/") { i += 1 }
            i = min(chars.count, i + 2)
        } else if c == "\"" || c == "`" || c == "'" {
            var text = ""
            i += 1
            while i < chars.count {
                if chars[i] == c {
                    if at(i + 1) == c {
                        text.append(c)
                        i += 2
                        continue
                    }
                    i += 1
                    break
                }
                text.append(chars[i])
                i += 1
            }
            tokens.append(Token(kind: c == "'" ? .string : .quoted, text: text))
        } else if c == "[" {
            var end = i + 1
            while end < chars.count, chars[end] != "]" { end += 1 }
            tokens.append(Token(kind: .quoted, text: String(chars[(i + 1) ..< end])))
            i = end + 1
        } else if c.isASCII, c.isNumber || (c == "." && (at(i + 1)?.isNumber ?? false)) {
            var end = i
            if c == "0", at(i + 1) == "x" || at(i + 1) == "X" {
                end = i + 2
                while end < chars.count, chars[end].isHexDigit { end += 1 }
            } else {
                while end < chars.count, chars[end].isNumber || chars[end] == "." { end += 1 }
                if end < chars.count, chars[end] == "e" || chars[end] == "E" {
                    var next = end + 1
                    if next < chars.count, chars[next] == "+" || chars[next] == "-" { next += 1 }
                    if next < chars.count, chars[next].isNumber {
                        end = next
                        while end < chars.count, chars[end].isNumber { end += 1 }
                    }
                }
            }
            tokens.append(Token(kind: .number, text: String(chars[i ..< end])))
            i = end
        } else if isIdentifierStart(c) {
            var end = i
            while end < chars.count, isIdentifierPart(chars[end]) { end += 1 }
            tokens.append(Token(kind: .word, text: String(chars[i ..< end])))
            i = end
        } else {
            tokens.append(Token(kind: .punct, text: String(c)))
            i += 1
        }
    }
    return tokens
}

/// The tokens between the parenthesis at `open` and its match, split at top-level commas.
private func splitParenthesized(_ tokens: [Token], _ open: Int) throws -> (items: [[Token]], end: Int) {
    var items: [[Token]] = []
    var current: [Token] = []
    var depth = 0
    for i in open ..< tokens.count {
        let token = tokens[i]
        if token.isPunct("(") {
            if depth > 0 { current.append(token) }
            depth += 1
        } else if token.isPunct(")") {
            depth -= 1
            if depth == 0 {
                items.append(current)
                return (items, i)
            }
            current.append(token)
        } else if depth == 1, token.isPunct(",") {
            items.append(current)
            current = []
        } else {
            current.append(token)
        }
    }
    throw SqliteFormatError("unbalanced parentheses in the schema")
}

private let columnConstraintWords: Set<String> = [
    "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK",
    "DEFAULT", "COLLATE", "REFERENCES", "GENERATED", "AS",
]

private let tableConstraintWords: Set<String> = ["CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"]

/// A list of indexed columns: `a`, `b DESC`, `c COLLATE NOCASE ASC`.
private func indexedColumns(_ items: [[Token]]) throws -> [SqliteIndexColumn] {
    try items.map { item in
        guard let name = item.first, name.kind == .word || name.kind == .quoted,
              !item.contains(where: { $0.isPunct("(") })
        else { throw SqliteFormatError("an index on an expression cannot be read") }
        return SqliteIndexColumn(name: name.text, descending: item.contains { $0.isWord("DESC") })
    }
}

private func literal(_ tokens: [Token], _ at: Int) -> SqliteValue {
    var i = at
    var negative = false
    if tokens.at(i).isPunct("(") { i += 1 }
    if tokens.at(i).isPunct("-") || tokens.at(i).isPunct("+") {
        negative = tokens[i].text == "-"
        i += 1
    }
    guard let token = tokens.at(i) else { return .null }
    switch token.kind {
    case .number:
        let text = token.text
        if text.lowercased().hasPrefix("0x"), let value = Int64(text.dropFirst(2), radix: 16) {
            return .integer(negative ? -value : value)
        }
        if let value = Int64(text) { return .integer(negative ? -value : value) }
        if let value = Double(text) { return .real(negative ? -value : value) }
        return .null
    case .string:
        return .text(token.text)
    default:
        return .null
    }
}

/// Reads a `CREATE TABLE` statement as stored in `sqlite_schema.sql`.
func parseCreateTable(_ sql: String) throws -> ParsedTable {
    let tokens = tokenize(sql)
    guard let open = tokens.firstIndex(where: { $0.isPunct("(") }) else {
        throw SqliteFormatError("CREATE TABLE ... AS SELECT cannot be read")
    }
    let (items, end) = try splitParenthesized(tokens, open)
    let trailer = Array(tokens[(end + 1)...])
    let withoutRowid = trailer.indices.contains { trailer[$0].isWord("WITHOUT") && trailer.at($0 + 1).isWord("ROWID") }

    var columns: [SqliteColumn] = []
    var autoIndexes: [[SqliteIndexColumn]] = []
    var rowidColumn: String?

    func addAutoIndex(_ key: [SqliteIndexColumn]) {
        let same = autoIndexes.contains { existing in
            existing.count == key.count && zip(existing, key).allSatisfy {
                $0.name.lowercased() == $1.name.lowercased() && $0.descending == $1.descending
            }
        }
        if !same { autoIndexes.append(key) }
    }

    func primaryKey(_ key: [SqliteIndexColumn], descending: Bool) {
        let column = key.count == 1 ? columns.first { $0.name.lowercased() == key[0].name.lowercased() } : nil
        // "INTEGER PRIMARY KEY DESC" on the column itself is not an alias,
        // a quirk SQLite keeps for compatibility; as a table constraint it is.
        if !withoutRowid, let column, column.type.uppercased() == "INTEGER", !descending {
            rowidColumn = column.name
        } else if !withoutRowid {
            addAutoIndex(key)
        }
    }

    for item in items where !item.isEmpty {
        let head = item[0]
        if head.kind == .word, tableConstraintWords.contains(head.text.uppercased()) {
            var i = 0
            if item[i].isWord("CONSTRAINT") { i += 2 }
            if item.at(i).isWord("PRIMARY") || item.at(i).isWord("UNIQUE") {
                let isPrimary = item[i].isWord("PRIMARY")
                guard let keyOpen = (i + 1 ..< item.count).first(where: { item[$0].isPunct("(") }) else { continue }
                let key = try indexedColumns(try splitParenthesized(item, keyOpen).items)
                if isPrimary { primaryKey(key, descending: false) } else { addAutoIndex(key) }
            }
            continue
        }

        let name = head.text
        var i = 1
        var typeWords: [String] = []
        while i < item.count, !(item[i].kind == .word && columnConstraintWords.contains(item[i].text.uppercased())) {
            if item[i].isPunct("(") {
                // VARCHAR(255), DECIMAL(10, 2)
                var depth = 0
                repeat {
                    if item[i].isPunct("(") { depth += 1 } else if item[i].isPunct(")") { depth -= 1 }
                    i += 1
                } while i < item.count && depth > 0
                continue
            }
            typeWords.append(item[i].text)
            i += 1
        }
        var defaultValue: SqliteValue = .null
        var primaryDescending: Bool?
        var unique = false
        while i < item.count {
            if item[i].isWord("PRIMARY"), item.at(i + 1).isWord("KEY") {
                primaryDescending = item.at(i + 2).isWord("DESC")
            } else if item[i].isWord("UNIQUE") {
                unique = true
            } else if item[i].isWord("DEFAULT") {
                defaultValue = literal(item, i + 1)
            }
            i += 1
        }
        columns.append(SqliteColumn(name: name, type: typeWords.joined(separator: " "), defaultValue: defaultValue))
        if let primaryDescending {
            primaryKey([SqliteIndexColumn(name: name, descending: primaryDescending)], descending: primaryDescending)
        }
        if unique { addAutoIndex([SqliteIndexColumn(name: name, descending: false)]) }
    }
    return ParsedTable(columns: columns, rowidColumn: rowidColumn, withoutRowid: withoutRowid, autoIndexes: autoIndexes)
}

/// Reads the column list of a `CREATE INDEX` statement.
func parseCreateIndex(_ sql: String) throws -> ParsedIndex {
    let tokens = tokenize(sql)
    guard let on = tokens.firstIndex(where: { $0.isWord("ON") }),
          let open = (on ..< tokens.count).first(where: { tokens[$0].isPunct("(") })
    else { throw SqliteFormatError("not a CREATE INDEX statement") }
    let (items, end) = try splitParenthesized(tokens, open)
    let partial = tokens[(end + 1)...].contains { $0.isWord("WHERE") }
    return ParsedIndex(columns: try indexedColumns(items), partial: partial)
}
