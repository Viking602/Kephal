//! Incremental highlighting. Tokens cover every byte, in order, including whitespace.
//! Cache LineState after each line and restart at the line preceding an edit.
const std = @import("std");
const mem = std.mem;
const ascii = std.ascii;
const Allocator = mem.Allocator;

pub const Language = enum {
    plain,
    zig,
    go,
    gomod,
    typescript,
    javascript,
    tsx,
    jsx,
    vue,
    svelte,
    python,
    rust,
    c,
    cpp,
    objc,
    csharp,
    fsharp,
    java,
    kotlin,
    scala,
    groovy,
    swift,
    dart,
    ruby,
    php,
    lua,
    perl,
    r,
    elixir,
    erlang,
    haskell,
    ocaml,
    clojure,
    nix,
    solidity,
    shader,
    assembly,
    graphql,
    prisma,
    proto,
    hcl,
    cmake,
    makefile,
    dockerfile,
    json,
    yaml,
    toml,
    ini,
    sql,
    sh,
    powershell,
    batch,
    vim,
    html,
    css,
    scss,
    latex,
    mermaid,
    csv,
    log,
    diff,
    markdown,
};

/// Accepts filenames, extensions, and the first word of a fence info string.
pub fn normalizeLanguage(name: []const u8) Language {
    var key = mem.trim(u8, name, " \t\r\n{}");
    if (key.len == 0) return .plain;
    if (mem.findAny(u8, key, " \t{")) |space| {
        const first = mem.trimStart(u8, key[0..space], ".");
        const info_language = languageAlias(first);
        if (info_language != .plain) return info_language;
        const info_file = filenameAlias(first);
        if (info_file != .plain) return info_file;
    }
    if (mem.findLastAny(u8, key, "/\\")) |slash| key = key[slash + 1 ..];
    const by_name = filenameAlias(key);
    if (by_name != .plain) return by_name;
    if (mem.findScalarLast(u8, key, '.')) |dot| {
        const ext = key[dot + 1 ..];
        if (ext.len > 0) {
            const by_ext = languageAlias(ext);
            if (by_ext != .plain) return by_ext;
        }
    }
    return languageAlias(key);
}

fn filenameAlias(base: []const u8) Language {
    const Alias = struct { []const u8, Language };
    for ([_]Alias{
        .{ "dockerfile", .dockerfile },
        .{ "containerfile", .dockerfile },
        .{ "makefile", .makefile },
        .{ "gnumakefile", .makefile },
        .{ "bsdmakefile", .makefile },
        .{ "justfile", .makefile },
        .{ "cmakelists.txt", .cmake },
        .{ "go.mod", .gomod },
        .{ "go.work", .gomod },
        .{ "cargo.lock", .toml },
        .{ "pipfile", .toml },
        .{ "poetry.lock", .toml },
        .{ "gemfile", .ruby },
        .{ "rakefile", .ruby },
        .{ "podfile", .ruby },
        .{ "brewfile", .ruby },
        .{ "fastfile", .ruby },
        .{ "vagrantfile", .ruby },
        .{ "guardfile", .ruby },
        .{ "appfile", .ruby },
        .{ "matchfile", .ruby },
        .{ "jenkinsfile", .groovy },
        .{ "build", .python },
        .{ "build.bazel", .python },
        .{ "workspace", .python },
        .{ "workspace.bazel", .python },
        .{ "sconstruct", .python },
        .{ "sconscript", .python },
        .{ ".env", .ini },
        .{ ".gitignore", .ini },
        .{ ".dockerignore", .ini },
        .{ ".npmignore", .ini },
        .{ ".eslintignore", .ini },
        .{ ".prettierignore", .ini },
        .{ ".gitattributes", .ini },
        .{ ".gitmodules", .ini },
        .{ ".gitconfig", .ini },
        .{ ".editorconfig", .ini },
        .{ ".npmrc", .ini },
        .{ ".yarnrc", .ini },
        .{ ".pypirc", .ini },
        .{ ".hgignore", .ini },
        .{ ".cursorignore", .ini },
        .{ ".kephalignore", .ini },
        .{ ".bashrc", .sh },
        .{ ".zshrc", .sh },
        .{ ".profile", .sh },
        .{ ".bash_profile", .sh },
        .{ ".zprofile", .sh },
        .{ ".zshenv", .sh },
        .{ ".bash_aliases", .sh },
        .{ ".vimrc", .vim },
        .{ ".gvimrc", .vim },
        .{ ".ideavimrc", .vim },
        .{ ".babelrc", .json },
        .{ ".eslintrc", .json },
        .{ ".prettierrc", .json },
        .{ ".swcrc", .json },
        .{ ".hintrc", .json },
        .{ ".clang-format", .yaml },
        .{ ".clang-tidy", .yaml },
    }) |entry| if (ascii.eqlIgnoreCase(base, entry[0])) return entry[1];

    if (ascii.startsWithIgnoreCase(base, "dockerfile.") or ascii.startsWithIgnoreCase(base, "containerfile.")) return .dockerfile;
    if (ascii.startsWithIgnoreCase(base, "makefile.")) return .makefile;
    if (ascii.startsWithIgnoreCase(base, ".env.")) return .ini;
    return .plain;
}

fn languageAlias(key: []const u8) Language {
    const Alias = struct { []const u8, Language };
    for ([_]Alias{
        // Systems & low-level
        .{ "zig", .zig },               .{ "zon", .zig },
        .{ "go", .go },                 .{ "golang", .go },
        .{ "gomod", .gomod },           .{ "gowork", .gomod },
        .{ "rs", .rust },               .{ "rust", .rust },
        .{ "c", .c },                   .{ "h", .c },
        .{ "cpp", .cpp },               .{ "c++", .cpp },
        .{ "cxx", .cpp },               .{ "cc", .cpp },
        .{ "hpp", .cpp },               .{ "hh", .cpp },
        .{ "hxx", .cpp },               .{ "h++", .cpp },
        .{ "inl", .cpp },               .{ "ipp", .cpp },
        .{ "tpp", .cpp },               .{ "txx", .cpp },
        .{ "ixx", .cpp },               .{ "cppm", .cpp },
        .{ "m", .objc },                .{ "mm", .objc },
        .{ "objc", .objc },             .{ "obj-c", .objc },
        .{ "objective-c", .objc },      .{ "objectivec", .objc },
        .{ "objective-c++", .objc },    .{ "asm", .assembly },
        .{ "s", .assembly },            .{ "nasm", .assembly },
        .{ "masm", .assembly },         .{ "gas", .assembly },
        .{ "assembly", .assembly },     .{ "x86asm", .assembly },
        .{ "armasm", .assembly },       .{ "glsl", .shader },
        .{ "vert", .shader },           .{ "frag", .shader },
        .{ "geom", .shader },           .{ "tesc", .shader },
        .{ "tese", .shader },           .{ "comp", .shader },
        .{ "hlsl", .shader },           .{ "hlsli", .shader },
        .{ "fx", .shader },             .{ "fxh", .shader },
        .{ "wgsl", .shader },           .{ "metal", .shader },
        .{ "msl", .shader },            .{ "cu", .shader },
        .{ "cuh", .shader },            .{ "cuda", .shader },
        .{ "shader", .shader },
        // Web & frontend
                .{ "typescript", .typescript },
        .{ "ts", .typescript },         .{ "mts", .typescript },
        .{ "cts", .typescript },        .{ "javascript", .javascript },
        .{ "js", .javascript },         .{ "mjs", .javascript },
        .{ "cjs", .javascript },        .{ "node", .javascript },
        .{ "jsx", .jsx },               .{ "tsx", .tsx },
        .{ "vue", .vue },               .{ "svelte", .svelte },
        .{ "astro", .vue },             .{ "htm", .html },
        .{ "html", .html },             .{ "xhtml", .html },
        .{ "xml", .html },              .{ "svg", .html },
        .{ "xaml", .html },             .{ "axaml", .html },
        .{ "plist", .html },            .{ "csproj", .html },
        .{ "fsproj", .html },           .{ "vbproj", .html },
        .{ "props", .html },            .{ "targets", .html },
        .{ "nuspec", .html },           .{ "xsl", .html },
        .{ "xslt", .html },             .{ "xsd", .html },
        .{ "wsdl", .html },             .{ "rss", .html },
        .{ "atom", .html },             .{ "pom", .html },
        .{ "ui", .html },               .{ "qrc", .html },
        .{ "manifest", .html },         .{ "htmx", .html },
        .{ "ejs", .html },              .{ "hbs", .html },
        .{ "handlebars", .html },       .{ "mustache", .html },
        .{ "jinja", .html },            .{ "jinja2", .html },
        .{ "j2", .html },               .{ "njk", .html },
        .{ "twig", .html },             .{ "erb", .html },
        .{ "cshtml", .html },           .{ "razor", .html },
        .{ "jsp", .html },              .{ "css", .css },
        .{ "scss", .scss },             .{ "sass", .scss },
        .{ "less", .scss },             .{ "styl", .scss },
        .{ "stylus", .scss },           .{ "graphql", .graphql },
        .{ "gql", .graphql },           .{ "prisma", .prisma },
        // JVM, .NET, Apple & mobile
        .{ "java", .java },             .{ "kt", .kotlin },
        .{ "kts", .kotlin },            .{ "kotlin", .kotlin },
        .{ "scala", .scala },           .{ "sc", .scala },
        .{ "sbt", .scala },             .{ "groovy", .groovy },
        .{ "gradle", .groovy },         .{ "gvy", .groovy },
        .{ "gy", .groovy },             .{ "cs", .csharp },
        .{ "csx", .csharp },            .{ "csharp", .csharp },
        .{ "c#", .csharp },             .{ "fs", .fsharp },
        .{ "fsi", .fsharp },            .{ "fsx", .fsharp },
        .{ "fsharp", .fsharp },         .{ "f#", .fsharp },
        .{ "swift", .swift },           .{ "dart", .dart },
        // Scripting & dynamic
        .{ "py", .python },             .{ "pyi", .python },
        .{ "pyw", .python },            .{ "pyx", .python },
        .{ "pxd", .python },            .{ "python", .python },
        .{ "python3", .python },        .{ "bzl", .python },
        .{ "star", .python },           .{ "starlark", .python },
        .{ "bazel", .python },          .{ "rb", .ruby },
        .{ "ruby", .ruby },             .{ "rake", .ruby },
        .{ "gemspec", .ruby },          .{ "ru", .ruby },
        .{ "php", .php },               .{ "phtml", .php },
        .{ "php3", .php },              .{ "php4", .php },
        .{ "php5", .php },              .{ "phps", .php },
        .{ "lua", .lua },               .{ "luau", .lua },
        .{ "pl", .perl },               .{ "pm", .perl },
        .{ "perl", .perl },             .{ "r", .r },
        .{ "rlang", .r },               .{ "rmd", .r },
        .{ "sh", .sh },                 .{ "bash", .sh },
        .{ "zsh", .sh },                .{ "fish", .sh },
        .{ "ksh", .sh },                .{ "ash", .sh },
        .{ "csh", .sh },                .{ "shell", .sh },
        .{ "shellscript", .sh },        .{ "console", .sh },
        .{ "ps1", .powershell },        .{ "psm1", .powershell },
        .{ "psd1", .powershell },       .{ "pwsh", .powershell },
        .{ "powershell", .powershell }, .{ "bat", .batch },
        .{ "cmd", .batch },             .{ "batch", .batch },
        .{ "dos", .batch },             .{ "vim", .vim },
        .{ "viml", .vim },              .{ "vimscript", .vim },
        // Functional, BEAM & smart contracts
        .{ "ex", .elixir },             .{ "exs", .elixir },
        .{ "elixir", .elixir },         .{ "erl", .erlang },
        .{ "hrl", .erlang },            .{ "erlang", .erlang },
        .{ "hs", .haskell },            .{ "lhs", .haskell },
        .{ "haskell", .haskell },       .{ "ml", .ocaml },
        .{ "mli", .ocaml },             .{ "ocaml", .ocaml },
        .{ "clj", .clojure },           .{ "cljs", .clojure },
        .{ "cljc", .clojure },          .{ "edn", .clojure },
        .{ "clojure", .clojure },       .{ "lisp", .clojure },
        .{ "lsp", .clojure },           .{ "el", .clojure },
        .{ "elisp", .clojure },         .{ "scm", .clojure },
        .{ "scheme", .clojure },        .{ "rkt", .clojure },
        .{ "racket", .clojure },        .{ "nix", .nix },
        .{ "sol", .solidity },          .{ "solidity", .solidity },
        // Data, infra, build, schemas & docs
        .{ "proto", .proto },           .{ "protobuf", .proto },
        .{ "tf", .hcl },                .{ "tfvars", .hcl },
        .{ "terraform", .hcl },         .{ "hcl", .hcl },
        .{ "nomad", .hcl },             .{ "cmake", .cmake },
        .{ "mk", .makefile },           .{ "mak", .makefile },
        .{ "make", .makefile },         .{ "makefile", .makefile },
        .{ "just", .makefile },         .{ "justfile", .makefile },
        .{ "dockerfile", .dockerfile }, .{ "docker", .dockerfile },
        .{ "json", .json },             .{ "jsonl", .json },
        .{ "ndjson", .json },           .{ "geojson", .json },
        .{ "jsonc", .json },            .{ "json5", .json },
        .{ "webmanifest", .json },      .{ "code-workspace", .json },
        .{ "ipynb", .json },            .{ "yml", .yaml },
        .{ "yaml", .yaml },             .{ "toml", .toml },
        .{ "ini", .ini },               .{ "cfg", .ini },
        .{ "conf", .ini },              .{ "cnf", .ini },
        .{ "config", .ini },            .{ "properties", .ini },
        .{ "env", .ini },               .{ "dotenv", .ini },
        .{ "editorconfig", .ini },      .{ "gitconfig", .ini },
        .{ "gitignore", .ini },         .{ "ignore", .ini },
        .{ "nginx", .ini },             .{ "systemd", .ini },
        .{ "service", .ini },           .{ "socket", .ini },
        .{ "timer", .ini },             .{ "target", .ini },
        .{ "mount", .ini },             .{ "desktop", .ini },
        .{ "reg", .ini },               .{ "rc", .ini },
        .{ "sql", .sql },               .{ "ddl", .sql },
        .{ "dml", .sql },               .{ "psql", .sql },
        .{ "plsql", .sql },             .{ "postgres", .sql },
        .{ "postgresql", .sql },        .{ "mysql", .sql },
        .{ "sqlite", .sql },            .{ "tsql", .sql },
        .{ "tex", .latex },             .{ "sty", .latex },
        .{ "cls", .latex },             .{ "bib", .latex },
        .{ "latex", .latex },           .{ "bibtex", .latex },
        .{ "mmd", .mermaid },           .{ "mermaid", .mermaid },
        .{ "csv", .csv },               .{ "tsv", .csv },
        .{ "log", .log },               .{ "patch", .diff },
        .{ "diff", .diff },             .{ "md", .markdown },
        .{ "markdown", .markdown },     .{ "mdown", .markdown },
        .{ "mdx", .markdown },          .{ "mkd", .markdown },
        .{ "mkdn", .markdown },         .{ "rst", .markdown },
        .{ "adoc", .markdown },         .{ "asciidoc", .markdown },
    }) |entry| if (ascii.eqlIgnoreCase(key, entry[0])) return entry[1];
    return .plain;
}

pub const TokenKind = enum {
    plain,
    keyword,
    type_name,
    string,
    number,
    comment,
    func,
    operator,
    punctuation,
    property,
    diff_add,
    diff_del,
    diff_hunk,
};
pub const Token = struct { start: usize, len: usize, kind: TokenKind };

const Quote = struct {
    char: u8,
    width: u8 = 1,
    multiline: bool = false,
    escape: u8 = '\\',
    double_escape: bool = false,
};
const CppDelimiter = struct { bytes: [16]u8 = @splat(0), len: u8 = 0 };
const HtmlEmbed = enum(u2) { none, script, style };
const Carry = union(enum) {
    normal,
    block_comment: usize,
    html_comment,
    powershell_comment,
    haskell_comment: usize,
    ml_comment: usize,
    lua_comment: u8,
    lua_string: u8,
    nix_string,
    quote: Quote,
    rust_raw: u8,
    cpp_raw: CppDelimiter,
    here_string: u8,
    yaml_scalar: usize,
};
const Fence = struct { char: u8, width: usize, content: Language };

/// Self-contained, copyable state. Source lines need not outlive this value.
pub const LineState = struct {
    carry: Carry = .normal,
    fence: ?Fence = null,
    html_tag: bool = false,
    html_tag_kind: HtmlEmbed = .none,
    html_embed: HtmlEmbed = .none,

    pub fn hash(self: LineState, h: *std.hash.Wyhash) void {
        std.hash.autoHash(h, self.html_tag);
        std.hash.autoHash(h, self.html_tag_kind);
        std.hash.autoHash(h, self.html_embed);
        std.hash.autoHash(h, std.meta.activeTag(self.carry));
        switch (self.carry) {
            .normal, .html_comment, .powershell_comment, .nix_string => {},
            .block_comment => |v| std.hash.autoHash(h, v),
            .haskell_comment => |v| std.hash.autoHash(h, v),
            .ml_comment => |v| std.hash.autoHash(h, v),
            .lua_comment => |v| std.hash.autoHash(h, v),
            .lua_string => |v| std.hash.autoHash(h, v),
            .rust_raw => |v| std.hash.autoHash(h, v),
            .here_string => |v| std.hash.autoHash(h, v),
            .yaml_scalar => |v| std.hash.autoHash(h, v),
            .quote => |q| {
                std.hash.autoHash(h, q.char);
                std.hash.autoHash(h, q.width);
                std.hash.autoHash(h, q.multiline);
                std.hash.autoHash(h, q.escape);
                std.hash.autoHash(h, q.double_escape);
            },
            .cpp_raw => |d| {
                std.hash.autoHash(h, d.len);
                h.update(d.bytes[0..d.len]);
            },
        }
        if (self.fence) |f| {
            std.hash.autoHash(h, @as(u8, 1));
            std.hash.autoHash(h, f.char);
            std.hash.autoHash(h, f.width);
            std.hash.autoHash(h, f.content);
        } else {
            std.hash.autoHash(h, @as(u8, 0));
        }
    }
};

/// The caller owns the returned slice and releases it with allocator.free().
pub fn tokenizeLine(allocator: Allocator, language: Language, line: []const u8, state: *LineState) ![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(allocator);
    var next = state.*;
    try tokenizeLineInto(allocator, language, line, &next, &tokens);
    const result = try tokens.toOwnedSlice(allocator);
    state.* = next;
    return result;
}

/// Advances `state` across `line` without allocating any token slice.
pub fn advanceLineState(language: Language, line: []const u8, state: *LineState) void {
    if (language == .plain) {
        state.* = .{};
        return;
    }
    var scan = Scanner{ .line = line, .lang = language, .st = state.*, .indent = skipSpace(line, 0) };
    if (language == .markdown) scan.prepareFence();
    if (scan.st.carry == .yaml_scalar and line.len != 0) {
        const indent = scan.indent;
        if (indent < line.len and indent <= scan.st.carry.yaml_scalar) scan.st.carry = .normal;
    }
    while (scan.pos < line.len) {
        const start = scan.pos;
        _ = scan.next();
        std.debug.assert(scan.pos > start);
    }
    state.* = scan.st;
}

/// Appends tokens with line-relative offsets. On failure, state and list contents are preserved.
pub fn tokenizeLineInto(allocator: Allocator, language: Language, line: []const u8, state: *LineState, tokens: *std.ArrayList(Token)) !void {
    const old_len = tokens.items.len;
    errdefer tokens.shrinkRetainingCapacity(old_len);
    var scan = Scanner{ .line = line, .lang = language, .st = state.*, .indent = skipSpace(line, 0) };
    if (language == .markdown) scan.prepareFence();
    if (scan.st.carry == .yaml_scalar and line.len != 0) {
        const indent = scan.indent;
        if (indent < line.len and indent <= scan.st.carry.yaml_scalar) scan.st.carry = .normal;
    }
    while (scan.pos < line.len) {
        const start = scan.pos;
        const kind = scan.next();
        std.debug.assert(scan.pos > start);
        try tokens.append(allocator, .{ .start = start, .len = scan.pos - start, .kind = kind });
    }
    state.* = scan.st;
}

fn wordSet(comptime words: []const u8, comptime fold_case: bool) type {
    return struct {
        const Map = if (fold_case)
            std.static_string_map.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase)
        else
            std.StaticStringMap(void);
        const keys = blk: {
            @setEvalBranchQuota(8000 + 32 * words.len);
            var list: [1 + mem.count(u8, words, " ")]struct { []const u8 } = undefined;
            var it = mem.tokenizeScalar(u8, words, ' ');
            var i: usize = 0;
            while (it.next()) |key| : (i += 1) list[i] = .{key};
            break :blk Map.initComptime(list);
        };
    };
}
fn known(word: []const u8, comptime words: []const u8) bool {
    return wordSet(words, false).keys.has(word);
}
fn knownFold(word: []const u8, comptime words: []const u8) bool {
    return wordSet(words, true).keys.has(word);
}

fn keyword(lang: Language, w: []const u8) bool {
    return switch (lang) {
        .zig => known(w, "addrspace align allowzero and anyframe anytype asm async await break callconv catch comptime const continue defer else enum errdefer error export extern false fn for if inline linksection nakedcc noalias noinline nosuspend null opaque or orelse packed pub resume return struct suspend switch test threadlocal true try undefined union unreachable usingnamespace var volatile while"),
        .go => known(w, "break case chan const continue default defer else fallthrough false for func go goto if import interface iota map nil package range return select struct switch true type var"),
        .gomod => known(w, "exclude go module replace retract require toolchain use"),
        .javascript, .typescript, .tsx, .jsx => known(w, "abstract accessor as assert asserts async await break case catch class const constructor continue debugger declare default delete do else enum export extends false finally for from function get if implements import in infer instanceof interface keyof let namespace new null of override package private protected public readonly return satisfies set static super switch this throw true try type typeof undefined using var void while with yield"),
        .python => known(w, "False None True and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield"),
        .rust => known(w, "Self as async await break const continue crate dyn else enum extern false fn for if impl in let loop macro_rules match mod move mut pub ref return self static struct super trait true type union unsafe use where while yield"),
        .c, .cpp => known(w, "alignas alignof asm auto break case catch class co_await co_return co_yield concept const consteval constexpr constinit const_cast continue decltype default delete do dynamic_cast else enum explicit export extern false for friend goto if inline mutable namespace new noexcept nullptr operator override private protected public register reinterpret_cast requires return sizeof static static_assert static_cast struct switch template this thread_local throw true try typedef typeid typename union using virtual volatile while"),
        .objc => known(w, "NO NULL Nil YES __block __strong __weak assign atomic auto break case catch class const continue copy default do else enum extern false for goto id if in inline nonatomic nullable nonnull null_resettable oneway out readonly readwrite register retain return self sizeof static strong struct super switch true typedef union unsigned volatile weak while"),
        .csharp => known(w, "abstract as async await base break case catch checked class const continue default delegate do else enum event explicit extern false finally fixed for foreach goto if implicit in init interface internal is lock namespace new null operator out override params partial private protected public readonly record ref required return sealed sizeof stackalloc static struct switch this throw true try typeof unchecked unsafe using var virtual void volatile when where while yield"),
        .fsharp => known(w, "abstract and as assert base begin class default delegate do done downcast downto elif else end exception extern false finally fixed for fun function global if in inherit inline interface internal lazy let match member module mutable namespace new not null of open or override private public rec return select static struct then to true try type upcast use val void when while with yield"),
        .java => known(w, "abstract assert break case catch class const continue default do else enum exports extends false final finally for goto if implements import instanceof interface module native new non-sealed null open opens package permits private protected provides public record requires return sealed static strictfp super switch synchronized this throw throws to transient true try uses var void volatile while with yield"),
        .kotlin => known(w, "abstract actual annotation as break by catch class companion const constructor continue crossinline data do dynamic else enum expect external false final finally for fun get if import in infix init inline inner interface internal is lateinit noinline null object open operator out override package private protected public reified return sealed set super suspend tailrec this throw true try typealias typeof val var vararg when where while"),
        .scala => known(w, "abstract case catch class def do else enum export extends false final finally for forSome given if implicit import lazy match new null object override package private protected return sealed super then this throw trait true try type using val var while with yield"),
        .groovy => known(w, "abstract as assert break case catch class const continue def default do else enum extends false final finally for goto if implements import in instanceof interface native new null package private protected public return static strictfp super switch synchronized this threadsafe throw throws trait true try var void volatile while"),
        .swift => known(w, "actor any associatedtype async await break case catch class continue convenience default defer deinit do dynamic else enum extension fallthrough false fileprivate final for func get guard if import in indirect infix init inout internal is isolated lazy let mutating nil nonisolated nonmutating open operator optional override postfix precedencegroup prefix private protocol public repeat required rethrows return self Self set some static struct subscript super switch throw throws true try typealias unowned var weak where while"),
        .dart => known(w, "abstract as assert async await base break case catch class const continue covariant default deferred do dynamic else enum export extends extension external factory false final finally for get hide if implements import in interface is late library mixin new null on operator part required rethrow return sealed set show static super switch sync this throw true try typedef var void when while with yield"),
        .ruby => known(w, "BEGIN END alias and begin break case class def defined? do else elsif end ensure false for if in module next nil not or redo rescue retry return self super then true undef unless until when while yield require require_relative include extend attr_reader attr_writer attr_accessor private protected public"),
        .php => knownFold(w, "abstract and array as break callable case catch class clone const continue declare default do echo else elseif empty enddeclare endfor endforeach endif endswitch endwhile enum eval exit extends false final finally fn for foreach function global goto if implements include include_once instanceof insteadof interface isset list match namespace new null or print private protected public readonly require require_once return static switch throw trait true try unset use var while xor yield"),
        .lua => known(w, "and break do else elseif end false for function goto if in local nil not or repeat return then true until while"),
        .perl => known(w, "and cmp continue do else elsif eq for foreach ge gt if last le local lt my ne next no or our package redo require return sub unless until use wantarray while"),
        .r => known(w, "FALSE Inf NA NULL NaN TRUE break else for function if in library next repeat require return while"),
        .elixir => known(w, "after and catch cond def defdelegate defexception defguard defguardp defimpl defmacro defmacrop defmodule defoverridable defp defprotocol defstruct do else end false fn for if import in nil not or quote raise receive require rescue try unless unquote use when with true"),
        .erlang => known(w, "after and andalso band begin bnot bor bsl bsr bxor case catch cond div end false fun if let not of or orelse receive rem true try when xor"),
        .haskell => known(w, "as case class data default deriving do else forall hiding if import in infix infixl infixr instance let mdo module newtype of proc qualified rec then type where"),
        .ocaml => known(w, "and as assert asr begin class constraint do done downto else end exception external false for fun function functor if in include inherit initializer land lazy let lor lsl lsr lxor match method mod module mutable new nonrec object of open or private rec sig struct then to true try type val virtual when while with"),
        .clojure => known(w, "and case cond def defmacro defmethod defmulti defn defn- defonce defprotocol defrecord defstruct do doseq dotimes doto false fn for if if-let if-not import in-ns let letfn loop new nil not ns or quote recur require set! throw true try use var when when-let while"),
        .nix => known(w, "assert builtins else false if import in inherit let null or rec then true with"),
        .solidity => known(w, "abstract anonymous as assembly break calldata catch constant constructor continue contract delete do else emit enum error event external fallback false for function if immutable import indexed interface internal is library mapping memory modifier new override payable pragma private public pure receive return returns revert storage struct super this throw true try type unchecked using view virtual while"),
        .shader => known(w, "attribute break buffer case centroid cbuffer coherent const constant continue default device discard do else extern false flat fn for fragment global group in inline inout invariant kernel layout let location loop mat highp mediump lowp metal namespace noperspective out patch precise private public readonly register return sample shared smooth static struct switch technique template thread threadgroup true typedef uniform using varying vertex void volatile while writeonly __constant__ __device__ __global__ __host__ __shared__"),
        .assembly => knownFold(w, "add and b bl br bx call cmp dec div eqv fadd fdiv fmul fsub hlt idiv imul in inc int ja jae jb jbe je jg jge jl jle jmp jne jnz jz ldr lea loop mov movs movsx movzx mul neg nop not or out pop push rep ret rol ror sal sar sbb shl shr stc std sti str sub svc syscall test xchg xor"),
        .graphql => known(w, "directive enum extend false fragment implements input interface mutation null on query repeatable scalar schema subscription true type union"),
        .prisma => known(w, "datasource enum false generator model null true type view"),
        .proto => known(w, "edition enum extend extensions false group import map message oneof option optional package public repeated required reserved returns rpc service stream syntax to true weak"),
        .hcl => known(w, "backend count data dynamic false for for_each if in locals module null output provider resource terraform true variable"),
        .cmake => knownFold(w, "and break continue else elseif endforeach endfunction endif endmacro endwhile false foreach function if in macro not off on or return while public private interface required fatal_error status warning"),
        .makefile => known(w, "define else endef endif export ifdef ifeq ifndef ifneq include override private undefine unexport vpath"),
        .dockerfile => knownFold(w, "add arg as cmd copy entrypoint env expose from healthcheck label maintainer onbuild run shell stopsignal user volume workdir"),
        .json => known(w, "false null true"),
        .toml, .yaml, .ini => knownFold(w, "true false null yes no on off"),
        .sql => knownFold(w, "add all alter and any as asc begin between by cascade case cast check column commit constraint create cross current_date database default delete desc distinct drop else end except exists false fetch foreign from full group having in index inner insert intersect into is join left like limit natural not null offset on or order outer over partition primary references returning right rollback row select set table then true union unique update using values view when where with"),
        .sh => known(w, "break case continue do done elif else esac export fi for function if in local readonly return select set then time trap unset until while"),
        .powershell => knownFold(w, "begin break catch class continue data do dynamicparam else elseif end enum exit filter finally for foreach from function if in param process return switch throw trap try until using while"),
        .batch => knownFold(w, "call cd cls cmd color copy defined del dir do echo else endlocal eq equ exist exit for geq goto gtr if in leq lss md mkdir move neq not off on pause popd pushd rd rem rmdir set setlocal shift start title type ver"),
        .vim => known(w, "au augroup autocmd break call catch command continue else elseif end endfor endfun endfunction endif endtry endwhile execute finally for fun function if in let local map nmap noremap return set setlocal silent source try unlet vmap while"),
        .mermaid => known(w, "LR RL TD TB BT actor alt and as class classDiagram click end erDiagram flowchart gantt gitGraph graph loop note opt participant pie rect section sequenceDiagram state stateDiagram stateDiagram-v2 style subgraph"),
        else => false,
    };
}

fn typeName(lang: Language, w: []const u8) bool {
    return switch (lang) {
        .zig => known(w, "anyerror anyopaque bool comptime_float comptime_int f16 f32 f64 f80 f128 isize noreturn type usize void") or
            (w.len > 1 and (w[0] == 'i' or w[0] == 'u') and allDigits(w[1..])),
        .go => known(w, "any bool byte comparable complex64 complex128 error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr"),
        .typescript, .tsx => known(w, "any bigint boolean never number object string symbol unknown"),
        .python => known(w, "bool bytearray bytes complex dict float frozenset int list object range set str tuple type"),
        .rust => known(w, "bool char f32 f64 i8 i16 i32 i64 i128 isize str u8 u16 u32 u64 u128 usize String Vec Option Result Box Arc Rc"),
        .c, .cpp => known(w, "bool char char8_t char16_t char32_t double float int int8_t int16_t int32_t int64_t long short signed size_t ssize_t unsigned uint8_t uint16_t uint32_t uint64_t void wchar_t"),
        .objc => known(w, "BOOL CGFloat CGRect CGPoint CGSize Class IMP NSArray NSDictionary NSError NSInteger NSMutableArray NSMutableDictionary NSNumber NSObject NSSet NSString NSUInteger SEL bool char double float int long short signed size_t unsigned void"),
        .csharp => known(w, "bool byte char decimal double float int long nint nuint object sbyte short string uint ulong ushort String Task List Dictionary IEnumerable"),
        .fsharp => known(w, "bool byte char decimal double float float32 int int16 int32 int64 list option seq single string uint16 uint32 uint64 unit"),
        .java => known(w, "boolean byte char double float int long short String Object Integer Long Double Boolean List Map Set Optional"),
        .kotlin => known(w, "Any Boolean Byte Char Double Float Int Long Nothing Number Short String Unit Array List Map Set Pair"),
        .scala => known(w, "Any AnyRef AnyVal Boolean Byte Char Double Float Int Long Nothing Null Short String Unit List Map Option Seq Set Vector"),
        .groovy => known(w, "boolean byte char double float int long short String Object List Map Closure"),
        .swift => known(w, "Any AnyObject Array Bool Character Data Date Dictionary Double Float Int Int8 Int16 Int32 Int64 Never Optional Result Set String UInt UInt8 UInt16 UInt32 UInt64 Void"),
        .dart => known(w, "Future Iterable List Map Never Null Object Set Stream String Symbol bool double int num"),
        .php => knownFold(w, "array bool callable false float int iterable mixed never null object self static string true void"),
        .haskell => known(w, "Bool Char Double Either Float IO Int Integer Maybe Ordering String Word"),
        .ocaml => known(w, "array bool bytes char exn float int int32 int64 list option ref result string unit"),
        .solidity => known(w, "address bool bytes string int uint") or
            ((mem.startsWith(u8, w, "uint") or mem.startsWith(u8, w, "int") or mem.startsWith(u8, w, "bytes")) and
                w.len > 3 and allDigits(w[if (w[0] == 'b') @as(usize, 5) else if (w[0] == 'u') 4 else 3..])),
        .shader => known(w, "bool bvec2 bvec3 bvec4 double dvec2 dvec3 dvec4 f16 f32 float float2 float3 float4 float2x2 float3x3 float4x4 half half2 half3 half4 i32 int int2 int3 int4 ivec2 ivec3 ivec4 mat2 mat3 mat4 mat2x2 mat3x3 mat4x4 sampler sampler2D sampler3D samplerCube texture2d texture3d Texture2D RWTexture2D StructuredBuffer SamplerState u32 uint uint2 uint3 uint4 uvec2 uvec3 uvec4 vec2 vec3 vec4 void"),
        .graphql => known(w, "Boolean Float ID Int String"),
        .prisma => known(w, "BigInt Boolean Bytes DateTime Decimal Float Int Json String Unsupported"),
        .proto => known(w, "bool bytes double fixed32 fixed64 float int32 int64 sfixed32 sfixed64 sint32 sint64 string uint32 uint64"),
        .hcl => known(w, "any bool list map number object set string tuple"),
        .sql => knownFold(w, "bigint blob boolean char date datetime decimal float int integer json jsonb numeric real smallint text time timestamp uuid varchar"),
        .powershell => knownFold(w, "array bool byte char datetime decimal double float hashtable int long object string switch void"),
        .assembly => knownFold(w, "al ah ax eax rax bl bh bx ebx rbx cl ch cx ecx rcx dl dh dx edx rdx si esi rsi di edi rdi bp ebp rbp sp esp rsp r8 r9 r10 r11 r12 r13 r14 r15 xmm0 xmm1 xmm2 xmm3 x0 x1 x2 x3 x4 x5 x6 x7 w0 w1 w2 w3 lr pc"),
        else => false,
    };
}

fn allDigits(s: []const u8) bool {
    for (s) |ch| if (!ascii.isDigit(ch)) return false;
    return s.len != 0;
}
fn skipSpace(line: []const u8, at: usize) usize {
    var i = at;
    while (i < line.len and ascii.isWhitespace(line[i])) : (i += 1) {}
    return i;
}
fn run(line: []const u8, at: usize, ch: u8) usize {
    var i = at;
    while (i < line.len and line[i] == ch) : (i += 1) {}
    return i - at;
}
fn identStart(ch: u8) bool {
    return ascii.isAlphabetic(ch) or ch == '_' or ch >= 0x80;
}
fn identPart(ch: u8) bool {
    return identStart(ch) or ascii.isDigit(ch);
}
fn slashComment(lang: Language) bool {
    return switch (lang) {
        .c, .cpp, .objc, .go, .gomod, .rust, .javascript, .typescript, .jsx, .tsx, .zig, .csharp, .fsharp, .java, .kotlin, .scala, .groovy, .swift, .dart, .php, .solidity, .shader, .proto, .prisma, .hcl, .scss, .json, .assembly => true,
        else => false,
    };
}
fn blockSlashComment(lang: Language) bool {
    return switch (lang) {
        .c, .cpp, .objc, .go, .rust, .javascript, .typescript, .jsx, .tsx, .csharp, .java, .kotlin, .scala, .groovy, .swift, .dart, .php, .solidity, .shader, .proto, .hcl, .css, .scss, .sql, .nix, .json => true,
        else => false,
    };
}
fn nestedSlashComment(lang: Language) bool {
    return switch (lang) {
        .rust, .swift, .kotlin, .scala => true,
        else => false,
    };
}
fn isHtmlLike(lang: Language) bool {
    return lang == .html or lang == .vue or lang == .svelte;
}

const Scanner = struct {
    line: []const u8,
    indent: usize,
    pos: usize = 0,
    lang: Language,
    st: LineState,
    whole_line: ?TokenKind = null,

    fn effectiveLang(s: *const Scanner) Language {
        if (isHtmlLike(s.lang)) {
            return switch (s.st.html_embed) {
                .none => s.lang,
                .script => .typescript,
                .style => .scss,
            };
        }
        return s.lang;
    }
    fn starts(s: *const Scanner, prefix: []const u8) bool {
        return mem.startsWith(u8, s.line[s.pos..], prefix);
    }
    fn startsIgnoreCase(s: *const Scanner, prefix: []const u8) bool {
        return ascii.startsWithIgnoreCase(s.line[s.pos..], prefix);
    }
    fn peek(s: *const Scanner) u8 {
        return if (s.pos < s.line.len) s.line[s.pos] else 0;
    }
    fn rest(s: *Scanner, kind: TokenKind) TokenKind {
        s.pos = s.line.len;
        return kind;
    }
    fn prepareFence(s: *Scanner) void {
        const i = s.indent;
        const ch = if (i < s.line.len) s.line[i] else 0;
        const width = if (i <= 3 and (ch == '`' or ch == '~')) run(s.line, i, ch) else 0;
        if (s.st.fence) |fence| {
            if (ch == fence.char and width >= fence.width and skipSpace(s.line, i + width) == s.line.len) {
                s.st = .{};
                s.whole_line = .keyword;
            } else s.lang = fence.content;
        } else if (width >= 3) {
            const tag = mem.trim(u8, s.line[i + width ..], " \t\r");
            if (ch == '`' and mem.findScalar(u8, tag, '`') != null) return;
            const content = normalizeLanguage(tag);
            s.st.fence = .{ .char = ch, .width = width, .content = if (content == .markdown) .plain else content };
            s.whole_line = .keyword;
        }
    }
    fn until(s: *Scanner, marker: []const u8, kind: TokenKind) TokenKind {
        if (mem.find(u8, s.line[s.pos..], marker)) |off| {
            s.pos += off + marker.len;
            s.st.carry = .normal;
        } else s.pos = s.line.len;
        return kind;
    }
    fn resumeNested(s: *Scanner, open: []const u8, close: []const u8, initial: usize, comptime field: []const u8) TokenKind {
        var depth = initial;
        while (s.pos < s.line.len) {
            if (s.starts(close)) {
                s.pos += close.len;
                depth -= 1;
                if (depth == 0) break;
            } else if (s.starts(open)) {
                s.pos += open.len;
                depth += 1;
            } else s.pos += 1;
        }
        s.st.carry = if (depth == 0) .normal else @unionInit(Carry, field, depth);
        return .comment;
    }
    fn resumeLuaLong(s: *Scanner, eqs: u8, kind: TokenKind) TokenKind {
        while (mem.findScalarPos(u8, s.line, s.pos, ']')) |closing| {
            s.pos = closing + 1;
            const n = run(s.line, s.pos, '=');
            if (n == eqs and s.pos + n < s.line.len and s.line[s.pos + n] == ']') {
                s.pos += n + 1;
                s.st.carry = .normal;
                return kind;
            }
            s.pos += n;
        }
        return s.rest(kind);
    }
    fn resumeCarry(s: *Scanner) TokenKind {
        const eff = s.effectiveLang();
        switch (s.st.carry) {
            .normal => unreachable,
            .yaml_scalar => return s.rest(.string),
            .html_comment => return s.until("-->", .comment),
            .powershell_comment => return s.until("#>", .comment),
            .haskell_comment => |d| return s.resumeNested("{-", "-}", d, "haskell_comment"),
            .ml_comment => |d| return s.resumeNested("(*", "*)", d, "ml_comment"),
            .lua_comment => |eqs| return s.resumeLuaLong(eqs, .comment),
            .lua_string => |eqs| return s.resumeLuaLong(eqs, .string),
            .nix_string => {
                while (s.pos < s.line.len) {
                    if (s.starts("'''") or s.starts("''$") or s.starts("''\\")) {
                        s.pos += 3;
                    } else if (s.starts("''")) {
                        s.pos += 2;
                        s.st.carry = .normal;
                        return .string;
                    } else s.pos += 1;
                }
                return .string;
            },
            .here_string => |ch| {
                if (s.pos == 0 and s.line.len >= 2 and s.line[0] == ch and s.line[1] == '@') {
                    s.pos = 2;
                    s.st.carry = .normal;
                    return .string;
                }
                return s.rest(.string);
            },
            .block_comment => |initial| {
                var depth = initial;
                const nested = nestedSlashComment(eff);
                while (s.pos < s.line.len) {
                    if (s.starts("*/")) {
                        s.pos += 2;
                        depth -= 1;
                        if (depth == 0) break;
                    } else if (nested and s.starts("/*")) {
                        s.pos += 2;
                        depth += 1;
                    } else s.pos += 1;
                }
                s.st.carry = if (depth == 0) .normal else .{ .block_comment = depth };
                return .comment;
            },
            .quote => |q| {
                var continued = false;
                while (s.pos < s.line.len) {
                    const ch = s.peek();
                    if (q.escape != 0 and ch == q.escape) {
                        s.pos += 1;
                        if (s.pos == s.line.len) continued = true else s.pos += 1;
                    } else if (ch == q.char) {
                        if (q.double_escape and s.line.len - s.pos >= 2 and s.line[s.pos + 1] == ch) {
                            s.pos += 2;
                        } else if (q.width == 1 or s.triple(ch)) {
                            s.pos += q.width;
                            s.st.carry = .normal;
                            break;
                        } else s.pos += 1;
                    } else s.pos += 1;
                }
                if (!q.multiline and !continued) s.st.carry = .normal;
                return .string;
            },
            .rust_raw => |hashes| {
                while (mem.findScalarPos(u8, s.line, s.pos, '"')) |closing| {
                    s.pos = closing + 1;
                    const n = run(s.line, s.pos, '#');
                    if (n >= hashes) {
                        s.pos += hashes;
                        s.st.carry = .normal;
                        return .string;
                    }
                    s.pos += n;
                }
                return s.rest(.string);
            },
            .cpp_raw => |d| {
                while (mem.findScalarPos(u8, s.line, s.pos, ')')) |close| {
                    s.pos = close + 1;
                    if (s.starts(d.bytes[0..d.len]) and s.pos + d.len < s.line.len and s.line[s.pos + d.len] == '"') {
                        s.pos += d.len + 1;
                        s.st.carry = .normal;
                        return .string;
                    }
                }
                return s.rest(.string);
            },
        }
    }
    fn next(s: *Scanner) TokenKind {
        if (s.whole_line) |kind| return s.rest(kind);
        if (s.st.carry != .normal) return s.resumeCarry();
        if (s.lang == .plain) return s.rest(.plain);
        if (s.lang == .diff) return s.diffLine();

        // Exit embedded <script> or <style> inside HTML/Vue/Svelte cleanly when closing tag begins.
        if (isHtmlLike(s.lang) and s.st.html_embed != .none) {
            const close_tag = if (s.st.html_embed == .script) "</script" else "</style";
            if (s.startsIgnoreCase(close_tag)) {
                const after = s.pos + close_tag.len;
                if (after == s.line.len or s.line[after] == '>' or ascii.isWhitespace(s.line[after])) {
                    s.st.html_embed = .none;
                    s.pos = after;
                    s.st.html_tag = true;
                    return .keyword;
                }
            }
        }

        const lang = s.effectiveLang();
        const ch = s.peek();
        if (ascii.isWhitespace(ch)) {
            s.pos = skipSpace(s.line, s.pos);
            return .plain;
        }
        if (lang == .markdown) return s.markdown();
        if (lang == .csv) return s.csvToken();
        if (lang == .log) return s.logToken();
        if (lang == .latex) return s.latexToken();
        if (lang == .ini) {
            if (s.iniToken()) |kind| return kind;
        }
        if (lang == .batch) {
            if (s.batchToken()) |kind| return kind;
        }
        if (isHtmlLike(lang) or lang == .tsx or lang == .jsx) {
            if (s.html(lang)) |kind| return kind;
        }
        if (s.comment(lang)) |kind| return kind;
        if (s.specialString(lang)) |kind| return kind;
        if (ch == '"' or ch == '\'' or (ch == '`' and s.hasBackticks(lang))) {
            if (ch == '\'' and (lang == .json or lang == .clojure or lang == .ocaml or lang == .fsharp or (lang == .rust and s.lifetime()) or (lang == .haskell and s.pos > 0 and identPart(s.line[s.pos - 1])))) {
                s.pos += 1;
                return .punctuation;
            }
            if (ch == '"' and lang == .vim and s.pos == s.indent) {
                return s.rest(.comment);
            }
            return s.quote(lang, ch);
        }
        if (ch == '@') {
            if (s.atToken(lang)) |kind| return kind;
        }
        if (ch == ':' and (lang == .elixir or lang == .ruby or lang == .clojure) and s.pos + 1 < s.line.len and identStart(s.line[s.pos + 1])) {
            s.pos += 1;
            while (s.pos < s.line.len and (identPart(s.peek()) or s.peek() == '-' or s.peek() == '?' or s.peek() == '!')) s.pos += 1;
            return .property;
        }
        if (lang == .assembly and ch == '.' and s.pos + 1 < s.line.len and identStart(s.line[s.pos + 1])) {
            s.pos += 1;
            while (s.pos < s.line.len and (identPart(s.peek()) or s.peek() == '.')) s.pos += 1;
            return .keyword;
        }
        if (lang == .assembly and ch == '%' and s.pos + 1 < s.line.len and identStart(s.line[s.pos + 1])) {
            s.pos += 1;
            while (s.pos < s.line.len and identPart(s.peek())) s.pos += 1;
            return .type_name;
        }
        if (lang == .erlang and ch == '-' and s.pos == s.indent and s.pos + 1 < s.line.len and identStart(s.line[s.pos + 1])) {
            s.pos += 1;
            while (s.pos < s.line.len and identPart(s.peek())) s.pos += 1;
            return .keyword;
        }
        if (ascii.isDigit(ch) or (ch == '.' and s.pos + 1 < s.line.len and ascii.isDigit(s.line[s.pos + 1]))) return s.number();
        if (identStart(ch)) return s.identifier(lang);
        if ((lang == .css or lang == .scss) and ch == '#' and s.pos + 1 < s.line.len and ascii.isHex(s.line[s.pos + 1])) {
            s.pos += 1;
            while (s.pos < s.line.len and ascii.isHex(s.peek())) s.pos += 1;
            return .number;
        }
        if (ch == '$' and switch (lang) {
            .powershell, .sh, .php, .perl, .scss, .dockerfile, .makefile, .cmake => true,
            else => false,
        }) {
            s.pos += 1;
            if (s.peek() == '(' or s.peek() == '{') {
                const close_ch: u8 = if (s.peek() == '(') ')' else '}';
                s.pos += 1;
                while (s.pos < s.line.len and s.peek() != close_ch) s.pos += 1;
                if (s.pos < s.line.len and s.peek() == close_ch) s.pos += 1;
                return .property;
            }
            while (s.pos < s.line.len and (identPart(s.peek()) or (lang == .powershell and s.peek() == ':') or (lang == .scss and s.peek() == '-'))) s.pos += 1;
            return .property;
        }
        if (lang == .yaml and (ch == '|' or ch == '>')) {
            var after = s.pos + 1;
            while (after < s.line.len and (s.line[after] == '+' or s.line[after] == '-' or ascii.isDigit(s.line[after]))) : (after += 1) {}
            after = skipSpace(s.line, after);
            if (after == s.line.len or s.line[after] == '#') {
                s.st.carry = .{ .yaml_scalar = s.indent };
                return s.rest(.string);
            }
        }
        s.pos += 1;
        return if (mem.findScalar(u8, "(){}[],.:;", ch) != null) .punctuation else .operator;
    }

    fn atToken(s: *Scanner, lang: Language) ?TokenKind {
        if (s.pos + 1 >= s.line.len) return null;
        if (lang == .csharp and s.line[s.pos + 1] == '"') {
            s.pos += 2;
            s.st.carry = .{ .quote = .{ .char = '"', .escape = 0, .double_escape = true, .multiline = true } };
            return s.resumeCarry();
        }
        if (lang == .objc and s.line[s.pos + 1] == '"') {
            s.pos += 1;
            return s.quote(lang, '"');
        }
        if (!identStart(s.line[s.pos + 1])) return null;
        const kind: TokenKind = switch (lang) {
            .zig => .func,
            .css, .scss, .objc => .keyword,
            .python, .java, .kotlin, .scala, .groovy, .swift, .dart, .typescript, .tsx, .javascript, .jsx, .prisma, .graphql, .perl => .property,
            else => return null,
        };
        s.pos += 1;
        while (s.pos < s.line.len and (identPart(s.peek()) or ((lang == .css or lang == .scss) and s.peek() == '-'))) s.pos += 1;
        return kind;
    }

    fn diffLine(s: *Scanner) TokenKind {
        const kind: TokenKind = if (s.starts("@@")) .diff_hunk else if (s.starts("diff --git ") or s.starts("--- ") or s.starts("+++ ") or s.starts("index ")) .keyword else if (s.peek() == '+') .diff_add else if (s.peek() == '-') .diff_del else .plain;
        return s.rest(kind);
    }

    fn csvToken(s: *Scanner) TokenKind {
        const ch = s.peek();
        if (ch == ',' or ch == '\t') {
            s.pos += 1;
            return .punctuation;
        }
        if (ch == '"') {
            s.pos += 1;
            s.st.carry = .{ .quote = .{ .char = '"', .escape = 0, .double_escape = true, .multiline = true } };
            return s.resumeCarry();
        }
        const start = s.pos;
        while (s.pos < s.line.len and s.peek() != ',' and s.peek() != '\t') s.pos += 1;
        const cell = mem.trim(u8, s.line[start..s.pos], " \t\r");
        if (cell.len > 0 and isCsvNumber(cell)) return .number;
        return .plain;
    }
    fn isCsvNumber(cell: []const u8) bool {
        var i: usize = 0;
        if (cell[0] == '-' or cell[0] == '+') i = 1;
        if (i >= cell.len) return false;
        var digit_count: usize = 0;
        var dot = false;
        while (i < cell.len) : (i += 1) {
            if (ascii.isDigit(cell[i])) {
                digit_count += 1;
            } else if (cell[i] == '.' and !dot) {
                dot = true;
            } else return false;
        }
        return digit_count > 0;
    }

    fn logToken(s: *Scanner) TokenKind {
        const ch = s.peek();
        if (ch == '"' or ch == '\'') return s.quote(.log, ch);
        if (ascii.isDigit(ch)) {
            const start = s.pos;
            while (s.pos < s.line.len and (ascii.isDigit(s.peek()) or mem.findScalar(u8, "-:T.Z+/", s.peek()) != null)) s.pos += 1;
            const span = s.line[start..s.pos];
            if (span.len >= 8 and (mem.findScalar(u8, span, ':') != null or mem.findScalar(u8, span, '-') != null)) return .comment;
            return .number;
        }
        if (identStart(ch)) {
            const start = s.pos;
            s.pos += 1;
            while (s.pos < s.line.len and (identPart(s.peek()) or s.peek() == '-' or s.peek() == '.')) s.pos += 1;
            const w = s.line[start..s.pos];
            if (s.peek() == '=') return .property;
            if (knownFold(w, "error err fatal crit critical panic fail failed failure exception")) return .diff_del;
            if (knownFold(w, "warn warning deprecated retry timeout")) return .number;
            if (knownFold(w, "info ok pass passed success ready connected")) return .diff_add;
            if (knownFold(w, "debug trace verbose")) return .comment;
            return .plain;
        }
        s.pos += 1;
        return if (mem.findScalar(u8, "[](){}=:,", ch) != null) .punctuation else .plain;
    }

    fn latexToken(s: *Scanner) TokenKind {
        const ch = s.peek();
        if (ch == '%') return s.rest(.comment);
        if (ch == '\\') {
            s.pos += 1;
            if (s.pos < s.line.len) {
                if (ascii.isAlphabetic(s.peek())) {
                    while (s.pos < s.line.len and (ascii.isAlphabetic(s.peek()) or s.peek() == '*')) s.pos += 1;
                } else s.pos += 1;
            }
            return .keyword;
        }
        if (ch == '$') {
            s.pos += 1;
            return .operator;
        }
        if (mem.findScalar(u8, "{}[]&^_", ch) != null) {
            s.pos += 1;
            return .punctuation;
        }
        if (ascii.isDigit(ch)) return s.number();
        s.pos += 1;
        while (s.pos < s.line.len and !ascii.isWhitespace(s.peek()) and mem.findScalar(u8, "%\\${}[]&^_", s.peek()) == null) s.pos += 1;
        return .plain;
    }

    fn iniToken(s: *Scanner) ?TokenKind {
        const ch = s.peek();
        if (ch == '#' or ch == ';') return s.rest(.comment);
        if (ch == '[' and s.pos == s.indent) {
            if (mem.findScalarPos(u8, s.line, s.pos + 1, ']')) |close| {
                s.pos = close + 1;
                return .keyword;
            }
        }
        if (s.pos == s.indent and (identStart(ch) or ch == '.' or ch == '*' or ch == '!')) {
            var i = s.pos;
            while (i < s.line.len and s.line[i] != '=' and s.line[i] != ':' and s.line[i] != '#' and s.line[i] != ';') : (i += 1) {}
            if (i < s.line.len and (s.line[i] == '=' or s.line[i] == ':')) {
                var end = i;
                while (end > s.pos and ascii.isWhitespace(s.line[end - 1])) : (end -= 1) {}
                if (end > s.pos) {
                    s.pos = end;
                    return .property;
                }
            }
        }
        return null;
    }

    fn batchToken(s: *Scanner) ?TokenKind {
        if (s.pos == s.indent) {
            if (s.starts("::")) return s.rest(.comment);
            if (s.startsIgnoreCase("rem") and (s.pos + 3 == s.line.len or ascii.isWhitespace(s.line[s.pos + 3]))) return s.rest(.comment);
            if (s.peek() == ':' and s.pos + 1 < s.line.len and !ascii.isWhitespace(s.line[s.pos + 1])) {
                s.pos += 1;
                while (s.pos < s.line.len and !ascii.isWhitespace(s.peek())) s.pos += 1;
                return .func;
            }
            if (s.peek() == '@') {
                s.pos += 1;
                return .operator;
            }
        }
        if (s.peek() == '%' or s.peek() == '!') {
            const delim = s.peek();
            if (s.pos + 1 < s.line.len and (identStart(s.line[s.pos + 1]) or ascii.isDigit(s.line[s.pos + 1]) or s.line[s.pos + 1] == '~')) {
                s.pos += 1;
                if (ascii.isDigit(s.peek())) {
                    s.pos += 1;
                    return .property;
                }
                while (s.pos < s.line.len and s.peek() != delim and !ascii.isWhitespace(s.peek())) s.pos += 1;
                if (s.pos < s.line.len and s.peek() == delim) s.pos += 1;
                return .property;
            }
        }
        return null;
    }

    fn markdown(s: *Scanner) TokenKind {
        const ch = s.peek();
        const start = s.pos;
        if (ch == '#') {
            const n = run(s.line, start, '#');
            if (start <= 3 and n <= 6 and (start + n == s.line.len or ascii.isWhitespace(s.line[start + n]))) return s.rest(.keyword);
        }
        if (ch == '`') {
            const width = run(s.line, start, ch);
            s.pos += width;
            while (mem.findScalarPos(u8, s.line, s.pos, ch)) |i| {
                const n = run(s.line, i, ch);
                s.pos = i + n;
                if (n == width) return .string;
            }
            // A pending delimiter stays visible while the line is streamed.
            return s.rest(.plain);
        }
        if (ch == '>' or ch == '*' or ch == '_' or ch == '~' or ch == '-' or ch == '+') {
            s.pos += run(s.line, start, ch);
            return .operator;
        }
        if (mem.findScalar(u8, "[]()!", ch) != null) {
            s.pos += 1;
            return .punctuation;
        }
        s.pos += 1;
        while (s.pos < s.line.len and mem.findScalar(u8, "`>*_~-+[]()!", s.peek()) == null) s.pos += 1;
        return .plain;
    }

    fn html(s: *Scanner, lang: Language) ?TokenKind {
        if (s.starts("<!--")) {
            s.pos += 4;
            s.st.carry = .html_comment;
            return s.resumeCarry();
        }
        if (s.peek() == '<') {
            var i = s.pos + 1;
            const closing = i < s.line.len and s.line[i] == '/';
            if (i < s.line.len and (s.line[i] == '/' or s.line[i] == '!' or s.line[i] == '?')) i += 1;
            if (i < s.line.len and ascii.isAlphabetic(s.line[i])) {
                const name_start = i;
                while (i < s.line.len and (identPart(s.line[i]) or s.line[i] == '-' or s.line[i] == ':')) : (i += 1) {}
                const tag_name = s.line[name_start..i];
                s.pos = i;
                s.st.html_tag = true;
                if (isHtmlLike(lang) and !closing) {
                    if (ascii.eqlIgnoreCase(tag_name, "script")) {
                        s.st.html_tag_kind = .script;
                    } else if (ascii.eqlIgnoreCase(tag_name, "style")) {
                        s.st.html_tag_kind = .style;
                    } else {
                        s.st.html_tag_kind = .none;
                    }
                } else {
                    s.st.html_tag_kind = .none;
                }
                return .keyword;
            }
        }
        if (s.st.html_tag) {
            if (s.starts("/>") or s.starts("?>") or s.peek() == '>') {
                const self_closing = s.peek() == '/' or s.peek() == '?';
                s.pos += if (self_closing) @as(usize, 2) else 1;
                s.st.html_tag = false;
                if (isHtmlLike(lang)) {
                    if (!self_closing and s.st.html_tag_kind != .none) s.st.html_embed = s.st.html_tag_kind;
                    s.st.html_tag_kind = .none;
                }
                return .punctuation;
            }
            if (identStart(s.peek()) or ((lang == .vue or lang == .svelte) and (s.peek() == '@' or s.peek() == ':' or s.peek() == '#'))) {
                s.pos += 1;
                while (s.pos < s.line.len and (identPart(s.peek()) or s.peek() == '-' or s.peek() == ':' or s.peek() == '.')) s.pos += 1;
                return .property;
            }
        } else if (isHtmlLike(lang)) {
            s.pos += 1;
            while (s.pos < s.line.len and s.peek() != '<') s.pos += 1;
            return .plain;
        }
        return null;
    }

    fn comment(s: *Scanner, lang: Language) ?TokenKind {
        if (slashComment(lang) and s.starts("//")) return s.rest(.comment);
        if (blockSlashComment(lang) and s.starts("/*")) {
            s.st.carry = .{ .block_comment = 1 };
            s.pos += 2;
            return s.resumeCarry();
        }
        if (lang == .powershell and s.starts("<#")) {
            s.st.carry = .powershell_comment;
            s.pos += 2;
            return s.resumeCarry();
        }
        if (lang == .haskell and s.starts("{-")) {
            s.st.carry = .{ .haskell_comment = 1 };
            s.pos += 2;
            return s.resumeCarry();
        }
        if ((lang == .ocaml or lang == .fsharp) and s.starts("(*")) {
            s.st.carry = .{ .ml_comment = 1 };
            s.pos += 2;
            return s.resumeCarry();
        }
        if (lang == .lua and s.starts("--")) {
            if (s.pos + 2 < s.line.len and s.line[s.pos + 2] == '[') {
                const eqs = run(s.line, s.pos + 3, '=');
                if (eqs <= 255 and s.pos + 3 + eqs < s.line.len and s.line[s.pos + 3 + eqs] == '[') {
                    s.pos += 4 + eqs;
                    s.st.carry = .{ .lua_comment = @intCast(eqs) };
                    return s.resumeCarry();
                }
            }
            return s.rest(.comment);
        }
        if ((lang == .sql or lang == .haskell) and s.starts("--")) return s.rest(.comment);
        if (lang == .mermaid and s.starts("%%")) return s.rest(.comment);
        if (lang == .erlang and s.peek() == '%') return s.rest(.comment);
        if ((lang == .clojure or lang == .assembly) and s.peek() == ';') return s.rest(.comment);
        if (s.peek() == '#') switch (lang) {
            .sh, .yaml => {
                if (s.pos == 0 or ascii.isWhitespace(s.line[s.pos - 1]) or (lang == .sh and mem.findScalar(u8, ";(|&", s.line[s.pos - 1]) != null)) return s.rest(.comment);
            },
            .powershell, .python, .toml, .ruby, .perl, .r, .elixir, .nix, .graphql, .hcl, .cmake, .makefile, .dockerfile, .php, .assembly => return s.rest(.comment),
            .c, .cpp, .objc, .csharp, .shader => {
                s.pos = skipSpace(s.line, s.pos + 1);
                while (s.pos < s.line.len and identPart(s.peek())) s.pos += 1;
                return .keyword;
            },
            else => {},
        };
        return null;
    }

    fn lifetime(s: *const Scanner) bool {
        var i = s.pos + 1;
        if (i == s.line.len or !identStart(s.line[i])) return false;
        while (i < s.line.len and identPart(s.line[i])) : (i += 1) {}
        return i == s.line.len or s.line[i] != '\'';
    }
    fn hasBackticks(s: *const Scanner, lang: Language) bool {
        _ = s;
        return switch (lang) {
            .go, .javascript, .typescript, .tsx, .jsx, .sh, .sql, .ruby, .php, .kotlin, .swift => true,
            else => false,
        };
    }
    fn triple(s: *const Scanner, ch: u8) bool {
        return s.line.len - s.pos >= 3 and s.line[s.pos + 1] == ch and s.line[s.pos + 2] == ch;
    }
    fn quote(s: *Scanner, lang: Language, ch: u8) TokenKind {
        var q = Quote{ .char = ch };
        if (s.triple(ch) and switch (lang) {
            .python, .toml, .kotlin, .scala, .groovy, .swift, .dart, .elixir, .java, .csharp => true,
            else => false,
        }) {
            q.width = 3;
            q.multiline = true;
        }
        if ((lang == .go and ch == '`') or s.st.html_tag or (lang == .toml and ch == '\'') or lang == .sql or (lang == .yaml and ch == '\'') or (lang == .sh and ch == '\'')) q.escape = 0;
        if (lang == .powershell) q.escape = if (ch == '\'') 0 else '`';
        q.double_escape = lang == .sql or (ch == '\'' and (lang == .powershell or lang == .yaml));
        q.multiline = q.multiline or ch == '`' or s.st.html_tag or switch (lang) {
            .sh, .powershell, .sql, .yaml, .rust, .php, .ruby, .nix, .hcl => true,
            else => false,
        };
        s.pos += q.width;
        s.st.carry = .{ .quote = q };
        _ = s.resumeCarry();
        const after = skipSpace(s.line, s.pos);
        if (s.st.carry == .normal and after < s.line.len and
            (((lang == .json or lang == .yaml) and s.line[after] == ':') or (lang == .toml and s.line[after] == '='))) return .property;
        return .string;
    }
    fn specialString(s: *Scanner, lang: Language) ?TokenKind {
        const start = s.pos;
        if (lang == .zig and s.starts("\\\\")) return s.rest(.string);
        if (lang == .nix and s.starts("''")) {
            s.pos += 2;
            s.st.carry = .nix_string;
            return s.resumeCarry();
        }
        if (lang == .lua and s.peek() == '[') {
            const eqs = run(s.line, start + 1, '=');
            if (eqs <= 255 and start + 1 + eqs < s.line.len and s.line[start + 1 + eqs] == '[') {
                s.pos = start + 2 + eqs;
                s.st.carry = .{ .lua_string = @intCast(eqs) };
                return s.resumeCarry();
            }
        }
        if (lang == .powershell and (s.starts("@\"") or s.starts("@'")) and skipSpace(s.line, start + 2) == s.line.len) {
            s.st.carry = .{ .here_string = s.line[start + 1] };
            return s.rest(.string);
        }
        if (lang == .rust) {
            var i = start;
            if (s.starts("br") or s.starts("cr")) i += 1;
            if (s.line[i] == 'r') {
                i += 1;
                const n = run(s.line, i, '#');
                i += n;
                if (n <= 255 and i < s.line.len and s.line[i] == '"') {
                    s.pos = i + 1;
                    s.st.carry = .{ .rust_raw = @intCast(n) };
                    return s.resumeCarry();
                }
            }
        }
        if (lang == .cpp) {
            for ([_][]const u8{ "R\"", "u8R\"", "uR\"", "UR\"", "LR\"" }) |prefix| {
                if (!s.starts(prefix)) continue;
                const begin = start + prefix.len;
                var i = begin;
                while (i < s.line.len and i - begin <= 16) : (i += 1) {
                    const ch = s.line[i];
                    if (ch == '(') {
                        var delimiter = CppDelimiter{ .len = @intCast(i - begin) };
                        @memcpy(delimiter.bytes[0..delimiter.len], s.line[begin..i]);
                        s.st.carry = .{ .cpp_raw = delimiter };
                        s.pos = i + 1;
                        return s.resumeCarry();
                    }
                    if (ch <= ' ' or ch == ')' or ch == '\\') break;
                }
            }
        }
        if ((lang == .python or lang == .dart) and mem.findScalar(u8, "rRuUbBfF", s.peek()) != null) {
            var i = start + 1;
            if (lang == .python and i < s.line.len and mem.findScalar(u8, "rRbBfF", s.line[i]) != null) i += 1;
            if (i < s.line.len and (s.line[i] == '"' or s.line[i] == '\'')) {
                s.pos = i;
                return s.quote(lang, s.peek());
            }
        }
        return null;
    }
    fn identifier(s: *Scanner, lang: Language) TokenKind {
        const start = s.pos;
        s.pos += 1;
        const hyphens = switch (lang) {
            .powershell, .css, .scss, .yaml, .toml, .clojure, .nix, .makefile => true,
            else => false,
        };
        while (s.pos < s.line.len and (identPart(s.peek()) or (hyphens and s.peek() == '-'))) s.pos += 1;
        if ((lang == .ruby or lang == .elixir or lang == .clojure) and s.pos < s.line.len and (s.peek() == '?' or s.peek() == '!')) s.pos += 1;
        const w = s.line[start..s.pos];
        const after = skipSpace(s.line, s.pos);
        const next_ch = if (after < s.line.len) s.line[after] else 0;
        if (((lang == .css or lang == .scss or lang == .yaml) and next_ch == ':') or
            ((lang == .toml or lang == .hcl or lang == .nix) and (next_ch == '=' or (lang == .toml and next_ch == '.'))) or
            (((lang == .jsx or lang == .tsx or lang == .typescript or lang == .javascript) and start != 0) and s.line[start - 1] == '.'))
        {
            return .property;
        }
        if ((lang == .makefile or lang == .assembly) and start == s.indent and next_ch == ':' and !mem.startsWith(u8, s.line[after..], ":=")) return .func;
        if (lang == .makefile and start == s.indent and (next_ch == '=' or mem.startsWith(u8, s.line[after..], ":=") or mem.startsWith(u8, s.line[after..], "?=") or mem.startsWith(u8, s.line[after..], "+="))) return .property;
        if (keyword(lang, w)) return .keyword;
        if (typeName(lang, w)) return .type_name;
        if (next_ch == '(' or (lang == .powershell and mem.findScalar(u8, w, '-') != null)) return .func;
        if (lang == .sh and start == s.indent) return .func;
        if (lang == .dockerfile and start == s.indent) return .keyword;
        return .plain;
    }
    fn number(s: *Scanner) TokenKind {
        const start = s.pos;
        const hex = s.starts("0x") or s.starts("0X");
        const binary = s.starts("0b") or s.starts("0B");
        const octal = s.starts("0o") or s.starts("0O");
        if (hex or binary or octal) s.pos += 2;
        const base: u8 = if (hex) 16 else if (binary) 2 else if (octal) 8 else 10;
        s.digits(base);
        if (!binary and !octal and s.peek() == '.' and !s.starts("..")) {
            s.pos += 1;
            s.digits(base);
        }
        if ((hex and ascii.toLower(s.peek()) == 'p') or (base == 10 and ascii.toLower(s.peek()) == 'e')) {
            var exp = s.pos + 1;
            if (exp < s.line.len and (s.line[exp] == '+' or s.line[exp] == '-')) exp += 1;
            if (exp < s.line.len and ascii.isDigit(s.line[exp])) {
                s.pos = exp;
                s.digits(10);
            }
        }
        std.debug.assert(s.pos > start);
        return .number;
    }
    fn digits(s: *Scanner, base: u8) void {
        while (s.pos < s.line.len) {
            const ch = s.peek();
            const valid = switch (base) {
                2 => ch == '0' or ch == '1',
                8 => ch >= '0' and ch <= '7',
                16 => ascii.isHex(ch),
                else => ascii.isDigit(ch),
            };
            if (!valid and ch != '_') break;
            s.pos += 1;
        }
    }
};

const Expected = struct { text: []const u8, kind: TokenKind };

// Check byte coverage even when a fixture only specifies its significant tokens.
fn checkLine(lang: Language, state: *LineState, source: []const u8, expected: []const Expected) !void {
    const tokens = try tokenizeLine(std.testing.allocator, lang, source, state);
    defer std.testing.allocator.free(tokens);
    var end: usize = 0;
    var match: usize = 0;
    for (tokens) |token| {
        try std.testing.expectEqual(end, token.start);
        try std.testing.expect(token.len > 0 and token.len <= source.len - end);
        end += token.len;
        const piece = source[token.start..end];
        if (match < expected.len and mem.eql(u8, piece, expected[match].text)) {
            try std.testing.expectEqual(expected[match].kind, token.kind);
            match += 1;
        }
    }
    try std.testing.expectEqual(source.len, end);
    try std.testing.expectEqual(expected.len, match);
}

test "language tags and real file extensions" {
    const cases = [_]struct { []const u8, Language }{
        .{ "sources/frontend/App.TSX", .tsx },
        .{ "C:\\path to\\main.zig", .zig },
        .{ ".cpp", .cpp },
        .{ " {.JSX}", .jsx },
        .{ "typescript linenos", .typescript },
        .{ "notes.unknown", .plain },
        .{ "dialog.psm1", .powershell },
        .{ "readme.MD", .markdown },
        .{ "timeline.d.ts", .typescript },
        .{ "feature.patch", .diff },
        .{ "workflow.YML", .yaml },
        .{ "shell", .sh },
        .{ "c++", .cpp },
        .{ "Dockerfile", .dockerfile },
        .{ "deploy/Dockerfile.prod", .dockerfile },
        .{ "Makefile", .makefile },
        .{ "packaging/CMakeLists.txt", .cmake },
        .{ "flake.nix", .nix },
        .{ "go.mod", .gomod },
        .{ ".env.local", .ini },
        .{ ".gitignore", .ini },
        .{ "src/App.vue", .vue },
        .{ "src/Counter.svelte", .svelte },
        .{ "styles/theme.scss", .scss },
        .{ "shaders/blur.metal", .shader },
        .{ "shaders/quad.frag", .shader },
        .{ "Main.java", .java },
        .{ "App.kt", .kotlin },
        .{ "Program.cs", .csharp },
        .{ "ContentView.swift", .swift },
        .{ "schema.graphql", .graphql },
        .{ "service.proto", .proto },
        .{ "infra/main.tf", .hcl },
        .{ "script.lua", .lua },
        .{ "lib/app.ex", .elixir },
        .{ "Token.sol", .solidity },
        .{ "build.bat", .batch },
        .{ "server.log", .log },
        .{ "paper.tex", .latex },
        .{ "Gemfile", .ruby },
        .{ "Jenkinsfile", .groovy },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], normalizeLanguage(case[0]));
}

test "Zig keywords integer types operators numbers comments and multiline literals" {
    var state: LineState = .{};
    try checkLine(.zig, &state, "pub fn 值(x: u17) usize { return x+0xff; } // end", &.{
        .{ .text = "pub", .kind = .keyword },     .{ .text = "fn", .kind = .keyword },
        .{ .text = "值", .kind = .func },
        .{ .text = "(", .kind = .punctuation },   .{ .text = "u17", .kind = .type_name },
        .{ .text = "usize", .kind = .type_name }, .{ .text = "return", .kind = .keyword },
        .{ .text = "+", .kind = .operator },      .{ .text = "0xff", .kind = .number },
        .{ .text = "// end", .kind = .comment },
    });
    try checkLine(.zig, &state, "const std = @import(\"std\");", &.{
        .{ .text = "const", .kind = .keyword }, .{ .text = "@import", .kind = .func }, .{ .text = "\"std\"", .kind = .string },
    });
    try checkLine(.zig, &state, "    \\\\text // literal", &.{.{ .text = "\\\\text // literal", .kind = .string }});
}

test "Go block comments and backtick strings resume on later lines" {
    var state: LineState = .{};
    try checkLine(.go, &state, "func code(x int) /* first", &.{ .{ .text = "func", .kind = .keyword }, .{ .text = "int", .kind = .type_name }, .{ .text = "/* first", .kind = .comment } });
    try checkLine(.go, &state, "last */ { return `line", &.{ .{ .text = "last */", .kind = .comment }, .{ .text = "return", .kind = .keyword }, .{ .text = "`line", .kind = .string } });
    try checkLine(.go, &state, "/*literal*/` }", &.{ .{ .text = "/*literal*/`", .kind = .string }, .{ .text = "}", .kind = .punctuation } });
    try std.testing.expect(state.carry == .normal);
}

test "JavaScript TypeScript JSX and TSX" {
    var state: LineState = .{};
    try checkLine(.typescript, &state, "const value: number = 1.5e-2+f();", &.{ .{ .text = "const", .kind = .keyword }, .{ .text = "number", .kind = .type_name }, .{ .text = "1.5e-2", .kind = .number }, .{ .text = "+", .kind = .operator }, .{ .text = "f", .kind = .func } });
    try checkLine(.javascript, &state, "let s = `a", &.{ .{ .text = "let", .kind = .keyword }, .{ .text = "`a", .kind = .string } });
    try checkLine(.javascript, &state, "b`; // ok", &.{ .{ .text = "b`", .kind = .string }, .{ .text = "// ok", .kind = .comment } });
    for ([_]Language{ .jsx, .tsx }) |lang| try checkLine(lang, &state, "return <Widget data-id=\"id\"/>;", &.{ .{ .text = "return", .kind = .keyword }, .{ .text = "<Widget", .kind = .keyword }, .{ .text = "data-id", .kind = .property }, .{ .text = "\"id\"", .kind = .string } });
}

test "Python triple quotes and incomplete ordinary literals" {
    var state: LineState = .{};
    try checkLine(.python, &state, "def f() -> str: return r'''raw", &.{ .{ .text = "def", .kind = .keyword }, .{ .text = "f", .kind = .func }, .{ .text = "str", .kind = .type_name }, .{ .text = "r'''raw", .kind = .string } });
    try checkLine(.python, &state, "next''' # note", &.{ .{ .text = "next'''", .kind = .string }, .{ .text = "# note", .kind = .comment } });
    try checkLine(.python, &state, "'x", &.{.{ .text = "'x", .kind = .string }});
    try checkLine(.python, &state, "print()", &.{.{ .text = "print", .kind = .func }});
}

test "Rust nested comments, lifetimes and raw delimiter lengths" {
    var state: LineState = .{};
    try checkLine(.rust, &state, "fn f<'a>() { /* /*", &.{ .{ .text = "'", .kind = .punctuation }, .{ .text = "/* /*", .kind = .comment } });
    try checkLine(.rust, &state, "*/ still */ br##\"text", &.{ .{ .text = "*/ still */", .kind = .comment }, .{ .text = "br##\"text", .kind = .string } });
    try checkLine(.rust, &state, "\"# still\"##; let c='é';", &.{ .{ .text = "\"# still\"##", .kind = .string }, .{ .text = "let", .kind = .keyword }, .{ .text = "'é'", .kind = .string } });
}

test "C and C++ raw delimiters" {
    var state: LineState = .{};
    try checkLine(.c, &state, "#include \"x.h\"", &.{ .{ .text = "#include", .kind = .keyword }, .{ .text = "\"x.h\"", .kind = .string } });
    try checkLine(.cpp, &state, "const char *s = u8R\"end(foo", &.{ .{ .text = "const", .kind = .keyword }, .{ .text = "char", .kind = .type_name }, .{ .text = "u8R\"end(foo", .kind = .string } });
    try checkLine(.cpp, &state, ")en\"x)end\"; // done", &.{ .{ .text = ")en\"x)end\"", .kind = .string }, .{ .text = "// done", .kind = .comment } });
}

test "JSON, JSONC, YAML and TOML keys and scalars" {
    var state: LineState = .{};
    try checkLine(.json, &state, "{\"a\\\"b\" : true, \"len\": 1e3} // jsonc", &.{ .{ .text = "\"a\\\"b\"", .kind = .property }, .{ .text = "true", .kind = .keyword }, .{ .text = "\"len\"", .kind = .property }, .{ .text = "1e3", .kind = .number }, .{ .text = "// jsonc", .kind = .comment } });
    try checkLine(.yaml, &state, "message: |-", &.{ .{ .text = "message", .kind = .property }, .{ .text = "|-", .kind = .string } });
    try checkLine(.yaml, &state, "  line # literal", &.{.{ .text = "  line # literal", .kind = .string }});
    try checkLine(.yaml, &state, "valid: true # tail", &.{ .{ .text = "true", .kind = .keyword }, .{ .text = "# tail", .kind = .comment } });
    try checkLine(.toml, &state, "color-name = '''init", &.{ .{ .text = "color-name", .kind = .property }, .{ .text = "'''init", .kind = .string } });
    try checkLine(.toml, &state, "end''' # rest", &.{ .{ .text = "end'''", .kind = .string }, .{ .text = "# rest", .kind = .comment } });
}

test "SQL, shell, and PowerShell quoting and comments" {
    var state: LineState = .{};
    try checkLine(.sql, &state, "Select 'it''s' FROM data -- rest", &.{ .{ .text = "Select", .kind = .keyword }, .{ .text = "'it''s'", .kind = .string }, .{ .text = "FROM", .kind = .keyword }, .{ .text = "-- rest", .kind = .comment } });
    try checkLine(.sh, &state, "echo \"$HOME\" # dir", &.{ .{ .text = "echo", .kind = .func }, .{ .text = "\"$HOME\"", .kind = .string }, .{ .text = "# dir", .kind = .comment } });
    try checkLine(.powershell, &state, "IF ($env:Path) { Get-Item 'a''b' <# doc", &.{ .{ .text = "IF", .kind = .keyword }, .{ .text = "$env:Path", .kind = .property }, .{ .text = "Get-Item", .kind = .func }, .{ .text = "'a''b'", .kind = .string }, .{ .text = "<# doc", .kind = .comment } });
    try checkLine(.powershell, &state, "#> }", &.{.{ .text = "#>", .kind = .comment }});
    try checkLine(.powershell, &state, "$msg = @'", &.{.{ .text = "@'", .kind = .string }});
    try checkLine(.powershell, &state, "# body", &.{.{ .text = "# body", .kind = .string }});
    try checkLine(.powershell, &state, "'@; return", &.{ .{ .text = "'@", .kind = .string }, .{ .text = "return", .kind = .keyword } });
}

test "HTML, Vue SFC embedded script/style, and CSS/SCSS" {
    var state: LineState = .{};
    try checkLine(.html, &state, "<!-- ignore", &.{.{ .text = "<!-- ignore", .kind = .comment }});
    try checkLine(.html, &state, "--> <span title=\"line", &.{ .{ .text = "-->", .kind = .comment }, .{ .text = "<span", .kind = .keyword }, .{ .text = "title", .kind = .property }, .{ .text = "\"line", .kind = .string } });
    try checkLine(.html, &state, "two\">text</span>", &.{ .{ .text = "two\"", .kind = .string }, .{ .text = "text", .kind = .plain }, .{ .text = "</span", .kind = .keyword } });
    try checkLine(.css, &state, ".rule { background-color: #1aff3e; }", &.{ .{ .text = "background-color", .kind = .property }, .{ .text = "#1aff3e", .kind = .number } });

    var vue_state: LineState = .{};
    try checkLine(.vue, &vue_state, "<script lang=\"ts\">", &.{ .{ .text = "<script", .kind = .keyword }, .{ .text = "lang", .kind = .property }, .{ .text = "\"ts\"", .kind = .string } });
    try checkLine(.vue, &vue_state, "const count: number = 42;", &.{ .{ .text = "const", .kind = .keyword }, .{ .text = "number", .kind = .type_name }, .{ .text = "42", .kind = .number } });
    try checkLine(.vue, &vue_state, "</script>", &.{.{ .text = "</script", .kind = .keyword }});
    try checkLine(.vue, &vue_state, "<style lang=\"scss\">", &.{.{ .text = "<style", .kind = .keyword }});
    try checkLine(.vue, &vue_state, "$accent: #38bdf8; // sky", &.{ .{ .text = "$accent", .kind = .property }, .{ .text = "#38bdf8", .kind = .number }, .{ .text = "// sky", .kind = .comment } });
    try checkLine(.vue, &vue_state, "</style>", &.{.{ .text = "</style", .kind = .keyword }});
    try std.testing.expectEqual(HtmlEmbed.none, vue_state.html_embed);
}

test "Extended languages: JVM, Swift, C#, Nix, Lua, Shaders, Dockerfile, Makefile, INI, Log" {
    var state: LineState = .{};
    try checkLine(.java, &state, "@Override public String run(int n) {", &.{ .{ .text = "@Override", .kind = .property }, .{ .text = "public", .kind = .keyword }, .{ .text = "String", .kind = .type_name }, .{ .text = "run", .kind = .func }, .{ .text = "int", .kind = .type_name } });
    try checkLine(.swift, &state, "@MainActor func load() -> Bool { /* /* nested */ */ return true }", &.{ .{ .text = "@MainActor", .kind = .property }, .{ .text = "func", .kind = .keyword }, .{ .text = "load", .kind = .func }, .{ .text = "Bool", .kind = .type_name }, .{ .text = "/* /* nested */ */", .kind = .comment }, .{ .text = "return", .kind = .keyword }, .{ .text = "true", .kind = .keyword } });
    try checkLine(.csharp, &state, "var p = @\"C:\\tmp\"; // path", &.{ .{ .text = "var", .kind = .keyword }, .{ .text = "@\"C:\\tmp\"", .kind = .string }, .{ .text = "// path", .kind = .comment } });
    try checkLine(.nix, &state, "let msg = ''hello", &.{ .{ .text = "let", .kind = .keyword }, .{ .text = "msg", .kind = .property }, .{ .text = "''hello", .kind = .string } });
    try checkLine(.nix, &state, "world''; in msg # ok", &.{ .{ .text = "world''", .kind = .string }, .{ .text = "in", .kind = .keyword }, .{ .text = "# ok", .kind = .comment } });
    try checkLine(.lua, &state, "--[[ multi", &.{.{ .text = "--[[ multi", .kind = .comment }});
    try checkLine(.lua, &state, "end ]] local x = 1", &.{ .{ .text = "end ]]", .kind = .comment }, .{ .text = "local", .kind = .keyword }, .{ .text = "1", .kind = .number } });
    try checkLine(.shader, &state, "#version 450\n", &.{ .{ .text = "#version", .kind = .keyword }, .{ .text = "450", .kind = .number } });
    try checkLine(.shader, &state, "layout(location = 0) out vec4 fragColor;", &.{ .{ .text = "layout", .kind = .keyword }, .{ .text = "location", .kind = .keyword }, .{ .text = "out", .kind = .keyword }, .{ .text = "vec4", .kind = .type_name } });
    try checkLine(.dockerfile, &state, "FROM alpine:3.20 AS builder # base", &.{ .{ .text = "FROM", .kind = .keyword }, .{ .text = "AS", .kind = .keyword }, .{ .text = "# base", .kind = .comment } });
    try checkLine(.makefile, &state, "build: $(SRC) # target", &.{ .{ .text = "build", .kind = .func }, .{ .text = "$(SRC)", .kind = .property }, .{ .text = "# target", .kind = .comment } });
    try checkLine(.ini, &state, "[server]", &.{.{ .text = "[server]", .kind = .keyword }});
    try checkLine(.ini, &state, "API_PORT = 8080 # port", &.{ .{ .text = "API_PORT", .kind = .property }, .{ .text = "8080", .kind = .number }, .{ .text = "# port", .kind = .comment } });
    try checkLine(.log, &state, "2026-12-18T14:13:15Z ERROR failed status=500", &.{ .{ .text = "2026-12-18T14:13:15Z", .kind = .comment }, .{ .text = "ERROR", .kind = .diff_del }, .{ .text = "status", .kind = .property }, .{ .text = "500", .kind = .number } });
    try checkLine(.batch, &state, "REM build script", &.{.{ .text = "REM build script", .kind = .comment }});
    try checkLine(.batch, &state, "set PATH=%USERPROFILE%\\bin", &.{ .{ .text = "set", .kind = .keyword }, .{ .text = "%USERPROFILE%", .kind = .property } });
    try checkLine(.haskell, &state, "{- nested {- inner -}", &.{.{ .text = "{- nested {- inner -}", .kind = .comment }});
    try checkLine(.haskell, &state, "-} main :: IO ()", &.{ .{ .text = "-}", .kind = .comment }, .{ .text = "IO", .kind = .type_name } });
}

test "Diff metadata and Markdown fences" {
    var state: LineState = .{};
    for ([_]Expected{ .{ .text = "+++ b/src", .kind = .keyword }, .{ .text = "@@ -1 +1 @@", .kind = .diff_hunk }, .{ .text = "-before", .kind = .diff_del }, .{ .text = "+after", .kind = .diff_add } }) |line| try checkLine(.diff, &state, line.text, &.{line});
    try checkLine(.markdown, &state, "# News", &.{.{ .text = "# News", .kind = .keyword }});
    try checkLine(.markdown, &state, "``path`name``", &.{.{ .text = "``path`name``", .kind = .string }});
    try checkLine(.markdown, &state, "~~~go", &.{.{ .text = "~~~go", .kind = .keyword }});
    try checkLine(.markdown, &state, "var x = `raw", &.{ .{ .text = "var", .kind = .keyword }, .{ .text = "`raw", .kind = .string } });
    try checkLine(.markdown, &state, "~~~~", &.{.{ .text = "~~~~", .kind = .keyword }});
    try std.testing.expect(state.fence == null and state.carry == .normal);
}

test "LineState survives empty lines and tokenizeLineInto reuses the caller's list" {
    var state: LineState = .{};
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(std.testing.allocator);
    try tokenizeLineInto(std.testing.allocator, .go, "/*", &state, &tokens);
    try tokenizeLineInto(std.testing.allocator, .go, "", &state, &tokens);
    try tokenizeLineInto(std.testing.allocator, .go, "*/", &state, &tokens);
    try std.testing.expectEqual(@as(usize, 2), tokens.items.len);
    try std.testing.expectEqual(@as(usize, 0), tokens.items[1].start);
    try std.testing.expectEqual(TokenKind.comment, tokens.items[1].kind);
    try std.testing.expect(state.carry == .normal);
}

test "advanceLineState matches tokenizeLine state across multiline constructs with zero allocations" {
    const samples = [_]struct { lang: Language, lines: []const []const u8 }{
        .{ .lang = .rust, .lines = &.{ "/* outer /* nested", "still comment */", "still outer */ let s = r#\"raw", "end\"#;" } },
        .{ .lang = .python, .lines = &.{ "x = \"\"\"hello", "multiline", "\"\"\" + 1" } },
        .{ .lang = .markdown, .lines = &.{ "```go", "/* block", "comment */", "```", "plain" } },
        .{ .lang = .yaml, .lines = &.{ "desc: |", "  line 1", "  line 2", "next: true" } },
    };
    for (samples) |case| {
        var st_tok: LineState = .{};
        var st_adv: LineState = .{};
        for (case.lines) |line| {
            const toks = try tokenizeLine(std.testing.allocator, case.lang, line, &st_tok);
            std.testing.allocator.free(toks);
            advanceLineState(case.lang, line, &st_adv);
            try std.testing.expect(std.meta.eql(st_tok, st_adv));
        }
    }
}
