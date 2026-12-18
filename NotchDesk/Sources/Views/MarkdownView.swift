import AppKit
import SwiftUI

/// Hand-rolled markdown renderer for Starvii answers — no
/// external dependencies. Block structure (headings, lists,
/// quotes, code fences, tables, rules) is parsed here; inline
/// styling (bold, italic, code, links) is delegated to
/// AttributedString's markdown parser per block, with a plain
/// text fallback if parsing ever fails.
///
/// Streaming-safe: an unclosed code fence renders as code, and
/// a half-typed table/list simply renders as what it is so far,
/// so the view can re-render on every token flush without
/// flickering between interpretations.
struct MarkdownView: View {
    let text: String

    init(text: String) {
        self.text = text
    }

    /// Which code block was just copied (for the checkmark).
    @State private var copiedBlock: Int?

    // Display caps: a pathological reply (huge table, endless
    // list) must not hang layout in the fixed panel. The full
    // text stays copyable via the message copy button.
    private static let maxBlocks = 200
    private static let maxTableRows = 100
    private static let maxTableColumns = 12
    private static let maxListItems = 500
    private static let maxDisplayChars = 200_000
    private static let truncatedNote =
        "[Reply truncated for display — use the copy button for the full text.]"

    var body: some View {
        let blocks = Self.cachedParse(text)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                blockView(block, index: index)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .tint(DesignTokens.spotifyGreen)
    }

    // MARK: - Blocks

    private enum Block {
        case heading(level: Int, text: String)
        case paragraph(String)
        case bullets([(indent: Int, text: String)])
        case numbered([(indent: Int, number: Int, text: String)])
        case quote(String)
        case code(language: String?, text: String)
        case table(header: [String], alignments: [Alignment],
                   rows: [[String]])
        case rule
    }

    /// Parse cache keyed by the full text: settled messages
    /// re-render on every streaming flush of a newer reply,
    /// and re-parsing each one every time is the scroll lag.
    /// Bounded count/cost; streaming variants evict quickly.
    private final class BlockBox {
        let blocks: [Block]
        init(_ blocks: [Block]) { self.blocks = blocks }
    }
    private static let parseCache: NSCache<NSString, BlockBox> = {
        let cache = NSCache<NSString, BlockBox>()
        cache.countLimit = 24
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private static func cachedParse(_ text: String) -> [Block] {
        let key = text as NSString
        if let cached = parseCache.object(forKey: key) {
            return cached.blocks
        }
        let blocks = parse(text)
        parseCache.setObject(BlockBox(blocks), forKey: key,
                             cost: text.utf8.count)
        return blocks
    }

    @ViewBuilder
    private func blockView(_ block: Block, index: Int) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(.system(size: level == 1 ? 18 : level == 2 ? 16 : 14,
                              weight: .semibold))
                .foregroundStyle(.white)
                .padding(.top, level == 1 ? 4 : 2)
        case .paragraph(let text):
            Text(Self.inline(text))
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .lineSpacing(3)
        case .bullets(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("•")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(DesignTokens.spotifyGreen)
                        Text(Self.inline(item.text))
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                            .lineSpacing(3)
                    }
                    .padding(.leading, CGFloat(item.indent) * 16)
                }
            }
        case .numbered(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("\(item.number).")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(DesignTokens.spotifyGreen)
                            .frame(minWidth: 18, alignment: .trailing)
                        Text(Self.inline(item.text))
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                            .lineSpacing(3)
                    }
                    .padding(.leading, CGFloat(item.indent) * 16)
                }
            }
        case .quote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(DesignTokens.spotifyGreen.opacity(0.7))
                    .frame(width: 3)
                Text(Self.inline(text))
                    .font(.system(size: 13))
                    .foregroundStyle(DesignTokens.secondaryText)
                    .lineSpacing(3)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(let language, let code):
            codeView(language: language, code: code, index: index)
        case .table(let header, let alignments, let rows):
            tableView(header: header, alignments: alignments, rows: rows)
        case .rule:
            Rectangle()
                .fill(DesignTokens.cardBorder)
                .frame(height: 1)
                .padding(.vertical, 2)
        }
    }

    private func codeView(language: String?, code: String,
                          index: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(language?.isEmpty == false ? language! : "code")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DesignTokens.tertiaryText)
                Spacer()
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(code, forType: .string)
                    copiedBlock = index
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if copiedBlock == index { copiedBlock = nil }
                    }
                } label: {
                    Image(systemName: copiedBlock == index
                          ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(copiedBlock == index
                                         ? DesignTokens.spotifyGreen
                                         : DesignTokens.secondaryText)
                }
                .buttonStyle(.plain)
                .help("Copy code")
            }
            .padding(.horizontal, 10)
            .padding(.top, 7)
            .padding(.bottom, 4)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineSpacing(2)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 9)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(DesignTokens.cardFill))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(DesignTokens.cardBorder, lineWidth: 1))
    }

    private func tableView(header: [String], alignments: [Alignment],
                           rows: [[String]]) -> some View {
        // Horizontal scroll: a wide table must never squeeze the
        // chat column or clip cells; long cells cap and wrap.
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0,
                 verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) {
                        column, cell in
                        tableCell(cell, bold: true,
                                  alignment: alignment(at: column,
                                                       in: alignments),
                                  header: true)
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) {
                    rowIndex, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) {
                            column, cell in
                            tableCell(cell, bold: false,
                                      alignment: alignment(
                                        at: column, in: alignments),
                                      header: false,
                                      striped: rowIndex % 2 == 1)
                        }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(DesignTokens.cardBorder, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8,
                                        style: .continuous))
        }
    }

    private func alignment(at column: Int,
                           in alignments: [Alignment]) -> Alignment {
        column < alignments.count ? alignments[column] : .leading
    }

    private func tableCell(_ text: String, bold: Bool,
                           alignment: Alignment, header: Bool,
                           striped: Bool = false) -> some View {
        Text(Self.inline(text))
            .font(.system(size: 12.5, weight: bold ? .semibold : .regular))
            .foregroundStyle(header ? .white
                             : Color.white.opacity(0.92))
            .multilineTextAlignment(alignment == .trailing ? .trailing
                                    : alignment == .center ? .center
                                    : .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(maxWidth: 240, alignment: alignment)
            .frame(maxHeight: .infinity, alignment: alignment)
            .background(header
                        ? Color(red: 0.16, green: 0.16, blue: 0.17)
                        : striped
                            ? Color(red: 0.13, green: 0.13, blue: 0.14)
                            : DesignTokens.cardFill)
            .overlay(Rectangle()
                .stroke(DesignTokens.cardBorder.opacity(0.6),
                        lineWidth: 0.5))
    }

    // MARK: - Inline styling

    /// Inline markdown via AttributedString, then theme the runs
    /// it found: code and links in the green accent. Falls back
    /// to plain text — a styling failure must never eat content.
    private final class InlineBox {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }
    private static let inlineCache: NSCache<NSString, InlineBox> = {
        let cache = NSCache<NSString, InlineBox>()
        cache.countLimit = 256
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private static func inline(_ string: String) -> AttributedString {
        let key = string as NSString
        if let cached = inlineCache.object(forKey: key) {
            return cached.value
        }
        let result = parseInline(string)
        inlineCache.setObject(InlineBox(result), forKey: key,
                              cost: string.utf8.count)
        return result
    }

    private static func parseInline(_ string: String) -> AttributedString {
        guard var attributed = try? AttributedString(
            markdown: string,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else {
            return AttributedString(string)
        }
        var codeRanges: [Range<AttributedString.Index>] = []
        var linkRanges: [Range<AttributedString.Index>] = []
        var unsafeLinkRanges: [Range<AttributedString.Index>] = []
        for run in attributed.runs {
            if let intent = run.inlinePresentationIntent,
               intent.contains(.code) {
                codeRanges.append(run.range)
            }
            if let link = run.link {
                // Allowlist: model output is untrusted text.
                // Only http/https stay clickable; file:, app
                // schemes, javascript: etc. render as plain
                // text (the words remain, the trap doesn't).
                let scheme = link.scheme?.lowercased()
                if scheme == "http" || scheme == "https" {
                    linkRanges.append(run.range)
                } else {
                    unsafeLinkRanges.append(run.range)
                }
            }
        }
        for range in codeRanges {
            attributed[range].font = .system(size: 12.5,
                                             design: .monospaced)
            attributed[range].foregroundColor =
                DesignTokens.spotifyGreen.opacity(0.92)
        }
        for range in linkRanges {
            attributed[range].foregroundColor = DesignTokens.spotifyGreen
            attributed[range].underlineStyle = .single
        }
        for range in unsafeLinkRanges {
            attributed[range].link = nil
        }
        return attributed
    }

    // MARK: - Block parsing

    /// Line-based block parser. Deliberately forgiving: anything
    /// unrecognised becomes paragraph text, so partial/streaming
    /// markdown degrades to readable text instead of vanishing.
    private static func parse(_ rawText: String) -> [Block] {
        var truncated = false
        var text = rawText
        if text.count > maxDisplayChars {
            text = String(text.prefix(maxDisplayChars))
            truncated = true
        }
        let lines = text.components(separatedBy: "\n")
        var blocks: [Block] = []
        var index = 0

        func isBlank(_ line: String) -> Bool {
            line.trimmingCharacters(in: .whitespaces).isEmpty
        }

        while index < lines.count {
            if blocks.count >= maxBlocks {
                truncated = true
                break
            }
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                index += 1
                continue
            }

            // Code fence. Unclosed (still streaming) = code to
            // the end of the text.
            if trimmed.hasPrefix("```") {
                let language = String(trimmed.dropFirst(3))
                    .trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count,
                      !lines[index].trimmingCharacters(in: .whitespaces)
                        .hasPrefix("```") {
                    codeLines.append(lines[index])
                    index += 1
                }
                if index < lines.count { index += 1 } // closing fence
                blocks.append(.code(
                    language: language.isEmpty ? nil : language,
                    text: codeLines.joined(separator: "\n")))
                continue
            }

            // Heading #..###### (4+ clamp to level-3 styling
            // rather than showing raw hashes).
            if let heading = headingMatch(trimmed) {
                blocks.append(.heading(level: min(heading.level, 3),
                                       text: heading.text))
                index += 1
                continue
            }

            // Horizontal rule.
            if isRule(trimmed) {
                blocks.append(.rule)
                index += 1
                continue
            }

            // Table: a pipe row followed by a separator row.
            if trimmed.contains("|"), index + 1 < lines.count,
               let alignments = tableSeparator(lines[index + 1]) {
                var header = tableCells(trimmed)
                if header.count > maxTableColumns {
                    header = Array(header.prefix(maxTableColumns))
                    truncated = true
                }
                var rows: [[String]] = []
                index += 2
                while index < lines.count {
                    let rowLine = lines[index]
                        .trimmingCharacters(in: .whitespaces)
                    guard rowLine.contains("|"), !rowLine.isEmpty else {
                        break
                    }
                    index += 1
                    // Consume every row line, keep only the
                    // capped prefix for display.
                    guard rows.count < maxTableRows else {
                        truncated = true
                        continue
                    }
                    var cells = tableCells(rowLine)
                    // Pad/truncate to the header width so the
                    // grid never has ragged rows.
                    if cells.count < header.count {
                        cells += Array(repeating: "",
                                       count: header.count - cells.count)
                    } else if cells.count > header.count {
                        cells = Array(cells.prefix(header.count))
                    }
                    rows.append(cells.map {
                        $0.count > 500
                            ? String($0.prefix(500)) + "…" : $0
                    })
                }
                blocks.append(.table(
                    header: header,
                    alignments: Array(alignments.prefix(header.count)),
                    rows: rows))
                continue
            }

            // Blockquote: consecutive > lines.
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while index < lines.count {
                    let quoteLine = lines[index]
                        .trimmingCharacters(in: .whitespaces)
                    guard quoteLine.hasPrefix(">") else { break }
                    var content = String(quoteLine.dropFirst())
                    if content.hasPrefix(" ") {
                        content = String(content.dropFirst())
                    }
                    quoteLines.append(content)
                    index += 1
                }
                blocks.append(.quote(quoteLines.joined(separator: "\n")))
                continue
            }

            // Bullet list (indented continuation lines fold into
            // the previous item; nesting flattens to indent).
            if bulletMatch(line) != nil {
                var items: [(indent: Int, text: String)] = []
                while index < lines.count {
                    let current = lines[index]
                    if let item = bulletMatch(current) {
                        items.append(item)
                        index += 1
                    } else if !isBlank(current),
                              current.hasPrefix("  "),
                              !items.isEmpty,
                              numberedMatch(current) == nil {
                        items[items.count - 1].text += " "
                            + current.trimmingCharacters(in: .whitespaces)
                        index += 1
                    } else {
                        break
                    }
                }
                if items.count > maxListItems {
                    items = Array(items.prefix(maxListItems))
                    truncated = true
                }
                blocks.append(.bullets(items))
                continue
            }

            // Numbered list.
            if numberedMatch(line) != nil {
                var items: [(indent: Int, number: Int, text: String)] = []
                while index < lines.count {
                    let current = lines[index]
                    if let item = numberedMatch(current) {
                        items.append(item)
                        index += 1
                    } else if !isBlank(current),
                              current.hasPrefix("  "),
                              !items.isEmpty,
                              bulletMatch(current) == nil {
                        items[items.count - 1].text += " "
                            + current.trimmingCharacters(in: .whitespaces)
                        index += 1
                    } else {
                        break
                    }
                }
                if items.count > maxListItems {
                    items = Array(items.prefix(maxListItems))
                    truncated = true
                }
                blocks.append(.numbered(items))
                continue
            }

            // Paragraph: until a blank line or another block
            // starts. Line breaks are preserved (chat answers
            // use them meaningfully).
            var paragraphLines: [String] = [trimmed]
            index += 1
            while index < lines.count {
                let current = lines[index]
                let currentTrimmed = current
                    .trimmingCharacters(in: .whitespaces)
                if currentTrimmed.isEmpty
                    || currentTrimmed.hasPrefix("```")
                    || currentTrimmed.hasPrefix(">")
                    || headingMatch(currentTrimmed) != nil
                    || isRule(currentTrimmed)
                    || bulletMatch(current) != nil
                    || numberedMatch(current) != nil {
                    break
                }
                // A table can start mid-paragraph (header row is
                // the previous line): if this line is a separator
                // and the last paragraph line has pipes, hand
                // both back to the main loop as a table.
                if tableSeparator(current) != nil,
                   paragraphLines.last?.contains("|") == true {
                    let headerLine = paragraphLines.removeLast()
                    if !paragraphLines.isEmpty {
                        blocks.append(.paragraph(
                            paragraphLines.joined(separator: "\n")))
                    }
                    // Rewind so the table branch re-reads the
                    // header + separator pair.
                    index -= 1
                    _ = headerLine
                    paragraphLines = []
                    break
                }
                paragraphLines.append(currentTrimmed)
                index += 1
            }
            if !paragraphLines.isEmpty {
                blocks.append(.paragraph(
                    paragraphLines.joined(separator: "\n")))
            }
        }
        if truncated {
            blocks.append(.paragraph(truncatedNote))
        }
        return blocks
    }

    private static func headingMatch(
        _ trimmed: String) -> (level: Int, text: String)? {
        var level = 0
        for character in trimmed {
            if character == "#" { level += 1 } else { break }
        }
        guard level >= 1, level <= 6 else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.hasPrefix(" ") else { return nil }
        // Strip optional closing hashes ("## Title ##").
        var text = rest.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (level, text)
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3 else { return false }
        return compact.allSatisfy { $0 == "-" }
            || compact.allSatisfy { $0 == "*" }
            || compact.allSatisfy { $0 == "_" }
    }

    private static func indentLevel(of line: String) -> Int {
        var spaces = 0
        for character in line {
            if character == " " { spaces += 1 }
            else if character == "\t" { spaces += 2 }
            else { break }
        }
        return min(spaces / 2, 3)
    }

    private static func bulletMatch(
        _ line: String) -> (indent: Int, text: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return nil }
        let marker = trimmed.first!
        guard marker == "-" || marker == "*" || marker == "+" else {
            return nil
        }
        let rest = trimmed.dropFirst()
        guard rest.hasPrefix(" ") else { return nil }
        // "- [ ] task" renders as a bullet with the box kept as
        // text; honest and readable.
        let text = rest.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !isRule(trimmed) else { return nil }
        return (indentLevel(of: line), text)
    }

    private static func numberedMatch(
        _ line: String) -> (indent: Int, number: Int, text: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var digits = ""
        for character in trimmed {
            if character.isNumber { digits.append(character) }
            else { break }
        }
        guard !digits.isEmpty, digits.count <= 3,
              let number = Int(digits) else { return nil }
        let rest = trimmed.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else {
            return nil
        }
        let text = rest.dropFirst(2)
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return (indentLevel(of: line), number, text)
    }

    /// Separator row like |---|:---:|---:| → column alignments,
    /// or nil when the line is not a separator.
    private static func tableSeparator(_ line: String) -> [Alignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-") else { return nil }
        let cells = tableCells(trimmed)
        guard !cells.isEmpty else { return nil }
        var alignments: [Alignment] = []
        for cell in cells {
            let compact = cell.replacingOccurrences(of: " ", with: "")
            guard compact.count >= 1,
                  compact.allSatisfy({ $0 == "-" || $0 == ":" }),
                  compact.contains("-") else { return nil }
            if compact.hasPrefix(":"), compact.hasSuffix(":"),
               compact.count > 1 {
                alignments.append(.center)
            } else if compact.hasSuffix(":") {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    /// Split a pipe row into trimmed cells, honouring \| escapes
    /// and optional leading/trailing pipes.
    private static func tableCells(_ line: String) -> [String] {
        let placeholder = "\u{1}"
        var working = line.replacingOccurrences(of: "\\|",
                                                with: placeholder)
        working = working.trimmingCharacters(in: .whitespaces)
        if working.hasPrefix("|") { working.removeFirst() }
        if working.hasSuffix("|") { working.removeLast() }
        return working.split(separator: "|",
                             omittingEmptySubsequences: false)
            .map {
                $0.trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: placeholder, with: "|")
            }
    }
}
