// Code in color, for the file previews: highlight.js (iOS/Highlight, BSD-3-Clause), run in JavaScriptCore on this
// iPhone, off the main thread. Nothing is sent anywhere. highlight.js answers with its HTML (spans with a class for
// each kind of word); that is read here into lines of colored pieces, drawn in GitHub's light or dark colors, as the
// phone is set.

import Foundation
import JavaScriptCore
import SwiftUI

/// What kind of word a piece of code is, as GitHub's themes color it.
nonisolated enum CodeScope: UInt8, Sendable {
    case keyword, title, constant, string, builtIn, comment, tag, plain, section, bullet, emphasis, strong, addition, deletion

    /// The scope of highlight.js's class, such as "hljs-title function_"; nil for the classes GitHub leaves uncolored.
    init?(classes: Substring) {
        let names = classes.split(separator: " ")
        guard let first = names.first, first.hasPrefix("hljs-") else { return nil }
        switch first.dropFirst(5) {
        case "keyword", "doctag", "template-tag", "template-variable", "type": self = .keyword
        case "variable": self = names.contains("language_") ? .keyword : .constant
        case "title": self = .title
        case "attr", "attribute", "literal", "meta", "number", "operator", "selector-attr", "selector-class", "selector-id": self = .constant
        case "regexp", "string": self = .string
        case "built_in", "symbol": self = .builtIn
        case "comment", "code", "formula": self = .comment
        case "name", "quote", "selector-tag", "selector-pseudo": self = .tag
        case "subst": self = .plain
        case "section": self = .section
        case "bullet": self = .bullet
        case "emphasis": self = .emphasis
        case "strong": self = .strong
        case "addition": self = .addition
        case "deletion": self = .deletion
        default: return nil
        }
    }

    /// GitHub's color for it (highlight.js's github.css and github-dark.css).
    func color(dark: Bool) -> Color {
        switch self {
        case .keyword: Color(hex: dark ? 0xff7b72 : 0xd73a49)
        case .title: Color(hex: dark ? 0xd2a8ff : 0x6f42c1)
        case .constant: Color(hex: dark ? 0x79c0ff : 0x005cc5)
        case .string: Color(hex: dark ? 0xa5d6ff : 0x032f62)
        case .builtIn: Color(hex: dark ? 0xffa657 : 0xe36209)
        case .comment: Color(hex: dark ? 0x8b949e : 0x6a737d)
        case .tag: Color(hex: dark ? 0x7ee787 : 0x22863a)
        case .plain, .emphasis, .strong: CodeColors.text(dark: dark)
        case .section: Color(hex: dark ? 0x1f6feb : 0x005cc5)
        case .bullet: Color(hex: dark ? 0xf2cc60 : 0x735c0f)
        case .addition: Color(hex: dark ? 0xaff5b4 : 0x22863a)
        case .deletion: Color(hex: dark ? 0xffdcd7 : 0xb31d28)
        }
    }

    func background(dark: Bool) -> Color? {
        switch self {
        case .addition: Color(hex: dark ? 0x033a16 : 0xf0fff4)
        case .deletion: Color(hex: dark ? 0x67060c : 0xffeef0)
        default: nil
        }
    }
}

/// The page's own colors, GitHub's: the dark one is Terminal's background too.
nonisolated enum CodeColors {
    static func text(dark: Bool) -> Color { Color(hex: dark ? 0xc9d1d9 : 0x24292e) }
    static func background(dark: Bool) -> Color { Color(hex: dark ? 0x0d1117 : 0xffffff) }
    static func number(dark: Bool) -> Color { Color(hex: dark ? 0x6e7681 : 0x8c959f) }
    static func match(dark: Bool) -> Color { dark ? Color(hex: 0xbb8009).opacity(0.4) : Color(hex: 0xfff8c5) }
    static func current(dark: Bool) -> Color { dark ? Color(hex: 0xd29922).opacity(0.85) : Color(hex: 0xffd33d) }
}

extension Color {
    nonisolated init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
}

/// A run of a line in one color.
nonisolated struct CodeSegment: Sendable, Equatable {
    var text: String
    var scope: CodeScope? = nil
}

/// A line as shown: its number in the file (nil for the rest of a very long line, shown as more rows), its pieces, and
/// its text, which find looks through.
nonisolated struct CodeLine: Sendable, Identifiable {
    var id: Int
    var number: Int?
    var segments: [CodeSegment]
    var plain: String
}

/// Which language a file is in, by its name, else its first line ("#!/bin/zsh"): highlight.js's name for it, and the
/// name to show. Nil for plain text, which gets no colors.
nonisolated enum CodeLanguage {
    struct Pick: Sendable, Equatable {
        var id: String          // highlight.js's name or alias
        var shown: String?      // the name to show, where highlight.js's own reads oddly ("HTML, XML")
    }

    static func pick(name: String, firstLine: String) -> Pick? {
        let lower = name.lowercased()
        if let id = names[lower] { return Pick(id: id, shown: shownNames[id]) }
        let ext = (lower as NSString).pathExtension
        if let shown = configs[ext] { return Pick(id: "ini", shown: shown) }
        if ext == "plist" { return Pick(id: "xml", shown: "Property List") }
        if ["html", "htm", "xhtml"].contains(ext) { return Pick(id: "xml", shown: "HTML") }
        if ext == "svg" { return Pick(id: "xml", shown: "SVG") }
        if let id = extensions[ext] { return Pick(id: id, shown: shownNames[id]) }
        if !ext.isEmpty, !plain.contains(ext) { return Pick(id: ext, shown: shownNames[ext]) }
        // No extension, or one that says nothing (a .txt, a log): the first line may.
        if let id = shebang(firstLine) { return Pick(id: id, shown: shownNames[id]) }
        if firstLine.hasPrefix("<?xml") { return Pick(id: "xml", shown: "XML") }
        return nil
    }

    /// Whole names that say what a file is.
    private static let names: [String: String] = [
        "makefile": "makefile", "gnumakefile": "makefile", "dockerfile": "dockerfile", "containerfile": "dockerfile",
        "gemfile": "ruby", "rakefile": "ruby", "podfile": "ruby", "fastfile": "ruby", "brewfile": "ruby", "vagrantfile": "ruby",
        "cmakelists.txt": "cmake", "jenkinsfile": "groovy", "package.resolved": "json",
        ".zshrc": "bash", ".zprofile": "bash", ".zshenv": "bash", ".zlogin": "bash", ".bashrc": "bash", ".bash_profile": "bash",
        ".profile": "bash", ".env": "bash", ".vimrc": "vim", ".gitconfig": "ini", ".editorconfig": "ini", ".npmrc": "ini",
        "nginx.conf": "nginx", "httpd.conf": "apache", ".htaccess": "apache",
    ]

    /// Extensions highlight.js does not know as aliases.
    private static let extensions: [String: String] = [
        "m": "objectivec", "jl": "julia", "zsh": "bash", "command": "bash", "env": "bash", "vue": "xml", "xib": "xml",
        "storyboard": "xml", "entitlements": "xml", "csproj": "xml", "jsonl": "json", "geojson": "json", "resolved": "json",
        "webmanifest": "json", "xcconfig": "ini", "md": "markdown", "mdx": "markdown", "markdown": "markdown", "mkd": "markdown",
        "pyi": "python", "bats": "bash", "yml": "yaml", "sh": "bash", "js": "javascript", "ts": "typescript", "py": "python",
    ]

    /// Config files in INI's shape: systemd units and the like, named as they are.
    private static let configs: [String: String] = [
        "service": "systemd unit", "timer": "systemd unit", "socket": "systemd unit", "mount": "systemd unit",
        "target": "systemd unit", "path": "systemd unit", "conf": "Config", "cfg": "Config", "ini": "INI",
        "desktop": "Config", "toml": "TOML",
    ]

    /// Extensions of plain text, where the first line still gets a look.
    private static let plain: Set<String> = ["txt", "text", "log", "out", "err", "csv", "tsv", "list", "lst"]

    private static let shownNames: [String: String] = [
        "xml": "XML", "ini": "INI", "php": "PHP", "properties": "Properties", "dos": "Batch", "bat": "Batch", "cmd": "Batch",
    ]

    /// The language of a script's #! line: "#!/bin/zsh", "#!/usr/bin/env python3".
    static func shebang(_ line: String) -> String? {
        guard line.hasPrefix("#!") else { return nil }
        let words = line.dropFirst(2).split(separator: " ").map(String.init)
        guard var program = words.first.map({ ($0 as NSString).lastPathComponent }) else { return nil }
        if program == "env" { program = words.dropFirst().first { !$0.hasPrefix("-") }.map { ($0 as NSString).lastPathComponent } ?? "" }
        let base = program.prefix { !$0.isNumber && $0 != "." }
        switch base {
        case "sh", "bash", "zsh", "ksh", "dash", "fish": return "bash"
        case "python", "pypy": return "python"
        case "node", "deno", "bun": return "javascript"
        case "ruby": return "ruby"
        case "perl": return "perl"
        case "php": return "php"
        case "swift": return "swift"
        case "osascript": return "applescript"
        case "awk", "gawk": return "awk"
        case "lua": return "lua"
        case "Rscript": return "r"
        case "tclsh", "wish": return "tcl"
        default: return nil
        }
    }
}

/// highlight.js in a JavaScript context of its own, loaded once, used by one task at a time.
actor Highlighter {
    nonisolated static let shared = Highlighter()

    /// Files over this are shown without colors: coloring a megabyte takes highlight.js a second or two on a phone.
    nonisolated static let limit = 1 << 20

    private var context: JSContext?
    private var highlight: JSValue?
    private var language: JSValue?

    private func load() -> Bool {
        if highlight != nil { return true }
        guard let context = JSContext(), let core = Bundle.main.url(forResource: "highlight.min", withExtension: "js"),
              let script = try? String(contentsOf: core, encoding: .utf8) else { return false }
        context.evaluateScript(script)
        // The languages beyond highlight.js's common ones, each of which registers itself.
        for url in Bundle.main.urls(forResourcesWithExtension: "js", subdirectory: nil) ?? []
        where url.lastPathComponent != core.lastPathComponent && url.lastPathComponent.hasSuffix(".min.js") {
            if let script = try? String(contentsOf: url, encoding: .utf8) { context.evaluateScript(script) }
        }
        context.evaluateScript("""
            function fleetHighlight(code, language) {
                try { return hljs.highlight(code, { language: language, ignoreIllegals: true }).value } catch (e) { return null }
            }
            function fleetLanguage(name) { var l = hljs.getLanguage(name); return l ? l.name : null }
            """)
        self.context = context
        highlight = context.objectForKeyedSubscript("fleetHighlight")
        language = context.objectForKeyedSubscript("fleetLanguage")
        return highlight != nil
    }

    /// The name highlight.js gives a language, or nil where it has none by that name.
    func name(of id: String) -> String? {
        guard load(), let value = language?.call(withArguments: [id]), value.isString else { return nil }
        return value.toString()
    }

    /// `text` in `language` as lines of colored pieces, or nil where highlight.js does not know the language.
    func lines(_ text: String, language id: String) -> [[CodeSegment]]? {
        guard load(), let value = highlight?.call(withArguments: [text, id]), value.isString, let html = value.toString() else { return nil }
        return Self.parse(html)
    }

    /// highlight.js's HTML read into lines: text with its innermost colored class, the spans' nesting kept on a stack,
    /// so a piece in an uncolored span takes its parent's color, as CSS would.
    nonisolated static func parse(_ html: String) -> [[CodeSegment]] {
        var lines: [[CodeSegment]] = [[]]
        var stack: [CodeScope?] = []
        var text: [UInt8] = []
        var scope: CodeScope? { stack.last { $0 != nil } ?? nil }
        func flush() {
            guard !text.isEmpty else { return }
            let piece = String(decoding: text, as: UTF8.self)
            let current = scope
            var first = true
            for part in piece.split(separator: "\n", omittingEmptySubsequences: false) {
                if !first { lines.append([]) }
                first = false
                if !part.isEmpty { lines[lines.count - 1].append(CodeSegment(text: String(part), scope: current)) }
            }
            text.removeAll(keepingCapacity: true)
        }
        let bytes = Array(html.utf8)
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if byte == UInt8(ascii: "<") {
                flush()
                if i + 1 < bytes.count && bytes[i + 1] == UInt8(ascii: "/") {
                    _ = stack.popLast()
                } else if let open = Self.classes(bytes, from: i) {
                    stack.append(CodeScope(classes: open))
                } else {
                    stack.append(nil)
                }
                while i < bytes.count && bytes[i] != UInt8(ascii: ">") { i += 1 }
                i += 1
            } else if byte == UInt8(ascii: "&") {
                var end = i
                while end < bytes.count && bytes[end] != UInt8(ascii: ";") && end - i < 8 { end += 1 }
                switch String(decoding: bytes[i...min(end, bytes.count - 1)], as: UTF8.self) {
                case "&amp;": text.append(UInt8(ascii: "&"))
                case "&lt;": text.append(UInt8(ascii: "<"))
                case "&gt;": text.append(UInt8(ascii: ">"))
                case "&quot;": text.append(UInt8(ascii: "\""))
                case "&#x27;", "&#39;": text.append(UInt8(ascii: "'"))
                default: text.append(contentsOf: bytes[i...min(end, bytes.count - 1)])
                }
                i = end + 1
            } else {
                text.append(byte)
                i += 1
            }
        }
        flush()
        return lines
    }

    /// The class of `<span class="…">` at `start`.
    private nonisolated static func classes(_ bytes: [UInt8], from start: Int) -> Substring? {
        let marker = Array("class=\"".utf8)
        var i = start
        while i < bytes.count && bytes[i] != UInt8(ascii: ">") {
            if bytes[i...].starts(with: marker) {
                let from = i + marker.count
                var end = from
                while end < bytes.count && bytes[end] != UInt8(ascii: "\"") { end += 1 }
                return Substring(String(decoding: bytes[from..<end], as: UTF8.self))
            }
            i += 1
        }
        return nil
    }
}
