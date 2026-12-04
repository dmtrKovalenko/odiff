//! Differential test: every comparison path against the f64 reference, on random images.
//!
//! The point is to make it safe to change a comparison kernel (the Zig fixed-point
//! one, vxdiff.asm, rvv.c) or the loops around it. The oracle is a deliberately naive
//! per-pixel model built on color_delta.calculatePixelColorDelta. No kernel matches
//! the f64 reference bit for bit, so pixels whose delta lands within a small band of
//! the threshold may go either way; everything outside the band has to agree exactly.
//!
//! Runs as part of `zig build test-integration` with a fixed seed. To explore, or to
//! reproduce a failure:
//!
//!   zig build test-integration -Ddifferential-seed=<n> -Ddifferential-iterations=<n>

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

const odiff = @import("root.zig");
const io = odiff.io;
const diff = odiff.diff;
const color_delta = odiff.color_delta;
const test_options = @import("test_options");

const HAS_RVV = builtin.cpu.arch == .riscv64 and std.Target.riscv.featureSetHas(builtin.cpu.features, .v);

/// Mirrors MAX_YIQ_POSSIBLE_DELTA in diff.zig, which is private.
const MAX_YIQ_POSSIBLE_DELTA: f64 = 35215.0;

/// How far from the threshold, relative to it, a kernel may disagree with the f64
/// reference. The fixed-point kernel is the loosest one. Its rounded weights
/// overestimate the delta by up to 0.00047 at any threshold, and its 1/4096
/// quantisation adds to that as the threshold gets smaller: over billions of
/// near-threshold pixel pairs its verdict never differed from the reference
/// further than 0.0005 from the threshold at 0.1 and above, or 0.00066 at 0.01.
/// Thresholds below 0.01 would need a wider band. Do not widen it to make a
/// failure go away: the coefficient truncation fixed in #185 was a 0.0013 bias,
/// and it passes at 0.002.
const COMPARE_TOLERANCE: f64 = 0.001;
/// vxdiff.asm works in f32, which tracks the reference far more closely.
const ASM_TOLERANCE: f64 = 0.0001;

/// The only threshold vxdiff.asm supports; diff.compare routes to it for nothing else.
const ASM_THRESHOLD: f64 = 0.1;
const OTHER_THRESHOLDS = [_]f64{ 0.01, 0.05, 0.3, 0.5 };

/// Wide enough to cross the 16-pixel vector width three times and to leave every
/// possible leftover count for both the 16-wide Zig loop and the 4-wide asm loop.
const MAX_WIDTH: u32 = 48;
const MAX_HEIGHT: u32 = 8;

const Verdict = enum { same, differ, either };

fn maxDeltaFor(threshold: f64) f64 {
    return MAX_YIQ_POSSIBLE_DELTA * threshold * threshold;
}

fn classify(base_pixel: u32, comp_pixel: u32, max_delta: f64, tolerance: f64) Verdict {
    const delta = color_delta.calculatePixelColorDelta(base_pixel, comp_pixel);
    if (@abs(delta - max_delta) <= max_delta * tolerance) return .either;
    return if (delta > max_delta) .differ else .same;
}

fn isVisible(pixel: u32) bool {
    return (pixel >> 24) != 0;
}

const Case = struct {
    base: io.Image,
    comp: io.Image,
    threshold: f64,

    fn deinit(self: Case, allocator: std.mem.Allocator) void {
        self.base.deinit(allocator);
        self.comp.deinit(allocator);
    }

    fn sameLayout(self: Case) bool {
        return self.base.width == self.comp.width and self.base.height == self.comp.height;
    }

    fn maxDelta(self: Case) f64 {
        return maxDeltaFor(self.threshold);
    }

    /// Whether diff.compare hands the case to vxdiff.asm when enable_asm is set:
    /// only same-layout images at the default threshold.
    fn usesAsm(self: Case) bool {
        return diff.HAS_VXDIFF_ASM and self.sameLayout() and self.threshold == ASM_THRESHOLD;
    }

    /// What the reference says about the pixel at (x, y) of the base image. Where
    /// the comp image does not reach, a base pixel counts as different unless it
    /// is fully transparent.
    fn verdictAt(self: Case, x: u32, y: u32, tolerance: f64) Verdict {
        const base_pixel = self.base.readRawPixel(x, y);
        if (x >= self.comp.width or y >= self.comp.height) {
            return if (isVisible(base_pixel)) .differ else .same;
        }
        return classify(base_pixel, self.comp.readRawPixel(x, y), self.maxDelta(), tolerance);
    }

    /// Visible comp pixels lying outside the base image. They are counted as
    /// different but have no place in the diff output, which has the base layout.
    fn visibleCompOverflow(self: Case) u32 {
        var count: u32 = 0;
        for (0..self.comp.height) |y| {
            for (0..self.comp.width) |x| {
                if (x < self.base.width and y < self.base.height) continue;
                if (isVisible(self.comp.readRawPixel(@intCast(x), @intCast(y)))) count += 1;
            }
        }
        return count;
    }
};

/// Extremes come up far more often than uniform sampling would give: 0 and 255 are
/// where blending and clamping special cases live.
fn randomByte(random: std.Random) u8 {
    return switch (random.uintLessThan(u8, 4)) {
        0 => 0x00,
        1 => 0xFF,
        else => random.int(u8),
    };
}

fn randomAlpha(random: std.Random) u8 {
    return switch (random.uintLessThan(u8, 20)) {
        0...11 => 0xFF,
        12...14 => 0x00,
        // Low alpha is where the blend loses the most precision.
        15, 16 => random.uintLessThan(u8, 8),
        else => random.int(u8),
    };
}

fn randomPixel(random: std.Random) u32 {
    const r: u32 = randomByte(random);
    const g: u32 = randomByte(random);
    const b: u32 = randomByte(random);
    const a: u32 = randomAlpha(random);
    return r | (g << 8) | (b << 16) | (a << 24);
}

fn nudgeByte(random: std.Random, value: u8, amplitude: u8) u8 {
    const offset = random.intRangeAtMost(i16, -@as(i16, amplitude), amplitude);
    return @intCast(std.math.clamp(@as(i16, value) + offset, 0, 255));
}

/// `pixel` moved by `step` along `direction` in RGB, alpha untouched.
fn stepPixel(pixel: u32, direction: [3]f64, step: f64) u32 {
    var out: u32 = pixel & 0xFF000000;
    for (direction, 0..) |d, channel| {
        const shift: u5 = @intCast(channel * 8);
        const byte: f64 = @floatFromInt((pixel >> shift) & 0xFF);
        const moved: u32 = @intFromFloat(std.math.clamp(@round(byte + d * step), 0, 255));
        out |= moved << shift;
    }
    return out;
}

/// A pixel whose reference delta from `pixel` lands close to `target`. A kernel
/// that is slightly off only shows next to the threshold, and neither random
/// pixels nor fixed-size nudges end up there often enough. The delta is quadratic
/// in the step until a channel clamps, so rescaling the step twice gets close.
fn aimPixel(random: std.Random, pixel: u32, target: f64) u32 {
    var direction: [3]f64 = undefined;
    for (&direction) |*d| d.* = if (random.uintLessThan(u8, 4) == 0) 0 else random.float(f64) * 2 - 1;

    var step: f64 = 32;
    for (0..2) |_| {
        const delta = color_delta.calculatePixelColorDelta(pixel, stepPixel(pixel, direction, step));
        // Nothing to rescale: fully transparent, or already clamped on every channel.
        if (delta == 0) break;
        step *= @sqrt(target / delta);
    }
    return stepPixel(pixel, direction, step);
}

/// A pixel close to `pixel`, by a distance unrelated to the threshold.
fn nudgePixel(random: std.Random, pixel: u32, amplitude: u8) u32 {
    var out: u32 = 0;
    for (0..4) |channel| {
        const shift: u5 = @intCast(channel * 8);
        var byte: u8 = @truncate(pixel >> shift);
        const is_alpha = channel == 3;
        if (!is_alpha or random.uintLessThan(u8, 5) == 0) byte = nudgeByte(random, byte, amplitude);
        out |= @as(u32, byte) << shift;
    }
    return out;
}

fn allocImage(allocator: std.mem.Allocator, width: u32, height: u32) !io.Image {
    const data = try allocator.alloc(u32, width * height);
    return .{ .data = data.ptr, .len = data.len, .width = width, .height = height };
}

fn generateCase(allocator: std.mem.Allocator, random: std.Random) !Case {
    const width = random.intRangeAtMost(u32, 1, MAX_WIDTH);
    const height = random.intRangeAtMost(u32, 1, MAX_HEIGHT);
    const same_layout = random.uintLessThan(u8, 4) != 0;
    const comp_width = if (same_layout) width else random.intRangeAtMost(u32, 1, MAX_WIDTH);
    const comp_height = if (same_layout) height else random.intRangeAtMost(u32, 1, MAX_HEIGHT);

    const threshold = if (random.boolean())
        ASM_THRESHOLD
    else
        OTHER_THRESHOLDS[random.uintLessThan(usize, OTHER_THRESHOLDS.len)];

    // Per-case knobs, so some cases are nearly identical images (the vector loops'
    // skip-if-equal path) and others differ everywhere.
    const equal_percents = [_]u8{ 0, 50, 90, 99 };
    const amplitudes = [_]u8{ 2, 4, 12, 40, 160 };
    const equal_percent = equal_percents[random.uintLessThan(usize, equal_percents.len)];
    const amplitude = amplitudes[random.uintLessThan(usize, amplitudes.len)];

    const base = try allocImage(allocator, width, height);
    errdefer base.deinit(allocator);
    const comp = try allocImage(allocator, comp_width, comp_height);
    errdefer comp.deinit(allocator);

    for (base.slice()) |*pixel| pixel.* = randomPixel(random);

    for (0..comp_height) |y| {
        for (0..comp_width) |x| {
            const offset = y * comp_width + x;
            const has_base = x < width and y < height;
            if (!has_base) {
                comp.data[offset] = randomPixel(random);
                continue;
            }
            const base_pixel = base.data[y * width + x];
            comp.data[offset] = if (random.uintLessThan(u8, 100) < equal_percent)
                base_pixel
            else switch (random.uintLessThan(u8, 10)) {
                0...2 => aimPixel(random, base_pixel, maxDeltaFor(threshold)),
                3...6 => nudgePixel(random, base_pixel, amplitude),
                else => randomPixel(random),
            };
        }
    }

    return .{ .base = base, .comp = comp, .threshold = threshold };
}

/// The pixels a check disagrees with the reference on. Prints the first few, so
/// that a pattern (every 16th pixel, one row, only transparent ones) is visible.
const Mismatches = struct {
    const MAX_PRINTED = 8;

    case: Case,
    count: u32 = 0,

    fn add(self: *Mismatches, x: u32, y: u32, comptime fmt: []const u8, args: anytype) void {
        self.count += 1;
        if (self.count > MAX_PRINTED) return;

        const base_pixel = self.case.base.readRawPixel(x, y);
        std.debug.print("pixel ({d}, {d}): ", .{ x, y });
        std.debug.print(fmt, args);
        std.debug.print(", base 0x{X:0>8}", .{base_pixel});
        if (x < self.case.comp.width and y < self.case.comp.height) {
            const comp_pixel = self.case.comp.readRawPixel(x, y);
            std.debug.print(", comp 0x{X:0>8}, reference delta {d} vs max {d}", .{
                comp_pixel,
                color_delta.calculatePixelColorDelta(base_pixel, comp_pixel),
                self.case.maxDelta(),
            });
        }
        std.debug.print("\n", .{});
    }

    fn expectNone(self: Mismatches) !void {
        if (self.count == 0) return;
        if (self.count > MAX_PRINTED) {
            std.debug.print("... and {d} more pixels\n", .{self.count - MAX_PRINTED});
        }
        return error.TestUnexpectedResult;
    }
};

/// diff.compare with a diff mask: every pixel has to be marked, or left alone, as
/// the reference says, and the count has to be exactly the marks plus the comp
/// overflow. Checking positions rather than only the count means two opposite
/// mistakes cannot cancel out.
fn checkCompare(allocator: std.mem.Allocator, case: Case) anyerror!void {
    const options = diff.DiffOptions{
        .threshold = case.threshold,
        .capture_diff = true,
        .output_diff_mask = true,
    };
    var diff_output, const diff_count, _, var diff_lines, _ = try diff.compare(&case.base, &case.comp, options, allocator);
    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();

    const mask = diff_output.?;
    var mismatches: Mismatches = .{ .case = case };
    var marked: u32 = 0;
    for (0..case.base.height) |y_usize| {
        for (0..case.base.width) |x_usize| {
            const x: u32 = @intCast(x_usize);
            const y: u32 = @intCast(y_usize);
            const is_marked = mask.readRawPixel(x, y) == options.diff_pixel;
            if (is_marked) marked += 1;

            const expected_marked = switch (case.verdictAt(x, y, COMPARE_TOLERANCE)) {
                .either => continue,
                .differ => true,
                .same => false,
            };
            if (is_marked != expected_marked) {
                mismatches.add(x, y, "expected {s}", .{if (expected_marked) "different" else "same"});
            }
        }
    }
    try mismatches.expectNone();

    // compareRVV does not count comp pixels lying outside the base image yet, so
    // on RVV they are left out of the expected count. Everything else is checked.
    const comp_overflow = if (HAS_RVV) 0 else case.visibleCompOverflow();
    try testing.expectEqual(marked + comp_overflow, diff_count);

    // The count must not depend on whether a diff image was asked for.
    var options_no_capture = options;
    options_no_capture.capture_diff = false;
    var no_output, const count_no_capture, _, var no_lines, _ = try diff.compare(&case.base, &case.comp, options_no_capture, allocator);
    defer if (no_output) |*img| img.deinit(allocator);
    defer if (no_lines) |*lines| lines.deinit();
    try testing.expectEqual(diff_count, count_no_capture);

    // Nor on enable_asm, for a case vxdiff.asm must not be given. The cases it
    // is given are checked by checkAsm.
    if (!case.usesAsm()) {
        var options_asm = options_no_capture;
        options_asm.enable_asm = true;
        var asm_output, const count_asm, _, var asm_lines, _ = try diff.compare(&case.base, &case.comp, options_asm, allocator);
        defer if (asm_output) |*img| img.deinit(allocator);
        defer if (asm_lines) |*lines| lines.deinit();
        try testing.expectEqual(diff_count, count_asm);
    }
}

/// Finds the pixels behind a wrong vxdiff.asm count, which says nothing about
/// where it went wrong. Each pixel is tried alone: with every other pixel equal
/// in both images, the count has to be exactly that pixel's verdict.
fn expectAsmPixelsAlone(allocator: std.mem.Allocator, case: Case) !void {
    const isolated = try allocImage(allocator, case.base.width, case.base.height);
    defer isolated.deinit(allocator);
    @memcpy(isolated.slice(), case.base.slice());

    var mismatches: Mismatches = .{ .case = case };
    for (0..case.base.height) |y_usize| {
        for (0..case.base.width) |x_usize| {
            const x: u32 = @intCast(x_usize);
            const y: u32 = @intCast(y_usize);
            const expected: u32 = switch (case.verdictAt(x, y, ASM_TOLERANCE)) {
                .either => continue,
                .differ => 1,
                .same => 0,
            };

            const offset = y * case.base.width + x;
            isolated.data[offset] = case.comp.data[offset];
            defer isolated.data[offset] = case.base.data[offset];

            var count: u32 = 0;
            try diff.compareAVX(&case.base, &isolated, &count);
            if (count != expected) {
                mismatches.add(x, y, "vxdiff counted {d} with only this pixel changed, expected {d}", .{ count, expected });
            }
        }
    }
    try mismatches.expectNone();
}

/// vxdiff.asm only returns a count, so the check is a range: at least every pixel
/// the reference is sure about, at most those plus the ones inside the band.
fn checkAsm(allocator: std.mem.Allocator, case: Case) anyerror!void {
    if (!case.usesAsm()) return;

    var sure: u32 = 0;
    var unsure: u32 = 0;
    for (0..case.base.height) |y| {
        for (0..case.base.width) |x| {
            switch (case.verdictAt(@intCast(x), @intCast(y), ASM_TOLERANCE)) {
                .differ => sure += 1,
                .either => unsure += 1,
                .same => {},
            }
        }
    }

    var asm_count: u32 = 0;
    try diff.compareAVX(&case.base, &case.comp, &asm_count);
    if (asm_count < sure or asm_count > sure + unsure) {
        std.debug.print("vxdiff counted {d}, reference allows {d}..{d}\n", .{ asm_count, sure, sure + unsure });
        try expectAsmPixelsAlone(allocator, case);
        std.debug.print("no pixel reproduces it on its own\n", .{});
        return error.TestUnexpectedResult;
    }

    // diff.compare has to reach the same kernel when asked to. Falling back to
    // the fixed-point path shows as a different count on near-threshold pixels.
    const options = diff.DiffOptions{
        .threshold = case.threshold,
        .capture_diff = false,
        .enable_asm = true,
    };
    var diff_output, const routed_count, _, var diff_lines, _ = try diff.compare(&case.base, &case.comp, options, allocator);
    defer if (diff_output) |*img| img.deinit(allocator);
    defer if (diff_lines) |*lines| lines.deinit();
    try testing.expectEqual(asm_count, routed_count);
}

fn forEachCase(comptime check: fn (std.mem.Allocator, Case) anyerror!void) !void {
    // Case i runs on seed + i, so a failure names a seed that replays that one case.
    for (0..test_options.differential_iterations) |i| {
        const case_seed = test_options.differential_seed +% i;
        var prng: std.Random.DefaultPrng = .init(case_seed);
        const case = try generateCase(testing.allocator, prng.random());
        defer case.deinit(testing.allocator);

        errdefer std.debug.print(
            \\differential test failed: base {d}x{d}, comp {d}x{d}, threshold {d}
            \\reproduce with: zig build test-integration -Ddifferential-seed={d} -Ddifferential-iterations=1
            \\
        , .{ case.base.width, case.base.height, case.comp.width, case.comp.height, case.threshold, case_seed });

        try check(testing.allocator, case);
    }
}

test "differential: diff.compare agrees with the f64 reference on random images" {
    try forEachCase(checkCompare);
}

test "differential: vxdiff.asm agrees with the f64 reference on random images" {
    // Skipped rather than passed, so that a run shows whether the kernel was exercised.
    if (!diff.HAS_VXDIFF_ASM) return error.SkipZigTest;
    try forEachCase(checkAsm);
}
