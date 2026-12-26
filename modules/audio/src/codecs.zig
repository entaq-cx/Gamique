//! Pure-Zig FLAC & Ogg Vorbis audio decoders plus magic-sniffing `decodeAudio`.
//!
//! - **FLAC**: parses `fLaC` + `STREAMINFO`, frame headers with CRC-8/CRC-16,
//!   `CONSTANT`/`VERBATIM`/`FIXED` (orders 0..4)/`LPC` subframes, `RICE`/`RICE2`
//!   residuals, and independent/left-side/right-side/mid-side stereo decorrelation.
//! - **Ogg Vorbis**: parses `OggS` pages with CRC-32 + packet lacing reassembly
//!   and Vorbis I identification/comment/setup headers (codebooks, Huffman trees,
//!   VQ lookup 1/2, floor 1 piecewise-linear + dB table, residues 0/1/2, polar
//!   channel coupling, modes) with windowing, IMDCT, and overlap-add synthesis.

const std = @import("std");
const Allocator = std.mem.Allocator;
const clip_mod = @import("clip.zig");
const AudioClip = clip_mod.AudioClip;

/// Auto-detects WAV (`RIFF`), FLAC (`fLaC`), or Ogg Vorbis (`OggS`) and decodes to interleaved `f32`.
pub fn decodeAudio(gpa: Allocator, bytes: []const u8) !AudioClip {
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "RIFF")) {
        return clip_mod.decodeWav(gpa, bytes);
    }
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "fLaC")) {
        return decodeFlac(gpa, bytes);
    }
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "OggS")) {
        return decodeOggVorbis(gpa, bytes);
    }
    return error.UnsupportedAudioFormat;
}

// ---------------------------------------------------------------------------
// Bit Reader Helpers
// ---------------------------------------------------------------------------

const BitReaderMsb = struct {
    data: []const u8,
    byte_pos: usize = 0,
    bit_pos: u3 = 0, // 0..7 from MSB

    fn alignByte(self: *BitReaderMsb) void {
        if (self.bit_pos != 0) {
            self.bit_pos = 0;
            self.byte_pos += 1;
        }
    }

    fn readBit(self: *BitReaderMsb) !u1 {
        if (self.byte_pos >= self.data.len) return error.UnexpectedEof;
        const shift: u3 = 7 - self.bit_pos;
        const b: u1 = @intCast((self.data[self.byte_pos] >> shift) & 1);
        if (self.bit_pos == 7) {
            self.bit_pos = 0;
            self.byte_pos += 1;
        } else {
            self.bit_pos += 1;
        }
        return b;
    }

    fn readBitsU32(self: *BitReaderMsb, count: u6) !u32 {
        if (count == 0) return 0;
        if (count > 32) return error.InvalidBitCount;
        var v: u32 = 0;
        var i: u6 = 0;
        while (i < count) : (i += 1) {
            v = (v << 1) | try self.readBit();
        }
        return v;
    }

    fn readBitsI32(self: *BitReaderMsb, count: u6) !i32 {
        if (count == 0) return 0;
        const u = try self.readBitsU32(count);
        if (count == 32) return @bitCast(u);
        const sign_bit: u32 = @as(u32, 1) << @intCast(count - 1);
        if ((u & sign_bit) != 0) {
            const mask: u32 = ~((@as(u32, 1) << @intCast(count)) - 1);
            return @bitCast(u | mask);
        }
        return @intCast(u);
    }

    fn readBitsU64(self: *BitReaderMsb, count: u6) !u64 {
        if (count == 0) return 0;
        if (count > 63) return error.InvalidBitCount;
        var v: u64 = 0;
        var i: u6 = 0;
        while (i < count) : (i += 1) {
            v = (v << 1) | try self.readBit();
        }
        return v;
    }

    fn readBitsI64(self: *BitReaderMsb, count: u6) !i64 {
        if (count == 0) return 0;
        if (count > 63) return error.InvalidBitCount;
        const u = try self.readBitsU64(count);
        const sign_bit: u64 = @as(u64, 1) << @intCast(count - 1);
        if ((u & sign_bit) != 0) {
            const mask: u64 = ~((@as(u64, 1) << count) - 1);
            return @bitCast(u | mask);
        }
        return @intCast(u);
    }

    fn readUnaryZeros(self: *BitReaderMsb) !u32 {
        var c: u32 = 0;
        while (true) {
            if (c > 1_000_000) return error.InvalidFlacStream;
            if ((try self.readBit()) == 1) return c;
            c += 1;
        }
    }

    fn readUtf8U64(self: *BitReaderMsb) !u64 {
        const first = try self.readBitsU32(8);
        if ((first & 0x80) == 0) return first;
        var len: u8 = 0;
        var mask: u8 = 0x80;
        while ((first & mask) != 0) : (mask >>= 1) len += 1;
        if (len < 2 or len > 7) return error.InvalidFlacStream;
        const low_mask: u32 = (@as(u32, 1) << @intCast(7 - len)) - 1;
        var v: u64 = first & low_mask;
        for (1..len) |_| {
            const cont = try self.readBitsU32(8);
            if ((cont & 0xC0) != 0x80) return error.InvalidFlacStream;
            v = (v << 6) | (cont & 0x3F);
        }
        return v;
    }
};

const BitReaderLsb = struct {
    data: []const u8,
    byte_pos: usize = 0,
    bit_pos: u3 = 0,

    fn readBit(self: *BitReaderLsb) !u1 {
        if (self.byte_pos >= self.data.len) return error.UnexpectedEof;
        const b: u1 = @intCast((self.data[self.byte_pos] >> self.bit_pos) & 1);
        if (self.bit_pos == 7) {
            self.bit_pos = 0;
            self.byte_pos += 1;
        } else {
            self.bit_pos += 1;
        }
        return b;
    }

    fn readBitsU32(self: *BitReaderLsb, count: u6) !u32 {
        if (count == 0) return 0;
        if (count > 32) return error.InvalidBitCount;
        var v: u32 = 0;
        var i: u6 = 0;
        while (i < count) : (i += 1) {
            const bit: u32 = try self.readBit();
            v |= bit << @intCast(i);
        }
        return v;
    }
};

// ---------------------------------------------------------------------------
// FLAC Decoder & Minimal Test Encoder
// ---------------------------------------------------------------------------

fn flacCrc8(bytes: []const u8) u8 {
    var crc: u8 = 0;
    for (bytes) |b| {
        crc ^= b;
        for (0..8) |_| {
            if ((crc & 0x80) != 0) {
                crc = (crc << 1) ^ 0x07;
            } else {
                crc <<= 1;
            }
        }
    }
    return crc;
}

fn flacCrc16(bytes: []const u8) u16 {
    var crc: u16 = 0;
    for (bytes) |b| {
        crc ^= @as(u16, b) << 8;
        for (0..8) |_| {
            if ((crc & 0x8000) != 0) {
                crc = (crc << 1) ^ 0x8005;
            } else {
                crc <<= 1;
            }
        }
    }
    return crc;
}

fn decodeRiceResiduals(br: *BitReaderMsb, block_size: usize, predictor_order: usize, is_rice2: bool, out: []i64) !void {
    const part_order = try br.readBitsU32(4);
    const num_parts = @as(usize, 1) << @intCast(part_order);
    if (block_size < predictor_order or (block_size % num_parts) != 0) return error.InvalidFlacStream;
    const part_size = block_size / num_parts;
    if (part_size < predictor_order) return error.InvalidFlacStream;
    const param_bits: u6 = if (is_rice2) 5 else 4;
    const escape_val: u32 = if (is_rice2) 31 else 15;

    var write_idx: usize = predictor_order;
    for (0..num_parts) |pi| {
        const count = if (pi == 0) part_size - predictor_order else part_size;
        const rice_param = try br.readBitsU32(param_bits);
        if (rice_param == escape_val) {
            const raw_bits: u6 = @intCast(try br.readBitsU32(5));
            for (0..count) |_| {
                if (write_idx >= out.len) return error.InvalidFlacStream;
                out[write_idx] = if (raw_bits == 0) 0 else try br.readBitsI64(raw_bits);
                write_idx += 1;
            }
        } else {
            const rp: u6 = @intCast(rice_param);
            for (0..count) |_| {
                if (write_idx >= out.len) return error.InvalidFlacStream;
                const q: u64 = try br.readUnaryZeros();
                if (q > (@as(u64, std.math.maxInt(u64)) >> rp)) return error.InvalidFlacStream;
                const r: u64 = try br.readBitsU32(rp);
                const zigzag: u64 = (q << rp) | r;
                const signed: i64 = if ((zigzag & 1) == 0)
                    @intCast(zigzag >> 1)
                else
                    -@as(i64, @intCast(zigzag >> 1)) - 1;
                out[write_idx] = signed;
                write_idx += 1;
            }
        }
    }
}

fn decodeFlacSubframe(br: *BitReaderMsb, block_size: usize, bps: u8, out: []i64) !void {
    if (bps == 0 or bps > 33 or out.len < block_size) return error.InvalidFlacStream;
    const zero_pad = try br.readBit();
    if (zero_pad != 0) return error.InvalidFlacStream;
    const sf_type = try br.readBitsU32(6);
    var wasted_bits: u6 = 0;
    if ((try br.readBit()) == 1) {
        const raw_wasted = (try br.readUnaryZeros()) + 1;
        if (raw_wasted >= bps) return error.InvalidFlacStream;
        wasted_bits = @intCast(raw_wasted);
    }
    const eff_bps: u6 = @intCast(bps - wasted_bits);
    const min_sample: i64 = -(@as(i64, 1) << @intCast(eff_bps - 1));
    const max_sample: i64 = (@as(i64, 1) << @intCast(eff_bps - 1)) - 1;
    const sub_out = out[0..block_size];

    if (sf_type == 0) {
        // CONSTANT
        const val = try br.readBitsI64(eff_bps);
        @memset(sub_out, val);
    } else if (sf_type == 1) {
        // VERBATIM
        for (0..block_size) |i| {
            sub_out[i] = try br.readBitsI64(eff_bps);
        }
    } else if (sf_type >= 8 and sf_type <= 12) {
        // FIXED prediction (order 0..4)
        const order: usize = @intCast(sf_type - 8);
        if (order > block_size) return error.InvalidFlacStream;
        for (0..order) |i| sub_out[i] = try br.readBitsI64(eff_bps);
        const res_method = try br.readBitsU32(2);
        if (res_method > 1) return error.InvalidFlacStream;
        try decodeRiceResiduals(br, block_size, order, res_method == 1, sub_out);

        for (order..block_size) |i| {
            const pred: i64 = switch (order) {
                0 => 0,
                1 => sub_out[i - 1],
                2 => blk: {
                    const t1 = std.math.mul(i64, 2, sub_out[i - 1]) catch return error.InvalidFlacStream;
                    break :blk std.math.sub(i64, t1, sub_out[i - 2]) catch return error.InvalidFlacStream;
                },
                3 => blk: {
                    const t1 = std.math.mul(i64, 3, sub_out[i - 1]) catch return error.InvalidFlacStream;
                    const t2 = std.math.mul(i64, 3, sub_out[i - 2]) catch return error.InvalidFlacStream;
                    const a = std.math.sub(i64, t1, t2) catch return error.InvalidFlacStream;
                    break :blk std.math.add(i64, a, sub_out[i - 3]) catch return error.InvalidFlacStream;
                },
                4 => blk: {
                    const t1 = std.math.mul(i64, 4, sub_out[i - 1]) catch return error.InvalidFlacStream;
                    const t2 = std.math.mul(i64, 6, sub_out[i - 2]) catch return error.InvalidFlacStream;
                    const t3 = std.math.mul(i64, 4, sub_out[i - 3]) catch return error.InvalidFlacStream;
                    const a = std.math.sub(i64, t1, t2) catch return error.InvalidFlacStream;
                    const b = std.math.add(i64, a, t3) catch return error.InvalidFlacStream;
                    break :blk std.math.sub(i64, b, sub_out[i - 4]) catch return error.InvalidFlacStream;
                },
                else => unreachable,
            };
            const next_val = std.math.add(i64, pred, sub_out[i]) catch return error.InvalidFlacStream;
            if (next_val < min_sample or next_val > max_sample) return error.InvalidFlacStream;
            sub_out[i] = next_val;
        }
    } else if (sf_type >= 32 and sf_type <= 63) {
        // LPC prediction (order 1..32)
        const order: usize = @intCast(sf_type - 31);
        if (order > block_size) return error.InvalidFlacStream;
        for (0..order) |i| sub_out[i] = try br.readBitsI64(eff_bps);
        const qlp_prec: u6 = @intCast((try br.readBitsU32(4)) + 1);
        if (qlp_prec == 16) return error.InvalidFlacStream;
        const qlp_shift = try br.readBitsI32(5);
        if (qlp_shift < 0) return error.InvalidFlacStream;
        var coeffs: [32]i32 = @splat(0);
        for (0..order) |i| coeffs[i] = try br.readBitsI32(qlp_prec);

        const res_method = try br.readBitsU32(2);
        if (res_method > 1) return error.InvalidFlacStream;
        try decodeRiceResiduals(br, block_size, order, res_method == 1, sub_out);

        const shift_amt: u6 = @intCast(@min(qlp_shift, 63));
        for (order..block_size) |i| {
            var sum: i64 = 0;
            for (0..order) |j| {
                const prod = std.math.mul(i64, @as(i64, coeffs[j]), sub_out[i - 1 - j]) catch return error.InvalidFlacStream;
                sum = std.math.add(i64, sum, prod) catch return error.InvalidFlacStream;
            }
            const pred: i64 = sum >> shift_amt;
            const next_val = std.math.add(i64, pred, sub_out[i]) catch return error.InvalidFlacStream;
            if (next_val < min_sample or next_val > max_sample) return error.InvalidFlacStream;
            sub_out[i] = next_val;
        }
    } else {
        return error.InvalidFlacStream;
    }

    if (wasted_bits > 0) {
        const mul: i64 = @as(i64, 1) << wasted_bits;
        for (0..block_size) |i| sub_out[i] *= mul;
    }
}

pub fn decodeFlac(gpa: Allocator, bytes: []const u8) !AudioClip {
    if (bytes.len < 42 or !std.mem.eql(u8, bytes[0..4], "fLaC")) return error.InvalidFlacStream;

    var pos: usize = 4;
    var sample_rate: u32 = 0;
    var channels: u8 = 0;
    var bps: u8 = 0;
    var total_samples: u64 = 0;
    var saw_streaminfo = false;

    while (pos + 4 <= bytes.len) {
        const is_last = (bytes[pos] & 0x80) != 0;
        const btype = bytes[pos] & 0x7F;
        const blen = (@as(usize, bytes[pos + 1]) << 16) | (@as(usize, bytes[pos + 2]) << 8) | bytes[pos + 3];
        pos += 4;
        if (pos + blen > bytes.len) return error.InvalidFlacStream;

        if (btype == 0 and blen >= 34) {
            const si = bytes[pos .. pos + blen];
            sample_rate = (@as(u32, si[10]) << 12) | (@as(u32, si[11]) << 4) | (si[12] >> 4);
            channels = ((si[12] >> 1) & 7) + 1;
            bps = (((si[12] & 1) << 4) | (si[13] >> 4)) + 1;
            total_samples = (@as(u64, si[13] & 0x0F) << 32) |
                (@as(u64, si[14]) << 24) |
                (@as(u64, si[15]) << 16) |
                (@as(u64, si[16]) << 8) |
                si[17];
            saw_streaminfo = true;
        }
        pos += blen;
        if (is_last) break;
    }

    if (!saw_streaminfo or sample_rate == 0 or channels == 0 or channels > 8 or bps == 0 or bps > 32) {
        return error.InvalidFlacStream;
    }

    var out_samples: std.ArrayList(f32) = .empty;
    errdefer out_samples.deinit(gpa);
    if (total_samples > 0 and total_samples <= 16_000_000) {
        try out_samples.ensureTotalCapacity(gpa, @intCast(total_samples * channels));
    }

    var ch_bufs: [8][]i64 = @splat(&.{});
    defer {
        for (ch_bufs) |cb| {
            if (cb.len > 0) gpa.free(cb);
        }
    }

    var br: BitReaderMsb = .{ .data = bytes, .byte_pos = pos };
    while (br.byte_pos + 6 <= bytes.len) {
        const frame_start = br.byte_pos;
        const sync = try br.readBitsU32(14);
        if (sync != 0x3FFE) return error.InvalidFlacStream;
        _ = try br.readBit(); // reserved
        _ = try br.readBit(); // blocking strategy
        const bs_code = try br.readBitsU32(4);
        const sr_code = try br.readBitsU32(4);
        if (sr_code == 15) return error.InvalidFlacStream;
        const ch_assign = try br.readBitsU32(4);
        const bps_code = try br.readBitsU32(3);
        _ = try br.readBit(); // reserved
        _ = try br.readUtf8U64(); // frame/sample number

        const block_size: usize = switch (bs_code) {
            1 => 192,
            2...5 => @as(usize, 576) << @intCast(bs_code - 2),
            6 => (try br.readBitsU32(8)) + 1,
            7 => (try br.readBitsU32(16)) + 1,
            8...15 => @as(usize, 256) << @intCast(bs_code - 8),
            else => return error.InvalidFlacStream,
        };

        if (sr_code == 12) _ = try br.readBitsU32(8);
        if (sr_code == 13 or sr_code == 14) _ = try br.readBitsU32(16);

        const hdr_end = br.byte_pos;
        const expected_crc8 = try br.readBitsU32(8);
        const actual_crc8 = flacCrc8(bytes[frame_start..hdr_end]);
        if (actual_crc8 != @as(u8, @intCast(expected_crc8))) return error.CorruptFlacChecksum;

        const frame_bps: u8 = switch (bps_code) {
            0 => bps,
            1 => 8,
            2 => 12,
            4 => 16,
            5 => 20,
            6 => 24,
            7 => 32,
            else => return error.InvalidFlacStream,
        };
        const frame_scale: f32 = @floatCast(1.0 / @as(f64, @floatFromInt(@as(u64, 1) << @intCast(frame_bps - 1))));
        const frame_ch: u8 = if (ch_assign < 8)
            @intCast(ch_assign + 1)
        else if (ch_assign <= 10)
            2
        else
            return error.InvalidFlacStream;
        if (frame_ch != channels) return error.InvalidFlacStream;

        for (0..frame_ch) |ci| {
            if (ch_bufs[ci].len < block_size) {
                ch_bufs[ci] = try gpa.realloc(ch_bufs[ci], block_size);
            }
            const sub_bps: u8 = if ((ch_assign == 8 and ci == 1) or
                (ch_assign == 9 and ci == 0) or
                (ch_assign == 10 and ci == 1))
                frame_bps + 1
            else
                frame_bps;
            try decodeFlacSubframe(&br, block_size, sub_bps, ch_bufs[ci][0..block_size]);
        }

        // Stereo decorrelation in i64 to avoid signed 32-bit overflow on 32-bit/corrupt streams
        if (ch_assign == 8) {
            // left/side
            for (0..block_size) |i| ch_bufs[1][i] = ch_bufs[0][i] - ch_bufs[1][i];
        } else if (ch_assign == 9) {
            // side/right
            for (0..block_size) |i| ch_bufs[0][i] = ch_bufs[1][i] + ch_bufs[0][i];
        } else if (ch_assign == 10) {
            // mid/side
            for (0..block_size) |i| {
                const side = ch_bufs[1][i];
                const mid = (ch_bufs[0][i] * 2) + (side & 1);
                ch_bufs[0][i] = (mid + side) >> 1;
                ch_bufs[1][i] = (mid - side) >> 1;
            }
        }

        br.alignByte();
        const crc16_end = br.byte_pos;
        const expected_crc16 = try br.readBitsU32(16);
        const actual_crc16 = flacCrc16(bytes[frame_start..crc16_end]);
        if (actual_crc16 != @as(u16, @intCast(expected_crc16))) return error.CorruptFlacChecksum;

        for (0..block_size) |i| {
            for (0..frame_ch) |ci| {
                try out_samples.append(gpa, std.math.clamp(@as(f32, @floatFromInt(ch_bufs[ci][i])) * frame_scale, -1.0, 1.0));
            }
        }
    }

    const total_frames = out_samples.items.len / @as(usize, channels);
    if (total_samples > 0 and total_frames == 0) return error.InvalidFlacStream;
    return .{
        .samples = try out_samples.toOwnedSlice(gpa),
        .sample_rate = sample_rate,
        .channels = channels,
        .frame_count = total_frames,
    };
}

fn appendFlacUtf8(gpa: Allocator, out: *std.ArrayList(u8), val: u32) !void {
    if (val > 0x7FFF_FFFF) return error.InvalidArgument;
    if (val <= 0x7F) {
        try out.append(gpa, @intCast(val));
    } else if (val <= 0x7FF) {
        try out.append(gpa, @intCast(0xC0 | (val >> 6)));
        try out.append(gpa, @intCast(0x80 | (val & 0x3F)));
    } else if (val <= 0xFFFF) {
        try out.append(gpa, @intCast(0xE0 | (val >> 12)));
        try out.append(gpa, @intCast(0x80 | ((val >> 6) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | (val & 0x3F)));
    } else if (val <= 0x1FFFFF) {
        try out.append(gpa, @intCast(0xF0 | (val >> 18)));
        try out.append(gpa, @intCast(0x80 | ((val >> 12) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | ((val >> 6) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | (val & 0x3F)));
    } else if (val <= 0x3FFFFFF) {
        try out.append(gpa, @intCast(0xF8 | (val >> 24)));
        try out.append(gpa, @intCast(0x80 | ((val >> 18) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | ((val >> 12) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | ((val >> 6) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | (val & 0x3F)));
    } else {
        try out.append(gpa, @intCast(0xFC | (val >> 30)));
        try out.append(gpa, @intCast(0x80 | ((val >> 24) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | ((val >> 18) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | ((val >> 12) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | ((val >> 6) & 0x3F)));
        try out.append(gpa, @intCast(0x80 | (val & 0x3F)));
    }
}

/// Encodes interleaved `f32` samples as a valid uncompressed-subframe (`VERBATIM`) 16-bit FLAC file.
pub fn encodeFlacVerbatim16(gpa: Allocator, samples: []const f32, sample_rate: u32, channels: u8) ![]u8 {
    if (channels == 0 or channels > 8 or sample_rate == 0) return error.InvalidArgument;
    const frame_count = samples.len / @as(usize, channels);
    const frame_count_u64: u64 = @intCast(frame_count);
    if (frame_count_u64 > 0x000F_FFFF_FFFF) return error.InvalidArgument;
    const block_size: usize = 256;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "fLaC");
    // STREAMINFO metadata block (is_last = 1, type = 0, len = 34)
    try out.appendSlice(gpa, &.{ 0x80, 0x00, 0x00, 34 });
    var si: [34]u8 = @splat(0);
    std.mem.writeInt(u16, si[0..2], @intCast(block_size), .big);
    std.mem.writeInt(u16, si[2..4], @intCast(block_size), .big);
    si[10] = @intCast((sample_rate >> 12) & 0xFF);
    si[11] = @intCast((sample_rate >> 4) & 0xFF);
    si[12] = @intCast(((sample_rate & 0x0F) << 4) | (@as(u32, channels - 1) << 1)); // bps=16 -> (15 >> 4) = 0
    si[13] = @intCast(((15 & 0x0F) << 4) | @as(u32, @intCast((frame_count_u64 >> 32) & 0x0F)));
    std.mem.writeInt(u32, si[14..18], @intCast(frame_count_u64 & 0xFFFFFFFF), .big);
    try out.appendSlice(gpa, &si);

    var cursor: usize = 0;
    var frame_idx: u32 = 0;
    while (cursor < frame_count) : (frame_idx += 1) {
        const count = @min(block_size, frame_count - cursor);
        const f_start = out.items.len;
        // Frame header: sync 0xFFF8 (fixed blocksize)
        try out.appendSlice(gpa, &.{ 0xFF, 0xF8 });
        // Block size code 7 (16-bit bs-1), sample rate code 0 (from STREAMINFO)
        try out.append(gpa, 0x70);
        // Channel assign (channels-1) << 4 | bps_code=0 (from STREAMINFO) << 1 | 0
        try out.append(gpa, (channels - 1) << 4);
        // Frame number (full UTF-8 encoding supporting > 127 frames)
        try appendFlacUtf8(gpa, &out, frame_idx);
        // 16-bit (block_size - 1)
        const bs_m1: u16 = @intCast(count - 1);
        try out.appendSlice(gpa, &.{ @intCast(bs_m1 >> 8), @intCast(bs_m1 & 0xFF) });
        // CRC-8
        try out.append(gpa, flacCrc8(out.items[f_start..]));

        // VERBATIM subframes (byte-aligned because 0|000001|0 = 0x02!)
        for (0..channels) |ci| {
            try out.append(gpa, 0x02); // subframe type = VERBATIM, no wasted bits
            for (0..count) |i| {
                const raw_s = samples[(cursor + i) * channels + ci];
                const s = if (std.math.isFinite(raw_s)) std.math.clamp(raw_s, -1.0, 1.0) else 0.0;
                const q: i16 = @intFromFloat(@round(s * 32767.0));
                const uq: u16 = @bitCast(q);
                try out.appendSlice(gpa, &.{ @intCast(uq >> 8), @intCast(uq & 0xFF) });
            }
        }
        const crc16 = flacCrc16(out.items[f_start..]);
        try out.appendSlice(gpa, &.{ @intCast(crc16 >> 8), @intCast(crc16 & 0xFF) });
        cursor += count;
    }

    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Ogg Page Framing & Vorbis I Decoder
// ---------------------------------------------------------------------------

fn oggCrc32(bytes: []const u8) u32 {
    var crc: u32 = 0;
    for (bytes) |b| {
        crc ^= @as(u32, b) << 24;
        for (0..8) |_| {
            if ((crc & 0x8000_0000) != 0) {
                crc = (crc << 1) ^ 0x04C11DB7;
            } else {
                crc <<= 1;
            }
        }
    }
    return crc;
}

const OggPacket = struct {
    data: []u8,
    granule_pos: u64,
};

fn extractOggPackets(gpa: Allocator, bytes: []const u8) ![]OggPacket {
    var packets: std.ArrayList(OggPacket) = .empty;
    errdefer {
        for (packets.items) |p| gpa.free(p.data);
        packets.deinit(gpa);
    }

    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(gpa);

    var target_serial: ?u32 = null;
    var saw_eos = false;
    var pos: usize = 0;
    while (pos + 27 <= bytes.len and !saw_eos) {
        if (!std.mem.eql(u8, bytes[pos .. pos + 4], "OggS")) return error.InvalidOggStream;
        const version = bytes[pos + 4];
        if (version != 0) return error.InvalidOggStream;
        const header_type = bytes[pos + 5];
        const granule = std.mem.readInt(u64, bytes[pos + 6 ..][0..8], .little);
        const serial = std.mem.readInt(u32, bytes[pos + 14 ..][0..4], .little);
        const page_segments = bytes[pos + 26];
        const hdr_len = 27 + @as(usize, page_segments);
        if (pos + hdr_len > bytes.len) return error.InvalidOggStream;
        const seg_table = bytes[pos + 27 .. pos + hdr_len];

        var body_len: usize = 0;
        for (seg_table) |l| body_len += l;
        if (pos + hdr_len + body_len > bytes.len) return error.InvalidOggStream;

        // Verify Ogg page CRC-32 with checksum field zeroed
        var check_buf = try gpa.dupe(u8, bytes[pos .. pos + hdr_len + body_len]);
        defer gpa.free(check_buf);
        const stored_crc = std.mem.readInt(u32, check_buf[22..26], .little);
        @memset(check_buf[22..26], 0);
        if (oggCrc32(check_buf) != stored_crc) return error.CorruptOggChecksum;

        // Lock onto first logical bitstream (must carry BOS flag 0x02) and ignore foreign serial numbers
        if (target_serial == null) {
            if ((header_type & 0x02) == 0) return error.InvalidOggStream;
            target_serial = serial;
        }
        if (serial != target_serial.?) {
            pos += hdr_len + body_len;
            continue;
        }

        // Handle continued-packet flag cleanly
        if ((header_type & 0x01) == 0 and current.items.len > 0) {
            current.clearRetainingCapacity();
        }

        var body_off = pos + hdr_len;
        for (seg_table) |l| {
            try current.appendSlice(gpa, bytes[body_off .. body_off + l]);
            body_off += l;
            if (l < 255) {
                try packets.append(gpa, .{
                    .data = try current.toOwnedSlice(gpa),
                    .granule_pos = granule,
                });
            }
        }
        if ((header_type & 0x04) != 0) saw_eos = true;
        pos = body_off;
    }

    if (current.items.len > 0) {
        try packets.append(gpa, .{ .data = try current.toOwnedSlice(gpa), .granule_pos = 0 });
    }
    return packets.toOwnedSlice(gpa);
}

const floor1_inverse_db_table: [256]f32 = blk: {
    @setEvalBranchQuota(20000);
    var tbl: [256]f32 = undefined;
    for (0..256) |i| {
        const exp_val = (@as(f64, @floatFromInt(i)) - 255.0) * (7.0 / 255.0);
        tbl[i] = @floatCast(std.math.pow(f64, 10.0, exp_val));
    }
    break :blk tbl;
};

fn vorbisIlog(x_in: u32) u6 {
    var x = x_in;
    var r: u6 = 0;
    while (x > 0) : (x >>= 1) r += 1;
    return r;
}

fn float32Unpack(x: u32) f32 {
    const mant: f64 = @floatFromInt(x & 0x1FFFFF);
    const sign: f64 = if ((x & 0x80000000) != 0) -1.0 else 1.0;
    const exp: i32 = @as(i32, @intCast((x & 0x7FE00000) >> 21)) - 788;
    return @floatCast(std.math.ldexp(sign * mant, exp));
}

fn lookup1Values(entries: u32, dim: u32) u32 {
    if (entries == 0 or dim == 0) return 0;
    var r: u32 = @intFromFloat(@floor(std.math.pow(f64, @floatFromInt(entries), 1.0 / @as(f64, @floatFromInt(dim)))));
    while (std.math.pow(f64, @floatFromInt(r + 1), @floatFromInt(dim)) <= @as(f64, @floatFromInt(entries))) r += 1;
    return r;
}

const HuffNode = struct {
    left: i32 = -1,
    right: i32 = -1,
    symbol: i32 = -1,
};

const VorbisCodebook = struct {
    dim: u32 = 0,
    entries: u32 = 0,
    used_entries: u32 = 0,
    single_entry_sym: u32 = 0,
    lengths: []u8 = &.{},
    lookup_type: u8 = 0,
    min_val: f32 = 0.0,
    delta_val: f32 = 0.0,
    seq_p: bool = false,
    mults: []u32 = &.{},
    tree: []HuffNode = &.{},

    fn deinit(self: *VorbisCodebook, gpa: Allocator) void {
        gpa.free(self.lengths);
        gpa.free(self.mults);
        gpa.free(self.tree);
    }

    /// Builds an explicit Vorbis I binary Huffman trie in entry order (leftmost-available slot).
    fn buildCodes(self: *VorbisCodebook, gpa: Allocator) !void {
        var nodes: std.ArrayList(HuffNode) = .empty;
        errdefer nodes.deinit(gpa);
        try nodes.append(gpa, .{}); // root = 0

        self.used_entries = 0;
        self.single_entry_sym = 0;
        for (0..self.entries) |entry| {
            if (self.lengths[entry] > 0) {
                self.used_entries += 1;
                self.single_entry_sym = @intCast(entry);
            }
        }

        var marker: [33]u32 = @splat(0);
        for (0..self.entries) |entry| {
            const len = self.lengths[entry];
            if (len == 0) continue;
            if (len > 32) return error.InvalidVorbisStream;

            const code = marker[len];
            // Single-used-entry Vorbis codebook allows an undersubscribed tree cleanly.
            if (self.used_entries > 1 and len < 32 and (code >> @intCast(len)) != 0) {
                return error.InvalidVorbisStream;
            }

            // Update marker table (Vorbis I §3.2.1)
            if (len > 0) {
                var i: usize = len;
                while (i > 0) : (i -= 1) {
                    if ((marker[i] & 1) != 0) {
                        if (i == 1) {
                            marker[1] +%= 1;
                        } else {
                            marker[i] = marker[i - 1] *% 2;
                        }
                        break;
                    }
                    marker[i] +%= 1;
                }
                var prev_code = code;
                i = len + 1;
                while (i <= 32) : (i += 1) {
                    if ((marker[i] >> 1) == prev_code) {
                        prev_code = marker[i];
                        marker[i] = marker[i - 1] *% 2;
                    } else {
                        break;
                    }
                }
            }

            // Insert (code, len) MSB-first into binary trie, rejecting prefix/leaf collisions.
            var cur: usize = 0;
            var bit_i: u8 = len;
            while (bit_i > 0) {
                if (nodes.items[cur].symbol >= 0) return error.InvalidVorbisStream;
                bit_i -= 1;
                const bit: u1 = @intCast((code >> @intCast(bit_i)) & 1);
                const child_idx = if (bit == 0) nodes.items[cur].left else nodes.items[cur].right;
                if (child_idx < 0) {
                    const new_idx: i32 = @intCast(nodes.items.len);
                    try nodes.append(gpa, .{});
                    if (bit == 0) nodes.items[cur].left = new_idx else nodes.items[cur].right = new_idx;
                    cur = @intCast(new_idx);
                } else {
                    cur = @intCast(child_idx);
                }
            }
            if (nodes.items[cur].symbol >= 0 or nodes.items[cur].left >= 0 or nodes.items[cur].right >= 0) {
                return error.InvalidVorbisStream;
            }
            nodes.items[cur].symbol = @intCast(entry);
        }
        self.tree = try nodes.toOwnedSlice(gpa);
    }

    fn decodeScalar(self: *const VorbisCodebook, br: *BitReaderLsb) !u32 {
        if (self.tree.len == 0) return error.InvalidVorbisHuffman;
        // Single-used-entry bypass: matches valid 1-entry codebooks regardless of bit value.
        if (self.used_entries == 1 and self.single_entry_sym < self.lengths.len) {
            const bit_len = self.lengths[self.single_entry_sym];
            if (bit_len > 0) _ = try br.readBitsU32(@intCast(bit_len));
            return self.single_entry_sym;
        }
        var cur: usize = 0;
        var steps: u8 = 0;
        while (steps < 32) : (steps += 1) {
            const bit = try br.readBit();
            const next = if (bit == 0) self.tree[cur].left else self.tree[cur].right;
            if (next < 0) return error.InvalidVorbisHuffman;
            cur = @intCast(next);
            const sym = self.tree[cur].symbol;
            if (sym >= 0) return @intCast(sym);
        }
        return error.InvalidVorbisHuffman;
    }

    fn decodeVqInto(self: *const VorbisCodebook, br: *BitReaderLsb, out_vec: []f32) !void {
        const entry = try self.decodeScalar(br);
        const dim = @min(self.dim, @as(u32, @intCast(out_vec.len)));
        if (self.lookup_type == 0 or self.mults.len == 0 or dim == 0) {
            @memset(out_vec[0..dim], 0.0);
            return;
        }
        var last: f32 = 0.0;
        if (self.lookup_type == 1) {
            const lv = lookup1Values(self.entries, self.dim);
            if (lv == 0) {
                @memset(out_vec[0..dim], 0.0);
                return;
            }
            var idx_div: u32 = 1;
            for (0..dim) |i| {
                const mult_off = (entry / idx_div) % lv;
                if (mult_off >= self.mults.len) return error.InvalidVorbisStream;
                const val = @as(f32, @floatFromInt(self.mults[mult_off])) * self.delta_val + self.min_val + last;
                out_vec[i] = val;
                if (self.seq_p) last = val;
                idx_div *|= lv;
            }
        } else if (self.lookup_type == 2) {
            const base = @as(usize, entry) * @as(usize, self.dim);
            for (0..dim) |i| {
                if (base + i >= self.mults.len) return error.InvalidVorbisStream;
                const val = @as(f32, @floatFromInt(self.mults[base + i])) * self.delta_val + self.min_val + last;
                out_vec[i] = val;
                if (self.seq_p) last = val;
            }
        }
    }
};

const VorbisFloor1 = struct {
    partitions: u8 = 0,
    part_class: [32]u8 = @splat(0),
    class_dims: [16]u8 = @splat(0),
    class_subs: [16]u8 = @splat(0),
    class_masterbooks: [16]u8 = @splat(0),
    subclass_books: [16][8]i16 = @splat(@splat(-1)),
    mult: u8 = 1,
    x_list: [66]u32 = @splat(0),
    sort_order: [66]u8 = @splat(0),
    low_neighbor: [66]u8 = @splat(0),
    high_neighbor: [66]u8 = @splat(0),
    values: usize = 0,

    fn prepareNeighbors(self: *VorbisFloor1) void {
        const n = self.values;
        for (0..n) |i| self.sort_order[i] = @intCast(i);
        // Insertion sort indices by x_list ascending
        for (1..n) |i| {
            const key = self.sort_order[i];
            var j = i;
            while (j > 0 and self.x_list[self.sort_order[j - 1]] > self.x_list[key]) : (j -= 1) {
                self.sort_order[j] = self.sort_order[j - 1];
            }
            self.sort_order[j] = key;
        }
        // Compute Vorbis I low_neighbor / high_neighbor among indices < i
        for (2..n) |i| {
            var lo_idx: usize = 0;
            var lo_x: u32 = 0;
            var hi_idx: usize = 1;
            var hi_x: u32 = std.math.maxInt(u32);
            const cur_x = self.x_list[i];
            for (0..i) |j| {
                const jx = self.x_list[j];
                if (jx < cur_x and jx >= lo_x) {
                    lo_x = jx;
                    lo_idx = j;
                }
                if (jx > cur_x and jx <= hi_x) {
                    hi_x = jx;
                    hi_idx = j;
                }
            }
            self.low_neighbor[i] = @intCast(lo_idx);
            self.high_neighbor[i] = @intCast(hi_idx);
        }
    }

    fn renderPoint(x0: i32, y0: i32, x1: i32, y1: i32, x: i32) i32 {
        const dy: i64 = @as(i64, y1) - @as(i64, y0);
        const adx: i64 = @as(i64, x1) - @as(i64, x0);
        if (adx == 0) return y0;
        const ady: i64 = if (dy < 0) -dy else dy;
        const err: i64 = ady * (@as(i64, x) - @as(i64, x0));
        const off: i64 = @divTrunc(err, adx);
        const res: i64 = if (dy < 0) @as(i64, y0) - off else @as(i64, y0) + off;
        return @intCast(std.math.clamp(res, std.math.minInt(i32), std.math.maxInt(i32)));
    }

    fn renderLine(x0: i32, y0: i32, x1: i32, y1: i32, out: []f32) void {
        const dy: i64 = @as(i64, y1) - @as(i64, y0);
        const adx: i64 = @as(i64, x1) - @as(i64, x0);
        if (adx <= 0) return;
        const ady: i64 = if (dy < 0) -dy else dy;
        const base: i64 = @divTrunc(dy, adx);
        var y: i64 = y0;
        var err: i64 = 0;
        const sy: i64 = if (dy < 0) base - 1 else base + 1;
        const abs_base: i64 = if (base < 0) -base else base;
        const rem_ady: i64 = ady - abs_base * adx;
        var x: i64 = x0;
        if (x >= 0 and x < @as(i64, @intCast(out.len))) {
            out[@intCast(x)] *= floor1_inverse_db_table[@intCast(std.math.clamp(y, 0, 255))];
        }
        x += 1;
        while (x < x1) : (x += 1) {
            err += rem_ady;
            if (err >= adx) {
                err -= adx;
                y += sy;
            } else {
                y += base;
            }
            if (x >= 0 and x < @as(i64, @intCast(out.len))) {
                out[@intCast(x)] *= floor1_inverse_db_table[@intCast(std.math.clamp(y, 0, 255))];
            }
        }
    }

    fn decodeCurve(self: *const VorbisFloor1, br: *BitReaderLsb, codebooks: []const VorbisCodebook, out: []f32) !bool {
        const nonzero = try br.readBit();
        if (nonzero == 0) {
            @memset(out, 0.0);
            return false;
        }
        const range_vals = [_]u32{ 256, 128, 86, 64 };
        const range = range_vals[@min(self.mult - 1, 3)];
        const y_bits = vorbisIlog(range - 1);

        var final_y: [66]i32 = @splat(0);
        var step2_flag: [66]bool = @splat(false);
        const y0 = try br.readBitsU32(y_bits);
        const y1 = try br.readBitsU32(y_bits);
        if (y0 >= range or y1 >= range) return error.InvalidVorbisStream;
        final_y[0] = @intCast(y0);
        final_y[1] = @intCast(y1);

        var offset: usize = 2;
        for (0..self.partitions) |pi| {
            const cls = self.part_class[pi];
            const cdim = self.class_dims[cls];
            const cbits = self.class_subs[cls];
            const csub = @as(u32, 1) << @intCast(cbits);
            var cval: u32 = 0;
            if (cbits > 0) {
                const mb = self.class_masterbooks[cls];
                if (mb >= codebooks.len) return error.InvalidVorbisStream;
                cval = try codebooks[mb].decodeScalar(br);
            }
            for (0..cdim) |_| {
                const sub_idx = cval & (csub - 1);
                cval >>= @intCast(cbits);
                const book_idx = self.subclass_books[cls][sub_idx];
                if (offset < self.values) {
                    if (book_idx >= 0) {
                        const bi: usize = @intCast(book_idx);
                        if (bi >= codebooks.len) return error.InvalidVorbisStream;
                        const raw_y = try codebooks[bi].decodeScalar(br);
                        if (raw_y >= range) return error.InvalidVorbisStream;
                        final_y[offset] = @intCast(raw_y);
                    } else {
                        final_y[offset] = 0;
                    }
                }
                offset += 1;
            }
        }

        // Amplitude prediction & unfolding (Vorbis I §7.2.3)
        step2_flag[0] = true;
        step2_flag[1] = true;
        for (2..self.values) |i| {
            const lo = self.low_neighbor[i];
            const hi = self.high_neighbor[i];
            const pred = renderPoint(
                @intCast(self.x_list[lo]),
                final_y[lo],
                @intCast(self.x_list[hi]),
                final_y[hi],
                @intCast(self.x_list[i]),
            );
            const val = final_y[i];
            if (val < 0 or val >= @as(i32, @intCast(range))) return error.InvalidVorbisStream;
            const hi_room: i32 = @as(i32, @intCast(range)) - pred;
            const lo_room: i32 = pred;
            const room: i32 = @min(hi_room, lo_room) * 2;
            if (val != 0) {
                step2_flag[lo] = true;
                step2_flag[hi] = true;
                step2_flag[i] = true;
                if (val >= room) {
                    final_y[i] = if (hi_room > lo_room) val - lo_room + pred else -val + hi_room + pred - 1;
                } else {
                    final_y[i] = if ((val & 1) == 1) pred - @divTrunc(val + 1, 2) else pred + @divTrunc(val, 2);
                }
            } else {
                step2_flag[i] = false;
                final_y[i] = pred;
            }
        }

        @memset(out, 1.0);
        const mult_i: i32 = @intCast(self.mult);
        var hx: i32 = 0;
        var hy: i32 = final_y[0] * mult_i;
        for (1..self.values) |i| {
            const si = self.sort_order[i];
            if (step2_flag[si]) {
                const lx = hx;
                const ly = hy;
                hx = @intCast(self.x_list[si]);
                hy = final_y[si] * mult_i;
                renderLine(lx, ly, hx, hy, out);
            }
        }
        if (hx < @as(i32, @intCast(out.len))) {
            const clamped_hy = std.math.clamp(hy, 0, 255);
            const fill = floor1_inverse_db_table[@intCast(clamped_hy)];
            var x: usize = @intCast(@max(hx, 0));
            while (x < out.len) : (x += 1) out[x] *= fill;
        }
        return true;
    }
};

const VorbisResidue = struct {
    res_type: u16 = 0,
    begin: u32 = 0,
    end: u32 = 0,
    part_size: u32 = 1,
    classifications: u8 = 0,
    classbook: u8 = 0,
    cascade: [64]u8 = @splat(0),
    books: [64][8]i16 = @splat(@splat(-1)),

    fn decode(
        self: *const VorbisResidue,
        gpa: Allocator,
        br: *BitReaderLsb,
        codebooks: []const VorbisCodebook,
        ch_specs: [][]f32,
        do_not_decode: []const bool,
        vq_tmp: []f32,
    ) !void {
        const ch_count = ch_specs.len;
        if (ch_count == 0) return;
        const spec_len = ch_specs[0].len;
        if (self.classbook >= codebooks.len) return error.InvalidVorbisStream;
        const classbook = &codebooks[self.classbook];
        const samples_per_part: usize = @max(self.part_size, 1);
        const classwords_per_word: usize = @max(classbook.dim, 1);

        var any_active = false;
        for (do_not_decode) |dnd| {
            if (!dnd) any_active = true;
        }
        if (!any_active) return;

        const max_n: usize = if (self.res_type == 2) spec_len * ch_count else spec_len;
        const begin = @min(@as(usize, self.begin), max_n);
        const end = @min(@as(usize, self.end), max_n);
        if (end <= begin) return;
        const n_to_read = end - begin;
        const part_to_read = n_to_read / samples_per_part;
        if (part_to_read == 0) return;

        const max_ch = if (self.res_type == 2) 1 else ch_count;
        const class_buf = try gpa.alloc(u8, max_ch * part_to_read);
        defer gpa.free(class_buf);
        @memset(class_buf, 0);

        var pass: u8 = 0;
        while (pass < 8) : (pass += 1) {
            var p_idx: usize = 0;
            while (p_idx < part_to_read) {
                if (pass == 0) {
                    for (0..max_ch) |ch| {
                        if (self.res_type != 2 and do_not_decode[ch]) continue;
                        var temp = classbook.decodeScalar(br) catch |err| switch (err) {
                            error.UnexpectedEof => return,
                            else => return err,
                        };
                        var ci: isize = @intCast(classwords_per_word);
                        while (ci > 0) {
                            ci -= 1;
                            const slot = p_idx + @as(usize, @intCast(ci));
                            if (slot < part_to_read) {
                                class_buf[ch * part_to_read + slot] = @intCast(temp % @max(self.classifications, 1));
                            }
                            temp /= @max(self.classifications, 1);
                        }
                    }
                }

                var i: usize = 0;
                while (i < classwords_per_word and p_idx < part_to_read) : ({
                    i += 1;
                    p_idx += 1;
                }) {
                    for (0..max_ch) |ch| {
                        if (self.res_type != 2 and do_not_decode[ch]) continue;
                        const cls = class_buf[ch * part_to_read + p_idx];
                        if (cls >= self.classifications) continue;
                        if ((self.cascade[cls] & (@as(u8, 1) << @intCast(pass))) == 0) continue;
                        const book_idx = self.books[cls][pass];
                        if (book_idx < 0 or @as(usize, @intCast(book_idx)) >= codebooks.len) continue;
                        const cb = &codebooks[@intCast(book_idx)];
                        if (cb.dim == 0) continue;
                        if (cb.dim > vq_tmp.len) return error.InvalidVorbisStream;
                        const offset = begin + p_idx * samples_per_part;

                        switch (self.res_type) {
                            0 => { // interleaved within partition
                                const step = samples_per_part / cb.dim;
                                for (0..step) |si| {
                                    cb.decodeVqInto(br, vq_tmp[0..cb.dim]) catch |err| switch (err) {
                                        error.UnexpectedEof => return,
                                        else => return err,
                                    };
                                    for (0..cb.dim) |di| {
                                        const idx = offset + si + di * step;
                                        if (idx < spec_len) ch_specs[ch][idx] += vq_tmp[di];
                                    }
                                }
                            },
                            1 => { // sequential within partition
                                var si: usize = 0;
                                while (si < samples_per_part) : (si += cb.dim) {
                                    cb.decodeVqInto(br, vq_tmp[0..cb.dim]) catch |err| switch (err) {
                                        error.UnexpectedEof => return,
                                        else => return err,
                                    };
                                    for (0..cb.dim) |di| {
                                        const idx = offset + si + di;
                                        if (idx < spec_len) ch_specs[ch][idx] += vq_tmp[di];
                                    }
                                }
                            },
                            2 => { // multi-channel interleaved
                                var si: usize = 0;
                                while (si < samples_per_part) : (si += cb.dim) {
                                    cb.decodeVqInto(br, vq_tmp[0..cb.dim]) catch |err| switch (err) {
                                        error.UnexpectedEof => return,
                                        else => return err,
                                    };
                                    for (0..cb.dim) |di| {
                                        const flat = offset + si + di;
                                        const dst_ch = flat % ch_count;
                                        const dst_k = flat / ch_count;
                                        if (dst_k < spec_len) ch_specs[dst_ch][dst_k] += vq_tmp[di];
                                    }
                                }
                            },
                            else => return error.InvalidVorbisStream,
                        }
                    }
                }
            }
        }
    }
};

const VorbisMapping = struct {
    submaps: u8 = 1,
    coupling_steps: u16 = 0,
    mag: [256]u8 = @splat(0),
    ang: [256]u8 = @splat(0),
    mux: [256]u8 = @splat(0),
    submap_floor: [16]u8 = @splat(0),
    submap_residue: [16]u8 = @splat(0),
};

const VorbisMode = struct {
    blockflag: u1 = 0,
    mapping: u8 = 0,
};

fn buildVorbisWindow(gpa: Allocator, n: usize) ![]f32 {
    const win = try gpa.alloc(f32, n);
    const nf: f64 = @floatFromInt(n);
    for (0..n) |i| {
        const s = @sin((@as(f64, @floatFromInt(i)) + 0.5) / nf * std.math.pi);
        win[i] = @floatCast(@sin(std.math.pi * 0.5 * s * s));
    }
    return win;
}

/// Power-of-2 radix-2 Cooley-Tukey complex FFT (in-place).
fn fftRadix2(re: []f64, im: []f64, inverse: bool) void {
    const n = re.len;
    if (n <= 1) return;
    // Bit-reversal permutation
    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while ((j & bit) != 0) : (bit >>= 1) {
            j ^= bit;
        }
        j ^= bit;
        if (i < j) {
            std.mem.swap(f64, &re[i], &re[j]);
            std.mem.swap(f64, &im[i], &im[j]);
        }
    }
    var len: usize = 2;
    const sign: f64 = if (inverse) 1.0 else -1.0;
    while (len <= n) : (len <<= 1) {
        const ang = sign * 2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        const wlen_r = @cos(ang);
        const wlen_i = @sin(ang);
        var i: usize = 0;
        while (i < n) : (i += len) {
            var wr: f64 = 1.0;
            var wi: f64 = 0.0;
            const half = len >> 1;
            for (0..half) |k| {
                const ur = re[i + k];
                const ui = im[i + k];
                const vr = re[i + k + half] * wr - im[i + k + half] * wi;
                const vi = re[i + k + half] * wi + im[i + k + half] * wr;
                re[i + k] = ur + vr;
                im[i + k] = ui + vi;
                re[i + k + half] = ur - vr;
                im[i + k + half] = ui - vi;
                const nwr = wr * wlen_r - wi * wlen_i;
                wi = wr * wlen_i + wi * wlen_r;
                wr = nwr;
            }
        }
    }
    if (inverse) {
        const inv = 1.0 / @as(f64, @floatFromInt(n));
        for (0..n) |i| {
            re[i] *= inv;
            im[i] *= inv;
        }
    }
}

/// Fast O(N log N) IMDCT matching the Vorbis I definition:
/// `out[i] = sum_{k=0}^{N/2-1} in[k] * cos((pi/N) * (i + 0.5 + N/4) * (k + 0.5))`
fn vorbisImdct(gpa: Allocator, in_spec: []const f32, out_time: []f32) !void {
    const n2 = in_spec.len;
    const n = n2 * 2;
    if (out_time.len < n) return error.InvalidVorbisStream;
    if (n2 < 4 or (n2 & (n2 - 1)) != 0) {
        const nf: f64 = @floatFromInt(n);
        for (0..n) |i| {
            var sum: f64 = 0.0;
            const fi = @as(f64, @floatFromInt(i)) + 0.5 + nf * 0.25;
            for (0..n2) |k| {
                const angle = (std.math.pi / nf) * fi * (@as(f64, @floatFromInt(k)) + 0.5);
                sum += @as(f64, in_spec[k]) * @cos(angle);
            }
            out_time[i] = @floatCast(sum);
        }
        return;
    }

    const z_re = try gpa.alloc(f64, n);
    defer gpa.free(z_re);
    const z_im = try gpa.alloc(f64, n);
    defer gpa.free(z_im);

    const nf: f64 = @floatFromInt(n);
    const shift_c = 0.5 + nf * 0.25;
    for (0..2) |parity| {
        const j0 = @as(f64, @floatFromInt(parity)) + shift_c;
        for (0..n2) |k| {
            const ph = (std.math.pi / nf) * j0 * (@as(f64, @floatFromInt(k)) + 0.5);
            const v = @as(f64, in_spec[k]);
            z_re[k] = v * @cos(ph);
            z_im[k] = v * @sin(ph);
        }
        @memset(z_re[n2..n], 0.0);
        @memset(z_im[n2..n], 0.0);
        // Computes sum_k z[k] * exp(+i * 2*pi * r * k / N) after rescaling by N.
        fftRadix2(z_re, z_im, true);
        for (0..n2) |r| {
            const ph_r = (std.math.pi / nf) * @as(f64, @floatFromInt(r));
            const cr = @cos(ph_r);
            const si = @sin(ph_r);
            out_time[2 * r + parity] = @floatCast(nf * (z_re[r] * cr - z_im[r] * si));
        }
    }
}

pub fn decodeOggVorbis(gpa: Allocator, bytes: []const u8) !AudioClip {
    const packets = try extractOggPackets(gpa, bytes);
    defer {
        for (packets) |p| gpa.free(p.data);
        gpa.free(packets);
    }
    if (packets.len < 3) return error.InvalidVorbisStream;

    // Packet 0: Identification header
    const id_pkt = packets[0].data;
    if (id_pkt.len < 30 or id_pkt[0] != 1 or !std.mem.eql(u8, id_pkt[1..7], "vorbis")) return error.InvalidVorbisStream;
    const vorbis_ver = std.mem.readInt(u32, id_pkt[7..11], .little);
    const channels = id_pkt[11];
    const sample_rate = std.mem.readInt(u32, id_pkt[12..16], .little);
    const bs0 = @as(usize, 1) << @intCast(id_pkt[28] & 0x0F);
    const bs1 = @as(usize, 1) << @intCast((id_pkt[28] >> 4) & 0x0F);
    if (vorbis_ver != 0 or channels == 0 or channels > 8 or sample_rate == 0 or bs0 < 64 or bs1 < bs0 or bs1 > 8192 or (id_pkt[29] & 1) == 0) {
        return error.InvalidVorbisStream;
    }

    // Packet 1: Comment header
    if (packets[1].data.len < 7 or packets[1].data[0] != 3 or !std.mem.eql(u8, packets[1].data[1..7], "vorbis")) {
        return error.InvalidVorbisStream;
    }

    // Packet 2: Setup header
    const st_pkt = packets[2].data;
    if (st_pkt.len < 8 or st_pkt[0] != 5 or !std.mem.eql(u8, st_pkt[1..7], "vorbis")) {
        return error.InvalidVorbisStream;
    }
    var br: BitReaderLsb = .{ .data = st_pkt, .byte_pos = 7 };

    const cb_count = (try br.readBitsU32(8)) + 1;
    const codebooks = try gpa.alloc(VorbisCodebook, cb_count);
    @memset(codebooks, .{});
    defer {
        for (codebooks) |*cb| cb.deinit(gpa);
        gpa.free(codebooks);
    }

    const max_vorbis_codebook_entries: u32 = 1 << 20;
    const max_vorbis_lookup_vals: usize = 1 << 20;
    var max_cb_dim: usize = 1;
    for (codebooks) |*cb| {
        const sync = try br.readBitsU32(24);
        if (sync != 0x564342) return error.InvalidVorbisStream;
        cb.dim = try br.readBitsU32(16);
        cb.entries = try br.readBitsU32(24);
        if (cb.entries > max_vorbis_codebook_entries) return error.InvalidVorbisStream;
        if (cb.dim > max_cb_dim) max_cb_dim = cb.dim;
        cb.lengths = try gpa.alloc(u8, cb.entries);
        const ordered = try br.readBit();
        if (ordered == 1) {
            var cur_len: u8 = @intCast((try br.readBitsU32(5)) + 1);
            var cur_entry: usize = 0;
            while (cur_entry < cb.entries) {
                if (cur_len > 32) return error.InvalidVorbisStream;
                const remaining = cb.entries - @as(u32, @intCast(cur_entry));
                const n = try br.readBitsU32(vorbisIlog(remaining));
                if (n > remaining) return error.InvalidVorbisStream;
                for (0..n) |_| {
                    cb.lengths[cur_entry] = cur_len;
                    cur_entry += 1;
                }
                cur_len += 1;
            }
        } else {
            const sparse = try br.readBit();
            for (0..cb.entries) |i| {
                if (sparse == 1) {
                    if ((try br.readBit()) == 1) {
                        cb.lengths[i] = @intCast((try br.readBitsU32(5)) + 1);
                    } else {
                        cb.lengths[i] = 0;
                    }
                } else {
                    cb.lengths[i] = @intCast((try br.readBitsU32(5)) + 1);
                }
            }
        }
        try cb.buildCodes(gpa);
        cb.lookup_type = @intCast(try br.readBitsU32(4));
        if (cb.lookup_type > 2) return error.InvalidVorbisStream;
        if (cb.lookup_type == 1 or cb.lookup_type == 2) {
            cb.min_val = float32Unpack(try br.readBitsU32(32));
            cb.delta_val = float32Unpack(try br.readBitsU32(32));
            const val_bits: u6 = @intCast((try br.readBitsU32(4)) + 1);
            cb.seq_p = (try br.readBit()) == 1;
            const lookup_vals: usize = if (cb.lookup_type == 1)
                lookup1Values(cb.entries, cb.dim)
            else
                std.math.mul(usize, cb.entries, cb.dim) catch return error.InvalidVorbisStream;
            if (lookup_vals > max_vorbis_lookup_vals) return error.InvalidVorbisStream;
            cb.mults = try gpa.alloc(u32, lookup_vals);
            for (0..lookup_vals) |li| cb.mults[li] = try br.readBitsU32(val_bits);
        }
    }

    // Time domain transforms (skip)
    const time_count = (try br.readBitsU32(6)) + 1;
    for (0..time_count) |_| {
        _ = try br.readBitsU32(16);
    }

    // Floors (type 1)
    const floor_count = (try br.readBitsU32(6)) + 1;
    const floors = try gpa.alloc(VorbisFloor1, floor_count);
    defer gpa.free(floors);
    @memset(floors, .{});
    for (floors) |*fl| {
        const ftype = try br.readBitsU32(16);
        if (ftype != 1) return error.UnsupportedVorbisFloor;
        fl.partitions = @intCast(try br.readBitsU32(5));
        if (fl.partitions > 0) {
            var max_class: u8 = 0;
            for (0..fl.partitions) |pi| {
                fl.part_class[pi] = @intCast(try br.readBitsU32(4));
                if (fl.part_class[pi] > max_class) max_class = fl.part_class[pi];
            }
            for (0..@as(usize, max_class) + 1) |ci| {
                fl.class_dims[ci] = @intCast((try br.readBitsU32(3)) + 1);
                fl.class_subs[ci] = @intCast(try br.readBitsU32(2));
                if (fl.class_subs[ci] > 0) fl.class_masterbooks[ci] = @intCast(try br.readBitsU32(8));
                const sub_n = @as(usize, 1) << @intCast(fl.class_subs[ci]);
                for (0..sub_n) |si| fl.subclass_books[ci][si] = @as(i16, @intCast(try br.readBitsU32(8))) - 1;
            }
        }
        fl.mult = @intCast((try br.readBitsU32(2)) + 1);
        const rangebits: u6 = @intCast(try br.readBitsU32(4));
        fl.x_list[0] = 0;
        fl.x_list[1] = @as(u32, 1) << @intCast(rangebits);
        var vals: usize = 2;
        for (0..fl.partitions) |pi| {
            const cls = fl.part_class[pi];
            for (0..fl.class_dims[cls]) |_| {
                if (vals >= 65) return error.InvalidVorbisStream;
                fl.x_list[vals] = try br.readBitsU32(rangebits);
                vals += 1;
            }
        }
        fl.values = vals;
        fl.prepareNeighbors();
    }

    // Residues
    const res_count = (try br.readBitsU32(6)) + 1;
    const residues = try gpa.alloc(VorbisResidue, res_count);
    defer gpa.free(residues);
    @memset(residues, .{});
    for (residues) |*res| {
        res.res_type = @intCast(try br.readBitsU32(16));
        if (res.res_type > 2) return error.InvalidVorbisStream;
        res.begin = try br.readBitsU32(24);
        res.end = try br.readBitsU32(24);
        res.part_size = (try br.readBitsU32(24)) + 1;
        res.classifications = @intCast((try br.readBitsU32(6)) + 1);
        res.classbook = @intCast(try br.readBitsU32(8));
        for (0..res.classifications) |ci| {
            const lo = try br.readBitsU32(3);
            const hi = if ((try br.readBit()) == 1) try br.readBitsU32(5) else 0;
            res.cascade[ci] = @intCast((hi << 3) | lo);
        }
        for (0..res.classifications) |ci| {
            for (0..8) |bi| {
                if ((res.cascade[ci] & (@as(u8, 1) << @intCast(bi))) != 0) {
                    res.books[ci][bi] = @intCast(try br.readBitsU32(8));
                }
            }
        }
    }

    // Mappings
    const map_count = (try br.readBitsU32(6)) + 1;
    const mappings = try gpa.alloc(VorbisMapping, map_count);
    defer gpa.free(mappings);
    @memset(mappings, .{});
    for (mappings) |*m| {
        _ = try br.readBitsU32(16); // mapping type 0
        m.submaps = if ((try br.readBit()) == 1) @intCast((try br.readBitsU32(4)) + 1) else 1;
        if ((try br.readBit()) == 1) {
            m.coupling_steps = @intCast((try br.readBitsU32(8)) + 1);
            const ch_bits = vorbisIlog(@as(u32, channels) - 1);
            for (0..m.coupling_steps) |ci| {
                m.mag[ci] = @intCast(try br.readBitsU32(ch_bits));
                m.ang[ci] = @intCast(try br.readBitsU32(ch_bits));
                if (m.mag[ci] >= channels or m.ang[ci] >= channels) return error.InvalidVorbisStream;
            }
        }
        _ = try br.readBitsU32(2); // reserved
        if (m.submaps > 1) {
            for (0..channels) |ch| {
                m.mux[ch] = @intCast(try br.readBitsU32(4));
                if (m.mux[ch] >= m.submaps) return error.InvalidVorbisStream;
            }
        }
        for (0..m.submaps) |si| {
            _ = try br.readBitsU32(8); // time
            m.submap_floor[si] = @intCast(try br.readBitsU32(8));
            m.submap_residue[si] = @intCast(try br.readBitsU32(8));
        }
    }

    // Modes
    const mode_count = (try br.readBitsU32(6)) + 1;
    const modes = try gpa.alloc(VorbisMode, mode_count);
    defer gpa.free(modes);
    for (modes) |*mo| {
        mo.blockflag = try br.readBit();
        _ = try br.readBitsU32(16); // windowtype
        _ = try br.readBitsU32(16); // transformtype
        mo.mapping = @intCast(try br.readBitsU32(8));
    }
    const framing = try br.readBit();
    if (framing == 0) return error.InvalidVorbisStream;

    const win_short = try buildVorbisWindow(gpa, bs0);
    defer gpa.free(win_short);
    const win_long = try buildVorbisWindow(gpa, bs1);
    defer gpa.free(win_long);

    var out_samples: std.ArrayList(f32) = .empty;
    errdefer out_samples.deinit(gpa);

    const time_buf = try gpa.alloc(f32, bs1);
    defer gpa.free(time_buf);
    const prev_tail = try gpa.alloc(f32, @as(usize, channels) * bs1);
    defer gpa.free(prev_tail);
    @memset(prev_tail, 0.0);
    var prev_half_len: usize = 0;
    var prev_blocksize: usize = 0;
    var have_prev = false;
    var last_granule: u64 = 0;

    const vq_tmp = try gpa.alloc(f32, max_cb_dim);
    defer gpa.free(vq_tmp);

    const ch_specs = try gpa.alloc([]f32, channels);
    defer gpa.free(ch_specs);
    var specs_filled: usize = 0;
    defer {
        for (ch_specs[0..specs_filled]) |s| gpa.free(s);
    }
    for (0..channels) |ch| {
        ch_specs[ch] = try gpa.alloc(f32, bs1 / 2);
        specs_filled += 1;
    }
    const ch_floors = try gpa.alloc([]f32, channels);
    defer gpa.free(ch_floors);
    var floors_filled: usize = 0;
    defer {
        for (ch_floors[0..floors_filled]) |s| gpa.free(s);
    }
    for (0..channels) |ch| {
        ch_floors[ch] = try gpa.alloc(f32, bs1 / 2);
        floors_filled += 1;
    }
    const ch_nonzero = try gpa.alloc(bool, channels);
    defer gpa.free(ch_nonzero);
    const do_not_decode = try gpa.alloc(bool, channels);
    defer gpa.free(do_not_decode);

    const sub_specs = try gpa.alloc([]f32, channels);
    defer gpa.free(sub_specs);
    const sub_dnd = try gpa.alloc(bool, channels);
    defer gpa.free(sub_dnd);

    const mode_bits = vorbisIlog(@as(u32, mode_count) - 1);
    for (packets[3..]) |pkt| {
        if (pkt.granule_pos != 0 and pkt.granule_pos != std.math.maxInt(u64)) {
            last_granule = pkt.granule_pos;
        }
        if (pkt.data.len == 0) continue;
        var pbr: BitReaderLsb = .{ .data = pkt.data };
        const pkt_type = pbr.readBit() catch continue;
        if (pkt_type != 0) continue;
        const mode_idx = pbr.readBitsU32(mode_bits) catch continue;
        if (mode_idx >= modes.len) continue;
        const mode = modes[mode_idx];
        const blocksize = if (mode.blockflag == 1) bs1 else bs0;
        const half = blocksize / 2;

        var prev_win_flag: u1 = 0;
        var next_win_flag: u1 = 0;
        if (mode.blockflag == 1) {
            prev_win_flag = pbr.readBit() catch 0;
            next_win_flag = pbr.readBit() catch 0;
        }

        const mapping = mappings[@min(mode.mapping, mappings.len - 1)];

        // 1. Decode Floor 1 curves for every channel
        for (0..channels) |ch| {
            @memset(ch_specs[ch][0..half], 0.0);
            @memset(ch_floors[ch][0..half], 0.0);
            const sub_idx = mapping.mux[ch];
            const fl_idx = mapping.submap_floor[sub_idx];
            if (fl_idx < floors.len) {
                ch_nonzero[ch] = floors[fl_idx].decodeCurve(&pbr, codebooks, ch_floors[ch][0..half]) catch false;
            } else {
                ch_nonzero[ch] = false;
            }
        }

        // 2. Propagate nonzero flags across coupled channel pairs (Vorbis I §8.6)
        for (0..mapping.coupling_steps) |ci| {
            const m = mapping.mag[ci];
            const a = mapping.ang[ci];
            if (m < channels and a < channels) {
                if (ch_nonzero[m] or ch_nonzero[a]) {
                    ch_nonzero[m] = true;
                    ch_nonzero[a] = true;
                }
            }
        }

        // 3. Decode residues per submap
        for (0..mapping.submaps) |si| {
            var sub_ch: usize = 0;
            for (0..channels) |ch| {
                if (mapping.mux[ch] == si) {
                    sub_specs[sub_ch] = ch_specs[ch][0..half];
                    sub_dnd[sub_ch] = !ch_nonzero[ch];
                    sub_ch += 1;
                }
            }
            const res_idx = mapping.submap_residue[si];
            if (sub_ch > 0 and res_idx < residues.len) {
                try residues[res_idx].decode(gpa, &pbr, codebooks, sub_specs[0..sub_ch], sub_dnd[0..sub_ch], vq_tmp);
            }
        }

        // 4. Inverse polar channel coupling (reverse order)
        var ci_rev: usize = mapping.coupling_steps;
        while (ci_rev > 0) {
            ci_rev -= 1;
            const m_ch = mapping.mag[ci_rev];
            const a_ch = mapping.ang[ci_rev];
            if (m_ch >= channels or a_ch >= channels) continue;
            for (0..half) |k| {
                const m_val = ch_specs[m_ch][k];
                const a_val = ch_specs[a_ch][k];
                var new_m: f32 = undefined;
                var new_a: f32 = undefined;
                if (m_val > 0.0) {
                    if (a_val > 0.0) {
                        new_m = m_val;
                        new_a = m_val - a_val;
                    } else {
                        new_a = m_val;
                        new_m = m_val + a_val;
                    }
                } else {
                    if (a_val > 0.0) {
                        new_m = m_val;
                        new_a = m_val + a_val;
                    } else {
                        new_a = m_val;
                        new_m = m_val - a_val;
                    }
                }
                ch_specs[m_ch][k] = new_m;
                ch_specs[a_ch][k] = new_a;
            }
        }

        // 5. Multiply residue spectrum by synthesized floor curve, IMDCT, asymmetric window & overlap-add
        const left_short = (mode.blockflag == 1 and prev_win_flag == 0);
        const right_short = (mode.blockflag == 1 and next_win_flag == 0);
        const left_start = if (left_short) (bs1 / 4 - bs0 / 4) else 0;
        const left_end = if (left_short) (bs1 / 4 + bs0 / 4) else half;
        const right_start = if (right_short) (3 * bs1 / 4 - bs0 / 4) else half;
        const right_end = if (right_short) (3 * bs1 / 4 + bs0 / 4) else blocksize;

        const out_frames_this = if (have_prev) (prev_blocksize + blocksize) / 4 else 0;
        const frame_base = out_samples.items.len / channels;
        if (have_prev and out_frames_this > 0) {
            try out_samples.appendNTimes(gpa, 0.0, out_frames_this * channels);
        }

        for (0..channels) |ch| {
            for (0..half) |k| {
                ch_specs[ch][k] *= ch_floors[ch][k];
            }
            try vorbisImdct(gpa, ch_specs[ch][0..half], time_buf[0..blocksize]);

            // Apply symmetric or asymmetric Vorbis I transition window
            if (mode.blockflag == 0) {
                for (0..blocksize) |i| time_buf[i] *= win_short[i];
            } else {
                for (0..left_start) |i| time_buf[i] = 0.0;
                if (left_short) {
                    for (left_start..left_end) |i| time_buf[i] *= win_short[i - left_start];
                } else {
                    for (0..half) |i| time_buf[i] *= win_long[i];
                }
                if (right_short) {
                    for (right_start..right_end) |i| time_buf[i] *= win_short[bs0 / 2 + (i - right_start)];
                    for (right_end..blocksize) |i| time_buf[i] = 0.0;
                } else {
                    for (half..blocksize) |i| time_buf[i] *= win_long[i];
                }
            }

            if (have_prev and out_frames_this > 0) {
                const tail = prev_tail[ch * bs1 ..][0..prev_half_len];
                if (prev_blocksize == blocksize) {
                    for (0..out_frames_this) |i| {
                        const sample = std.math.clamp(tail[i] + time_buf[i], -1.0, 1.0);
                        out_samples.items[(frame_base + i) * channels + ch] = sample;
                    }
                } else if (prev_blocksize > blocksize) {
                    // LONG -> SHORT transition (Vorbis I §4.3.4)
                    const off = (prev_blocksize - blocksize) / 4;
                    for (0..off) |i| {
                        out_samples.items[(frame_base + i) * channels + ch] = std.math.clamp(tail[i], -1.0, 1.0);
                    }
                    for (0..half) |j| {
                        const sample = std.math.clamp(tail[off + j] + time_buf[j], -1.0, 1.0);
                        out_samples.items[(frame_base + off + j) * channels + ch] = sample;
                    }
                } else {
                    // SHORT -> LONG transition (Vorbis I §4.3.4)
                    const off = (blocksize - prev_blocksize) / 4;
                    for (0..prev_half_len) |j| {
                        const sample = std.math.clamp(tail[j] + time_buf[off + j], -1.0, 1.0);
                        out_samples.items[(frame_base + j) * channels + ch] = sample;
                    }
                    for (prev_half_len..out_frames_this) |j| {
                        out_samples.items[(frame_base + j) * channels + ch] = std.math.clamp(time_buf[off + j], -1.0, 1.0);
                    }
                }
            }
            @memcpy(prev_tail[ch * bs1 ..][0..half], time_buf[half..blocksize]);
        }
        prev_half_len = half;
        prev_blocksize = blocksize;
        have_prev = true;
    }

    var total_frames = out_samples.items.len / @as(usize, channels);
    if (last_granule > 0 and total_frames > last_granule) {
        total_frames = @intCast(last_granule);
        out_samples.items.len = total_frames * @as(usize, channels);
    }
    return .{
        .samples = try out_samples.toOwnedSlice(gpa),
        .sample_rate = sample_rate,
        .channels = channels,
        .frame_count = total_frames,
    };
}

/// Builds a valid minimal synthetic Ogg Vorbis I stream for decoder unit testing.
pub fn buildTestOggVorbis(gpa: Allocator, sample_rate: u32, channels: u8, audio_packet_count: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var seq: u32 = 0;
    const appendPage = struct {
        fn push(list: *std.ArrayList(u8), alloc: Allocator, p_seq: *u32, header_type: u8, payload: []const u8) !void {
            const p_start = list.items.len;
            try list.appendSlice(alloc, "OggS");
            try list.append(alloc, 0); // version
            try list.append(alloc, header_type);
            var gran: [8]u8 = @splat(0);
            try list.appendSlice(alloc, &gran);
            var ser: [4]u8 = undefined;
            std.mem.writeInt(u32, &ser, 0x12345678, .little);
            try list.appendSlice(alloc, &ser);
            var seq_b: [4]u8 = undefined;
            std.mem.writeInt(u32, &seq_b, p_seq.*, .little);
            p_seq.* += 1;
            try list.appendSlice(alloc, &seq_b);
            try list.appendSlice(alloc, &.{ 0, 0, 0, 0 }); // CRC placeholder
            try list.append(alloc, 1); // 1 segment
            try list.append(alloc, @intCast(payload.len));
            try list.appendSlice(alloc, payload);
            const crc = oggCrc32(list.items[p_start..]);
            std.mem.writeInt(u32, list.items[p_start + 22 ..][0..4], crc, .little);
        }
    }.push;

    // 1. Identification header
    var id_pkt: [30]u8 = @splat(0);
    id_pkt[0] = 1;
    @memcpy(id_pkt[1..7], "vorbis");
    id_pkt[11] = channels;
    std.mem.writeInt(u32, id_pkt[12..16], sample_rate, .little);
    id_pkt[28] = (7 << 4) | 6; // blocksize0=64, blocksize1=128
    id_pkt[29] = 1; // framing
    try appendPage(&out, gpa, &seq, 0x02, &id_pkt);

    // 2. Comment header
    const cmt_pkt = [_]u8{ 3, 'v', 'o', 'r', 'b', 'i', 's', 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    try appendPage(&out, gpa, &seq, 0x00, &cmt_pkt);

    // 3. Setup header (1 ordered codebook, 1 time, 1 floor1, 1 residue, 1 mapping, 1 mode)
    var setup: std.ArrayList(u8) = .empty;
    defer setup.deinit(gpa);
    try setup.appendSlice(gpa, &.{ 5, 'v', 'o', 'r', 'b', 'i', 's' });

    const BitWriterLsb = struct {
        buf: u64 = 0,
        bits: u6 = 0,
        fn write(self: *@This(), list: *std.ArrayList(u8), alloc: Allocator, val: u32, count: u6) !void {
            self.buf |= @as(u64, val) << self.bits;
            self.bits += count;
            while (self.bits >= 8) {
                try list.append(alloc, @intCast(self.buf & 0xFF));
                self.buf >>= 8;
                self.bits -= 8;
            }
        }
        fn flush(self: *@This(), list: *std.ArrayList(u8), alloc: Allocator) !void {
            if (self.bits > 0) {
                try list.append(alloc, @intCast(self.buf & 0xFF));
                self.buf = 0;
                self.bits = 0;
            }
        }
    };
    var bw: BitWriterLsb = .{};
    try bw.write(&setup, gpa, 0, 8); // 1 codebook
    try bw.write(&setup, gpa, 0x564342, 24); // sync
    try bw.write(&setup, gpa, 1, 16); // dim = 1
    try bw.write(&setup, gpa, 1, 24); // entries = 1
    try bw.write(&setup, gpa, 1, 1); // ordered
    try bw.write(&setup, gpa, 0, 5); // cur_len = 1
    try bw.write(&setup, gpa, 1, 1); // n = 1 (ilog(1)=1)
    try bw.write(&setup, gpa, 0, 4); // lookup_type = 0
    try bw.write(&setup, gpa, 0, 6); // 1 time
    try bw.write(&setup, gpa, 0, 16);
    try bw.write(&setup, gpa, 0, 6); // 1 floor
    try bw.write(&setup, gpa, 1, 16); // floor type 1
    try bw.write(&setup, gpa, 0, 5); // 0 partitions
    try bw.write(&setup, gpa, 0, 2); // mult = 1
    try bw.write(&setup, gpa, 7, 4); // rangebits = 7
    try bw.write(&setup, gpa, 0, 6); // 1 residue
    try bw.write(&setup, gpa, 0, 16); // res type 0
    try bw.write(&setup, gpa, 0, 24); // begin
    try bw.write(&setup, gpa, 32, 24); // end
    try bw.write(&setup, gpa, 31, 24); // part_size = 32
    try bw.write(&setup, gpa, 0, 6); // 1 classification
    try bw.write(&setup, gpa, 0, 8); // classbook 0
    try bw.write(&setup, gpa, 0, 3); // cascade lo=0
    try bw.write(&setup, gpa, 0, 1); // no hi
    try bw.write(&setup, gpa, 0, 6); // 1 mapping
    try bw.write(&setup, gpa, 0, 16); // type 0
    try bw.write(&setup, gpa, 0, 1); // 1 submap
    try bw.write(&setup, gpa, 0, 1); // no coupling
    try bw.write(&setup, gpa, 0, 2); // reserved
    try bw.write(&setup, gpa, 0, 8); // time
    try bw.write(&setup, gpa, 0, 8); // floor 0
    try bw.write(&setup, gpa, 0, 8); // res 0
    try bw.write(&setup, gpa, 0, 6); // 1 mode
    try bw.write(&setup, gpa, 0, 1); // short block
    try bw.write(&setup, gpa, 0, 16); // windowtype
    try bw.write(&setup, gpa, 0, 16); // transformtype
    try bw.write(&setup, gpa, 0, 8); // mapping 0
    try bw.write(&setup, gpa, 1, 1); // framing bit
    try bw.flush(&setup, gpa);
    try appendPage(&out, gpa, &seq, 0x00, setup.items);

    // 4. Audio packets (type=0, nonzero floor=1, y0=128, y1=64)
    for (0..audio_packet_count) |pi| {
        const flags: u8 = if (pi + 1 == audio_packet_count) 0x04 else 0x00;
        var apkt: [8]u8 = @splat(0);
        // bit0=0 (audio), bit1=1 (floor nonzero), bits 2..9 = y0 (128), bits 10..17 = y1 (64)
        const bits: u32 = (0) | (1 << 1) | (128 << 2) | (64 << 10);
        std.mem.writeInt(u32, apkt[0..4], bits, .little);
        try appendPage(&out, gpa, &seq, flags, &apkt);
    }

    return out.toOwnedSlice(gpa);
}

test "Vorbis I FFT IMDCT matches reference formula, Huffman trie decodes prefixes, and Floor1/Residue synthesize non-zero PCM" {
    const gpa = std.testing.allocator;

    // 1. FFT IMDCT parity with direct reference formula (N=64 -> n2=32)
    {
        var spec: [32]f32 = undefined;
        for (&spec, 0..) |*s, k| s.* = @sin(@as(f32, @floatFromInt(k)) * 0.37 + 0.2);
        var out_fft: [64]f32 = undefined;
        try vorbisImdct(gpa, &spec, &out_fft);
        for (0..64) |i| {
            var ref: f64 = 0.0;
            const fi = @as(f64, @floatFromInt(i)) + 0.5 + 16.0;
            for (0..32) |k| {
                const ang = (std.math.pi / 64.0) * fi * (@as(f64, @floatFromInt(k)) + 0.5);
                ref += @as(f64, spec[k]) * @cos(ang);
            }
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(ref)), out_fft[i], 1e-4);
        }
    }

    // 2. Vorbis I Huffman trie + VQ lookup_type=2 decoding
    {
        var cb: VorbisCodebook = .{
            .dim = 2,
            .entries = 3,
            .lengths = try gpa.dupe(u8, &.{ 1, 2, 2 }),
            .lookup_type = 2,
            .min_val = 0.0,
            .delta_val = 0.5,
            .seq_p = false,
            .mults = try gpa.dupe(u32, &.{ 1, 2, 3, 4, 5, 6 }),
        };
        defer cb.deinit(gpa);
        try cb.buildCodes(gpa);
        // Entry 0 = code 0 (len 1), Entry 1 = code 10 (len 2), Entry 2 = code 11 (len 2)
        // LSB-first bytes for bits: 0, 1, 0, 1, 1 -> 0b0001_1010 = 0x1A
        const bits = [_]u8{0x1A};
        var br: BitReaderLsb = .{ .data = &bits };
        var v: [2]f32 = undefined;
        try cb.decodeVqInto(&br, &v);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), v[0], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), v[1], 1e-5);
        try cb.decodeVqInto(&br, &v);
        try std.testing.expectApproxEqAbs(@as(f32, 1.5), v[0], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 2.0), v[1], 1e-5);
        try cb.decodeVqInto(&br, &v);
        try std.testing.expectApproxEqAbs(@as(f32, 2.5), v[0], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f32, 3.0), v[1], 1e-5);
    }

    // 3. Floor 1 curve synthesis uses inverse dB lookup table
    {
        var fl: VorbisFloor1 = .{ .partitions = 0, .mult = 1, .values = 2 };
        fl.x_list[0] = 0;
        fl.x_list[1] = 32;
        fl.prepareNeighbors();
        // nonzero=1 (bit 0), y0=255 (bits 1..8), y1=255 (bits 9..16) -> 0 dB = 1.0
        const raw = [_]u8{ 0xFF, 0xFF, 0x01 };
        var br: BitReaderLsb = .{ .data = &raw };
        var curve: [32]f32 = undefined;
        try std.testing.expect(try fl.decodeCurve(&br, &.{}, &curve));
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), curve[0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), curve[31], 1e-4);
    }

    // 4. Non-monotonic Huffman lengths [3, 3, 2, 4, 4, 4, 4, 4, 4, 4, 4] (Vorbis I §3.2.1)
    {
        const lens = [_]u8{ 3, 3, 2, 4, 4, 4, 4, 4, 4, 4, 4 };
        const exp_codes = [_]u32{
            0b000, 0b001, 0b01,
            0b1000, 0b1001, 0b1010, 0b1011,
            0b1100, 0b1101, 0b1110, 0b1111,
        };
        var cb: VorbisCodebook = .{
            .dim = 1,
            .entries = lens.len,
            .lengths = try gpa.dupe(u8, &lens),
        };
        defer cb.deinit(gpa);
        try cb.buildCodes(gpa);
        for (exp_codes, lens, 0..) |code, l, sym| {
            var byte: u8 = 0;
            for (0..l) |bi| {
                const bit: u8 = @intCast((code >> @intCast(l - 1 - bi)) & 1);
                byte |= bit << @intCast(bi);
            }
            var br: BitReaderLsb = .{ .data = &.{byte} };
            try std.testing.expectEqual(@as(u32, @intCast(sym)), try cb.decodeScalar(&br));
        }
    }

    // 5. Floor 1 rejects val >= range without i32 overflow
    {
        var fl: VorbisFloor1 = .{ .partitions = 0, .mult = 3, .values = 2 }; // range = 86 (7 bits)
        fl.x_list[0] = 0;
        fl.x_list[1] = 32;
        fl.prepareNeighbors();
        // nonzero=1, y0=10, y1=90 (invalid >= 86, fits in 7 bits)
        const bits: u32 = 1 | (10 << 1) | (90 << 8);
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, bits, .little);
        var br: BitReaderLsb = .{ .data = &buf };
        var curve: [32]f32 = undefined;
        try std.testing.expectError(error.InvalidVorbisStream, fl.decodeCurve(&br, &.{}, &curve));
    }

    // 6. appendFlacUtf8 rejects >= 0x8000_0000
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try std.testing.expectError(error.InvalidArgument, appendFlacUtf8(gpa, &out, 0x8000_0000));
    }

    // 7. Full Ogg Vorbis SHORT->LONG->SHORT transition with non-zero VQ residue
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var seq: u32 = 0;
        const appendPage = struct {
            fn push(list: *std.ArrayList(u8), alloc: Allocator, p_seq: *u32, header_type: u8, payload: []const u8) !void {
                const p_start = list.items.len;
                try list.appendSlice(alloc, "OggS");
                try list.append(alloc, 0);
                try list.append(alloc, header_type);
                const gran: [8]u8 = @splat(0);
                try list.appendSlice(alloc, &gran);
                var ser: [4]u8 = undefined;
                std.mem.writeInt(u32, &ser, 0xCAFE1234, .little);
                try list.appendSlice(alloc, &ser);
                var seq_b: [4]u8 = undefined;
                std.mem.writeInt(u32, &seq_b, p_seq.*, .little);
                p_seq.* += 1;
                try list.appendSlice(alloc, &seq_b);
                try list.appendSlice(alloc, &.{ 0, 0, 0, 0 });
                try list.append(alloc, 1);
                try list.append(alloc, @intCast(payload.len));
                try list.appendSlice(alloc, payload);
                const crc = oggCrc32(list.items[p_start..]);
                std.mem.writeInt(u32, list.items[p_start + 22 ..][0..4], crc, .little);
            }
        }.push;
        const BitWriterLsb = struct {
            buf: u64 = 0,
            bits: u6 = 0,
            fn write(self: *@This(), list: *std.ArrayList(u8), alloc: Allocator, val: u32, count: u6) !void {
                self.buf |= @as(u64, val) << self.bits;
                self.bits += count;
                while (self.bits >= 8) {
                    try list.append(alloc, @intCast(self.buf & 0xFF));
                    self.buf >>= 8;
                    self.bits -= 8;
                }
            }
            fn flush(self: *@This(), list: *std.ArrayList(u8), alloc: Allocator) !void {
                if (self.bits > 0) {
                    try list.append(alloc, @intCast(self.buf & 0xFF));
                    self.buf = 0;
                    self.bits = 0;
                }
            }
        };

        // ID header: bs0=64 (2^6), bs1=256 (2^8)
        var id_pkt: [30]u8 = @splat(0);
        id_pkt[0] = 1;
        @memcpy(id_pkt[1..7], "vorbis");
        id_pkt[11] = 1;
        std.mem.writeInt(u32, id_pkt[12..16], 48000, .little);
        id_pkt[28] = (8 << 4) | 6;
        id_pkt[29] = 1;
        try appendPage(&out, gpa, &seq, 0x02, &id_pkt);
        const cmt_pkt = [_]u8{ 3, 'v', 'o', 'r', 'b', 'i', 's', 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        try appendPage(&out, gpa, &seq, 0x00, &cmt_pkt);

        // Setup: 2 codebooks (0 = 1-entry classbook, 1 = 1-entry dim=1 VQ returning ~0.25), 2 modes (short, long)
        var setup: std.ArrayList(u8) = .empty;
        defer setup.deinit(gpa);
        try setup.appendSlice(gpa, &.{ 5, 'v', 'o', 'r', 'b', 'i', 's' });
        var bw: BitWriterLsb = .{};
        try bw.write(&setup, gpa, 1, 8); // 2 codebooks
        // cb0: dim=1, entries=1, ordered len=1, lookup=0
        try bw.write(&setup, gpa, 0x564342, 24);
        try bw.write(&setup, gpa, 1, 16);
        try bw.write(&setup, gpa, 1, 24);
        try bw.write(&setup, gpa, 1, 1);
        try bw.write(&setup, gpa, 0, 5);
        try bw.write(&setup, gpa, 1, 1);
        try bw.write(&setup, gpa, 0, 4);
        // cb1: dim=1, entries=1, ordered len=1, lookup=2, min=0.25 (via mant=1, exp=-2 -> 786<<21 | 1)
        try bw.write(&setup, gpa, 0x564342, 24);
        try bw.write(&setup, gpa, 1, 16);
        try bw.write(&setup, gpa, 1, 24);
        try bw.write(&setup, gpa, 1, 1);
        try bw.write(&setup, gpa, 0, 5);
        try bw.write(&setup, gpa, 1, 1);
        try bw.write(&setup, gpa, 2, 4);
        try bw.write(&setup, gpa, (786 << 21) | 1, 32); // min_val = 0.25
        try bw.write(&setup, gpa, 0, 32); // delta_val = 0
        try bw.write(&setup, gpa, 0, 4); // val_bits = 1
        try bw.write(&setup, gpa, 0, 1); // seq_p = false
        try bw.write(&setup, gpa, 0, 1); // mult[0] = 0
        // 1 time
        try bw.write(&setup, gpa, 0, 6);
        try bw.write(&setup, gpa, 0, 16);
        // 1 floor1
        try bw.write(&setup, gpa, 0, 6);
        try bw.write(&setup, gpa, 1, 16);
        try bw.write(&setup, gpa, 0, 5);
        try bw.write(&setup, gpa, 0, 2); // mult=1
        try bw.write(&setup, gpa, 7, 4); // rangebits=7
        // 1 residue type 1
        try bw.write(&setup, gpa, 0, 6);
        try bw.write(&setup, gpa, 1, 16);
        try bw.write(&setup, gpa, 0, 24); // begin
        try bw.write(&setup, gpa, 16, 24); // end
        try bw.write(&setup, gpa, 15, 24); // part_size = 16
        try bw.write(&setup, gpa, 0, 6); // 1 classification
        try bw.write(&setup, gpa, 0, 8); // classbook 0
        try bw.write(&setup, gpa, 1, 3); // cascade pass 0 active
        try bw.write(&setup, gpa, 0, 1); // no hi
        try bw.write(&setup, gpa, 1, 8); // book[0][0] = cb1
        // 1 mapping
        try bw.write(&setup, gpa, 0, 6);
        try bw.write(&setup, gpa, 0, 16);
        try bw.write(&setup, gpa, 0, 1);
        try bw.write(&setup, gpa, 0, 1);
        try bw.write(&setup, gpa, 0, 2);
        try bw.write(&setup, gpa, 0, 8);
        try bw.write(&setup, gpa, 0, 8);
        try bw.write(&setup, gpa, 0, 8);
        // 2 modes: mode 0 = short, mode 1 = long
        try bw.write(&setup, gpa, 1, 6);
        try bw.write(&setup, gpa, 0, 1);
        try bw.write(&setup, gpa, 0, 16);
        try bw.write(&setup, gpa, 0, 16);
        try bw.write(&setup, gpa, 0, 8);
        try bw.write(&setup, gpa, 1, 1);
        try bw.write(&setup, gpa, 0, 16);
        try bw.write(&setup, gpa, 0, 16);
        try bw.write(&setup, gpa, 0, 8);
        try bw.write(&setup, gpa, 1, 1); // framing
        try bw.flush(&setup, gpa);
        try appendPage(&out, gpa, &seq, 0x00, setup.items);

        // 3 audio packets: SHORT (mode 0) -> LONG (mode 1, prev=0, next=0) -> SHORT (mode 0)
        const modes_seq = [_]u32{ 0, 1, 0 };
        for (modes_seq, 0..) |m_idx, pi| {
            var pkt: std.ArrayList(u8) = .empty;
            defer pkt.deinit(gpa);
            var pbw: BitWriterLsb = .{};
            try pbw.write(&pkt, gpa, 0, 1); // audio packet
            try pbw.write(&pkt, gpa, m_idx, 1); // mode_idx (1 bit)
            if (m_idx == 1) {
                try pbw.write(&pkt, gpa, 0, 1); // prev_win = short
                try pbw.write(&pkt, gpa, 0, 1); // next_win = short
            }
            try pbw.write(&pkt, gpa, 1, 1); // floor nonzero
            try pbw.write(&pkt, gpa, 255, 8); // y0 = 0 dB
            try pbw.write(&pkt, gpa, 255, 8); // y1 = 0 dB
            // Provide classbook + 16 residue symbol bits (all 0s -> single-entry cb0/cb1)
            try pbw.write(&pkt, gpa, 0, 20);
            try pbw.flush(&pkt, gpa);
            try appendPage(&out, gpa, &seq, if (pi == 2) 0x04 else 0x00, pkt.items);
        }

        var clip = try decodeOggVorbis(gpa, out.items);
        defer clip.deinit(gpa);
        // Exact Vorbis I transition lengths: (64 + 256)/4 + (256 + 64)/4 = 80 + 80 = 160 frames
        try std.testing.expectEqual(@as(usize, 160), clip.frame_count);
        var peak: f32 = 0.0;
        for (clip.samples) |s| peak = @max(peak, @abs(s));
        try std.testing.expect(peak > 0.01);
    }
}
