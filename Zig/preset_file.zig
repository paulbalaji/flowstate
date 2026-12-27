//! Read only data. A nested mask or profile can never contribute a global
//! slider. The caller owns the arena for the nodes and all their strings.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const eql = std.mem.eql;
const invalid = error.InvalidPreset;
const max_depth = 32;
const max_nodes = 32768;

pub const Node = struct {
    key: Str = "",
    resource: bool = false,
    attributes: bool = false,
    table: bool = false,
    title: Str = "",
    text: Str = "",
    first: ?*Node = null,
    last: ?*Node = null,
    next: ?*Node = null,

    pub fn child(self: *const Node, key: Str) ?*Node {
        var item = self.first;
        while (item) |n| : (item = n.next) if (eql(u8, n.key, key)) return n;
        return null;
    }

    pub fn value(self: *const Node, key: Str) Str {
        return if (self.child(key)) |n| n.text else "";
    }
};

const Tree = struct {
    arena: Allocator,
    count: usize = 0,

    fn add(self: *Tree, parent: *Node, key: Str) !*Node {
        self.count += 1;
        if (self.count > max_nodes or key.len > 256) return invalid;
        const node = try self.arena.create(Node);
        node.* = .{ .key = key };
        if (parent.last) |last| last.next = node else parent.first = node;
        parent.last = node;
        return node;
    }
};

// macOS libxml2's streaming reader, with networking disabled and no DTD,
// recovery, entity substitution, XInclude or relaxed resource limits.
const Reader = opaque {};
extern fn xmlReaderForMemory([*]const u8, c_int, ?[*:0]const u8, [*:0]const u8, c_int) ?*Reader;
extern fn xmlFreeTextReader(*Reader) void;
extern fn xmlTextReaderRead(*Reader) c_int;
extern fn xmlTextReaderNodeType(*Reader) c_int;
extern fn xmlTextReaderIsEmptyElement(*Reader) c_int;
extern fn xmlTextReaderMoveToNextAttribute(*Reader) c_int;
extern fn xmlTextReaderConstLocalName(*Reader) [*:0]const u8;
extern fn xmlTextReaderConstNamespaceUri(*Reader) ?[*:0]const u8;
extern fn xmlTextReaderConstValue(*Reader) ?[*:0]const u8;

fn xmlKey(a: Allocator, r: *Reader) !Str {
    const ns = std.mem.span(xmlTextReaderConstNamespaceUri(r) orelse return "");
    const name = std.mem.span(xmlTextReaderConstLocalName(r));
    if (eql(u8, ns, "http://ns.adobe.com/tiff/1.0/") and eql(u8, name, "Orientation")) return "tiff:Orientation";
    if (name.len > 240) return invalid;
    if (eql(u8, ns, "http://ns.adobe.com/camera-raw-settings/1.0/")) return a.dupe(u8, name);
    if (eql(u8, ns, "http://www.w3.org/1999/02/22-rdf-syntax-ns#")) return std.mem.concat(a, u8, &.{ "rdf:", name });
    if (eql(u8, ns, "adobe:ns:meta/") and eql(u8, name, "xmpmeta")) return "x:xmpmeta";
    return "";
}

fn xmlValue(a: Allocator, r: *Reader) !Str {
    const s = std.mem.span(xmlTextReaderConstValue(r) orelse return "");
    return a.dupe(u8, std.mem.trim(u8, s, " \t\n\r"));
}

fn xml(tree: *Tree, data: Str) !*Node {
    if (std.mem.indexOf(u8, data, "<!DOCTYPE") != null or std.mem.indexOf(u8, data, "<!ENTITY") != null) return invalid;
    const no_error = 32;
    const no_warning = 64;
    const nonet = 2048;
    const r = xmlReaderForMemory(data.ptr, @intCast(data.len), null, "UTF-8", nonet | no_error | no_warning) orelse return invalid;
    defer xmlFreeTextReader(r);
    var root = Node{};
    var stack: [max_depth]*Node = undefined;
    stack[0] = &root;
    var depth: usize = 0;
    while (true) {
        switch (xmlTextReaderRead(r)) {
            0 => break,
            1 => {},
            else => return invalid,
        }
        const parent = stack[depth];
        switch (xmlTextReaderNodeType(r)) {
            1 => {
                if (depth + 1 >= stack.len) return invalid;
                const key_name = try xmlKey(tree.arena, r);
                const element = try tree.add(parent, if (key_name.len == 0) "rdf:ignored" else key_name);
                if (xmlTextReaderIsEmptyElement(r) == 0) {
                    depth += 1;
                    stack[depth] = element;
                }
                while (xmlTextReaderMoveToNextAttribute(r) == 1) {
                    element.attributes = true;
                    const key = try xmlKey(tree.arena, r);
                    if (eql(u8, key, "rdf:parseType")) element.resource = eql(u8, try xmlValue(tree.arena, r), "Resource");
                    if (key.len == 0 or std.mem.startsWith(u8, key, "rdf:")) continue;
                    const attr = try tree.add(element, key);
                    attr.text = try xmlValue(tree.arena, r);
                }
            },
            3, 4 => {
                if (parent.text.len != 0) return invalid;
                parent.text = try xmlValue(tree.arena, r);
            },
            15 => {
                if (depth == 0) return invalid;
                depth -= 1;
            },
            7, 8, 13, 14 => {},
            else => return invalid,
        }
    }
    if (depth != 0) return invalid;
    const wrapper = root.child("x:xmpmeta") orelse &root;
    const rdf = wrapper.child("rdf:RDF") orelse return invalid;
    const description = rdf.child("rdf:Description") orelse return invalid;
    // Some XMP writers split properties over several descriptions.
    var other = description.next;
    while (other) |n| : (other = n.next) {
        if (!eql(u8, n.key, "rdf:Description") or n.first == null) continue;
        if (description.last) |last| last.next = n.first else description.first = n.first;
        description.last = n.last;
    }
    return description;
}

pub fn number(s: Str) !f64 {
    if (s.len == 0 or s.len > 64 or std.mem.indexOfNone(u8, s, "+-0123456789.eE") != null) return invalid;
    const v = std.fmt.parseFloat(f64, s) catch return invalid;
    if (!std.math.isFinite(v)) return invalid;
    return v;
}

// Only the literal table subset written by Lightroom. No Lua evaluation.
const Legacy = struct {
    tree: *Tree,
    rest: Str,

    fn peek(self: *Legacy) u8 {
        return if (self.rest.len == 0) 0 else self.rest[0];
    }

    fn space(self: *Legacy) void {
        while (true) {
            self.rest = std.mem.trimStart(u8, self.rest, " \t\n\r");
            if (!std.mem.startsWith(u8, self.rest, "--") or std.mem.startsWith(u8, self.rest, "--[")) return;
            self.rest = self.rest[std.mem.indexOfAny(u8, self.rest, "\n\r") orelse self.rest.len ..];
        }
    }

    fn take(self: *Legacy, ch: u8) bool {
        self.space();
        if (self.peek() != ch) return false;
        self.rest = self.rest[1..];
        return true;
    }

    fn string(self: *Legacy) !Str {
        self.space();
        const quote = self.peek();
        if (quote != '"' and quote != '\'') return invalid;
        self.rest = self.rest[1..];
        var bytes: std.ArrayList(u8) = .empty;
        while (self.peek() != quote) {
            var ch = self.peek();
            if (ch == 0 or ch == '\n' or ch == '\r') return invalid;
            self.rest = self.rest[1..];
            if (ch == '\\') {
                if (std.ascii.isDigit(self.peek())) {
                    var len: usize = 1;
                    while (len < @min(3, self.rest.len) and std.ascii.isDigit(self.rest[len])) len += 1;
                    ch = std.fmt.parseInt(u8, self.rest[0..len], 10) catch return invalid;
                    if (ch == 0) return invalid;
                    self.rest = self.rest[len..];
                } else {
                    ch = switch (self.peek()) {
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        '\\', '"', '\'', '\n', '\r' => self.peek(),
                        else => return invalid,
                    };
                    self.rest = self.rest[1..];
                }
            }
            try bytes.append(self.tree.arena, ch);
        }
        self.rest = self.rest[1..];
        if (!std.unicode.utf8ValidateSlice(bytes.items)) return invalid;
        return bytes.items;
    }

    fn token(self: *Legacy) Str {
        const start = self.rest;
        while (std.ascii.isAlphanumeric(self.peek()) or std.mem.indexOfScalar(u8, "_+-.", self.peek()) != null) {
            if (std.mem.startsWith(u8, self.rest, "--")) break;
            self.rest = self.rest[1..];
        }
        return start[0 .. start.len - self.rest.len];
    }

    fn table(self: *Legacy, parent: *Node, depth: usize) !void {
        if (depth >= max_depth or !self.take('{')) return invalid;
        parent.table = true;
        var keys: std.StringHashMapUnmanaged(void) = .empty;
        while (!self.take('}')) {
            var key: Str = "";
            if (self.take('[')) {
                key = try self.string();
                if (key.len == 0 or !self.take(']')) return invalid;
            } else if (std.ascii.isAlphabetic(self.peek()) or self.peek() == '_') {
                const start = self.rest;
                key = self.token();
                if (eql(u8, key, "true") or eql(u8, key, "false")) {
                    // A boolean inside an array is a value, not a field name.
                    self.rest = start;
                    key = "";
                }
                if (std.mem.indexOfAny(u8, key, "+-.") != null) return invalid;
            }
            if (key.len != 0) {
                if (!self.take('=') or (try keys.getOrPut(self.tree.arena, key)).found_existing) return invalid;
            }
            const node = try self.tree.add(parent, key);
            self.space();
            switch (self.peek()) {
                '{' => try self.table(node, depth + 1),
                '\'', '"' => node.text = try self.string(),
                else => {
                    node.text = self.token();
                    if (!eql(u8, node.text, "true") and !eql(u8, node.text, "false")) _ = try number(node.text);
                },
            }
            if (self.take('}')) return;
            if (!self.take(',') and !self.take(';')) return invalid;
        }
    }
};

/// `catalogue` is all the settings of one photo, `xmp` and `template` are presets.
pub const Source = enum(c_int) { strict, xmp, template, catalogue };

pub fn read(arena: Allocator, input: Str, source: Source) !*Node {
    if (input.len > 8 << 20 or std.mem.indexOfScalar(u8, input, 0) != null or !std.unicode.utf8ValidateSlice(input)) return invalid;
    const data = if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) input[3..] else input;
    var tree = Tree{ .arena = arena };
    var reader = Legacy{ .tree = &tree, .rest = data };
    reader.space();
    if (reader.peek() == '<') {
        if (source == .template) return invalid;
        return xml(&tree, data);
    }
    if (source == .xmp) return invalid;
    if (!reader.take('s') or !reader.take('=')) return invalid;
    const root = try arena.create(Node);
    root.* = .{};
    try reader.table(root, 0);
    _ = reader.take(';');
    reader.space();
    if (reader.rest.len != 0) return invalid;
    if (source == .catalogue) return root;
    if (!eql(u8, root.value("type"), "Develop")) return invalid;
    const value = root.child("value") orelse return invalid;
    const settings = value.child("settings") orelse return invalid;
    if (settings.first == null) return invalid;
    settings.title = if (root.child("title")) |title| title.text else root.value("internalName");
    return settings;
}
