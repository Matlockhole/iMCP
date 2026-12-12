import Foundation

/// Produce both alternatives from the same quote levels. The reply never inherits
/// attributes from an editable Mail window. No original HTML enters the outgoing message.
struct MailMIME {
    struct Original {
        let messageID: String
        let references: [String]
        let author: String
        let content: String
        let isHTML: Bool
        var flowedDeleteSpace: Bool?
    }

    struct Line: Equatable {
        var depth: Int
        var text: String
    }

    static func normalized(_ string: String) -> String {
        string.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private static func lines(_ string: String) -> [String] {
        normalized(string).components(separatedBy: "\n")
    }

    private static func plainLine(_ line: String, depth: Int) throws -> Line {
        var text = line[...]
        var level = depth
        while text.first == ">" {
            level += 1
            text.removeFirst()
            if text.first == " " { text.removeFirst() }
        }
        guard level <= 32 else { throw AutomaticMailError.quote }
        return Line(depth: level, text: String(text))
    }

    /// RFC 3676: count quotes before undoing space stuffing. Never join across a
    /// signature delimiter or a change of quote depth.
    private static func flowedLines(_ input: [String], deleteSpace: Bool) throws -> [Line] {
        var result: [Line] = []
        var pending: Line?
        for line in input {
            var text = line[...]
            var depth = 1
            while text.first == ">" {
                text.removeFirst()
                depth += 1
            }
            guard depth <= 32 else { throw AutomaticMailError.quote }
            if text.first == " " { text.removeFirst() }
            let signature = text == "-- "
            if let previous = pending, previous.depth != depth || signature {
                result.append(previous)
                pending = nil
            }
            if pending == nil { pending = Line(depth: depth, text: "") }
            let soft = text.last == " " && !signature
            if soft && deleteSpace { text.removeLast() }
            pending?.text.append(contentsOf: text)
            if !soft, let fixed = pending {
                result.append(fixed)
                pending = nil
            }
        }
        if let pending { result.append(pending) }
        return result
    }

    private static func safeText(_ value: String) -> Bool {
        !value.unicodeScalars.contains {
            $0.properties.isBidiControl
                || ($0.properties.generalCategory == .control && !"\t\r\n".unicodeScalars.contains($0))
                || $0 == "\u{2028}" || $0 == "\u{2029}"
        }
    }

    /// The parser runs without external entities. Drop remote content, style, scripts and markup.
    static func originalLines(_ original: Original) throws -> [Line] {
        guard original.content.utf8.count <= 512 * 1024, safeText(original.content),
            normalized(original.content).utf8.lazy.filter({ $0 == 10 }).prefix(12_000).count < 12_000
        else { throw AutomaticMailError.quote }
        if !original.isHTML {
            let input = lines(original.content)
            if let delete = original.flowedDeleteSpace { return try flowedLines(input, deleteSpace: delete) }
            return try input.map { try plainLine($0, depth: 1) }
        }
        let source = original.content
        guard !source.localizedCaseInsensitiveContains("<!entity"),
            let doc = try? XMLDocument(
                data: Data(source.utf8),
                options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]
            ),
            let root = doc.rootElement()
        else { throw AutomaticMailError.quote }

        var collected: [Line] = []
        var pending = ""
        func flush(_ depth: Int, force: Bool = false) throws {
            if force || !pending.isEmpty {
                guard collected.count < 12_000, safeText(pending) else { throw AutomaticMailError.quote }
                // Never count an escaped greater-than sign inside a blockquote twice.
                collected.append(Line(depth: depth, text: pending))
                pending = ""
            }
        }
        func walk(_ node: XMLNode, level: Int, depth: Int) throws {
            guard level < 80, depth <= 32, collected.count <= 12_000 else { throw AutomaticMailError.quote }
            if node.kind == .text {
                let value = node.stringValue ?? ""
                if pending.isEmpty && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
                let chunks = lines(value)
                for (i, chunk) in chunks.enumerated() {
                    if i > 0 { try flush(depth, force: true) }
                    pending += chunk
                }
                return
            }
            guard node.kind == .element else { return }
            let name = node.name?.lowercased() ?? ""
            if ["script", "style", "head", "object", "iframe", "svg", "template", "noscript"].contains(name) { return }
            if let element = node as? XMLElement {
                let style =
                    element.attribute(forName: "style")?.stringValue?.lowercased().filter { !$0.isWhitespace } ?? ""
                if element.attribute(forName: "hidden") != nil || style.contains("display:none")
                    || style.contains("visibility:hidden") || style.contains("mso-hide:all")
                {
                    return
                }
                let identity = element.attribute(forName: "id")?.stringValue?.lowercased() ?? ""
                let classes = element.attribute(forName: "class")?.stringValue?.lowercased() ?? ""
                if name != "blockquote"
                    && (identity.contains("divrplyfwdmsg") || classes.contains("yahoo_quoted")
                        || (classes.contains("gmail_quote") && element.elements(forName: "blockquote").isEmpty))
                {
                    throw AutomaticMailError.quote
                }
            }
            if name == "br" { try flush(depth, force: true); return }
            let quote = name == "blockquote"
            let block = quote || ["p", "div", "tr", "li", "pre", "section", "hr"].contains(name)
            if block { try flush(depth) }
            let childDepth = depth + (quote ? 1 : 0)
            for child in node.children ?? [] { try walk(child, level: level + 1, depth: childDepth) }
            if block { try flush(childDepth) }
        }
        try walk(root, level: 0, depth: 1)
        try flush(1)
        guard collected.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw AutomaticMailError.quote }
        return collected
    }

    static func alternatives(body: String, original: Original?) throws -> (plain: String, html: String) {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !body.contains("\0"), body.utf8.count <= 128 * 1024,
            safeText(body), normalized(body).utf8.lazy.filter({ $0 == 10 }).prefix(12_000).count < 12_000
        else { throw AutomaticMailError.invalid }
        let fresh = lines(body)
        // The MCP parameter contains only the new prose. Reject supplied quotation
        // markers instead of emitting a different depth in HTML and plain text.
        guard !fresh.contains(where: { $0.drop(while: { $0.isWhitespace }).first == ">" }) else {
            throw AutomaticMailError.quote
        }
        var output = fresh.map { Line(depth: 0, text: $0) }
        if let original {
            output.append(Line(depth: 0, text: ""))
            output.append(Line(depth: 0, text: "\(try MailPolicy.address(original.author)) wrote:"))
            output += try originalLines(original)
        }
        var depth = 0
        var html = "<html><body>"
        var plain: [String] = []
        for line in output {
            if line.depth < depth { html += String(repeating: "</blockquote>", count: depth - line.depth) }
            if line.depth > depth { html += String(repeating: "<blockquote type=\"cite\">", count: line.depth - depth) }
            depth = line.depth
            let escaped = line.text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            html += "<div style=\"white-space:pre-wrap\">" + (escaped.isEmpty ? "<br>" : escaped) + "</div>"
            plain.append((depth == 0 ? "" : String(repeating: ">", count: depth) + " ") + line.text)
        }
        html += String(repeating: "</blockquote>", count: depth) + "</body></html>"
        return (plain.joined(separator: "\r\n"), html)
    }

    private static func headerID(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        guard value.contains("@"), value.utf8.count <= 900,
            value.utf8.allSatisfy({ (33 ... 126).contains($0) && $0 != 60 && $0 != 62 })
        else { throw AutomaticMailError.quote }
        return "<\(value)>"
    }

    /// Fold UTF-8 encoded words at scalar boundaries, under RFC 2047's 75-character limit.
    private static func subjectHeader(_ subject: String) throws -> String {
        guard !subject.isEmpty, subject.utf8.count <= 998,
            !subject.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
            })
        else { throw AutomaticMailError.invalid }
        var words = [Data()]
        for scalar in subject.unicodeScalars {
            let bytes = Data(String(scalar).utf8)
            if words[words.count - 1].count + bytes.count > 42 { words.append(Data()) }
            words[words.count - 1].append(bytes)
        }
        return words.map { "=?UTF-8?B?" + $0.base64EncodedString() + "?=" }.joined(separator: "\r\n ")
    }

    static func render(from: String, to: String, subject: String, body: String, original: Original?, id: UUID) throws
        -> Data
    {
        _ = try MailPolicy.address(from)
        _ = try MailPolicy.address(to)
        let boundary = "imcp-" + UUID().uuidString
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let domain = String(from.split(separator: "@")[1])
        var fields = [
            "From: \(from)", "To: \(to)", "Date: \(date.string(from: Date()))",
            "Message-ID: <\(id.uuidString)@\(domain)>", "Subject: \(try subjectHeader(subject))",
        ]
        if let original {
            let parent = try headerID(original.messageID)
            var refs = try original.references.map(headerID).filter { $0 != parent }
            if refs.count > 19 { refs = [refs[0]] + refs.suffix(18) }
            fields.append("In-Reply-To: " + parent)
            fields.append("References: " + (refs + [parent]).joined(separator: "\r\n "))
        }
        fields += ["MIME-Version: 1.0", "Content-Type: multipart/alternative; boundary=\"\(boundary)\"", ""]
        let text = try alternatives(body: body, original: original)
        for (type, part) in [("plain", text.plain), ("html", text.html)] {
            fields += [
                "--" + boundary, "Content-Type: text/\(type); charset=utf-8",
                "Content-Transfer-Encoding: base64", "",
                Data(part.utf8).base64EncodedString(options: [
                    .lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed,
                ]),
            ]
        }
        fields += ["--" + boundary + "--", ""]
        let bytes = Data(fields.joined(separator: "\r\n").utf8)
        guard bytes.count <= 4 * 1024 * 1024 else { throw AutomaticMailError.invalid }
        return bytes
    }
}
