//! PNG loading and canonical RGBA pixel storage.
//!
//! Every image is expanded into a canonical RGBA representation so that any
//! two files can be compared pixel by pixel without loss:
//!   * `rgba8`  (4 bytes/pixel) when every input uses at most 8-bit samples;
//!   * `rgba16` (8 bytes/pixel) as soon as any input uses 16-bit samples.
//!
//! Sample promotion follows the PNG specification scaling rules
//! (`v * 65535 / (2^depth - 1)`), which is exact for every legal depth, so
//! equality of canonical pixels is equivalent to equality in the nearest
//! common representation that holds both source formats (gray == palette ==
//! RGB when the color is the same, 8-bit == exact 16-bit upscale, and so on).

const std = @import("std");
const png = @import("png");

pub const Mode = enum {
    rgba8,
    rgba16,

    pub fn bytesPerPixel(self: Mode) usize {
        return switch (self) {
            .rgba8 => 4,
            .rgba16 => 8,
        };
    }
};

/// Header-level information about one file (no pixel data decompressed).
pub const Probe = struct {
    width: u32,
    height: u32,
    format: Format,
    interlace: png.Interlace,

    pub fn pixels(self: Probe) u64 {
        return @as(u64, self.width) * self.height;
    }
};

/// The PNG pixel format of one file, as declared by IHDR (plus tRNS).
pub const Format = struct {
    color_type: png.ColorType,
    bit_depth: u8,
    /// A tRNS chunk was present (implicit binary alpha).
    has_trns: bool,

    /// Two formats match when IHDR color type and bit depth match. Presence
    /// of tRNS does not change the format identity.
    pub fn eql(a: Format, b: Format) bool {
        return a.color_type == b.color_type and a.bit_depth == b.bit_depth;
    }

    /// Short description used in warnings, e.g. "RGB8", "RGBA16",
    /// "grayscale4+tRNS", "grayscale-alpha8", "indexed2".
    pub fn describe(self: Format, buf: []u8) []const u8 {
        const base: []const u8 = switch (self.color_type) {
            .grayscale => "grayscale",
            .truecolor => "RGB",
            .indexed => "indexed",
            .grayscale_alpha => "grayscale-alpha",
            .truecolor_alpha => "RGBA",
        };
        var written = (std.fmt.bufPrint(
            buf,
            "{s}{d}",
            .{ base, self.bit_depth },
        ) catch {
            return base;
        }).len;
        if (self.has_trns and buf.len - written >= 5) {
            @memcpy(buf[written..][0..5], "+tRNS");
            written += 5;
        }
        return buf[0..written];
    }
};

fn hasColorChannel(f: Format) bool {
    return switch (f.color_type) {
        .truecolor, .truecolor_alpha, .indexed => true,
        .grayscale, .grayscale_alpha => false,
    };
}

fn hasAlphaChannel(f: Format) bool {
    return switch (f.color_type) {
        .grayscale_alpha, .truecolor_alpha => true,
        .grayscale, .truecolor, .indexed => f.has_trns,
    };
}

/// Describes the nearest common representation that holds both formats
/// (used for the "promoted to ..." warning text).
pub fn joinDescribe(a: Format, b: Format, buf: []u8) []const u8 {
    const kind: []const u8 = if (hasColorChannel(a) or hasColorChannel(b))
        (if (hasAlphaChannel(a) or hasAlphaChannel(b)) "RGBA" else "RGB")
    else if (hasAlphaChannel(a) or hasAlphaChannel(b))
        "grayscale-alpha"
    else
        "grayscale";
    const depth = @max(a.bit_depth, b.bit_depth);
    return std.fmt.bufPrint(
        buf,
        "{s}{d}",
        .{ kind, depth },
    ) catch "RGBA";
}

/// One fully decoded image in canonical RGBA storage.
pub const Image = struct {
    name: []const u8,
    probe: Probe,
    /// Canonical pixels, `Mode.bytesPerPixel()` bytes per pixel, row-major,
    /// channels stored as little-endian u16 (rgba16) or u8 (rgba8).
    px: []u8,

    pub fn pixels(self: *const Image) u64 {
        return self.probe.pixels();
    }
};

pub const LoadError = png.Decoder.Error ||
    std.mem.Allocator.Error ||
    std.Io.File.OpenError;

/// Reads only the header information of `path`.
pub fn probeFile(
    alloc: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) LoadError!Probe {
    var file = try std.Io.Dir.cwd().openFile(
        io,
        path,
        .{},
    );
    defer file.close(io);
    var read_buf: [16 * 1024]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    return probeReader(alloc, &file_reader.interface);
}

pub fn probeReader(
    alloc: std.mem.Allocator,
    input: *std.Io.Reader,
) LoadError!Probe {
    var decoder: png.Decoder = undefined;
    try decoder.init(alloc, input, .{});
    defer decoder.deinit();
    return .{
        .width = decoder.info.width,
        .height = decoder.info.height,
        .format = formatOf(&decoder),
        .interlace = decoder.info.interlace,
    };
}

/// Fully decodes `path` into canonical RGBA storage.
pub fn loadFile(
    alloc: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    mode: Mode,
) LoadError!Image {
    var file = try std.Io.Dir.cwd().openFile(
        io,
        path,
        .{},
    );
    defer file.close(io);
    var read_buf: [64 * 1024]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    var image = try decodeCanonical(
        alloc,
        &file_reader.interface,
        mode,
    );
    image.name = path;
    return image;
}

pub fn decodeCanonical(
    alloc: std.mem.Allocator,
    input: *std.Io.Reader,
    mode: Mode,
) LoadError!Image {
    var decoder: png.Decoder = undefined;
    try decoder.init(alloc, input, .{});
    defer decoder.deinit();

    const info = decoder.info;
    const bpp = mode.bytesPerPixel();
    const px = try alloc.alloc(
        u8,
        @as(usize, info.width) * info.height * bpp,
    );
    errdefer alloc.free(px);

    while (try decoder.nextRow()) |row| {
        switch (mode) {
            .rgba8 => try expandRow(
                u8,
                &decoder,
                row,
                info.width,
                px,
            ),
            .rgba16 => try expandRow(
                u16,
                &decoder,
                row,
                info.width,
                px,
            ),
        }
    }

    return .{
        .name = "",
        .probe = .{
            .width = info.width,
            .height = info.height,
            .format = formatOf(&decoder),
            .interlace = info.interlace,
        },
        .px = px,
    };
}

/// Builds the format descriptor. For indexed images a tRNS chunk is baked
/// into the palette by the decoder, so it must be detected there.
fn formatOf(decoder: *const png.Decoder) Format {
    var has_trns = decoder.transparency != .none;
    if (!has_trns and decoder.info.color_type == .indexed) {
        for (decoder.palette.slice()) |entry| {
            if (entry.a != 255) {
                has_trns = true;
                break;
            }
        }
    }
    return .{
        .color_type = decoder.info.color_type,
        .bit_depth = decoder.info.bit_depth,
        .has_trns = has_trns,
    };
}

fn expandRow(
    comptime T: type,
    decoder: *const png.Decoder,
    row: png.Decoder.Row,
    img_width: u32,
    dst: []u8,
) png.Decoder.Error!void {
    const info = decoder.info;
    if (T == u8) std.debug.assert(info.bit_depth <= 8);
    const ch = @sizeOf(T); // bytes per channel
    const bpp = 4 * ch;
    const maxv: T = if (T == u8) 255 else 65535;
    const trns = decoder.transparency;
    const samples = row.bytes;

    var i: usize = 0;
    var x: usize = row.x_start;
    switch (info.color_type) {
        .grayscale => while (i < row.pixels) : ({
            i += 1;
            x += row.x_step;
        }) {
            const s = readSample(
                samples,
                i,
                info.bit_depth,
            );
            const g = scaleTo(T, s, info.bit_depth);
            var a: T = maxv;
            switch (trns) {
                .grayscale => |t| if (s == t) {
                    a = 0;
                },
                else => {},
            }
            const off = (@as(usize, row.y) * img_width + x) * bpp;
            writeCh(T, dst, off, g);
            writeCh(T, dst, off + ch, g);
            writeCh(T, dst, off + 2 * ch, g);
            writeCh(T, dst, off + 3 * ch, a);
        },
        .indexed => while (i < row.pixels) : ({
            i += 1;
            x += row.x_step;
        }) {
            const idx = readSample(
                samples,
                i,
                info.bit_depth,
            );
            if (idx >= decoder.palette.len) return error.PaletteIndexOutOfRange;
            const e = decoder.palette.entries[idx];
            const off = (@as(usize, row.y) * img_width + x) * bpp;
            writeCh(T, dst, off, palTo(T, e.r));
            writeCh(T, dst, off + ch, palTo(T, e.g));
            writeCh(T, dst, off + 2 * ch, palTo(T, e.b));
            writeCh(T, dst, off + 3 * ch, palTo(T, e.a));
        },
        .truecolor => while (i < row.pixels) : ({
            i += 1;
            x += row.x_step;
        }) {
            const bps: usize = info.bit_depth / 8;
            const base = i * bps * 3;
            const r = readWide(
                samples,
                base,
                info.bit_depth,
            );
            const g = readWide(
                samples,
                base + bps,
                info.bit_depth,
            );
            const b = readWide(
                samples,
                base + 2 * bps,
                info.bit_depth,
            );
            var a: T = maxv;
            switch (trns) {
                .truecolor => |t| if (r == t.r and
                    g == t.g and
                    b == t.b)
                {
                    a = 0;
                },
                else => {},
            }
            const off = (@as(usize, row.y) * img_width + x) * bpp;
            writeCh(
                T,
                dst,
                off,
                scaleTo(T, r, info.bit_depth),
            );
            writeCh(
                T,
                dst,
                off + ch,
                scaleTo(T, g, info.bit_depth),
            );
            writeCh(
                T,
                dst,
                off + 2 * ch,
                scaleTo(T, b, info.bit_depth),
            );
            writeCh(T, dst, off + 3 * ch, a);
        },
        .grayscale_alpha => while (i < row.pixels) : ({
            i += 1;
            x += row.x_step;
        }) {
            const bps: usize = info.bit_depth / 8;
            const base = i * bps * 2;
            const g = scaleTo(
                T,
                readWide(
                    samples,
                    base,
                    info.bit_depth,
                ),
                info.bit_depth,
            );
            const a = scaleTo(
                T,
                readWide(
                    samples,
                    base + bps,
                    info.bit_depth,
                ),
                info.bit_depth,
            );
            const off = (@as(usize, row.y) * img_width + x) * bpp;
            writeCh(T, dst, off, g);
            writeCh(T, dst, off + ch, g);
            writeCh(T, dst, off + 2 * ch, g);
            writeCh(T, dst, off + 3 * ch, a);
        },
        .truecolor_alpha => while (i < row.pixels) : ({
            i += 1;
            x += row.x_step;
        }) {
            const bps: usize = info.bit_depth / 8;
            const base = i * bps * 4;
            const off = (@as(usize, row.y) * img_width + x) * bpp;
            writeCh(
                T,
                dst,
                off,
                scaleTo(
                    T,
                    readWide(
                        samples,
                        base,
                        info.bit_depth,
                    ),
                    info.bit_depth,
                ),
            );
            writeCh(
                T,
                dst,
                off + ch,
                scaleTo(
                    T,
                    readWide(
                        samples,
                        base + bps,
                        info.bit_depth,
                    ),
                    info.bit_depth,
                ),
            );
            writeCh(
                T,
                dst,
                off + 2 * ch,
                scaleTo(
                    T,
                    readWide(
                        samples,
                        base + 2 * bps,
                        info.bit_depth,
                    ),
                    info.bit_depth,
                ),
            );
            writeCh(
                T,
                dst,
                off + 3 * ch,
                scaleTo(
                    T,
                    readWide(
                        samples,
                        base + 3 * bps,
                        info.bit_depth,
                    ),
                    info.bit_depth,
                ),
            );
        },
    }
}

inline fn palTo(comptime T: type, v: u8) T {
    return if (T == u8) v else @as(u16, v) * 257;
}

/// Scales a raw sample of `bit_depth` bits to the canonical channel range.
/// Exact for every legal PNG depth (255 and 65535 are multiples of
/// 2^depth - 1 for depth <= 8; identity for depth 16).
inline fn scaleTo(comptime T: type, sample: u16, bit_depth: u8) T {
    const max: u32 = @as(u32, png.types.sampleMax(bit_depth));
    const target: u32 = if (T == u8) 255 else 65535;
    return @intCast((@as(u32, sample) * target) / max);
}

inline fn writeCh(comptime T: type, dst: []u8, index: usize, v: T) void {
    if (T == u8) {
        dst[index] = v;
    } else {
        std.mem.writeInt(
            u16,
            dst[index..][0..2],
            v,
            .little,
        );
    }
}

/// Reads one sub-byte-packed sample (depth 1/2/4/8/16) from a PNG row.
fn readSample(row: []const u8, index: usize, bit_depth: u8) u16 {
    if (bit_depth == 8) return row[index];
    if (bit_depth == 16) return std.mem.readInt(
        u16,
        row[index * 2 ..][0..2],
        .big,
    );
    const bit_index = index * bit_depth;
    const shift: u3 = @intCast(8 - bit_depth - (bit_index % 8));
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bit_depth)) - 1);
    return (row[bit_index / 8] >> shift) & mask;
}

fn readWide(row: []const u8, byte_index: usize, bit_depth: u8) u16 {
    return if (bit_depth == 8)
        row[byte_index]
    else
        std.mem.readInt(u16, row[byte_index..][0..2], .big);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "scaleTo is exact for every depth" {
    // 1-bit
    try std.testing.expectEqual(
        @as(u8, 255),
        scaleTo(u8, 1, 1),
    );
    try std.testing.expectEqual(
        @as(u8, 0),
        scaleTo(u8, 0, 1),
    );
    try std.testing.expectEqual(
        @as(u16, 65535),
        scaleTo(u16, 1, 1),
    );
    // 2-bit
    try std.testing.expectEqual(
        @as(u8, 170),
        scaleTo(u8, 2, 2),
    ); // 2*255/3
    try std.testing.expectEqual(
        @as(u16, 43690),
        scaleTo(u16, 2, 2),
    ); // 2*65535/3
    // 4-bit
    try std.testing.expectEqual(
        @as(u8, 119),
        scaleTo(u8, 7, 4),
    ); // 7*255/15
    try std.testing.expectEqual(
        @as(u16, 30583),
        scaleTo(u16, 7, 4),
    ); // 7*4369
    // 8-bit
    try std.testing.expectEqual(
        @as(u8, 171),
        scaleTo(u8, 171, 8),
    );
    try std.testing.expectEqual(
        @as(u16, 0xABAB),
        scaleTo(u16, 0xAB, 8),
    );
    // 16-bit
    try std.testing.expectEqual(
        @as(u16, 0x1234),
        scaleTo(u16, 0x1234, 16),
    );
}

test "readSample unpacks sub-byte samples MSB-first" {
    const row = [_]u8{0b10_11_00_01};
    try std.testing.expectEqual(
        @as(u16, 0b10),
        readSample(&row, 0, 2),
    );
    try std.testing.expectEqual(
        @as(u16, 0b11),
        readSample(&row, 1, 2),
    );
    try std.testing.expectEqual(
        @as(u16, 0b00),
        readSample(&row, 2, 2),
    );
    try std.testing.expectEqual(
        @as(u16, 0b01),
        readSample(&row, 3, 2),
    );

    const row4 = [_]u8{0xF7};
    try std.testing.expectEqual(
        @as(u16, 15),
        readSample(&row4, 0, 4),
    );
    try std.testing.expectEqual(
        @as(u16, 7),
        readSample(&row4, 1, 4),
    );

    const row1 = [_]u8{0b10110001};
    try std.testing.expectEqual(
        @as(u16, 1),
        readSample(&row1, 2, 1),
    );
    try std.testing.expectEqual(
        @as(u16, 0),
        readSample(&row1, 5, 1),
    );
}

test "decode tiny truecolor pixel" {
    // 1x1 red pixel, truecolor 8-bit (same bytes as the library's own test).
    const png_bytes = [_]u8{
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
        0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xde, 0x00, 0x00, 0x00, 0x0c, 0x49, 0x44, 0x41,
        0x54, 0x08, 0xd7, 0x63, 0xf8, 0xcf, 0xc0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xdd, 0x8d,
        0xb0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e,
        0x44, 0xae, 0x42, 0x60, 0x82,
    };
    var input: std.Io.Reader = .fixed(&png_bytes);
    var img = try decodeCanonical(
        std.testing.allocator,
        &input,
        .rgba8,
    );
    defer std.testing.allocator.free(img.px);
    try std.testing.expectEqual(@as(u32, 1), img.probe.width);
    try std.testing.expectEqual(@as(u32, 1), img.probe.height);
    try std.testing.expectEqual(@as(u64, 1), img.pixels());
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 0, 255 },
        img.px,
    );
}

test "format describe and join" {
    var buf: [32]u8 = undefined;
    const rgb8 = Format{
        .color_type = .truecolor,
        .bit_depth = 8,
        .has_trns = false,
    };
    const rgba8 = Format{
        .color_type = .truecolor_alpha,
        .bit_depth = 8,
        .has_trns = false,
    };
    const gray16 = Format{
        .color_type = .grayscale,
        .bit_depth = 16,
        .has_trns = false,
    };
    const indexed4 = Format{
        .color_type = .indexed,
        .bit_depth = 4,
        .has_trns = true,
    };
    const indexed8 = Format{
        .color_type = .indexed,
        .bit_depth = 8,
        .has_trns = false,
    };

    try std.testing.expectEqualStrings(
        "RGB8",
        rgb8.describe(&buf),
    );
    try std.testing.expectEqualStrings(
        "RGBA8",
        rgba8.describe(&buf),
    );
    try std.testing.expectEqualStrings(
        "grayscale16",
        gray16.describe(&buf),
    );
    try std.testing.expectEqualStrings(
        "indexed4+tRNS",
        indexed4.describe(&buf),
    );

    try std.testing.expectEqualStrings(
        "RGBA8",
        joinDescribe(rgb8, rgba8, &buf),
    );
    try std.testing.expectEqualStrings(
        "RGBA16",
        joinDescribe(rgba8, gray16, &buf),
    );
    try std.testing.expectEqualStrings(
        "grayscale16",
        joinDescribe(gray16, gray16, &buf),
    );
    try std.testing.expectEqualStrings(
        "grayscale-alpha16",
        joinDescribe(
            gray16,
            Format{
                .color_type = .grayscale_alpha,
                .bit_depth = 8,
                .has_trns = false,
            },
            &buf,
        ),
    );
    try std.testing.expectEqualStrings(
        "RGBA16",
        joinDescribe(indexed4, gray16, &buf),
    );
    // indexed8 without tRNS has no alpha; with tRNS it joins to RGBA.
    try std.testing.expectEqualStrings(
        "RGB8",
        joinDescribe(rgb8, indexed8, &buf),
    );
    try std.testing.expectEqualStrings(
        "RGBA8",
        joinDescribe(rgb8, indexed4, &buf),
    );
    try std.testing.expect(!rgb8.eql(rgba8));
    try std.testing.expect(
        rgb8.eql(
            Format{
                .color_type = .truecolor,
                .bit_depth = 8,
                .has_trns = true,
            },
        ),
    );
}
