// BMP I/O tests - converted from Test_IO_BMP.ml
const std = @import("std");
const testing = std.testing;
const odiff = @import("root.zig");
const io = odiff.io;
const diff = odiff.diff;

const testing_allocator = testing.allocator;

fn loadImage(path: []const u8) !io.Image {
    return io.loadImage(testing_allocator, path, .precise) catch |err| {
        std.debug.print("Failed to load image: {s}\nError: {}\n", .{ path, err });
        return err;
    };
}

test "BMP: finds difference between 2 images" {
    var img1 = try loadImage("test/bmp/clouds.bmp");
    defer img1.deinit(testing_allocator);
    var img2 = try loadImage("test/bmp/clouds-2.bmp");
    defer img2.deinit(testing_allocator);

    var diff_output, const diff_count, const diff_percentage, var diff_lines, _ = try diff.compare(&img1, &img2, .{}, testing_allocator);
    defer if (diff_output) |*img| img.deinit(testing_allocator);
    defer if (diff_lines) |*lines| lines.deinit();

    try testing.expectEqual(@as(u32, 191), diff_count);
    try testing.expectApproxEqRel(@as(f64, 0.077), diff_percentage, 0.01);
}

test "BMP: diff of mask and no mask are equal" {
    var img1 = try loadImage("test/bmp/clouds.bmp");
    defer img1.deinit(testing_allocator);
    var img2 = try loadImage("test/bmp/clouds-2.bmp");
    defer img2.deinit(testing_allocator);

    // Compare without diff mask
    var no_mask_diff_output, const no_mask_diff_count, const no_mask_diff_percentage, var no_mask_diff_lines, _ = try diff.compare(&img1, &img2, .{ .output_diff_mask = false }, testing_allocator);
    defer if (no_mask_diff_output) |*img| img.deinit(testing_allocator);
    defer if (no_mask_diff_lines) |*lines| lines.deinit();

    // Compare with diff mask
    var img1_mask = try loadImage("test/bmp/clouds.bmp");
    defer img1_mask.deinit(testing_allocator);
    var img2_mask = try loadImage("test/bmp/clouds-2.bmp");
    defer img2_mask.deinit(testing_allocator);

    var with_mask_diff_output, const with_mask_diff_count, const with_mask_diff_percentage, var with_mask_diff_lines, _ = try diff.compare(&img1_mask, &img2_mask, .{ .output_diff_mask = true }, testing_allocator);
    defer if (with_mask_diff_output) |*img| img.deinit(testing_allocator);
    defer if (with_mask_diff_lines) |*lines| lines.deinit();

    try testing.expectEqual(no_mask_diff_count, with_mask_diff_count);
    try testing.expectApproxEqRel(no_mask_diff_percentage, with_mask_diff_percentage, 0.001);
}

test "BMP: creates correct diff output image" {
    var img1 = try loadImage("test/bmp/clouds.bmp");
    defer img1.deinit(testing_allocator);
    var img2 = try loadImage("test/bmp/clouds-2.bmp");
    defer img2.deinit(testing_allocator);

    var diff_output, _, _, var diff_lines, _ = try diff.compare(&img1, &img2, .{}, testing_allocator);
    defer if (diff_output) |*img| img.deinit(testing_allocator);
    defer if (diff_lines) |*lines| lines.deinit();

    try testing.expect(diff_output != null);

    var original_diff = try loadImage("test/bmp/clouds-diff.png");
    defer original_diff.deinit(testing_allocator);

    var diff_of_diff, const diff_of_diff_count, const diff_of_diff_percentage, var diff_of_diff_lines, _ = try diff.compare(&original_diff, &diff_output.?, .{}, testing_allocator);
    defer if (diff_of_diff) |*img| img.deinit(testing_allocator);
    defer if (diff_of_diff_lines) |*lines| lines.deinit();

    try testing.expectEqual(@as(u32, 0), diff_of_diff_count);
    try testing.expectApproxEqRel(@as(f64, 0.0), diff_of_diff_percentage, 0.001);
}

test "BMP: reads the same pixels as a PNG of the same image" {
    var bmp_img = try loadImage("test/bmp/colors.bmp");
    defer bmp_img.deinit(testing_allocator);
    var png_img = try loadImage("test/bmp/colors.png");
    defer png_img.deinit(testing_allocator);

    try testing.expectEqualSlices(u32, png_img.slice(), bmp_img.slice());
}

test "BMP: the unused byte of 32-bit pixels is not alpha" {
    // colors-32bit.bmp has no alpha channel and 0 in the 4th byte of every pixel
    var bmp_img = try loadImage("test/bmp/colors-32bit.bmp");
    defer bmp_img.deinit(testing_allocator);
    var png_img = try loadImage("test/bmp/colors.png");
    defer png_img.deinit(testing_allocator);

    try testing.expectEqualSlices(u32, png_img.slice(), bmp_img.slice());
}

test "BMP: keeps alpha when the header has a mask for it" {
    var bmp_img = try loadImage("test/bmp/colors-alpha.bmp");
    defer bmp_img.deinit(testing_allocator);
    var png_img = try loadImage("test/bmp/colors-alpha.png");
    defer png_img.deinit(testing_allocator);

    try testing.expectEqualSlices(u32, png_img.slice(), bmp_img.slice());
}

test "BMP: reads top-down images, the ones with a negative height" {
    var bmp_img = try loadImage("test/bmp/colors-top-down.bmp");
    defer bmp_img.deinit(testing_allocator);
    var png_img = try loadImage("test/bmp/colors.png");
    defer png_img.deinit(testing_allocator);

    try testing.expectEqualSlices(u32, png_img.slice(), bmp_img.slice());
}
