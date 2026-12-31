"""Colour a piece of code in a story and put each line in an element of its own, for Scripts/stories.py.

Six roles: keyword, type, function (where it's defined, and Zig's own @functions), number, string and comment. Everything
else stays plain. The colours are variables in website/style.css. Only elements around the text are added, so the text
is the same as before, and colouring it again changes nothing."""
import re
from html import unescape

ENDINGS = {"zig": "zig", "swift": "swift", "metal": "metal", "c": "c", "h": "c", "m": "c", "sh": "shell"}
C = """auto break case const constexpr continue default do else enum extern false for goto if inline namespace nullptr NULL
    register return sizeof static static_assert struct switch template true typedef typename union using volatile while"""
KEYWORDS = {
    # From lib/std/zig/tokenizer.zig, with the four values that are names there.
    "zig": """addrspace align allowzero and anyframe asm break callconv catch comptime const continue defer else enum errdefer error
        export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub resume return struct
        suspend switch test threadlocal try union unreachable var volatile while true false null undefined""",
    "swift": """as associatedtype async await break case catch class continue convenience default defer deinit didSet do else enum
        extension fallthrough false fileprivate for func guard if import in indirect init inout internal is let mutating nil
        nonisolated nonmutating override private protocol public repeat rethrows return self static struct subscript super
        switch throw throws true try typealias unowned var where while willSet""",
    "metal": C + " constant device fragment kernel thread threadgroup threadgroup_imageblock vertex visible",
    "c": C,
    "shell": "case do done elif else esac exit export fi for function if in local readonly return set shift then trap while",
}
KEYWORDS = {language: set(words.split()) for language, words in KEYWORDS.items()}
# Words that Swift reads as keywords only in front of a declaration or a type. Elsewhere they are names.
SOFT = set("actor any borrowing consuming dynamic final isolated lazy macro open optional package postfix prefix required sending some unsafe weak".split())
TYPES = {
    "zig": r"[iu]\d+|f(16|32|64|80|128)|c_\w+|bool|void|usize|isize|type|noreturn|any(type|error|opaque)|comptime_(int|float)",
    "c": r"(bool|char|double|float|half|int|long|short|uchar|uint|ulong|unsigned|signed|ushort|void)([234](x[234])?)?|\w+_t|(texture|depth)\d\w+|sampler|FILE",
}
TYPES["metal"] = TYPES["c"]
LINE, BLOCK = r"//[^\n]*", r"/\*.*?(?:\*/|\Z)"
QUOTED = r'"(?:\\.|[^"\\\n])*"|' + r"'(?:\\.|[^'\\\n])+'"
COMMENT = {"zig": LINE, "shell": r"(?<!\S)#[^\n]*"}
STRING = {"zig": r"\\\\[^\n]*|" + QUOTED, "swift": r'(?P<hashes>#*)(?P<quote>"""|")', "shell": r'"(?:\\.|[^"\\])*"|' + r"'[^']*'"}
NUMBER = r"(?<![\w$])(?<!\w\.)(?:0[xX][\da-fA-F_]+(?:\.[\da-fA-F_]+)?(?:[pP][+-]?\d+)?|0b[01_]+|0o[0-7_]+|(?:\d[\d_]*(?:\.\d[\d_]*)?|(?<![.)\]])\.\d+)(?:[eE][+-]?\d+)?)[fFhHuUlL]*(?!\w)"
PARTS = {language: re.compile(rf'(?P<comment>{COMMENT.get(language, LINE + "|" + BLOCK)})|(?P<plain>@"[^"\n]*")|(?P<string>{STRING.get(language, QUOTED)})'
                              rf"|(?P<number>{NUMBER})|(?P<word>[@#$]?[^\W\d]\w*)|(?P<bracket>[()])", re.S) for language in KEYWORDS}
MARKS = {"keyword": "k", "type": "t", "function": "f", "number": "n", "string": "s"}
LINES = re.compile(r'<span class="l(?: row)?"(?: style="--in:\d+")?>|</span>|</?b>')
OURS = re.compile(rf'<i>|</i>|<span class="[ktfns]">|{LINES.pattern}')
# This many characters fit beside each other on the narrowest phone, next to the start of a wrapped line.
NARROWEST = 32
UNIT = re.compile(r"<[^>]+>|&#?\w+;|.", re.S)


def language(name, file):
    """What a figure is written in: what it says, or the ending of its file. None if neither helps."""
    name = name or ENDINGS.get(file.rpartition(".")[2], "")
    return name if name in KEYWORDS or name == "text" else None


def role(word, before, after, language):
    """The role of a word between the rest of its line and the text after it."""
    dotted = before.endswith(".") and not before.endswith("..")
    if word[0] in "@#":
        return "function" if language == "zig" else "keyword"
    if re.search(r"\b(fn|func|function)\s+$", before):
        return "function"
    if word in KEYWORDS[language] and not dotted:
        label = language == "swift" and after.startswith(":") and word not in ("default", "nil", "true", "false", "self")
        return "" if label else "keyword"
    if language == "swift" and not dotted:
        if word in SOFT and re.match(r"\s+[\w@(\[]", after) and not re.match(r"\s+(as|is|in|else|where)\b", after):
            return "keyword"
        if word in ("get", "set") and (re.match(r"\s*[{}]|\s+(get|set|async|throws)\b", after) or before.endswith("private(") and after.startswith(")")):
            return "keyword"
    if language in TYPES and re.fullmatch(TYPES[language], word) and not dotted:
        return "type"
    if language in ("c", "metal"):
        returned = re.fullmatch(r"[\w ]*?(\w+)[ *&]+", before)
        if after.startswith("(") and returned and (returned[1][0].isupper() or re.fullmatch(TYPES[language], returned[1])):
            return "function"
        return "type" if re.fullmatch(r"[A-Z]\w*[a-z]\w*", word) or word.isupper() and re.match(r" +[*&]?[a-z]\w*\s*[;,)=\[({]", after) else ""
    # Types start with a capital. So do constants and functions from C, and error.Name is a value.
    named = word[0].isupper() and not ("_" in word and word.isupper()) and not before.endswith("error.")
    if after.startswith("(") and re.match(r"[A-Z]{2}\w*(Add|Copy|Create|Finalize|Get|Release)[A-Z]", word):
        named = False
    return "type" if named and language != "shell" else ""


def roles(text, language):
    """The role of each piece of the text as (start, end, role), in order. What is plain is left out."""
    at, waiting = 0, []
    while at < len(text):
        # The end of an interpolation in Swift goes on with its string.
        if waiting and waiting[-1][1] == 0 and text[at] == ")":
            (close, _), start = waiting.pop(), at
            at += 1
        else:
            found = PARTS[language].match(text, at)
            if not found:
                at += 1
                continue
            kind, start, at = found.lastgroup, at, found.end()
            if kind == "bracket" and waiting:
                waiting[-1][1] += 1 if found[0] == "(" else -1
            if kind == "word":
                kind = role(found[0], text[text.rfind("\n", 0, start) + 1:start], text[at:at + 80], language)
            if kind in ("bracket", "plain", ""):
                continue
            if language != "swift" or kind != "string":
                yield start, at, kind
                continue
            close = found["quote"] + found["hashes"]
        # A string in Swift, up to its end or the next \( in it.
        escape = "\\" + close.lstrip('"')
        end = re.compile(rf'(?P<close>{re.escape(close)})|{re.escape(escape)}(?P<open>\()|{re.escape(escape)}.|(?P<line>{"$^" if close.startswith(chr(34) * 3) else chr(10)})', re.S)
        while found := end.search(text, at):
            at = found.end()
            if found["open"]:
                waiting.append([close, 0])
            if found["open"] or found["close"] or found["line"]:
                break
        else:
            at = len(text)
        yield start, at, "string"


def colour(code, language):
    """The inside of <code> with its roles. <mark>, <del> and <ins> stay around whole lines."""
    if language == "text":
        return LINES.sub("", code)
    units = UNIT.findall(OURS.sub("", code))
    text = "".join(unescape(unit) for unit in units if len(unit) == 1 or unit[0] == "&")
    kinds = [None] * len(text)
    for start, end, kind in roles(text, language):
        kinds[start:end] = [(start, kind)] * (end - start)
    out, now, at = [], None, 0
    for unit in units:
        is_tag = len(unit) > 1 and unit[0] == "<"
        kind = None if is_tag or unit == "\n" else kinds[at]
        at += not is_tag
        if kind != now:
            if now:
                out.append("</i>" if now[1] == "comment" else "</span>")
            if kind:
                out.append("<i>" if kind[1] == "comment" else f'<span class="{MARKS[kind[1]]}">')
            now = kind
        out.append(unit)
    if now:
        out.append("</i>" if now[1] == "comment" else "</span>")
    return "".join(out)


def held(line, text, indent):
    """The line with <b> around what a browser would break although there is no space: after - ? ! } and \\ in the middle of
    a word, and between the start of the line and a first word that is too long for one row."""
    room, whole = NARROWEST - indent, {}
    for word in re.finditer(r"\S+", text):
        if len(word[0]) > room:
            start, end = (0, indent + 1) if word.start() == indent else (0, 0)
        else:
            start, end = word.span() if re.search(r"[^\w.,:;()\[\]\"'<]\S", word[0]) else (0, 0)
        whole.update(dict.fromkeys(range(start, end), start + 1))
    if len(text) <= NARROWEST or not whole:
        return line
    out, at, kind, now = [], 0, "", (None, "")

    def turn(new):
        """Close what ends here and open what starts, the colour always inside."""
        nonlocal now
        if new != now:
            out.append(re.sub(r"<(\w+).*", r"</\1>", now[1]))
            if new[0] != now[0]:
                out.append(("</b>" if now[0] else "") + ("<b>" if new[0] else ""))
            out.append(new[1])
            now = new
    for unit in UNIT.findall(line):
        if OURS.fullmatch(unit):
            kind = "" if unit[1] == "/" else unit
        elif len(unit) > 1 and unit[0] == "<":
            turn((None, ""))
            out.append(unit)
        else:
            turn((whole.get(at), kind))
            out.append(unit)
            at += 1
    turn((None, ""))
    return "".join(out)


def lines(code):
    """The same code with each line in an element. style.css wraps one that is too long and starts the rest of it deeper than
    the line itself, --in characters from the left. The end of a line stays inside, so copied code has no line more or less."""
    texts = [unescape(re.sub(r"<[^>]+>", "", line)) for line in code.split("\n")]
    # Where words stand below each other in two or more columns, a wrapped row would no longer be one.
    columns = [{gap.end() for gap in re.finditer(r"(?<=\S)  +(?=\S)", text)} for text in texts]
    shared = {at for found in columns for at in found if sum(at in other for other in columns) > 2}
    out, around = [], []
    for line, text, found in zip(code.split("\n"), texts, columns):
        indent = len(text) - len(text.lstrip(" "))
        kind = "l row" if len(found & shared) > 1 else "l"
        before = "".join(around)
        for tag in re.findall(r"<[^>]+>", line):
            if tag[1] == "/":
                around.pop()
            else:
                around.append(tag)
        after = "".join(re.sub(r"<(\w+)[^>]*>", r"</\1>", tag) for tag in reversed(around))
        start = f' style="--in:{indent}"' if indent else ""
        out.append(f'<span class="{kind}"{start}>{before}{held(line, text, indent)}{after}')
    return "\n</span>".join(out) + "</span>"
