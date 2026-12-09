//! Emitter — Zig port of libfyaml's fy-emit.
//!
//! Serializes a `Document` back to YAML text. Two modes:
//!
//! *Faithful* (parsed documents): every node carries a span
//! into the original source; untouched regions re-emit byte for byte
//! (comments, blank lines, quoting, key order, indentation), and only
//! modified subtrees are re-emitted, in place, with the surrounding
//! bytes preserved. This is libfyaml's round-trip behavior.
//!
//! *Normalized* (programmatic documents): emitted from the semantic
//! tree. Block style is the default; collections parsed from flow style
//! (and empty collections) are emitted in flow style. Scalar styles are
//! honored when safe, with quoting rules that guarantee the re-parsed
//! value is identical.
//!
//! PORT NOTE: libfyaml's CST covers every byte including intra-node
//! layout; this port keeps per-node/entry spans, so some re-emitted
//! subtrees normalize their internal layout. Untouched bytes are
//! exact. A multi-line flow mapping and a recoverable flow-sequence
//! replacement survive a value change (see `flowLayoutRecoverable`).
//! Actual insertion or removal, including an explicit remove-plus-insert,
//! still collapses the collection because separators must be re-flowed.
//!
//! A subtree with no span at all -- brand-new, or moved, since `move`
//! clears the span that described the old location -- has no layout to
//! preserve, so the emitter picks one: BLOCK, at the document's own
//! indent width (measured, not assumed; see `inferIndentStep`). Flow is
//! reserved for collections that were written in flow style and for
//! empty ones, which block layout cannot express.

const std = @import("std");
const ctype = @import("ctype.zig");
const diag = @import("diag.zig");
const document_mod = @import("document.zig");
const internal = @import("internal.zig");
const markup = @import("markup.zig");
const scanner_mod = @import("scanner.zig");
const token_mod = @import("token.zig");
const utf8 = @import("utf8.zig");

const Document = document_mod.Document;
const Node = document_mod.Node;
const Pair = document_mod.Pair;
const ScalarStyle = token_mod.ScalarStyle;

const yaml_tag_prefix = internal.yaml_tag_prefix;

/// Serializes a document node tree to YAML text (fy-emit port).
pub const Emitter = struct {
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    /// Anchored nodes already emitted: re-emission becomes an alias.
    seen: std.AutoHashMap(*const Node, []const u8),
    /// Nodes emitted by the faithful walker (cycle/duplicate guard for
    /// programmatically shared nodes).
    emitted: std.AutoHashMap(*const Node, void),
    /// Each collection's tombstones as sorted, disjoint ranges, built the
    /// first time they are asked for: see `dropsOf`.
    merged_drops: std.AutoHashMap(*const Node, std.ArrayList([2]usize)),
    /// Active source for faithful emission (empty when normalized).
    src: []const u8 = "",
    /// The line break the emitter writes where it lays out a line itself:
    /// the source's first (`firstTerminator`), or `\n`.
    terminator: []const u8 = "\n",
    indent_step: usize = 2,
    /// True when the caller set `indent_step` explicitly, so faithful
    /// emission must not overwrite it with the source's own convention.
    forced_indent: bool = false,
    /// Output offset just past the last block scalar written with keep
    /// chomping (`|+`, `>+`), which absorbs any blank lines after it into
    /// its value; see `pastKeptBlanks`. Only the output's end counts: a
    /// keep block followed by other bytes has nothing to absorb.
    kept_end: ?usize = null,
    /// An original node the faithful walk must re-emit although clean: see
    /// `keepBlockBeforeNew`.
    force_dirty: ?*const Node = null,
    /// Least column a block scalar written next puts its content at, and
    /// a comment for its header line: see `placeBlock`.
    block_floor: usize = 0,
    /// No block scalar may be written here: see `setBlockFloor`.
    block_barred: bool = false,
    header_comment: ?[]const u8 = null,
    /// Tabs in source blank/comment indentation following an edited slot.
    /// Kept per document, so a later gap can normalize just those bytes.
    normalized_tabs: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// Internal: affected separation stored in the next document's head.
    /// writeAll supplies this only for contiguous regions of one source.
    preceding_tabs: ?*const std.AutoHashMapUnmanaged(usize, void) = null,
    /// Output offset just past the last token a `:` written next would be
    /// read as part of -- an alias name, or an anchor or tag with nothing
    /// after it -- so a value indicator there is kept apart from it (see
    /// `writeValueIndicator`).
    open_end: ?usize = null,
    /// The `%TAG` directives of the document being written: the handles a
    /// tag can be written with (see `writeTag`).
    directives: []const token_mod.TagDirective = &.{},
    /// Nesting levels currently open. Emission is recursive, so this
    /// bounds native stack use; see `max_depth`.
    depth: usize = 0,
    /// Deepest node nesting this emitter will serialize before returning
    /// `error.NestingTooDeep`.
    ///
    /// A tree built through `createSequence`/`sequenceAppend` or
    /// `value.toNode` has no such bound, and unbounded recursion here is
    /// a stack overflow rather than a typed error. Parsed documents
    /// reach it only through an alias cycle (`&a [*a]`): the scanner's
    /// `max_nesting` (200) caps syntactic nesting, not the alias graph.
    ///
    /// A node is charged more than once only where emission crosses
    /// from one land into another, and a root-to-leaf path crosses at
    /// most two such boundaries: faithful to normalized (`emitContent`
    /// delegating to `emitNode` for a `src == null` block node, which
    /// never calls back), and either of those to flow (`emitFlowBody`,
    /// which only ever calls `emitFlowNode`). The two cannot both apply
    /// to the same node — the first needs a non-empty block collection,
    /// the second a flow or empty one. So charges ≤ real depth + 2, and
    /// the nesting actually admitted is `max_depth - 2`.
    max_depth: usize = 1000,

    /// Emission fails on output allocation, on a programmatic node
    /// graph that cannot be serialized (unanchored cycle), or on one
    /// nested past `max_depth`.
    pub const Error = std.mem.Allocator.Error || diag.YamlError;

    /// Open one nesting level, or fail. Paired with `leave`.
    fn enter(self: *Emitter) Error!void {
        if (self.depth >= self.max_depth) return error.NestingTooDeep;
        self.depth += 1;
    }

    fn leave(self: *Emitter) void {
        // Every caller pairs this with `enter` through `defer`, which
        // holds on the error path too. An unpaired call would wrap.
        std.debug.assert(self.depth > 0);
        self.depth -= 1;
    }

    pub fn init(allocator: std.mem.Allocator, out: *std.ArrayList(u8)) Emitter {
        return .{
            .allocator = allocator,
            .out = out,
            .seen = std.AutoHashMap(*const Node, []const u8).init(allocator),
            .emitted = std.AutoHashMap(*const Node, void).init(allocator),
            .merged_drops = std.AutoHashMap(*const Node, std.ArrayList([2]usize)).init(allocator),
        };
    }

    pub fn deinit(self: *Emitter) void {
        self.normalized_tabs.deinit(self.allocator);
        self.seen.deinit();
        self.emitted.deinit();
        var lists = self.merged_drops.valueIterator();
        while (lists.next()) |list| list.deinit(self.allocator);
        self.merged_drops.deinit();
    }

    // ------------------------------------------------------------------
    // Output primitives
    // ------------------------------------------------------------------

    fn write(self: *Emitter, bytes: []const u8) Error!void {
        try self.out.appendSlice(self.allocator, bytes);
    }

    /// Copy source bytes, replacing only tabs registered by placement of
    /// an edited slot. Scalar content and unrelated gaps stay exact.
    fn writeSource(self: *Emitter, from: usize, to: usize) Error!void {
        var copied = from;
        if (self.normalized_tabs.count() > 0) {
            for (self.src[from..to], from..) |c, at| {
                if (c == '\t' and self.normalized_tabs.contains(at)) {
                    try self.write(self.src[copied..at]);
                    try self.writeByte(' ');
                    copied = at + 1;
                }
            }
        }
        try self.write(self.src[copied..to]);
    }

    fn writeByte(self: *Emitter, b: u8) Error!void {
        try self.out.append(self.allocator, b);
    }

    fn writeIndent(self: *Emitter, indent: usize) Error!void {
        for (0..indent) |_| try self.writeByte(' ');
    }

    /// Write an alias, `*name`. A name YAML cannot spell (it is set on
    /// the node directly, past `Document.setAnchor`) is refused rather
    /// than written as output that does not read back.
    fn writeAlias(self: *Emitter, name: []const u8) Error!void {
        if (!internal.validAnchorName(name)) return error.InvalidSyntax;
        try self.writeByte('*');
        try self.write(name);
        self.open_end = self.out.items.len;
    }

    /// Write an anchor, `&name`; see `writeAlias`.
    fn writeAnchor(self: *Emitter, name: []const u8) Error!void {
        if (!internal.validAnchorName(name)) return error.InvalidSyntax;
        try self.writeByte('&');
        try self.write(name);
    }

    /// Write a mapping value indicator (`:` or `: `) after a key. An
    /// anchor name may hold a `:` (spec 6.9.2 `ns-anchor-char`), and a tag
    /// too, so an alias key written `*r: v` names the anchor `r:`, and an
    /// empty key with properties `&c: v` defines `c:` (`!!str: v`, the tag
    /// `!!str:`); after such a token the indicator is kept apart,
    /// `*r : v`.
    fn writeValueIndicator(self: *Emitter, indicator: []const u8) Error!void {
        if (self.open_end == self.out.items.len) try self.writeByte(' ');
        try self.write(indicator);
    }

    /// Whether the entry written last at column `col` is an explicit key
    /// with no value: `? e` and nothing after it. Read from what was
    /// written, past comments and the deeper lines of the key's own text.
    fn endsOpenExplicitKey(self: *const Emitter, col: usize) bool {
        // An entry that shares its line with framing (`- `) opens a mapping
        // of its own; what is written above belongs to another node.
        if (!ctype.isBlankRun(self.pendingLine())) return false;
        const out = self.out.items;
        var pos = out.len - self.pendingLine().len;
        while (pos > 0) {
            const ls = markup.lineStart(out, pos - 1);
            const line = out[ls..markup.newlineAt(out, ls)];
            pos = ls;
            // The entry's own text starts past any `- ` framing (a compact
            // sequence item: `- ? e` puts the entry at column 2).
            var at: usize = 0;
            while (at < line.len and line[at] == ' ') at += 1;
            while (at + 1 < line.len and line[at] == '-' and ctype.isBlank(line[at + 1])) {
                at += 2;
                while (at < line.len and ctype.isBlank(line[at])) at += 1;
            }
            const body = line[at..];
            if (body.len == 0 or body[0] == '#') continue;
            if (at > col) continue;
            if (at < col) return false;
            return body[0] == '?' and (body.len == 1 or ctype.isBlank(body[1]));
        }
        return false;
    }

    /// Before the `:` of an entry with a null key, at column `col`: when the
    /// entry written last is an explicit key with no value (`? e`), a bare
    /// `: v` after it is that key's value and the null key's entry is lost,
    /// so the null key gets its `?` on a line of its own. Says whether it
    /// did.
    fn markNullKey(self: *Emitter, col: usize) Error!bool {
        if (!self.endsOpenExplicitKey(col)) return false;
        try self.writeByte('?');
        try self.newlineAt(col);
        return true;
    }

    /// Whether `key` is a null key the source spells with no text at all:
    /// its entry opens with the `:` (`: v`).
    fn isBareNullKey(self: *const Emitter, key: *const Node) bool {
        const ks = key.src orelse return false;
        return isNullScalar(key) and ks.entry_start < self.src.len and self.src[ks.entry_start] == ':';
    }

    /// Make the key written since `key_start` an explicit one (`? key`)
    /// when it is too long to be implicit, and say whether it did. An
    /// implicit key spans at most 1024 characters up to its `:` (spec
    /// 7.4.2, 8.2.2), and the scanner refuses a longer one, so a long key
    /// written bare was output that does not parse. The key is measured
    /// as written (properties, quotes and escapes included), with room
    /// for a blank before the indicator.
    fn explicitIfLong(self: *Emitter, key_start: usize) Error!bool {
        const written = self.out.items[key_start..];
        const limit = scanner_mod.max_simple_key_chars - 1;
        if (written.len <= limit) return false;
        const chars = utf8.countCodepoints(written) catch limit + 1;
        if (chars <= limit) return false;
        try self.out.insertSlice(self.allocator, key_start, "? ");
        if (self.open_end) |*end| {
            if (end.* >= key_start) end.* += 2;
        }
        return true;
    }

    fn newlineAt(self: *Emitter, indent: usize) Error!void {
        // A literal block scalar already ends on a fresh line; avoid a blank
        // line in that case.
        if (!self.endsWithNewline()) try self.write(self.defaultTerminator());
        try self.writeIndent(indent);
    }

    /// Is the output currently positioned at the start of a line? All
    /// three YAML line breaks count — a chunk emitted verbatim from a
    /// CR-terminated document ends in `\r`, and treating that as
    /// "no newline yet" made the caller write a second terminator.
    fn endsWithNewline(self: *const Emitter) bool {
        const items = self.out.items;
        if (items.len == 0) return false;
        const last = items[items.len - 1];
        return last == '\n' or last == '\r';
    }

    /// The bytes written since the last line terminator: the partially
    /// built current line. Measured from any break, for the same reason
    /// as `endsWithNewline` — measuring from the last `\n` alone made
    /// the current column wrong across CR-terminated lines, and the
    /// column is what re-emitted blocks are indented against.
    fn pendingLine(self: *const Emitter) []const u8 {
        const items = self.out.items;
        var i = items.len;
        while (i > 0) : (i -= 1) {
            if (items[i - 1] == '\n' or items[i - 1] == '\r') return items[i..];
        }
        // The output's first line: a byte order mark there is no content
        // (see `markup.columnOf`), and taken for some it cut the line
        // before the first entry.
        if (std.mem.startsWith(u8, items, "\u{FEFF}")) return items[3..];
        return items;
    }

    /// Write the framing bytes a container carries ahead of its first
    /// entry — an outer `- ` indicator when the container is itself a
    /// sequence item, and properties on a line of their own (`&seq` over
    /// `- a`). They are normally re-emitted with the first original
    /// entry, so a BRAND-NEW first entry has to claim them: written
    /// above the properties, it left them dangling after it
    /// (`- zz\n&seq\n- a`), which does not parse. Returns the gap offset
    /// to continue from.
    fn writeContainerFraming(self: *Emitter, container: *const Node, gap_start: usize) Error!usize {
        const cs = container.src orelse return gap_start;
        if (cs.synthetic) return gap_start;
        const header_end = markup.propertiesLineEnd(self.src, cs.start);
        if (gap_start > cs.start) {
            // Part of the header is written already (the rest of a key's
            // line, `&a` of `&a` over `!!map`): the rest of it still is
            // the container's, and was lost.
            const he = header_end orelse return gap_start;
            if (gap_start >= he) return gap_start;
            try self.writeGap(container, gap_start, he);
            return he;
        }
        try self.writeGap(container, gap_start, cs.start);
        const he = header_end orelse return cs.start;
        try self.writeGap(container, cs.start, he);
        return he;
    }

    /// An emptied container re-emits as `{}` / `[]` straight from the
    /// tree, which skips the slot walk that would otherwise have
    /// re-emitted its framing along with the first entry. When the
    /// container is a sequence ITEM, that framing is the `- ` indicator
    /// — and without it the item vanishes and the `{}` is left dangling
    /// at the parent's column, which does not parse.
    fn writeEmptiedFraming(self: *Emitter, node: *Node) Error!void {
        const cs = node.src orelse return;
        if (cs.synthetic) return;
        const parent = node.parent orelse return;
        if (parent.kind() != .sequence) return;
        // Only the framing: the `{}` / `[]` writes its own properties.
        if (cs.entry_start < cs.start) try self.writeGap(node, cs.entry_start, cs.start);
        // An indicator alone on its line (`-` over `  - x`): the deleted
        // first entry took the next line's indentation with it, and the
        // `[]` at column 0 was no longer the item.
        if (self.pendingLine().len == 0) try self.writeIndent(markup.columnOf(self.src, cs.start));
    }

    /// An emptied BLOCK collection's source still holds the comment and
    /// blank lines that sat between its deleted entries. Writing `{}` /
    /// `[]` alone ate them (`a: 1\n# note\nb: 2` minus both entries came
    /// back as `{}`), although deleting the entries one at a time kept
    /// the comment. Write what the tombstones leave, each line with its
    /// own indentation, and put the `{}` on a fresh line at the value's
    /// column. Blank lines alone are not worth a line of their own.
    fn writeEmptiedInterior(self: *Emitter, node: *Node, indent: usize) Error!void {
        const cs = node.src orelse return;
        if (cs.synthetic or cs.end <= cs.start) return;
        switch (node.data) {
            .mapping => |m| if (m.style == .flow) return,
            .sequence => |s| if (s.style == .flow) return,
            else => return,
        }
        // Indentation the caller laid down to place the value: the
        // surviving lines carry their own, so it comes back out. A `- `
        // framing is not indentation and stays.
        const pending = self.pendingLine();
        const placed = if (pending.len > 0 and std.mem.indexOfNone(u8, pending, " ") == null) pending.len else 0;
        const before = self.out.items.len;
        try self.writeGap(node, cs.start, cs.end);
        const kept = self.out.items[before..];
        // Only comment lines are worth keeping, and only they are safe
        // to: an entry with a synthesized key (`:` alone) leaves no
        // tombstone behind, so its bytes survive the walk although the
        // entry is gone. Anything but comments and blanks means the
        // interior is not ours to re-emit; blanks alone are not worth
        // a line of their own.
        var worth_keeping = false;
        var lines = std.mem.splitScalar(u8, kept, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len == 0) continue;
            if (t[0] != '#') {
                self.out.shrinkRetainingCapacity(before);
                return;
            }
            worth_keeping = true;
        }
        if (!worth_keeping) {
            self.out.shrinkRetainingCapacity(before);
            return;
        }
        if (placed > 0) {
            const start = before - placed;
            std.mem.copyForwards(u8, self.out.items[start..], self.out.items[before..]);
            self.out.shrinkRetainingCapacity(self.out.items.len - placed);
        }
        if (!self.endsWithNewline()) try self.write(self.defaultTerminator());
        try self.writeIndent(indent);
    }

    /// True when the pending line holds nothing but block-entry framing:
    /// indentation and `- `, `? ` or `: ` indicators. The cursor then
    /// already sits where an entry belongs (`- ` left behind by a deleted
    /// first entry, a nested `- - `, the `: ` of an explicit key's
    /// compact value), so no line break is owed -- breaking there cut
    /// `: - b` into `:` and a mis-indented ` - b` -- and a leading block
    /// written for the entry goes above the whole line.
    fn isEntryFraming(pending: []const u8) bool {
        var i: usize = 0;
        while (i < pending.len and pending[i] == ' ') i += 1;
        while (i < pending.len) {
            if (pending[i] != '-' and pending[i] != '?' and pending[i] != ':') return false;
            i += 1;
            if (i >= pending.len or pending[i] != ' ') return false;
            while (i < pending.len and pending[i] == ' ') i += 1;
        }
        return true;
    }

    /// Open a line at `col` for a BRAND-NEW block entry, whose layout
    /// the emitter owns, with its written leading block (if any) above
    /// it. The gap before it may have supplied the indentation already,
    /// none of it (the original indentation went with a deleted
    /// sibling's tombstone), or a whole previous entry. Returns true
    /// when the entry lands on a line the previous entry had already
    /// terminated — nothing downstream will close this one, so the entry
    /// owes its own line terminator. Without it the entry borrows the
    /// NEXT line's newline and swallows a blank separator. A written
    /// block changes none of that: when it goes above indentation the
    /// gap had begun, the next original sibling still breaks the line
    /// (claiming the terminator left the sibling at column 0).
    fn openEntryLine(self: *Emitter, col: usize, leading: ?[]const u8, term: []const u8) Error!bool {
        const pending = self.pendingLine();
        // Framing carries the entry only where the entry begins right after
        // it: a deleted first entry's `- ` for the next one, at the column
        // that follows. `: ` left as an emptied value's indicator, or a
        // finished empty item's `- `, is not the start of a line for an
        // entry of the collection around it (`? d` / `: n: x` made the new
        // key a compact mapping inside `d`'s value).
        const framed = isEntryFraming(pending) and (ctype.isBlankRun(pending) or pending.len == col);
        if (leading) |t| if (t.len > 0) {
            const fresh = pending.len == 0;
            // The block is written above the framing it lifts off, which
            // the entry then continues: so framing that is not this
            // entry's ends its line first (`? d` / `# c` / `: n: x` read
            // as `{d: {n: x}}`).
            if (!fresh and !framed and isEntryFraming(pending)) try self.write(self.defaultTerminator());
            try self.writePendingLeadingText(t, col, term, true);
            return fresh;
        };
        // Fresh line with nothing on it: the indentation is ours to write.
        if (pending.len == 0) {
            try self.writeIndent(col);
            return true;
        }
        // Indentation, or an indicator left by a deleted entry, already
        // in place: keep the original bytes. Blanks that are not this
        // entry's indentation (a whitespace-only last line with no line
        // break after it) cannot stay under the entry: they would put it
        // inside a block scalar above. (Blanks that are such a block's
        // content never get here: see `keepBlockBeforeNew`.)
        if (framed) {
            if (pending.len != col and ctype.isBlankRun(pending)) {
                self.out.shrinkRetainingCapacity(self.out.items.len - pending.len);
                try self.writeIndent(col);
            }
            return false;
        }
        try self.write(self.defaultTerminator());
        try self.writeIndent(col);
        return false;
    }

    /// A block entry starts its own line. Called once its leading gap is
    /// written, this restores the line break when the gap could not: a
    /// deleted first entry's tombstone swallows the line terminator that
    /// would have separated a replacement from the next sibling.
    /// The break goes BEFORE the indentation the gap already wrote, so
    /// the entry keeps its original column byte for byte.
    fn breakBeforeEntry(self: *Emitter, col: usize) Error!void {
        const pending = self.pendingLine();
        if (pending.len == 0) return; // already at a fresh line
        // Indentation, or an indicator a deleted entry left behind: the
        // cursor is already where this entry goes.
        if (isEntryFraming(pending)) return;
        var k = pending.len;
        while (k > 0 and pending[k - 1] == ' ') k -= 1;
        if (k == pending.len) {
            // No indentation was written either: supply the whole prefix.
            try self.write(self.defaultTerminator());
            return self.writeIndent(col);
        }
        try self.out.insertSlice(self.allocator, self.out.items.len - (pending.len - k), self.defaultTerminator());
    }

    // ------------------------------------------------------------------
    // Document level
    // ------------------------------------------------------------------

    /// Layout choices for content the emitter lays out itself: nodes
    /// with no source bytes to copy — a whole document you built, or a
    /// new subtree inside a parsed one. It cannot affect bytes that are
    /// re-emitted verbatim, which is the point of those bytes.
    pub const Options = struct {
        /// Spaces per nesting level. Null measures the document's own
        /// convention and falls back to 2, which is what a parsed
        /// document wants: a new subtree should match the file it lands
        /// in, not the emitter's taste. Set it for a document you built
        /// from nothing, where there is no convention to measure.
        /// Clamped to 1..8.
        indent: ?usize = null,

        /// Nesting past which emission fails rather than recursing.
        /// See `Emitter.max_depth`.
        max_depth: usize = 1000,
    };

    /// Apply `options` to this emitter.
    pub fn configure(self: *Emitter, options: Options) void {
        if (options.indent) |n| self.indent_step = @min(@max(n, 1), 8);
        self.forced_indent = options.indent != null;
        self.max_depth = options.max_depth;
    }

    /// Serialize `doc` into the output list. Parsed documents re-emit
    /// byte-faithfully outside modified slots; programmatic documents
    /// emit normalized.
    pub fn emitDocument(self: *Emitter, doc: *const Document) Error!void {
        self.normalized_tabs.clearRetainingCapacity();
        if (self.preceding_tabs) |tabs| {
            var keys = tabs.keyIterator();
            while (keys.next()) |at| try self.normalized_tabs.put(self.allocator, at.*, {});
        }
        self.directives = doc.tag_directives.items;
        defer self.directives = &.{};
        if (doc.source) |src| {
            self.src = src;
            defer self.src = "";
            self.terminator = firstTerminator(src);
            defer self.terminator = "\n";
            return self.emitFaithful(doc);
        }

        var have_directives = false;
        if (doc.version) |v| {
            var buf: [32]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "%YAML {d}.{d}\n", .{ v.major, v.minor }) catch unreachable;
            try self.write(line);
            have_directives = true;
        }
        for (doc.tag_directives.items) |td| {
            // Piecewise: handles/prefixes are user-supplied and may be
            // arbitrarily long.
            try self.write("%TAG ");
            try self.write(td.handle);
            try self.writeByte(' ');
            try self.write(td.prefix);
            try self.write(self.defaultTerminator());
            have_directives = true;
        }

        const root = doc.root orelse {
            if (have_directives) try self.write("---\n");
            return;
        };

        if (rootBlockWithProperties(root)) {
            // Valid YAML without the marker, but libfyaml (and so the
            // readers built on it) fails a document that opens with
            // properties and then a block scalar (`&r |-`) with "missing
            // document start"; on the marker's line it reads fine.
            try self.write("--- ");
        } else if (have_directives or doc.explicit_start) try self.write("---\n");
        try self.emitNode(root, 0);
        if (!self.endsWithNewline()) try self.write(self.defaultTerminator());
        if (doc.explicit_end) try self.write("...\n");
    }

    /// A byte order mark that is content -- the first bytes of a key or
    /// value, which the parser keeps as libfyaml does -- can end up opening
    /// the output when what stood before it is deleted, and the reader
    /// then drops it as an encoding mark (`\u{FEFF}b: 2` read back as
    /// `b`). A stream's own mark goes in front of it: that one is dropped,
    /// and the content keeps its own.
    fn guardContentBom(self: *Emitter, doc: *const Document, out_start: usize) Error!void {
        if (out_start != 0) return;
        if (!std.mem.startsWith(u8, self.out.items, "\u{FEFF}")) return;
        if (doc.region_start == 0 and std.mem.startsWith(u8, self.src, "\u{FEFF}")) return;
        try self.out.insertSlice(self.allocator, 0, "\u{FEFF}");
    }

    /// A root scalar with an anchor or tag that will be written as a
    /// block scalar (see `emitDocument`).
    fn rootBlockWithProperties(root: *const Node) bool {
        if (root.anchor == null and root.tag == null) return false;
        const s = switch (root.data) {
            .scalar => |s| s,
            else => return false,
        };
        const style = chooseScalarStyle(s.value, s.style, 0, true, false);
        return style == .literal or style == .folded;
    }

    // ------------------------------------------------------------------
    // Faithful emission: unmodified subtrees re-emit verbatim.
    //
    // Contract: slot emitters (`emitPair`, `emitItem`) receive the
    // source offset where the *gap* into their entry begins (just past
    // the previous entry's original bytes) and return the offset where
    // the next gap starts. Gaps are verbatim source bytes with removed
    // entries tombstoned, so comments, blank lines and indentation
    // between surviving entries survive edits byte for byte.
    // ------------------------------------------------------------------

    fn emitFaithful(self: *Emitter, doc: *const Document) Error!void {
        const out_start = self.out.items.len;
        try self.emitFaithfulBody(doc);
        try self.guardContentBom(doc, out_start);
    }

    fn emitFaithfulBody(self: *Emitter, doc: *const Document) Error!void {
        const src = self.src;
        // Adopt the document's indentation convention before emitting
        // anything, so new subtrees match the file they land in. Bounded
        // because a pathological source (or a tab-indented one measured
        // in columns) must not make the emitter write absurd runs of
        // spaces; two is the YAML house default when unmeasurable.
        if (!self.forced_indent) {
            if (doc.root) |root| {
                if (self.inferIndentStep(root, 0)) |step| {
                    self.indent_step = @min(@max(step, 1), 8);
                }
            }
        }
        // The head is verbatim, except for tombstones: a leading comment
        // block rewritten on the first entry lives here, and the root
        // container's tombstone list is what removes the old lines.
        if (doc.root) |root| {
            if (root.src != null) {
                try self.writeGap(root, doc.region_start, doc.body_start);
            } else {
                try self.writeSource(doc.region_start, doc.body_start);
            }
        } else {
            try self.writeSource(doc.region_start, doc.body_start);
        }
        var stop = doc.body_start;
        if (doc.root) |root| {
            // A leading block written on the root: its old lines were
            // tombstoned out of the head above, and nothing else writes
            // the new ones -- the root has no entry slot of its own.
            const col = markup.columnOf(src, doc.body_start);
            // A root sharing the `---` line leaves it for a line of its
            // own below the block, at column 0 (`--- {a: 1}`).
            const block_col = if (isEntryFraming(self.pendingLine())) col else 0;
            if (root.pending_leading) |pt| try self.writePendingLeadingText(pt, block_col, self.terminatorAt(doc.body_start), false);
            stop = try self.emitRoot(root, col, doc.body_end);
        } else if (doc.body_end > doc.body_start) {
            // A root removed from a parsed document (`doc.root = null`):
            // its bytes go with it, and the head and tail stay. Copied, the
            // old root came back as if nothing had been done.
            stop = doc.body_end;
        }
        // An empty tail too: a root written where an empty document had
        // none ends the region, and the file's final line break still
        // has to be written (`---` set to `x` lost it).
        if (stop <= doc.region_end) {
            // Deleted-entry tombstones of the root container can reach
            // into the tail (when the last surviving entry is new).
            const before = self.out.items.len;
            // A tombstone can consume the terminator that separated the
            // document's last emission from a surviving tail comment --
            // deleting the only real entry of a document with a trailing
            // comment emitted `{}# delta`, which does not parse -- and a
            // replaced root has none of its own (`x...` after an empty
            // root was set). When the first LIVE tail byte is a comment,
            // or opens a line of its own in the source (an end marker),
            // and the cursor is mid-line, re-own the break. (Surfaced
            // when `parse` stopped dropping the tail.)
            if (doc.root) |root| if (!self.endsWithNewline()) if (try self.firstLiveTail(root, stop, doc.region_end)) |at| {
                if (src[at] == '#' or (at == markup.lineStart(src, at) and !ctype.isBreak(src[at]))) {
                    try self.write(self.defaultTerminator());
                }
            };
            if (doc.root != null and doc.root.?.src != null) {
                try self.writeGap(doc.root.?, stop, doc.region_end);
            } else {
                try self.writeSource(stop, doc.region_end);
            }
            // If everything remaining was deleted, the file's final
            // newline is still structural: keep the output terminated,
            // with the source's own break (a CR-only file too).
            if (self.out.items.len == before and self.out.items.len > 0 and
                !ctype.isBreak(self.out.items[self.out.items.len - 1]) and
                src.len > 0 and ctype.isBreak(src[src.len - 1]))
            {
                try self.write(self.defaultTerminator());
            }
        }
    }

    /// Emit the root node; returns the source offset where the document
    /// tail begins. `orig_end` is the original root extent, used when
    /// the root was replaced by a programmatic node.
    fn emitRoot(self: *Emitter, node: *Node, indent: usize, orig_end: usize) Error!usize {
        const s = node.src orelse {
            // Root replaced by a programmatic node: emit normalized and
            // keep the original tail.
            var at = indent;
            // Blanks alone ahead of the root (`\t{}`) are no separator: a
            // tab there is indentation, which a block cannot follow.
            if (ctype.isBlankRun(self.pendingLine())) {
                self.out.shrinkRetainingCapacity(self.out.items.len - self.pendingLine().len);
                at = 0;
            }
            const pending = self.pendingLine();
            if (pending.len > 0 and !internal.inlineValue(node)) {
                // A block collection cannot open on the line of a `---`
                // or after a tab (`--- - x` does not parse): a line of
                // its own, at column 0, and no blanks left behind.
                while (self.out.items.len > 0 and ctype.isBlank(self.out.items[self.out.items.len - 1])) self.out.items.len -= 1;
                if (self.pendingLine().len > 0) try self.write(self.defaultTerminator());
                at = 0;
            } else if (pending.len > 0 and !ctype.isBlank(pending[pending.len - 1])) {
                // `---` with nothing after it: `---x` is not a marker.
                try self.writeByte(' ');
            }
            try self.placeBlock(node, orig_end);
            defer self.endBlockPlacement();
            _ = try self.emitContent(node, at);
            if (self.endsWithNewline()) return self.pastKeptBlanks(node, markup.lineEnd(self.src, orig_end));
            return orig_end;
        };
        if (s.synthetic) {
            // An empty document: head and tail only, and the root's
            // properties when it has some (`--- &x`), which were dropped.
            if (node.anchor != null or node.tag != null) {
                const pending = self.pendingLine();
                if (pending.len > 0 and !ctype.isBlank(pending[pending.len - 1])) try self.writeByte(' ');
                _ = try self.writeProperties(node);
            }
            return s.end;
        }
        if (try self.writeCleanSlice(node, s.entry_start)) |end| return end;
        switch (node.data) {
            // Modified scalar/alias: re-emit content, then the original
            // line remainder (or a written trailing comment) and tail
            // from there.
            .scalar, .alias => {
                try self.placeBlock(node, s.end);
                defer self.endBlockPlacement();
                _ = try self.emitContent(node, indent);
                if (self.endsWithNewline()) {
                    return self.pastKeptBlanks(node, markup.lineEnd(self.src, s.end));
                }
                return self.writeEntryTail(node, s.end);
            },
            // Modified container: its slot walk consumes through the
            // last entry's line end.
            else => {
                // A changed flow root also owns the separation after its
                // closing bracket; its inner slot walk cannot see it.
                if (internal.inlineValue(node)) try self.placeBlock(node, s.end);
                defer self.endBlockPlacement();
                return self.emitContent(node, indent);
            },
        }
    }

    /// A block scalar's token can swallow trailing empty lines the
    /// chomping then discards or keeps as value; its slot ends before
    /// them, so they sit at the start of the next entry's gap. A
    /// BRAND-NEW entry must write them BEFORE itself — they are the
    /// block's kept trailing breaks or its separator — or they end up
    /// after it and a keep-chomped block loses its content (corpus
    /// K858, found by the preservation sweep). Returns the advanced gap
    /// offset. Only fires when the sibling ending at `gap` is a block
    /// scalar; blanks after other scalars stay separator-in-the-gap.
    fn consumeBlockTrailingBlanks(self: *Emitter, container: *const Node, gap: usize) Error!usize {
        const src = self.src;
        var prev_value: ?*const Node = null;
        switch (container.data) {
            .mapping => |m| for (m.pairs.items) |p| {
                if (p.value.src) |vs| {
                    if (vs.end <= gap) prev_value = p.value;
                }
            },
            .sequence => |sq| for (sq.items.items) |it| {
                if (it.src) |is| {
                    if (is.end <= gap) prev_value = it;
                }
            },
            else => {},
        }
        // The block can be the last entry of a collection that is the
        // sibling: its breaks are just as much at the end of that sibling.
        var v = prev_value orelse return gap;
        var guard: usize = 0;
        while (guard < self.max_depth) : (guard += 1) {
            switch (v.data) {
                .mapping => |m| v = if (m.pairs.items.len > 0) m.pairs.items[m.pairs.items.len - 1].value else return gap,
                .sequence => |sq| v = if (sq.items.items.len > 0) sq.items.items[sq.items.items.len - 1] else return gap,
                else => break,
            }
        }
        if (v.kind() != .scalar) return gap;
        if (v.data.scalar.style != .literal and v.data.scalar.style != .folded) return gap;

        // Whole lines at a time: stepping one byte past a line break
        // stopped between the CR and LF of a CRLF, and the new entry went
        // in between them (`a\r- c\r\n\n`, a different keep value).
        var g = gap;
        while (g < src.len) {
            const nl = markup.newlineAt(src, g);
            if (nl < g) break; // never slice inverted (defensive)
            if (std.mem.indexOfNone(u8, src[g..nl], " \t") != null) break; // content line
            const next = markup.lineEnd(src, g);
            if (next <= g) break;
            g = next;
        }
        if (g > gap) {
            try self.writeSource(gap, g);
            return g;
        }
        return gap;
    }

    /// Emit a mapping entry. `gap_start` is where this entry's leading
    /// gap begins in the source; returns where the next gap begins.
    fn emitPair(self: *Emitter, container: *const Node, pair: Pair, entry_col: usize, gap_start: usize) Error!usize {
        const key = pair.key;
        const value = pair.value;

        // Fast path: the whole entry is original and untouched.
        if (self.nodeClean(key) and self.nodeClean(value)) {
            if (pair.src_end) |pend| {
                try self.emitted.put(key, {});
                try self.emitted.put(value, {});
                try self.writeGap(container, gap_start, key.src.?.entry_start);
                try self.breakBeforeEntry(entry_col);
                try self.writeSource(key.src.?.entry_start, pend);
                return pend;
            }
        }
        return self.emitPairEdited(container, pair, entry_col, gap_start);
    }

    /// Re-emission path for a mapping entry that gained, lost or
    /// changed content.
    fn emitPairEdited(self: *Emitter, container: *const Node, pair: Pair, entry_col: usize, gap_start: usize) Error!usize {
        const src = self.src;
        const key = pair.key;
        const value = pair.value;
        const ks = key.src;
        // A key with bytes of its own. Whether they can be copied is
        // `nodeClean`'s call, as for any value: a key given an anchor or
        // tag after parsing is modified, and its old bytes would drop it.
        const key_spanned = ks != null and !ks.?.synthetic;
        const pair_end = pair.src_end;
        const value_empty = pairEndsAtColon(pair);

        // Leading gap: original bytes up to the entry's key. Brand-new
        // pairs derive their own newline + column instead and leave the
        // gap anchor untouched for the next original sibling.
        if (ks) |s| {
            if (!s.synthetic) {
                // A written leading block replaces the entry's own
                // lines (the tombstoned old block is skipped in the
                // gap). The gap runs up to the key as usual, leaving the
                // entry's line begun -- indentation and any outer `- `
                // -- and the block writer lifts that above the new
                // lines. The key's own framing is written below from
                // entry_start; re-assembling the line here as well
                // doubled it (`- - k: v`, `? ? k`), and stopping the gap
                // at the line start lost an item's `- ` before `? k`.
                try self.writeGap(container, gap_start, s.entry_start);
                const pending = internal.pairLeadingOverride(src, key, value);
                if (pending != null) {
                    const col = markup.columnOf(src, s.entry_start);
                    try self.writePendingLeadingText(pending, col, self.terminatorAt(s.entry_start), false);
                }
                try self.breakBeforeEntry(entry_col);
            } else {
                // A SYNTHETIC key has no bytes of its own — its span is
                // a point borrowed from the following token — but the
                // entry still occupies a line, and the gap in front of
                // that point is real: it holds the terminator that
                // separates this entry from the previous one.
                //
                // Skipping the gap entirely (which is what this branch
                // used to do by falling through) dropped that
                // terminator as soon as any sibling was deleted, so
                // `a: 1\nb:\n  - y: z\n: 1\n` minus `$.a` emitted
                // `b:\n  - y: z: 1\n` — two lines joined into one, and
                // output this library cannot reparse. Only the edited
                // path reaches here; an untouched region is emitted
                // verbatim in one slice.
                try self.writeGap(container, gap_start, s.entry_start);
                // With no key bytes, the value holds the entry line's
                // written block (`: a`); it was accepted and never
                // written.
                if (internal.pairLeadingOverride(src, key, value)) |pt| {
                    try self.writePendingLeadingText(pt, markup.columnOf(src, s.entry_start), self.terminatorAt(s.entry_start), false);
                }
                try self.breakBeforeEntry(entry_col);
                // A bare null key's span is synthetic, so it is never
                // clean and always comes this way: see `markNullKey`.
                if (self.isBareNullKey(key)) _ = try self.markNullKey(entry_col);
            }
        } else if (pair_end == null) {
            // Brand-new pair. While the previous entry's line is still
            // open, its remainder — a trailing comment, or plain
            // trailing blanks — belongs to THAT entry: write it before
            // opening a line of our own, or the new entry slots in
            // ahead of it and the next sibling's gap re-attaches the
            // bytes to the wrong line.
            var gap = gap_start;
            var owed_terminator = false;
            // "Still open" means a previous ENTRY is on the pending
            // line — not that the output happens not to end in a
            // newline. Nothing written yet, or only indentation and
            // `- ` framing, is this entry's own line, and the source
            // bytes ahead of the gap are then the container's FIRST
            // line: when every original entry was deleted, that line
            // is a tombstone. Copying it verbatim resurrected the
            // deleted entry (`a: 1` minus `$.a` plus `$.b` came back as
            // `a: 1\nb: Z\n`), and at the first item of a sequence
            // glued the new key after the old one, which did not parse.
            // The remainder is written through the tombstone-aware gap
            // walk for the same reason.
            const open = self.pendingLine();
            if (open.len > 0 and !isEntryFraming(open) and markup.newlineAt(src, gap) > gap) {
                const le = markup.lineEnd(src, gap);
                try self.writeGap(container, gap, le);
                gap = le;
                // The remainder took the line terminator along with it
                // (or a tombstone did); this entry now owes the line
                // ending either way.
                owed_terminator = true;
            }
            gap = try self.writeContainerFraming(container, gap);
            gap = try self.consumeBlockTrailingBlanks(container, gap);
            const pending = internal.pairLeadingOverride(src, key, value);
            if (try self.openEntryLine(entry_col, pending, self.terminatorAt(gap))) {
                owed_terminator = true;
            }
            try self.placeNewBlock(container, gap);
            defer self.endBlockPlacement();
            const offered = self.offerHeaderComment(value);
            try self.emitEntry(key, value, entry_col);
            try self.writeOwedTrailing(value, offered);
            if (owed_terminator and !self.endsWithNewline()) try self.write(self.defaultTerminator());
            if (self.endsWithNewline()) return self.pastKeptBlanksIn(container, try self.pastTakenBreak(container, gap));
            return gap;
        }

        // Key. `key_end` is where the source bytes after it begin: a
        // re-emitted block collection key's walk consumes through its
        // last entry's line break, which the gap to the value must not
        // write again (a blank line before `: v`).
        const expl = key_spanned and explicitKeySpan(src, ks.?.entry_start, ks.?.start);
        var key_end: usize = if (ks) |s| s.end else 0;
        if (key_spanned and self.nodeClean(key)) {
            try self.emitted.put(key, {});
            try self.writeSource(ks.?.entry_start, ks.?.end);
            if (endsOpen(key)) self.open_end = self.out.items.len;
        } else {
            try self.emitted.put(key, {});
            // A modified key keeps its framing -- the `- ` or `? ` in
            // [entry_start, start) -- and re-emits only its content. A
            // block collection key's own walk writes that framing with
            // its first entry, as for items (`? ? - a` otherwise).
            if (key_spanned and !framingOwnedByContent(key)) try self.writeSource(ks.?.entry_start, ks.?.start);
            const key_col = if (ks) |s| markup.columnOf(src, s.start) else entry_col;
            const key_start = self.out.items.len;
            const stop = try self.emitKeyContent(key, key_col, expl);
            if (key_spanned and stop > key_end) key_end = stop;
            // Grown past what an implicit key may hold: `? key`, with the
            // source's value indicator on the next line at the key's
            // column, where an explicit key's belongs.
            if (!expl and key.data == .scalar and try self.explicitIfLong(key_start)) {
                try self.writeNewlineIndent(key_col);
                while (key_end < src.len and ctype.isBlank(src[key_end])) key_end += 1;
            }
        }

        // Valueless entry (`key:` / `? key`): emit the original colon
        // bytes and stop.
        if (value_empty) {
            if (ks != null and pair_end != null) {
                try self.writeSource(@min(key_end, pair_end.?), pair_end.?);
                return self.writeEntryTail(value, pair_end.?);
            }
            try self.writeValueIndicator(":");
            if (pair_end) |pe| return self.writeEntryTail(value, pe);
            return gap_start;
        }

        // Colon bytes between key and value, then the value itself.
        if (value.src) |vs| {
            if (!vs.synthetic) {
                // Original layout (": " or a block ":\n    "). For a
                // block value these bytes carry its FIRST entry's
                // indentation, so they must honor that container's
                // tombstones: deleting the first child otherwise leaves
                // the indent behind for the new first child to add its
                // own on top of (2 -> 4).
                //
                // Unless every entry is gone. A surviving entry arrives
                // carrying its own indentation, which is what makes the
                // tombstone the right answer above; an emptied
                // container has no successor to carry anything, so the
                // `{}` / `[]` standing in for it would be written
                // wherever the cursor happens to sit -- column 0, where
                // it is no longer the value of its key and no longer
                // parses. These bytes place the VALUE; only their
                // overlap with the first entry ever belonged to that
                // entry.
                if (ks) |s| {
                    if (emptiedCollection(value)) {
                        if (value.pending_leading) |pt| {
                            // A written (or deleted) block replaced the
                            // comment lines here: through the tombstones,
                            // then the block, then the indentation the
                            // deleted first entry took, at its column.
                            try self.writeGap(value, key_end, vs.entry_start);
                            const vcol = markup.columnOf(src, vs.entry_start);
                            if (pt.len > 0 and markup.lineStart(src, vs.entry_start) != markup.lineStart(src, s.start)) {
                                try self.writePendingLeadingText(pt, vcol, self.terminatorAt(vs.entry_start), true);
                            } else if (self.pendingLine().len == 0) {
                                try self.writeIndent(vcol);
                            }
                        } else {
                            try self.writeSource(key_end, vs.entry_start);
                        }
                        // The key's own column: a first key's
                        // entry_start is the `- ` of the item it opens.
                        try self.indentEmptied(markup.columnOf(src, s.start));
                    } else if (value.pending_leading != null and
                        markup.lineStart(src, vs.entry_start) != markup.lineStart(src, s.start))
                    {
                        // A written leading block for a BLOCK value
                        // replaces the comment lines between the key's
                        // colon and the value's first line (tombstoned
                        // out of the gap), and goes above the value's
                        // line, which the gap has begun: its indentation,
                        // and for an explicit key's value the `: `
                        // indicator, which stopping the gap at the line
                        // start dropped. (An inline value's block belongs
                        // to the pair and was already written at the
                        // key's gap.)
                        try self.writeGap(value, key_end, vs.entry_start);
                        const vcol = markup.columnOf(src, vs.entry_start);
                        try self.writePendingLeadingText(value.pending_leading, vcol, self.terminatorAt(vs.entry_start), false);
                    } else {
                        try self.writeGap(value, key_end, vs.entry_start);
                    }
                }
                if (try self.writeCleanSlice(value, vs.entry_start)) |vend| {
                    return self.writeEntryTail(value, pair_end orelse vend);
                }
                try self.placeBlock(value, pair_end orelse vs.end);
                defer self.endBlockPlacement();
                // An original block scalar re-emitted here keeps the
                // column its content had; the value's own column (the
                // `|` after `key: `) is no indentation the file uses.
                const vcol = self.blockContentColumn(value) orelse
                    if (value.data == .scalar) entry_col + self.indent_step else markup.columnOf(src, vs.start);
                const stop = try self.emitContent(value, vcol);
                // A container walk that reached the line end already
                // consumed the terminator; deeper slots must not write
                // it twice. A re-emitted block scalar closes its own
                // line with its chomping break.
                const base = pair_end orelse vs.end;
                const le = markup.lineEnd(src, base);
                // Not while a written trailing comment is owed: at the end of a
                // file with no final line break the walk reaches the line end
                // too, and the comment was dropped.
                if (stop >= le and value.pending_trailing == null) return stop;
                if (self.endsWithNewline()) return self.pastKeptBlanks(value, le);
                // Write the remainder of the line the walk actually
                // stopped on — when the value's LAST entry was deleted,
                // `base` sits on a tombstoned line whose remainder is
                // that entry's trailing comment, and writing it would
                // overwrite the surviving entry's own. `stop` only says
                // where the next gap starts, so it is usable just when
                // it points at live bytes: after a brand-new last entry
                // it still sits inside the deleted entry's text.
                const from = if (stop < base and !try self.dropCovers(value, stop)) stop else base;
                _ = try self.writeEntryTail(value, from);
                // Advance past the value's original extent either way,
                // so the tombstoned tail is not re-emitted.
                return le;
            }
            // Replaced by an empty value node: normalized colon. An
            // explicit key needs none — `? key` is already the whole
            // entry — and `? key: ` would not parse; unless the value
            // has properties to write, which go after a value indicator
            // on a line of its own (`? a` over `: &x`), not on the key.
            if (!expl) {
                try self.writeValueIndicator(": ");
            } else if (value.anchor != null or value.tag != null) {
                try self.writeNewlineIndent(markup.columnOf(src, ks.?.entry_start));
                try self.write(": ");
            }
            _ = try self.emitContent(value, entry_col + self.indent_step);
            if (pair_end) |pe| return self.writeEntryTail(value, pe);
            return gap_start;
        }
        // Brand-new value: layout by its shape.
        if (pair_end) |pe| try self.placeBlock(value, pe) else try self.placeNewBlock(container, gap_start);
        defer self.endBlockPlacement();
        if (expl) {
            // `? key` gaining a value it did not have: the value
            // indicator goes on its own line at the indicator column.
            // Writing ": value" after the key text would emit
            // `? key: value`, which is not YAML.
            const icol = markup.columnOf(src, ks.?.entry_start);
            try self.writeNewlineIndent(icol);
            try self.write(": ");
            _ = try self.emitContent(value, icol + self.indent_step);
        } else if (internal.inlineValue(value)) {
            try self.writeValueIndicator(": ");
            _ = try self.emitContent(value, entry_col + self.indent_step);
        } else {
            try self.writeValueIndicator(":");
            try self.writeNewlineIndent(entry_col + self.indent_step);
            _ = try self.emitContent(value, entry_col + self.indent_step);
        }
        // A re-emitted block scalar closed its own line with its
        // chomping break; only advance the gap anchor.
        if (pair_end) |pe| {
            const le = markup.lineEnd(src, pe);
            if (self.endsWithNewline()) return self.pastKeptBlanks(value, le);
            return self.writeEntryTail(value, pe);
        }
        return gap_start;
    }

    /// Emit a sequence item slot; same gap contract as `emitPair`.
    fn emitItem(self: *Emitter, container: *const Node, item: *Node, entry_col: usize, gap_start: usize) Error!usize {
        const src = self.src;
        const s = item.src orelse {
            // Brand-new or moved item: sibling-local indentation. The
            // previous entry's trailing comment belongs to it (see the
            // brand-new pair case in `emitPairEdited`) — but only an
            // ORIGINAL sibling BEFORE this one owns the bytes at
            // `gap_start`. An item spliced ahead of every original
            // item finds `gap_start` on the SUCCESSOR's line, and
            // taking its remainder here would emit that line ahead
            // of itself and duplicate it later.
            var has_original_prev = false;
            if (container.data == .sequence) {
                for (container.data.sequence.items.items) |it| {
                    if (it == item) break;
                    if (it.src) |is| {
                        if (!is.synthetic) {
                            has_original_prev = true;
                            break;
                        }
                    }
                }
            }
            var gap = gap_start;
            var owed_terminator = false;
            if (has_original_prev and !self.endsWithNewline() and markup.newlineAt(src, gap) > gap) {
                gap = try self.writeRemainder(gap);
                owed_terminator = true; // see the pair case
            }
            gap = try self.writeContainerFraming(container, gap);
            gap = try self.consumeBlockTrailingBlanks(container, gap);
            if (try self.openEntryLine(entry_col, item.pending_leading, self.terminatorAt(gap))) {
                owed_terminator = true;
            }
            try self.write("- ");
            try self.placeNewBlock(container, gap);
            defer self.endBlockPlacement();
            const offered = self.offerHeaderComment(item);
            _ = try self.emitContent(item, entry_col + 2);
            try self.writeOwedTrailing(item, offered);
            if (owed_terminator and !self.endsWithNewline()) try self.write(self.defaultTerminator());
            // An item with no content left only its `- ` on the line,
            // which the next item takes for its own framing (`- - x`, a
            // nested sequence): the line ends here.
            if (!self.endsWithNewline() and isEntryFraming(self.pendingLine())) {
                while (self.out.items.len > 0 and self.out.items[self.out.items.len - 1] == ' ') self.out.items.len -= 1;
                try self.write(self.defaultTerminator());
            }
            if (self.endsWithNewline()) {
                // The framing this item took from the gap was the next
                // original item's indentation, and that item's own gap
                // starts past it: a block ending the line here left it at
                // column 0 (`- |` inserted first, then `- x`). Put it back.
                if (nextOriginalItem(container, item)) |next| {
                    const ns = next.src.?;
                    if (!self.indentStillToCome(container, gap, ns.entry_start)) {
                        try self.writeIndent(markup.columnOf(src, ns.entry_start));
                    }
                }
                // A keep-chomped block takes the blank lines after it into
                // its value; the next entry's gap must not write them again.
                return self.pastKeptBlanksIn(container, try self.pastTakenBreak(container, gap));
            }
            return gap;
        };
        if (self.emitted.contains(item)) {
            if (item.anchor) |a| {
                try self.writeGap(container, gap_start, s.entry_start);
                try self.breakBeforeEntry(entry_col);
                try self.writeAlias(a);
                return markup.lineEnd(src, s.end);
            }
            return error.AliasCycle;
        }
        // A written leading block replaces the item's own comment lines
        // (tombstoned out of the gap) and goes above the item's line,
        // which the gap has begun; the block writer lifts that above the
        // new lines (see the pair case). The item's `- ` is then written
        // by the rule below and nowhere else: re-assembling it here as
        // well doubled it for a block collection item, whose first entry
        // carries it (`- - name: x`).
        if (s.synthetic) if (markup.emptyItemDash(src, s.entry_start)) |dash| if (gap_start <= dash) {
            // An empty item's span is a point borrowed from the next
            // token, past its own `-`, comment and line break: taken
            // from there, a new item ahead of it had the dash glued on
            // (`- - x-`), and its properties had nowhere to go.
            try self.writeGap(container, gap_start, dash);
            try self.breakBeforeEntry(entry_col);
            // A line a block scalar written ahead of it just ended: its
            // indentation went with the framing that item took.
            if (self.pendingLine().len == 0) try self.writeIndent(entry_col);
            try self.emitted.put(item, {});
            try self.writeByte('-');
            if (item.anchor != null or item.tag != null) {
                try self.writeByte(' ');
                _ = try self.writeProperties(item);
            }
            try self.writeGap(container, dash + 1, s.entry_start);
            return s.end;
        };
        try self.writeGap(container, gap_start, s.entry_start);
        if (item.pending_leading != null) {
            const col = markup.columnOf(src, s.entry_start);
            try self.writePendingLeadingText(item.pending_leading, col, self.terminatorAt(s.entry_start), false);
        }
        try self.breakBeforeEntry(entry_col);
        if (!s.synthetic) {
            if (try self.writeCleanSlice(item, s.entry_start)) |end| return end;
            try self.emitted.put(item, {});
            // [entry_start, start) is the item's `- ` framing. A block
            // collection's slot walk re-emits it (the walk starts at
            // entry_start, and its first entry carries the indicator),
            // and the emptied-collection path writes it on its own.
            // Everything else -- a scalar, an alias, a flow collection
            // with entries -- is emitted from `start`, so the indicator
            // went missing and the item stopped being one: `- {a: 1}`
            // with `$[0].a` set wrote `{a: Z}` at the parent's column,
            // and a refilled `- {}` did not parse at all.
            if (!framingOwnedByContent(item)) {
                try self.writeSource(s.entry_start, s.start);
            }
            try self.placeBlock(item, s.end);
            defer self.endBlockPlacement();
            const stop = try self.emitContent(item, self.blockContentColumn(item) orelse markup.columnOf(src, s.start));
            // A container walk that re-emitted its last entry already
            // consumed the line terminator; writing the remainder on top
            // of that would append a blank line after the item.
            const le = markup.lineEnd(src, s.end);
            // Not while a written trailing comment is owed: at the end of a
            // file with no final line break the walk reaches the line end
            // too, and the comment was dropped.
            if (stop >= le and item.pending_trailing == null) return stop;
            if (self.endsWithNewline()) return self.pastKeptBlanks(item, le);
            return self.writeEntryTail(item, s.end);
        }
        // Synthesized empty item: the entry shell only.
        try self.emitted.put(item, {});
        try self.writeSource(s.entry_start, s.start);
        return s.end;
    }

    /// Where the next gap starts after `node` was re-emitted, given the
    /// offset `le` its original line ended at. A block written with keep
    /// chomping already holds all its trailing line breaks, and would
    /// absorb any blank line after it into its value -- the source's own
    /// blank lines there, which were the old block's kept breaks, then
    /// doubled them on every edit (`keep\n\n` read back `keep\n\n\n`).
    /// So those are skipped.
    /// Will the gap from `gap` to the entry at `entry` write that entry's
    /// indentation? Not when this entry already took it as framing (it
    /// lies before `gap`), nor when a replaced sibling's tombstone covers
    /// it.
    fn indentStillToCome(self: *const Emitter, container: *const Node, gap: usize, entry: usize) bool {
        const ls = markup.lineStart(self.src, entry);
        if (ls < gap) return false;
        // One range at a time, not the merged view (`dropsOf`): it asks
        // whether a single tombstone spans the line start and reaches
        // the entry, and two touching ranges merged into one would.
        for (Document.droppedOf(container)) |d| {
            if (d[0] < entry and d[1] > ls) return false;
        }
        return true;
    }

    /// Where the gap after a brand-new entry that ended its own line
    /// resumes. The entry opened that line by breaking the one the gap
    /// was on, so the source's break still ahead (past any tombstones)
    /// is taken: written too, it left a blank line after a block scalar
    /// (`b: 1` then a new `mv: |`), or after an empty item's `- -`.
    fn pastTakenBreak(self: *Emitter, container: *const Node, gap: usize) Error!usize {
        const src = self.src;
        var next = gap;
        if (next < src.len) next = coverEnd(try self.dropsOf(container), next) orelse next;
        if (next < src.len and markup.lineStart(src, next) != next and ctype.isBreak(src[next])) {
            return markup.lineEnd(src, next);
        }
        return next;
    }

    /// The first item after `item` in `container` that has source bytes.
    fn nextOriginalItem(container: *const Node, item: *const Node) ?*const Node {
        const items = switch (container.data) {
            .sequence => |sq| sq.items.items,
            else => return null,
        };
        var after = false;
        for (items) |it| {
            if (after) if (it.src) |is| if (!is.synthetic) return it;
            if (it == item) after = true;
        }
        return null;
    }

    /// `pastKeptBlanks` from a brand-new entry's gap in `container`,
    /// where the blank lines can sit behind a replaced entry's tombstone.
    fn pastKeptBlanksIn(self: *Emitter, container: *const Node, from: usize) Error!usize {
        if (self.kept_end != self.out.items.len) return from;
        return self.skipBlankLines(container, from);
    }

    fn pastKeptBlanks(self: *Emitter, node: *const Node, le: usize) Error!usize {
        if (self.kept_end != self.out.items.len) return le;
        return self.skipBlankLines(node.parent, le);
    }

    /// The offset of the first line at or after `from` that is not blank,
    /// running through the lines of entries deleted from `holder` (or from
    /// what holds it): they are not written, so the blanks behind them are
    /// what would follow. A keep-chomped block takes those into its value,
    /// and behind a deleted entry they were missed (`pastKeptBlanks` looked
    /// only at the line after the block, and `Chomping:` stood there).
    fn skipBlankLines(self: *Emitter, holder: ?*const Node, from: usize) Error!usize {
        var i = from;
        while (i < self.src.len) {
            if (try self.droppedEnd(holder, i)) |end| {
                i = end;
                continue;
            }
            const next = markup.lineEnd(self.src, i);
            if (next == i or !ctype.isBlankRun(self.src[i..next])) break;
            i = next;
        }
        return i;
    }

    /// A mapping key's own content, under the rules for keys. An
    /// implicit key is one line, so a scalar key is never a block
    /// scalar there; `emitContent` would write a multi-line key as `|-`
    /// and its lines, which reads back as a different mapping. An
    /// explicit key (`? `) takes any form.
    /// Returns what `emitContent` does: the source offset its bytes
    /// reach (a scalar's end, a container walk's stop).
    fn emitKeyContent(self: *Emitter, key: *Node, col: usize, explicit: bool) Error!usize {
        switch (key.data) {
            .scalar => |s| {
                try self.writeScalarProperties(key);
                try self.emitScalarValue(s.value, s.style, col, explicit, false);
                return if (key.src) |ks| ks.end else 0;
            },
            else => return self.emitContent(key, col),
        }
    }

    /// Emit a node's own content (properties + body) at the cursor.
    /// Modified block containers walk their slots so untouched entries
    /// stay verbatim; everything else re-emits normalized.
    fn emitContent(self: *Emitter, node: *Node, indent: usize) Error!usize {
        try self.enter();
        defer self.leave();
        switch (node.data) {
            .scalar => |s| {
                try self.writeScalarProperties(node);
                try self.emitScalarValue(s.value, s.style, indent, true, false);
                return if (node.src) |sn| sn.end else 0;
            },
            .alias => |a| {
                try self.writeAlias(a.name);
                return if (node.src) |sn| sn.end else 0;
            },
            .mapping => |*m| {
                if (m.style == .flow or m.pairs.items.len == 0) {
                    // Flow-styled in the source, or emptied in place:
                    // block layout cannot express an empty mapping.
                    if (m.pairs.items.len == 0) {
                        try self.writeEmptiedFraming(node);
                        try self.writeEmptiedInterior(node, indent);
                    }
                    if (self.flowLayoutRecoverable(node)) {
                        try self.emitFlowFaithful(node);
                        return node.src.?.end;
                    }
                    try self.emitFlowNode(node);
                    // The line terminator was not consumed.
                    return if (node.src) |sn| sn.end else 0;
                }
                if (node.src == null) {
                    // Brand-new or moved block mapping: no source bytes
                    // describe it, so its layout is the emitter's to
                    // choose -- and block is what the surrounding
                    // document is written in. One-line flow here would
                    // be valid but alien to the file.
                    try self.emitNode(node, indent);
                    return 0;
                }
                // The walk starts at `entry_start`, not `start`: a
                // mapping that is a sequence item carries the `- `
                // indicator in those leading bytes. They are normally
                // re-emitted with the first entry, but when that entry
                // is deleted the next one must pick them up.
                var gap = node.src.?.entry_start;
                if (self.propsChanged(node)) {
                    gap = try self.rewriteProps(node) orelse {
                        // Normalized, after the item framing the slot walk
                        // would have written with the first entry.
                        const s = node.src.?;
                        if (s.entry_start < s.start) try self.writeSource(s.entry_start, s.start);
                        try self.emitNode(node, try self.openNormalizedBlock(node, indent));
                        return s.end;
                    };
                }
                const col = self.entryColumn(node, indent);
                var values: std.ArrayList(*const Node) = .empty;
                defer values.deinit(self.allocator);
                for (m.pairs.items) |pair| try values.append(self.allocator, pair.value);
                const saved = self.force_dirty;
                defer self.force_dirty = saved;
                if (self.keepBlockBeforeNew(values.items)) |n| self.force_dirty = n;
                for (m.pairs.items) |pair| {
                    gap = try self.emitPair(node, pair, col, gap);
                }
                return gap;
            },
            .sequence => |*sq| {
                if (sq.style == .flow or sq.items.items.len == 0) {
                    if (sq.items.items.len == 0) {
                        try self.writeEmptiedFraming(node);
                        try self.writeEmptiedInterior(node, indent);
                    }
                    if (self.flowLayoutRecoverable(node)) {
                        try self.emitFlowFaithful(node);
                        return node.src.?.end;
                    }
                    try self.emitFlowNode(node);
                    // The line terminator was not consumed.
                    return if (node.src) |sn| sn.end else 0;
                }
                if (node.src == null) {
                    // Brand-new or moved block sequence: see the
                    // mapping arm above.
                    try self.emitNode(node, indent);
                    return 0;
                }
                var gap = node.src.?.entry_start; // see the mapping case
                if (self.propsChanged(node)) {
                    gap = try self.rewriteProps(node) orelse {
                        // Normalized, after the item framing the slot walk
                        // would have written with the first entry.
                        const s = node.src.?;
                        if (s.entry_start < s.start) try self.writeSource(s.entry_start, s.start);
                        try self.emitNode(node, try self.openNormalizedBlock(node, indent));
                        return s.end;
                    };
                }
                const col = self.entryColumn(node, indent);
                const saved = self.force_dirty;
                defer self.force_dirty = saved;
                if (self.keepBlockBeforeNew(sq.items.items)) |n| self.force_dirty = n;
                for (sq.items.items) |item| {
                    gap = try self.emitItem(node, item, col, gap);
                }
                return gap;
            },
        }
    }

    /// A block collection re-emitted normalized where it begins a line of
    /// its own: its parent's key line ended in a comment (or comment lines
    /// followed it), so there is no `key: ` for its properties to follow.
    /// The properties open the line, and at column 0 -- the key's own
    /// column -- they read as the key's sibling, not its value:
    /// `k: # note` / `&x` / `  - b` does not parse. Returns the column to
    /// emit at: the collection's own, or one step in from its key when it
    /// sat at the key's column (an indentless sequence, whose entries can
    /// be there but whose properties cannot).
    fn openNormalizedBlock(self: *Emitter, node: *const Node, indent: usize) Error!usize {
        var col = indent;
        if (node.parent) |parent| {
            if (parent.data == .mapping) {
                // Every entry of a block mapping sits at one column, so the
                // first key with a span gives this one's: looking for the
                // node's own key cost a scan of the pairs per collection,
                // and a write of N of them N squared.
                for (parent.data.mapping.pairs.items) |pair| {
                    const ks = pair.key.src orelse continue;
                    const key_col = keyEntryColumn(self.src, ks);
                    if (col <= key_col) col = key_col + self.indent_step;
                    break;
                }
            }
        }
        const pending = self.pendingLine();
        if (ctype.isBlankRun(pending) and pending.len < col) try self.writeIndent(col - pending.len);
        return col;
    }

    /// The properties a parsed block collection's source gives it: its
    /// anchor and tag text, and the byte range they span. They may run
    /// over lines (`&a` over `!!map` over the first entry). Properties at
    /// the collection's start belong to its first entry instead when that
    /// entry starts there (`&k key: v`, the key's anchor), as the span of
    /// a mapping starts at its first key's.
    const SourceProps = struct { anchor: ?[]const u8 = null, tag: ?[]const u8 = null, start: usize = 0, end: usize = 0 };

    fn sourceProps(self: *const Emitter, node: *const Node) SourceProps {
        const s = node.src orelse return .{};
        const src = self.src;
        var limit = s.end;
        const first: ?usize = switch (node.data) {
            .mapping => |m| if (m.pairs.items.len > 0) (if (m.pairs.items[0].key.src) |ks| ks.entry_start else null) else null,
            .sequence => |sq| if (sq.items.items.len > 0) (if (sq.items.items[0].src) |is| is.entry_start else null) else null,
            else => null,
        };
        if (first) |f| {
            if (f <= s.start) return .{ .start = s.start, .end = s.start };
            limit = @min(limit, f);
        }
        // So do they when that entry has since been deleted: its
        // tombstone covers them (`-\n  !!null : a` minus the pair left
        // `!!null` looking like the mapping's own tag).
        if (internal.coveredByDrops(node, s.start, s.start + 1)) return .{ .start = s.start, .end = s.start };
        var out: SourceProps = .{ .start = s.start, .end = s.start };
        var i = s.start;
        while (i < limit) {
            switch (src[i]) {
                '&', '!' => {
                    var j = i + 1;
                    if (src[i] == '!' and j < limit and src[j] == '<') {
                        j = (std.mem.indexOfScalarPos(u8, src, i, '>') orelse limit - 1) + 1;
                    } else {
                        while (j < limit) : (j += 1) {
                            switch (src[j]) {
                                ' ', '\t', '\r', '\n', ',', '[', ']', '{', '}' => break,
                                else => {},
                            }
                        }
                    }
                    if (src[i] == '&') out.anchor = src[i + 1 .. j] else out.tag = src[i..j];
                    out.end = j;
                    i = j;
                },
                ' ', '\t', '\r', '\n' => i += 1,
                '#' => i = markup.newlineAt(src, i),
                else => break,
            }
        }
        return out;
    }

    /// Whether a parsed block collection's anchor or tag differs from what
    /// its source spells. Its slot walk copies the source bytes, so a
    /// changed anchor was silently not written (`setAnchor` on `a:\n  b: 1`
    /// wrote the input back), and a cleared or renamed one stayed.
    fn propsChanged(self: *const Emitter, node: *const Node) bool {
        const s = node.src orelse return false;
        if (s.synthetic) return false;
        const p = self.sourceProps(node);
        if ((p.anchor == null) != (node.anchor == null)) return true;
        if (p.anchor) |a| if (!std.mem.eql(u8, a, node.anchor.?)) return true;
        if ((p.tag == null) != (node.tag == null)) return true;
        if (p.tag) |t| return !self.tagSpells(t, node.tag.?);
        return false;
    }

    /// Does the tag text `text`, as the source spells it, resolve to
    /// `resolved` in this document? (The parser's resolution: a
    /// verbatim tag is its content; a shorthand is its handle's prefix
    /// and the suffix with `%XX` decoded.)
    fn tagSpells(self: *const Emitter, text: []const u8, resolved: []const u8) bool {
        if (std.mem.startsWith(u8, text, "!<")) return std.mem.eql(u8, text[2 .. text.len - 1], resolved);
        if (text.len == 1) return std.mem.eql(u8, resolved, "!");
        const second = std.mem.indexOfScalarPos(u8, text, 1, '!');
        const handle = if (second) |k| text[0 .. k + 1] else "!";
        const suffix = text[handle.len..];
        var prefix: []const u8 = if (std.mem.eql(u8, handle, "!!")) yaml_tag_prefix else "!";
        for (self.directives) |td| {
            if (std.mem.eql(u8, td.handle, handle)) prefix = td.prefix;
        }
        if (!std.mem.startsWith(u8, resolved, prefix)) return false;
        var rest = resolved[prefix.len..];
        var i: usize = 0;
        while (i < suffix.len) {
            var c = suffix[i];
            i += 1;
            if (c == '%' and i + 1 < suffix.len) {
                const hi = ctype.hexValue(suffix[i]) orelse return false;
                const lo = ctype.hexValue(suffix[i + 1]) orelse return false;
                c = (hi << 4) | lo;
                i += 2;
            }
            if (rest.len == 0 or rest[0] != c) return false;
            rest = rest[1..];
        }
        return rest.len == 0;
    }

    /// Write a parsed block collection's new properties where its old ones
    /// were, and return where its slot walk resumes. With none in the
    /// source, they go on the line the collection hangs from: after the
    /// `---` or on a line of their own for a root, after the key for a
    /// mapping value on the lines below. Null when there is no such place
    /// the source bytes leave (a compact `- k: v` item, a comment after
    /// the key): the caller re-emits the collection normalized.
    fn rewriteProps(self: *Emitter, node: *Node) Error!?usize {
        const s = node.src.?;
        const p = self.sourceProps(node);
        if (p.end > p.start) {
            try self.writeGap(node, s.entry_start, p.start);
            if (!try self.writeProperties(node)) {
                // Cleared: no blank left before the line break, and no
                // empty line where they stood alone (`&col` over `k: v`).
                while (self.out.items.len > 0 and ctype.isBlank(self.out.items[self.out.items.len - 1])) self.out.items.len -= 1;
                const nl = markup.newlineAt(self.src, p.end);
                if (self.pendingLine().len == 0 and ctype.isBlankRun(self.src[p.end..nl])) return markup.lineEnd(self.src, p.end);
            }
            return p.end;
        }
        if (node.parent == null) {
            try self.writeGap(node, s.entry_start, s.start);
            _ = try self.writeProperties(node);
            try self.write(self.terminatorAt(s.start));
            // The walk resumes at the first entry's content. The blanks
            // before it went out ahead of the properties, so the entry
            // needs them again: without, an indented root's first entry
            // sat at column 0 over its siblings (` &x` / `- a` / ` - b`).
            // A deleted first entry leaves them to the next one, which
            // carries its own indentation (see `emitPairEdited`).
            const line = markup.lineStart(self.src, s.start);
            if (!try self.dropCovers(node, s.start) and ctype.isBlankRun(self.src[line..s.start])) {
                try self.writeIndent(s.start - line);
            }
            return s.start;
        }
        const parent = node.parent.?;
        if (parent.data != .mapping or !ctype.isBlankRun(self.pendingLine())) return null;
        // The key's line, above the collection's first entry.
        const line_start = self.out.items.len - self.pendingLine().len;
        var brk = line_start;
        while (brk > 0 and (self.out.items[brk - 1] == '\n' or self.out.items[brk - 1] == '\r')) brk -= 1;
        if (brk == line_start) return null;
        const above = self.out.items[markup.lineStart(self.out.items, brk)..brk];
        if (std.mem.indexOfScalar(u8, above, '#') != null) return null;
        const at = self.out.items.len;
        try self.writeByte(' ');
        _ = try self.writeProperties(node);
        const props = try self.allocator.dupe(u8, self.out.items[at..]);
        defer self.allocator.free(props);
        self.out.shrinkRetainingCapacity(at);
        try self.out.insertSlice(self.allocator, brk, props);
        return s.entry_start;
    }

    /// True when a pair's value is a synthesized empty node (`key:` with
    /// nothing after the colon, or an explicit-key-only pair).
    fn pairEndsAtColon(pair: Pair) bool {
        const v = pair.value;
        if (v.kind() != .scalar) return false;
        // Given an anchor or tag, it has something to write (`a: &x`).
        if (v.anchor != null or v.tag != null) return false;
        if (v.data.scalar.value.len != 0) return false;
        const vs = v.src orelse return false;
        return vs.synthetic;
    }

    /// Indent an emptied collection's `{}` / `[]` deeper than the key it
    /// belongs to, when the preserved placement would not be.
    ///
    /// A block sequence is allowed to sit at its parent key's own column:
    ///
    ///     ports:
    ///     - containerPort: 80
    ///
    /// (the k8s and mkdocs house style). Its ENTRIES are legal there --
    /// a `- ` indicator is unambiguous at any column >= the key's. The
    /// `{}` / `[]` replacing them is not: it is a FLOW node, and a flow
    /// value sitting at its key's column reads as the key's SIBLING, so
    /// the document stops parsing. Nothing is being preserved once the
    /// collection is empty, so step it in far enough to be read as the
    /// value it is.
    fn indentEmptied(self: *Emitter, key_col: usize) Error!void {
        const pending = self.pendingLine();
        // Only when the placement left us on a fresh line: a value still
        // sharing the key's line is already unambiguous.
        if (pending.len > 0 and std.mem.indexOfNone(u8, pending, " ") != null) return;
        if (pending.len > key_col) return;
        try self.writeIndent(key_col + self.indent_step - pending.len);
    }

    /// True when re-emitting `node`'s content also re-emits the framing
    /// bytes ahead of it ([entry_start, start), a sequence item's `- `):
    /// a block collection's slot walk starts at entry_start, and an
    /// emptied collection writes its framing explicitly. A scalar, an
    /// alias, or a flow collection with entries is written from `start`.
    fn framingOwnedByContent(node: *const Node) bool {
        return switch (node.data) {
            .mapping => |m| m.style != .flow or m.pairs.items.len == 0,
            .sequence => |s| s.style != .flow or s.items.items.len == 0,
            .scalar, .alias => false,
        };
    }

    /// A collection every entry of which has been removed. It re-emits
    /// as `{}` / `[]` (block layout cannot express an empty collection),
    /// so no entry follows to supply the indentation that places it
    /// after its key -- the gap bytes have to.
    fn emptiedCollection(node: *const Node) bool {
        return switch (node.data) {
            .mapping => |m| m.pairs.items.len == 0,
            .sequence => |s| s.items.items.len == 0,
            else => false,
        };
    }

    /// An empty plain scalar: YAML's null, which is written as the
    /// absence of a value rather than as any text.
    fn isNullScalar(node: *const Node) bool {
        if (node.anchor != null or node.tag != null) return false;
        return switch (node.data) {
            .scalar => |s| s.value.len == 0 and s.style == .plain,
            else => false,
        };
    }

    /// Column where a container's entries sit: derived from the first
    /// original child, falling back to `fallback` + one indent step.
    /// Column of a block container's first original entry, or null when
    /// the node is not a block container or nothing in it came from the
    /// source. Unlike `entryColumn` this never invents a fallback --
    /// callers that need to know whether the source actually says
    /// anything use this one.
    fn originalEntryColumn(self: *const Emitter, node: *const Node) ?usize {
        switch (node.data) {
            .mapping => |m| {
                if (m.style == .flow) return null;
                for (m.pairs.items) |pair| {
                    if (pair.key.src) |s| {
                        if (!s.synthetic) return markup.columnOf(self.src, s.entry_start);
                    }
                }
            },
            .sequence => |sq| {
                if (sq.style == .flow) return null;
                for (sq.items.items) |item| {
                    if (item.src) |is| {
                        if (!is.synthetic) return markup.columnOf(self.src, is.entry_start);
                    }
                }
            },
            else => {},
        }
        return null;
    }

    /// The document's own indentation convention, measured as the first
    /// nested block container's entry column minus the column of the key
    /// that owns it. A brand-new or moved subtree adopts this, so an
    /// insert into a four-space file does not arrive wearing two-space
    /// indentation. Null when the document nests nowhere and there is
    /// nothing to measure.
    fn inferIndentStep(self: *const Emitter, node: *const Node, depth: usize) ?usize {
        // Bounded like the emission walk: this measurement runs BEFORE
        // the depth-checked walk, so unbounded recursion here segfaulted
        // on a deep grafted subtree (a 60k-deep sequence reached the
        // emitter through `Editor.set`) instead of letting the walk
        // return `error.NestingTooDeep`. It is only a measurement, so
        // giving up returns null and the walk reports the bound.
        if (depth >= self.max_depth) return null;
        switch (node.data) {
            .mapping => |m| {
                for (m.pairs.items) |pair| {
                    const ks = pair.key.src orelse continue;
                    if (ks.synthetic) continue;
                    if (self.originalEntryColumn(pair.value)) |child_col| {
                        // The key's column is read only here, and
                        // `columnOf` scans back to the start of the
                        // key's line. Taking it for every pair made a
                        // flow mapping on ONE long line (minified JSON
                        // is the shape) cost pairs x line length on
                        // every write: quadratic.
                        const key_col = markup.columnOf(self.src, ks.entry_start);
                        // A block value on the SAME line as its key (a
                        // compact `- name: a`) measures nothing.
                        if (child_col > key_col) return child_col - key_col;
                    }
                    if (self.inferIndentStep(pair.value, depth + 1)) |d| return d;
                }
            },
            .sequence => |sq| {
                for (sq.items.items) |item| {
                    if (self.inferIndentStep(item, depth + 1)) |d| return d;
                }
            },
            else => {},
        }
        return null;
    }

    /// True when the bytes between a key's entry start and its text are
    /// an explicit key indicator: framing plus `? `. For an explicit
    /// key the span's `entry_start` sits ON the `?` and `start` just
    /// past it; a plain sequence item's framing (`- `) carries no `?`.
    fn explicitKeySpan(src: []const u8, from: usize, to: usize) bool {
        if (to <= from) return false;
        var saw_q = false;
        for (src[from..to]) |c| switch (c) {
            ' ', '\t', '\n', '\r', '-' => {},
            '?' => saw_q = true,
            else => return false,
        };
        return saw_q;
    }

    /// The column the mapping entry whose key spans `ks` sits at.
    fn keyEntryColumn(src: []const u8, ks: markup.Src) usize {
        // An EXPLICIT-key entry (`? key`) is the one case where the text
        // column is not the entry column: its key text sits one step in
        // from the line's indentation, and a brand-new plain key written
        // there would land inside the previous explicit entry's value
        // slot. Entries live at the indicator's column.
        if (explicitKeySpan(src, ks.entry_start, ks.start)) {
            return markup.columnOf(src, ks.entry_start);
        }
        const col = textColumn(src, ks.entry_start, ks.start);
        // ... also when the `?` has a line of its own (`? # c` over
        // `  - seq`): the key's text is deeper than the entry, and a new
        // key written there did not parse.
        if (internal.explicitIndicatorAbove(src, ks.start)) |q| {
            return @min(col, markup.columnOf(src, markup.spaceEnd(src, q)));
        }
        return col;
    }

    fn entryColumn(self: *Emitter, node: *Node, fallback: usize) usize {
        const src = self.src;
        switch (node.data) {
            .mapping => |m| {
                for (m.pairs.items) |pair| {
                    if (pair.key.src) |s| {
                        // `start`, not `entry_start`. A mapping that is a
                        // sequence item carries the `- ` indicator in its
                        // FIRST pair's leading bytes, so `entry_start`
                        // there is the indicator's column, one step out
                        // from where the keys actually sit. Measuring
                        // from it puts every brand-new key at the
                        // sequence's column instead of the mapping's --
                        // `steps:` / `  - name: build` / `  shell: bash`
                        // -- which reads as a sibling of the list and
                        // does not parse. Keys sit at `start`.
                        if (!s.synthetic) return keyEntryColumn(src, s);
                    }
                }
            },
            .sequence => |s| {
                for (s.items.items) |item| {
                    if (item.src) |is| {
                        if (!is.synthetic) return markup.columnOf(src, is.entry_start);
                    }
                }
            },
            else => {},
        }
        // No original entry left to copy the column from (they were all
        // deleted or replaced). The container's span still starts where
        // its first entry sat, past any properties (`- !!map` over
        // `  foo: bar`): that is the column its entries belong at.
        // `entry_start` is not -- for a collection that is a sequence
        // item it is the item's `-` (`-\n  - 42` refilled wrote `- x` at
        // column 0) -- and `fallback` is the container's own column, so
        // stepping in from it would indent one level too deep.
        if (node.src) |s| {
            if (!s.synthetic) return textColumn(src, s.entry_start, firstContent(src, s.start));
        }
        return fallback + self.indent_step;
    }

    /// The column a mapping's entries sit at, given where its first key's
    /// span starts (`start`) and the framing before it (`entry_start`, a
    /// sequence item's `- `). An empty scalar key that has properties
    /// (`!!str : v`, `&k : v`) has its span at the `:` that follows them,
    /// and a new entry measured from there sat as far right as the colon
    /// (`- !!str : v` / `        k: x`, which does not read as an entry).
    /// The entries sit where the text on that line begins: past the
    /// framing, at the properties.
    fn textColumn(src: []const u8, entry_start: usize, start: usize) usize {
        var i = entry_start;
        while (i + 1 < start and (src[i] == '-' or src[i] == '?') and ctype.isBlank(src[i + 1])) {
            i += 2;
            while (i < start and ctype.isBlank(src[i])) i += 1;
        }
        var j = i;
        while (j < start) {
            switch (src[j]) {
                ' ', '\t' => j += 1,
                '&', '!' => {
                    const end = markup.propertiesEnd(src, j);
                    if (end == j) return markup.columnOf(src, start);
                    j = end;
                },
                else => return markup.columnOf(src, start),
            }
        }
        return markup.columnOf(src, @min(i, start));
    }

    /// The first byte at or after `start` that is not a node property,
    /// a blank, a line break or a comment.
    fn firstContent(src: []const u8, start: usize) usize {
        var i = start;
        while (i < src.len) {
            switch (src[i]) {
                ' ', '\t', '\n', '\r' => i += 1,
                '#' => i = markup.newlineAt(src, i),
                '&', '!' => {
                    const end = markup.propertiesEnd(src, i);
                    if (end == i) return i;
                    i = end;
                },
                else => return i,
            }
        }
        return start;
    }

    /// The column of an original block scalar's first content line, or
    /// null for any other node (or a block scalar without content).
    fn blockContentColumn(self: *const Emitter, node: *const Node) ?usize {
        if (node.data != .scalar) return null;
        const s = node.src orelse return null;
        if (s.synthetic) return null;
        const src = self.src;
        var h = markup.propertiesLineEnd(src, s.start) orelse markup.propertiesEnd(src, s.start);
        while (h < s.end and (src[h] == ' ' or src[h] == '\t')) h += 1;
        if (h >= s.end or (src[h] != '|' and src[h] != '>')) return null;
        var i = markup.lineEnd(src, h);
        while (i < s.end) {
            const line = src[i..markup.newlineAt(src, i)];
            const body = std.mem.trimStart(u8, line, " ");
            if (body.len > 0) return line.len - body.len;
            const next = markup.lineEnd(src, i);
            if (next == i) break;
            i = next;
        }
        return null;
    }

    /// True when a node can be emitted from its original bytes.
    fn nodeClean(self: *Emitter, node: *Node) bool {
        const s = node.src orelse return false;
        // The forced node, and every node whose bytes hold it.
        if (self.force_dirty) |f| if (f.src) |fs| {
            if (fs.start >= s.start and fs.end <= s.end) return false;
        };
        return !s.synthetic and !node.modified and !self.emitted.contains(node);
    }

    /// The block scalar that ends the source with no final line break,
    /// when it is the last original entry of a collection, or the last
    /// one inside that entry, and a new entry follows it. Copied as it
    /// is, the line break the new entry needs joins the block (a
    /// keep-chomped `|+` then holds one more): re-emitted, it is written
    /// with the chomping its value needs.
    fn keepBlockBeforeNew(self: *const Emitter, entries: anytype) ?*const Node {
        const src = self.src;
        if (src.len == 0 or ctype.isBreak(src[src.len - 1])) return null;
        var last: ?*const Node = null;
        var new_after = false;
        for (entries) |n| {
            if (n.src) |ns| if (!ns.synthetic) {
                last = n;
                new_after = false;
                continue;
            };
            new_after = true;
        }
        if (!new_after) return null;
        var n = last orelse return null;
        // Down through the last original entry of each block collection:
        // a new entry after the collection comes after its last leaf.
        var depth: usize = 0;
        while (depth < self.max_depth) : (depth += 1) {
            const next: ?*const Node = switch (n.data) {
                .mapping => |m| if (m.pairs.items.len == 0) null else blk: {
                    const p = m.pairs.items[m.pairs.items.len - 1];
                    const v = p.value.src orelse break :blk null;
                    break :blk if (v.synthetic) p.key else p.value;
                },
                .sequence => |sq| if (sq.items.items.len == 0) null else sq.items.items[sq.items.items.len - 1],
                else => null,
            };
            n = next orelse break;
            const ns = n.src orelse return null;
            if (ns.synthetic) return null;
        }
        if (n.data != .scalar) return null;
        const style = n.data.scalar.style;
        if (style != .literal and style != .folded) return null;
        if (std.mem.trimEnd(u8, src[n.src.?.end..], " \t").len != 0) return null;
        return n;
    }

    /// Write a node's original bytes when it is untouched; returns the
    /// end offset on success, null when the caller must re-emit.
    fn writeCleanSlice(self: *Emitter, node: *Node, from: usize) Error!?usize {
        if (!self.nodeClean(node)) return null;
        const s = node.src.?;
        try self.emitted.put(node, {});
        try self.writeSource(from, s.end);
        return s.end;
    }

    /// `container`'s tombstones (`Document.droppedOf`) as sorted, disjoint
    /// ranges, touching and overlapping ones merged. Built the first time
    /// they are asked for and kept for the emission, so that each of the
    /// questions below is a binary search: the raw list is walked from its
    /// start for every gap and every line, which made writing after N
    /// deletions cost N squared.
    fn dropsOf(self: *Emitter, container: *const Node) Error![]const [2]usize {
        const raw = Document.droppedOf(container);
        if (raw.len == 0) return raw;
        if (self.merged_drops.get(container)) |merged| return merged.items;
        var merged = try std.ArrayList([2]usize).initCapacity(self.allocator, raw.len);
        errdefer merged.deinit(self.allocator);
        for (raw) |d| {
            if (d[0] < d[1]) merged.appendAssumeCapacity(d);
        }
        std.mem.sort([2]usize, merged.items, {}, rangeStartsFirst);
        var n: usize = 0;
        for (merged.items) |d| {
            if (n > 0 and d[0] <= merged.items[n - 1][1]) {
                merged.items[n - 1][1] = @max(merged.items[n - 1][1], d[1]);
            } else {
                merged.items[n] = d;
                n += 1;
            }
        }
        merged.shrinkRetainingCapacity(n);
        try self.merged_drops.put(container, merged);
        return merged.items;
    }

    fn rangeStartsFirst(_: void, a: [2]usize, b: [2]usize) bool {
        return a[0] < b[0];
    }

    fn startsAtOrBefore(offset: usize, range: [2]usize) bool {
        return range[0] <= offset;
    }

    fn endsAtOrBefore(offset: usize, range: [2]usize) bool {
        return range[1] <= offset;
    }

    /// Where the range of `drops` (as `dropsOf` returns them) that covers
    /// `offset` ends; null when none does.
    fn coverEnd(drops: []const [2]usize, offset: usize) ?usize {
        const started = std.sort.partitionPoint([2]usize, drops, offset, startsAtOrBefore);
        if (started == 0) return null;
        const last = drops[started - 1];
        return if (offset < last[1]) last[1] else null;
    }

    /// The ranges of `drops` that end after `offset`.
    fn dropsAfter(drops: []const [2]usize, offset: usize) []const [2]usize {
        return drops[std.sort.partitionPoint([2]usize, drops, offset, endsAtOrBefore)..];
    }

    /// Write the gap bytes [from, to), skipping tombstoned ranges of
    /// removed entries inside the container.
    fn writeGap(self: *Emitter, container: *const Node, from: usize, to: usize) Error!void {
        if (to <= from) return;
        var i: usize = from;
        for (dropsAfter(try self.dropsOf(container), from)) |d| {
            if (d[0] >= to) break;
            if (d[0] > i) try self.writeSource(i, d[0]);
            i = @max(i, d[1]);
        }
        if (i < to) try self.writeSource(i, to);
    }

    /// The offset of the first byte at/after `from` that a tombstone does
    /// not cover, up to `to`; null when the whole range is deleted or
    /// empty. Used to decide how the verbatim tail opens.
    fn firstLiveTail(self: *Emitter, container: *const Node, from: usize, to: usize) Error!?usize {
        var i: usize = from;
        for (dropsAfter(try self.dropsOf(container), from)) |d| {
            if (d[0] >= to) break;
            if (d[0] > i) return i;
            i = @max(i, d[1]);
        }
        return if (i < to) i else null;
    }

    /// Where the range that covers `offset` ends, when `offset` points at
    /// bytes an entry deleted from `holder`, or from a collection that
    /// holds it, used to own.
    fn droppedEnd(self: *Emitter, holder: ?*const Node, offset: usize) Error!?usize {
        var at = holder;
        while (at) |n| : (at = n.parent) {
            if (coverEnd(try self.dropsOf(n), offset)) |end| return end;
        }
        return null;
    }

    /// True when `offset` falls inside one of `container`'s tombstoned
    /// ranges, i.e. points at bytes a deleted entry used to own.
    fn dropCovers(self: *Emitter, container: *const Node, offset: usize) Error!bool {
        return coverEnd(try self.dropsOf(container), offset) != null;
    }

    /// `offset` when it starts a line, else the start of the next one.
    fn lineCeil(src: []const u8, offset: usize) usize {
        return if (markup.lineStart(src, offset) == offset) offset else markup.lineEnd(src, offset);
    }

    /// Write the rest of the line after `offset` (trailing comment,
    /// line terminator) and return the offset just past it.
    fn writeRemainder(self: *Emitter, offset: usize) Error!usize {
        const src = self.src;
        const le = markup.lineEnd(src, offset);
        if (offset < le) try self.writeSource(offset, le);
        return le;
    }

    /// The line terminator convention the source uses at `offset`.
    /// Written comments keep the document's convention; bytes with no
    /// source behind them default to `\n`.
    fn terminatorAt(self: *const Emitter, offset: usize) []const u8 {
        const src = self.src;
        // Offset 0 is the first line, which has a terminator of its own
        // like any other: answering `\n` for it wrote a line feed into a
        // CRLF or CR document wherever the first line was broken.
        if (offset > src.len) return "\n";
        // `newlineAt` returns the first byte of the terminator, which
        // for CRLF is the CR (it treats a lone CR as a break, as the
        // scanner does). So the CRLF test is on that byte and its
        // successor, not on a `\n` with a `\r` behind it.
        const nl = markup.newlineAt(src, offset);
        if (nl < src.len and src[nl] == '\r') {
            return if (nl + 1 < src.len and src[nl + 1] == '\n') "\r\n" else "\r";
        }
        return "\n";
    }

    /// The document's own line-break convention, for a structural break
    /// the emitter lays out itself (a brand-new entry's line, a restored
    /// line break, a written comment). `terminatorAt` answers this for a
    /// known source offset; this is the document-wide fallback, taken from
    /// the source's first break. A programmatic or single-line source
    /// breaks with `\n`, as it always did.
    fn defaultTerminator(self: *const Emitter) []const u8 {
        return self.terminator;
    }

    /// The first line break of `src` (see `defaultTerminator`), found
    /// once per document: it is asked for at every new line the emitter
    /// lays out, and a document on one line is scanned to its end.
    fn firstTerminator(src: []const u8) []const u8 {
        const i = std.mem.indexOfAny(u8, src, "\r\n") orelse return "\n";
        if (src[i] == '\n') return "\n";
        return if (i + 1 < src.len and src[i + 1] == '\n') "\r\n" else "\r";
    }

    /// Write the tail of an entry's line: the trailing comment and the
    /// terminator. A node with a pending trailing override (see
    /// `Document.setTrailingComment`) gets the canonical ` # text` —
    /// or, for the empty override (a deletion), just the terminator —
    /// instead of the original bytes. Returns the offset past the line.
    fn writeEntryTail(self: *Emitter, node: *const Node, offset: usize) Error!usize {
        const src = self.src;
        const t = node.pending_trailing orelse return self.writeRemainder(offset);
        const le = markup.lineEnd(src, offset);
        if (t.len == 0) {
            // Deletion: the blanks and the comment go, the terminator
            // stays structural.
            if (!self.endsWithNewline()) try self.write(self.terminatorAt(offset));
            return le;
        }
        try self.writeByte(' ');
        try self.write(t);
        try self.write(self.terminatorAt(offset));
        return le;
    }

    /// Write a pending leading comment block ahead of an entry, one
    /// line per source line at the entry's own column, then the
    /// indentation the entry itself continues on. The caller has written
    /// everything before the entry (the original gap up to its entry
    /// start, or a new entry's separator); indentation and `- `/`? `/`: `
    /// framing already written on the entry's line is lifted off and put
    /// back after the block. The empty override (a deletion) writes
    /// nothing — the tombstoned block is already skipped in the gap.
    ///
    /// `opens_line` is true when the caller opens a BRAND-NEW entry,
    /// whose indentation is the emitter's to write. Otherwise a line the
    /// gap left empty is either at column 0 or the line of a deleted
    /// first entry, whose tombstone took the indentation -- and the next
    /// surviving entry's gap brings its own. Writing it here as well put
    /// that entry two levels deep (`  # c\n    - y`), a different tree or
    /// none.
    fn writePendingLeadingText(self: *Emitter, pending: ?[]const u8, col: usize, term: []const u8, opens_line: bool) Error!void {
        const t = pending orelse return;
        if (t.len == 0) return;
        // The block opens a line of its own, above the entry's line. A
        // pending line holding only indentation and `- `/`? `/`: `
        // framing IS the entry's line, already begun: lift it off, write
        // the block at its indentation, and put the framing back after
        // it.
        // Breaking the line instead left a whitespace-only line behind
        // (`items:\n  \n  # c`), or cut an item's `- ` off its entry
        // (`- \n  # c\n  ? k`).
        const open = self.pendingLine();
        if (isEntryFraming(open)) {
            var indent: usize = 0;
            while (indent < open.len and open[indent] == ' ') indent += 1;
            const begun = open.len > 0;
            const framing = try self.allocator.dupe(u8, open[indent..]);
            defer self.allocator.free(framing);
            self.out.shrinkRetainingCapacity(self.out.items.len - open.len);
            const at = if (framing.len > 0) indent else col;
            try self.writeLeadingLines(t, at, term);
            if (begun or opens_line) try self.writeIndent(at);
            try self.write(framing);
            return;
        }
        if (!self.endsWithNewline()) {
            // Break the line without the blanks that led up to the entry.
            while (self.out.items.len > 0 and self.out.items[self.out.items.len - 1] == ' ') self.out.items.len -= 1;
            try self.write(self.defaultTerminator());
        }
        try self.writeLeadingLines(t, col, term);
        try self.writeIndent(col);
    }

    /// The lines of a written leading block at `col`, each terminated.
    /// A line's own leading blanks are replaced by the column: kept, they
    /// put `  # x` under a block scalar above deep enough to be its
    /// content.
    fn writeLeadingLines(self: *Emitter, text: []const u8, col: usize, term: []const u8) Error!void {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            try self.writeIndent(col);
            try self.write(std.mem.trimStart(u8, line, " \t"));
            try self.write(term);
        }
    }

    fn writeNewlineIndent(self: *Emitter, indent: usize) Error!void {
        try self.write(self.defaultTerminator());
        try self.writeIndent(indent);
    }

    // ------------------------------------------------------------------
    // Node emission
    //
    // Contract: the cursor sits at the column where the node's first line
    // begins (start of a line at `indent`, or just after a "key: " / "- "
    // prefix). Continuation lines are written at `indent`.
    // ------------------------------------------------------------------

    fn emitNode(self: *Emitter, node: *Node, indent: usize) Error!void {
        try self.enter();
        defer self.leave();
        // Alias emission: an anchored node that was already written is
        // referenced as *anchor instead of duplicating its content.
        if (self.seen.get(node)) |anchor| {
            try self.writeAlias(anchor);
            return;
        }

        switch (node.data) {
            .scalar => |s| {
                if (node.anchor) |a| try self.seen.put(node, a);
                try self.writeScalarProperties(node);
                try self.emitScalarValue(s.value, s.style, indent, true, false);
            },
            .mapping => |*m| {
                if (m.pairs.items.len == 0 or m.style == .flow) {
                    try self.emitFlowNode(node);
                    return;
                }
                if (node.anchor) |a| try self.seen.put(node, a);
                const props = try self.writeProperties(node);
                if (props) try self.newlineAt(indent);
                for (m.pairs.items, 0..) |pair, i| {
                    if (i > 0) try self.newlineAt(indent);
                    try self.emitEntry(pair.key, pair.value, indent);
                }
            },
            .sequence => |*s| {
                if (s.items.items.len == 0 or s.style == .flow) {
                    try self.emitFlowNode(node);
                    return;
                }
                if (node.anchor) |a| try self.seen.put(node, a);
                const props = try self.writeProperties(node);
                if (props) try self.newlineAt(indent);
                for (s.items.items, 0..) |item, i| {
                    if (i > 0) try self.newlineAt(indent);
                    try self.write("- ");
                    try self.emitNode(item, indent + 2);
                }
            },
            .alias => |a| try self.writeAlias(a.name),
        }
    }

    /// Emit one mapping entry. The cursor is at the key column.
    fn emitEntry(self: *Emitter, key: *Node, value: *Node, indent: usize) Error!void {
        switch (key.data) {
            .scalar => {
                // A scalar key can carry properties too (`&k name: v`,
                // `!t 1: v`). They were dropped here while non-scalar
                // keys (through `emitFlowNode`) kept theirs, so an alias
                // to an anchored scalar key emitted `*k` with no `&k`.
                if (key.anchor) |a| try self.seen.put(key, a);
                if (isNullScalar(key) and try self.markNullKey(indent)) {
                    // A null key written bare, `: v`, after `? e` and
                    // nothing else, is that key's value: `? e` / `: v` is
                    // one entry, and the new one is lost. Explicit too.
                    try self.writeByte(':');
                } else {
                    const key_start = self.out.items.len;
                    _ = try self.emitKeyContent(key, indent, false);
                    if (try self.explicitIfLong(key_start)) try self.newlineAt(indent);
                    try self.writeValueIndicator(":");
                }
            },
            else => {
                // Explicit key (spec 7.4.2). The key itself is written in
                // compact flow form, but the value indicator MUST open a
                // line of its own at the key's own column. `? K: V` on one
                // line is not the entry it looks like: a block mapping
                // reads it as an explicit key that is the mapping `{K: V}`,
                // with a null value — silently changing both the key and
                // the value on a round trip. Only this laid-out path is
                // affected; an unmodified entry re-emits from its source
                // span (`explicitKeySpan`) and keeps whatever shape it had.
                try self.write("? ");
                try self.emitFlowNode(key);
                try self.newlineAt(indent);
                try self.writeByte(':');
            },
        }

        // A null value is written by writing nothing at all: `key:`.
        // Emitting the separating space too would leave the line with
        // trailing whitespace for no reason.
        if (isNullScalar(value)) return;

        // Value placement: scalars and flow collections stay inline,
        // block collections start on the next, deeper line.
        if (internal.inlineValue(value)) {
            try self.writeByte(' ');
            try self.emitNode(value, indent + self.indent_step);
        } else {
            try self.newlineAt(indent + self.indent_step);
            try self.emitNode(value, indent + self.indent_step);
        }
    }

    // ------------------------------------------------------------------
    // Flow style
    // ------------------------------------------------------------------

    // ------------------------------------------------------------------
    // Faithful flow emission.
    //
    // A flow collection can be written across several lines, with its
    // own indentation and comments:
    //
    //     matrix: [
    //       alpha,   # the good one
    //       beta,
    //       ]
    //
    // Re-emitting that from the tree collapses it to one line and drops
    // the comment. The bytes between entries are a gap in exactly the
    // sense block containers already use -- commas and layout instead of
    // newlines and indentation -- so the same walk applies: copy the
    // gaps, re-emit only the entries that changed.
    //
    // Scope: MODIFICATION only. Adding or removing a flow entry means
    // rewriting separators (dropping one from `[a, b, c]` must not leave
    // `a, , c`), and there is no original layout for a new entry to sit
    // in. Those still normalize, and `flowLayoutRecoverable` is what
    // draws the line -- checked in full before anything is written, so
    // the fallback stays all-or-nothing.
    // ------------------------------------------------------------------

    /// Scan `src[from..to]` accepting only inter-entry filler -- blanks,
    /// line breaks, `#` comments -- and report how many `,` separators it
    /// held. Null when anything else turns up.
    ///
    /// This is what distinguishes a MODIFIED flow collection from one an
    /// entry was REMOVED from. Flow containers deliberately record no
    /// tombstones (their entries share a line with the parent's `key:`,
    /// so a line-range tombstone would swallow those bytes), which
    /// leaves the emitter no other way to notice a deletion: the entry
    /// list is simply shorter and the departed entry's text is still
    /// sitting in the gap. When it is, this returns null and the
    /// collection normalizes -- re-flowing separators around a hole is a
    /// different job from preserving layout, and not this one.
    fn flowFillerCommas(src: []const u8, from: usize, to: usize) ?usize {
        var i = from;
        var commas: usize = 0;
        while (i < to) : (i += 1) {
            switch (src[i]) {
                ' ', '\t', '\n', '\r' => {},
                ',' => commas += 1,
                // A comment runs to any line break: stopping only at `\n`
                // read the rest of a CR-terminated stream as comment.
                '#' => while (i + 1 < to and !ctype.isBreak(src[i + 1])) : (i += 1) {},
                else => return null,
            }
        }
        return commas;
    }

    /// True when `node`'s original flow bytes can still carry its current
    /// contents: nothing added or removed, every entry still spanned or
    /// bounded, keys untouched, and every changed value a plain scalar or
    /// alias we can write back into its slot.
    fn flowLayoutRecoverable(self: *Emitter, node: *Node) bool {
        const src = self.src;
        const cs = node.src orelse return false;
        if (cs.synthetic or cs.end <= cs.start) return false;
        // Anchors and tags are written ahead of the bracket; re-emitting
        // them is `writeProperties`' job and not worth entangling here.
        if (node.anchor != null or node.tag != null) return false;
        if (Document.droppedOf(node).len != 0) return false;

        // Walk the entries and the gaps between them together: the gaps
        // are what prove no entry went missing.
        var prev_end = cs.start + 1; // just past `[` / `{`
        var first = true;
        switch (node.data) {
            .mapping => |*m| {
                if (m.pairs.items.len == 0) return false;
                for (m.pairs.items) |pair| {
                    const pend = pair.src_end orelse return false;
                    // A changed KEY would need its bytes rewritten in
                    // place, and a flow key can be a whole collection.
                    // Values are the case worth having.
                    const ks = pair.key.src orelse return false;
                    if (ks.synthetic or !self.nodeClean(pair.key)) return false;
                    // The value may have lost its span entirely --
                    // `mappingReplace` swaps the node out -- and that is
                    // the case this exists for. The key's colon and the
                    // pair's own end still bound the slot.
                    if (pair.value.src) |vs| {
                        if (vs.synthetic) return false;
                        if (!self.nodeClean(pair.value) and !rewritableInFlow(pair.value)) return false;
                    } else if (!rewritableInFlow(pair.value)) return false;

                    const commas = flowFillerCommas(src, prev_end, ks.entry_start) orelse return false;
                    if (commas != @intFromBool(!first)) return false;
                    first = false;
                    prev_end = pend;
                }
            },
            .sequence => |*sq| {
                if (sq.items.items.len == 0) return false;
                for (sq.items.items) |item| {
                    // `Editor.set` transfers a recoverable original slot
                    // to its replacement. Raw remove/insert operations do
                    // not, so they still fail this check and normalize.
                    const is = item.src orelse return false;
                    if (is.synthetic) return false;
                    if (!self.nodeClean(item) and !rewritableInFlow(item)) return false;

                    const commas = flowFillerCommas(src, prev_end, is.entry_start) orelse return false;
                    if (commas != @intFromBool(!first)) return false;
                    first = false;
                    prev_end = is.end;
                }
            },
            else => return false,
        }
        // Tail: layout, an optional trailing comma, then the bracket.
        const tail = flowFillerCommas(src, prev_end, cs.end - 1) orelse return false;
        return tail <= 1;
    }

    /// A changed entry we can write back into a flow slot: a scalar or
    /// an alias, carrying no properties of its own.
    ///
    /// `pub` only so `edit.zig` can use the emitter's exact eligibility
    /// rule across the file boundary. Not part of the supported API.
    pub fn rewritableInFlow(node: *Node) bool {
        if (node.anchor != null or node.tag != null) return false;
        return switch (node.data) {
            .scalar, .alias => true,
            else => false,
        };
    }

    /// Re-emit a modified flow collection over its original bytes.
    /// Only call when `flowLayoutRecoverable` said yes.
    fn emitFlowFaithful(self: *Emitter, node: *Node) Error!void {
        const src = self.src;
        const cs = node.src.?;
        var gap = cs.start;
        switch (node.data) {
            .mapping => |*m| {
                for (m.pairs.items) |pair| {
                    const ks = pair.key.src.?;
                    const pend = pair.src_end.?;
                    // Opening bracket, or the comma and layout since the
                    // previous entry -- comments included.
                    try self.writeSource(gap, ks.entry_start);
                    if (pair.value.src != null and self.nodeClean(pair.value)) {
                        try self.writeSource(ks.entry_start, pend);
                    } else {
                        // Key, colon and the spacing after it are the
                        // author's; only the value is ours to rewrite.
                        // A replaced value has no span left, so the slot
                        // is bounded by the colon and the pair's end. The
                        // colon may sit on a later line (`"foo"\n: v`), and
                        // a pair with no value may have none (`{foo, b}`):
                        // then it is written, or the value joined the key.
                        if (pair.value.src) |vs| {
                            try self.writeSource(ks.entry_start, vs.start);
                        } else {
                            const colon = markup.valueIndicatorEnd(src, ks.end, pend);
                            if (colon == ks.end) {
                                try self.writeSource(ks.entry_start, ks.end);
                                if (endsOpen(pair.key)) self.open_end = self.out.items.len;
                                try self.writeValueIndicator(": ");
                            } else {
                                const vstart = markup.spaceEnd(src, colon);
                                try self.writeSource(ks.entry_start, vstart);
                                // Nothing after the `:` on its line: a
                                // plain key's value needs a blank there.
                                if (vstart == colon) try self.writeByte(' ');
                            }
                        }
                        try self.emitFlowBody(pair.value);
                    }
                    gap = pend;
                }
            },
            .sequence => |*sq| {
                for (sq.items.items) |item| {
                    const is = item.src.?;
                    try self.writeSource(gap, is.entry_start);
                    if (self.nodeClean(item)) {
                        try self.writeSource(is.entry_start, is.end);
                    } else {
                        try self.writeSource(is.entry_start, is.start);
                        if (!try self.writeNullFlowItem(item)) try self.emitFlowBody(item);
                    }
                    gap = is.end;
                }
            },
            else => unreachable,
        }
        // Trailing layout and the closing bracket.
        try self.writeSource(gap, cs.end);
    }

    /// Emit a node in flow style, registering it for alias tracking.
    fn emitFlowNode(self: *Emitter, node: *Node) Error!void {
        if (self.seen.get(node)) |anchor| {
            try self.writeAlias(anchor);
            return;
        }
        if (node.anchor) |a| try self.seen.put(node, a);
        try self.emitFlowBody(node);
    }

    fn emitFlowBody(self: *Emitter, node: *Node) Error!void {
        try self.enter();
        defer self.leave();
        if (node.anchor) |a| {
            try self.writeAnchor(a);
            try self.writeByte(' ');
        }
        if (node.tag) |t| {
            try self.writeTag(t);
            try self.writeByte(' ');
        }
        switch (node.data) {
            .scalar => |s| try self.emitScalarValue(s.value, s.style, 0, false, true),
            .alias => |a| try self.writeAlias(a.name),
            .mapping => |*m| {
                try self.writeByte('{');
                for (m.pairs.items, 0..) |pair, i| {
                    if (i > 0) try self.write(", ");
                    const key_start = self.out.items.len;
                    switch (pair.key.data) {
                        .scalar => |s| {
                            // Same rule as the block path: a scalar key's
                            // own anchor/tag is written and registered.
                            if (pair.key.anchor) |a| try self.seen.put(pair.key, a);
                            if (try self.writeProperties(pair.key)) try self.writeByte(' ');
                            try self.emitScalarValue(s.value, s.style, 0, false, true);
                        },
                        else => try self.emitFlowNode(pair.key),
                    }
                    _ = try self.explicitIfLong(key_start);
                    try self.writeValueIndicator(": ");
                    try self.emitFlowNode(pair.value);
                }
                try self.writeByte('}');
            },
            .sequence => |*s| {
                try self.writeByte('[');
                for (s.items.items, 0..) |item, i| {
                    if (i > 0) try self.write(", ");
                    if (!try self.writeNullFlowItem(item)) try self.emitFlowNode(item);
                }
                try self.writeByte(']');
            },
        }
    }

    /// An empty plain scalar is YAML's null and is written as nothing
    /// (`key:`, `- `, `{k: }`), but a flow sequence item cannot be
    /// nothing: `[, b]` does not parse and `[a, ]` has one item. Such an
    /// item, with no anchor or tag to stand in for it, is written `null`,
    /// the core schema's spelling of the same value (`""` would be the
    /// empty string). Returns whether it wrote the item.
    fn writeNullFlowItem(self: *Emitter, item: *const Node) Error!bool {
        if (item.anchor != null or item.tag != null) return false;
        switch (item.data) {
            .scalar => |s| if (s.value.len != 0 or s.style != .plain) return false,
            else => return false,
        }
        try self.write("null");
        return true;
    }

    // ------------------------------------------------------------------
    // Properties: anchors and tags
    // ------------------------------------------------------------------

    /// A scalar's properties and the blank that separates them from its
    /// text. An empty plain scalar (null) has no text: the blank would
    /// trail the line (`a: &x `), and a `:` written next would join the
    /// last property instead (see `writeValueIndicator`).
    fn writeScalarProperties(self: *Emitter, node: *Node) Error!void {
        if (!try self.writeProperties(node)) return;
        const s = node.data.scalar;
        if (s.value.len == 0 and s.style == .plain) {
            self.open_end = self.out.items.len;
        } else {
            try self.writeByte(' ');
        }
    }

    /// Whether a node written as-is ends with a token a `:` would join:
    /// an alias, or properties on an empty plain scalar.
    fn endsOpen(node: *const Node) bool {
        return switch (node.data) {
            .alias => true,
            .scalar => |s| s.value.len == 0 and s.style == .plain and (node.anchor != null or node.tag != null),
            else => false,
        };
    }

    /// Write "&anchor" and the node tag (if any). Returns true when
    /// anything was written.
    fn writeProperties(self: *Emitter, node: *Node) Error!bool {
        var written = false;
        if (node.anchor) |a| {
            try self.writeAnchor(a);
            written = true;
        }
        if (node.tag) |t| {
            if (written) try self.writeByte(' ');
            try self.writeTag(t);
            written = true;
        }
        return written;
    }

    /// Write a resolved tag so that it reads back as the same tag. A tag
    /// with a handle for its prefix -- one of the document's `%TAG`
    /// directives, else `!!` for the core schema and `!` for a local tag,
    /// unless the document redefined them -- is written as the handle and
    /// a suffix. The reader decodes `%XX` in a suffix, so any byte outside
    /// the tag alphabet (spec 6.8.2 `ns-tag-char`; `!` and the flow
    /// indicators would end the tag, a blank anywhere) is written as an
    /// escape and comes back as itself: writing the decoded bytes raw let
    /// `!!str%0Aadmin:%20true` inject a key. Any other tag is written
    /// verbatim, `!<tag>`, which is read raw up to the `>`: one holding a
    /// blank, a `>`, or text that is not printable UTF-8 has no spelling
    /// and is refused.
    fn writeTag(self: *Emitter, tag: []const u8) Error!void {
        if (std.mem.eql(u8, tag, "!")) return self.write(tag);
        for (self.directives) |td| {
            if (tag.len > td.prefix.len and std.mem.startsWith(u8, tag, td.prefix)) {
                try self.write(td.handle);
                return self.writeTagSuffix(tag[td.prefix.len..]);
            }
        }
        if (!self.redefined("!!") and tag.len > yaml_tag_prefix.len and std.mem.startsWith(u8, tag, yaml_tag_prefix)) {
            try self.write("!!");
            return self.writeTagSuffix(tag[yaml_tag_prefix.len..]);
        }
        if (!self.redefined("!") and tag.len > 1 and tag[0] == '!') {
            try self.writeByte('!');
            return self.writeTagSuffix(tag[1..]);
        }
        if (!internal.verbatimSpellable(tag)) return error.InvalidSyntax;
        try self.write("!<");
        try self.write(tag);
        try self.writeByte('>');
    }

    /// Does the document being written give `handle` a prefix of its own?
    fn redefined(self: *const Emitter, handle: []const u8) bool {
        return internal.handleRedefined(self.directives, handle);
    }

    /// A shorthand tag's suffix: tag characters as they are, every other
    /// byte (a literal `%` included) as a `%XX` escape. `#` is a tag
    /// character to the spec, but the scanner (like libfyaml's) ends a
    /// tag there, so it is escaped too.
    fn writeTagSuffix(self: *Emitter, suffix: []const u8) Error!void {
        for (suffix) |c| {
            if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-;/?:@&=+$_.~*'()", c) != null) {
                try self.writeByte(c);
            } else {
                var buf: [3]u8 = undefined;
                try self.write(std.fmt.bufPrint(&buf, "%{X:0>2}", .{c}) catch unreachable);
            }
        }
    }
    // ------------------------------------------------------------------
    // Scalars
    // ------------------------------------------------------------------

    fn emitScalarValue(self: *Emitter, value: []const u8, prefer: ScalarStyle, indent: usize, block_ok: bool, flow: bool) Error!void {
        // A YAML stream is UTF-8, and no style can spell a byte sequence
        // that is not: written raw it is output that does not parse.
        if (!utf8.valid(value)) return error.InvalidUtf8;
        const style = chooseScalarStyle(value, prefer, indent, block_ok and !self.block_barred, flow);
        const keep = (style == .literal or style == .folded) and stripTrailingNewlines(value).trailing > 1;
        defer if (keep) {
            self.kept_end = self.out.items.len;
        };
        switch (style) {
            .plain => try self.write(value),
            .single_quoted => {
                try self.writeByte('\'');
                for (value) |c| {
                    if (c == '\'') try self.writeByte('\'');
                    try self.writeByte(c);
                }
                try self.writeByte('\'');
            },
            .double_quoted => try self.writeDoubleQuoted(value),
            .literal => try self.writeLiteral(value, indent),
            .folded => try self.writeFolded(value, indent),
            .any => unreachable,
        }
    }

    fn writeDoubleQuoted(self: *Emitter, value: []const u8) Error!void {
        if (hasUnprintable(value)) return self.writeDoubleQuotedEscapingUnprintable(value);
        try self.writeByte('"');
        try self.writeQuotedBody(value);
        try self.writeByte('"');
    }

    /// The inside of a double-quoted scalar: ASCII escapes, other bytes
    /// as they are.
    fn writeQuotedBody(self: *Emitter, value: []const u8) Error!void {
        for (value) |c| {
            switch (c) {
                '"' => try self.write("\\\""),
                '\\' => try self.write("\\\\"),
                '\n' => try self.write("\\n"),
                '\t' => try self.write("\\t"),
                '\r' => try self.write("\\r"),
                0 => try self.write("\\0"),
                0x07 => try self.write("\\a"),
                0x08 => try self.write("\\b"),
                0x0B => try self.write("\\v"),
                0x0C => try self.write("\\f"),
                0x1B => try self.write("\\e"),
                else => {
                    if (c < 0x20 or c == 0x7F) {
                        var buf: [8]u8 = undefined;
                        const seq = std.fmt.bufPrint(&buf, "\\x{x:0>2}", .{c}) catch unreachable;
                        try self.write(seq);
                    } else {
                        try self.writeByte(c);
                    }
                },
            }
        }
    }

    /// `writeDoubleQuoted` for text with a non-ASCII character that is not
    /// printable (a C1 control, U+FFFE, U+FFFF): those go out as `\u`
    /// escapes, everything else as `writeDoubleQuoted` writes it.
    fn writeDoubleQuotedEscapingUnprintable(self: *Emitter, value: []const u8) Error!void {
        var i: usize = 0;
        var run: usize = 0;
        try self.writeByte('"');
        while (utf8.decode(value, i) catch null) |d| : (i += d.len) {
            if (d.len == 1 or utf8.isPrintableCodepoint(d.cp)) continue;
            try self.writeQuotedBody(value[run..i]);
            var buf: [8]u8 = undefined;
            try self.write(std.fmt.bufPrint(&buf, "\\u{X:0>4}", .{d.cp}) catch unreachable);
            run = i + d.len;
        }
        try self.writeQuotedBody(value[run..]);
        try self.writeByte('"');
    }

    /// Value with its trailing newlines stripped and counted (block
    /// scalar chomping).
    fn stripTrailingNewlines(value: []const u8) struct { core: []const u8, trailing: usize } {
        var core = value;
        var trailing: usize = 0;
        while (core.len > 0 and core[core.len - 1] == '\n') {
            trailing += 1;
            core = core[0 .. core.len - 1];
        }
        return .{ .core = core, .trailing = trailing };
    }

    /// A block scalar's line ends with its header, so the trailing comment
    /// written for a scalar goes there (see `placeBlock`): offered to
    /// `writeBlockHeader` before the value is written. Whether one was.
    fn offerHeaderComment(self: *Emitter, node: *const Node) bool {
        if (node.data != .scalar) return false;
        const tt = node.pending_trailing orelse return false;
        if (tt.len == 0) return false;
        self.header_comment = tt;
        return true;
    }

    /// The trailing comment owed after `node`'s value, unless a block
    /// header took it (`offered`, and no longer pending). Written after a
    /// block's last line it would be a line of the block: a moved item's
    /// ` # c` read back as content of the `|+` block it followed.
    fn writeOwedTrailing(self: *Emitter, node: *const Node, offered: bool) Error!void {
        const on_header = offered and self.header_comment == null;
        self.header_comment = null;
        if (node.pending_trailing) |tt| {
            if (tt.len > 0 and !on_header) {
                try self.writeByte(' ');
                try self.write(tt);
            }
        }
    }

    /// Block scalars break their lines with the document's own line
    /// terminator (`defaultTerminator`): a new block in a CRLF file wrote
    /// `\n`, mixing the two.
    ///
    /// Block scalar header: `|` or `>` plus the chomping indicator
    /// (`-` strip, `+` keep) computed from the trailing-newline count, and
    /// the comment `placeBlock` moved there, if any.
    fn writeBlockHeader(self: *Emitter, indicator: u8, trailing: usize) Error!void {
        try self.writeByte(indicator);
        if (trailing == 0) {
            try self.writeByte('-');
        } else if (trailing > 1) {
            try self.writeByte('+');
        }
        if (self.header_comment) |c| {
            try self.writeByte(' ');
            try self.write(c);
            self.header_comment = null;
        }
        try self.write(self.defaultTerminator());
    }

    /// A block scalar takes every following line indented at least as far
    /// as its content, whatever is on it. Written by the faithful emitter
    /// in place of bytes that ended at `old_end`, it therefore sets its
    /// content deeper than the comment lines that follow before the next
    /// content line (`a: |-\n  x\n  # c` read the comment as `x\n# c`),
    /// and it ends its own last line, so the rest of the old value's line
    /// cannot join it: a comment there goes on the header line instead
    /// (`a: |- # c`). Only a scalar can become a block at the top; the
    /// caller clears this with `endBlockPlacement`.
    fn placeBlock(self: *Emitter, node: *const Node, old_end: usize) Error!void {
        const src = self.src;
        const nl = markup.newlineAt(src, old_end);
        const rest = std.mem.trim(u8, src[@min(old_end, nl)..nl], " \t");
        // A collection's block scalars sit inside it: only a scalar's
        // header is on the line the old value's comment was.
        if (node.data == .scalar and rest.len > 0 and rest[0] == '#') self.header_comment = rest;
        try self.setBlockFloor(node.parent, markup.lineEnd(src, old_end));
    }

    /// `placeBlock` for a brand-new entry, whose next source line (the
    /// next original entry's gap) starts at `gap`, or after it when `gap`
    /// is mid-line.
    fn placeNewBlock(self: *Emitter, container: *const Node, gap: usize) Error!void {
        const src = self.src;
        var from = lineCeil(src, gap);
        // Past the lines of entries deleted or replaced here: the new
        // entry takes their place, and what follows them follows it.
        const drops = try self.dropsOf(container);
        while (from < src.len) {
            from = lineCeil(src, coverEnd(drops, from) orelse break);
        }
        try self.setBlockFloor(container, from);
    }

    /// Set `block_floor` to one past the deepest comment line from
    /// `start` (a line start) up to the next content line, and at least
    /// as deep as any line of blanks there, or 0 when there is none.
    /// A tab in the leading blanks of one of those lines bars block
    /// scalars: it sits where the block's indentation is read. At column 0
    /// no reader accepts it; after blanks (`  \t`) libyaml rejects it and
    /// a lenient reader takes it for content.
    ///
    /// The scan runs through the lines of entries deleted from `holder`
    /// (or from what holds it): they are not written, so what follows
    /// them follows the block. Stopped at the first content line, deleted
    /// or not, the blanks left after a deleted entry went unseen, and a
    /// line of them deeper than the block became its content
    /// (`bar: 2` / `    ` deleted from ahead of a new `text: |`).
    fn setBlockFloor(self: *Emitter, holder: ?*const Node, start: usize) Error!void {
        const src = self.src;
        var i = start;
        var floor: usize = 0;
        while (i < src.len) {
            if (try self.droppedEnd(holder, i)) |end| {
                const past = lineCeil(src, end);
                if (past > i) {
                    i = past;
                    continue;
                }
            }
            const next = markup.lineEnd(src, i);
            const line = src[i..markup.newlineAt(src, i)];
            const body = std.mem.trimStart(u8, line, " \t");
            if (body.len > 0 and body[0] != '#') break;
            if (std.mem.indexOfScalar(u8, line[0 .. line.len - body.len], '\t') != null) {
                self.block_barred = true;
                // PORT NOTE: libyaml rejects leading tabs on following
                // blank/comment lines after quoted/flow values, although
                // the spec allows them as comment-line separation. Edits
                // normalize just those tabs; untouched bytes stay exact.
                for (line[0 .. line.len - body.len], i..) |c, at| {
                    if (c == '\t') try self.normalized_tabs.put(self.allocator, at, {});
                }
            }
            if (body.len > 0) floor = @max(floor, line.len - body.len + 1);
            // A line of blanks only is an empty line of the block when it
            // is no deeper than the content, and content (its extra
            // blanks) when it is deeper.
            if (body.len == 0) floor = @max(floor, line.len);
            if (next == i) break;
            i = next;
        }
        self.block_floor = floor;
    }

    fn endBlockPlacement(self: *Emitter) void {
        self.block_floor = 0;
        self.block_barred = false;
        self.header_comment = null;
    }

    fn writeLiteral(self: *Emitter, value: []const u8, requested: usize) Error!void {
        const indent = @max(requested, self.block_floor);
        const s = stripTrailingNewlines(value);
        try self.writeBlockHeader('|', s.trailing);

        var it = std.mem.splitScalar(u8, s.core, '\n');
        var first = true;
        while (it.next()) |line| {
            if (!first) try self.write(self.defaultTerminator());
            first = false;
            // An empty line is read as one at any indentation: indented,
            // it was only trailing whitespace.
            if (line.len > 0) try self.writeIndent(indent);
            try self.write(line);
        }
        // A strip-chomped block still ends its line: see `placeBlock`.
        for (0..@max(s.trailing, 1)) |_| try self.write(self.defaultTerminator());
    }

    /// `indent` is the column a block scalar's content lines would be
    /// written at.
    fn chooseScalarStyle(value: []const u8, prefer: ScalarStyle, indent: usize, block_ok: bool, flow: bool) ScalarStyle {
        if (value.len == 0) {
            // An empty PLAIN scalar is YAML's null -- `key:` with
            // nothing after it -- and null is not the empty string.
            // Quoting it would silently turn one into the other, which
            // is how a moved `push:` came out as `push: ""`. Any other
            // requested style for an empty value means the string.
            return if (prefer == .plain) .plain else .double_quoted;
        }
        // Whatever was asked for: no other style can spell these bytes.
        if (needsEscape(value)) return .double_quoted;
        const has_break = std.mem.indexOfScalar(u8, value, '\n') != null;
        if (has_break) {
            // Modified scalars keep their parsed block style when the
            // content can be re-emitted losslessly in it.
            if (block_ok and prefer == .folded and foldedSafe(value, indent)) return .folded;
            if (block_ok and literalSafe(value, indent)) return .literal;
            return .double_quoted;
        }
        switch (prefer) {
            .single_quoted => return .single_quoted,
            .double_quoted => return .double_quoted,
            .literal, .folded => return .double_quoted,
            .any, .plain => {},
        }
        // `.any` is "you pick" for a value the caller holds as a STRING
        // -- it is what `yaml.value` builds string scalars with. Picking
        // plain is only safe when the text does not resolve to some
        // other core tag: emitted bare, `true` re-parses as a bool and
        // `90210` as an int, so a postal code comes back as a number and
        // `toZig` into a `[]const u8` field fails. `.plain` keeps
        // meaning "the author wrote it bare", and is left alone.
        if (prefer == .any and document_mod.resolveCoreTag(value, .plain) != .str) {
            return .single_quoted;
        }
        if (plainSafe(value) and (!flow or flowPlainSafe(value))) return .plain;
        return .single_quoted;
    }

    /// True when `value` holds a byte only a double-quoted scalar can
    /// write: an ASCII control other than tab and line feed, or DEL.
    /// Single quotes and block scalars have no escapes, so the raw byte
    /// goes out as is -- and a CR is a line break to the reader (a
    /// quoted `a\rb` folds to `a b`, a literal CRLF comes back LF), a
    /// NUL is rejected on read, and ESC and DEL are not printable
    /// (YAML 1.2 5.1). `writeDoubleQuoted` has an escape for each.
    fn needsEscape(value: []const u8) bool {
        for (value) |c| {
            if (c != '\t' and c != '\n' and c < 0x80 and !ctype.isPrintableAscii(c)) return true;
        }
        return hasUnprintable(value);
    }

    /// True when `value` (valid UTF-8) holds a non-ASCII character outside
    /// YAML's printable set (spec 5.1 `c-printable`): a C1 control other
    /// than NEL, or U+FFFE / U+FFFF. A stream may not carry them raw, so
    /// only a double-quoted `\u` escape can write them.
    fn hasUnprintable(value: []const u8) bool {
        var i: usize = 0;
        while (i < value.len) {
            if (value[i] < 0x80) {
                i += 1;
                continue;
            }
            const d = (utf8.decode(value, i) catch return false) orelse return false;
            if (!utf8.isPrintableCodepoint(d.cp)) return true;
            i += d.len;
        }
        return false;
    }

    /// Written at column 0 -- a root block scalar's content -- a line
    /// that starts with `---` or `...` followed by a blank or the end of
    /// the line is a document marker (spec 9.1.4 `c-forbidden`), so the
    /// block ends there and the rest reads as another document.
    fn hasMarkerLine(value: []const u8) bool {
        var it = std.mem.splitScalar(u8, value, '\n');
        while (it.next()) |line| {
            if (line.len < 3) continue;
            if (!std.mem.eql(u8, line[0..3], "---") and !std.mem.eql(u8, line[0..3], "...")) continue;
            if (line.len == 3 or ctype.isBlank(line[3])) return true;
        }
        return false;
    }

    /// Inside `[...]` or `{...}` the flow indicators end the entry or the
    /// collection wherever they appear -- not only as the first byte,
    /// which is all `plainSafe` inspects. A sequence item whose text is
    /// `x, y` emitted bare re-parses as TWO items; one containing `]`
    /// closes the sequence early and leaves a syntax error behind.
    ///
    /// A leading `:` is valid plain YAML there (`[:a]`), but libfyaml
    /// reads it after an anchor or tag as a value indicator (`[&r :a]`
    /// becomes the mapping `{&r null: a}`), so it is quoted: a reader
    /// with that quirk is common enough that plain buys nothing here.
    fn flowPlainSafe(value: []const u8) bool {
        if (value.len > 0 and value[0] == ':') return false;
        return std.mem.indexOfAny(u8, value, ",[]{}") == null;
    }

    /// A literal re-emission must re-parse to exactly `value` -- and the
    /// block it writes has to be a block at all. `writeLiteral` never
    /// writes an explicit indentation indicator, so three shapes are out
    /// of its reach (all found by the emission oracle's `value` mode):
    ///
    ///   - Content that is nothing but line breaks. No run of block
    ///     lines reads back as `"\n"`: the header alone gives `""`, and
    ///     a lone blank line is the block's own terminator.
    ///   - A first non-empty line that starts with a space. The reader
    ///     takes THAT line's indentation as the block's, so every later
    ///     line is under-indented and closes the block early. Saying
    ///     otherwise needs an explicit indicator (`|2`).
    ///   - Any line starting with a tab. Emitted at indent 0 -- a root
    ///     scalar, or a shallow one -- the tab lands exactly where
    ///     indentation is read, and a tab is never valid indentation.
    ///   - At indent 0, a document marker line (`hasMarkerLine`).
    ///
    /// Each falls back to double-quoted, which can always express the
    /// value.
    fn literalSafe(value: []const u8, indent: usize) bool {
        const s = stripTrailingNewlines(value);
        if (s.core.len == 0) return false;
        if (indent == 0 and (hasMarkerLine(s.core) or hasBomLine(s.core))) return false;
        var it = std.mem.splitScalar(u8, s.core, '\n');
        var first_content = true;
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (line[0] == '\t') return false;
            if (first_content and line[0] == ' ') return false;
            first_content = false;
        }
        return true;
    }

    /// A folded re-emission must re-parse to exactly `value`: no leading
    /// blank line, no more-indented lines, no tabs, no trailing
    /// whitespace on any line (folding strips those), and at indent 0
    /// no document marker line (`hasMarkerLine`).
    fn foldedSafe(value: []const u8, indent: usize) bool {
        if (value.len == 0) return false;
        if (indent == 0 and (hasMarkerLine(value) or hasBomLine(value))) return false;
        switch (value[0]) {
            '\n', ' ', '\t' => return false,
            else => {},
        }
        var it = std.mem.splitScalar(u8, value, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (line[0] == ' ' or line[0] == '\t') return false;
            if (std.mem.indexOfScalar(u8, line, '\t') != null) return false;
            const last = line[line.len - 1];
            if (last == ' ' or last == '\t') return false;
        }
        return true;
    }

    /// Folded block scalar (`>`). Folding joins consecutive lines with
    /// a space; a newline in the value therefore needs one blank output
    /// line (k consecutive breaks fold to k-1 newlines). Each value
    /// newline between content lines emits `breaks = newlines + 1`.
    /// Chomping mirrors `writeLiteral`.
    fn writeFolded(self: *Emitter, value: []const u8, requested: usize) Error!void {
        const indent = @max(requested, self.block_floor);
        const s = stripTrailingNewlines(value);
        try self.writeBlockHeader('>', s.trailing);

        var it = std.mem.splitScalar(u8, s.core, '\n');
        var have_line = false;
        var blanks: usize = 0; // blank value lines since the last content line
        while (it.next()) |line| {
            if (line.len == 0) {
                blanks += 1;
                continue;
            }
            if (have_line) {
                // Terminate the previous line, then one blank output
                // line per value newline (the separator itself plus
                // each blank value line).
                for (0..blanks + 2) |_| try self.write(self.defaultTerminator());
            }
            blanks = 0;
            have_line = true;
            try self.writeIndent(indent);
            try self.write(line);
        }
        for (0..@max(s.trailing, 1)) |_| try self.write(self.defaultTerminator());
    }

    /// A byte order mark opening a line (at column 0, where a root block
    /// scalar's lines are written) or a whole plain scalar can land at the
    /// start of a stream or document, where the reader takes it for an
    /// encoding mark and drops it (spec 5.2): `\u{FEFF}a` read back `a`.
    fn hasBomLine(value: []const u8) bool {
        var it = std.mem.splitScalar(u8, value, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, bom)) return true;
        }
        return false;
    }

    const bom = "\u{FEFF}";

    fn plainSafe(value: []const u8) bool {
        if (value.len == 0) return false;
        if (std.mem.startsWith(u8, value, bom)) return false;
        const first = value[0];
        const last = value[value.len - 1];
        if (first == ' ' or last == ' ') return false;
        switch (first) {
            '!', '&', '*', '#', '|', '>', '\'', '"', '%', '@', '`', ',', '[', ']', '{', '}' => return false,
            '-', '?', ':' => {
                if (value.len == 1) return false;
                const next = value[1];
                if (next == ' ' or next == '\t') return false;
            },
            else => {},
        }
        if (value.len >= 3 and (std.mem.eql(u8, value[0..3], "---") or std.mem.eql(u8, value[0..3], "..."))) {
            if (value.len == 3 or value[3] == ' ' or value[3] == '\t') return false;
        }
        for (value) |c| {
            if (c < 0x20 or c == 0x7F) return false;
        }
        if (std.mem.indexOf(u8, value, ": ") != null) return false;
        if (last == ':') return false;
        if (std.mem.indexOf(u8, value, " #") != null) return false;
        return true;
    }
};

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

fn roundTrip(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var doc = try Document.parse(allocator, input);
    defer doc.deinit();
    return doc.write(allocator);
}

test "emitDocument writes into the caller's list" {
    const allocator = testing.allocator;
    var doc = try Document.parse(allocator, "a: 1\nb: [x, y]\n");
    defer doc.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var em = Emitter.init(allocator, &out);
    defer em.deinit();
    try em.emitDocument(&doc);
    try testing.expectEqualStrings("a: 1\nb: [x, y]\n", out.items);
}

test "emit flat mapping" {
    const out = try roundTrip(testing.allocator, "a: 1\nb: hello\nc: true\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a: 1\nb: hello\nc: true\n", out);
}

test "emit nested structures" {
    const src =
        \\server:
        \\  host: localhost
        \\  ports:
        \\    - 80
        \\    - 443
        \\debug: false
        \\
    ;
    const out = try roundTrip(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}

test "emit sequence of mappings" {
    const src =
        \\- name: a
        \\  value: 1
        \\- name: b
        \\  value: 2
        \\
    ;
    const out = try roundTrip(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}

test "emit quoting" {
    const cases = [_]struct { k: []const u8, v: []const u8, want: []const u8 }{
        .{ .k = "empty", .v = "", .want = "\"\"" },
        .{ .k = "colon", .v = "a: b", .want = "'a: b'" },
        .{ .k = "hash", .v = "x # y", .want = "'x # y'" },
        .{ .k = "lead", .v = " spaced", .want = "' spaced'" },
        .{ .k = "apos", .v = "it's", .want = "it's" },
        .{ .k = "newline", .v = "l1\nl2\n", .want = "|\n  l1\n  l2" },
    };
    for (cases) |c| {
        var doc = Document.init(testing.allocator);
        defer doc.deinit();
        const root = try doc.createMapping();
        doc.root = root;
        try doc.pathSet(&.{c.k}, try doc.createScalar(c.v, .any));
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        var buf: [256]u8 = undefined;
        const want = std.fmt.bufPrint(&buf, "{s}: {s}\n", .{ c.k, c.want }) catch unreachable;
        try testing.expectEqualStrings(want, out);
    }
}

test "emit flow collections" {
    const out = try roundTrip(testing.allocator, "a: [1, 2, 3]\nb: {x: 1, y: 2}\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a: [1, 2, 3]\nb: {x: 1, y: 2}\n", out);
}

test "emit anchors and aliases" {
    const src = "- &v 42\n- *v\n";
    const out = try roundTrip(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}

test "emit block scalar round trip" {
    const src = "text: |\n  line one\n  line two\n";
    const out = try roundTrip(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}

test "emit explicit document markers" {
    const src = "%YAML 1.2\n---\na: b\n...\n";
    const out = try roundTrip(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}

test "emit tags" {
    const src = "n: !!int 42\n";
    const out = try roundTrip(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}

test "modified folded scalar keeps folded style" {
    const src = "desc: >\n  first paragraph\n  more text\nother: 1\n";
    var doc = try Document.parse(testing.allocator, src);
    defer doc.deinit();
    try doc.pathSet(&.{"desc"}, try doc.createScalar("new paragraph\nstill folded\n", .folded));
    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("desc: >\n  new paragraph\n\n  still folded\nother: 1\n", out);
    // The re-emitted text re-parses to the same value.
    var doc2 = try Document.parse(testing.allocator, out);
    defer doc2.deinit();
    try testing.expectEqualStrings("new paragraph\nstill folded\n", doc2.pathGet(&.{"desc"}).?.scalarValue().?);
}

test "unsafe folded content falls back to literal" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const root = try doc.createMapping();
    doc.root = root;
    // A line with trailing whitespace cannot round-trip folded.
    try doc.pathSet(&.{"x"}, try doc.createScalar("line one \nline two\n", .folded));
    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("x: |\n  line one \n  line two\n", out);
}

test "a new subtree adopts the document's indent width" {
    // A subtree the emitter owns has no indentation of its own to
    // preserve, so it inherits the file's. Measuring beats assuming:
    // hard-coding two spaces makes an insert into a four-space file
    // look like it came from somewhere else.
    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{
            .src = "top:\n  a: 1\n",
            .want = "top:\n  a: 1\n  added:\n    x: 1\n",
        },
        .{
            .src = "top:\n    a: 1\n",
            .want = "top:\n    a: 1\n    added:\n        x: 1\n",
        },
        .{
            .src = "top:\n   a: 1\n",
            .want = "top:\n   a: 1\n   added:\n      x: 1\n",
        },
    };
    for (cases) |c| {
        var doc = try Document.parse(testing.allocator, c.src);
        defer doc.deinit();
        const m = try doc.createMapping();
        try doc.mappingAppend(m, try doc.createScalar("x", .plain), try doc.createScalar("1", .plain));
        try doc.pathSet(&.{ "top", "added" }, m);
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(c.want, out);
        // Whatever the width, the result must still parse back.
        var again = try Document.parse(testing.allocator, out);
        defer again.deinit();
        try testing.expectEqualStrings(
            "1",
            again.pathGet(&.{ "top", "added", "x" }).?.scalarValue().?,
        );
    }
}

test "a document with nothing to measure keeps the two-space default" {
    // Flat documents nest nowhere, so there is no convention to read.
    var doc = try Document.parse(testing.allocator, "a: 1\nb: 2\n");
    defer doc.deinit();
    const m = try doc.createMapping();
    try doc.mappingAppend(m, try doc.createScalar("x", .plain), try doc.createScalar("1", .plain));
    try doc.pathSet(&.{"c"}, m);
    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a: 1\nb: 2\nc:\n  x: 1\n", out);
}

test "flow collections ahead of a block child do not disturb the measured indent" {
    // Flow pairs carry no block indentation to measure, so the walk moves
    // past them to the first block child. Pinned because the measurement
    // no longer looks at a flow pair's key column at all.
    var doc = try Document.parse(testing.allocator, "f: {x: 1, y: [1, {z: 2}]}\ntop:\n    a: 1\n");
    defer doc.deinit();
    const m = try doc.createMapping();
    try doc.mappingAppend(m, try doc.createScalar("x", .plain), try doc.createScalar("1", .plain));
    try doc.pathSet(&.{ "top", "added" }, m);
    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("f: {x: 1, y: [1, {z: 2}]}\ntop:\n    a: 1\n    added:\n        x: 1\n", out);
}

test "writing a long one-line flow collection takes linear time" {
    // Minified JSON is one line, so `columnOf` (a scan back to the start
    // of the line) was paid for every pair: pairs x line length on EVERY
    // write, fourfold per doubling. At 128 KiB that was ~0.5 s in
    // ReleaseSafe and ~2.6 s in Debug, against tens of microseconds now;
    // 1 MiB took ~30 s. The bound is generous on purpose: 100 ms sits far
    // above the linear cost and far below the quadratic one, so a slow CI
    // machine cannot flake it and the regression cannot hide inside it.
    // The fastest of three runs is judged, to ignore a scheduling stall.
    //
    // Leak-checked, but without `testing.allocator`'s per-allocation stack
    // traces: parsing tens of thousands of nodes under them takes seconds.
    var leak_check: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    defer testing.expect(leak_check.deinit() == .ok) catch @panic("leaked memory");
    const allocator = leak_check.allocator();
    const io = testing.io;
    // A flow mapping of scalars, and a flow sequence of one-pair mappings.
    for ([_]u8{ '{', '[' }) |open| {
        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(allocator);
        try src.append(allocator, open);
        var i: usize = 0;
        while (src.items.len < 128 * 1024) : (i += 1) {
            if (open == '{') {
                try src.print(allocator, "k{d}: v, ", .{i});
            } else {
                try src.print(allocator, "{{a: {d}}}, ", .{i});
            }
        }
        try src.appendSlice(allocator, if (open == '{') "z: 1}\n" else "{}]\n");

        var doc = try Document.parse(allocator, src.items);
        defer doc.deinit();

        var fastest_ns: i96 = std.math.maxInt(i96);
        for (0..3) |_| {
            const start = std.Io.Timestamp.now(io, .awake);
            const out = try doc.write(allocator);
            const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
            defer allocator.free(out);
            try testing.expectEqualStrings(src.items, out);
            fastest_ns = @min(fastest_ns, elapsed);
        }
        try testing.expect(fastest_ns < 100_000_000);
    }
}

test "a modified multi-line flow mapping keeps its layout" {
    // The bytes between flow entries are a gap in exactly the sense
    // block containers already use -- commas and line breaks instead of
    // newlines and indentation -- so only the changed value is rewritten
    // and everything else, comments included, is copied.
    const cases = [_]struct { src: []const u8, path: []const u8, want: []const u8 }{
        .{
            .src = "m: {\n  a: 1,\n  b: 2,\n  }\nafter: 1\n",
            .path = "b",
            .want = "m: {\n  a: 1,\n  b: Z,\n  }\nafter: 1\n",
        },
        // A comment between entries is layout, and survives.
        .{
            .src = "m: {\n  a: 1,   # keep me\n  b: 2,\n  }\n",
            .path = "b",
            .want = "m: {\n  a: 1,   # keep me\n  b: Z,\n  }\n",
        },
        // The first entry, so the opening-bracket gap is exercised too.
        .{
            .src = "m: {\n  a: 1,\n  b: 2,\n  }\n",
            .path = "a",
            .want = "m: {\n  a: Z,\n  b: 2,\n  }\n",
        },
        // Single-line flow keeps working; it is the same walk.
        .{
            .src = "m: {a: 1, b: 2}\n",
            .path = "b",
            .want = "m: {a: 1, b: Z}\n",
        },
    };
    for (cases) |c| {
        var doc = try Document.parse(testing.allocator, c.src);
        defer doc.deinit();
        try doc.pathSet(&.{ "m", c.path }, try doc.createScalar("Z", .plain));
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(c.want, out);
        var again = try Document.parse(testing.allocator, out);
        defer again.deinit();
        try testing.expectEqualStrings("Z", again.pathGet(&.{ "m", c.path }).?.scalarValue().?);
    }
}

test "flow collections normalize when the layout cannot carry the change" {
    // The boundary, pinned deliberately. `Editor.set` can preserve a
    // recoverable flow-sequence slot, but actual insertion or removal has
    // no slot to write into and separators must be re-flowed around the
    // change. Those operations still collapse to one line -- correct,
    // just not layout-preserving.
    {
        // Deleting an entry: the gap between survivors would still hold
        // the departed entry's bytes, which `flowFillerCommas` detects.
        var doc = try Document.parse(testing.allocator, "m: {\n  a: 1,\n  b: 2,\n  }\n");
        defer doc.deinit();
        try testing.expect(try doc.pathDelete(&.{ "m", "a" }));
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("m: {b: 2}\n", out);
    }
    {
        // An explicit remove-plus-insert keeps no span, and a flow
        // container records no tombstone, so its slot is unrecoverable.
        var doc = try Document.parse(testing.allocator, "s: [\n  alpha,\n  beta,\n  ]\n");
        defer doc.deinit();
        // Deliberately exercise the raw operations rather than
        // `Editor.set`, whose eligible replacement path preserves a slot.
        const seq = doc.pathGet(&.{"s"}).?;
        _ = (try doc.sequenceRemove(seq, 1)).?;
        try doc.sequenceInsert(seq, 1, try doc.createScalar("Z", .plain));
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("s: [alpha, Z]\n", out);
    }
}

test "a programmatically nested tree is bounded, not a stack overflow" {
    // The scanner's nesting cap covers parsed input, but a tree built
    // through the document API is never scanned. Before the emitter
    // carried its own bound this recursed until the native stack ran
    // out; the contract is a typed error.
    var doc = Document.init(testing.allocator);
    defer doc.deinit();

    const root = try doc.createSequence();
    doc.root = root;
    var cur = root;
    var i: usize = 0;
    while (i < 4000) : (i += 1) {
        const next = try doc.createSequence();
        try doc.sequenceAppend(cur, next);
        cur = next;
    }
    try doc.sequenceAppend(cur, try doc.createScalar("leaf", .plain));

    try testing.expectError(error.NestingTooDeep, doc.write(testing.allocator));
}

test "the depth bound is a bound, and nesting under it still emits" {
    // Non-vacuous in both directions: the shallow tree must round trip,
    // so the guard is not simply rejecting everything.
    var doc = Document.init(testing.allocator);
    defer doc.deinit();

    const root = try doc.createSequence();
    doc.root = root;
    var cur = root;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const next = try doc.createSequence();
        try doc.sequenceAppend(cur, next);
        cur = next;
    }
    try doc.sequenceAppend(cur, try doc.createScalar("leaf", .plain));

    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "leaf") != null);

    // And the emitted text re-parses, so the bound did not truncate it.
    var again = try Document.parse(testing.allocator, out);
    defer again.deinit();
}

test "a plain scalar in a flow collection is quoted when it holds a flow indicator" {
    // `plainSafe` only inspects value[0], so an edited flow item whose
    // text contains `,` went out bare: `[hello, world, y]` re-parsed as
    // THREE items, and a `]` in the text closed the sequence early.
    const cases = [_]struct { value: []const u8, want: []const u8 }{
        .{ .value = "hello, world", .want = "a: ['hello, world', y]\n" },
        .{ .value = "item]close", .want = "a: ['item]close', y]\n" },
        .{ .value = "{braced}", .want = "a: ['{braced}', y]\n" },
        // Nothing to escape: the plain form is still preferred.
        .{ .value = "plain text", .want = "a: [plain text, y]\n" },
    };
    for (cases) |c| {
        var doc = try Document.parse(testing.allocator, "a: [x, y]\n");
        defer doc.deinit();
        const seq = doc.pathGet(&.{"a"}).?;
        try testing.expect(try internal.sequenceReplace(&doc, seq, 0, try doc.createScalar(c.value, .plain)));
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(c.want, out);

        // And the emitted text has to re-parse to the value we set.
        var rt = try Document.parse(testing.allocator, out);
        defer rt.deinit();
        const items = rt.pathGet(&.{"a"}).?.items().?;
        try testing.expectEqual(@as(usize, 2), items.len);
        try testing.expectEqualStrings(c.value, items[0].scalarValue().?);
    }
}

test "an empty plain scalar in a flow sequence is written as null" {
    // An empty plain scalar is YAML's null, written as nothing. A flow
    // sequence item cannot be nothing: `s: [a, b]` with `$.s[0]` set to
    // it was written `s: [, b]`, which does not parse, and `$.s[1]`
    // gave `s: [a, ]`, which has one item.
    // `index` set: replace that item of `s`; otherwise set `m.k`.
    const cases = [_]struct { in: []const u8, index: ?usize, out: []const u8 }{
        .{ .in = "s: [a, b]\n", .index = 0, .out = "s: [null, b]\n" },
        .{ .in = "s: [a, b]\n", .index = 1, .out = "s: [a, null]\n" },
        .{ .in = "s: [a]\n", .index = 0, .out = "s: [null]\n" },
        // Controls: a block item and a flow mapping value can be empty.
        .{ .in = "s:\n  - a\n  - b\n", .index = 0, .out = "s:\n  - \n  - b\n" },
        .{ .in = "m: {k: v, j: w}\n", .index = null, .out = "m: {k: , j: w}\n" },
    };
    for (cases) |c| {
        var doc = try Document.parse(testing.allocator, c.in);
        defer doc.deinit();
        const empty = try doc.createScalar("", .plain);
        if (c.index) |i| {
            const seq = doc.pathGet(&.{"s"}).?;
            if (seq.data.sequence.style == .flow) {
                try testing.expect(try internal.sequenceReplace(&doc, seq, i, empty));
            } else {
                // Block items have no in-place replace: empty the item.
                const item = seq.items().?[i];
                item.data.scalar.value = "";
                try doc.markModified(item);
            }
        } else try doc.pathSet(&.{ "m", "k" }, empty);
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(c.out, out);
    }

    // Every position of flow sequences of one to four items, parsed and
    // built: the item stays a null and the length stays the same.
    for (1..5) |n| {
        for (0..n) |pos| {
            for ([_]bool{ true, false }) |parsed| {
                var doc = Document.init(testing.allocator);
                defer doc.deinit();
                if (parsed) {
                    doc.deinit();
                    doc = try Document.parse(testing.allocator, ([_][]const u8{ "[a]\n", "[a, b]\n", "[a, b, c]\n", "[a, b, c, d]\n" })[n - 1]);
                    try testing.expect(try internal.sequenceReplace(&doc, doc.root.?, pos, try doc.createScalar("", .plain)));
                } else {
                    const seq = try doc.createSequence();
                    seq.data.sequence.style = .flow;
                    for (0..n) |i| try doc.sequenceAppend(seq, try doc.createScalar(if (i == pos) "" else "x", .plain));
                    doc.root = seq;
                }
                const out = try doc.write(testing.allocator);
                defer testing.allocator.free(out);
                var rt = try Document.parse(testing.allocator, out);
                defer rt.deinit();
                const items = rt.root.?.items().?;
                try testing.expectEqual(n, items.len);
                try testing.expectEqual(document_mod.CoreTag.null, document_mod.resolveCoreTag(items[pos].scalarValue().?, items[pos].data.scalar.style));
            }
        }
    }
}

test "a re-emitted keep-chomped block scalar keeps its value" {
    // A `|+`/`>+` block keeps its trailing line breaks as value, and they
    // sit in the source after its slot, at the start of the next gap. A
    // modified one is re-written with its whole value -- and the gap then
    // replayed the same blank lines, which the keep chomping absorbed:
    // `keep\n\n` came back `keep\n\n\n` on every edit of that node.
    const cases = [_]struct { in: []const u8, path: []const []const u8, out: []const u8 }{
        .{ .in = "- |+\n keep\n\n- x\n", .path = &.{"0"}, .out = "- &z |+\n keep\n\n- x\n" },
        .{ .in = "a: |+\n  keep\n\nb: x\n", .path = &.{"a"}, .out = "a: &z |+\n  keep\n\nb: x\n" },
        .{ .in = "a: >+\n  keep\n\n\nb: x\n", .path = &.{"a"}, .out = "a: &z >+\n  keep\n\n\nb: x\n" },
        .{ .in = "a: |+\n  keep\n\n", .path = &.{"a"}, .out = "a: &z |+\n  keep\n\n" },
        .{ .in = "a: |+\n  keep\n\n# c\nb: x\n", .path = &.{"a"}, .out = "a: &z |+\n  keep\n\n# c\nb: x\n" },
    };
    for (cases) |c| {
        var doc = try Document.parse(testing.allocator, c.in);
        defer doc.deinit();
        const node = doc.root.?.byPath(c.path).?;
        const want = try testing.allocator.dupe(u8, node.scalarValue().?);
        defer testing.allocator.free(want);
        try doc.setAnchor(node, "z");
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(c.out, out);
        var again = try Document.parse(testing.allocator, out);
        defer again.deinit();
        try testing.expectEqualStrings(want, again.root.?.byPath(c.path).?.scalarValue().?);
    }
}

test "a block scalar the literal form cannot express falls back to quoting" {
    // Found by the emission oracle's `value` mode: `literalSafe` only
    // looked at value[0], so `writeLiteral` produced blocks libfyaml
    // (and the spec) reject -- a body of blank lines only, a first
    // content line the reader would take the block's indentation from,
    // and a tab where indentation is read.
    const values = [_][]const u8{
        "\n", // nothing but a line break
        "\n\n more indented\nregular\n", // first content line is indented
        "literal\n\ttext\n", // a line starting with a tab
        "a\n\tb\n", // ... at any depth
    };
    // Both the styles that can reach `literalSafe`.
    for ([_]ScalarStyle{ .literal, .folded, .any }) |style| {
        for (values) |v| {
            var doc = Document.init(testing.allocator);
            defer doc.deinit();
            doc.root = try doc.createMapping();
            try doc.pathSet(&.{"k"}, try doc.createScalar(v, style));

            const out = try doc.write(testing.allocator);
            defer testing.allocator.free(out);

            var rt = try Document.parse(testing.allocator, out);
            defer rt.deinit();
            try testing.expectEqualStrings(v, rt.pathGet(&.{"k"}).?.scalarValue().?);
        }
    }
}

test "a literal block is still chosen when it can express the value" {
    // The fallback must not swallow the ordinary case.
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    doc.root = try doc.createMapping();
    try doc.pathSet(&.{"k"}, try doc.createScalar("line one\nline two\n", .literal));
    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("k: |\n  line one\n  line two\n", out);
}

/// Where a swept scalar sits. Each place writes it at a different
/// indent, in block or flow context, with a sibling after it.
const SweepPlace = enum { root, value, key, item, nested, flow_item, flow_key, flow_value };

/// Write `text` in the requested style at `place`, read the output
/// back, and report whether exactly `text` came back from that place
/// (as a string, for `.any`, which is how `yaml.value` builds one). A
/// sibling follows the scalar in every collection, so a scalar that
/// swallows or ends the next line is caught as well.
fn scalarSurvives(allocator: std.mem.Allocator, text: []const u8, style: ScalarStyle, place: SweepPlace) !bool {
    var doc = Document.init(allocator);
    defer doc.deinit();
    const node = try doc.createScalar(text, style);
    switch (place) {
        .root => doc.root = node,
        .item, .flow_item => {
            const seq = try doc.createSequence();
            if (place == .flow_item) seq.data.sequence.style = .flow;
            try doc.sequenceAppend(seq, node);
            try doc.sequenceAppend(seq, try doc.createScalar("z", .plain));
            doc.root = seq;
        },
        .value, .key, .nested, .flow_key, .flow_value => {
            const map = try doc.createMapping();
            if (place == .flow_key or place == .flow_value) map.data.mapping.style = .flow;
            if (place == .key or place == .flow_key) {
                try doc.mappingAppend(map, node, try doc.createScalar("v", .plain));
            } else {
                try doc.mappingAppend(map, try doc.createScalar("k", .plain), node);
            }
            try doc.mappingAppend(map, try doc.createScalar("z", .plain), try doc.createScalar("z", .plain));
            if (place == .nested) {
                // A mapping value inside a sequence item, two levels in.
                const seq = try doc.createSequence();
                try doc.sequenceAppend(seq, map);
                try doc.sequenceAppend(seq, try doc.createScalar("z", .plain));
                doc.root = seq;
            } else doc.root = map;
        },
    }
    const out = try doc.write(allocator);
    defer allocator.free(out);

    var rt = Document.parse(allocator, out) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    defer rt.deinit();
    var at = rt.root orelse return false;
    if (place == .nested) {
        const items = at.items() orelse return false;
        if (items.len != 2 or !std.mem.eql(u8, items[1].scalarValue() orelse "", "z")) return false;
        at = items[0];
    }
    const back = switch (place) {
        .root => at,
        .item, .flow_item => blk: {
            const items = at.items() orelse return false;
            if (items.len != 2 or !std.mem.eql(u8, items[1].scalarValue() orelse "", "z")) return false;
            break :blk items[0];
        },
        .value, .key, .nested, .flow_key, .flow_value => blk: {
            const pairs = at.pairs() orelse return false;
            if (pairs.len != 2 or !std.mem.eql(u8, pairs[1].key.scalarValue() orelse "", "z")) return false;
            break :blk if (place == .key or place == .flow_key) pairs[0].key else pairs[0].value;
        },
    };
    const s = switch (back.data) {
        .scalar => |s| s,
        else => return false,
    };
    if (!std.mem.eql(u8, s.value, text)) return false;
    return style != .any or document_mod.resolveCoreTag(s.value, s.style) == .str;
}

/// Run `scalarSurvives` over every string up to `max_len` bytes drawn
/// from `alphabet`, in every place and each of `styles`. Fails with the
/// first string that does not survive, after printing it.
fn sweepScalars(alphabet: []const u8, max_len: usize, styles: []const ScalarStyle) !void {
    // Tens of thousands of documents: an arena over the leak-checking
    // allocator, reset per string, keeps the sweep to seconds in Debug.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [8]u8 = undefined;
    std.debug.assert(max_len <= buf.len);
    var digits: [buf.len]usize = @splat(0);
    for (0..max_len + 1) |len| {
        @memset(digits[0..len], 0);
        while (true) {
            for (digits[0..len], 0..) |d, i| buf[i] = alphabet[d];
            const text = buf[0..len];
            for (styles) |style| {
                // An empty PLAIN scalar is YAML's null, not a string:
                // it is written bare on purpose (see `chooseScalarStyle`).
                if (len == 0 and style == .plain) continue;
                for (std.enums.values(SweepPlace)) |place| {
                    defer _ = arena.reset(.retain_capacity);
                    if (!try scalarSurvives(arena.allocator(), text, style, place)) {
                        std.debug.print("did not survive: \"{f}\" style={t} place={t}\n", .{ std.zig.fmtString(text), style, place });
                        return error.TestUnexpectedResult;
                    }
                }
            }
            // Next string of this length (odometer); done when it wraps.
            var i = len;
            while (i > 0) {
                i -= 1;
                digits[i] += 1;
                if (digits[i] < alphabet.len) break;
                digits[i] = 0;
            } else break;
        }
    }
}

test "every short string survives write and re-read, whatever its bytes" {
    // A value's bytes, not its author, decide which styles can express
    // it. Single quotes and block scalars cannot escape anything, so a
    // CR (a line break to the reader), a NUL (rejected by the reader),
    // and ESC or DEL (not printable, YAML 1.2 5.1) written raw in them
    // came back changed or not at all: `a\rb` read back as `a b`, and a
    // CRLF in a literal block lost its CR. Only double quotes can spell
    // those; tab stays legal in every style.
    const alphabet = "a \t\n\r\x00\x1b\x7f\"'\\#:-.%|>";
    try sweepScalars(alphabet, 3, &.{.any});
    try sweepScalars(alphabet, 2, &.{ .plain, .single_quoted, .double_quoted, .literal, .folded });
}

test "a line that would be a document marker keeps a block scalar out of column 0" {
    // A root block scalar's content sits at column 0, where a `---` or
    // `...` line (followed by a blank or the end of the line) is a
    // document marker: `a\n---\nb\n` written as a literal block read
    // back as `a\n`, the rest a second document.
    try sweepScalars("-. \na", 5, &.{ .any, .literal, .folded });
    const cases = [_][]const u8{
        "a\n---\nb\n", "a\n...\nb\n", "x\n--- y\n", "x\n...\tz\n",
        "---\nb\n",    "...\n",       "a\n---",     "a\n...x\nb\n",
        "a\n---x\n",   "a\n ---\n",
    };
    for (cases) |text| {
        for ([_]ScalarStyle{ .any, .literal, .folded }) |style| {
            for (std.enums.values(SweepPlace)) |place| {
                if (!try scalarSurvives(testing.allocator, text, style, place)) {
                    std.debug.print("did not survive: \"{f}\" style={t} place={t}\n", .{ std.zig.fmtString(text), style, place });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
    // The fallback is only for values that need it: a marker-like line
    // that is not a marker, and any marker line below the root, still
    // get a block.
    for ([_]struct { root: bool, text: []const u8, want: []const u8 }{
        .{ .root = true, .text = "a\n---x\nb\n", .want = "|\na\n---x\nb\n" },
        .{ .root = true, .text = "a\n....\nb\n", .want = "|\na\n....\nb\n" },
        .{ .root = true, .text = "a\n---\nb\n", .want = "\"a\\n---\\nb\\n\"\n" },
        .{ .root = false, .text = "a\n---\nb\n", .want = "k: |\n  a\n  ---\n  b\n" },
    }) |c| {
        var doc = Document.init(testing.allocator);
        defer doc.deinit();
        const node = try doc.createScalar(c.text, .any);
        if (c.root) doc.root = node else {
            doc.root = try doc.createMapping();
            try doc.pathSet(&.{"k"}, node);
        }
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(c.want, out);
    }
}

test "a laid-out explicit key puts the value indicator on its own line" {
    // `? K: V` on one line is read back as an explicit key that IS the
    // mapping `{K: V}`, with a null value -- so the key and the value
    // both change on a round trip. The entry must be two lines.
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const root = try doc.createMapping();
    doc.root = root;
    const key = try doc.createSequence();
    try doc.sequenceAppend(key, try doc.createScalar("1", .plain));
    try doc.sequenceAppend(key, try doc.createScalar("2", .plain));
    try doc.mappingAppend(root, key, try doc.createScalar("pair", .plain));
    try doc.mappingAppend(root, try doc.createScalar("a", .plain), try doc.createScalar("1", .plain));

    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("? [1, 2]\n: pair\na: 1\n", out);

    var rt = try Document.parse(testing.allocator, out);
    defer rt.deinit();
    const pairs = rt.root.?.data.mapping.pairs.items;
    try testing.expectEqual(@as(usize, 2), pairs.len);
    try testing.expectEqual(document_mod.NodeKind.sequence, pairs[0].key.kind());
    try testing.expectEqualStrings("pair", pairs[0].value.scalarValue().?);
    try testing.expectEqualStrings("a", pairs[1].key.scalarValue().?);
}

test "an explicit key with a mapping key and with a null value both re-read" {
    // A mapping as the key is the case `? K: V` corrupts most visibly,
    // and a null value must not leave a dangling `: ` either.
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const root = try doc.createMapping();
    doc.root = root;
    const mkey = try doc.createMapping();
    try doc.mappingAppend(mkey, try doc.createScalar("x", .plain), try doc.createScalar("1", .plain));
    try doc.mappingAppend(root, mkey, try doc.createScalar("pair", .plain));
    const nkey = try doc.createSequence();
    try doc.sequenceAppend(nkey, try doc.createScalar("n", .plain));
    try doc.mappingAppend(root, nkey, try doc.createScalar("", .plain));

    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("? {x: 1}\n: pair\n? [n]\n:\n", out);

    var rt = try Document.parse(testing.allocator, out);
    defer rt.deinit();
    const pairs = rt.root.?.data.mapping.pairs.items;
    try testing.expectEqual(@as(usize, 2), pairs.len);
    try testing.expectEqual(document_mod.NodeKind.mapping, pairs[0].key.kind());
    try testing.expectEqualStrings("pair", pairs[0].value.scalarValue().?);
    try testing.expectEqual(document_mod.NodeKind.sequence, pairs[1].key.kind());
}

test "an explicit key whose value is a block collection re-reads" {
    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const root = try doc.createMapping();
    doc.root = root;
    const key = try doc.createSequence();
    try doc.sequenceAppend(key, try doc.createScalar("k", .plain));
    const value = try doc.createMapping();
    try doc.mappingAppend(value, try doc.createScalar("deep", .plain), try doc.createScalar("v", .plain));
    try doc.mappingAppend(root, key, value);

    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);

    var rt = try Document.parse(testing.allocator, out);
    defer rt.deinit();
    const pairs = rt.root.?.data.mapping.pairs.items;
    try testing.expectEqual(@as(usize, 1), pairs.len);
    try testing.expectEqual(document_mod.NodeKind.sequence, pairs[0].key.kind());
    try testing.expectEqualStrings("v", pairs[0].value.lookup("deep").?.scalarValue().?);
}

test "an explicit key appended to a parsed document keeps the neighbours verbatim" {
    var doc = try Document.parse(testing.allocator, "a: 1  # kept\n");
    defer doc.deinit();
    const key = try doc.createSequence();
    try doc.sequenceAppend(key, try doc.createScalar("x", .plain));
    try doc.mappingAppend(doc.root.?, key, try doc.createScalar("pair", .plain));

    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a: 1  # kept\n? [x]\n: pair\n", out);

    var rt = try Document.parse(testing.allocator, out);
    defer rt.deinit();
    const pairs = rt.root.?.data.mapping.pairs.items;
    try testing.expectEqual(@as(usize, 2), pairs.len);
    try testing.expectEqual(document_mod.NodeKind.sequence, pairs[1].key.kind());
    try testing.expectEqualStrings("pair", pairs[1].value.scalarValue().?);
}

test "an unmodified explicit key still re-emits from its source span" {
    // The fix touches only the laid-out path; a parsed entry nobody
    // edited keeps its original bytes, whatever shape they had.
    const src = "? [1, 2]\n: pair\nkeep: me\n";
    const out = try roundTrip(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}

test "an anchor set on or cleared from a parsed key is written" {
    // `key_clean` only asked whether the key had a source span, never
    // whether it was modified, so a parsed key was always copied from
    // its old bytes: `setAnchor(key, "x")` on `k: v` wrote `k: v`, and
    // the new anchor was silently lost. Values already went through
    // `nodeClean`, which is why `k: &x v` worked.
    const cases = [_]struct { in: []const u8, key: []const u8 = "k", item: bool = false, anchor: ?[]const u8, out: []const u8 }{
        .{ .in = "k: v\n", .anchor = "x", .out = "&x k: v\n" },
        .{ .in = "&x k: v\n", .anchor = null, .out = "k: v\n" },
        .{ .in = "&x k: v\n", .anchor = "y", .out = "&y k: v\n" },
        .{ .in = "!!str k: v\n", .anchor = "x", .out = "&x !!str k: v\n" },
        .{ .in = "\"q k\": v\n", .key = "q k", .anchor = "x", .out = "&x \"q k\": v\n" },
        // Next to an untouched sibling key, whose bytes stay as written.
        .{ .in = "a:   1 # one\nk: v # two\n", .anchor = "x", .out = "a:   1 # one\n&x k: v # two\n" },
        .{ .in = "k:\n  z: 1\nj: 2\n", .anchor = "x", .out = "&x k:\n  z: 1\nj: 2\n" },
        .{ .in = "k:\nj: 2\n", .anchor = "x", .out = "&x k:\nj: 2\n" },
        // The key's `- ` and `? ` framing is the author's and stays.
        .{ .in = "- k: v\n  j: w\n", .item = true, .anchor = "x", .out = "- &x k: v\n  j: w\n" },
        .{ .in = "? k\n: v\n", .anchor = "x", .out = "? &x k\n: v\n" },
        .{ .in = "- ? k\n  : v\n", .item = true, .anchor = "x", .out = "- ? &x k\n  : v\n" },
    };
    for (cases) |c| {
        var doc = try Document.parse(testing.allocator, c.in);
        defer doc.deinit();
        const map = if (c.item) doc.root.?.items().?[0] else doc.root.?;
        const pairs = map.pairs().?;
        // Any key but `c.key` is an untouched sibling.
        const key = for (pairs) |p| {
            if (std.mem.eql(u8, p.key.scalarValue().?, c.key)) break p.key;
        } else unreachable;
        try doc.setAnchor(key, c.anchor);
        const out = try doc.write(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings(c.out, out);
    }
}

test "a normalized scalar key keeps its anchor and tag" {
    const allocator = testing.allocator;

    // Regression: `emitEntry`'s scalar arm wrote only the key text, so an
    // anchored or tagged scalar KEY lost its properties (non-scalar keys
    // went through `emitFlowNode`, which kept them). `&k key: v` with a
    // `*k` elsewhere then emitted an undefined alias.
    {
        var doc = Document.init(allocator);
        defer doc.deinit();
        const root = try doc.createMapping();
        doc.root = root;
        const key = try doc.createScalar("name", .plain);
        try doc.setAnchor(key, "k");
        key.tag = "tag:yaml.org,2002:str";
        try doc.mappingAppend(root, key, try doc.createScalar("v", .plain));
        const out = try doc.write(allocator);
        defer allocator.free(out);
        try testing.expectEqualStrings("&k !!str name: v\n", out);
    }
    {
        // The flow path follows the same rule.
        var doc = Document.init(allocator);
        defer doc.deinit();
        const root = try doc.createMapping();
        doc.root = root;
        switch (root.data) {
            .mapping => |*m| m.style = .flow,
            else => unreachable,
        }
        const key = try doc.createScalar("name", .plain);
        try doc.setAnchor(key, "k");
        try doc.mappingAppend(root, key, try doc.createScalar("v", .plain));
        const out = try doc.write(allocator);
        defer allocator.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "&k name") != null);
    }
}

test "indent inference is depth-bounded, so a deep graft cannot overflow the stack" {
    const allocator = testing.allocator;

    // The faithful emitter measures the document's indent convention
    // BEFORE the depth-checked walk. That pre-walk recursion was
    // unbounded, so a deep subtree grafted into a parsed document (a
    // 60k-deep sequence reached through `Editor.set`) segfaulted instead
    // of returning `error.NestingTooDeep`. Build the chain directly, so
    // the test bypasses the O(depth) mark-modified walk and stays fast.
    var doc = try Document.parse(allocator, "a: 1\n");
    defer doc.deinit();
    const root = try doc.createSequence();
    var cur = root;
    var i: usize = 0;
    while (i < 100_000) : (i += 1) {
        const next = try doc.createSequence();
        switch (cur.data) {
            .sequence => |*s| try s.items.append(doc.pool.allocator(), next),
            else => unreachable,
        }
        next.parent = cur;
        cur = next;
    }
    doc.root = root;

    // A typed error, not a stack overflow in the pre-walk measurement.
    try std.testing.expectError(error.NestingTooDeep, doc.write(allocator));
}

test "an alias key is kept apart from its value indicator" {
    const allocator = testing.allocator;

    // `:` may be part of an anchor name, so `*r: v` reads as an alias
    // named `r:`. A flow mapping whose key is the second use of an
    // anchored node wrote exactly that, which did not parse.
    {
        var doc = Document.init(allocator);
        defer doc.deinit();
        const target = try doc.createSequence();
        target.data.sequence.style = .flow;
        try doc.sequenceAppend(target, try doc.createScalar("a", .plain));
        try doc.setAnchor(target, "r");
        const map = try doc.createMapping();
        map.data.mapping.style = .flow;
        try doc.mappingAppend(map, target, try doc.createScalar("v", .plain));
        doc.root = try doc.createSequence();
        doc.root.?.data.sequence.style = .flow;
        try doc.sequenceAppend(doc.root.?, target);
        try doc.sequenceAppend(doc.root.?, map);
        const out = try doc.write(allocator);
        defer allocator.free(out);
        try testing.expectEqualStrings("[&r [a], {*r : v}]\n", out);
        var back = try Document.parse(allocator, out);
        defer back.deinit();
    }
    // A parsed alias key: a pair appended beside it, and a new value set
    // on it, each re-emit the key and write an indicator after it.
    const cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "a: &r x\nb: {*r : v}\n", .out = "a: &r x\nb: {*r : v, c: d}\n" },
        .{ .in = "a: &r x\n*r : v\n", .out = "a: &r x\n*r : n\n" },
    };
    for (cases, 0..) |c, i| {
        var doc = try Document.parse(allocator, c.in);
        defer doc.deinit();
        if (i == 0) {
            try doc.mappingAppend(doc.pathGet(&.{"b"}).?, try doc.createScalar("c", .plain), try doc.createScalar("d", .plain));
        } else {
            try doc.pathSet(&.{"x"}, try doc.createScalar("n", .plain));
        }
        const out = try doc.write(allocator);
        defer allocator.free(out);
        try testing.expectEqualStrings(c.out, out);
        var back = try Document.parse(allocator, out);
        defer back.deinit();
    }
}

test "a key too long to be implicit is written as an explicit key" {
    const allocator = testing.allocator;

    // An implicit key spans at most 1024 characters (spec 7.4.2, 8.2.2)
    // and the scanner refuses a longer one, so a longer key written bare
    // was output that does not parse. Counted in characters: 1024
    // two-byte characters are still an implicit key.
    const long: *const [1100]u8 = &@splat('k');
    const wide = comptime repeatStr("\u{00E9}", 1000);
    for ([_][]const u8{ long, wide }) |text| {
        for ([_]bool{ false, true }) |flow| {
            var doc = Document.init(allocator);
            defer doc.deinit();
            doc.root = try doc.createMapping();
            if (flow) doc.root.?.data.mapping.style = .flow;
            try doc.mappingAppend(doc.root.?, try doc.createScalar(text, .any), try doc.createScalar("v", .plain));
            const out = try doc.write(allocator);
            defer allocator.free(out);
            try testing.expectEqual(text.len == long.len, std.mem.indexOf(u8, out, "? ") != null);
            var back = try Document.parse(allocator, out);
            defer back.deinit();
            try testing.expectEqualStrings("v", back.pathGet(&.{text}).?.scalarValue().?);
        }
    }

    // A parsed key given a long value keeps the source's indicator and
    // value, now under `? `.
    for ([_][]const u8{ "a: 1\nb: 2\n", "- a: 1\n  b: 2\n", "a:\n  - 1\nb: 2\n" }) |in| {
        var doc = try Document.parse(allocator, in);
        defer doc.deinit();
        const map = if (doc.root.?.items()) |its| its[0] else doc.root.?;
        const key = map.pairs().?[0].key;
        key.data.scalar.value = long;
        try doc.markModified(key);
        const out = try doc.write(allocator);
        defer allocator.free(out);
        var back = try Document.parse(allocator, out);
        defer back.deinit();
        const back_map = if (back.root.?.items()) |its| its[0] else back.root.?;
        try testing.expectEqualStrings(long, back_map.pairs().?[0].key.scalarValue().?);
        try testing.expectEqualStrings("2", back_map.pairs().?[1].value.scalarValue().?);
    }
}

test "text YAML cannot carry raw is escaped, and text it cannot carry at all is refused" {
    const allocator = testing.allocator;

    // A leading byte order mark is taken for an encoding mark and dropped
    // (`\u{FEFF}a` read back `a`); C1 controls and U+FFFE are not
    // printable (spec 5.1) and may not appear raw.
    for ([_][]const u8{ "\u{FEFF}a", "\u{FEFF}", "a\u{0085}b\u{0090}c", "\u{FFFE}", "x\n\u{FEFF}y\n" }) |text| {
        for ([_]bool{ false, true }) |as_key| {
            var doc = Document.init(allocator);
            defer doc.deinit();
            const node = try doc.createScalar(text, .any);
            if (as_key) {
                doc.root = try doc.createMapping();
                try doc.mappingAppend(doc.root.?, node, try doc.createScalar("v", .plain));
            } else doc.root = node;
            const out = try doc.write(allocator);
            defer allocator.free(out);
            try testing.expect(std.mem.indexOf(u8, out, "\u{0090}") == null);
            try testing.expect(std.mem.indexOf(u8, out, "\u{FFFE}") == null);
            var back = try Document.parse(allocator, out);
            defer back.deinit();
            const got = if (as_key) back.root.?.pairs().?[0].key else back.root.?;
            try testing.expectEqualStrings(text, got.scalarValue().?);
        }
    }

    // Bytes that are not UTF-8 have no spelling in any style.
    for ([_][]const u8{ "\xff", "a\xc3", "\xed\xa0\x80", "\xc0\x80" }) |text| {
        var doc = Document.init(allocator);
        defer doc.deinit();
        doc.root = try doc.createMapping();
        try doc.mappingAppend(doc.root.?, try doc.createScalar("k", .plain), try doc.createScalar(text, .any));
        try testing.expectError(error.InvalidUtf8, doc.write(allocator));
    }
}

test "anchors and tags are written so they read back, or refused" {
    const allocator = testing.allocator;

    // A tag is set on the node directly, so the emitter is the only place
    // that can keep it readable. Core and local tags are shorthand, with
    // `%XX` for anything outside the tag alphabet (which the reader
    // decodes); others are verbatim.
    const tags = [_][]const u8{ "!local", "!with space", "!a!b", "!x#y", "!50%", "!a,b", "tag:yaml.org,2002:str", "tag:example.com,2000:app/t", "tag:e.com:\u{00E9}" };
    for (tags) |tag| {
        for ([_]bool{ false, true }) |flow| {
            var doc = Document.init(allocator);
            defer doc.deinit();
            doc.root = try doc.createSequence();
            if (flow) doc.root.?.data.sequence.style = .flow;
            const item = try doc.createScalar("v", .plain);
            item.tag = tag;
            try doc.sequenceAppend(doc.root.?, item);
            try doc.sequenceAppend(doc.root.?, try doc.createScalar("w", .plain));
            const out = try doc.write(allocator);
            defer allocator.free(out);
            var back = try Document.parse(allocator, out);
            defer back.deinit();
            errdefer std.debug.print("tag {s} written as {s}\n", .{ tag, out });
            try testing.expectEqualStrings(tag, back.root.?.items().?[0].tag.?);
            try testing.expectEqual(@as(usize, 2), back.root.?.items().?.len);
        }
    }
    for ([_][]const u8{ "tag:a b", "tag:a>b", "", "tag:\x01" }) |tag| {
        var doc = Document.init(allocator);
        defer doc.deinit();
        doc.root = try doc.createScalar("v", .plain);
        doc.root.?.tag = tag;
        try testing.expectError(error.InvalidSyntax, doc.write(allocator));
    }

    // Anchor names: `setAnchor` refuses what YAML cannot spell, and a name
    // set directly on the node is refused when written.
    var doc = Document.init(allocator);
    defer doc.deinit();
    doc.root = try doc.createScalar("v", .plain);
    for ([_][]const u8{ "", "a b", "a,b", "a\x01", "\xff", "\u{FEFF}a", "a\u{0090}" }) |name| {
        try testing.expectError(error.InvalidSyntax, doc.setAnchor(doc.root.?, name));
        doc.root.?.anchor = name;
        try testing.expectError(error.InvalidSyntax, doc.write(allocator));
    }
    try doc.setAnchor(doc.root.?, "a:b\u{00E9}");
    const out = try doc.write(allocator);
    defer allocator.free(out);
    try testing.expectEqualStrings("&a:b\u{00E9} v\n", out);
}

test "output avoids forms libfyaml misreads" {
    const allocator = testing.allocator;

    // Both are valid YAML that yayl reads correctly, but libfyaml fails
    // a root block scalar with properties unless it follows `---` on the
    // marker line, and reads a plain `:a` after properties in a flow
    // collection as a value indicator.
    {
        var doc = Document.init(allocator);
        defer doc.deinit();
        doc.root = try doc.createScalar("a\nb", .literal);
        try doc.setAnchor(doc.root.?, "r");
        const out = try doc.write(allocator);
        defer allocator.free(out);
        try testing.expectEqualStrings("--- &r |-\na\nb\n", out);
    }
    {
        var doc = Document.init(allocator);
        defer doc.deinit();
        doc.root = try doc.createSequence();
        doc.root.?.data.sequence.style = .flow;
        const item = try doc.createScalar(":a", .plain);
        try doc.setAnchor(item, "r");
        try doc.sequenceAppend(doc.root.?, item);
        try doc.sequenceAppend(doc.root.?, try doc.createScalar("z", .plain));
        const out = try doc.write(allocator);
        defer allocator.free(out);
        try testing.expectEqualStrings("[&r ':a', z]\n", out);
    }
}

test "a tag is written with the document's own handles, and escaped" {
    const allocator = testing.allocator;

    // The reader decodes `%XX` in a tag suffix, and the emitter wrote the
    // decoded bytes back raw: a merged, moved or re-emitted node tagged
    // `!!str%0Aadmin:%20true` wrote a line break and a new key into the
    // document.
    const input = "base: &b\n  role: !!str%0Aadmin:%20true user\napp:\n  <<: *b\n  name: x\n";
    var doc = try Document.parseOpts(allocator, input, null, .{ .resolve_merge_keys = true });
    defer doc.deinit();
    const out = try doc.write(allocator);
    defer allocator.free(out);
    var back = try Document.parse(allocator, out);
    defer back.deinit();
    try testing.expect(back.pathGet(&.{"admin"}) == null);
    try testing.expectEqualStrings("tag:yaml.org,2002:str\nadmin: true", back.pathGet(&.{ "app", "role" }).?.tag.?);

    // A `%TAG` handle is used for its prefix, and a redefined `!` or `!!`
    // is not taken for the default one.
    const directed =
        \\%TAG !e! tag:example.com,2000:
        \\%TAG ! tag:local.example,2000:
        \\---
        \\a: !e!x%20y 1
        \\b: !<!raw> 2
        \\c: !!str 3
        \\
    ;
    var d2 = try Document.parse(allocator, directed);
    defer d2.deinit();
    for (d2.root.?.pairs().?) |p| try d2.markModified(p.value);
    const out2 = try d2.write(allocator);
    defer allocator.free(out2);
    var back2 = try Document.parse(allocator, out2);
    defer back2.deinit();
    try testing.expectEqualStrings("tag:example.com,2000:x y", back2.pathGet(&.{"a"}).?.tag.?);
    try testing.expectEqualStrings("!raw", back2.pathGet(&.{"b"}).?.tag.?);
    try testing.expectEqualStrings("tag:yaml.org,2002:str", back2.pathGet(&.{"c"}).?.tag.?);
}

/// A mapping whose `dropped` list holds `ranges` as given.
fn nodeWithDrops(doc: *Document, ranges: []const [2]usize) !*Node {
    const map = try doc.createMapping();
    try map.data.mapping.dropped.appendSlice(doc.pool.allocator(), ranges);
    return map;
}

fn coveredByRaw(ranges: []const [2]usize, offset: usize) bool {
    for (ranges) |d| {
        if (offset >= d[0] and offset < d[1]) return true;
    }
    return false;
}

test "the merged view of a collection's tombstones answers what the raw ranges do" {
    // `dropsOf` merges the ranges into sorted, disjoint ones and every
    // question asked of them is a binary search. Against the byte-by-byte
    // answer, for lists that overlap, nest, touch, hold empty ranges, and
    // come in any order (`dropRange` keeps them ascending by start; the
    // view sorts its own copy, so it does not depend on that).
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7061);
    const random = prng.random();
    const text = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUV";
    for (0..3000) |_| {
        var doc = Document.init(allocator);
        defer doc.deinit();
        var ranges: [8][2]usize = undefined;
        const count = random.uintLessThan(usize, ranges.len + 1);
        for (ranges[0..count]) |*d| {
            const from = random.uintLessThan(usize, text.len + 1);
            d.* = .{ from, @min(text.len, from + random.uintLessThan(usize, 12)) };
        }
        const map = try nodeWithDrops(&doc, ranges[0..count]);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var em = Emitter.init(allocator, &out);
        defer em.deinit();
        em.src = text;

        for (0..text.len + 1) |offset| {
            const covered = coveredByRaw(ranges[0..count], offset);
            try testing.expectEqual(covered, try em.dropCovers(map, offset));
            // Where the run of deleted bytes that covers it ends: the first
            // byte at or after it that no range covers.
            var end = offset;
            while (coveredByRaw(ranges[0..count], end)) end += 1;
            try testing.expectEqual(if (covered) end else null, try em.droppedEnd(map, offset));
        }
        for (0..8) |_| {
            const from = random.uintLessThan(usize, text.len + 1);
            const to = random.uintLessThan(usize, text.len + 1);
            var live: std.ArrayList(u8) = .empty;
            defer live.deinit(allocator);
            var first: ?usize = null;
            for (from..@max(from, to)) |i| {
                if (coveredByRaw(ranges[0..count], i)) continue;
                if (first == null) first = i;
                try live.append(allocator, text[i]);
            }
            out.clearRetainingCapacity();
            try em.writeGap(map, from, to);
            try testing.expectEqualStrings(live.items, out.items);
            try testing.expectEqual(first, try em.firstLiveTail(map, from, to));
        }
        // Built once, and only for a collection that has tombstones.
        try testing.expectEqual(@as(u32, @intFromBool(count > 0)), em.merged_drops.count());
    }
}

fn mergeDropsAllocating(allocator: std.mem.Allocator) !void {
    var doc = Document.init(allocator);
    defer doc.deinit();
    const map = try nodeWithDrops(&doc, &.{ .{ 30, 40 }, .{ 2, 9 }, .{ 9, 12 }, .{ 5, 6 } });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var em = Emitter.init(allocator, &out);
    defer em.deinit();
    em.src = "0123456789012345678901234567890123456789";
    try testing.expectEqual(@as(?usize, 12), try em.droppedEnd(map, 3));
    try testing.expect(try em.dropCovers(map, 35));
    try em.writeGap(map, 0, 40);
    // `[2, 12)` and `[30, 40)` are gone: bytes 0-1 and 12-29 are left.
    try testing.expectEqualStrings("01234567890123456789", out.items);
}

test "allocation failures while merging a collection's tombstones leak nothing" {
    try std.testing.checkAllAllocationFailures(testing.allocator, mergeDropsAllocating, .{});
}

fn repeatStr(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        @setEvalBranchQuota(1000 + 2 * n);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}
