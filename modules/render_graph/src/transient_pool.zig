//! Transient GPU texture pool with pass-lifetime aliasing and idle eviction.
//!
//! Textures whose RenderGraph pass lifetimes `[first_use, last_use]` do not
//! overlap within the same frame automatically alias onto the same physical
//! `rhi.TextureHandle` when their dimensions, format, usage, and sample count match.

const std = @import("std");
const Allocator = std.mem.Allocator;
const rhi = @import("gamique_rhi");

pub const TransientTextureDesc = struct {
    width: u32,
    height: u32,
    format: rhi.TextureFormat,
    usage: rhi.TextureUsage,
    texture_type: rhi.TextureType = .@"2d",
    layer_count: u32 = 1,
    sample_count: rhi.SampleCount = .x1,
    mip_levels: u32 = 1,

    pub fn eql(a: TransientTextureDesc, b: TransientTextureDesc) bool {
        return a.width == b.width and
            a.height == b.height and
            a.format == b.format and
            a.texture_type == b.texture_type and
            a.layer_count == b.layer_count and
            a.sample_count == b.sample_count and
            a.mip_levels == b.mip_levels and
            a.usage.sampler == b.usage.sampler and
            a.usage.color_target == b.usage.color_target and
            a.usage.depth_stencil_target == b.usage.depth_stencil_target and
            a.usage.graphics_storage_read == b.usage.graphics_storage_read and
            a.usage.compute_storage_read == b.usage.compute_storage_read and
            a.usage.compute_storage_write == b.usage.compute_storage_write and
            a.usage.compute_storage_simultaneous_rw == b.usage.compute_storage_simultaneous_rw;
    }
};

pub const Lifetime = struct {
    first_use: u16,
    last_use: u16,

    pub inline fn overlaps(a: Lifetime, b: Lifetime) bool {
        return a.first_use <= b.last_use and b.first_use <= a.last_use;
    }
};

pub const AliasingStats = struct {
    virtual_textures: u32 = 0,
    physical_textures_used: u32 = 0,
    aliased_count: u32 = 0,
    pool_total_textures: u32 = 0,
    pool_reclaimed_textures: u32 = 0,
};

const max_lifetimes_per_entry = 16;

const PoolEntry = struct {
    desc: TransientTextureDesc,
    handle: rhi.TextureHandle,
    last_used_frame: u64,
    used_this_frame: bool = false,
    frame_lifetimes: [max_lifetimes_per_entry]Lifetime = undefined,
    frame_lifetime_count: u8 = 0,

    fn canAlias(self: *const PoolEntry, desc: TransientTextureDesc, lifetime: Lifetime) bool {
        if (!self.desc.eql(desc)) return false;
        if (self.frame_lifetime_count >= max_lifetimes_per_entry) return false;
        for (self.frame_lifetimes[0..self.frame_lifetime_count]) |existing| {
            if (existing.overlaps(lifetime)) return false;
        }
        return true;
    }
};

pub const TransientTexturePool = struct {
    gpa: Allocator,
    entries: std.ArrayList(PoolEntry) = .empty,
    max_idle_frames: u64 = 60,
    current_frame: u64 = 0,
    last_stats: AliasingStats = .{},

    pub fn init(gpa: Allocator) TransientTexturePool {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *TransientTexturePool, device: *rhi.Device) void {
        for (self.entries.items) |entry| {
            device.destroyTexture(entry.handle);
        }
        self.entries.deinit(self.gpa);
    }

    pub fn beginFrame(self: *TransientTexturePool, frame_index: u64) void {
        self.current_frame = frame_index;
        self.last_stats = .{};
        for (self.entries.items) |*entry| {
            entry.used_this_frame = false;
            entry.frame_lifetime_count = 0;
        }
    }

    pub fn acquire(
        self: *TransientTexturePool,
        device: *rhi.Device,
        desc: TransientTextureDesc,
        lifetime: Lifetime,
    ) !rhi.TextureHandle {
        for (self.entries.items) |*entry| {
            if (entry.canAlias(desc, lifetime)) {
                entry.frame_lifetimes[entry.frame_lifetime_count] = lifetime;
                entry.frame_lifetime_count += 1;
                entry.last_used_frame = self.current_frame;
                self.last_stats.virtual_textures += 1;
                if (entry.used_this_frame) {
                    self.last_stats.aliased_count += 1;
                } else {
                    entry.used_this_frame = true;
                    self.last_stats.physical_textures_used += 1;
                }
                return entry.handle;
            }
        }

        const handle = try device.createTexture(.{
            .width = desc.width,
            .height = desc.height,
            .format = desc.format,
            .usage = desc.usage,
            .texture_type = desc.texture_type,
            .layer_count = desc.layer_count,
            .sample_count = desc.sample_count,
            .mip_levels = desc.mip_levels,
            .label = "graph.transient",
        });
        errdefer device.destroyTexture(handle);

        var entry: PoolEntry = .{
            .desc = desc,
            .handle = handle,
            .last_used_frame = self.current_frame,
            .used_this_frame = true,
            .frame_lifetime_count = 1,
        };
        entry.frame_lifetimes[0] = lifetime;

        try self.entries.append(self.gpa, entry);
        self.last_stats.virtual_textures += 1;
        self.last_stats.physical_textures_used += 1;
        return handle;
    }

    pub fn endFrame(self: *TransientTexturePool, device: *rhi.Device) void {
        var reclaimed: u32 = 0;
        var i: usize = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const entry = &self.entries.items[i];
            if (!entry.used_this_frame and (self.current_frame -| entry.last_used_frame) > self.max_idle_frames) {
                device.destroyTexture(entry.handle);
                _ = self.entries.swapRemove(i);
                reclaimed += 1;
            } else {
                entry.used_this_frame = false;
                entry.frame_lifetime_count = 0;
            }
        }
        self.last_stats.pool_reclaimed_textures = reclaimed;
        self.last_stats.pool_total_textures = @intCast(self.entries.items.len);
    }

    pub fn stats(self: *const TransientTexturePool) AliasingStats {
        return self.last_stats;
    }
};

test "TransientTexturePool aliases disjoint lifetimes and reclaims idle entries" {
    const platform = @import("gamique_platform");
    var win = try platform.MockWindow.init(.{ .width = 640, .height = 480 });
    defer win.deinit();

    var dev = try rhi.Device.init(std.testing.allocator, &win, .{});
    defer dev.deinit();

    var pool = TransientTexturePool.init(std.testing.allocator);
    pool.max_idle_frames = 2;
    defer pool.deinit(&dev);

    const desc: TransientTextureDesc = .{
        .width = 640,
        .height = 480,
        .format = .rgba16_float,
        .usage = .{ .color_target = true, .sampler = true },
    };

    // Frame 1: two disjoint lifetimes -> aliased to 1 physical texture
    pool.beginFrame(1);
    const h1 = try pool.acquire(&dev, desc, .{ .first_use = 0, .last_use = 1 });
    const h2 = try pool.acquire(&dev, desc, .{ .first_use = 2, .last_use = 3 });
    pool.endFrame(&dev);

    try std.testing.expect(h1.eql(h2));
    try std.testing.expectEqual(@as(u32, 2), pool.stats().virtual_textures);
    try std.testing.expectEqual(@as(u32, 1), pool.stats().physical_textures_used);
    try std.testing.expectEqual(@as(u32, 1), pool.stats().aliased_count);

    // Frame 2: overlapping lifetimes -> 2 distinct physical textures
    pool.beginFrame(2);
    const o1 = try pool.acquire(&dev, desc, .{ .first_use = 0, .last_use = 2 });
    const o2 = try pool.acquire(&dev, desc, .{ .first_use = 1, .last_use = 3 });
    pool.endFrame(&dev);

    try std.testing.expect(!o1.eql(o2));
    try std.testing.expectEqual(@as(u32, 2), pool.stats().physical_textures_used);
    try std.testing.expectEqual(@as(u32, 0), pool.stats().aliased_count);

    // Idle eviction after max_idle_frames (2)
    pool.beginFrame(6);
    pool.endFrame(&dev);
    try std.testing.expectEqual(@as(u32, 2), pool.stats().pool_reclaimed_textures);
    try std.testing.expectEqual(@as(u32, 0), pool.stats().pool_total_textures);

    // max_idle_frames = maxInt(u64) disables eviction without unsigned overflow panic
    pool.max_idle_frames = std.math.maxInt(u64);
    pool.beginFrame(7);
    _ = try pool.acquire(&dev, desc, .{ .first_use = 0, .last_use = 1 });
    pool.endFrame(&dev);
    pool.beginFrame(100);
    pool.endFrame(&dev);
    try std.testing.expectEqual(@as(u32, 0), pool.stats().pool_reclaimed_textures);
    try std.testing.expectEqual(@as(u32, 1), pool.stats().pool_total_textures);
}
