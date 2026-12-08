const std = @import("std");
const Image = @import("io.zig").Image;
const c = @cImport({
    @cInclude("spng.h");
});
const z = @cImport({
    @cInclude("zlib.h");
});

pub fn load(allocator: std.mem.Allocator, data: []const u8) !Image {
    const ctx = c.spng_ctx_new(0) orelse return error.OutOfMemory;
    defer c.spng_ctx_free(ctx);

    // Ignore and don't calculate chunk CRC's for better performance
    _ = c.spng_set_crc_action(ctx, c.SPNG_CRC_USE, c.SPNG_CRC_USE);

    const limit = 1024 * 1024 * 64;
    _ = c.spng_set_chunk_limits(ctx, limit, limit);

    if (c.spng_set_png_buffer(ctx, @ptrCast(data.ptr), @intCast(data.len)) != 0)
        return error.DecoderFailure;

    var ihdr: c.spng_ihdr = undefined;
    if (c.spng_get_ihdr(ctx, &ihdr) != 0) return error.DecoderFailure;

    var out_size: usize = 0;
    if (c.spng_decoded_image_size(ctx, c.SPNG_FMT_RGBA8, &out_size) != 0)
        return error.DecoderFailure;

    const result_data = try allocator.alignedAlloc(u8, .of(u32), out_size);
    errdefer allocator.free(result_data);

    if (c.spng_decode_image(ctx, @ptrCast(result_data.ptr), out_size, c.SPNG_FMT_RGBA8, c.SPNG_DECODE_TRNS) != 0)
        return error.DecoderFailure;

    return Image{
        .width = ihdr.width,
        .height = ihdr.height,
        .data = @ptrCast(result_data),
        .len = result_data.len / @sizeOf(u32),
    };
}

pub fn save(img: Image, file: std.Io.File, io: std.Io) !void {
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);

    if (try encodeBands(img, &file_writer.interface)) {
        try file_writer.interface.flush();
        return;
    }

    const ctx = try encoderContext(img);
    defer c.spng_ctx_free(ctx);

    if (c.spng_set_png_stream(
        ctx,
        struct {
            pub fn writeFn(_: ?*c.spng_ctx, user_data: ?*anyopaque, src: ?*anyopaque, len: usize) callconv(.c) c_int {
                const w: *std.Io.Writer = @ptrCast(@alignCast(user_data.?));
                const src_slice = @as([*]const u8, @ptrCast(src.?))[0..len];
                w.writeAll(src_slice) catch |err| {
                    std.log.err("writePNG: failed to write data: {}", .{err});
                    return c.SPNG_IO_ERROR;
                };
                return 0;
            }
        }.writeFn,
        @ptrCast(@alignCast(&file_writer.interface)),
    ) != 0) return error.EncoderFailure;

    try encode(ctx, img);
    try file_writer.interface.flush();
}

// Parallel encoder. The rows are split into bands and every band is deflated on its
// own thread as an independent raw deflate stream that ends on a byte boundary
// (Z_SYNC_FLUSH), the way pigz does it. Concatenated they form one valid zlib stream,
// so the file is a regular PNG. Each band becomes one IDAT chunk.

/// Raw bytes a band has to hold before another thread is worth it
const MIN_BAND_BYTES: usize = 1 << 20;
const MAX_BANDS: usize = 64;
const ZLIB_HEADER = [2]u8{ 0x78, 0x01 };
const CHUNK_PREFIX_LEN: usize = 8;

const Band = struct {
    img: Image,
    first_row: usize,
    row_count: usize,
    first: bool,
    last: bool,
    /// A complete IDAT chunk: length, type, data and crc
    chunk: []u8 = &.{},
    chunk_len: usize = 0,
    adler: c_ulong = 1,
    raw_len: usize = 0,
    failed: bool = false,

    fn run(self: *Band) void {
        self.compress() catch {
            self.failed = true;
        };
    }

    fn compress(self: *Band) !void {
        const row_bytes = @as(usize, self.img.width) * 4;
        self.raw_len = (row_bytes + 1) * self.row_count;

        var stream = std.mem.zeroes(z.z_stream);
        if (z.deflateInit2_(&stream, 1, z.Z_DEFLATED, -15, 8, z.Z_DEFAULT_STRATEGY, z.ZLIB_VERSION, @sizeOf(z.z_stream)) != z.Z_OK)
            return error.EncoderFailure;
        defer _ = z.deflateEnd(&stream);

        const data_capacity = z.deflateBound(&stream, @intCast(self.raw_len)) + self.raw_len / 1024 + 1024;
        // a chunk length is 31 bits
        if (data_capacity > std.math.maxInt(i32)) return error.EncoderFailure;
        self.chunk = try std.heap.page_allocator.alloc(u8, CHUNK_PREFIX_LEN + ZLIB_HEADER.len + data_capacity + 4);

        var data_len: usize = 0;
        if (self.first) {
            @memcpy(self.chunk[CHUNK_PREFIX_LEN..][0..ZLIB_HEADER.len], &ZLIB_HEADER);
            data_len = ZLIB_HEADER.len;
        }
        stream.next_out = self.chunk.ptr + CHUNK_PREFIX_LEN + data_len;
        stream.avail_out = @intCast(data_capacity);

        const filter_none = [1]u8{0};
        const pixels: [*]const u8 = @ptrCast(self.img.data);
        for (self.first_row..self.first_row + self.row_count) |row| {
            const row_ptr = pixels + row * row_bytes;

            stream.next_in = @constCast(&filter_none);
            stream.avail_in = 1;
            if (z.deflate(&stream, z.Z_NO_FLUSH) != z.Z_OK or stream.avail_in != 0) return error.EncoderFailure;

            stream.next_in = @constCast(row_ptr);
            stream.avail_in = @intCast(row_bytes);
            if (z.deflate(&stream, z.Z_NO_FLUSH) != z.Z_OK or stream.avail_in != 0) return error.EncoderFailure;

            self.adler = z.adler32(self.adler, &filter_none, 1);
            self.adler = z.adler32(self.adler, row_ptr, @intCast(row_bytes));
        }

        if (self.last) {
            if (z.deflate(&stream, z.Z_FINISH) != z.Z_STREAM_END) return error.EncoderFailure;
        } else {
            // with no room left the flush might be incomplete
            if (z.deflate(&stream, z.Z_SYNC_FLUSH) != z.Z_OK or stream.avail_out == 0) return error.EncoderFailure;
        }
        data_len += data_capacity - stream.avail_out;

        self.chunk_len = finishChunk(self.chunk, data_len);
    }

    fn deinit(self: *Band) void {
        if (self.chunk.len > 0) std.heap.page_allocator.free(self.chunk);
    }
};

/// Fills in the length, the type and the crc around `data_len` bytes of IDAT data
/// that start at CHUNK_PREFIX_LEN. Returns the length of the whole chunk.
fn finishChunk(chunk: []u8, data_len: usize) usize {
    std.mem.writeInt(u32, chunk[0..4], @intCast(data_len), .big);
    @memcpy(chunk[4..8], "IDAT");
    const crc = z.crc32(0, chunk.ptr + 4, @intCast(4 + data_len));
    std.mem.writeInt(u32, chunk[CHUNK_PREFIX_LEN + data_len ..][0..4], @intCast(crc), .big);
    return CHUNK_PREFIX_LEN + data_len + 4;
}

fn writeChunk(writer: *std.Io.Writer, chunk_type: *const [4]u8, data: []const u8) !void {
    var header: [8]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @intCast(data.len), .big);
    @memcpy(header[4..8], chunk_type);
    var crc = z.crc32(0, header[4..8], 4);
    if (data.len > 0) crc = z.crc32(crc, data.ptr, @intCast(data.len));
    var trailer: [4]u8 = undefined;
    std.mem.writeInt(u32, &trailer, @intCast(crc), .big);

    try writer.writeAll(&header);
    try writer.writeAll(data);
    try writer.writeAll(&trailer);
}

/// Writes the image as a PNG compressed on several threads. Returns false, with
/// nothing written, when the image is too small for that or a band failed: the
/// caller then encodes on one thread.
fn encodeBands(img: Image, writer: *std.Io.Writer) !bool {
    if (img.width == 0 or img.height == 0) return false;
    if (img.len != @as(usize, img.width) * @as(usize, img.height)) return false;

    const raw_len = (@as(usize, img.width) * 4 + 1) * @as(usize, img.height);
    const cpu_count = std.Thread.getCpuCount() catch 1;
    const band_count = @min(@min(cpu_count, MAX_BANDS), @min(raw_len / MIN_BAND_BYTES, @as(usize, img.height)));
    if (band_count < 2) return false;

    var bands: [MAX_BANDS]Band = undefined;
    var threads: [MAX_BANDS]?std.Thread = @splat(null);
    const rows_per_band = (@as(usize, img.height) + band_count - 1) / band_count;

    var used: usize = 0;
    var first_row: usize = 0;
    while (first_row < img.height) : (used += 1) {
        const row_count = @min(rows_per_band, @as(usize, img.height) - first_row);
        bands[used] = .{
            .img = img,
            .first_row = first_row,
            .row_count = row_count,
            .first = used == 0,
            .last = first_row + row_count == img.height,
        };
        first_row += row_count;
    }
    defer for (bands[0..used]) |*band| band.deinit();

    // the calling thread takes the last band
    for (bands[0 .. used - 1], threads[0 .. used - 1]) |*band, *thread| {
        thread.* = std.Thread.spawn(.{}, Band.run, .{band}) catch null;
    }
    bands[used - 1].run();
    for (bands[0 .. used - 1], threads[0 .. used - 1]) |*band, thread| {
        if (thread) |t| t.join() else band.run();
    }

    var adler: c_ulong = 1;
    for (bands[0..used]) |*band| {
        if (band.failed) return false;
        adler = z.adler32_combine(adler, band.adler, @intCast(band.raw_len));
    }

    try writer.writeAll("\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    // 8 bits per channel, truecolor with alpha, deflate, adaptive filtering, no interlace
    ihdr[8..13].* = .{ 8, 6, 0, 0, 0 };
    try writeChunk(writer, "IHDR", &ihdr);

    for (bands[0..used]) |*band| try writer.writeAll(band.chunk[0..band.chunk_len]);

    // the checksum that ends the zlib stream
    var adler_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_bytes, @intCast(adler), .big);
    try writeChunk(writer, "IDAT", &adler_bytes);
    try writeChunk(writer, "IEND", "");
    return true;
}

pub fn encodeAlloc(allocator: std.mem.Allocator, img: Image) ![]u8 {
    const ctx = try encoderContext(img);
    defer c.spng_ctx_free(ctx);

    var bytes = std.array_list.Managed(u8).init(allocator);
    errdefer bytes.deinit();

    if (c.spng_set_png_stream(
        ctx,
        struct {
            pub fn writeFn(_: ?*c.spng_ctx, user_data: ?*anyopaque, src: ?*anyopaque, len: usize) callconv(.c) c_int {
                const list: *std.array_list.Managed(u8) = @ptrCast(@alignCast(user_data.?));
                const src_slice = @as([*]const u8, @ptrCast(src.?))[0..len];
                list.appendSlice(src_slice) catch |err| {
                    std.log.err("encodePNG: failed to write data: {}", .{err});
                    return c.SPNG_IO_ERROR;
                };
                return 0;
            }
        }.writeFn,
        @ptrCast(@alignCast(&bytes)),
    ) != 0) return error.EncoderFailure;

    try encode(ctx, img);
    return bytes.toOwnedSlice();
}

fn encoderContext(img: Image) !*c.spng_ctx {
    const ctx = c.spng_ctx_new(c.SPNG_CTX_ENCODER) orelse return error.OutOfMemory;
    errdefer c.spng_ctx_free(ctx);

    var ihdr = c.spng_ihdr{
        .width = img.width,
        .height = img.height,
        .bit_depth = 8,
        .color_type = c.SPNG_COLOR_TYPE_TRUECOLOR_ALPHA,
        .compression_method = 0,
        .filter_method = c.SPNG_FILTER_NONE,
        .interlace_method = c.SPNG_INTERLACE_NONE,
    };
    if (c.spng_set_ihdr(ctx, &ihdr) != 0) return error.EncoderFailure;

    // Performance optimizations from libspng encode.md:
    // - Disable filtering (already fast, increases file size but maximizes speed)
    // - Set compression level to 1 (3x faster with only ~10% file size increase)
    if (c.spng_set_option(ctx, c.SPNG_FILTER_CHOICE, c.SPNG_DISABLE_FILTERING) != 0) return error.EncoderFailure;
    if (c.spng_set_option(ctx, c.SPNG_IMG_COMPRESSION_LEVEL, 1) != 0) return error.EncoderFailure;

    return ctx;
}

fn encode(ctx: *c.spng_ctx, img: Image) !void {
    const u8_slice: []u8 = @ptrCast(img.slice());
    const res = c.spng_encode_image(ctx, u8_slice.ptr, u8_slice.len, c.SPNG_FMT_PNG, c.SPNG_ENCODE_FINALIZE);
    if (res != 0) {
        const err_msg = std.mem.span(c.spng_strerror(res));
        std.log.err("encodePNG: failed to encode image {s}", .{err_msg});
        return error.EncoderFailure;
    }
}
