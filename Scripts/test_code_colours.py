from html import escape
from html.parser import HTMLParser
from pathlib import Path
import re
import unittest

if __package__:
    from . import code_colours
else:
    import code_colours


class Code(HTMLParser):
    """The text of every <pre> as a browser reads it, how many lines have an element, and what is held together in them."""
    def __init__(self, html):
        super().__init__()
        self.inside, self.texts, self.elements, self.indent, self.open, self.held = False, [], [], 0, [], []
        self.feed(html)

    def handle_starttag(self, tag, attributes):
        if tag == "pre":
            self.inside = True
            self.texts.append("")
            self.elements.append(0)
        elif self.inside and tag == "span" and (dict(attributes).get("class") or "").split()[:1] == ["l"]:
            self.elements[-1] += 1
            self.indent = int((dict(attributes).get("style") or "--in:0")[5:])
        elif self.inside and tag == "b":
            self.open.append(["w" if attributes else "", self.indent, ""])

    def handle_endtag(self, tag):
        self.inside = self.inside and tag != "pre"
        if self.inside and tag == "b":
            self.held.append(tuple(self.open.pop()))

    def handle_data(self, data):
        if self.inside:
            self.texts[-1] += data
            for piece in self.open:
                piece[2] += data


class CodeColourTests(unittest.TestCase):
    def check(self, language, *lines):
        """In a line, [k let] stands for a keyword and so on, [i // ...] for a comment. The rest is plain."""
        for line in lines:
            wanted = re.sub(r"\[i (.*?)\]$", r"<i>\1</i>", re.sub(r"\[([ktfns]) (.*?)(?<!\[)\]", r'<span class="\1">\2</span>', escape(line, quote=False)))
            plain = code_colours.OURS.sub("", wanted)
            with self.subTest(line=line):
                self.assertEqual(code_colours.colour(plain, language), wanted)
                self.assertEqual(code_colours.colour(wanted, language), wanted, "a second time changes nothing")

    def test_zig(self):
        self.check("zig", "[k const] n: [t u5] = [f @min](a, [n 0x1F]);", "[k fn] [f tap](layer: [t Layer]) ?[t Rect] {", "[n 10]...[n 18] => x,",
                   "[k return] [k error].BadSample;", "(i + offset) -| [n 1]; [i // const]", 'x.@"type" = a.type;')

    def test_swift(self):
        self.check("swift", r'[k let] a = [s "\(]n.map { $0 + [s "a)"] }.count[s ) of x"] + b', "[k package] [k func] [f save](package: [t Int], in: [t URL]) [k async] {",
                   "open = set.first ?? .default", "[k private]([k set]) [k var] x: [t Set]<[t Int]>", "[k @MainActor] [k final] [k class] [t View]",
                   "CGImageSourceGetCount(source)", '[k case] [s "http://a.b"]: x.0')

    def test_metal(self):
        self.check("metal", "[k kernel] [t void] [f grain]([k device] [t float2] *a, [t Span] xs) {", "[k return] weight(x) * [n .5f] + [n 1.0h];", "    a * weight(x);", "[k static] [k inline] [t RGB] [f mix]([t half3] a);")

    def test_marked_lines(self):
        self.assertEqual(code_colours.colour("<mark>if (a &lt; 2) {</mark>\n…\n<del>x = 1;</del>", "zig"),
                         '<mark><span class="k">if</span> (a &lt; <span class="n">2</span>) {</mark>\n…\n<del>x = <span class="n">1</span>;</del>')
        self.assertEqual(code_colours.colour('"""\nlet\n<mark>if"""</mark>', "swift"), '<span class="s">"""</span>\n<span class="s">let</span>\n<mark><span class="s">if"""</span></mark>')

    def test_output_stays_plain(self):
        self.assertEqual(code_colours.colour("curl https://a.b <i># c</i>", "text"), "curl https://a.b <i># c</i>")

    def test_each_line_has_an_element(self):
        plain = "if (a) {\n\n    b\n<mark>  c &lt; 1\n    d</mark>\n<del>e</del>"
        drawn = ('<span class="l">if (a) {\n</span><span class="l">\n</span><span class="l" style="--in:4"><span class="in">    </span>b\n</span><span class="l" style="--in:2"><mark><span class="in">  </span>c &lt; 1</mark>\n</span>'
                 '<span class="l" style="--in:4"><mark><span class="in">    </span>d</mark>\n</span><span class="l"><del>e</del></span>')
        self.assertEqual(code_colours.lines(plain), drawn)
        self.assertEqual(code_colours.lines(code_colours.colour(drawn, "text")), drawn, "a second time changes nothing")

    def test_a_line_breaks_at_a_space(self):
        plain = 'func f(a: Int) throws -&gt; [Item]? { "\\(a)-b" }'
        drawn = code_colours.lines(code_colours.colour(plain, "swift"))
        self.assertEqual([text for _, _, text in Code(f"<pre>{drawn}</pre>").held], ["f(a: Int)", "->", '{ "\\(a)-b" }'])
        self.assertEqual(code_colours.lines(code_colours.colour(drawn, "swift")), drawn, "a second time changes nothing")
        self.assertIn('<b><span class="in">  </span>C</b>GImage', code_colours.lines("  " + "CGImageSourceCreateWithData" * 2))

    def test_a_long_line_breaks_between_names(self):
        def broken(line):
            drawn = code_colours.lines(line)
            self.assertEqual(code_colours.lines(code_colours.colour(drawn, "text")), drawn, "a second time changes nothing")
            return re.sub("<(?!wbr)[^>]*>", "", drawn).replace("<wbr>", "|")
        self.assertEqual(broken("    waiting.removeFirst().turn.resume(returning: true)"), "    waiting|.removeFirst()|.turn|.resume(|returning: true)")
        self.assertEqual(broken("let size = image.size.width * 1.5 + scale(first,second)"), "let size = image|.size|.width * 1.5 + scale(|first,|second)")
        self.assertEqual(broken("short.name(a)"), "short.name(a)", "a short line never breaks")

    def test_short_brackets_stay_together(self):
        def held(line):
            drawn = code_colours.lines(code_colours.colour(line, "zig"))
            self.assertEqual(code_colours.lines(code_colours.colour(drawn, "zig")), drawn, "a second time changes nothing")
            read = Code(f"<pre>{drawn}</pre>")
            self.assertEqual(read.texts, [line])
            return [(kind, text) for kind, _, text in read.held]
        self.assertEqual(held("    return std.math.clamp(x, 0, 1) + 0.5 * layer.softness * (start * start - end * end) -"),
                         [("", "std.math.clamp(x, 0, 1)"), ("", "(start * start - end * end)")])
        deep = " " * 12 + "a.append(one, two) + " + "b.append(three, four, five) * " * 2
        self.assertEqual(held(deep), [("", "a.append(one, two)"), ("w", "b.append(three, four, five)"), ("w", "b.append(three, four, five)")], "a long one only where there's room")
        self.assertEqual(held("let a = [first, second, third, fourth, fifth] + 1"), [], "more than 32 characters")
        self.assertEqual(held("let abcdefghij = f(a, b) else { g(c, d) } and ) } ( ["), [("", "f(a, b)"), ("", "{ g(c, d) }")], "the longest that fits, and none for half a pair")

    def test_only_rows_of_a_table_stay_whole(self):
        rows = ["name   size  what", "a      10    first", "long   200   second", "a sentence  with a gap"]
        self.assertEqual([" row" in line for line in code_colours.lines("\n".join(rows)).split("\n</span>")], [True, True, True, False])
        self.assertNotIn(" row", code_colours.lines("3   a\n4   b\n15  c"), "the last column can wrap")

    def test_the_text_of_every_story_stays_the_same(self):
        found = 0
        for page in sorted(Path(__file__).parents[1].glob("website/blog/*/index.html")):
            for figure in re.findall(r'<figure class="[^"]*\bcode\b.*?</figure>', page.read_text(), re.S):
                written = dict(re.findall(r'data-(language|file)="([^"]*)"', figure))
                language = code_colours.language(written.get("language", ""), written.get("file", ""))
                drawn = re.search(r"<code>(.*?)</code></pre>", figure, re.S)[1]
                plain = re.sub(r"</?span[^>]*>", "", drawn)
                again = code_colours.lines(code_colours.colour(plain, language))
                with self.subTest(page=page.parent.name, code=plain[:60]):
                    before, after = Code(f"<pre>{plain}</pre>"), Code(f"<pre>{again}</pre>")
                    self.assertEqual(after.texts, before.texts)
                    self.assertEqual(after.elements, [before.texts[0].count("\n") + 1])
                    self.assertEqual(again, drawn)
                    for kind, indent, text in after.held:
                        if text[0] != " ":
                            self.assertLessEqual(len(text), (code_colours.BESIDE if kind else code_colours.NARROWEST) - indent, text)
                found += 1
        self.assertGreater(found, 0)


if __name__ == "__main__":
    unittest.main()
