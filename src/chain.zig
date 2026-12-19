//! Pairwise pixel-diff counting and causal parent-chain optimization.
//!
//! The chain is causal: node `i` may only choose a parent `j < i`. Since the
//! choices of different nodes are independent (the stored size of a node is
//! just its diff against the chosen parent, and parents impose no capacity
//! constraints), picking the minimum-diff parent independently for every node
//! is globally optimal.

const std = @import("std");
const image = @import("image.zig");

/// A borrowed view of canonical pixel data.
pub const View = struct {
    w: usize,
    h: usize,
    px: []const u8,
};

/// Counts changed pixels between `parent` and `child`.
///
/// `Word` is the packed pixel type: `u32` for rgba8 storage, `u64` for
/// rgba16 storage. Images are aligned top-left; pixels of the child that
/// fall outside the overlapping region always count as changed.
pub fn diffCount(comptime Word: type, parent: View, child: View) u64 {
    const bpp = @sizeOf(Word);
    const ow = @min(parent.w, child.w);
    const oh = @min(parent.h, child.h);

    var changed: u64 = 0;
    var y: usize = 0;
    while (y < oh) : (y += 1) {
        const prow = parent.px[y * parent.w * bpp ..];
        const crow = child.px[y * child.w * bpp ..];
        var x: usize = 0;
        while (x < ow) : (x += 1) {
            const a = std.mem.readInt(
                Word,
                prow[x * bpp ..][0..bpp],
                .little,
            );
            const b = std.mem.readInt(
                Word,
                crow[x * bpp ..][0..bpp],
                .little,
            );
            if (a != b) changed += 1;
        }
    }

    const child_total: u64 = @as(u64, child.w) * child.h;
    const overlap: u64 = @as(u64, ow) * oh;
    return changed + (child_total - overlap);
}

/// The image-diff oracle used by the real chain builder.
pub const ImageDiffer = struct {
    images: []const image.Image,
    mode: image.Mode,

    pub fn diff(self: ImageDiffer, child: usize, parent: usize) u64 {
        const c = self.images[child];
        const p = self.images[parent];
        const cv = View{
            .w = c.probe.width,
            .h = c.probe.height,
            .px = c.px,
        };
        const pv = View{
            .w = p.probe.width,
            .h = p.probe.height,
            .px = p.px,
        };
        return switch (self.mode) {
            .rgba8 => diffCount(u32, pv, cv),
            .rgba16 => diffCount(u64, pv, cv),
        };
    }
};

/// For every node `i` in `[from, to)`, picks the parent `j` in `[0, i)` that
/// minimizes the diff (ties resolve to the earliest parent) and stores the
/// results in `parents` / `diffs`.
pub fn chooseParentsRange(
    comptime D: type,
    d: D,
    from: usize,
    to: usize,
    parents: []usize,
    diffs: []u64,
) void {
    var i = @max(from, 1);
    while (i < to) : (i += 1) {
        var best_j: usize = 0;
        var best_d: u64 = std.math.maxInt(u64);
        var j: usize = 0;
        while (j < i) : (j += 1) {
            const v = d.diff(i, j);
            if (v < best_d) {
                best_d = v;
                best_j = j;
            }
        }
        parents[i] = best_j;
        diffs[i] = best_d;
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "diffCount basics on rgba8 views" {
    // 2x2 images, 4 bytes per pixel.
    const a = [_]u8{
        1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4,
    };
    const b = [_]u8{
        1, 1, 1, 1, 9, 9, 9, 9,
        3, 3, 3, 3, 4, 4, 4, 4,
    };
    const va = View{ .w = 2, .h = 2, .px = &a };
    const vb = View{ .w = 2, .h = 2, .px = &b };
    try std.testing.expectEqual(
        @as(u64, 0),
        diffCount(u32, va, va),
    );
    try std.testing.expectEqual(
        @as(u64, 1),
        diffCount(u32, va, vb),
    );
    try std.testing.expectEqual(
        @as(u64, 1),
        diffCount(u32, vb, va),
    );
}

test "diffCount with different sizes (overlap, top-left aligned)" {
    // Parent 3x1, child 2x1: overlap 2x1, child fully inside.
    const p3 = [_]u8{ 10, 0, 0, 0, 20, 0, 0, 0, 30, 0, 0, 0 };
    const c2 = [_]u8{ 10, 0, 0, 0, 99, 0, 0, 0 };
    try std.testing.expectEqual(
        @as(u64, 1),
        diffCount(
            u32,
            .{ .w = 3, .h = 1, .px = &p3 },
            .{ .w = 2, .h = 1, .px = &c2 },
        ),
    );

    // Parent 3x1 vs child 4x2: overlap 3x1 with one mismatch inside,
    // 5 child pixels fall outside the overlap. 1 + 5 = 6.
    const p3b = [_]u8{ 10, 0, 0, 0, 20, 0, 0, 0, 99, 0, 0, 0 };
    const c42 = [_]u8{
        10, 0, 0, 0, 20, 0, 0, 0, 30, 0, 0, 0, 40, 0, 0, 0,
        50, 0, 0, 0, 60, 0, 0, 0, 70, 0, 0, 0, 80, 0, 0, 0,
    };
    try std.testing.expectEqual(
        @as(u64, 6),
        diffCount(
            u32,
            .{ .w = 3, .h = 1, .px = &p3b },
            .{ .w = 4, .h = 2, .px = &c42 },
        ),
    );
}

test "diffCount on rgba16 views" {
    // 1x2 image, 8 bytes per pixel; second pixel differs in one low byte.
    const a = [_]u8{
        0, 1, 0, 1, 0, 1, 255, 255,
        0, 2, 0, 2, 0, 2, 255, 255,
    };
    const b = [_]u8{
        0, 1, 0, 1, 0, 1, 255, 255,
        1, 2, 0, 2, 0, 2, 255, 255,
    };
    try std.testing.expectEqual(
        @as(u64, 1),
        diffCount(
            u64,
            .{ .w = 1, .h = 2, .px = &a },
            .{ .w = 1, .h = 2, .px = &b },
        ),
    );
    try std.testing.expectEqual(
        @as(u64, 0),
        diffCount(
            u64,
            .{ .w = 1, .h = 2, .px = &a },
            .{ .w = 1, .h = 2, .px = &a },
        ),
    );
}

const max_n = 8;

/// A diff oracle backed by a dense matrix (for brute-force testing).
const MatrixDiffer = struct {
    n: usize,
    m: *const [max_n][max_n]u64,

    pub fn diff(self: MatrixDiffer, child: usize, parent: usize) u64 {
        return self.m[child][parent];
    }
};

test "greedy parent choice matches brute force" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rand = prng.random();

    var matrix: [max_n][max_n]u64 = undefined;
    var parents: [max_n]usize = undefined;
    var diffs: [max_n]u64 = undefined;

    for (2..max_n + 1) |n| {
        // Small value range on purpose: exercises tie-breaking heavily.
        for (&matrix) |*row| {
            for (row[0..max_n]) |*v|
                v.* = rand.uintAtMost(u64, 6);
        }

        const d = MatrixDiffer{
            .n = n,
            .m = &matrix,
        };
        chooseParentsRange(
            MatrixDiffer,
            d,
            1,
            n,
            &parents,
            &diffs,
        );

        var greedy_total: u64 = 0;
        for (diffs[1..n]) |v| greedy_total += v;

        // Exhaustive search over all causal parent assignments.
        const Brute = struct {
            n: usize,
            m: *const [max_n][max_n]u64,
            best: u64 = std.math.maxInt(u64),

            fn rec(self: *@This(), i: usize, total: u64) void {
                if (i == self.n) {
                    self.best = @min(self.best, total);
                    return;
                }
                var j: usize = 0;
                while (j < i) : (j += 1) {
                    self.rec(i + 1, total + self.m[i][j]);
                }
            }
        };
        var brute = Brute{
            .n = n,
            .m = &matrix,
        };
        brute.rec(1, 0);

        try std.testing.expectEqual(brute.best, greedy_total);
    }
}

test "tie breaks to the earliest parent" {
    const m = [_][max_n]u64{
        .{0} ** max_n, // node 0 (root)
        .{ 5, 0, 0, 0, 0, 0, 0, 0 }, // node 1
        .{ 3, 3, 0, 0, 0, 0, 0, 0 }, // node 2: tie -> parent 0
        .{ 9, 2, 4, 0, 0, 0, 0, 0 }, // node 3 -> parent 1
        .{0} ** max_n,
        .{0} ** max_n,
        .{0} ** max_n,
        .{0} ** max_n,
    };
    var parents: [max_n]usize = undefined;
    var diffs: [max_n]u64 = undefined;
    const d = MatrixDiffer{
        .n = 4,
        .m = &m,
    };
    chooseParentsRange(
        MatrixDiffer,
        d,
        1,
        4,
        &parents,
        &diffs,
    );
    try std.testing.expectEqual(@as(usize, 0), parents[1]);
    try std.testing.expectEqual(@as(u64, 5), diffs[1]);
    try std.testing.expectEqual(@as(usize, 0), parents[2]);
    try std.testing.expectEqual(@as(u64, 3), diffs[2]);
    try std.testing.expectEqual(@as(usize, 1), parents[3]);
    try std.testing.expectEqual(@as(u64, 2), diffs[3]);
}
