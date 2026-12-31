from html import escape
import re
import unittest

if __package__:
    from . import code_colours
else:
    import code_colours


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


if __name__ == "__main__":
    unittest.main()
