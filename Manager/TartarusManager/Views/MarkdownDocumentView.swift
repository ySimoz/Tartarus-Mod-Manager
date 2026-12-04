import SwiftUI

enum MarkdownTableAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing
}

struct MarkdownListItem: Equatable, Sendable {
    enum Marker: Equatable, Sendable {
        case bullet
        case ordered(Int)
        case task(checked: Bool)
    }

    let level: Int
    let marker: Marker
    let text: String
}

struct MarkdownImage: Equatable, Sendable {
    let url: URL
    let alt: String
    let linkURL: URL?
}

enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case codeBlock(language: String?, code: String)
    case blockquote(String)
    case list([MarkdownListItem])
    case table(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case imageRow([MarkdownImage])
    case horizontalRule
    case details(summary: String, blocks: [MarkdownBlock])
}

enum MarkdownParser {
    private static let maxInputCharacters = 256_000
    private static let maxDetailsDepth = 6

    static func parse(_ raw: String) -> [MarkdownBlock] {
        let bounded = raw.count > maxInputCharacters ? String(raw.prefix(maxInputCharacters)) : raw
        let normalized = bounded
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let stripped = stripHTMLCommentsOutsideFences(normalized)
        let lines = stripped.components(separatedBy: "\n")
        return parseLines(lines, depth: 0)
    }

    private static func parseLines(_ lines: [String], depth: Int) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            if let fence = parseFenceHeader(trimmed) {
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index]
                    let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                    if isClosingFence(candidateTrimmed, marker: fence.marker, length: fence.length) {
                        index += 1
                        break
                    }
                    codeLines.append(candidate)
                    index += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            if isDetailsOpenLine(trimmed) {
                let (detailsBlock, nextIndex) = parseDetailsBlock(lines: lines, startIndex: index, depth: depth)
                blocks.append(detailsBlock)
                index = nextIndex
                continue
            }

            if let heading = parseHeading(trimmed) {
                blocks.append(.heading(level: heading.level, text: cleanInlineHTML(heading.text)))
                index += 1
                continue
            }

            if isHorizontalRule(trimmed) {
                blocks.append(.horizontalRule)
                index += 1
                continue
            }

            if isBlockquoteLine(trimmed) {
                var quoteLines: [String] = []
                while index < lines.count {
                    let qTrimmed = lines[index].trimmingCharacters(in: .whitespaces)
                    guard isBlockquoteLine(qTrimmed) else { break }
                    var content = String(qTrimmed.dropFirst())
                    if content.hasPrefix(" ") {
                        content.removeFirst()
                    }
                    quoteLines.append(content)
                    index += 1
                }
                let cleaned = cleanInlineHTML(quoteLines.joined(separator: "\n"))
                if !cleaned.isEmpty {
                    blocks.append(.blockquote(cleaned))
                }
                continue
            }

            if index + 1 < lines.count,
               line.contains("|"),
               let alignments = parseTableSeparator(lines[index + 1]) {
                let headers = splitTableCells(line).map { cleanInlineHTML($0) }
                let colCount = max(headers.count, alignments.count)
                let paddedHeaders = padRow(headers, to: colCount)
                let paddedAlignments = alignments.count >= colCount
                    ? Array(alignments.prefix(colCount))
                    : alignments + Array(repeating: .leading, count: colCount - alignments.count)
                index += 2

                var rows: [[String]] = []
                while index < lines.count {
                    let rowLine = lines[index]
                    let rowTrimmed = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || !rowLine.contains("|") {
                        break
                    }
                    let cells = splitTableCells(rowLine).map { cleanInlineHTML($0) }
                    rows.append(padRow(cells, to: colCount))
                    index += 1
                }
                blocks.append(.table(headers: paddedHeaders, alignments: paddedAlignments, rows: rows))
                continue
            }

            if parseListItem(line) != nil {
                var items: [MarkdownListItem] = []
                var lastIndent = 0
                while index < lines.count {
                    let current = lines[index]
                    let currentTrimmed = current.trimmingCharacters(in: .whitespaces)
                    if currentTrimmed.isEmpty {
                        break
                    }
                    if let parsed = parseListItem(current) {
                        let level = min(parsed.leadingSpaces / 2, 4)
                        items.append(MarkdownListItem(
                            level: level,
                            marker: parsed.marker,
                            text: cleanInlineHTML(parsed.text)
                        ))
                        lastIndent = parsed.leadingSpaces
                        index += 1
                        continue
                    }

                    let currentIndent = leadingSpaceCount(current)
                    if !items.isEmpty,
                       currentIndent > lastIndent,
                       parseFenceHeader(currentTrimmed) == nil,
                       parseHeading(currentTrimmed) == nil,
                       !isBlockquoteLine(currentTrimmed),
                       !isHorizontalRule(currentTrimmed),
                       !isDetailsOpenLine(currentTrimmed) {
                        let last = items.removeLast()
                        let merged = [last.text, cleanInlineHTML(currentTrimmed)]
                            .filter { !$0.isEmpty }
                            .joined(separator: " ")
                        items.append(MarkdownListItem(level: last.level, marker: last.marker, text: merged))
                        index += 1
                        continue
                    }

                    break
                }
                if !items.isEmpty {
                    blocks.append(.list(items))
                }
                continue
            }

            if let images = parseStandaloneImageLine(trimmed) {
                blocks.append(.imageRow(images))
                index += 1
                continue
            }

            var paragraphLines: [String] = []
            while index < lines.count {
                let pLine = lines[index]
                let pTrimmed = pLine.trimmingCharacters(in: .whitespaces)
                if pTrimmed.isEmpty
                    || parseFenceHeader(pTrimmed) != nil
                    || isDetailsOpenLine(pTrimmed)
                    || parseHeading(pTrimmed) != nil
                    || isHorizontalRule(pTrimmed)
                    || isBlockquoteLine(pTrimmed)
                    || parseListItem(pLine) != nil
                    || parseStandaloneImageLine(pTrimmed) != nil {
                    break
                }
                if index + 1 < lines.count,
                   pLine.contains("|"),
                   parseTableSeparator(lines[index + 1]) != nil {
                    break
                }
                paragraphLines.append(pTrimmed)
                index += 1
            }

            let cleanedParagraph = cleanInlineHTML(paragraphLines.joined(separator: " "))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanedParagraph.isEmpty {
                blocks.append(.paragraph(cleanedParagraph))
            }
        }

        return blocks
    }

    // MARK: - Block helpers

    private static func stripHTMLCommentsOutsideFences(_ input: String) -> String {
        let lines = input.components(separatedBy: "\n")
        var output: [String] = []
        var fence: (marker: Character, length: Int)?
        var inComment = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let activeFence = fence {
                output.append(line)
                if isClosingFence(trimmed, marker: activeFence.marker, length: activeFence.length) {
                    fence = nil
                }
                continue
            }
            if !inComment, let opened = parseFenceHeader(trimmed) {
                fence = (opened.marker, opened.length)
                output.append(line)
                continue
            }

            var current = line
            var rebuilt = ""
            while !current.isEmpty {
                if inComment {
                    if let endRange = current.range(of: "-->") {
                        inComment = false
                        current = String(current[endRange.upperBound...])
                    } else {
                        current = ""
                    }
                } else if let startRange = current.range(of: "<!--") {
                    rebuilt += String(current[..<startRange.lowerBound])
                    let remainder = String(current[startRange.upperBound...])
                    if let endRange = remainder.range(of: "-->") {
                        current = String(remainder[endRange.upperBound...])
                    } else {
                        inComment = true
                        current = ""
                    }
                } else {
                    rebuilt += current
                    current = ""
                }
            }
            output.append(rebuilt)
        }

        return output.joined(separator: "\n")
    }

    private static func parseFenceHeader(_ trimmed: String) -> (marker: Character, length: Int, language: String?)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var count = 0
        for ch in trimmed {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        let rest = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        if first == "`" && rest.contains("`") { return nil }
        let lang = rest.isEmpty ? nil : String(rest.split(separator: " ").first ?? "")
        return (first, count, lang)
    }

    private static func isClosingFence(_ trimmed: String, marker: Character, length: Int) -> Bool {
        guard let first = trimmed.first, first == marker else { return false }
        var count = 0
        for ch in trimmed {
            if ch == marker { count += 1 } else { return false }
        }
        return count >= length
    }

    private static func isDetailsOpenLine(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        return lower.hasPrefix("<details>") || lower.hasPrefix("<details ")
    }

    private static func parseDetailsBlock(lines: [String], startIndex: Int, depth: Int) -> (MarkdownBlock, Int) {
        var collected: [String] = []
        var depth = 0
        var index = startIndex

        while index < lines.count {
            let line = lines[index]
            let lower = line.lowercased()
            if lower.contains("<details") {
                depth += 1
            }
            collected.append(line)
            if lower.contains("</details>") {
                depth -= 1
                index += 1
                if depth <= 0 {
                    break
                }
                continue
            }
            index += 1
        }

        let joined = collected.joined(separator: "\n")
        var body = joined
        if let openRange = body.range(of: "<details[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            body.removeSubrange(openRange)
        }
        if let closeRange = body.range(of: "</details>", options: [.backwards, .caseInsensitive]) {
            body.removeSubrange(closeRange)
        }

        var summary = "Details"
        if let sumRange = body.range(
            of: #"<summary[^>]*>([\s\S]*?)</summary>"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            let fullMatch = String(body[sumRange])
            let stripped = fullMatch
                .replacingOccurrences(of: #"</?summary[^>]*>"#, with: "", options: [.regularExpression, .caseInsensitive])
            let cleaned = cleanInlineHTML(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                summary = cleaned
            }
            body.removeSubrange(sumRange)
        }

        let innerLines = body.components(separatedBy: "\n")
        let innerBlocks: [MarkdownBlock]
        if depth >= maxDetailsDepth {
            let plainText = cleanInlineHTML(innerLines.joined(separator: " "))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            innerBlocks = plainText.isEmpty ? [] : [.paragraph(plainText)]
        } else {
            innerBlocks = parseLines(innerLines, depth: depth + 1)
        }
        return (.details(summary: summary, blocks: innerBlocks), index)
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        if let range = trimmed.range(of: #"^#{1,6}\s+(.+)$"#, options: .regularExpression) {
            let matched = String(trimmed[range])
            let hashes = matched.prefix { $0 == "#" }
            var title = String(matched.dropFirst(hashes.count)).trimmingCharacters(in: .whitespaces)
            while title.hasSuffix("#") {
                let candidate = title.dropLast()
                if candidate.last == " " || candidate.isEmpty {
                    title = String(candidate).trimmingCharacters(in: .whitespaces)
                } else {
                    break
                }
            }
            guard !title.isEmpty else { return nil }
            return (min(max(hashes.count, 1), 6), title)
        }

        if let openMatch = trimmed.range(of: #"^<h([1-6])(?:\s+[^>]*)?>"#, options: [.regularExpression, .caseInsensitive]),
           let closeMatch = trimmed.range(of: #"</h[1-6]>$"#, options: [.regularExpression, .caseInsensitive]),
           openMatch.upperBound <= closeMatch.lowerBound {
            let levelChar = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)]
            let level = Int(String(levelChar)) ?? 1
            let inner = String(trimmed[openMatch.upperBound..<closeMatch.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            guard !inner.isEmpty else { return nil }
            return (level, inner)
        }

        return nil
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        if lower == "<hr>" || lower == "<hr/>" || lower == "<hr />" {
            return true
        }
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first,
              first == "-" || first == "*" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private static func isBlockquoteLine(_ trimmed: String) -> Bool {
        trimmed.hasPrefix(">")
    }

    private static func parseTableSeparator(_ line: String) -> [MarkdownTableAlignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") || trimmed.contains("-") else { return nil }
        guard trimmed.contains("|") else { return nil }
        let rawCells = splitTableCells(trimmed)
        guard !rawCells.isEmpty else { return nil }

        var alignments: [MarkdownTableAlignment] = []
        for cell in rawCells {
            let c = cell.trimmingCharacters(in: .whitespaces)
            guard c.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil else {
                return nil
            }
            if c.hasPrefix(":") && c.hasSuffix(":") {
                alignments.append(.center)
            } else if c.hasSuffix(":") {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func splitTableCells(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") {
            trimmed.removeFirst()
        }
        if trimmed.hasSuffix("|") && !trimmed.hasSuffix("\\|") {
            trimmed.removeLast()
        }

        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in trimmed {
            if escaped {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped {
            current.append("\\")
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func padRow(_ cells: [String], to count: Int) -> [String] {
        if cells.count >= count {
            return Array(cells.prefix(count))
        }
        return cells + Array(repeating: "", count: count - cells.count)
    }

    private static func leadingSpaceCount(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 }
            else if ch == "\t" { count += 2 }
            else { break }
        }
        return count
    }

    private static func parseListItem(_ line: String) -> (leadingSpaces: Int, marker: MarkdownListItem.Marker, text: String)? {
        let indent = leadingSpaceCount(line)
        let afterIndent = String(line.drop { $0 == " " || $0 == "\t" })

        if let taskRange = afterIndent.range(of: #"^[-*+]\s+\[([ xX])\]\s+(.*)$"#, options: .regularExpression) {
            let matched = String(afterIndent[taskRange])
            let checked = matched.contains("[x]") || matched.contains("[X]")
            if let closeBracket = matched.firstIndex(of: "]") {
                let rest = String(matched[matched.index(after: closeBracket)...])
                    .trimmingCharacters(in: .whitespaces)
                return (indent, .task(checked: checked), rest)
            }
        }

        if afterIndent.hasPrefix("- ") || afterIndent.hasPrefix("* ") || afterIndent.hasPrefix("+ ") {
            let text = String(afterIndent.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            return (indent, .bullet, text)
        }

        if let ordRange = afterIndent.range(of: #"^(\d+)[.)]\s+"#, options: .regularExpression) {
            let prefix = String(afterIndent[ordRange])
            let digits = prefix.prefix { $0.isNumber }
            let number = Int(digits) ?? 1
            let text = String(afterIndent[ordRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            return (indent, .ordered(number), text)
        }

        return nil
    }

    // MARK: - Image and inline HTML helpers

    private static func isAllowedHTTPURL(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    private static func parseStandaloneImageLine(_ trimmed: String) -> [MarkdownImage]? {
        var remainder = trimmed
        remainder = remainder
            .replacingOccurrences(of: #"</?(?:p|div|center|span)\b[^>]*>"#, with: " ", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)

        guard !remainder.isEmpty else { return nil }

        var images: [MarkdownImage] = []

        while !remainder.isEmpty {
            remainder = remainder.trimmingCharacters(in: .whitespaces)
            if remainder.isEmpty { break }

            // Linked Markdown image: [![alt](imgURL)](linkURL)
            if remainder.hasPrefix("[!["),
               let parsed = consumeLinkedMarkdownImage(remainder) {
                if let img = parsed.image {
                    images.append(img)
                }
                remainder = parsed.rest
                continue
            }

            // Plain Markdown image: ![alt](imgURL)
            if remainder.hasPrefix("!["),
               let parsed = consumeMarkdownImage(remainder) {
                if let img = parsed.image {
                    images.append(img)
                }
                remainder = parsed.rest
                continue
            }

            // Linked HTML image: <a href="..."><img ...></a>
            if remainder.lowercased().hasPrefix("<a "),
               let parsed = consumeLinkedHTMLImage(remainder) {
                if let img = parsed.image {
                    images.append(img)
                }
                remainder = parsed.rest
                continue
            }

            // Plain HTML image: <img ...>
            if remainder.lowercased().hasPrefix("<img"),
               let parsed = consumeHTMLImage(remainder, linkURL: nil) {
                if let img = parsed.image {
                    images.append(img)
                }
                remainder = parsed.rest
                continue
            }

            return nil
        }

        return images.isEmpty ? nil : images
    }

    private static func consumeParenthesizedContent(
        in input: String,
        from start: String.Index
    ) -> (content: String, afterClose: String.Index)? {
        var depth = 1
        var cursor = start
        while cursor < input.endIndex {
            let ch = input[cursor]
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    let content = String(input[start..<cursor])
                    return (content, input.index(after: cursor))
                }
            }
            cursor = input.index(after: cursor)
        }
        return nil
    }

    private static func consumeMarkdownImage(_ input: String) -> (image: MarkdownImage?, rest: String)? {
        guard input.hasPrefix("![") else { return nil }
        guard let closeBracket = input.range(of: "](") else { return nil }
        let alt = String(input[input.index(input.startIndex, offsetBy: 2)..<closeBracket.lowerBound])
        guard let paren = consumeParenthesizedContent(in: input, from: closeBracket.upperBound) else {
            return nil
        }
        let rawURL = paren.content
            .trimmingCharacters(in: .whitespaces)
            .split(separator: " ")
            .first
            .map(String.init) ?? ""
        let rest = String(input[paren.afterClose...])
        let image = isAllowedHTTPURL(URL(string: rawURL)).map { MarkdownImage(url: $0, alt: alt, linkURL: nil) }
        return (image, rest)
    }

    private static func consumeLinkedMarkdownImage(_ input: String) -> (image: MarkdownImage?, rest: String)? {
        guard input.hasPrefix("[") else { return nil }
        let innerStart = input.index(after: input.startIndex)
        guard let inner = consumeMarkdownImage(String(input[innerStart...])) else { return nil }
        let trimmedRest = inner.rest
        guard trimmedRest.hasPrefix("](") else { return nil }
        let linkStart = trimmedRest.index(trimmedRest.startIndex, offsetBy: 2)
        guard let paren = consumeParenthesizedContent(in: trimmedRest, from: linkStart) else {
            return nil
        }
        let rawLink = paren.content.trimmingCharacters(in: .whitespaces)
        let linkURL = isAllowedHTTPURL(URL(string: rawLink))
        let rest = String(trimmedRest[paren.afterClose...])
        let image = inner.image.map { MarkdownImage(url: $0.url, alt: $0.alt, linkURL: linkURL) }
        return (image, rest)
    }

    private static func consumeHTMLImage(_ input: String, linkURL: URL?) -> (image: MarkdownImage?, rest: String)? {
        guard let closeTag = input.firstIndex(of: ">") else { return nil }
        let tag = String(input[...closeTag])
        let rest = String(input[input.index(after: closeTag)...])
        guard let src = extractHTMLAttribute("src", from: tag),
              let validURL = isAllowedHTTPURL(URL(string: src)) else {
            return (nil, rest)
        }
        let alt = extractHTMLAttribute("alt", from: tag) ?? ""
        return (MarkdownImage(url: validURL, alt: alt, linkURL: linkURL), rest)
    }

    private static func consumeLinkedHTMLImage(_ input: String) -> (image: MarkdownImage?, rest: String)? {
        guard let closeAnchorRange = input.range(of: "</a>", options: .caseInsensitive) else { return nil }
        let fullAnchor = String(input[..<closeAnchorRange.upperBound])
        let rest = String(input[closeAnchorRange.upperBound...])
        guard let openEnd = fullAnchor.firstIndex(of: ">") else { return nil }
        let openTag = String(fullAnchor[...openEnd])
        let inner = String(fullAnchor[fullAnchor.index(after: openEnd)..<closeAnchorRange.lowerBound])
            .trimmingCharacters(in: .whitespaces)
        guard inner.lowercased().hasPrefix("<img") else { return nil }
        let linkURL = extractHTMLAttribute("href", from: openTag).flatMap { isAllowedHTTPURL(URL(string: $0)) }
        guard let imgParsed = consumeHTMLImage(inner, linkURL: linkURL) else { return nil }
        guard imgParsed.rest.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return (imgParsed.image, rest)
    }

    private static let anchorRegex = try? NSRegularExpression(pattern: #"(?is)<a\b([^>]*)>([\s\S]*?)</a>"#)
    private static let srcAttrRegex = makeAttributeRegex("src")
    private static let hrefAttrRegex = makeAttributeRegex("href")
    private static let altAttrRegex = makeAttributeRegex("alt")

    private static func makeAttributeRegex(_ name: String) -> NSRegularExpression? {
        let pattern = #"(?i)\b"# + NSRegularExpression.escapedPattern(for: name) + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        return try? NSRegularExpression(pattern: pattern)
    }

    private static func extractHTMLAttribute(_ name: String, from tag: String) -> String? {
        let regex: NSRegularExpression?
        switch name.lowercased() {
        case "src": regex = srcAttrRegex
        case "href": regex = hrefAttrRegex
        case "alt": regex = altAttrRegex
        default: regex = makeAttributeRegex(name)
        }
        guard let regex,
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else {
            return nil
        }
        for idx in 1...3 {
            let range = match.range(at: idx)
            if range.location != NSNotFound, let swiftRange = Range(range, in: tag) {
                return String(tag[swiftRange])
            }
        }
        return nil
    }

    static func cleanInlineHTML(_ raw: String) -> String {
        var result = raw
        result = result.replacingOccurrences(
            of: #"<br\s*/?>"#,
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
        result = result.replacingOccurrences(
            of: #"</?(?:p|div|center|span)\b[^>]*>"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        result = replaceHTMLAnchors(in: result)
        result = result.replacingOccurrences(
            of: #"</?(?:strong|b)>"#,
            with: "**",
            options: [.regularExpression, .caseInsensitive]
        )
        result = result.replacingOccurrences(
            of: #"</?(?:em|i)>"#,
            with: "*",
            options: [.regularExpression, .caseInsensitive]
        )
        result = result.replacingOccurrences(
            of: #"</?code>"#,
            with: "`",
            options: [.regularExpression, .caseInsensitive]
        )
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func replaceHTMLAnchors(in input: String) -> String {
        guard let regex = anchorRegex else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }

        var output = input
        for match in matches.reversed() {
            guard let fullRange = Range(match.range, in: output),
                  let attrsRange = Range(match.range(at: 1), in: output),
                  let labelRange = Range(match.range(at: 2), in: output) else {
                continue
            }
            let attrs = String(output[attrsRange])
            let label = String(output[labelRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let href = extractHTMLAttribute("href", from: attrs),
               let validURL = isAllowedHTTPURL(URL(string: href)) {
                let replacement = label.isEmpty ? validURL.absoluteString : "[\(label)](\(validURL.absoluteString))"
                output.replaceSubrange(fullRange, with: replacement)
            } else {
                output.replaceSubrange(fullRange, with: label)
            }
        }
        return output
    }
}

@MainActor
final class MarkdownRenderCache {
    static let shared = MarkdownRenderCache()

    private final class BlocksBox: NSObject {
        let blocks: [MarkdownBlock]
        init(_ blocks: [MarkdownBlock]) {
            self.blocks = blocks
        }
    }

    private final class InlineBox: NSObject {
        let attributed: AttributedString
        init(_ attributed: AttributedString) {
            self.attributed = attributed
        }
    }

    private let blocksCache: NSCache<NSString, BlocksBox> = {
        let cache = NSCache<NSString, BlocksBox>()
        cache.countLimit = 120
        return cache
    }()

    private let inlineCache: NSCache<NSString, InlineBox> = {
        let cache = NSCache<NSString, InlineBox>()
        cache.countLimit = 800
        return cache
    }()

    func blocks(for markdown: String) -> [MarkdownBlock] {
        let key = markdown as NSString
        if let hit = blocksCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = MarkdownParser.parse(markdown)
        blocksCache.setObject(BlocksBox(parsed), forKey: key)
        return parsed
    }

    func inlineAttributed(for raw: String) -> AttributedString? {
        let key = raw as NSString
        if let hit = inlineCache.object(forKey: key) {
            return hit.attributed
        }
        guard let attributed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return nil
        }
        inlineCache.setObject(InlineBox(attributed), forKey: key)
        return attributed
    }

    func removeAll() {
        blocksCache.removeAllObjects()
        inlineCache.removeAllObjects()
    }
}

struct MarkdownDocumentView: View, Equatable {
    let markdown: String

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markdown == rhs.markdown
    }

    private var blocks: [MarkdownBlock] {
        MarkdownRenderCache.shared.blocks(for: markdown)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case let .heading(level, text):
            VStack(alignment: .leading, spacing: 6) {
                inlineMarkdownText(text)
                    .font(headingFont(level: level))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)

                if level <= 2 {
                    Rectangle()
                        .fill(TartarusTheme.hairline)
                        .frame(height: 1)
                }
            }
            .padding(.top, level == 1 ? 6 : (level == 2 ? 4 : (level == 3 ? 2 : 0)))

        case let .paragraph(text):
            inlineMarkdownText(text)
                .font(.body)
                .lineSpacing(4)
                .tint(TartarusTheme.accent)
                .textSelection(.enabled)

        case let .codeBlock(language, code):
            VStack(alignment: .leading, spacing: 8) {
                if let language, !language.isEmpty {
                    Text(language)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                }

                ScrollView(.horizontal, showsIndicators: true) {
                    Text(code)
                        .font(.system(size: 12).monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(TartarusTheme.controlFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(TartarusTheme.hairline, lineWidth: 1)
            )

        case let .blockquote(text):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(TartarusTheme.accent.opacity(0.55))
                    .frame(width: 3)

                inlineMarkdownText(text)
                    .font(.body)
                    .lineSpacing(3)
                    .foregroundStyle(.secondary)
                    .tint(TartarusTheme.accent)
                    .textSelection(.enabled)
            }

        case let .list(items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        listMarkerView(item.marker)
                        inlineMarkdownText(item.text)
                            .font(.body)
                            .lineSpacing(3)
                            .tint(TartarusTheme.accent)
                            .textSelection(.enabled)
                    }
                    .padding(.leading, CGFloat(item.level) * 16)
                }
            }

        case let .table(headers, alignments, rows):
            tableView(headers: headers, alignments: alignments, rows: rows)

        case let .imageRow(images):
            imageRowView(images)

        case .horizontalRule:
            Rectangle()
                .fill(TartarusTheme.hairline)
                .frame(height: 1)
                .padding(.vertical, 4)

        case let .details(summary, innerBlocks):
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(innerBlocks.enumerated()), id: \.offset) { _, inner in
                        AnyView(blockView(inner))
                    }
                }
                .padding(.top, 8)
            } label: {
                inlineMarkdownText(summary)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .tint(TartarusTheme.accent)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(TartarusTheme.controlFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(TartarusTheme.hairline, lineWidth: 1)
            )
        }
    }

    private func headingFont(level: Int) -> Font {
        switch level {
        case 1: return .title2.weight(.semibold)
        case 2: return .title3.weight(.semibold)
        case 3: return .headline.weight(.semibold)
        default: return .subheadline.weight(.semibold)
        }
    }

    @ViewBuilder
    private func listMarkerView(_ marker: MarkdownListItem.Marker) -> some View {
        switch marker {
        case .bullet:
            Text("•")
                .foregroundStyle(.secondary)
                .frame(width: 12, alignment: .center)
        case let .ordered(number):
            Text("\(number).")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        case let .task(checked):
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.caption)
                .foregroundStyle(checked ? TartarusTheme.accent : .secondary)
        }
    }

    private func tableView(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]]
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { colIndex, header in
                        let align = colIndex < alignments.count ? alignments[colIndex] : .leading
                        inlineMarkdownText(header)
                            .font(.callout.weight(.medium))
                            .multilineTextAlignment(textAlignment(align))
                            .frame(minWidth: 96, maxWidth: .infinity, alignment: frameAlignment(align))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }
                }
                .background(TartarusTheme.controlFill)

                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Rectangle()
                        .fill(TartarusTheme.hairline)
                        .frame(height: 1)
                        .gridCellUnsizedAxes(.horizontal)

                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { colIndex, cell in
                            let align = colIndex < alignments.count ? alignments[colIndex] : .leading
                            inlineMarkdownText(cell)
                                .font(.callout)
                                .multilineTextAlignment(textAlignment(align))
                                .tint(TartarusTheme.accent)
                                .textSelection(.enabled)
                                .frame(minWidth: 96, maxWidth: .infinity, alignment: frameAlignment(align))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(TartarusTheme.hairline, lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private func imageRowView(_ images: [MarkdownImage]) -> some View {
        if images.count == 1, let image = images.first {
            let content = CachedAsyncImage(url: image.url) { rendered in
                rendered
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 360, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(TartarusTheme.hairline, lineWidth: 1)
                    )
            } placeholder: {
                RoundedRectangle(cornerRadius: 8)
                    .fill(TartarusTheme.controlFill)
                    .frame(width: 240, height: 120)
            } failure: {
                if !image.alt.isEmpty {
                    Text(image.alt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let linkURL = image.linkURL {
                Link(destination: linkURL) { content }
            } else {
                content
            }
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                        let isBadge = image.url.host?.contains("shields.io") == true
                            || image.url.absoluteString.lowercased().contains("badge")
                        let thumb = CachedAsyncImage(url: image.url) { rendered in
                            rendered
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxHeight: isBadge ? 28 : 220)
                                .clipShape(RoundedRectangle(cornerRadius: isBadge ? 4 : 8))
                        } placeholder: {
                            EmptyView()
                        } failure: {
                            if !image.alt.isEmpty {
                                Text(image.alt)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let linkURL = image.linkURL {
                            Link(destination: linkURL) { thumb }
                        } else {
                            thumb
                        }
                    }
                }
            }
        }
    }

    private func inlineMarkdownText(_ raw: String) -> Text {
        if let attributed = MarkdownRenderCache.shared.inlineAttributed(for: raw) {
            return Text(attributed)
        }
        return Text(raw)
    }

    private func frameAlignment(_ alignment: MarkdownTableAlignment) -> Alignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private func textAlignment(_ alignment: MarkdownTableAlignment) -> TextAlignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}
