//! png-diffchain — the most storage-efficient causal chain of per-pixel diffs
//! over a series of PNG files.
//!
//! Usage: png-diffchain [--strict] file1.png [file2.png ...]
//!
//! file1 is the chain root and is stored raw; every later file is stored as
//! a diff against the earlier file it matches best (the causal chain: file N
//! may only pick a parent among files 1..N-1). A pixel counts as changed when
//! any RGBA channel differs after both images are promoted to their nearest
//! common lossless representation. Images of different sizes are compared
//! over their top-left-aligned overlap; child pixels outside the overlap
//! count as changed.
//!
//! The JSON report is printed to stdout:
//!   graph    — file -> null (root) | [parent, changed-pixel-count]
//!   summary  — raw / diff (stored pixels, root included) / ratio
//!   warnings — human-readable notes (size or format mismatches, etc.)
//!
//! Exit codes: 0 success, 1 error (message on stderr).

const std = @import("std");
const png = @import("png");
const image = @import("image.zig");
const chain = @import("chain.zig");

const usage_text = @embedFile("usage.txt");

pub fn main(init: std.process.Init) !void {
    const code = run(init) catch |err| {
        var buf: [512]u8 = undefined;
        var fw = std.Io.File.stderr().writer(init.io, &buf);
        fw.interface.print(
            "png-diffchain: unexpected error: {s}\n",
            .{@errorName(err)},
        ) catch {};
        fw.interface.flush() catch {};
        return err;
    };
    if (code != 0) std.process.exit(code);
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = init.gpa;

    // ------------------------------------------------------------- arguments
    var strict = false;
    var paths: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;

    var args_it = try std.process.Args.Iterator.initAllocator(
        init.minimal.args,
        arena,
    );
    _ = args_it.next(); // program name
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--strict")) {
            strict = true;
        } else if (std.mem.eql(u8, arg, "-h") or
            std.mem.eql(u8, arg, "--help"))
        {
            printTo(io, .stdout(), "{s}", .{usage_text});
            return 0;
        } else if (arg.len > 1 and arg[0] == '-') {
            eprint(
                io,
                "png-diffchain: unknown option '{s}'\n\n{s}",
                .{ arg, usage_text },
            );
            return 1;
        } else {
            try paths.append(arena, arg);
        }
    }

    if (paths.items.len == 0) {
        eprint(
            io,
            "png-diffchain: no input files\n\n{s}",
            .{usage_text},
        );
        return 1;
    }

    // Exact duplicate paths would collide as JSON object keys.
    var uniq: std.ArrayList([]const u8) = .empty;
    for (paths.items) |p| {
        var dup = false;
        for (uniq.items) |q| {
            if (std.mem.eql(u8, p, q)) {
                dup = true;
                break;
            }
        }
        if (dup) {
            if (strict) {
                eprint(
                    io,
                    "png-diffchain: strict mode: duplicate path '{s}'\n",
                    .{p},
                );
                return 1;
            }
            try warnings.append(arena, try std.fmt.allocPrint(
                arena,
                "duplicate path '{s}' ignored (first occurrence kept)",
                .{p},
            ));
        } else {
            try uniq.append(arena, p);
        }
    }

    // ------------------------------------------------------------ probe pass
    const probes = try arena.alloc(image.Probe, uniq.items.len);
    for (uniq.items, 0..) |p, i| {
        probes[i] = image.probeFile(
            gpa,
            io,
            p,
        ) catch |err| {
            eprint(
                io,
                "png-diffchain: {s}: {s}\n",
                .{ p, describeError(err) },
            );
            return 1;
        };
    }

    if (uniq.items.len == 1) {
        try warnings.append(
            arena,
            "only one input file; the chain is trivial (root stored raw)",
        );
    }

    // -------------------------------------------------------- strict checks
    if (strict and uniq.items.len > 1) {
        const first = probes[0];
        var fbuf_a: [32]u8 = undefined;
        var fbuf_b: [32]u8 = undefined;
        for (uniq.items[1..], probes[1..]) |p, pr| {
            if (pr.width != first.width or pr.height != first.height) {
                eprint(
                    io,
                    "png-diffchain: strict mode: {s}: " ++
                        "image size {d}x{d} does not match {s} ({d}x{d})\n",
                    .{
                        p,
                        pr.width,
                        pr.height,
                        uniq.items[0],
                        first.width,
                        first.height,
                    },
                );
                return 1;
            }
            if (!pr.format.eql(first.format)) {
                eprint(
                    io,
                    "png-diffchain: strict mode: {s}: " ++
                        "pixel format {s} does not match {s} ({s})\n",
                    .{
                        p,
                        pr.format.describe(&fbuf_a),
                        uniq.items[0],
                        first.format.describe(&fbuf_b),
                    },
                );
                return 1;
            }
        }
    }

    // ---------------------------------------------------------- decode pass
    const mode: image.Mode = blk: {
        for (probes) |pr| {
            if (pr.format.bit_depth == 16) break :blk .rgba16;
        }
        break :blk .rgba8;
    };

    const images = try arena.alloc(image.Image, uniq.items.len);
    var loaded_count: usize = 0;
    // Pixel buffers come from the GPA; release them on every exit path.
    defer {
        for (images[0..loaded_count]) |img| gpa.free(img.px);
    }
    for (uniq.items, 0..) |p, i| {
        images[i] = image.loadFile(
            gpa,
            io,
            p,
            mode,
        ) catch |err| {
            eprint(
                io,
                "png-diffchain: {s}: {s}\n",
                .{ p, describeError(err) },
            );
            return 1;
        };
        loaded_count += 1;
    }

    // ------------------------------------------------------- parent choice
    const n = images.len;
    const parents = try arena.alloc(usize, n);
    const diffs = try arena.alloc(u64, n);
    parents[0] = 0;
    diffs[0] = 0;
    if (n > 1) {
        try computeParents(
            gpa,
            images,
            mode,
            parents,
            diffs,
        );
    }

    // -------------------------------------------------------------- summary
    var raw: u64 = 0;
    for (images) |img| raw += img.pixels();
    var stored: u64 = images[0].pixels(); // the root is stored raw
    for (diffs[1..]) |d| stored += d;
    const ratio: f64 = if (raw == 0)
        0
    else
        @as(f64, @floatFromInt(stored)) / @as(f64, @floatFromInt(raw));

    // ------------------------------------------------------------- warnings
    if (n > 1) {
        var fbuf_c: [32]u8 = undefined;
        var fbuf_p: [32]u8 = undefined;
        var fbuf_j: [32]u8 = undefined;
        for (
            images[1..],
            parents[1..],
            diffs[1..],
        ) |
            child,
            parent_idx,
            d,
        | {
            const par = images[parent_idx];

            if (child.probe.width != par.probe.width or
                child.probe.height != par.probe.height)
            {
                const ow = @min(child.probe.width, par.probe.width);
                const oh = @min(child.probe.height, par.probe.height);
                const outside = child.pixels() - @as(u64, ow) * oh;
                try warnings.append(arena, try std.fmt.allocPrint(
                    arena,
                    "{s}: size {d}x{d} differs from parent {s} " ++
                        "({d}x{d}); compared top-left-aligned overlap " ++
                        "{d}x{d} ({d} out-of-overlap pixels counted as changed)",
                    .{
                        child.name, child.probe.width, child.probe.height,
                        par.name,   par.probe.width,   par.probe.height,
                        ow,         oh,                outside,
                    },
                ));
            }

            if (!child.probe.format.eql(par.probe.format)) {
                try warnings.append(arena, try std.fmt.allocPrint(
                    arena,
                    "{s}: pixel format {s} differs from parent {s} " ++
                        "({s}); both promoted to {s} for comparison",
                    .{
                        child.name,
                        child.probe.format.describe(&fbuf_c),
                        par.name,
                        par.probe.format.describe(&fbuf_p),
                        image.joinDescribe(
                            child.probe.format,
                            par.probe.format,
                            &fbuf_j,
                        ),
                    },
                ));
            }

            if (d == child.pixels()) {
                try warnings.append(arena, try std.fmt.allocPrint(
                    arena,
                    "{s}: best diff ({d} pixels) " ++
                        "equals its full pixel count; " ++
                        "the diff chain saves nothing for this file",
                    .{ child.name, d },
                ));
            }
        }
    }

    // ---------------------------------------------------------------- output
    var out_buf: [64 * 1024]u8 = undefined;
    var out_file = std.Io.File.stdout().writer(io, &out_buf);
    const out = &out_file.interface;

    try out.writeAll(
        "{\n\t\"context\": \"diffchain.png.images\",\n\t\"graph\": {\n",
    );
    for (images, 0..) |img, i| {
        try out.writeAll("\t\t");
        try writeJsonString(out, img.name);
        if (i == 0) {
            try out.writeAll(": null");
        } else {
            try out.writeAll(": [");
            try writeJsonString(out, images[parents[i]].name);
            try out.print(", {d}]", .{diffs[i]});
        }
        if (i + 1 < images.len) try out.writeAll(",");
        try out.writeAll("\n");
    }
    try out.writeAll("\t},\n\t\"summary\": {\n");
    try out.print("\t\t\"raw\": {d},\n", .{raw});
    try out.print("\t\t\"diff\": {d},\n", .{stored});
    try out.print("\t\t\"ratio\": {d:.4}\n", .{ratio});
    try out.writeAll("\t},\n\t\"warnings\": [");
    if (warnings.items.len == 0) {
        try out.writeAll("]\n}\n");
    } else {
        try out.writeAll("\n");
        for (warnings.items, 0..) |w, wi| {
            try out.writeAll("\t\t");
            try writeJsonString(out, w);
            try out.writeAll(if (wi + 1 < warnings.items.len) ",\n" else "\n");
        }
        try out.writeAll("\t]\n}\n");
    }
    try out.flush();

    return 0;
}

// --------------------------------------------------------------- threading

const Worker = struct {
    differ: chain.ImageDiffer,
    parents: []usize,
    diffs: []u64,
    from: usize,
    to: usize,

    fn run(self: *Worker) void {
        chain.chooseParentsRange(
            chain.ImageDiffer,
            self.differ,
            self.from,
            self.to,
            self.parents,
            self.diffs,
        );
    }
};

/// Fills `parents`/`diffs` for nodes [1, n), spreading the work over CPU
/// threads. Every node is independent, so the result is deterministic.
fn computeParents(
    alloc: std.mem.Allocator,
    images: []const image.Image,
    mode: image.Mode,
    parents: []usize,
    diffs: []u64,
) !void {
    const n = images.len;
    const jobs = n - 1;
    const differ = chain.ImageDiffer{
        .images = images,
        .mode = mode,
    };

    var ncpu: usize = std.Thread.getCpuCount() catch 1;
    if (ncpu > jobs) ncpu = jobs;
    if (ncpu < 2) {
        chain.chooseParentsRange(
            chain.ImageDiffer,
            differ,
            1,
            n,
            parents,
            diffs,
        );
        return;
    }

    const workers = try alloc.alloc(Worker, ncpu);
    defer alloc.free(workers);
    const threads = try alloc.alloc(std.Thread, ncpu - 1);
    defer alloc.free(threads);

    // Split [1, n) into ncpu contiguous chunks.
    const per = jobs / ncpu;
    var rem = jobs % ncpu;
    var start: usize = 1;
    for (0..ncpu) |t| {
        var len = per;
        if (rem > 0) {
            len += 1;
            rem -= 1;
        }
        workers[t] = .{
            .differ = differ,
            .parents = parents,
            .diffs = diffs,
            .from = start,
            .to = start + len,
        };
        start += len;
    }

    var spawned: usize = 0;
    var spawn_failed = false;
    while (spawned < ncpu - 1) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(
            .{},
            Worker.run,
            .{&workers[spawned]},
        ) catch {
            spawn_failed = true;
            break;
        };
    }
    if (spawn_failed) {
        // Join what we managed to start, then do everything sequentially.
        for (threads[0..spawned]) |th| th.join();
        for (workers) |*w| w.run();
    } else {
        workers[ncpu - 1].run(); // the last chunk runs on the main thread
        for (threads) |th| th.join();
    }
}

// ------------------------------------------------------------------ output

fn printTo(
    io: std.Io,
    file: std.Io.File,
    comptime fmt: []const u8,
    args: anytype,
) void {
    var buf: [8 * 1024]u8 = undefined;
    var fw = file.writer(io, &buf);
    fw.interface.print(fmt, args) catch return;
    fw.interface.flush() catch return;
}

fn eprint(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    printTo(io, .stderr(), fmt, args);
}

/// Writes `s` as a JSON string. Valid UTF-8 passes through unchanged; bytes
/// of invalid sequences are escaped individually so the output is always
/// valid JSON.
fn writeJsonString(out: *std.Io.Writer, s: []const u8) !void {
    const valid_utf8 = std.unicode.utf8ValidateSlice(s);
    try out.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\r' => try out.writeAll("\\r"),
            '\t' => try out.writeAll("\\t"),
            0x08 => try out.writeAll("\\b"),
            0x0C => try out.writeAll("\\f"),
            else => {
                if (c < 0x20 or (c >= 0x80 and !valid_utf8)) {
                    try out.print("\\u{x:0>4}", .{c});
                } else {
                    try out.writeByte(c);
                }
            },
        }
    }
    try out.writeByte('"');
}

fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "no such file or directory",
        error.AccessDenied => "permission denied",
        error.IsDir => "is a directory",
        error.NotDir => "not a directory",
        error.SymLinkLoop => "symbolic link loop",
        error.NameTooLong => "file name too long",
        error.InvalidSignature, error.TruncatedSignature => {
            return "not a PNG file (invalid signature)";
        },
        error.InvalidIhdr => "invalid IHDR chunk",
        error.IhdrNotFirst => "IHDR is not the first chunk",
        error.DuplicateIhdr => "duplicate IHDR chunk",
        error.InvalidDimensions => "invalid image dimensions",
        error.InvalidBitDepth => "invalid bit depth",
        error.InvalidColorType => "invalid color type",
        error.InvalidPlte => "invalid PLTE chunk",
        error.MissingPlte => "missing PLTE chunk",
        error.InvalidTransparency => "invalid tRNS chunk",
        error.UnknownCriticalChunk => "unknown critical chunk",
        error.UnexpectedEndOfImageData => "truncated image data",
        error.TruncatedChunkData => "truncated chunk data",
        error.TruncatedChunkCrc => "truncated chunk CRC",
        error.TruncatedChunkHeader => "truncated chunk header",
        error.CrcMismatch => "chunk CRC mismatch",
        error.NonConsecutiveIdat => "non-consecutive IDAT chunks",
        error.MissingIend => "missing IEND chunk",
        error.TrailingData => "unexpected trailing data after IEND",
        error.PaletteIndexOutOfRange => "palette index out of range",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "json string escaping" {
    var stream: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stream.deinit();
    try writeJsonString(&stream.writer, "a\"b\\c\nd\x01\x7f ünïcode");
    try std.testing.expectEqualStrings(
        "\"a\\\"b\\\\c\\nd\\u0001\u{7f} ünïcode\"",
        stream.written(),
    );
}

test "json string escaping of invalid utf-8 bytes" {
    var stream: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stream.deinit();
    try writeJsonString(&stream.writer, "bad\xFF\x80bytes");
    // Invalid UTF-8: every non-ASCII byte is escaped individually.
    try std.testing.expectEqualStrings(
        "\"bad\\u00ff\\u0080bytes\"",
        stream.written(),
    );
}

test {
    _ = @import("image.zig");
    _ = @import("chain.zig");
}
