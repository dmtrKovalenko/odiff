const std = @import("std");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectApproxEqRel = testing.expectApproxEqRel;

const odiff = @import("root.zig");
const image_io = odiff.io;
const diff = odiff.diff;
const color_delta = odiff.color_delta;

fn loadTestImage(path: []const u8, allocator: std.mem.Allocator) !image_io.Image {
    return image_io.loadImage(allocator, path, .precise) catch |err| {
        std.debug.print("Failed to load image: {s}\nError: {}\n", .{ path, err });
        return err;
    };
}

test "antialiasing: does not count anti-aliased pixels as different" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var img1 = try loadTestImage("test/aa/antialiasing-on.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/aa/antialiasing-off.png", allocator);
    defer img2.deinit(allocator);

    const options = diff.DiffOptions{
        .antialiasing = true,
        .output_diff_mask = false,
    };

    var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img1, &img2, options, allocator);
    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();

    try expectEqual(@as(u32, 38), diff_count);
    try expectApproxEqRel(@as(f64, 0.095), diff_percentage, 0.001);
}

test "antialiasing: tests different sized AA images" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var img1 = try loadTestImage("test/aa/antialiasing-on.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/aa/antialiasing-off-small.png", allocator);
    defer img2.deinit(allocator);

    const options = diff.DiffOptions{
        .antialiasing = true,
        .output_diff_mask = true,
    };

    var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img1, &img2, options, allocator);
    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();

    try expectEqual(@as(u32, 417), diff_count); // diffPixels
    try expectApproxEqRel(@as(f64, 1.0425), diff_percentage, 0.01); // diffPercentage
}

test "antialiasing: a sibling needs equal neighbours in both images" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Pixel (4, 2) turns from black to red. Its darkest sibling has 3 equal neighbours
    // only in the base image and its brightest only in the compared one, so it is a
    // real change, not anti-aliasing.
    var img1 = try loadTestImage("test/aa/siblings-base.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/aa/siblings-comp.png", allocator);
    defer img2.deinit(allocator);

    const options = diff.DiffOptions{
        .antialiasing = true,
        .output_diff_mask = false,
    };

    var diff_output, const diff_count, _, var diff_lines, _ = try diff.compare(&img1, &img2, options, allocator);
    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();

    try expectEqual(@as(u32, 5), diff_count);
}

test "threshold: uses provided threshold" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var img1 = try loadTestImage("test/png/orange.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/png/orange_changed.png", allocator);
    defer img2.deinit(allocator);

    const options = diff.DiffOptions{
        .threshold = 0.5,
    };

    var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img1, &img2, options, allocator);
    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();

    try expectEqual(@as(u32, 25), diff_count); // diffPixels
    try expectApproxEqRel(@as(f64, 0.020948550360315066), diff_percentage, 0.001); // diffPercentage - Zig implementation value
}

test "ignore regions: uses provided ignore regions" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var img1 = try loadTestImage("test/png/orange.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/png/orange_changed.png", allocator);
    defer img2.deinit(allocator);

    const ignore_regions = [_]diff.IgnoreRegion{
        .{ .x1 = 150, .y1 = 30, .x2 = 310, .y2 = 105 },
        .{ .x1 = 20, .y1 = 175, .x2 = 105, .y2 = 200 },
    };

    const options = diff.DiffOptions{
        .ignore_regions = &ignore_regions,
    };

    var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img1, &img2, options, allocator);
    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();

    try expectEqual(@as(u32, 0), diff_count); // diffPixels
    try expectApproxEqRel(@as(f64, 0.0), diff_percentage, 0.001); // diffPercentage
}

test "diff color: creates diff output image with custom green diff color" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var img1 = try loadTestImage("test/png/orange.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/png/orange_changed.png", allocator);
    defer img2.deinit(allocator);

    const green_pixel: u32 = 4278255360; // #00ff00 in int32 representation

    const options = diff.DiffOptions{
        .diff_pixel = green_pixel,
    };

    var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img1, &img2, options, allocator);
    _ = diff_count;
    _ = diff_percentage;

    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();

    try expect(diff_output != null); // diffOutput should exist

    if (diff_output) |diff_output_img| {
        var original_diff = try loadTestImage("test/png/orange_diff_green.png", allocator);
        defer original_diff.deinit(allocator);

        const compare_options = diff.DiffOptions{};
        var nested_diff_output, const nested_diff_count, const nested_diff_percentage, var nested_diff_lines, _ = try diff.compare(&original_diff, &diff_output_img, compare_options, allocator);
        defer if (nested_diff_output) |*img| img.deinit(allocator);
        defer if (nested_diff_lines) |*lines| lines.deinit();

        try expect(nested_diff_output != null); // diffMaskOfDiff should exist

        // If there are differences, save debug images
        if (nested_diff_count > 0) {
            try image_io.saveImage(diff_output_img, "test/png/diff-output-green.png");
            if (nested_diff_output) |diff_mask| {
                try image_io.saveImage(diff_mask, "test/png/diff-of-diff-green.png");
            }
        }

        try expectEqual(@as(u32, 0), nested_diff_count); // diffOfDiffPixels
        try expectApproxEqRel(@as(f64, 0.0), nested_diff_percentage, 0.001); // diffOfDiffPercentage
    }
}

test "blendSemiTransparentColor: blend semi-transparent colors" {
    const testBlend = struct {
        fn call(r: f64, g: f64, b: f64, a: f64, expected_r: f64, expected_g: f64, expected_b: f64, expected_a: f64) !void {
            const pixel = color_delta.Pixel{ .r = r, .g = g, .b = b, .a = a };
            const blended = color_delta.blendSemiTransparentPixel(pixel);

            try expectApproxEqRel(expected_r, blended.r, 0.01);
            try expectApproxEqRel(expected_g, blended.g, 0.01);
            try expectApproxEqRel(expected_b, blended.b, 0.01);
            try expectApproxEqRel(expected_a, blended.a, 0.01);
        }
    }.call;

    try testBlend(0.0, 128.0, 255.0, 255.0, 0.0, 128.0, 255.0, 1.0);
    try testBlend(0.0, 128.0, 255.0, 0.0, 255.0, 255.0, 255.0, 0.0);
    try testBlend(0.0, 128.0, 255.0, 5.0, 250.0, 252.51, 255.0, 0.0196078431372549); // Mathematically correct value
    try testBlend(0.0, 128.0, 255.0, 51.0, 204.0, 229.6, 255.0, 0.2);
    try testBlend(0.0, 128.0, 255.0, 128.0, 127.0, 191.25, 255.0, 0.5);
}

test "layoutDifference: diff images with different layouts" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var img1 = try loadTestImage("test/png/white4x4.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/png/purple8x8.png", allocator);
    defer img2.deinit(allocator);

    const options = diff.DiffOptions{
        .antialiasing = false,
        .output_diff_mask = false,
    };

    {
        var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img1, &img2, options, allocator);
        defer if (diff_output) |*img| img.deinit(allocator);
        defer if (diff_lines) |*lines| lines.deinit();

        try expectEqual(@as(u32, 64), diff_count); // diffPixels - includes extra comp pixels
        try expectApproxEqRel(@as(f64, 100.0), diff_percentage, 0.001); // diffPercentage - 64/max(4,8)^2
    }
    {
        var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img2, &img1, options, allocator);
        defer if (diff_output) |*img| img.deinit(allocator);
        defer if (diff_lines) |*lines| lines.deinit();

        try expectEqual(@as(u32, 64), diff_count); // diffPixels
        try expectApproxEqRel(@as(f64, 100.0), diff_percentage, 0.001); // diffPercentage - 64/max(8,4)^2
    }
}

test "layoutDifference: diff images with different layouts (2)" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var img1 = try loadTestImage("test/png/odiff-logo-dark.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/png/odiff-logo-dark-rotated.png", allocator);
    defer img2.deinit(allocator);

    const options = diff.DiffOptions{};

    {
        var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img1, &img2, options, allocator);
        defer if (diff_output) |*img| img.deinit(allocator);
        defer if (diff_lines) |*lines| lines.deinit();

        try expectEqual(@as(u32, 2270071), diff_count); // diffPixels - includes extra comp pixels
        try expectApproxEqRel(@as(f64, 50.56), diff_percentage, 0.01); // diffPercentage - uses bounding box denominator
    }
    {
        var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img2, &img1, options, allocator);
        defer if (diff_output) |*img| img.deinit(allocator);
        defer if (diff_lines) |*lines| lines.deinit();

        try expectEqual(@as(u32, 2270071), diff_count); // diffPixels - includes extra comp pixels
        try expectApproxEqRel(@as(f64, 50.56), diff_percentage, 0.01); // diffPercentage - uses bounding box denominator
    }
}

// Bug pinning https://github.com/dmtrKovalenko/odiff/issues/149
test "isInIgnoreRegion: should only mark rectangular region pixels, not entire linear range (bug #149)" {
    const regions = [_]diff.IgnoreRegion{
        .{ .x1 = 70, .y1 = 50, .x2 = 90, .y2 = 52 },
    };

    // inside the rectangle, corners included
    try expect(diff.isInIgnoreRegion(75, 50, &regions));
    try expect(diff.isInIgnoreRegion(80, 51, &regions));
    try expect(diff.isInIgnoreRegion(85, 52, &regions));
    try expect(diff.isInIgnoreRegion(70, 50, &regions));
    try expect(diff.isInIgnoreRegion(90, 52, &regions));

    // outside the rectangle but within its linear range of offsets
    try expect(!diff.isInIgnoreRegion(10, 50, &regions));
    try expect(!diff.isInIgnoreRegion(10, 51, &regions));
    try expect(!diff.isInIgnoreRegion(10, 52, &regions));
    try expect(!diff.isInIgnoreRegion(69, 51, &regions));
    try expect(!diff.isInIgnoreRegion(91, 51, &regions));
    try expect(!diff.isInIgnoreRegion(80, 49, &regions));
    try expect(!diff.isInIgnoreRegion(80, 53, &regions));
}

test "ignore region wider than the image does not reach into the next row" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // 4x3, every pixel differs
    var base_pixels = [_]u32{0xFF000000} ** 12;
    var comp_pixels = [_]u32{0xFFFFFFFF} ** 12;
    const base = image_io.Image{ .data = &base_pixels, .len = 12, .width = 4, .height = 3 };
    const comp = image_io.Image{ .data = &comp_pixels, .len = 12, .width = 4, .height = 3 };

    // row 0 from x = 2 on; x2 is past the right edge
    const regions = [_]diff.IgnoreRegion{.{ .x1 = 2, .y1 = 0, .x2 = 5, .y2 = 0 }};
    const options = diff.DiffOptions{ .ignore_regions = &regions, .capture_diff = false };
    _, const diff_count, _, _, _ = try diff.compare(&base, &comp, options, allocator);
    try expectEqual(@as(u32, 10), diff_count);
}

test "diff_cols: captures ordered distinct column indexes with different pixels" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var img1 = try loadTestImage("test/png/orange.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/png/orange_diff.png", allocator);
    defer img2.deinit(allocator);

    const options = diff.DiffOptions{
        .capture_diff = false,
        .diff_lines = true,
        .diff_cols = true,
    };

    var diff_output, const diff_count, _, var diff_lines, var diff_cols = try diff.compare(&img1, &img2, options, allocator);
    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();
    defer if (diff_cols) |*cols| cols.deinit();

    try expect(diff_count > 0);
    try expect(diff_cols != null);
    try expect(diff_cols.?.count > 0);

    // Column indexes must be ordered and distinct
    const cols = diff_cols.?.getItems();
    var i: usize = 1;
    while (i < cols.len) : (i += 1) {
        try expect(cols[i - 1] < cols[i]);
    }

    // All columns must be within image bounds
    try expect(cols[cols.len - 1] < @max(img1.width, img2.width));

    // Combined with diff_lines this gives the rectangle of the changes
    try expect(diff_lines.?.count > 0);
}

test "diff_cols + diff_lines: derives the bounding rectangle of the changes" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var img1 = try loadTestImage("test/png/orange.png", allocator);
    defer img1.deinit(allocator);

    var img2 = try loadTestImage("test/png/orange_diff.png", allocator);
    defer img2.deinit(allocator);

    const options = diff.DiffOptions{
        .capture_diff = false,
        .diff_lines = true,
        .diff_cols = true,
    };

    var diff_output, const diff_count, _, var diff_lines, var diff_cols = try diff.compare(&img1, &img2, options, allocator);
    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();
    defer if (diff_cols) |*cols| cols.deinit();

    try expect(diff_count > 0);

    const lines = diff_lines.?.getItems();
    const cols = diff_cols.?.getItems();
    try expect(lines.len > 0);
    try expect(cols.len > 0);

    // Rectangle of the changes: first/last captured column and line
    const rect = diff.IgnoreRegion{
        .x1 = cols[0],
        .y1 = lines[0],
        .x2 = cols[cols.len - 1],
        .y2 = lines[lines.len - 1],
    };

    try expectEqual(@as(u32, 28), rect.x1);
    try expectEqual(@as(u32, 37), rect.y1);
    try expectEqual(@as(u32, 294), rect.x2);
    try expectEqual(@as(u32, 191), rect.y2);

    // Sanity: ignoring exactly that rectangle must remove every diff pixel
    const ignore_options = diff.DiffOptions{
        .capture_diff = false,
        .ignore_regions = &[_]diff.IgnoreRegion{rect},
    };
    var ignored_output, const ignored_count, _, var ignored_lines, var ignored_cols = try diff.compare(&img1, &img2, ignore_options, allocator);
    defer if (ignored_output) |*img| img.deinit(allocator);
    defer if (ignored_lines) |*l| l.deinit();
    defer if (ignored_cols) |*c| c.deinit();

    try expectEqual(@as(u32, 0), ignored_count);
}
