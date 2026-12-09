//! Generic value runtime.
//!
//! A schema-free, tagged `Value` for data-oriented YAML work, with
//! conversions in both directions: `parseToValue` (text → Value),
//! `toNode` (Value → document tree), `nodeToValue` (tree → Value), and
//! Zig-native `fromZig`/`toZig` for structs, optionals, enums, slices
//! and scalars via comptime reflection.
//!
//! Ownership: functions returning `Value` allocate a complete owned
//! tree through the caller's allocator; release it with `freeValue`.
//! `toZig` results own their slice storage and are released with
//! `deinitZig`. `toNode` copies all retained data into the document pool.
//!
//! Plain scalar typing delegates to the library's YAML 1.2 core-schema
//! resolver (see `document.resolveCoreTag`); quoted scalars remain strings.
//! Floats are represented as `f64`, so their exact source spelling is
//! not retained.

const std = @import("std");
const diag_mod = @import("diag.zig");
const document_mod = @import("document.zig");
const token_mod = @import("token.zig");

const Document = document_mod.Document;
const Node = document_mod.Node;
const ScalarStyle = token_mod.ScalarStyle;

/// A parsed, untyped YAML value.
pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    /// Integers beyond i64 keep their text (no silent loss).
    bigint: []const u8,
    float: f64,
    string: []const u8,
    /// Spelled as the node model spells it: the spec's node kinds are
    /// scalar, sequence and mapping (3.2.1.1).
    sequence: []const Value,
    mapping: []const Pair,

    /// One key/value pair of a mapping (spec 3.2.1.1).
    pub const Pair = struct { key: []const u8, value: Value };

    /// The value of the first entry with `key`, by a linear scan (see
    /// `Node.lookup`).
    pub fn get(self: Value, key: []const u8) ?Value {
        if (self != .mapping) return null;
        for (self.mapping) |m| {
            if (std.mem.eql(u8, m.key, key)) return m.value;
        }
        return null;
    }

    pub fn at(self: Value, index: usize) ?Value {
        if (self != .sequence) return null;
        if (index >= self.sequence.len) return null;
        return self.sequence[index];
    }
};

/// Conversion failures (`TypeMismatch`, `UnsupportedType`) and OOM,
/// plus the library's whole `YamlError` vocabulary: parse failures
/// keep their identity (bad UTF-8 input is `InvalidUtf8`, not a
/// generic syntax error).
pub const Error = error{ TypeMismatch, UnsupportedType, OutOfMemory, LimitExceeded, WouldCycle } || diag_mod.YamlError;

/// Bounds on how much one conversion may materialise.
///
/// Conversion expands aliases by copying, so output size is not bounded
/// by input size: a document of N nesting levels that each alias the
/// level above M times converts to M^N values. 194 bytes reaches ~19.5k
/// values at 6x5; 10x10 is 10^10. The parse and document layers are not
/// affected — an alias stays a single node there, and nesting is capped
/// at 200 — so this bound exists only where the copying happens.
pub const Limits = struct {
    /// Maximum Values one conversion may produce, counting every scalar,
    /// sequence slot and mapping entry. Conversion stops with
    /// `error.LimitExceeded` on the value that would exceed it.
    max_values: usize = 1 << 20,

    /// Maximum bytes of text one conversion may copy: every string,
    /// big integer and mapping key. `Value` holds its strings, so an
    /// expanded alias copies them each time -- and the value budget
    /// cannot see that: one 64 KiB anchored string behind four levels of
    /// ten aliases is only 10^4 Values, but 640 MiB of copies from a
    /// 65 KiB input. Conversion stops with `error.LimitExceeded` on the
    /// text that would exceed it. The default matches the input limit
    /// (`max_input_bytes`): a document without aliases never copies more
    /// text than it holds.
    max_bytes: usize = 64 << 20,

    /// Deepest nesting one conversion will descend before returning
    /// `error.NestingTooDeep`.
    ///
    /// Conversion is recursive, so this bounds native stack use, and it
    /// is a separate concern from `max_values`: a linear chain of N
    /// nested collections is only N values but N frames deep, so the
    /// value budget cannot stand in for it. Two things reach it: a tree
    /// built through `createSequence`/`sequenceAppend` or `toNode`,
    /// which nothing caps; and an alias naming an *enclosing* anchor
    /// (`&a [*a]`, eight bytes, parses), which is a cycle of unbounded
    /// depth — `max_nesting` bounds syntactic nesting, not the alias
    /// graph. So this matters for parsed input too. Unbounded recursion
    /// here is a stack overflow rather than a typed error.
    ///
    /// 1000, alongside `Emitter.max_depth`, though the two are not
    /// interchangeable: the emitter charges up to two extra levels and
    /// so admits up to two fewer.
    max_depth: usize = 1000,

    /// No bound. Only for input you produced yourself.
    ///
    /// This lifts the depth bound as well, which re-arms the stack
    /// overflow it exists to prevent: a deep enough tree aborts the
    /// process instead of returning an error. To lift only the value
    /// budget, set `max_values` and leave `max_depth` alone.
    pub const unlimited: Limits = .{
        .max_values = std.math.maxInt(usize),
        .max_bytes = std.math.maxInt(usize),
        .max_depth = std.math.maxInt(usize),
    };
};

/// Parse the first document of `input` into a Value, under the default
/// `Limits`. Parse failures keep their real error (`InvalidUtf8`,
/// `InvalidSyntax`, ...).
pub fn parseToValue(allocator: std.mem.Allocator, input: []const u8) Error!Value {
    return parseToValueLimited(allocator, input, .{});
}

/// `parseToValue` with an explicit expansion bound.
pub fn parseToValueLimited(allocator: std.mem.Allocator, input: []const u8, limits: Limits) Error!Value {
    var doc = try document_mod.Document.parse(allocator, input);
    defer doc.deinit();
    const root = doc.root orelse return .null;
    return nodeToValueLimited(allocator, root, limits);
}

/// `parseToValueResolved` under the default `Limits`.
pub fn parseToValueResolved(allocator: std.mem.Allocator, input: []const u8) Error!Value {
    return parseToValueResolvedLimited(allocator, input, .{});
}

/// `parseToValue` with YAML 1.1 merge keys (`<<`) resolved before the
/// conversion, under an explicit expansion bound. The document is parsed
/// with `ParseOptions.resolve_merge_keys` and is not returned, so this is
/// the read-only route; a caller that already holds a `Document` should
/// call `Document.resolveMergeKeys` instead. Parse failures keep their
/// real error, and an invalid or recursive merge surfaces as
/// `error.InvalidMergeKey` / `error.MergeKeyRecursive`.
///
/// Merge resolution can amplify far beyond the input, so this path needs
/// the same bound the non-merge one has.
pub fn parseToValueResolvedLimited(allocator: std.mem.Allocator, input: []const u8, limits: Limits) Error!Value {
    var doc = try document_mod.Document.parseOpts(allocator, input, null, .{ .resolve_merge_keys = true });
    defer doc.deinit();
    const root = doc.root orelse return .null;
    return nodeToValueLimited(allocator, root, limits);
}

/// Convert a document subtree into a Value under the default `Limits`.
/// Strings are duplicated into `allocator`; the tree is untouched.
pub fn nodeToValue(allocator: std.mem.Allocator, node: *const Node) Error!Value {
    return nodeToValueLimited(allocator, node, .{});
}

/// `nodeToValue` with an explicit expansion bound. Pass
/// `Limits.unlimited` only for input you produced yourself.
pub fn nodeToValueLimited(allocator: std.mem.Allocator, node: *const Node, limits: Limits) Error!Value {
    var budget: Budget = .{ .remaining = limits.max_values, .bytes = limits.max_bytes, .max_depth = limits.max_depth };
    return convert(allocator, node, &budget);
}

/// What one conversion has left to spend: Values it may still produce,
/// and how deep the walk currently is. Both bounds are checked on entry
/// to `convert`, so either error names the value that would have
/// exceeded it rather than firing after the work is done.
const Budget = struct {
    remaining: usize,
    /// Bytes of text it may still copy.
    bytes: usize,
    depth: usize = 0,
    max_depth: usize,

    /// One unit per Value produced.
    fn charge(self: *Budget) Error!void {
        if (self.remaining == 0) return error.LimitExceeded;
        self.remaining -= 1;
    }

    /// The length of text about to be copied (a scalar's, a key's).
    fn chargeBytes(self: *Budget, n: usize) Error!void {
        if (n > self.bytes) return error.LimitExceeded;
        self.bytes -= n;
    }

    /// Open one nesting level, or fail. Paired with `leave`.
    fn enter(self: *Budget) Error!void {
        if (self.depth >= self.max_depth) return error.NestingTooDeep;
        self.depth += 1;
    }

    fn leave(self: *Budget) void {
        // Every caller pairs this with `enter` through `defer`, which
        // holds on the error path too. An unpaired call would wrap.
        std.debug.assert(self.depth > 0);
        self.depth -= 1;
    }
};

fn convert(allocator: std.mem.Allocator, node: *const Node, b: *Budget) Error!Value {
    try b.charge();
    try b.enter();
    defer b.leave();
    const cur = node.resolveAlias();
    // `!!seq 42`, `!!int [1]`: the tag says one kind and the node is
    // another, as with `!!int abc` (see `taggedScalarToValue`).
    if (document_mod.tagContradictsKind(cur)) return error.TypeMismatch;
    switch (cur.data) {
        .scalar => |sc| {
            // At most the text is copied (a string or a bigint's digits).
            try b.chargeBytes(sc.value.len);
            return taggedScalarToValue(allocator, cur);
        },
        .alias => unreachable, // resolveAlias never returns alias
        .sequence => |sq| {
            var out = try allocator.alloc(Value, sq.items.items.len);
            var filled: usize = 0;
            errdefer {
                for (out[0..filled]) |item| freeValue(allocator, item);
                allocator.free(out);
            }
            for (sq.items.items, 0..) |item, i| {
                out[i] = try convert(allocator, item, b);
                filled = i + 1;
            }
            return .{ .sequence = out };
        },
        .mapping => |m| {
            var out = try allocator.alloc(Value.Pair, m.pairs.items.len);
            var filled: usize = 0;
            errdefer {
                for (out[0..filled]) |memb| {
                    allocator.free(memb.key);
                    freeValue(allocator, memb.value);
                }
                allocator.free(out);
            }
            for (m.pairs.items, 0..) |p, i| {
                const k = p.key.resolveAlias();
                const key_text = switch (k.data) {
                    .scalar => |ks| ks.value,
                    else => return error.TypeMismatch,
                };
                try b.chargeBytes(key_text.len);
                const key_copy = try allocator.dupe(u8, key_text);
                errdefer allocator.free(key_copy);
                out[i] = .{
                    .key = key_copy,
                    .value = try convert(allocator, p.value, b),
                };
                filled = i + 1;
            }
            return .{ .mapping = out };
        },
    }
}

/// Interpret a scalar node, honouring an explicit core tag.
///
/// `!!str 42` is a string and `!!int '7'` an integer: the tag is an
/// assertion about the value, so it outranks both the plain-scalar
/// resolution and the quoting style. A tag whose text is not spelled as
/// the type it claims (`!!int abc`, `!!int 0b101`) is
/// `error.TypeMismatch` -- the document says one thing and means another,
/// and silently returning a string would hide that. Untagged scalars,
/// and scalars carrying a non-core tag, resolve exactly as before.
fn taggedScalarToValue(allocator: std.mem.Allocator, node: *const Node) Error!Value {
    const t = document_mod.scalarCoreTag(node) orelse return error.TypeMismatch;
    return typedScalar(allocator, node.data.scalar.value, t);
}

/// A scalar's text as a Value of core type `t`, which it is spelled as
/// (`document.coreTextFits`). Tagged or not, an integer too wide for
/// `i64` keeps its exact digits as `.bigint`: tagging a big number says
/// more about it, so it must not be less capable.
fn typedScalar(allocator: std.mem.Allocator, text: []const u8, t: document_mod.CoreTag) Error!Value {
    return switch (t) {
        .null => .null,
        .bool => .{ .bool = text[0] == 't' or text[0] == 'T' },
        .int => if (document_mod.parseCoreInt(text)) |i| .{ .int = i } else .{ .bigint = try allocator.dupe(u8, text) },
        // Every text the core float grammar accepts parses; the error is
        // a guard, not a path.
        .float => .{ .float = document_mod.parseCoreFloat(text) orelse return error.TypeMismatch },
        .str => .{ .string = try allocator.dupe(u8, text) },
    };
}

/// Interpret a scalar's text under its style (core schema: only plain
/// scalars get typed). Ignores any explicit tag on the node; conversion
/// goes through `taggedScalarToValue`, which does not.
pub fn scalarToValue(allocator: std.mem.Allocator, text: []const u8, style: ScalarStyle) Error!Value {
    return typedScalar(allocator, text, document_mod.resolveCoreTag(text, style));
}

/// Materialize a Value as a document tree node (owned by `doc`).
pub fn toNode(doc: *Document, value: Value) Error!*Node {
    switch (value) {
        .null => return doc.createScalar("", .plain),
        .bool => |b| return doc.createScalar(if (b) "true" else "false", .plain),
        .int => |i| {
            var buf: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
            return doc.createScalar(text, .plain);
        },
        .bigint => |t| return doc.createScalar(t, .plain),
        .float => |f| {
            if (std.math.isNan(f)) return doc.createScalar(".nan", .plain);
            if (std.math.isPositiveInf(f)) return doc.createScalar(".inf", .plain);
            if (std.math.isNegativeInf(f)) return doc.createScalar("-.inf", .plain);
            // A float must round-trip as a FLOAT. `{d}` is the historical
            // form, but it renders `1.0` as "1" and `-0.0` as "-0", both
            // of which are YAML *integers* -- so an integral float came
            // back as an int and `toZig` into an `f64` failed. Full
            // decimal is also unbounded (1e300 is 301 digits), which is
            // what made the old [64]u8 + `catch unreachable` panic.
            // Every finite f64 fits the 512-byte decimal buffer (the
            // longest, 5e-324, is 326 bytes); the scientific fallback is a
            // bounded guard against a future formatter change.
            var decimal: [512]u8 = undefined;
            var scientific: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&decimal, "{d}", .{f}) catch
                std.fmt.bufPrint(&scientific, "{e}", .{f}) catch unreachable;
            // Add a fractional part when the form would otherwise read
            // back as an integer. `out` is separate: formatting into the
            // buffer `text` already points at would alias.
            var out: [514]u8 = undefined;
            const value_text = if (std.mem.indexOfAny(u8, text, ".eE") == null)
                std.fmt.bufPrint(&out, "{s}.0", .{text}) catch unreachable
            else
                text;
            return doc.createScalar(value_text, .plain);
        },
        .string => |s| return doc.createScalar(s, .any),
        .sequence => |items| {
            const seq = try doc.createSequence();
            for (items) |item| {
                try doc.sequenceAppend(seq, try toNode(doc, item));
            }
            return seq;
        },
        .mapping => |members| {
            const map = try doc.createMapping();
            for (members) |m| {
                try doc.mappingAppend(map, try doc.createScalar(m.key, .any), try toNode(doc, m.value));
            }
            return map;
        },
    }
}

// ----------------------------------------------------------------------
// Zig-native conversion
// ----------------------------------------------------------------------

/// The value type of a string-keyed std map, or null for anything else.
///
/// A YAML mapping with keys known only at runtime — a `labels:` block, a
/// `matrix:` of arbitrary names — has no struct to convert into, and
/// before this it had no typed path at all. Recognized by shape rather
/// than by name so all four std spellings work:
/// `StringHashMap`, `StringHashMapUnmanaged`, `StringArrayHashMap` and
/// `StringArrayHashMapUnmanaged`. The array variants keep insertion
/// order, which is usually what you want for YAML.
fn StringMapValue(comptime T: type) ?type {
    if (@typeInfo(T) != .@"struct") return null;
    if (!@hasDecl(T, "KV")) return null;
    const kv = @typeInfo(T.KV);
    if (kv != .@"struct") return null;
    var value_type: ?type = null;
    inline for (kv.@"struct".field_names, kv.@"struct".field_types) |field_name, FieldType| {
        if (std.mem.eql(u8, field_name, "key")) {
            if (FieldType != []const u8) return null;
        } else if (std.mem.eql(u8, field_name, "value")) {
            value_type = FieldType;
        } else return null;
    }
    return value_type;
}

/// Managed maps carry their allocator; unmanaged ones take it per call.
fn mapIsManaged(comptime T: type) bool {
    return @hasField(T, "allocator");
}

fn emptyMap(comptime T: type, allocator: std.mem.Allocator) T {
    return if (comptime mapIsManaged(T)) T.init(allocator) else .empty;
}

fn mapPut(comptime T: type, map: *T, allocator: std.mem.Allocator, key: []const u8, value: anytype) Error!void {
    if (comptime mapIsManaged(T)) return map.put(key, value);
    return map.put(allocator, key, value);
}

/// Release a converted map: every duplicated key, every converted
/// value, then the map's own storage.
fn deinitStringMap(comptime T: type, allocator: std.mem.Allocator, map: *T) void {
    const V = comptime StringMapValue(T).?;
    var it = map.iterator();
    while (it.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        deinitZig(V, allocator, entry.value_ptr.*);
    }
    if (comptime mapIsManaged(T)) map.deinit() else map.deinit(allocator);
}

/// Convert a Value into a Zig value of type `T`, allocating through
/// `allocator`. Supported: bool, all int/float widths, `?T`, enums
/// (by name), slices of T, arrays, and structs (by field name; missing
/// non-optional fields are `error.TypeMismatch`).
///
/// All slice storage in the returned value is owned by the caller,
/// including slice-valued struct defaults. Release it with `deinitZig`
/// using the same allocator.
pub fn toZig(comptime T: type, allocator: std.mem.Allocator, value: Value) Error!T {
    const info = @typeInfo(T);
    switch (info) {
        .bool => switch (value) {
            .bool => |b| return b,
            else => return error.TypeMismatch,
        },
        .int => switch (value) {
            .int => |i| return std.math.cast(T, i) orelse error.TypeMismatch,
            .bigint => |t| {
                // A hand-built Value is held to the core spelling too:
                // base 0 would also take `0b1` and `1_000`.
                if (document_mod.resolveCoreTag(t, .plain) != .int) return error.TypeMismatch;
                return std.fmt.parseInt(T, t, 0) catch error.TypeMismatch;
            },
            else => return error.TypeMismatch,
        },
        .float => {
            // A value the type cannot hold is a mismatch, as for an int
            // that does not fit (`toZig(u8, 256)`), not an infinity: only
            // an infinity stays one. A `.bigint` is an integer too.
            const wide: f64 = switch (value) {
                .int => |i| @floatFromInt(i),
                .float => |f| f,
                .bigint => |t| blk: {
                    if (document_mod.resolveCoreTag(t, .plain) != .int) return error.TypeMismatch;
                    break :blk document_mod.parseCoreFloat(t) orelse return error.TypeMismatch;
                },
                else => return error.TypeMismatch,
            };
            const out: T = @floatCast(wide);
            if (std.math.isInf(out) and !(value == .float and std.math.isInf(wide))) return error.TypeMismatch;
            return out;
        },
        .optional => |opt| {
            if (value == .null) return null;
            return try toZig(opt.child, allocator, value);
        },
        .@"enum" => |en| switch (value) {
            .string => |s| {
                inline for (en.field_names, en.field_values) |field_name, field_value| {
                    if (std.mem.eql(u8, field_name, s)) {
                        return @fromBackingInt(@intCast(field_value));
                    }
                }
                return error.TypeMismatch;
            },
            else => return error.TypeMismatch,
        },
        .pointer => |ptr| {
            if (ptr.size == .slice) {
                if (ptr.child == u8) {
                    switch (value) {
                        .string => |s| {
                            // `[:0]const u8` and friends: the sentinel
                            // follows the text.
                            if (comptime ptr.sentinel()) |z| {
                                if (std.mem.indexOfScalar(u8, s, z) != null) return error.TypeMismatch;
                                const out = try allocator.allocSentinel(u8, s.len, z);
                                @memcpy(out, s);
                                return out;
                            }
                            return try allocator.dupe(u8, s);
                        },
                        else => return error.TypeMismatch,
                    }
                }
                switch (value) {
                    .sequence => |items| {
                        const out = if (comptime ptr.sentinel()) |z|
                            try allocator.allocSentinel(ptr.child, items.len, z)
                        else
                            try allocator.alloc(ptr.child, items.len);
                        var filled: usize = 0;
                        errdefer {
                            for (out[0..filled]) |item| deinitZig(ptr.child, allocator, item);
                            allocator.free(out);
                        }
                        for (items, 0..) |item, i| {
                            out[i] = try toZig(ptr.child, allocator, item);
                            filled = i + 1;
                        }
                        return out;
                    },
                    else => return error.TypeMismatch,
                }
            }
            if (ptr.size == .one) {
                // Symmetry with `fromZig`, which already serialized a
                // `*T` by dereferencing it.
                const out = try allocator.create(ptr.child);
                errdefer allocator.destroy(out);
                out.* = try toZig(ptr.child, allocator, value);
                return out;
            }
            return error.UnsupportedType;
        },
        .@"union" => |un| {
            if (un.tag_type == null) return error.UnsupportedType;
            // Externally tagged, as JSON does it: exactly one entry,
            // whose key is the active field's name.
            const members = switch (value) {
                .mapping => |m| m,
                else => return error.TypeMismatch,
            };
            if (members.len != 1) return error.TypeMismatch;
            inline for (un.field_names, un.field_types) |field_name, FieldType| {
                if (std.mem.eql(u8, field_name, members[0].key)) {
                    // Written as null by `fromZig`; anything else is data
                    // the field has nowhere to keep.
                    if (FieldType == void) {
                        if (members[0].value != .null) return error.TypeMismatch;
                        return @unionInit(T, field_name, {});
                    }
                    return @unionInit(T, field_name, try toZig(FieldType, allocator, members[0].value));
                }
            }
            return error.TypeMismatch;
        },
        .array => |arr| switch (value) {
            .sequence => |items| {
                if (items.len != arr.len) return error.TypeMismatch;
                var out: T = undefined;
                if (comptime arr.len == 0) return out;
                var filled: usize = 0;
                errdefer for (out[0..filled]) |item| deinitZig(arr.child, allocator, item);
                for (items, 0..) |item, i| {
                    out[i] = try toZig(arr.child, allocator, item);
                    filled = i + 1;
                }
                return out;
            },
            else => return error.TypeMismatch,
        },
        .@"struct" => switch (value) {
            .mapping => |members| {
                if (comptime StringMapValue(T)) |V| {
                    var map = emptyMap(T, allocator);
                    errdefer deinitStringMap(T, allocator, &map);
                    for (members) |m| {
                        // First key wins, matching `Node.lookup`. YAML
                        // permits duplicates and this library keeps
                        // them, so a map has to choose; silently
                        // preferring the last would disagree with every
                        // other read path.
                        if (map.contains(m.key)) continue;
                        const key = try allocator.dupe(u8, m.key);
                        errdefer allocator.free(key);
                        const converted = try toZig(V, allocator, m.value);
                        errdefer deinitZig(V, allocator, converted);
                        try mapPut(T, &map, allocator, key, converted);
                    }
                    return map;
                }
                return toZigStruct(T, allocator, members);
            },
            else => return error.TypeMismatch,
        },
        else => return error.UnsupportedType,
    }
}

/// Release all allocations produced by `toZig(T, allocator, ...)`.
pub fn deinitZig(comptime T: type, allocator: std.mem.Allocator, value: T) void {
    switch (@typeInfo(T)) {
        .optional => |opt| if (value) |item| deinitZig(opt.child, allocator, item),
        .pointer => |ptr| {
            if (ptr.size == .one) {
                deinitZig(ptr.child, allocator, value.*);
                allocator.destroy(value);
                return;
            }
            if (ptr.size != .slice) return;
            if (ptr.child != u8) {
                for (value) |item| deinitZig(ptr.child, allocator, item);
            }
            allocator.free(value);
        },
        .array => |arr| {
            for (value) |item| deinitZig(arr.child, allocator, item);
        },
        .@"union" => |un| {
            if (un.tag_type == null) return;
            inline for (un.field_names, un.field_types) |field_name, FieldType| {
                if (value == @field(std.meta.Tag(T), field_name)) {
                    return deinitZig(FieldType, allocator, @field(value, field_name));
                }
            }
        },
        .@"struct" => |st| {
            if (comptime StringMapValue(T) != null) {
                var copy = value;
                deinitStringMap(T, allocator, &copy);
                return;
            }
            inline for (st.field_names, st.field_types, st.field_attrs) |field_name, FieldType, attrs| {
                // A `comptime` field was never allocated (see `toZigStruct`).
                if (comptime !attrs.@"comptime") deinitZig(FieldType, allocator, @field(value, field_name));
            }
        },
        else => {},
    }
}

/// `[N]u8` or `[N:s]u8`: what a string literal points at.
fn isByteArray(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => |arr| arr.child == u8,
        else => false,
    };
}

/// Duplicate allocation-bearing Zig values so defaults returned by
/// `toZig` follow the same ownership rule as parsed fields.
fn cloneZig(comptime T: type, allocator: std.mem.Allocator, value: T) Error!T {
    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (value) |item| return try cloneZig(opt.child, allocator, item);
            return null;
        },
        .pointer => |ptr| {
            if (ptr.size == .one) {
                const out = try allocator.create(ptr.child);
                errdefer allocator.destroy(out);
                out.* = try cloneZig(ptr.child, allocator, value.*);
                return out;
            }
            if (ptr.size != .slice) return value;
            const out = if (comptime ptr.sentinel()) |z|
                try allocator.allocSentinel(ptr.child, value.len, z)
            else
                try allocator.alloc(ptr.child, value.len);
            var filled: usize = 0;
            errdefer {
                for (out[0..filled]) |item| deinitZig(ptr.child, allocator, item);
                allocator.free(out);
            }
            for (value, 0..) |item, i| {
                out[i] = try cloneZig(ptr.child, allocator, item);
                filled = i + 1;
            }
            return out;
        },
        .array => |arr| {
            var out: T = undefined;
            if (comptime arr.len == 0) return out;
            var filled: usize = 0;
            errdefer for (out[0..filled]) |item| deinitZig(arr.child, allocator, item);
            for (value, 0..) |item, i| {
                out[i] = try cloneZig(arr.child, allocator, item);
                filled = i + 1;
            }
            return out;
        },
        .@"union" => |un| {
            if (un.tag_type == null) return value;
            inline for (un.field_names, un.field_types) |field_name, FieldType| {
                if (value == @field(std.meta.Tag(T), field_name)) {
                    if (FieldType == void) return value;
                    return @unionInit(T, field_name, try cloneZig(FieldType, allocator, @field(value, field_name)));
                }
            }
            return value;
        },
        .@"struct" => |st| {
            if (comptime StringMapValue(T)) |V| {
                var out = emptyMap(T, allocator);
                errdefer deinitStringMap(T, allocator, &out);
                var it = value.iterator();
                while (it.next()) |entry| {
                    const key = try allocator.dupe(u8, entry.key_ptr.*);
                    errdefer allocator.free(key);
                    const cloned = try cloneZig(V, allocator, entry.value_ptr.*);
                    errdefer deinitZig(V, allocator, cloned);
                    try mapPut(T, &out, allocator, key, cloned);
                }
                return out;
            }
            var out: T = value;
            var initialized: [st.field_names.len]bool = @splat(false);
            errdefer {
                inline for (st.field_names, st.field_types, 0..) |field_name, FieldType, i| {
                    if (initialized[i]) deinitZig(FieldType, allocator, @field(out, field_name));
                }
            }
            inline for (st.field_names, st.field_types, st.field_attrs, 0..) |field_name, FieldType, attrs, i| {
                // A `comptime` field is fixed by the type; there is
                // nothing to copy.
                if (comptime !attrs.@"comptime") {
                    @field(out, field_name) = try cloneZig(FieldType, allocator, @field(value, field_name));
                    initialized[i] = true;
                }
            }
            return out;
        },
        else => return value,
    }
}

/// Struct arm of `toZig`: fields matched by name; defaults and
/// optionals honored; a missing required field is `TypeMismatch`.
fn toZigStruct(comptime T: type, allocator: std.mem.Allocator, members: []const Value.Pair) Error!T {
    const st = @typeInfo(T).@"struct";
    var out: T = undefined;
    var initialized: [st.field_names.len]bool = @splat(false);
    errdefer {
        inline for (st.field_names, st.field_types, 0..) |field_name, FieldType, i| {
            if (initialized[i]) deinitZig(FieldType, allocator, @field(out, field_name));
        }
    }

    inline for (st.field_names, st.field_types, st.field_attrs, 0..) |field_name, FieldType, attrs, i| {
        // A `comptime` field is fixed by the type; there is nothing to
        // read into it.
        if (comptime attrs.@"comptime") continue;
        var found = false;
        for (members) |m| {
            if (std.mem.eql(u8, m.key, field_name)) {
                @field(out, field_name) = try toZig(FieldType, allocator, m.value);
                initialized[i] = true;
                found = true;
                break;
            }
        }
        if (!found) {
            if (attrs.defaultValue(FieldType)) |d| {
                @field(out, field_name) = try cloneZig(FieldType, allocator, d);
            } else if (@typeInfo(FieldType) == .optional) {
                @field(out, field_name) = null;
            } else {
                return error.TypeMismatch;
            }
            initialized[i] = true;
        }
    }
    return out;
}

/// Build a fully owned Value from a Zig value. Strings, enum names,
/// sequence items, member storage, and field names are duplicated through
/// `allocator`; release the result with `freeValue` using the same allocator.
pub fn fromZig(allocator: std.mem.Allocator, value: anytype) Error!Value {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    switch (info) {
        .bool => return .{ .bool = value },
        .int => |int_info| {
            if (std.math.cast(i64, value)) |i| return .{ .int = i };
            // Wider than i64 -- a byte count, a hash, a snowflake id.
            // `Value.bigint` exists precisely so the exact digits
            // survive; failing here would lose data the type can hold.
            var buf: [int_info.bits / 3 + 3]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
            return .{ .bigint = try allocator.dupe(u8, text) };
        },
        .comptime_int => {
            if (value >= std.math.minInt(i64) and value <= std.math.maxInt(i64)) {
                return .{ .int = value };
            }
            return .{ .bigint = try allocator.dupe(u8, std.fmt.comptimePrint("{d}", .{value})) };
        },
        .float, .comptime_float => return .{ .float = @floatCast(value) },
        .optional => return if (value) |v| fromZig(allocator, v) else .null,
        // A non-exhaustive enum's unnamed values have no name to write
        // (`@tagName` would be illegal behaviour on them).
        .@"enum" => return .{ .string = try allocator.dupe(u8, std.enums.tagName(T, value) orelse return error.TypeMismatch) },
        .pointer => |ptr| {
            // A string literal (`*const [N:0]u8`) is a string, not a
            // sequence of bytes.
            if (ptr.size == .one and comptime isByteArray(ptr.child)) {
                return .{ .string = try allocator.dupe(u8, value) };
            }
            if (ptr.size == .slice) {
                if (ptr.child == u8) return .{ .string = try allocator.dupe(u8, value) };
                const out = try allocator.alloc(Value, value.len);
                var filled: usize = 0;
                errdefer {
                    for (out[0..filled]) |item| freeValue(allocator, item);
                    allocator.free(out);
                }
                for (value, 0..) |item, i| {
                    out[i] = try fromZig(allocator, item);
                    filled = i + 1;
                }
                return .{ .sequence = out };
            }
            if (ptr.size == .one) return fromZig(allocator, value.*);
            return error.UnsupportedType;
        },
        .array => |arr| {
            const out = try allocator.alloc(Value, arr.len);
            var filled: usize = 0;
            errdefer {
                for (out[0..filled]) |item| freeValue(allocator, item);
                allocator.free(out);
            }
            for (value, 0..) |item, i| {
                out[i] = try fromZig(allocator, item);
                filled = i + 1;
            }
            return .{ .sequence = out };
        },
        .@"union" => |un| {
            if (un.tag_type == null) return error.UnsupportedType;
            // Externally tagged: one entry keyed by the active field.
            const members = try allocator.alloc(Value.Pair, 1);
            errdefer allocator.free(members);
            inline for (un.field_names, un.field_types) |field_name, FieldType| {
                if (value == @field(std.meta.Tag(T), field_name)) {
                    const key = try allocator.dupe(u8, field_name);
                    errdefer allocator.free(key);
                    const inner: Value = if (FieldType == void)
                        .null
                    else
                        try fromZig(allocator, @field(value, field_name));
                    members[0] = .{ .key = key, .value = inner };
                    return .{ .mapping = members };
                }
            }
            unreachable; // a tagged union is always one of its fields
        },
        .@"struct" => |st| {
            if (comptime StringMapValue(T) != null) {
                const members = try allocator.alloc(Value.Pair, value.count());
                var filled: usize = 0;
                errdefer {
                    for (members[0..filled]) |m| {
                        allocator.free(m.key);
                        freeValue(allocator, m.value);
                    }
                    allocator.free(members);
                }
                var it = value.iterator();
                while (it.next()) |entry| {
                    const key = try allocator.dupe(u8, entry.key_ptr.*);
                    errdefer allocator.free(key);
                    members[filled] = .{ .key = key, .value = try fromZig(allocator, entry.value_ptr.*) };
                    filled += 1;
                }
                return .{ .mapping = members };
            }
            const members = try allocator.alloc(Value.Pair, st.field_names.len);
            var filled: usize = 0;
            errdefer {
                for (members[0..filled]) |m| {
                    allocator.free(m.key);
                    freeValue(allocator, m.value);
                }
                allocator.free(members);
            }
            inline for (st.field_names, 0..) |field_name, i| {
                const key = try allocator.dupe(u8, field_name);
                errdefer allocator.free(key);
                members[i] = .{ .key = key, .value = try fromZig(allocator, @field(value, field_name)) };
                filled = i + 1;
            }
            return .{ .mapping = members };
        },
        .null => return .null,
        else => return error.UnsupportedType,
    }
}

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

test "parse to value and inspect" {
    const v = try parseToValue(testing.allocator,
        \\name: yayl
        \\count: 3
        \\ratio: 2.5
        \\enabled: true
        \\tags: [a, b]
        \\note: "42"
        \\missing: ~
        \\
    );
    defer freeValue(testing.allocator, v);
    try testing.expectEqualStrings("yayl", v.get("name").?.string);
    try testing.expectEqual(@as(i64, 3), v.get("count").?.int);
    try testing.expectEqual(@as(f64, 2.5), v.get("ratio").?.float);
    try testing.expect(v.get("enabled").?.bool);
    try testing.expectEqual(@as(usize, 2), v.get("tags").?.sequence.len);
    // Quoted "42" stays a string: no silent type inference.
    try testing.expectEqualStrings("42", v.get("note").?.string);
    try testing.expect(v.get("missing").? == .null);
}

test "parseToValueResolved expands merge keys" {
    const v = try parseToValueResolved(testing.allocator,
        \\base: &b { a: 1, b: 2 }
        \\use: { <<: *b, c: 3 }
        \\
    );
    defer freeValue(testing.allocator, v);
    const use = v.get("use").?;
    try testing.expectEqual(@as(i64, 1), use.get("a").?.int);
    try testing.expectEqual(@as(i64, 3), use.get("c").?.int);

    // The default parse keeps the merge key as an ordinary entry.
    const plain = try parseToValue(testing.allocator,
        \\base: &b { a: 1 }
        \\use: { <<: *b }
        \\
    );
    defer freeValue(testing.allocator, plain);
    try testing.expect(plain.get("use").?.get("<<") != null);
}

test "value round trip through the document model" {
    const v = try parseToValue(testing.allocator,
        \\server:
        \\  ports: [80, 443]
        \\
    );
    defer freeValue(testing.allocator, v);

    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    const root = try toNode(&doc, v);
    doc.root = root;
    try testing.expectEqualStrings("80", root.lookup("server").?.lookup("ports").?.items().?[0].scalarValue().?);

    const back = try nodeToValue(testing.allocator, root);
    defer freeValue(testing.allocator, back);
    try testing.expectEqual(@as(i64, 443), back.get("server").?.get("ports").?.at(1).?.int);
}

test "zig struct conversion" {
    const Config = struct {
        name: []const u8,
        replicas: u8 = 1,
        enabled: bool,
        ratio: ?f64 = null,
        mode: enum { fast, slow },
    };
    const v = try parseToValue(testing.allocator,
        \\name: api
        \\enabled: false
        \\mode: fast
        \\
    );
    defer freeValue(testing.allocator, v);

    const cfg = try toZig(Config, testing.allocator, v);
    defer deinitZig(Config, testing.allocator, cfg);
    try testing.expectEqualStrings("api", cfg.name);
    try testing.expectEqual(@as(u8, 1), cfg.replicas); // default applied
    try testing.expect(!cfg.enabled);
    try testing.expect(cfg.ratio == null);
    try testing.expectEqual(.fast, cfg.mode);

    // Type errors are loud: a string into a bool field.
    const bad = try parseToValue(testing.allocator, "enabled: notabool\n");
    defer freeValue(testing.allocator, bad);
    try testing.expectError(error.TypeMismatch, toZig(Config, testing.allocator, bad));
}

test "fromZig builds values and nodes" {
    const Point = struct { x: i32, y: i32 };
    const p = Point{ .x = 1, .y = -2 };
    const v = try fromZig(testing.allocator, p);
    try testing.expectEqual(@as(i64, -2), v.get("y").?.int);
    defer freeValue(testing.allocator, v);

    var doc = Document.init(testing.allocator);
    defer doc.deinit();
    doc.root = try toNode(&doc, v);
    const out = try doc.write(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("x: 1\ny: -2\n", out);
    // The materialized node re-parses to the same value.
    const back = try parseToValue(testing.allocator, out);
    defer freeValue(testing.allocator, back);
    try testing.expectEqual(@as(i64, 1), back.get("x").?.int);
}

test "fromZig owns strings, enum names, and slice elements" {
    const Mode = enum { fast, slow };
    const ports_storage = [_]u16{ 80, 443 };
    const Config = struct {
        name: []const u8,
        mode: Mode,
        ports: []const u16,
    };
    const input = Config{
        .name = "yayl",
        .mode = .fast,
        .ports = ports_storage[0..],
    };

    const v = try fromZig(testing.allocator, input);
    defer freeValue(testing.allocator, v);
    try testing.expectEqualStrings("yayl", v.get("name").?.string);
    try testing.expect(v.get("name").?.string.ptr != input.name.ptr);
    try testing.expectEqualStrings("fast", v.get("mode").?.string);
    try testing.expectEqual(@as(i64, 443), v.get("ports").?.at(1).?.int);
}

test "toZig owns nested allocations and cleans partial failures" {
    const Config = struct {
        names: []const []const u8,
        fallback: []const u8 = "fallback",
    };
    const good = try parseToValue(testing.allocator, "names: [one, two]\n");
    defer freeValue(testing.allocator, good);

    const cfg = try toZig(Config, testing.allocator, good);
    defer deinitZig(Config, testing.allocator, cfg);
    try testing.expectEqualStrings("two", cfg.names[1]);
    try testing.expectEqualStrings("fallback", cfg.fallback);

    const bad = try parseToValue(testing.allocator, "[one, 2]\n");
    defer freeValue(testing.allocator, bad);
    try testing.expectError(error.TypeMismatch, toZig([]const []const u8, testing.allocator, bad));
}

test "Value strings remain strings through document nodes" {
    const cases = [_][]const u8{ "42", "true", "0x1F", "null" };
    for (cases) |text| {
        var doc = Document.init(testing.allocator);
        defer doc.deinit();

        const node = try toNode(&doc, .{ .string = text });
        const back = try nodeToValue(testing.allocator, node);
        defer freeValue(testing.allocator, back);

        try testing.expect(back == .string);
        try testing.expectEqualStrings(text, back.string);
    }
}

test "bigint keeps exact text" {
    const v = try parseToValue(testing.allocator, "big: 99999999999999999999\n");
    defer freeValue(testing.allocator, v);
    const big = v.get("big").?;
    try testing.expect(big == .bigint);
    try testing.expectEqualStrings("99999999999999999999", big.bigint);
}

pub fn freeValue(allocator: std.mem.Allocator, v: Value) void {
    switch (v) {
        .string => |s| allocator.free(s),
        .bigint => |s| allocator.free(s),
        .sequence => |items| {
            for (items) |item| freeValue(allocator, item);
            allocator.free(items);
        },
        .mapping => |members| {
            for (members) |m| {
                allocator.free(m.key);
                freeValue(allocator, m.value);
            }
            allocator.free(members);
        },
        else => {},
    }
}

test "parseToValue keeps the real parse error" {
    try testing.expectError(error.InvalidUtf8, parseToValue(testing.allocator, "a: \xff\xfe\n"));
    try testing.expectError(error.InvalidSyntax, parseToValue(testing.allocator, "a: b\n  c: d\n"));
}

test "allocation failures in Zig conversions leak nothing" {
    try std.testing.checkAllAllocationFailures(testing.allocator, zigConversions, .{});
}

fn zigConversions(allocator: std.mem.Allocator) !void {
    const source = try parseToValue(allocator, "names: [one, two]\n");
    defer freeValue(allocator, source);

    const Output = struct {
        names: []const []const u8,
        fallback: []const u8 = "fallback",
    };
    const output = try toZig(Output, allocator, source);
    defer deinitZig(Output, allocator, output);

    const Mode = enum { fast, slow };
    const names = [_][]const u8{ "api", "worker" };
    const Input = struct {
        names: []const []const u8,
        mode: Mode,
    };
    const value = try fromZig(allocator, Input{ .names = names[0..], .mode = .fast });
    defer freeValue(allocator, value);
}

test "allocation failures in value round trip leak nothing" {
    try std.testing.checkAllAllocationFailures(testing.allocator, valueRoundTrip, .{});
}

fn valueRoundTrip(allocator: std.mem.Allocator) !void {
    const v = try parseToValue(allocator,
        \\server:
        \\  ports: [80, 443]
        \\name: yayl
        \\pi: 3.14
        \\
    );
    defer freeValue(allocator, v);

    var doc = Document.init(allocator);
    defer doc.deinit();
    doc.root = try toNode(&doc, v);
    const back = try nodeToValue(allocator, doc.root.?);
    defer freeValue(allocator, back);

    // fromZig with a string field: the value must own its bytes for
    // freeValue to release them.
    const label = try allocator.dupe(u8, "hi");
    defer allocator.free(label);
    const Point = struct { x: i32, label: []const u8 };
    const vp = try fromZig(allocator, Point{ .x = 1, .label = label });
    defer freeValue(allocator, vp);
}

test "float Values emit a form that reparses to the same float" {
    const allocator = testing.allocator;

    // Regression: `toNode` formatted with `{d}` into a 64-byte buffer
    // and called `unreachable` on NoSpaceLeft, so `Value{ .float = 1e300 }`
    // panicked. The same form is what a float Value re-emits as, so this
    // pins BOTH properties: no crash at any magnitude, and a round trip
    // that comes back a float with the same bits (integral floats used to
    // reparse as integers, e.g. 1.0 -> "1").
    const cases = [_]f64{
        0.0,    -0.0,
        1.0,    3.0,
        1.5,    -2.25,
        1e30,   1e300,
        -1e300, 1e-300,
        5e-324, std.math.floatMax(f64),
        0.1,    3.141592653589793,
    };
    for (cases) |f| {
        var doc = Document.init(allocator);
        defer doc.deinit();
        doc.root = try toNode(&doc, .{ .float = f });
        const text = try doc.write(allocator);
        defer allocator.free(text);

        const back = try parseToValue(allocator, text);
        defer freeValue(allocator, back);
        try testing.expect(back == .float);
        // Exact bits, not ==: -0.0 == 0.0 but they are different values,
        // and losing that distinction is part of what this pins.
        try testing.expectEqual(@as(u64, @bitCast(f)), @as(u64, @bitCast(back.float)));
    }
}

test "non-finite floats are written as YAML spells them and read back as floats" {
    // `{d}` writes them `nan`, `inf`, `-inf`: plain strings to the core
    // schema. YAML's spellings are `.nan`, `.inf` and `-.inf`.
    const allocator = testing.allocator;
    const cases = [_]struct { f: f64, text: []const u8 }{
        .{ .f = std.math.nan(f64), .text = ".nan" },
        .{ .f = std.math.inf(f64), .text = ".inf" },
        .{ .f = -std.math.inf(f64), .text = "-.inf" },
    };
    for (cases) |c| {
        var doc = Document.init(allocator);
        defer doc.deinit();
        const node = try toNode(&doc, .{ .float = c.f });
        try testing.expectEqualStrings(c.text, node.scalarValue().?);
        const back = try nodeToValue(allocator, node);
        defer freeValue(allocator, back);
        try testing.expect(back == .float);
        if (std.math.isNan(c.f)) {
            try testing.expect(std.math.isNan(back.float));
        } else {
            try testing.expectEqual(c.f, back.float);
        }
    }
}

test "allocation failures in map, union and pointer conversions leak nothing" {
    try std.testing.checkAllAllocationFailures(testing.allocator, mapUnionPointerConversions, .{});
}

fn mapUnionPointerConversions(allocator: std.mem.Allocator) !void {
    const Map = std.StringArrayHashMapUnmanaged([]const u8);
    const Choice = union(enum) { path: []const u8, port: u16, inherit: void };
    const Rich = struct {
        labels: Map,
        choice: Choice,
        boxed: *const []const u8,
        // A default is cloned, not handed out: a pointer to a slice makes
        // the clone allocate the box and then the slice.
        spare: *const []const u8 = &@as([]const u8, "spare"),
    };
    const source = try parseToValue(allocator,
        \\labels: {a: one, b: two}
        \\choice: {path: /etc/app}
        \\boxed: hello
        \\
    );
    defer freeValue(allocator, source);

    // Value to Zig: each map key and value, the union's payload, the box
    // and its slice, and the cloned default are allocated in an order
    // whose failure leaves the earlier ones for an `errdefer` to free.
    const rich = try toZig(Rich, allocator, source);
    defer deinitZig(Rich, allocator, rich);
    try testing.expectEqualStrings("hello", rich.boxed.*);
    try testing.expectEqualStrings("spare", rich.spare.*);

    // Zig to Value, the same shapes out again.
    const back = try fromZig(allocator, rich);
    defer freeValue(allocator, back);
    try testing.expectEqual(@as(usize, 4), back.mapping.len);
}

// The map a default points at. Filled at run time, so a default that is a
// pointer to it is cloned with real entries; a map default written inline
// can only be empty.
var cloned_default_source: std.StringArrayHashMapUnmanaged([]const u8) = .empty;

fn cloneMapDefault(allocator: std.mem.Allocator) !void {
    const Cfg = struct {
        name: []const u8 = "x",
        extra: *const std.StringArrayHashMapUnmanaged([]const u8) = &cloned_default_source,
    };
    const out = try toZig(Cfg, allocator, .{ .mapping = &.{} });
    defer deinitZig(Cfg, allocator, out);
    try testing.expect(out.extra != &cloned_default_source);
    try testing.expectEqualStrings("v2", out.extra.get("k2").?);
}

test "allocation failures cloning a map default leak nothing" {
    // `cloneZig` copies each key and value of a map default; a failure
    // part way through must free the copies made so far.
    const allocator = testing.allocator;
    defer cloned_default_source.deinit(allocator);
    try cloned_default_source.put(allocator, "k1", "v1");
    try cloned_default_source.put(allocator, "k2", "v2");
    try cloned_default_source.put(allocator, "k3", "v3");
    try std.testing.checkAllAllocationFailures(allocator, cloneMapDefault, .{});
}

test "a fixed array conversion that fails part way frees what it converted" {
    // Elements are converted in order; when a later one does not convert,
    // the strings made for the earlier ones must be freed.
    const allocator = testing.allocator;
    const v = try parseToValue(allocator, "[ok, {not: a string}]\n");
    defer freeValue(allocator, v);
    try testing.expectError(error.TypeMismatch, toZig([2][]const u8, allocator, v));
}

fn cloneArrayDefault(allocator: std.mem.Allocator) !void {
    const Cfg = struct { pair: [2][]const u8 = .{ "first", "second" } };
    const out = try toZig(Cfg, allocator, .{ .mapping = &.{} });
    defer deinitZig(Cfg, allocator, out);
    try testing.expectEqualStrings("second", out.pair[1]);
}

test "allocation failures cloning an array default leak nothing" {
    // The default is cloned element by element; a failure on the second
    // must free the first.
    try std.testing.checkAllAllocationFailures(testing.allocator, cloneArrayDefault, .{});
}

test "parseToValueResolved can be bounded" {
    const allocator = testing.allocator;
    // Merge resolution amplifies: the source is tiny, the resolved tree is
    // not. This path used to have no way to set or lift a bound.
    const src = "base: &b\n  a: 1\n  b: 2\nx:\n  <<: *b\n";
    try testing.expectError(
        error.LimitExceeded,
        parseToValueResolvedLimited(allocator, src, .{ .max_values = 2 }),
    );
    const v = try parseToValueResolved(allocator, src);
    defer freeValue(allocator, v);
    try testing.expect(v == .mapping);
}

// The amplification this bound exists for: each level aliases the one
// above five times, so the value count is ~5^levels while the input
// stays a few hundred bytes.
fn aliasBomb(allocator: std.mem.Allocator, levels: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "l0: &l0 [x, x, x, x, x]\n");
    for (1..levels) |i| {
        const line = try std.fmt.allocPrint(
            allocator,
            "l{d}: &l{d} [*l{d}, *l{d}, *l{d}, *l{d}, *l{d}]\n",
            .{ i, i, i - 1, i - 1, i - 1, i - 1, i - 1 },
        );
        defer allocator.free(line);
        try buf.appendSlice(allocator, line);
    }
    return buf.toOwnedSlice(allocator);
}

test "alias expansion is bounded, and the bound is configurable" {
    const allocator = std.testing.allocator;

    // Small input, enormous output: 8 levels is ~5^8 leaves from well
    // under a kilobyte of YAML.
    const bomb = try aliasBomb(allocator, 8);
    defer allocator.free(bomb);
    try std.testing.expect(bomb.len < 1024);

    // A caller-supplied bound stops it. The budget is charged per value
    // produced, so this returns after ~10k values rather than after the
    // hundreds of thousands the document would expand to.
    try std.testing.expectError(
        error.LimitExceeded,
        parseToValueLimited(allocator, bomb, .{ .max_values = 10_000 }),
    );

    // The default is a bound, not absent. Asserted directly rather than
    // by converting a document large enough to trip it: that would make
    // this test allocate a million values every run.
    try std.testing.expectEqual(@as(usize, 1 << 20), (Limits{}).max_values);

    // The bound is not so tight that ordinary documents trip it: the
    // same shape at 3 levels is ~125 leaves and converts fine.
    const small = try aliasBomb(allocator, 3);
    defer allocator.free(small);
    const v = try parseToValueLimited(allocator, small, .{ .max_values = 1000 });
    defer freeValue(allocator, v);

    // And an explicit opt-out still works, for input you produced.
    const v2 = try parseToValueLimited(allocator, small, Limits.unlimited);
    defer freeValue(allocator, v2);
}

test "alias expansion is bounded in bytes as well as in values" {
    // The value budget counts Values, but every expanded alias copies its
    // strings: one 64 KiB anchored string reached through four levels of
    // ten aliases is 10^4 Values -- well inside the value budget -- and
    // 640 MiB of copies from a 65 KiB input.
    const allocator = testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    try input.appendSlice(allocator, "l0: &l0 \"");
    try input.appendNTimes(allocator, 'x', 64 << 10);
    try input.appendSlice(allocator, "\"\n");
    for (1..5) |l| {
        try input.print(allocator, "l{d}: &l{d} [", .{ l, l });
        for (0..10) |i| try input.print(allocator, "{s}*l{d}", .{ if (i > 0) ", " else "", l - 1 });
        try input.appendSlice(allocator, "]\n");
    }
    try testing.expectError(error.LimitExceeded, parseToValueLimited(allocator, input.items, .{ .max_bytes = 1 << 20 }));
    // The default is a bound too (asserted directly, so the test does not
    // copy 64 MiB every run), above the input limit's 64 MiB of text.
    try testing.expectEqual(@as(usize, 64 << 20), (Limits{}).max_bytes);
    // The bound is configurable, and ordinary documents are far below it.
    try testing.expectError(error.LimitExceeded, parseToValueLimited(allocator, "a: bcdef\n", .{ .max_bytes = 4 }));
    const v = try parseToValueLimited(allocator, "a: bcdef\n", .{ .max_bytes = 6 });
    freeValue(allocator, v);
}

/// A linear chain of `depth` nested sequences, built through the public
/// document API. Parsed input does not reach this depth at default
/// limits — `max_nesting` is 200 per style — but "parsed input is safe"
/// would be too strong: an alias naming an enclosing anchor is a parsed
/// cycle of unbounded depth, and a caller who raises `max_nesting` can
/// parse past the bound too. The depth bound is not only for built
/// trees; this helper just exercises the simplest way to reach it.
fn deepChain(doc: *Document, depth: usize) !*Node {
    const root = try doc.createSequence();
    var cur = root;
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        const child = try doc.createSequence();
        try doc.sequenceAppend(cur, child);
        cur = child;
    }
    return root;
}

test "conversion is depth-bounded, so a deep built tree errors instead of overflowing the stack" {
    const allocator = testing.allocator;

    // Recovered from the v0.12.0 audit (vast-wren, suspicion 2): before
    // this bound, conversion recursed once per level with only the value
    // budget to stop it. A linear chain is one value per level, so the
    // 1<<20 budget could not fire until a million levels — the native
    // stack gave out between 4k and 8k first, aborting the process with
    // no typed error at all. Measured on macOS arm64: 4,000 returned
    // cleanly, 8,000 aborted, 10,000 segfaulted.
    {
        var doc = Document.init(allocator);
        defer doc.deinit();
        const root = try deepChain(&doc, 1200);
        doc.root = root;

        // Past the default bound: a typed error, and the process lives.
        try testing.expectError(error.NestingTooDeep, nodeToValue(allocator, root));
    }

    // The default is a bound, not absent, and it matches the emitter's
    // so a tree conversion accepts is one emission will also serialize.
    try testing.expectEqual(@as(usize, 1000), (Limits{}).max_depth);

    // The bound is not so tight that ordinary trees trip it.
    {
        var doc = Document.init(allocator);
        defer doc.deinit();
        const root = try deepChain(&doc, 100);
        doc.root = root;
        const v = try nodeToValue(allocator, root);
        defer freeValue(allocator, v);
        try testing.expect(v == .sequence);
    }

    // The bound is the caller's: an explicit one fires where asked, and
    // the level just under it still converts.
    {
        var doc = Document.init(allocator);
        defer doc.deinit();
        const root = try deepChain(&doc, 40);
        doc.root = root;

        try testing.expectError(
            error.NestingTooDeep,
            nodeToValueLimited(allocator, root, .{ .max_depth = 8 }),
        );

        // 41 nodes on the chain (root + 40), so 41 is the first depth
        // that admits the whole thing.
        const v = try nodeToValueLimited(allocator, root, .{ .max_depth = 41 });
        defer freeValue(allocator, v);
    }

    // Depth and value budget are independent bounds: a wide-but-shallow
    // tree is stopped by max_values, not by max_depth.
    {
        var doc = Document.init(allocator);
        defer doc.deinit();
        const root = try doc.createSequence();
        doc.root = root;
        var i: usize = 0;
        while (i < 50) : (i += 1) {
            try doc.sequenceAppend(root, try doc.createScalar("x", .plain));
        }
        try testing.expectError(
            error.LimitExceeded,
            nodeToValueLimited(allocator, root, .{ .max_values = 10 }),
        );
    }
}

test "an explicit core tag holds text only in its own grammar" {
    // `!!int` read its text with `std.fmt.parseInt(.., 0)`, and `!!float`
    // with `std.fmt.parseFloat`, which take far more than YAML 1.2's core
    // schema: `!!int 0b101` was 5, `!!int 1_000` 1000, `!!float nan` a
    // NaN and `!!float 0x10` 16, while the same text untagged is a
    // string. A tag whose text is not in its type's grammar contradicts
    // the document, like `!!int abc` already did.
    const allocator = testing.allocator;
    const bad = [_][]const u8{
        "!!int 0b101",  "!!int 1_000", "!!int -0x1F", "!!int 0X1F",    "!!int +0o7",
        "!!float 0x10", "!!float nan", "!!float inf", "!!float 1_0.5", "!!bool yes",
        "!!null none",  "!!float 0o7",
    };
    for (bad) |text| {
        var doc = try Document.parse(allocator, text);
        defer doc.deinit();
        try testing.expectError(error.TypeMismatch, nodeToValue(allocator, doc.root.?));
    }
    const good = [_]struct { text: []const u8, want: Value }{
        .{ .text = "!!int 0x1F", .want = .{ .int = 31 } },
        .{ .text = "!!int 0o17", .want = .{ .int = 15 } },
        .{ .text = "!!int +42", .want = .{ .int = 42 } },
        .{ .text = "!!int '-7'", .want = .{ .int = -7 } },
        .{ .text = "!!float 1", .want = .{ .float = 1 } },
        .{ .text = "!!float -.5e1", .want = .{ .float = -5 } },
        .{ .text = "!!float .inf", .want = .{ .float = std.math.inf(f64) } },
        .{ .text = "!!null ''", .want = .null },
    };
    for (good) |c| {
        var doc = try Document.parse(allocator, c.text);
        defer doc.deinit();
        const v = try nodeToValue(allocator, doc.root.?);
        defer freeValue(allocator, v);
        try testing.expect(valueEqlForTest(v, c.want));
    }
    // A Value built by hand is held to the same rule.
    try testing.expectError(error.TypeMismatch, toZig(u8, allocator, .{ .bigint = "0b1" }));
    try testing.expectEqual(@as(u128, 1 << 100), try toZig(u128, allocator, .{ .bigint = "1267650600228229401496703205376" }));
}

fn valueEqlForTest(a: Value, b: Value) bool {
    return switch (a) {
        .null => b == .null,
        .int => |i| b == .int and b.int == i,
        .float => |f| b == .float and (f == b.float),
        else => false,
    };
}

test "an explicit core tag outranks plain-scalar resolution" {
    const allocator = testing.allocator;

    // `!!str 42` had been converting to `.int = 42`: the tag was parsed
    // onto the node and then ignored by the typed surface. The tag is an
    // assertion about the value; honouring the plain resolution instead
    // contradicts the document.
    {
        var doc = try Document.parse(allocator, "x: !!str 42\n");
        defer doc.deinit();
        const node = doc.pathGet(&.{"x"}).?;

        // The tag really is on the node — not a decorative parse.
        try testing.expectEqualStrings("tag:yaml.org,2002:str", node.tag.?);

        const v = try nodeToValue(allocator, node);
        defer freeValue(allocator, v);
        try testing.expect(v == .string);
        try testing.expectEqualStrings("42", v.string);
    }

    // The narrowing direction: a quoted scalar is a string by style, but
    // `!!int` says otherwise.
    {
        var doc = try Document.parse(allocator, "x: !!int '7'\n");
        defer doc.deinit();
        const v = try nodeToValue(allocator, doc.pathGet(&.{"x"}).?);
        defer freeValue(allocator, v);
        try testing.expect(v == .int);
        try testing.expectEqual(@as(i64, 7), v.int);
    }

    // The remaining core tags.
    {
        var doc = try Document.parse(allocator, "a: !!bool true\nb: !!null ~\nc: !!float 1.5\n");
        defer doc.deinit();
        const a = try nodeToValue(allocator, doc.pathGet(&.{"a"}).?);
        defer freeValue(allocator, a);
        try testing.expect(a == .bool and a.bool);
        const b = try nodeToValue(allocator, doc.pathGet(&.{"b"}).?);
        defer freeValue(allocator, b);
        try testing.expect(b == .null);
        const c = try nodeToValue(allocator, doc.pathGet(&.{"c"}).?);
        defer freeValue(allocator, c);
        try testing.expect(c == .float);
    }

    // A tag whose content cannot be read as the type it claims is a
    // typed error, not a silent fallback to string: the document says
    // one thing and means another, and hiding that helps nobody.
    {
        var doc = try Document.parse(allocator, "x: !!int abc\n");
        defer doc.deinit();
        try testing.expectError(error.TypeMismatch, nodeToValue(allocator, doc.pathGet(&.{"x"}).?));
    }

    // A non-core tag leaves resolution exactly as it was.
    {
        var doc = try Document.parse(allocator, "x: !myapp/thing 42\n");
        defer doc.deinit();
        const v = try nodeToValue(allocator, doc.pathGet(&.{"x"}).?);
        defer freeValue(allocator, v);
        try testing.expect(v == .int);
    }

    // Untagged scalars are untouched by any of this.
    {
        var doc = try Document.parse(allocator, "x: 42\ny: hello\n");
        defer doc.deinit();
        const x = try nodeToValue(allocator, doc.pathGet(&.{"x"}).?);
        defer freeValue(allocator, x);
        try testing.expect(x == .int);
        const y = try nodeToValue(allocator, doc.pathGet(&.{"y"}).?);
        defer freeValue(allocator, y);
        try testing.expect(y == .string);
    }
}

test "building a parent cycle is refused rather than hanging" {
    const allocator = testing.allocator;
    var doc = Document.init(allocator);
    defer doc.deinit();

    // `markModified` walks up `parent`. A self-parented node made that
    // walk infinite: 100% CPU, no error, no crash — a hang, which is
    // worse than a crash because there is nothing to catch and nothing
    // in the logs.
    const s = try doc.createSequence();
    doc.root = s;
    try testing.expectError(error.WouldCycle, doc.sequenceAppend(s, s));

    // The two-step version: a under b, then b under a.
    const a = try doc.createSequence();
    const b = try doc.createSequence();
    try doc.sequenceAppend(a, b);
    try testing.expectError(error.WouldCycle, doc.sequenceAppend(b, a));

    // Mappings, on both the key and the value side.
    const m = try doc.createMapping();
    const inner = try doc.createMapping();
    try doc.mappingAppend(m, try doc.createScalar("k", .plain), inner);
    try testing.expectError(
        error.WouldCycle,
        doc.mappingAppend(inner, try doc.createScalar("back", .plain), m),
    );

    // Ordinary nesting is unaffected.
    const fresh = try doc.createSequence();
    try doc.sequenceAppend(a, fresh);
}

test "dynamic mappings convert to string maps, in all four spellings" {
    const allocator = testing.allocator;
    const src = "labels:\n  app: api\n  tier: backend\n  region: eu\n";

    // A `labels:` block has no struct to convert into: the keys are the
    // data. Before this it had no typed path at all.
    inline for (.{
        std.StringHashMapUnmanaged([]const u8),
        std.StringArrayHashMapUnmanaged([]const u8),
        std.StringHashMap([]const u8),
    }) |T| {
        var doc = try Document.parse(allocator, src);
        defer doc.deinit();
        const node = doc.pathGet(&.{"labels"}).?;

        const v = try nodeToValue(allocator, node);
        defer freeValue(allocator, v);

        var map = try toZig(T, allocator, v);
        defer deinitZig(T, allocator, map);

        try testing.expectEqual(@as(usize, 3), map.count());
        try testing.expectEqualStrings("api", map.get("app").?);
        try testing.expectEqualStrings("backend", map.get("tier").?);
        try testing.expectEqualStrings("eu", map.get("region").?);
    }

    // The array-backed spelling keeps insertion order, which is the
    // reason to prefer it for YAML.
    {
        var doc = try Document.parse(allocator, src);
        defer doc.deinit();
        const v = try nodeToValue(allocator, doc.pathGet(&.{"labels"}).?);
        defer freeValue(allocator, v);
        const T = std.StringArrayHashMapUnmanaged([]const u8);
        var map = try toZig(T, allocator, v);
        defer deinitZig(T, allocator, map);
        try testing.expectEqualStrings("app", map.keys()[0]);
        try testing.expectEqualStrings("tier", map.keys()[1]);
        try testing.expectEqualStrings("region", map.keys()[2]);
    }
}

test "a map round trips through fromZig" {
    const allocator = testing.allocator;
    const T = std.StringArrayHashMapUnmanaged(i64);
    var map: T = .empty;
    defer map.deinit(allocator);
    try map.put(allocator, "one", 1);
    try map.put(allocator, "two", 2);

    const v = try fromZig(allocator, map);
    defer freeValue(allocator, v);
    try testing.expectEqual(@as(usize, 2), v.mapping.len);
    try testing.expectEqualStrings("one", v.mapping[0].key);
    try testing.expectEqual(@as(i64, 1), v.mapping[0].value.int);

    var back = try toZig(T, allocator, v);
    defer deinitZig(T, allocator, back);
    try testing.expectEqual(@as(i64, 2), back.get("two").?);
}

test "a duplicate key in a mapping keeps the first, like lookup" {
    const allocator = testing.allocator;
    // YAML permits duplicates and this library keeps them, so a map
    // conversion has to choose. `Node.lookup` returns the first; a map
    // that silently kept the last would disagree with every other read
    // path in the library.
    var doc = try Document.parse(allocator, "m:\n  k: first\n  k: second\n");
    defer doc.deinit();
    const node = doc.pathGet(&.{"m"}).?;
    try testing.expectEqualStrings("first", node.lookup("k").?.scalarValue().?);

    const v = try nodeToValue(allocator, node);
    defer freeValue(allocator, v);
    const T = std.StringArrayHashMapUnmanaged([]const u8);
    var map = try toZig(T, allocator, v);
    defer deinitZig(T, allocator, map);
    try testing.expectEqual(@as(usize, 1), map.count());
    try testing.expectEqualStrings("first", map.get("k").?);
}

test "tagged unions convert both ways" {
    const allocator = testing.allocator;
    const Source = union(enum) {
        path: []const u8,
        port: u16,
        inherit: void,
    };

    // Externally tagged, as JSON does it: one entry keyed by the active
    // field.
    var doc = try Document.parse(allocator, "a:\n  path: /etc/app\nb:\n  port: 8080\nc:\n  inherit: null\n");
    defer doc.deinit();

    {
        const v = try nodeToValue(allocator, doc.pathGet(&.{"a"}).?);
        defer freeValue(allocator, v);
        const got = try toZig(Source, allocator, v);
        defer deinitZig(Source, allocator, got);
        try testing.expectEqualStrings("/etc/app", got.path);
    }
    {
        const v = try nodeToValue(allocator, doc.pathGet(&.{"b"}).?);
        defer freeValue(allocator, v);
        const got = try toZig(Source, allocator, v);
        defer deinitZig(Source, allocator, got);
        try testing.expectEqual(@as(u16, 8080), got.port);
    }
    {
        const v = try nodeToValue(allocator, doc.pathGet(&.{"c"}).?);
        defer freeValue(allocator, v);
        const got = try toZig(Source, allocator, v);
        defer deinitZig(Source, allocator, got);
        try testing.expect(got == .inherit);
    }

    // Out again.
    const out = try fromZig(allocator, Source{ .port = 443 });
    defer freeValue(allocator, out);
    try testing.expectEqual(@as(usize, 1), out.mapping.len);
    try testing.expectEqualStrings("port", out.mapping[0].key);
    try testing.expectEqual(@as(i64, 443), out.mapping[0].value.int);

    // Ambiguity is an error, not a guess.
    {
        var two = try Document.parse(allocator, "x:\n  path: /a\n  port: 1\n");
        defer two.deinit();
        const v = try nodeToValue(allocator, two.pathGet(&.{"x"}).?);
        defer freeValue(allocator, v);
        try testing.expectError(error.TypeMismatch, toZig(Source, allocator, v));
    }
    // An untagged union stays unsupported: there is nothing to name the
    // active field with.
    {
        const Bare = union { a: u8, b: u8 };
        const v: Value = .{ .mapping = &.{} };
        try testing.expectError(error.UnsupportedType, toZig(Bare, allocator, v));
    }
}

test "single-item pointers convert in both directions" {
    const allocator = testing.allocator;
    // `fromZig` already serialized a `*T` by dereferencing it; `toZig`
    // had no matching arm, so a type it could write it could not read.
    var doc = try Document.parse(allocator, "n: 42\n");
    defer doc.deinit();
    const v = try nodeToValue(allocator, doc.pathGet(&.{"n"}).?);
    defer freeValue(allocator, v);

    const got = try toZig(*i64, allocator, v);
    defer deinitZig(*i64, allocator, got);
    try testing.expectEqual(@as(i64, 42), got.*);

    const back = try fromZig(allocator, got);
    defer freeValue(allocator, back);
    try testing.expectEqual(@as(i64, 42), back.int);
}

test "a defaulted map field is cloned, not aliased" {
    const allocator = testing.allocator;
    const Map = std.StringArrayHashMapUnmanaged([]const u8);
    const Config = struct {
        name: []const u8,
        // A field default is comptime data shared by every conversion.
        // `toZig` promises the caller owns everything it returns, so a
        // default has to be cloned rather than handed out by reference
        // -- otherwise `deinitZig` would free storage the next call
        // still expects to be there.
        labels: Map = .empty,
    };

    var doc = try Document.parse(allocator, "name: api\n");
    defer doc.deinit();
    const v = try nodeToValue(allocator, doc.root.?);
    defer freeValue(allocator, v);

    var got = try toZig(Config, allocator, v);
    defer deinitZig(Config, allocator, got);
    try testing.expectEqualStrings("api", got.name);
    try testing.expectEqual(@as(usize, 0), got.labels.count());

    // The cloned map is independent: writing to it cannot reach back
    // into the default.
    try got.labels.put(allocator, try allocator.dupe(u8, "k"), try allocator.dupe(u8, "v"));
    try testing.expectEqual(@as(usize, 1), got.labels.count());

    var second = try toZig(Config, allocator, v);
    defer deinitZig(Config, allocator, second);
    try testing.expectEqual(@as(usize, 0), second.labels.count());
}

test "a string that looks like another type survives the document round trip" {
    // `.any` let the emitter pick plain for a value the caller holds as
    // a STRING, so `90210` went out bare and came back an int -- a
    // postal code silently retyped, and `toZig` into a `[]const u8`
    // field failing with TypeMismatch.
    const allocator = testing.allocator;
    const looks_typed = [_][]const u8{
        "true",  "True", "false", "null",  "Null", "~",
        "90210", "-42",  "0x1F",  "1.5e3", ".nan", ".inf",
    };
    for (looks_typed) |text| {
        var doc = Document.init(allocator);
        defer doc.deinit();
        doc.root = try doc.createMapping();
        try doc.pathSet(&.{"code"}, try toNode(&doc, .{ .string = text }));

        const out = try doc.write(allocator);
        defer allocator.free(out);

        var rt = try Document.parse(allocator, out);
        defer rt.deinit();
        const back = try nodeToValue(allocator, rt.pathGet(&.{"code"}).?);
        defer freeValue(allocator, back);
        try testing.expect(back == .string);
        try testing.expectEqualStrings(text, back.string);
    }
}

test "a mapping key that looks like another type keeps its text" {
    // `toNode` builds keys with `.any` too.
    const allocator = testing.allocator;
    var doc = Document.init(allocator);
    defer doc.deinit();
    doc.root = try toNode(&doc, .{ .mapping = &.{
        .{ .key = "true", .value = .{ .string = "yes" } },
        .{ .key = "123", .value = .{ .string = "no" } },
    } });
    const out = try doc.write(allocator);
    defer allocator.free(out);
    try testing.expectEqualStrings("'true': yes\n'123': no\n", out);
}

test "an integer wider than i64 keeps its digits instead of failing" {
    const allocator = testing.allocator;

    // fromZig: `Value.bigint` exists to hold these; refusing them lost
    // data the Zig type could carry.
    const wide = try fromZig(allocator, @as(u64, std.math.maxInt(u64)));
    defer freeValue(allocator, wide);
    try testing.expectEqualStrings("18446744073709551615", wide.bigint);

    const wider = try fromZig(allocator, @as(u128, std.math.maxInt(u128)));
    defer freeValue(allocator, wider);
    try testing.expectEqualStrings("340282366920938463463374607431768211455", wider.bigint);

    // Still an ordinary int when it fits.
    const fits = try fromZig(allocator, @as(u64, 42));
    defer freeValue(allocator, fits);
    try testing.expectEqual(@as(i64, 42), fits.int);

    // And a comptime_int past the range widens rather than failing to
    // compile.
    const big_literal = try fromZig(allocator, 99999999999999999999);
    defer freeValue(allocator, big_literal);
    try testing.expectEqualStrings("99999999999999999999", big_literal.bigint);
}

test "an explicit !!int is no less capable than the bare form" {
    // Untagged, an out-of-range integer became `.bigint`; adding the
    // tag -- which says MORE about the value -- turned it into
    // error.TypeMismatch.
    const allocator = testing.allocator;
    var doc = try Document.parse(allocator,
        \\bare: 99999999999999999999
        \\tagged: !!int 99999999999999999999
        \\bad: !!int abc
        \\
    );
    defer doc.deinit();

    for ([_][]const u8{ "bare", "tagged" }) |key| {
        const v = try nodeToValue(allocator, doc.pathGet(&.{key}).?);
        defer freeValue(allocator, v);
        try testing.expectEqualStrings("99999999999999999999", v.bigint);
    }
    // A tag that lies is still an error.
    try testing.expectError(error.TypeMismatch, nodeToValue(allocator, doc.pathGet(&.{"bad"}).?));
}

test "a tag is checked against the node's kind, and `!` resolves by kind" {
    const allocator = testing.allocator;

    // Spec example 6.28 (corpus S4JQ): `! 12` is the string "12".
    const v = try parseToValue(allocator, "- \"12\"\n- 12\n- ! 12\n");
    defer freeValue(allocator, v);
    try testing.expectEqualStrings("12", v.at(0).?.string);
    try testing.expectEqual(@as(i64, 12), v.at(1).?.int);
    try testing.expectEqualStrings("12", v.at(2).?.string);

    for ([_][]const u8{ "!!seq 42", "!!map abc", "!!int [1]", "!!str {a: 1}", "!!seq {a: 1}", "!!map [1]", "a: !!bool [x]" }) |in| {
        errdefer std.debug.print("accepted {s}\n", .{in});
        try testing.expectError(error.TypeMismatch, parseToValue(allocator, in));
    }
    for ([_][]const u8{ "!!seq [1]", "!!map {a: 1}", "!local [1]", "! [1]" }) |in| {
        const ok = try parseToValue(allocator, in);
        freeValue(allocator, ok);
    }
}

test "a float target refuses what it cannot hold, and takes big integers" {
    const allocator = testing.allocator;

    // `@floatCast` turned 1e39 into an f32 infinity and 70000 into an f16
    // one, where an int target refuses the value (`toZig(u8, 256)`); and
    // a `.bigint` had no float arm at all.
    try testing.expectError(error.TypeMismatch, toZig(f32, allocator, .{ .float = 1e39 }));
    try testing.expectError(error.TypeMismatch, toZig(f16, allocator, .{ .int = 70000 }));
    try testing.expect(std.math.isInf(try toZig(f32, allocator, .{ .float = std.math.inf(f64) })));
    try testing.expect(std.math.isNan(try toZig(f32, allocator, .{ .float = std.math.nan(f64) })));
    try testing.expectEqual(@as(f64, 9223372036854775808.0), try toZig(f64, allocator, .{ .bigint = "9223372036854775808" }));
    try testing.expectEqual(try std.fmt.parseFloat(f64, "151115727451828646838271"), try toZig(f64, allocator, .{ .bigint = "0x1FFFFFFFFFFFFFFFFFFF" }));
    try testing.expectError(error.TypeMismatch, toZig(f32, allocator, .{ .bigint = "0x1FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" }));
    try testing.expectError(error.TypeMismatch, toZig(f64, allocator, .{ .bigint = "1_000" }));

    // Octal is regrouped into hex and rounded once, like the other forms.
    try testing.expectEqual(@as(f64, 15), document_mod.parseCoreFloat("0o17").?);
    try testing.expectEqual(@as(f64, 0), document_mod.parseCoreFloat("0o000").?);
    const max_u66: u128 = (1 << 66) - 1;
    try testing.expectEqual(@as(f64, @floatFromInt(max_u66)), document_mod.parseCoreFloat("0o" ++ comptime repeatStr("7", 22)).?);
    const mixed: u128 = 0o1234567012345670123456701234567;
    try testing.expectEqual(@as(f64, @floatFromInt(mixed)), document_mod.parseCoreFloat("0o1234567012345670123456701234567").?);
    try testing.expect(std.math.isInf(document_mod.parseCoreFloat("0o1" ++ comptime repeatStr("0", 342)).?));
    try testing.expect(!std.math.isInf(document_mod.parseCoreFloat("0o1" ++ comptime repeatStr("0", 340)).?));

    // Every width up to 128 bits, against Zig's own correctly rounded
    // integer conversion, in both radix spellings.
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    for (0..20_000) |_| {
        const n: u128 = random.int(u128) >> random.uintLessThan(u7, 127);
        const want: f64 = @floatFromInt(n);
        var buf: [64]u8 = undefined;
        try testing.expectEqual(want, document_mod.parseCoreFloat(try std.fmt.bufPrint(&buf, "0x{x}", .{n})).?);
        try testing.expectEqual(want, document_mod.parseCoreFloat(try std.fmt.bufPrint(&buf, "0o{o}", .{n})).?);
    }
}

test "conversions cover the types the contract names" {
    const allocator = testing.allocator;

    // A non-exhaustive enum's unnamed value has no name: `@tagName` on it
    // panicked in ReleaseSafe.
    const NE = enum(u8) { a, b, _ };
    try testing.expectError(error.TypeMismatch, fromZig(allocator, @as(NE, @fromBackingInt(@intCast(7)))));
    const named = try fromZig(allocator, NE.b);
    defer freeValue(allocator, named);
    try testing.expectEqualStrings("b", named.string);

    // A string literal is a string, not a sequence of bytes.
    const lit = try fromZig(allocator, .{ .name = "yayl" });
    defer freeValue(allocator, lit);
    try testing.expectEqualStrings("yayl", lit.get("name").?.string);
    const bare = try fromZig(allocator, "hello");
    defer freeValue(allocator, bare);
    try testing.expectEqualStrings("hello", bare.string);

    // A void union field is written as null, and only null reads back.
    const U = union(enum) { n: i64, inherit: void };
    const bad = try parseToValue(allocator, "inherit: 5\n");
    defer freeValue(allocator, bad);
    try testing.expectError(error.TypeMismatch, toZig(U, allocator, bad));
    const good = try parseToValue(allocator, "inherit:\n");
    defer freeValue(allocator, good);
    try testing.expectEqual(U.inherit, try toZig(U, allocator, good));

    // Sentinel slices, empty arrays and comptime fields failed to compile
    // inside the library.
    const S = struct {
        z: [:0]const u8,
        ns: [:0]const i32,
        empty: [0]u8 = .{},
        comptime version: u8 = 1,
    };
    const src = try parseToValue(allocator, "z: text\nns: [1, 2]\n");
    defer freeValue(allocator, src);
    const s = try toZig(S, allocator, src);
    defer deinitZig(S, allocator, s);
    try testing.expectEqualStrings("text", s.z);
    try testing.expectEqual(@as(u8, 0), s.z.ptr[s.z.len]);
    try testing.expectEqualSlices(i32, &.{ 1, 2 }, s.ns);
    try testing.expectEqual(@as(i32, 0), s.ns.ptr[s.ns.len]);
    try testing.expectError(error.TypeMismatch, toZig([:0]const u8, allocator, .{ .string = "a\x00b" }));
    const back = try fromZig(allocator, s);
    defer freeValue(allocator, back);
    try testing.expectEqual(@as(i64, 1), back.get("version").?.int);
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
