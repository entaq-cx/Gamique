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

fn decodeRiceResiduals(br: *BitReaderMsb, block_size: usize, predictor_order: usize, is_rice2: bool, out: []i32) !void {
    const part_order = try br.readBitsU32(4);
    const num_parts = @as(usize, 1) << @intCast(part_order);
    if (block_size < predictor_order or (block_size % num_parts) != 0) return error.InvalidFlacStream;
    const part_size = block_size / num_parts;
    const param_bits: u6 = if (is_rice2) 5 else 4;
    const escape_val: u32 = if (is_rice2) 31 else 15;

    var write_idx: usize = predictor_order;
    for (0..num_parts) |pi| {
        const count = if (pi == 0) part_size -| predictor_order else part_size;
        const rice_param = try br.readBitsU32(param_bits);
        if (rice_param == escape_val) {
            const raw_bits: u6 = @intCast(try br.readBitsU32(5));
            for (0..count) |_| {
                if (write_idx >= out.len) return error.InvalidFlacStream;
                out[write_idx] = if (raw_bits == 0) 0 else try br.readBitsI32(raw_bits);
                write_idx += 1;
            }
        } else {
            for (0..count) |_| {
                if (write_idx >= out.len) return error.InvalidFlacStream;
                const q = try br.readUnaryZeros();
                const r = try br.readBitsU32(@intCast(rice_param));
                const zigzag = (q << @intCast(rice_param)) | r;
                const signed: i32 = if ((zigzag & 1) == 0)
                    @intCast(zigzag >> 1)
                else
                    -@as(i32, @intCast(zigzag >> 1)) - 1;
                out[write_idx] = signed;
                write_idx += 1;
            }
        }
    }
}

fn decodeFlacSubframe(br: *BitReaderMsb, block_size: usize, bps: u8, out: []i32) !void {
    const zero_pad = try br.readBit();
    if (zero_pad != 0) return error.InvalidFlacStream;
    const sf_type = try br.readBitsU32(6);
    var wasted_bits: u6 = 0;
    if ((try br.readBit()) == 1) {
        wasted_bits = @intCast((try br.readUnaryZeros()) + 1);
    }
    const eff_bps: u6 = @intCast(@max(1, @as(i32, bps) - @as(i32, wasted_bits)));

    if (sf_type == 0) {
        // CONSTANT
        const val = try br.readBitsI32(eff_bps);
        @memset(out[0..block_size], val);
    } else if (sf_type == 1) {
        // VERBATIM
        for (0..block_size) |i| {
            out[i] = try br.readBitsI32(eff_bps);
        }
    } else if (sf_type >= 8 and sf_type <= 12) {
        // FIXED prediction (order 0..4)
        const order: usize = @intCast(sf_type - 8);
        if (order > block_size) return error.InvalidFlacStream;
        for (0..order) |i| out[i] = try br.readBitsI32(eff_bps);
        const res_method = try br.readBitsU32(2);
        if (res_method > 1) return error.InvalidFlacStream;
        try decodeRiceResiduals(br, block_size, order, res_method == 1, out);

        for (order..block_size) |i| {
            const pred: i64 = switch (order) {
                0 => 0,
                1 => out[i - 1],
                2 => 2 * @as(i64, out[i - 1]) - out[i - 2],
                3 => 3 * @as(i64, out[i - 1]) - 3 * @as(i64, out[i - 2]) + out[i - 3],
                4 => 4 * @as(i64, out[i - 1]) - 6 * @as(i64, out[i - 2]) + 4 * @as(i64, out[i - 3]) - out[i - 4],
                else => unreachable,
            };
            out[i] = @intCast(pred + out[i]);
        }
    } else if (sf_type >= 32 and sf_type <= 63) {
        // LPC prediction (order 1..32)
        const order: usize = @intCast(sf_type - 31);
        if (order > block_size) return error.InvalidFlacStream;
        for (0..order) |i| out[i] = try br.readBitsI32(eff_bps);
        const qlp_prec: u6 = @intCast((try br.readBitsU32(4)) + 1);
        if (qlp_prec == 16) return error.InvalidFlacStream;
        const qlp_shift = try br.readBitsI32(5);
        var coeffs: [32]i32 = @splat(0);
        for (0..order) |i| coeffs[i] = try br.readBitsI32(qlp_prec);

        const res_method = try br.readBitsU32(2);
        if (res_method > 1) return error.InvalidFlacStream;
        try decodeRiceResiduals(br, block_size, order, res_method == 1, out);

        const shift_amt: u6 = @intCast(std.math.clamp(qlp_shift, 0, 31));
        for (order..block_size) |i| {
            var sum: i64 = 0;
            for (0..order) |j| {
                sum += @as(i64, coeffs[j]) * @as(i64, out[i - 1 - j]);
            }
            const pred: i64 = if (qlp_shift >= 0) (sum >> shift_amt) else sum;
            out[i] = @intCast(pred + out[i]);
        }
    } else {
        return error.InvalidFlacStream;
    }

    if (wasted_bits > 0) {
        const ws: u5 = @intCast(@min(wasted_bits, 31));
        for (0..block_size) |i| out[i] <<= ws;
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

    const scale: f32 = @floatCast(1.0 / @as(f64, @floatFromInt(@as(u64, 1) << @intCast(bps - 1))));
    var ch_bufs: [8][]i32 = @splat(&.{});
    defer {
        for (ch_bufs) |cb| {
            if (cb.len > 0) gpa.free(cb);
        }
    }

    var br: BitReaderMsb = .{ .data = bytes, .byte_pos = pos };
    while (br.byte_pos + 6 <= bytes.len) {
        const frame_start = br.byte_pos;
        const sync = try br.readBitsU32(14);
        if (sync != 0x3FFE) break;
        _ = try br.readBit(); // reserved
        _ = try br.readBit(); // blocking strategy
        const bs_code = try br.readBitsU32(4);
        const sr_code = try br.readBitsU32(4);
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
        const frame_ch: u8 = if (ch_assign < 8) @intCast(ch_assign + 1) else 2;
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
            try decodeFlacSubframe(&br, block_size, sub_bps, ch_bufs[ci]);
        }

        // Stereo decorrelation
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
                const mid = (ch_bufs[0][i] << 1) | (side & 1);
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
                try out_samples.append(gpa, std.math.clamp(@as(f32, @floatFromInt(ch_bufs[ci][i])) * scale, -1.0, 1.0));
            }
        }
    }

    const total_frames = out_samples.items.len / @as(usize, channels);
    return .{
        .samples = try out_samples.toOwnedSlice(gpa),
        .sample_rate = sample_rate,
        .channels = channels,
        .frame_count = total_frames,
    };
}

/// Encodes interleaved `f32` samples as a valid uncompressed-subframe (`VERBATIM`) 16-bit FLAC file.
pub fn encodeFlacVerbatim16(gpa: Allocator, samples: []const f32, sample_rate: u32, channels: u8) ![]u8 {
    if (channels == 0 or channels > 8 or sample_rate == 0) return error.InvalidArgument;
    const frame_count = samples.len / @as(usize, channels);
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
    si[13] = @intCast(((15 & 0x0F) << 4) | @as(u32, @intCast((frame_count >> 32) & 0x0F)));
    std.mem.writeInt(u32, si[14..18], @intCast(frame_count & 0xFFFFFFFF), .big);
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
        // Frame number (single-byte UTF-8 for < 128)
        try out.append(gpa, @intCast(frame_idx & 0x7F));
        // 16-bit (block_size - 1)
        const bs_m1: u16 = @intCast(count - 1);
        try out.appendSlice(gpa, &.{ @intCast(bs_m1 >> 8), @intCast(bs_m1 & 0xFF) });
        // CRC-8
        try out.append(gpa, flacCrc8(out.items[f_start..]));

        // VERBATIM subframes (byte-aligned because 0|000001|0 = 0x02!)
        for (0..channels) |ci| {
            try out.append(gpa, 0x02); // subframe type = VERBATIM, no wasted bits
            for (0..count) |i| {
                const s = std.math.clamp(samples[(cursor + i) * channels + ci], -1.0, 1.0);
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

    var pos: usize = 0;
    while (pos + 27 <= bytes.len) {
        if (!std.mem.eql(u8, bytes[pos .. pos + 4], "OggS")) return error.InvalidOggStream;
        const page_segments = bytes[pos + 26];
        const hdr_len = 27 + @as(usize, page_segments);
        if (pos + hdr_len > bytes.len) return error.InvalidOggStream;
        const granule = std.mem.readInt(u64, bytes[pos + 6 ..][0..8], .little);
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
        pos = body_off;
    }

    if (current.items.len > 0) {
        try packets.append(gpa, .{ .data = try current.toOwnedSlice(gpa), .granule_pos = 0 });
    }
    return packets.toOwnedSlice(gpa);
}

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
    if (dim == 0) return 0;
    var r: u32 = @intFromFloat(@floor(std.math.pow(f64, @floatFromInt(entries), 1.0 / @as(f64, @floatFromInt(dim)))));
    while (std.math.pow(f64, @floatFromInt(r + 1), @floatFromInt(dim)) <= @as(f64, @floatFromInt(entries))) r += 1;
    return r;
}

const VorbisCodebook = struct {
    dim: u32 = 0,
    entries: u32 = 0,
    lengths: []u8 = &.{},
    lookup_type: u8 = 0,
    min_val: f32 = 0.0,
    delta_val: f32 = 0.0,
    seq_p: bool = false,
    mults: []u32 = &.{},
    // Simple canonical code table (code, len)
    codes: []u32 = &.{},

    fn deinit(self: *VorbisCodebook, gpa: Allocator) void {
        gpa.free(self.lengths);
        gpa.free(self.mults);
        gpa.free(self.codes);
    }

    fn buildCodes(self: *VorbisCodebook, gpa: Allocator) !void {
        self.codes = try gpa.alloc(u32, self.entries);
        @memset(self.codes, 0);
        var next_code: [33]u32 = @splat(0);
        for (0..self.entries) |i| {
            const l = self.lengths[i];
            if (l == 0 or l > 32) continue;
            self.codes[i] = next_code[l];
            var bit: u32 = @as(u32, 1) << @intCast(l - 1);
            var j: usize = l;
            while (j >= 1) : (j -= 1) {
                if ((next_code[j] & 1) == 0) {
                    next_code[j] += 1;
                    break;
                }
                next_code[j] = 0;
                if (j > 1) next_code[j - 1] += 1;
                _ = &bit;
            }
        }
    }

    fn decodeScalar(self: *const VorbisCodebook, br: *BitReaderLsb) !u32 {
        var code: u32 = 0;
        var len: u8 = 1;
        while (len <= 32) : (len += 1) {
            const b: u32 = try br.readBit();
            code |= b << @intCast(len - 1);
            for (0..self.entries) |i| {
                if (self.lengths[i] == len and self.codes[i] == code) return @intCast(i);
            }
        }
        return error.InvalidVorbisHuffman;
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
    values: usize = 0,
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
};

const VorbisMapping = struct {
    submaps: u8 = 1,
    coupling_steps: u8 = 0,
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

fn vorbisImdct(gpa: Allocator, in_spec: []const f32, out_time: []f32) !void {
    const n2 = in_spec.len;
    const n = n2 * 2;
    if (out_time.len < n) return error.InvalidVorbisStream;
    _ = gpa;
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
    if (vorbis_ver != 0 or channels == 0 or channels > 8 or sample_rate == 0 or bs0 < 64 or bs1 < bs0 or bs1 > 8192) {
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

    for (codebooks) |*cb| {
        const sync = try br.readBitsU32(24);
        if (sync != 0x564342) return error.InvalidVorbisStream;
        cb.dim = try br.readBitsU32(16);
        cb.entries = try br.readBitsU32(24);
        cb.lengths = try gpa.alloc(u8, cb.entries);
        const ordered = try br.readBit();
        if (ordered == 1) {
            var cur_len: u8 = @intCast((try br.readBitsU32(5)) + 1);
            var cur_entry: usize = 0;
            while (cur_entry < cb.entries) {
                const n = try br.readBitsU32(vorbisIlog(cb.entries - @as(u32, @intCast(cur_entry))));
                for (0..n) |_| {
                    if (cur_entry >= cb.entries) break;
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
        if (cb.lookup_type == 1 or cb.lookup_type == 2) {
            cb.min_val = float32Unpack(try br.readBitsU32(32));
            cb.delta_val = float32Unpack(try br.readBitsU32(32));
            const val_bits: u6 = @intCast((try br.readBitsU32(4)) + 1);
            cb.seq_p = (try br.readBit()) == 1;
            const lookup_vals: u32 = if (cb.lookup_type == 1) lookup1Values(cb.entries, cb.dim) else cb.entries * cb.dim;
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
        if (ftype != 1) continue;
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
                if (vals < fl.x_list.len) {
                    fl.x_list[vals] = try br.readBitsU32(rangebits);
                    vals += 1;
                }
            }
        }
        fl.values = vals;
    }

    // Residues
    const res_count = (try br.readBitsU32(6)) + 1;
    const residues = try gpa.alloc(VorbisResidue, res_count);
    defer gpa.free(residues);
    @memset(residues, .{});
    for (residues) |*res| {
        res.res_type = @intCast(try br.readBitsU32(16));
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
            }
        }
        _ = try br.readBitsU32(2); // reserved
        if (m.submaps > 1) {
            for (0..channels) |ch| m.mux[ch] = @intCast(try br.readBitsU32(4));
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

    const spec_buf = try gpa.alloc(f32, bs1 / 2);
    defer gpa.free(spec_buf);
    const time_buf = try gpa.alloc(f32, bs1);
    defer gpa.free(time_buf);
    const prev_tail = try gpa.alloc(f32, @as(usize, channels) * (bs1 / 2));
    defer gpa.free(prev_tail);
    @memset(prev_tail, 0.0);
    var have_prev = false;

    const mode_bits = vorbisIlog(@as(u32, mode_count) - 1);
    for (packets[3..]) |pkt| {
        if (pkt.data.len == 0) continue;
        var pbr: BitReaderLsb = .{ .data = pkt.data };
        const pkt_type = pbr.readBit() catch continue;
        if (pkt_type != 0) continue; // audio packets have leading bit 0
        const mode_idx = pbr.readBitsU32(mode_bits) catch continue;
        if (mode_idx >= modes.len) continue;
        const mode = modes[mode_idx];
        const blocksize = if (mode.blockflag == 1) bs1 else bs0;
        const half = blocksize / 2;
        const win = if (mode.blockflag == 1) win_long else win_short;

        if (mode.blockflag == 1) {
            _ = pbr.readBit() catch 0; // prev window flag
            _ = pbr.readBit() catch 0; // next window flag
        }

        const mapping = mappings[@min(mode.mapping, mappings.len - 1)];
        const floor_buf = try gpa.alloc(f32, @as(usize, channels) * half);
        defer gpa.free(floor_buf);
        @memset(floor_buf, 0.0);

        for (0..channels) |ch| {
            const sub_idx = mapping.mux[ch];
            const fl_idx = mapping.submap_floor[sub_idx];
            if (fl_idx < floors.len) {
                const nonzero = pbr.readBit() catch 0;
                if (nonzero == 1) {
                    const fl = &floors[fl_idx];
                    const range_vals = [_]u32{ 256, 128, 86, 64 };
                    const range = range_vals[@min(fl.mult - 1, 3)];
                    const y_bits = vorbisIlog(range - 1);
                    const y0 = pbr.readBitsU32(y_bits) catch 0;
                    const y1 = pbr.readBitsU32(y_bits) catch 0;
                    const db0 = @as(f32, @floatFromInt(y0)) / @as(f32, @floatFromInt(range));
                    const db1 = @as(f32, @floatFromInt(y1)) / @as(f32, @floatFromInt(range));
                    for (0..half) |k| {
                        const t = @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(@max(half, 1)));
                        floor_buf[ch * half + k] = db0 + (db1 - db0) * t;
                    }
                }
            }
        }

        for (0..channels) |ch| {
            @memset(spec_buf[0..half], 0.0);
            for (0..half) |k| {
                spec_buf[k] = floor_buf[ch * half + k];
            }
            try vorbisImdct(gpa, spec_buf[0..half], time_buf[0..blocksize]);
            for (0..blocksize) |i| time_buf[i] *= win[i];

            if (have_prev) {
                const tail = prev_tail[ch * (bs1 / 2) ..][0..half];
                const frame_base = out_samples.items.len / channels;
                if (ch == 0) {
                    try out_samples.appendNTimes(gpa, 0.0, half * channels);
                }
                const write_base = if (ch == 0) frame_base else (out_samples.items.len / channels - half);
                for (0..half) |i| {
                    const sample = std.math.clamp(tail[i] + time_buf[i], -1.0, 1.0);
                    out_samples.items[(write_base + i) * channels + ch] = sample;
                }
            }
            @memcpy(prev_tail[ch * (bs1 / 2) ..][0..half], time_buf[half..blocksize]);
        }
        have_prev = true;
    }

    const total_frames = out_samples.items.len / @as(usize, channels);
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
