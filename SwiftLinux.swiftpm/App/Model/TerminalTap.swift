// TerminalTap.swift
// Turns a tap on the terminal into a word with suggested actions
// (files and folders listed by ls, web addresses, any other text).

import Foundation
#if canImport(VMCore)
import VMCore
#endif

enum TerminalTap {
    static func isBlank(_ c: TermCell) -> Bool {
        return c.ch == 0 || c.ch == 0x20 || c.ch == 0x09
    }

    static func text(_ cells: ArraySlice<TermCell>) -> String {
        var s = ""
        for c in cells where c.ch != TermCell.wideTail {
            if c.ch == 0 {
                s.append(" ")
            } else if let u = Unicode.Scalar(c.ch) {
                s.unicodeScalars.append(u)
            }
        }
        return s
    }

    /// File type from the colour ls gave the name (busybox and GNU defaults).
    static func kindFromColor(_ cell: TermCell) -> TappedWord.Kind? {
        let fg = cell.fg
        if fg.isDefault || fg.isRGB { return nil }
        let idx = Int(fg.value & 0xFF)
        switch idx {
        case 4, 12: return .directory
        case 6, 14: return .link
        case 2, 10: return .executable
        default: return nil
        }
    }

    /// File type from an `ls -l` permission string ("drwxr-xr-x", "lrwxrwxrwx", "-rwxr-xr-x").
    static func kindFromMode(_ mode: String) -> TappedWord.Kind? {
        let chars = Array(mode)
        guard chars.count >= 10 else { return nil }
        let allowed: Set<Character> = ["-", "r", "w", "x", "s", "S", "t", "T"]
        for i in 1..<10 where !allowed.contains(chars[i]) { return nil }
        switch chars[0] {
        case "d": return .directory
        case "l": return .link
        case "-":
            let perms = String(chars[1..<10])
            return perms.contains("x") || perms.contains("s") ? .executable : .other
        case "c", "b", "p", "s": return .other
        default: return nil
        }
    }

    /// Number of whitespace separated fields that start before `index`.
    static func fieldIndex(_ row: [TermCell], _ index: Int) -> Int {
        var n = 0
        var inWord = false
        var i = 0
        while i < index {
            let blank = isBlank(row[i])
            if !blank && !inWord { n += 1 }
            inWord = !blank
            i += 1
        }
        return n
    }

    /// The word under column `col` of a terminal row, or nil for blank space and prompts.
    static func word(in row: [TermCell], col: Int) -> TappedWord? {
        if row.isEmpty { return nil }
        var c = min(max(col, 0), row.count - 1)
        if row[c].ch == TermCell.wideTail && c > 0 { c -= 1 }
        if isBlank(row[c]) { return nil }
        var start = c
        while start > 0 && !isBlank(row[start - 1]) { start -= 1 }
        var end = c
        while end + 1 < row.count && !isBlank(row[end + 1]) { end += 1 }
        var word = text(row[start...end])
        if word == "->" { return nil }
        // Shell prompts such as root@host:~# are not files.
        if word.contains("@") && (word.hasSuffix("#") || word.hasSuffix("$")) { return nil }

        var found: TappedWord.Kind? = nil
        let line = text(row[0..<row.count])
        let firstField = String(line.split(separator: " ").first ?? "")
        if let modeKind = kindFromMode(firstField) {
            // ls -l: mode links owner group size month day time name [-> target]
            let field = fieldIndex(row, start)
            if field < 8 { return nil }
            found = field == 8 ? modeKind : kindFromColor(row[c])
        }

        if word.hasPrefix("http://") || word.hasPrefix("https://") {
            while let last = word.last, ".,;:)]>'\"".contains(last) { word.removeLast() }
            return TappedWord(text: word, kind: .url)
        }

        if found == nil { found = kindFromColor(row[c]) }

        // Quotes (GNU ls) and ls -F type markers.
        if word.count > 1, let f = word.first, f == "'" || f == "\"" { word.removeFirst() }
        if word.count > 1, let l = word.last, l == "'" || l == "\"" { word.removeLast() }
        if word.count > 1, let l = word.last {
            switch l {
            case "*":
                word.removeLast()
                if found == nil { found = .executable }
            case "@":
                word.removeLast()
                if found == nil { found = .link }
            case "|", "=":
                word.removeLast()
            case "/":
                if found == nil { found = .directory }
            case ":", ",", ";":
                if found == nil { word.removeLast() }
            default:
                break
            }
        }
        if word.isEmpty { return nil }
        return TappedWord(text: word, kind: found ?? .other)
    }
}
