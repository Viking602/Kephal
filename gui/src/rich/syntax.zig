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
    typescript,
    javascript,
    tsx,
    jsx,
    python,
    rust,
    c,
    cpp,
    json,
    yaml,
    toml,
    sql,
    sh,
    powershell,
    html,
    css,
    diff,
    markdown,
};

/// Accepts filenames, extensions, and the first word of a fence info string.
pub fn normalizeLanguage(name: []const u8) Language {
    var key = mem.trim(u8, name, " \t\r\n{}");
    if (mem.findAny(u8, key, " \t{")) |space| {
        const info_language = languageAlias(mem.trimStart(u8, key[0..space], "."));
        if (info_language != .plain) return info_language;
    }
    if (mem.findLastAny(u8, key, "/\\")) |slash| key = key[slash + 1 ..];
    if (mem.findScalarLast(u8, key, '.')) |dot| key = key[dot + 1 ..];
    return languageAlias(key);
}

fn languageAlias(key: []const u8) Language {
    const Alias = struct { []const u8, Language };
    for ([_]Alias{
        .{ "zig", .zig },               .{ "zon", .zig },         .{ "go", .go },                 .{ "golang", .go },
        .{ "typescript", .typescript }, .{ "ts", .typescript },   .{ "mts", .typescript },        .{ "cts", .typescript },
        .{ "javascript", .javascript }, .{ "js", .javascript },   .{ "mjs", .javascript },        .{ "cjs", .javascript },
        .{ "jsx", .jsx },               .{ "tsx", .tsx },         .{ "py", .python },             .{ "python", .python },
        .{ "python3", .python },        .{ "rs", .rust },         .{ "rust", .rust },             .{ "c", .c },
        .{ "h", .c },                   .{ "cpp", .cpp },         .{ "c++", .cpp },               .{ "cxx", .cpp },
        .{ "cc", .cpp },                .{ "hpp", .cpp },         .{ "hh", .cpp },                .{ "hxx", .cpp },
        .{ "json", .json },             .{ "jsonl", .json },      .{ "yml", .yaml },              .{ "yaml", .yaml },
        .{ "toml", .toml },             .{ "sql", .sql },         .{ "sh", .sh },                 .{ "bash", .sh },
        .{ "zsh", .sh },                .{ "shell", .sh },        .{ "ps1", .powershell },        .{ "psm1", .powershell },
        .{ "psd1", .powershell },       .{ "pwsh", .powershell }, .{ "powershell", .powershell }, .{ "htm", .html },
        .{ "html", .html },             .{ "xml", .html },        .{ "css", .css },               .{ "patch", .diff },
        .{ "diff", .diff },             .{ "md", .markdown },     .{ "markdown", .markdown },     .{ "mdown", .markdown },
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
const Carry = union(enum) {
    normal,
    block_comment: usize,
    html_comment,
    powershell_comment,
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
            @setEvalBranchQuota(2000 + 16 * words.len);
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
        .javascript, .typescript, .tsx, .jsx => known(w, "abstract accessor as assert asserts async await break case catch class const constructor continue debugger declare default delete do else enum export extends false finally for from function get if implements import in infer instanceof interface keyof let namespace new null of override package private protected public readonly return satisfies set static super switch this throw true try type typeof undefined using var void while with yield"),
        .python => known(w, "False None True and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield"),
        .rust => known(w, "Self as async await break const continue crate dyn else enum extern false fn for if impl in let loop macro_rules match mod move mut pub ref return self static struct super trait true type union unsafe use where while yield"),
        .c, .cpp => known(w, "alignas alignof asm auto break case catch class co_await co_return co_yield concept const consteval constexpr constinit const_cast continue decltype default delete do dynamic_cast else enum explicit export extern false for friend goto if inline mutable namespace new noexcept nullptr operator override private protected public register reinterpret_cast requires return sizeof static static_assert static_cast struct switch template this thread_local throw true try typedef typeid typename union using virtual volatile while"),
        .json => known(w, "false null true"),
        .toml, .yaml => knownFold(w, "true false null"),
        .sql => knownFold(w, "add all alter and any as asc begin between by cascade case cast check column commit constraint create cross current_date database default delete desc distinct drop else end except exists false fetch foreign from full group having in index inner insert intersect into is join left like limit natural not null offset on or order outer over partition primary references returning right rollback row select set table then true union unique update using values view when where with"),
        .sh => known(w, "break case continue do done elif else esac export fi for function if in local readonly return select then time until while"),
        .powershell => knownFold(w, "begin break catch class continue data do dynamicparam else elseif end enum exit filter finally for foreach from function if in param process return switch throw trap try until using while"),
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
        .rust => known(w, "bool char f32 f64 i8 i16 i32 i64 i128 isize str u8 u16 u32 u64 u128 usize"),
        .c, .cpp => known(w, "bool char char16_t char32_t double float int int8_t int16_t int32_t int64_t long short signed size_t unsigned uint8_t uint16_t uint32_t uint64_t void wchar_t"),
        .sql => knownFold(w, "bigint blob boolean char date datetime decimal float int integer numeric real smallint text time timestamp varchar"),
        .powershell => knownFold(w, "array bool byte char datetime decimal double float hashtable int long object string switch void"),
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
        .c, .cpp, .go, .rust, .javascript, .typescript, .jsx, .tsx, .zig => true,
        else => false,
    };
}

const Scanner = struct {
    line: []const u8,
    indent: usize,
    pos: usize = 0,
    lang: Language,
    st: LineState,
    whole_line: ?TokenKind = null,

    fn starts(s: *const Scanner, prefix: []const u8) bool {
        return mem.startsWith(u8, s.line[s.pos..], prefix);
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
    fn resumeCarry(s: *Scanner) TokenKind {
        switch (s.st.carry) {
            .normal => unreachable,
            .yaml_scalar => return s.rest(.string),
            .html_comment => return s.until("-->", .comment),
            .powershell_comment => return s.until("#>", .comment),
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
                while (s.pos < s.line.len) {
                    if (s.starts("*/")) {
                        s.pos += 2;
                        depth -= 1;
                        if (depth == 0) break;
                    } else if (s.lang == .rust and s.starts("/*")) {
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
        const ch = s.peek();
        if (ascii.isWhitespace(ch)) {
            s.pos = skipSpace(s.line, s.pos);
            return .plain;
        }
        if (s.lang == .markdown) return s.markdown();
        if (s.lang == .html or s.lang == .tsx or s.lang == .jsx) {
            if (s.html()) |kind| return kind;
        }
        if (s.comment()) |kind| return kind;
        if (s.specialString()) |kind| return kind;
        if (ch == '"' or ch == '\'' or (ch == '`' and s.hasBackticks())) {
            if (ch == '\'' and (s.lang == .json or (s.lang == .rust and s.lifetime()))) {
                s.pos += 1;
                return .punctuation;
            }
            return s.quote(ch);
        }
        if (ascii.isDigit(ch) or (ch == '.' and s.pos + 1 < s.line.len and ascii.isDigit(s.line[s.pos + 1]))) return s.number();
        if (identStart(ch)) return s.identifier();
        if (s.lang == .css and ch == '#' and s.pos + 1 < s.line.len and ascii.isHex(s.line[s.pos + 1])) {
            s.pos += 1;
            while (s.pos < s.line.len and ascii.isHex(s.peek())) s.pos += 1;
            return .number;
        }
        if ((s.lang == .powershell or s.lang == .sh) and ch == '$') {
            s.pos += 1;
            while (s.pos < s.line.len and (identPart(s.peek()) or (s.lang == .powershell and s.peek() == ':'))) s.pos += 1;
            return .property;
        }
        if (s.lang == .yaml and (ch == '|' or ch == '>')) {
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

    fn diffLine(s: *Scanner) TokenKind {
        const kind: TokenKind = if (s.starts("@@")) .diff_hunk else if (s.starts("diff --git ") or s.starts("--- ") or s.starts("+++ ") or s.starts("index ")) .keyword else if (s.peek() == '+') .diff_add else if (s.peek() == '-') .diff_del else .plain;
        return s.rest(kind);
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

    fn html(s: *Scanner) ?TokenKind {
        if (s.starts("<!--")) {
            s.pos += 4;
            s.st.carry = .html_comment;
            return s.resumeCarry();
        }
        if (s.peek() == '<') {
            var i = s.pos + 1;
            if (i < s.line.len and (s.line[i] == '/' or s.line[i] == '!')) i += 1;
            if (i < s.line.len and ascii.isAlphabetic(s.line[i])) {
                while (i < s.line.len and (identPart(s.line[i]) or s.line[i] == '-' or s.line[i] == ':')) : (i += 1) {}
                s.pos = i;
                s.st.html_tag = true;
                return .keyword;
            }
        }
        if (s.st.html_tag) {
            if (s.starts("/>") or s.peek() == '>') {
                s.pos += if (s.peek() == '/') @as(usize, 2) else 1;
                s.st.html_tag = false;
                return .punctuation;
            }
            if (identStart(s.peek())) {
                s.pos += 1;
                while (s.pos < s.line.len and (identPart(s.peek()) or s.peek() == '-' or s.peek() == ':')) s.pos += 1;
                return .property;
            }
        } else if (s.lang == .html) {
            s.pos += 1;
            while (s.pos < s.line.len and s.peek() != '<') s.pos += 1;
            return .plain;
        }
        return null;
    }
    fn comment(s: *Scanner) ?TokenKind {
        const slash = slashComment(s.lang);
        if (slash and s.starts("//")) return s.rest(.comment);
        if ((slash and s.lang != .zig or s.lang == .css or s.lang == .sql) and s.starts("/*")) {
            s.st.carry = .{ .block_comment = 1 };
            s.pos += 2;
            return s.resumeCarry();
        }
        if (s.lang == .powershell and s.starts("<#")) {
            s.st.carry = .powershell_comment;
            s.pos += 2;
            return s.resumeCarry();
        }
        if (s.lang == .sql and s.starts("--")) return s.rest(.comment);
        if (s.peek() == '#') switch (s.lang) {
            .sh, .yaml => {
                if (s.pos == 0 or ascii.isWhitespace(s.line[s.pos - 1]) or (s.lang == .sh and mem.findScalar(u8, ";(|&", s.line[s.pos - 1]) != null)) return s.rest(.comment);
            },
            .powershell, .python, .toml => return s.rest(.comment),
            .c, .cpp => {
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
    fn hasBackticks(s: *const Scanner) bool {
        return switch (s.lang) {
            .go, .javascript, .typescript, .tsx, .jsx, .sh, .sql => true,
            else => false,
        };
    }
    fn triple(s: *const Scanner, ch: u8) bool {
        return s.line.len - s.pos >= 3 and s.line[s.pos + 1] == ch and s.line[s.pos + 2] == ch;
    }
    fn quote(s: *Scanner, ch: u8) TokenKind {
        var q = Quote{ .char = ch };
        if ((s.lang == .python or s.lang == .toml) and s.triple(ch)) {
            q.width = 3;
            q.multiline = true;
        }
        if (s.lang == .go and ch == '`' or s.st.html_tag or s.lang == .toml and ch == '\'' or s.lang == .sql or s.lang == .yaml and ch == '\'' or s.lang == .sh and ch == '\'') q.escape = 0;
        if (s.lang == .powershell) q.escape = if (ch == '\'') 0 else '`';
        q.double_escape = s.lang == .sql or (ch == '\'' and (s.lang == .powershell or s.lang == .yaml));
        q.multiline = q.multiline or ch == '`' or s.st.html_tag or switch (s.lang) {
            .sh, .powershell, .sql, .yaml, .rust => true,
            else => false,
        };
        s.pos += q.width;
        s.st.carry = .{ .quote = q };
        _ = s.resumeCarry();
        const after = skipSpace(s.line, s.pos);
        if (s.st.carry == .normal and after < s.line.len and
            ((s.lang == .json or s.lang == .yaml) and s.line[after] == ':' or s.lang == .toml and s.line[after] == '=')) return .property;
        return .string;
    }
    fn specialString(s: *Scanner) ?TokenKind {
        const start = s.pos;
        if (s.lang == .zig and s.starts("\\\\")) return s.rest(.string);
        if (s.lang == .powershell and (s.starts("@\"") or s.starts("@'")) and skipSpace(s.line, start + 2) == s.line.len) {
            s.st.carry = .{ .here_string = s.line[start + 1] };
            return s.rest(.string);
        }
        if (s.lang == .rust) {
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
        if (s.lang == .cpp) {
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
        if (s.lang == .python and mem.findScalar(u8, "rRuUbBfF", s.peek()) != null) {
            var i = start + 1;
            if (i < s.line.len and mem.findScalar(u8, "rRbBfF", s.line[i]) != null) i += 1;
            if (i < s.line.len and (s.line[i] == '"' or s.line[i] == '\'')) {
                s.pos = i;
                return s.quote(s.peek());
            }
        }
        return null;
    }
    fn identifier(s: *Scanner) TokenKind {
        const start = s.pos;
        s.pos += 1;
        const hyphens = switch (s.lang) {
            .powershell, .css, .yaml, .toml => true,
            else => false,
        };
        while (s.pos < s.line.len and (identPart(s.peek()) or (hyphens and s.peek() == '-'))) s.pos += 1;
        const w = s.line[start..s.pos];
        const after = skipSpace(s.line, s.pos);
        const next_ch = if (after < s.line.len) s.line[after] else 0;
        if ((s.lang == .css or s.lang == .yaml) and next_ch == ':' or s.lang == .toml and (next_ch == '=' or next_ch == '.') or
            (s.lang == .jsx or s.lang == .tsx or s.lang == .typescript or s.lang == .javascript) and start != 0 and s.line[start - 1] == '.') return .property;
        if (keyword(s.lang, w)) return .keyword;
        if (typeName(s.lang, w)) return .type_name;
        if (next_ch == '(' or (s.lang == .powershell and mem.findScalar(u8, w, '-') != null)) return .func;
        if (s.lang == .sh and start == s.indent) return .func;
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
        .{ "sources/frontend/App.TSX", .tsx }, .{ "C:\\path to\\main.zig", .zig },     .{ ".cpp", .cpp },
        .{ " {.JSX}", .jsx },                  .{ "typescript linenos", .typescript }, .{ "Dockerfile.unknown", .plain },
        .{ "dialog.psm1", .powershell },       .{ "readme.MD", .markdown },            .{ "timeline.d.ts", .typescript },
        .{ "feature.patch", .diff },           .{ "workflow.YML", .yaml },             .{ "shell", .sh },
        .{ "c++", .cpp },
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

test "JSON, YAML and TOML keys and scalars" {
    var state: LineState = .{};
    try checkLine(.json, &state, "{\"a\\\"b\" : true, \"len\": 1e3}", &.{ .{ .text = "\"a\\\"b\"", .kind = .property }, .{ .text = "true", .kind = .keyword }, .{ .text = "\"len\"", .kind = .property }, .{ .text = "1e3", .kind = .number } });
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

test "HTML and CSS" {
    var state: LineState = .{};
    try checkLine(.html, &state, "<!-- ignore", &.{.{ .text = "<!-- ignore", .kind = .comment }});
    try checkLine(.html, &state, "--> <span title=\"line", &.{ .{ .text = "-->", .kind = .comment }, .{ .text = "<span", .kind = .keyword }, .{ .text = "title", .kind = .property }, .{ .text = "\"line", .kind = .string } });
    try checkLine(.html, &state, "two\">text</span>", &.{ .{ .text = "two\"", .kind = .string }, .{ .text = "text", .kind = .plain }, .{ .text = "</span", .kind = .keyword } });
    try checkLine(.css, &state, ".rule { background-color: #1aff3e; }", &.{ .{ .text = "background-color", .kind = .property }, .{ .text = "#1aff3e", .kind = .number } });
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
