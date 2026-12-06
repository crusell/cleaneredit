/// Languages with syntax highlighting (PLAN 3.7) and how a file's language is detected.
/// TSX is TypeScript's grammar variant for `.tsx` files; it counts as TypeScript among the 22 languages.
public enum SyntaxLanguage: String, CaseIterable, Sendable {
    case markdown, json, yaml, toml, html, xml, css, javascript, typescript, tsx, python, rust, swift, go, c, cpp
    case csharp, java, kotlin, php, ruby, shell, sql

    public var displayName: String {
        switch self {
        case .markdown: "Markdown"
        case .json: "JSON"
        case .yaml: "YAML"
        case .toml: "TOML"
        case .html: "HTML"
        case .xml: "XML"
        case .css: "CSS"
        case .javascript: "JavaScript"
        case .typescript: "TypeScript"
        case .tsx: "TypeScript (TSX)"
        case .python: "Python"
        case .rust: "Rust"
        case .swift: "Swift"
        case .go: "Go"
        case .c: "C"
        case .cpp: "C++"
        case .csharp: "C#"
        case .java: "Java"
        case .kotlin: "Kotlin"
        case .php: "PHP"
        case .ruby: "Ruby"
        case .shell: "Shell"
        case .sql: "SQL"
        }
    }

    private static let byExtension: [String: SyntaxLanguage] = {
        var m: [String: SyntaxLanguage] = [:]
        let table: [(SyntaxLanguage, [String])] = [
            (.markdown, ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn"]),
            (.json, ["json", "jsonc", "geojson", "webmanifest"]),
            (.yaml, ["yml", "yaml"]),
            (.toml, ["toml"]),
            (.html, ["html", "htm", "xhtml"]),
            (.xml, ["xml", "plist", "svg", "xsd", "xsl", "xslt", "rss", "atom", "csproj", "xib", "storyboard"]),
            (.css, ["css"]),
            (.javascript, ["js", "mjs", "cjs", "jsx"]),
            (.typescript, ["ts", "mts", "cts"]),
            (.tsx, ["tsx"]),
            (.python, ["py", "pyw", "pyi"]),
            (.rust, ["rs"]),
            (.swift, ["swift"]),
            (.go, ["go"]),
            (.c, ["c", "h"]),
            (.cpp, ["cc", "cpp", "cxx", "c++", "hpp", "hh", "hxx", "h++", "ipp", "inl"]),
            (.csharp, ["cs", "csx"]),
            (.java, ["java"]),
            (.kotlin, ["kt", "kts"]),
            (.php, ["php", "phtml"]),
            (.ruby, ["rb", "rake", "gemspec", "ru"]),
            (.shell, ["sh", "bash", "zsh", "ksh", "command"]),
            (.sql, ["sql"]),
        ]
        for (lang, exts) in table { for e in exts { m[e] = lang } }
        return m
    }()

    private static let byFileName: [String: SyntaxLanguage] = [
        "Gemfile": .ruby, "Rakefile": .ruby, "Podfile": .ruby, "Fastfile": .ruby, "Brewfile": .ruby,
        "Vagrantfile": .ruby, "Cargo.lock": .toml, ".bashrc": .shell, ".bash_profile": .shell, ".zshrc": .shell,
        ".zprofile": .shell, ".zshenv": .shell, ".profile": .shell,
    ]

    private static let byInterpreter: [String: SyntaxLanguage] = [
        "sh": .shell, "bash": .shell, "zsh": .shell, "ksh": .shell, "dash": .shell, "python": .python,
        "ruby": .ruby, "php": .php, "node": .javascript,
    ]

    /// By file name or extension, then by a `#!` line (PLAN 3.7). `fileName` is the last path component.
    public static func detect(fileName: String?, firstLine: some Collection<UInt8>) -> SyntaxLanguage? {
        if let name = fileName {
            if let l = byFileName[name] { return l }
            if let dot = name.lastIndex(of: "."), dot != name.startIndex || name.count > 1 {
                let ext = name[name.index(after: dot)...].lowercased()
                if let l = byExtension[ext] { return l }
            }
        }
        return interpreter(firstLine)
    }

    /// `#!/bin/bash`, `#!/usr/bin/env python3 -u` → the interpreter's language (version suffixes dropped).
    static func interpreter(_ line: some Collection<UInt8>) -> SyntaxLanguage? {
        guard line.starts(with: [35, 33]) else { return nil }       // "#!"
        let words = line.dropFirst(2).split(whereSeparator: { $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 })
        guard var program = words.first.map({ String(decoding: $0, as: UTF8.self) }) else { return nil }
        program = String(program.split(separator: "/").last ?? "")
        if program == "env" {
            // Skip env's options (-S, -i).
            guard let w = words.dropFirst().first(where: { $0.first != 45 }) else { return nil }
            program = String(decoding: w, as: UTF8.self)
        }
        while let last = program.last, last.isNumber || last == "." { program.removeLast() }
        return byInterpreter[program]
    }
}

/// What a highlighted byte is; the app maps each kind to a theme color. `plain` draws in the text color.
public enum HighlightKind: UInt8, CaseIterable, Sendable {
    case plain = 0
    case comment, keyword, string, stringSpecial, number, constant, builtin, function, type, property, attribute
    case tag, `operator`, punctuation, label
    // Markup (Markdown)
    case heading, emphasis, strong, link, code

    /// Kind of a highlight capture name (`@keyword.control`, `@markup.heading.1`): that of the longest dotted prefix
    /// that has one. Nil for captures that are not highlights (`@_name` predicate helpers, `@spell`, `@local`,
    /// unknown names); like tree-sitter-highlight's unrecognized names, they are ignored.
    public static func forCapture(_ name: String) -> HighlightKind? {
        if name.hasPrefix("_") { return nil }
        var n = Substring(name)
        while true {
            if let k = names[String(n)] { return k }
            guard let dot = n.lastIndex(of: ".") else { return nil }
            n = n[..<dot]
        }
    }

    /// Capture names used by the vendored upstream queries (tree-sitter, nvim-style and Helix-style names).
    private static let names: [String: HighlightKind] = [
        "comment": .comment, "keyword": .keyword, "conditional": .keyword, "repeat": .keyword, "include": .keyword,
        "exception": .keyword, "storageclass": .keyword, "preproc": .keyword, "define": .keyword,
        "string": .string, "character": .string, "string.special": .stringSpecial, "string.escape": .stringSpecial,
        "escape": .stringSpecial, "string.regex": .stringSpecial, "string.regexp": .stringSpecial,
        "number": .number, "float": .number, "boolean": .constant, "constant": .constant,
        "constant.builtin": .builtin, "variable.builtin": .builtin, "function.builtin": .builtin,
        "type.builtin": .type, "function": .function, "method": .function, "function.method": .function,
        "function.macro": .function, "constructor": .type, "type": .type, "module": .type, "namespace": .type,
        "variable": .plain, "parameter": .plain, "variable.parameter": .plain, "embedded": .plain, "text": .plain,
        "property": .property, "field": .property, "variable.member": .property, "attribute": .attribute,
        "tag": .tag, "tag.attribute": .attribute, "tag.delimiter": .punctuation, "tag.error": .tag,
        "operator": .operator, "punctuation": .punctuation, "punctuation.special": .operator, "label": .label,
        "symbol": .constant, "delimiter": .punctuation, "none": .plain, "string.special.key": .property,
        "string.special.symbol": .constant, "character.special": .stringSpecial,
        "text.title": .heading, "markup.heading": .heading, "text.emphasis": .emphasis, "markup.italic": .emphasis,
        "text.strong": .strong, "markup.bold": .strong, "text.uri": .link, "text.reference": .link,
        "markup.link": .link, "text.literal": .code, "markup.raw": .code, "markup.quote": .comment,
        "markup.list": .operator, "text.strike": .comment, "markup.strikethrough": .comment,
    ]
}
