//! WAV audio decoding/encoding, procedural test tone synthesis, and chunked streaming.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("gamique_core");
const ring_buffer = @import("ring_buffer.zig");

pub const AudioClip = struct {
    samples: []f32, // Interleaved f32 in [-1.0, 1.0]
    sample_rate: u32,
    channels: u8,
    frame_count: usize,

    pub fn durationSeconds(self: *const AudioClip) f64 {
        if (self.sample_rate == 0) return 0.0;
        return @as(f64, @floatFromInt(self.frame_count)) / @as(f64, @floatFromInt(self.sample_rate));
    }

    pub fn deinit(self: *AudioClip, gpa: Allocator) void {
        if (self.samples.len > 0) gpa.free(self.samples);
        self.samples = &.{};
        self.frame_count = 0;
    }
};

pub const WavHeaderInfo = struct {
    audio_format: u16, // 1 = PCM, 3 = IEEE float
    channels: u8,
    sample_rate: u32,
    bits_per_sample: u16,
    data_offset: usize,
    data_size: usize,
    frame_count: usize,
};

fn buildWavHeaderInfo(
    found_fmt: bool,
    audio_format: u16,
    channels: u16,
    sample_rate: u32,
    bits_per_sample: u16,
    data_offset: u64,
    chunk_size: u32,
    total_size: u64,
) !WavHeaderInfo {
    if (!found_fmt) return error.InvalidWav;
    if (channels == 0 or channels > 8 or sample_rate == 0) return error.UnsupportedWavFormat;
    const valid_fmt = switch (audio_format) {
        1 => bits_per_sample == 8 or bits_per_sample == 16 or bits_per_sample == 24 or bits_per_sample == 32,
        3 => bits_per_sample == 32,
        else => false,
    };
    if (!valid_fmt) return error.UnsupportedWavFormat;

    const bytes_per_sample = @as(usize, bits_per_sample) / 8;
    const frame_bytes = bytes_per_sample * @as(usize, channels);
    const avail_data = @min(@as(u64, chunk_size), total_size -| data_offset);
    const frame_count_u64 = avail_data / @as(u64, frame_bytes);
    const frame_count = std.math.cast(usize, frame_count_u64) orelse return error.InvalidWav;
    const data_offset_usize = std.math.cast(usize, data_offset) orelse return error.InvalidWav;
    const data_size = std.math.mul(usize, frame_count, frame_bytes) catch return error.InvalidWav;

    return .{
        .audio_format = audio_format,
        .channels = @intCast(channels),
        .sample_rate = sample_rate,
        .bits_per_sample = bits_per_sample,
        .data_offset = data_offset_usize,
        .data_size = data_size,
        .frame_count = frame_count,
    };
}

pub fn parseWavHeaderWithTotalSize(bytes: []const u8, total_size: u64) !WavHeaderInfo {
    if (bytes.len < 44 or total_size < 44) return error.InvalidWav;
    if (!std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) {
        return error.InvalidWav;
    }

    var offset: u64 = 12;
    var found_fmt = false;
    var audio_format: u16 = 0;
    var channels: u16 = 0;
    var sample_rate: u32 = 0;
    var bits_per_sample: u16 = 0;

    while (offset <= bytes.len and bytes.len - @as(usize, @intCast(offset)) >= 8) {
        const off: usize = @intCast(offset);
        const chunk_id = bytes[off .. off + 4];
        const chunk_size = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        const body_start: u64 = offset + 8;
        const body_start_usize: usize = @intCast(body_start);

        if (std.mem.eql(u8, chunk_id, "fmt ")) {
            if (chunk_size < 16 or bytes.len - body_start_usize < 16) return error.InvalidWav;
            audio_format = std.mem.readInt(u16, bytes[body_start_usize..][0..2], .little);
            channels = std.mem.readInt(u16, bytes[body_start_usize + 2 ..][0..2], .little);
            sample_rate = std.mem.readInt(u32, bytes[body_start_usize + 4 ..][0..4], .little);
            bits_per_sample = std.mem.readInt(u16, bytes[body_start_usize + 14 ..][0..2], .little);
            found_fmt = true;
        } else if (std.mem.eql(u8, chunk_id, "data")) {
            return try buildWavHeaderInfo(
                found_fmt,
                audio_format,
                channels,
                sample_rate,
                bits_per_sample,
                body_start,
                chunk_size,
                total_size,
            );
        }

        // RIFF chunks are word-aligned (even byte padded)
        const padded_size: u64 = @as(u64, chunk_size) + (@as(u64, chunk_size) & 1);
        offset = std.math.add(u64, body_start, padded_size) catch return error.InvalidWav;
    }

    return error.InvalidWav;
}

pub fn parseWavHeader(bytes: []const u8) !WavHeaderInfo {
    return parseWavHeaderWithTotalSize(bytes, bytes.len);
}

pub fn parseWavHeaderFromFile(file: std.Io.File, io: core.Io) !WavHeaderInfo {
    const st = try file.stat(io);
    const total_size: u64 = @intCast(st.size);
    if (total_size < 44) return error.InvalidWav;

    var hdr_buf: [4096]u8 = undefined;
    const prefix_len: usize = @intCast(@min(total_size, @as(u64, hdr_buf.len)));
    const n = try file.readPositionalAll(io, hdr_buf[0..prefix_len], 0);
    if (n < 12) return error.InvalidWav;
    if (!std.mem.eql(u8, hdr_buf[0..4], "RIFF") or !std.mem.eql(u8, hdr_buf[8..12], "WAVE")) {
        return error.InvalidWav;
    }

    var offset: u64 = 12;
    var found_fmt = false;
    var audio_format: u16 = 0;
    var channels: u16 = 0;
    var sample_rate: u32 = 0;
    var bits_per_sample: u16 = 0;

    while (offset <= total_size and total_size - offset >= 8) {
        var chunk_hdr: [8]u8 = undefined;
        if (offset + 8 <= n) {
            @memcpy(&chunk_hdr, hdr_buf[@intCast(offset)..][0..8]);
        } else {
            const got = try file.readPositionalAll(io, &chunk_hdr, offset);
            if (got < 8) return error.InvalidWav;
        }

        const chunk_id = chunk_hdr[0..4];
        const chunk_size = std.mem.readInt(u32, chunk_hdr[4..8], .little);
        const body_start: u64 = offset + 8;

        if (std.mem.eql(u8, chunk_id, "fmt ")) {
            if (chunk_size < 16 or total_size - body_start < 16) return error.InvalidWav;
            var fmt_buf: [16]u8 = undefined;
            if (body_start + 16 <= n) {
                @memcpy(&fmt_buf, hdr_buf[@intCast(body_start)..][0..16]);
            } else {
                const got = try file.readPositionalAll(io, &fmt_buf, body_start);
                if (got < 16) return error.InvalidWav;
            }
            audio_format = std.mem.readInt(u16, fmt_buf[0..2], .little);
            channels = std.mem.readInt(u16, fmt_buf[2..4], .little);
            sample_rate = std.mem.readInt(u32, fmt_buf[4..8], .little);
            bits_per_sample = std.mem.readInt(u16, fmt_buf[14..16], .little);
            found_fmt = true;
        } else if (std.mem.eql(u8, chunk_id, "data")) {
            return try buildWavHeaderInfo(
                found_fmt,
                audio_format,
                channels,
                sample_rate,
                bits_per_sample,
                body_start,
                chunk_size,
                total_size,
            );
        }

        // RIFF chunks are word-aligned (even byte padded)
        const padded_size: u64 = @as(u64, chunk_size) + (@as(u64, chunk_size) & 1);
        offset = std.math.add(u64, body_start, padded_size) catch return error.InvalidWav;
    }

    return error.InvalidWav;
}

/// Decodes PCM (8/16/24/32-bit) or IEEE float (32-bit) WAV bytes into interleaved `f32` samples.
pub fn decodeWav(gpa: Allocator, bytes: []const u8) !AudioClip {
    const info = try parseWavHeader(bytes);
    const total_samples = info.frame_count * @as(usize, info.channels);
    const samples = try gpa.alloc(f32, total_samples);
    errdefer gpa.free(samples);

    decodePcmSamples(info.audio_format, info.bits_per_sample, bytes[info.data_offset .. info.data_offset + info.data_size], samples);

    return .{
        .samples = samples,
        .sample_rate = info.sample_rate,
        .channels = info.channels,
        .frame_count = info.frame_count,
    };
}

pub fn decodePcmSamples(audio_format: u16, bits_per_sample: u16, raw: []const u8, out: []f32) void {
    switch (audio_format) {
        1 => switch (bits_per_sample) {
            8 => {
                for (out, 0..) |*dst, i| {
                    const u: f32 = @floatFromInt(raw[i]);
                    dst.* = (u - 128.0) / 128.0;
                }
            },
            16 => {
                for (out, 0..) |*dst, i| {
                    const s = std.mem.readInt(i16, raw[i * 2 ..][0..2], .little);
                    dst.* = @as(f32, @floatFromInt(s)) / 32768.0;
                }
            },
            24 => {
                for (out, 0..) |*dst, i| {
                    const b0: u32 = raw[i * 3];
                    const b1: u32 = raw[i * 3 + 1];
                    const b2: u32 = raw[i * 3 + 2];
                    var v: u32 = b0 | (b1 << 8) | (b2 << 16);
                    if ((b2 & 0x80) != 0) v |= 0xFF00_0000;
                    const s: i32 = @bitCast(v);
                    dst.* = @as(f32, @floatFromInt(s)) / 8388608.0;
                }
            },
            32 => {
                for (out, 0..) |*dst, i| {
                    const s = std.mem.readInt(i32, raw[i * 4 ..][0..4], .little);
                    dst.* = @floatCast(@as(f64, @floatFromInt(s)) / 2147483648.0);
                }
            },
            else => unreachable,
        },
        3 => {
            for (out, 0..) |*dst, i| {
                const bits = std.mem.readInt(u32, raw[i * 4 ..][0..4], .little);
                dst.* = @bitCast(bits);
            }
        },
        else => unreachable,
    }
}

/// Encodes interleaved `f32` samples as a standard 16-bit PCM WAV file.
pub fn encodeWavPcm16(gpa: Allocator, samples: []const f32, sample_rate: u32, channels: u8) ![]u8 {
    if (channels == 0 or sample_rate == 0) return error.InvalidArgument;
    const data_bytes_usize = std.math.mul(usize, samples.len, 2) catch return error.WavTooLarge;
    const data_size = std.math.cast(u32, data_bytes_usize) orelse return error.WavTooLarge;
    const riff_size = std.math.add(u32, 36, data_size) catch return error.WavTooLarge;
    const total_bytes = std.math.add(usize, 44, data_bytes_usize) catch return error.WavTooLarge;
    const byte_rate = std.math.mul(u32, sample_rate, @as(u32, channels) * 2) catch return error.InvalidArgument;
    const out = try gpa.alloc(u8, total_bytes);

    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], riff_size, .little);
    @memcpy(out[8..12], "WAVE");
    @memcpy(out[12..16], "fmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, out[22..24], channels, .little);
    std.mem.writeInt(u32, out[24..28], sample_rate, .little);
    const block_align: u16 = @as(u16, channels) * 2;
    std.mem.writeInt(u32, out[28..32], byte_rate, .little);
    std.mem.writeInt(u16, out[32..34], block_align, .little);
    std.mem.writeInt(u16, out[34..36], 16, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_size, .little);

    for (samples, 0..) |s, i| {
        const finite = if (std.math.isFinite(s)) s else 0.0;
        const clamped = std.math.clamp(finite, -1.0, 1.0);
        const scaled = std.math.clamp(clamped * 32767.0, -32768.0, 32767.0);
        const pcm: i16 = @intFromFloat(@round(scaled));
        std.mem.writeInt(i16, out[44 + i * 2 ..][0..2], pcm, .little);
    }

    return out;
}

fn computeSynthFrameCount(duration_s: f32, sample_rate: u32) !usize {
    if (sample_rate == 0) return error.InvalidArgument;
    const safe_dur: f32 = if (!std.math.isFinite(duration_s) or duration_s <= 0.0) 0.0 else duration_s;
    const raw = @round(safe_dur * @as(f32, @floatFromInt(sample_rate)));
    if (!std.math.isFinite(raw) or raw > @as(f32, @floatFromInt(std.math.maxInt(u32)))) {
        return error.InvalidArgument;
    }
    return @max(1, @as(usize, @intFromFloat(raw)));
}

pub fn generateSine(gpa: Allocator, freq_hz: f32, duration_s: f32, sample_rate: u32, amplitude: f32) !AudioClip {
    const frame_count = try computeSynthFrameCount(duration_s, sample_rate);
    const samples = try gpa.alloc(f32, frame_count);
    const sr_f: f32 = @floatFromInt(sample_rate);
    for (samples, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sr_f;
        s.* = amplitude * @sin(2.0 * std.math.pi * freq_hz * t);
    }
    return .{
        .samples = samples,
        .sample_rate = sample_rate,
        .channels = 1,
        .frame_count = frame_count,
    };
}

pub fn generateSquare(gpa: Allocator, freq_hz: f32, duration_s: f32, sample_rate: u32, amplitude: f32) !AudioClip {
    const frame_count = try computeSynthFrameCount(duration_s, sample_rate);
    const samples = try gpa.alloc(f32, frame_count);
    const sr_f: f32 = @floatFromInt(sample_rate);
    for (samples, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sr_f;
        const phase = @mod(t * freq_hz, 1.0);
        s.* = if (phase < 0.5) amplitude else -amplitude;
    }
    return .{
        .samples = samples,
        .sample_rate = sample_rate,
        .channels = 1,
        .frame_count = frame_count,
    };
}

/// Chunked streaming WAV decoder pushing interleaved stereo `f32` samples into
/// a lock-free `SpscRingBuffer` for real-time music playback.
pub const StreamRing = ring_buffer.SpscRingBuffer(f32, 32_768);

pub const AudioStreamSource = struct {
    pub const chunk_frames: usize = 1024;

    gpa: Allocator,
    io: core.Io,
    ring: *StreamRing,
    file: ?std.Io.File = null,
    owned_bytes: ?[]u8 = null,
    info: WavHeaderInfo,
    cursor_frame: usize = 0,
    looping: bool = true,
    attached: bool = false,
    finished: std.atomic.Value(bool) = .init(false),
    mixer_done: std.atomic.Value(bool) = .init(false),
    flush_requested: std.atomic.Value(u64) = .init(0),
    flush_acked: std.atomic.Value(u64) = .init(0),
    scratch_raw: []u8,
    scratch_f32: []f32,
    scratch_stereo: []f32,

    pub fn openFile(gpa: Allocator, io: core.Io, path: []const u8, looping: bool) !*AudioStreamSource {
        var file = if (std.fs.path.isAbsolute(path))
            try std.Io.Dir.openFileAbsolute(io, path, .{})
        else
            try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);

        const info = try parseWavHeaderFromFile(file, io);

        const bytes_per_frame = (@as(usize, info.bits_per_sample) / 8) * @as(usize, info.channels);
        const scratch_raw = try gpa.alloc(u8, chunk_frames * bytes_per_frame);
        errdefer gpa.free(scratch_raw);
        const scratch_f32 = try gpa.alloc(f32, chunk_frames * @as(usize, info.channels));
        errdefer gpa.free(scratch_f32);
        const scratch_stereo = try gpa.alloc(f32, chunk_frames * 2);
        errdefer gpa.free(scratch_stereo);

        const ring = try gpa.create(StreamRing);
        ring.* = StreamRing.init();
        errdefer gpa.destroy(ring);

        const self = try gpa.create(AudioStreamSource);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .ring = ring,
            .file = file,
            .info = info,
            .looping = looping,
            .scratch_raw = scratch_raw,
            .scratch_f32 = scratch_f32,
            .scratch_stereo = scratch_stereo,
        };
        try self.refill();
        return self;
    }

    pub fn fromWavBytes(gpa: Allocator, io: core.Io, wav_bytes: []const u8, looping: bool) !*AudioStreamSource {
        const owned = try gpa.dupe(u8, wav_bytes);
        errdefer gpa.free(owned);
        const info = try parseWavHeader(owned);

        const bytes_per_frame = (@as(usize, info.bits_per_sample) / 8) * @as(usize, info.channels);
        const scratch_raw = try gpa.alloc(u8, chunk_frames * bytes_per_frame);
        errdefer gpa.free(scratch_raw);
        const scratch_f32 = try gpa.alloc(f32, chunk_frames * @as(usize, info.channels));
        errdefer gpa.free(scratch_f32);
        const scratch_stereo = try gpa.alloc(f32, chunk_frames * 2);
        errdefer gpa.free(scratch_stereo);

        const ring = try gpa.create(StreamRing);
        ring.* = StreamRing.init();
        errdefer gpa.destroy(ring);

        const self = try gpa.create(AudioStreamSource);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .ring = ring,
            .owned_bytes = owned,
            .info = info,
            .looping = looping,
            .scratch_raw = scratch_raw,
            .scratch_f32 = scratch_f32,
            .scratch_stereo = scratch_stereo,
        };
        try self.refill();
        return self;
    }

    pub fn deinit(self: *AudioStreamSource) void {
        if (self.file) |f| f.close(self.io);
        if (self.owned_bytes) |b| self.gpa.free(b);
        self.gpa.free(self.scratch_raw);
        self.gpa.free(self.scratch_f32);
        self.gpa.free(self.scratch_stereo);
        self.gpa.destroy(self.ring);
        self.gpa.destroy(self);
    }

    pub fn seekFrame(self: *AudioStreamSource, frame: usize) void {
        self.cursor_frame = @min(frame, self.info.frame_count);
        self.finished.store(false, .release);
        if (self.attached) {
            const next = self.flush_requested.load(.monotonic) +% 1;
            self.flush_requested.store(next, .release);
        } else {
            self.ring.clear();
        }
    }

    /// Refills the lock-free ring buffer from the IO thread / main game loop.
    /// Never called on the real-time audio callback thread.
    pub fn refill(self: *AudioStreamSource) !void {
        if (self.flush_acked.load(.acquire) != self.flush_requested.load(.monotonic)) {
            return;
        }
        if (self.info.frame_count == 0) {
            self.finished.store(true, .release);
            return;
        }
        const bytes_per_frame = (@as(usize, self.info.bits_per_sample) / 8) * @as(usize, self.info.channels);

        while (self.ring.availableWrite() >= chunk_frames * 2) {
            if (self.cursor_frame >= self.info.frame_count) {
                if (self.looping) {
                    self.cursor_frame = 0;
                } else {
                    self.finished.store(true, .release);
                    break;
                }
            }

            const remaining_frames = self.info.frame_count - self.cursor_frame;
            const n_frames = @min(chunk_frames, remaining_frames);
            const byte_off = self.info.data_offset + self.cursor_frame * bytes_per_frame;
            const byte_len = n_frames * bytes_per_frame;

            const raw_slice: []const u8 = if (self.file) |f| blk: {
                const got = try f.readPositionalAll(self.io, self.scratch_raw[0..byte_len], @intCast(byte_off));
                if (got < byte_len) {
                    self.cursor_frame = self.info.frame_count;
                    if (!self.looping) self.finished.store(true, .release);
                    break :blk self.scratch_raw[0..got];
                }
                break :blk self.scratch_raw[0..byte_len];
            } else if (self.owned_bytes) |mem|
                mem[byte_off .. byte_off + byte_len]
            else
                break;

            const decoded_frames = raw_slice.len / bytes_per_frame;
            if (decoded_frames == 0) break;

            const sample_count = decoded_frames * @as(usize, self.info.channels);
            decodePcmSamples(self.info.audio_format, self.info.bits_per_sample, raw_slice[0 .. decoded_frames * bytes_per_frame], self.scratch_f32[0..sample_count]);

            // Convert to interleaved stereo
            const stereo_samples = self.scratch_stereo[0 .. decoded_frames * 2];
            switch (self.info.channels) {
                1 => {
                    for (0..decoded_frames) |i| {
                        const m = self.scratch_f32[i];
                        stereo_samples[i * 2] = m;
                        stereo_samples[i * 2 + 1] = m;
                    }
                },
                else => {
                    const ch: usize = self.info.channels;
                    for (0..decoded_frames) |i| {
                        stereo_samples[i * 2] = self.scratch_f32[i * ch];
                        stereo_samples[i * 2 + 1] = self.scratch_f32[i * ch + 1];
                    }
                },
            }

            _ = self.ring.pushSlice(stereo_samples);
            self.cursor_frame += decoded_frames;
        }
    }
};

test "WAV encode/decode round-trip and chunked streaming source work accurately" {
    var clip = try generateSine(std.testing.allocator, 440.0, 0.05, 48_000, 0.5);
    defer clip.deinit(std.testing.allocator);

    const wav_bytes = try encodeWavPcm16(std.testing.allocator, clip.samples, clip.sample_rate, clip.channels);
    defer std.testing.allocator.free(wav_bytes);

    var decoded = try decodeWav(std.testing.allocator, wav_bytes);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqual(clip.sample_rate, decoded.sample_rate);
    try std.testing.expectEqual(clip.channels, decoded.channels);
    try std.testing.expectEqual(clip.frame_count, decoded.frame_count);
    for (clip.samples, decoded.samples) |expected, actual| {
        try std.testing.expectApproxEqAbs(expected, actual, 2e-4);
    }

    // Stream source from WAV bytes
    var stream = try AudioStreamSource.fromWavBytes(std.testing.allocator, std.testing.io, wav_bytes, false);
    defer stream.deinit();
    try std.testing.expect(stream.ring.availableRead() >= clip.frame_count * 2);
}

test "AudioStreamSource.openFile streams full WAV files larger than 4 KiB without truncation" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const path = ".zig-cache/test_stream_large.wav";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    // 0.25s @ 48 kHz mono 16-bit PCM = 12,000 frames = 24,000+ bytes (> 4096).
    var clip = try generateSine(std.testing.allocator, 440.0, 0.25, 48_000, 0.5);
    defer clip.deinit(std.testing.allocator);
    const wav_bytes = try encodeWavPcm16(std.testing.allocator, clip.samples, clip.sample_rate, clip.channels);
    defer std.testing.allocator.free(wav_bytes);
    try core.compat.writeFileAll(io, path, wav_bytes);

    var stream = try AudioStreamSource.openFile(std.testing.allocator, io, path, false);
    defer stream.deinit();
    try std.testing.expectEqual(clip.frame_count, stream.info.frame_count);

    var drained = try std.testing.allocator.alloc(f32, clip.frame_count * 2);
    defer std.testing.allocator.free(drained);
    var got_samples: usize = 0;
    var tmp: [1024]f32 = undefined;

    while (got_samples < drained.len) {
        try stream.refill();
        const n = stream.ring.popSlice(&tmp);
        if (n == 0) {
            if (stream.finished.load(.acquire)) break;
            continue;
        }
        const to_copy = @min(n, drained.len - got_samples);
        @memcpy(drained[got_samples .. got_samples + to_copy], tmp[0..to_copy]);
        got_samples += to_copy;
    }

    try std.testing.expectEqual(clip.frame_count * 2, got_samples);
    try std.testing.expectApproxEqAbs(clip.samples[0], drained[0], 2e-4);
    try std.testing.expectApproxEqAbs(clip.samples[5000], drained[5000 * 2], 2e-4);
    try std.testing.expectApproxEqAbs(clip.samples[clip.frame_count - 1], drained[(clip.frame_count - 1) * 2], 2e-4);
}

test "AudioStreamSource.openFile handles WAV files with metadata chunks exceeding 4 KiB before data" {
    const io = std.testing.io;
    std.Io.Dir.cwd().createDir(io, ".zig-cache", .default_dir) catch {};
    const path = ".zig-cache/test_stream_junk.wav";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    var clip = try generateSine(std.testing.allocator, 660.0, 0.1, 48_000, 0.4);
    defer clip.deinit(std.testing.allocator);
    const base_wav = try encodeWavPcm16(std.testing.allocator, clip.samples, clip.sample_rate, clip.channels);
    defer std.testing.allocator.free(base_wav);

    // Insert a 6,000-byte JUNK chunk right after "WAVE" so fmt+data lie past 4 KiB.
    const junk_size: u32 = 6000;
    const total_len: usize = 12 + 8 + junk_size + (base_wav.len - 12);
    const wav_with_junk = try std.testing.allocator.alloc(u8, total_len);
    defer std.testing.allocator.free(wav_with_junk);

    @memcpy(wav_with_junk[0..12], base_wav[0..12]);
    std.mem.writeInt(u32, wav_with_junk[4..8], @intCast(total_len - 8), .little);
    @memcpy(wav_with_junk[12..16], "JUNK");
    std.mem.writeInt(u32, wav_with_junk[16..20], junk_size, .little);
    @memset(wav_with_junk[20 .. 20 + junk_size], 0);
    @memcpy(wav_with_junk[20 + junk_size ..], base_wav[12..]);

    try core.compat.writeFileAll(io, path, wav_with_junk);

    var stream = try AudioStreamSource.openFile(std.testing.allocator, io, path, false);
    defer stream.deinit();
    try std.testing.expect(stream.info.data_offset > 6000);
    try std.testing.expectEqual(clip.frame_count, stream.info.frame_count);

    var first_stereo: [2]f32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), stream.ring.popSlice(&first_stereo));
    try std.testing.expectApproxEqAbs(clip.samples[0], first_stereo[0], 2e-4);

    // Absolute path handling via std.Io.Dir.openFileAbsolute
    const abs_path = try std.Io.Dir.cwd().realPathFileAlloc(io, path, std.testing.allocator);
    defer std.testing.allocator.free(abs_path);
    try std.testing.expect(std.fs.path.isAbsolute(abs_path));

    var abs_stream = try AudioStreamSource.openFile(std.testing.allocator, io, abs_path, false);
    defer abs_stream.deinit();
    var abs_first: [2]f32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), abs_stream.ring.popSlice(&abs_first));
    try std.testing.expectApproxEqAbs(clip.samples[0], abs_first[0], 2e-4);
}

test "generateSine/generateSquare and encodeWavPcm16 guard invalid durations, sample rates, and NaN" {
    try std.testing.expectError(error.InvalidArgument, generateSine(std.testing.allocator, 440.0, 0.1, 0, 0.5));
    try std.testing.expectError(error.InvalidArgument, generateSquare(std.testing.allocator, 440.0, 0.1, 0, 0.5));

    var neg_sine = try generateSine(std.testing.allocator, 440.0, -2.0, 48_000, 0.5);
    defer neg_sine.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), neg_sine.frame_count);

    var nan_sq = try generateSquare(std.testing.allocator, 440.0, std.math.nan(f32), 48_000, 0.5);
    defer nan_sq.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), nan_sq.frame_count);

    const nan_samples = [_]f32{ std.math.nan(f32), std.math.inf(f32), 0.5, -0.5 };
    const wav = try encodeWavPcm16(std.testing.allocator, &nan_samples, 48_000, 1);
    defer std.testing.allocator.free(wav);
    var decoded = try decodeWav(std.testing.allocator, wav);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), decoded.samples[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), decoded.samples[1], 1e-4);

    // Exhaustive OOM check on AudioStreamSource.fromWavBytes
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = std.math.maxInt(usize),
    });
    var step: usize = 0;
    var saw_oom = false;
    while (true) : (step += 1) {
        failing.fail_index = failing.alloc_index + step;
        if (AudioStreamSource.fromWavBytes(failing.allocator(), std.testing.io, wav, false)) |src| {
            failing.fail_index = std.math.maxInt(usize);
            src.deinit();
            break;
        } else |err| {
            failing.fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}
