const std = @import("std");
const core = @import("core.zig");
const storage = @import("../storage.zig");

pub const PhotoRecord = struct {
    uuid: []const u8,
    username: []const u8 = "",
    filename: []const u8,
    extension: []const u8,
    year: []const u8,
    month: []const u8,
    day: []const u8,
    shooting_date: ?[]const u8 = null,
    upload_date: []const u8,
    width: ?i32 = null,
    height: ?i32 = null,
    version: i64 = 0,
    storage_path: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    camera_model: ?[]const u8 = null,

    pub fn clone(self: PhotoRecord, allocator: std.mem.Allocator) !PhotoRecord {
        const uuid = try allocator.dupe(u8, self.uuid);
        errdefer allocator.free(uuid);

        const username = try allocator.dupe(u8, self.username);
        errdefer allocator.free(username);

        const filename = try allocator.dupe(u8, self.filename);
        errdefer allocator.free(filename);

        const extension = try allocator.dupe(u8, self.extension);
        errdefer allocator.free(extension);

        const year = try allocator.dupe(u8, self.year);
        errdefer allocator.free(year);

        const month = try allocator.dupe(u8, self.month);
        errdefer allocator.free(month);

        const day = try allocator.dupe(u8, self.day);
        errdefer allocator.free(day);

        const shooting_date = if (self.shooting_date) |sd| try allocator.dupe(u8, sd) else null;
        errdefer if (shooting_date) |sd| allocator.free(sd);

        const upload_date = try allocator.dupe(u8, self.upload_date);
        errdefer allocator.free(upload_date);

        const storage_path = if (self.storage_path) |sp| try allocator.dupe(u8, sp) else null;
        errdefer if (storage_path) |sp| allocator.free(sp);

        const sha256 = if (self.sha256) |h| try allocator.dupe(u8, h) else null;
        errdefer if (sha256) |h| allocator.free(h);

        const camera_model = if (self.camera_model) |cm| try allocator.dupe(u8, cm) else null;

        return .{
            .uuid = uuid,
            .username = username,
            .filename = filename,
            .extension = extension,
            .year = year,
            .month = month,
            .day = day,
            .shooting_date = shooting_date,
            .upload_date = upload_date,
            .width = self.width,
            .height = self.height,
            .version = self.version,
            .storage_path = storage_path,
            .sha256 = sha256,
            .camera_model = camera_model,
        };
    }

    pub fn deinit(self: *PhotoRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.uuid);
        allocator.free(self.username);
        allocator.free(self.filename);
        allocator.free(self.extension);
        allocator.free(self.year);
        allocator.free(self.month);
        allocator.free(self.day);
        if (self.shooting_date) |sd| allocator.free(sd);
        allocator.free(self.upload_date);
        if (self.storage_path) |sp| allocator.free(sp);
        if (self.sha256) |h| allocator.free(h);
        if (self.camera_model) |cm| allocator.free(cm);
    }
};

pub const VideoMetadataRecord = struct {
    uuid: []const u8,
    codec_name: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    duration: ?[]const u8 = null,
    frame_rate: ?[]const u8 = null,
    bit_rate: ?[]const u8 = null,
    format_name: ?[]const u8 = null,
    encoder: ?[]const u8 = null,
    creation_time: ?[]const u8 = null,
    location: ?[]const u8 = null,

    pub fn clone(self: VideoMetadataRecord, allocator: std.mem.Allocator) !VideoMetadataRecord {
        @setEvalBranchQuota(10000);
        var out: VideoMetadataRecord = .{ .uuid = try allocator.dupe(u8, self.uuid) };
        errdefer out.deinit(allocator);

        inline for (comptime std.meta.fieldNames(VideoMetadataRecord)) |field_name| {
            if (comptime !std.mem.eql(u8, field_name, "uuid")) {
                if (@field(self, field_name)) |val| {
                    @field(out, field_name) = try allocator.dupe(u8, val);
                } else {
                    @field(out, field_name) = null;
                }
            }
        }
        return out;
    }

    pub fn deinit(self: *VideoMetadataRecord, allocator: std.mem.Allocator) void {
        @setEvalBranchQuota(10000);
        allocator.free(self.uuid);
        inline for (comptime std.meta.fieldNames(VideoMetadataRecord)) |field_name| {
            if (comptime !std.mem.eql(u8, field_name, "uuid")) {
                if (@field(self, field_name)) |val| {
                    allocator.free(val);
                    @field(self, field_name) = null;
                }
            }
        }
    }
};

pub const PhotoExifRecord = struct {
    uuid: []const u8,
    GPSVersionID: ?[]const u8 = null,
    GPSLatitudeRef: ?[]const u8 = null,
    GPSLatitude: ?[]const u8 = null,
    InteroperabilityIndex: ?[]const u8 = null,
    InteroperabilityVersion: ?[]const u8 = null,
    GPSLongitudeRef: ?[]const u8 = null,
    GPSLongitude: ?[]const u8 = null,
    GPSAltitudeRef: ?[]const u8 = null,
    GPSAltitude: ?[]const u8 = null,
    GPSTimeStamp: ?[]const u8 = null,
    GPSSatellites: ?[]const u8 = null,
    GPSStatus: ?[]const u8 = null,
    GPSMeasureMode: ?[]const u8 = null,
    GPSDOP: ?[]const u8 = null,
    GPSSpeedRef: ?[]const u8 = null,
    GPSSpeed: ?[]const u8 = null,
    GPSTrackRef: ?[]const u8 = null,
    GPSTrack: ?[]const u8 = null,
    GPSImgDirectionRef: ?[]const u8 = null,
    GPSImgDirection: ?[]const u8 = null,
    GPSMapDatum: ?[]const u8 = null,
    GPSDestLatitudeRef: ?[]const u8 = null,
    GPSDestLatitude: ?[]const u8 = null,
    GPSDestLongitudeRef: ?[]const u8 = null,
    GPSDestLongitude: ?[]const u8 = null,
    GPSDestBearingRef: ?[]const u8 = null,
    GPSDestBearing: ?[]const u8 = null,
    GPSDestDistanceRef: ?[]const u8 = null,
    GPSDestDistance: ?[]const u8 = null,
    GPSProcessingMethod: ?[]const u8 = null,
    GPSAreaInformation: ?[]const u8 = null,
    GPSDateStamp: ?[]const u8 = null,
    GPSDifferential: ?[]const u8 = null,
    GPSHPositioningError: ?[]const u8 = null,
    NewSubfileType: ?[]const u8 = null,
    ImageWidth: ?[]const u8 = null,
    ImageLength: ?[]const u8 = null,
    BitsPerSample: ?[]const u8 = null,
    Compression: ?[]const u8 = null,
    PhotometricInterpretation: ?[]const u8 = null,
    FillOrder: ?[]const u8 = null,
    DocumentName: ?[]const u8 = null,
    ImageDescription: ?[]const u8 = null,
    Make: ?[]const u8 = null,
    Model: ?[]const u8 = null,
    StripOffsets: ?[]const u8 = null,
    Orientation: ?[]const u8 = null,
    SamplesPerPixel: ?[]const u8 = null,
    RowsPerStrip: ?[]const u8 = null,
    StripByteCounts: ?[]const u8 = null,
    XResolution: ?[]const u8 = null,
    YResolution: ?[]const u8 = null,
    PlanarConfiguration: ?[]const u8 = null,
    ResolutionUnit: ?[]const u8 = null,
    TransferFunction: ?[]const u8 = null,
    Software: ?[]const u8 = null,
    DateTime: ?[]const u8 = null,
    Artist: ?[]const u8 = null,
    WhitePoint: ?[]const u8 = null,
    PrimaryChromaticities: ?[]const u8 = null,
    SubIFDs: ?[]const u8 = null,
    TransferRange: ?[]const u8 = null,
    JPEGProc: ?[]const u8 = null,
    JPEGInterchangeFormat: ?[]const u8 = null,
    JPEGInterchangeFormatLength: ?[]const u8 = null,
    YCbCrCoefficients: ?[]const u8 = null,
    YCbCrSubSampling: ?[]const u8 = null,
    YCbCrPositioning: ?[]const u8 = null,
    ReferenceBlackWhite: ?[]const u8 = null,
    XMLPacket: ?[]const u8 = null,
    RelatedImageFileFormat: ?[]const u8 = null,
    RelatedImageWidth: ?[]const u8 = null,
    RelatedImageLength: ?[]const u8 = null,
    CFARepeatPatternDim: ?[]const u8 = null,
    CFAPattern: ?[]const u8 = null,
    BatteryLevel: ?[]const u8 = null,
    Copyright: ?[]const u8 = null,
    ExposureTime: ?[]const u8 = null,
    FNumber: ?[]const u8 = null,
    IPTCNAA: ?[]const u8 = null,
    ImageResources: ?[]const u8 = null,
    InterColorProfile: ?[]const u8 = null,
    ExposureProgram: ?[]const u8 = null,
    SpectralSensitivity: ?[]const u8 = null,
    ISOSpeedRatings: ?[]const u8 = null,
    OECF: ?[]const u8 = null,
    TimeZoneOffset: ?[]const u8 = null,
    SensitivityType: ?[]const u8 = null,
    StandardOutputSensitivity: ?[]const u8 = null,
    RecommendedExposureIndex: ?[]const u8 = null,
    @"ISO Speed": ?[]const u8 = null,
    @"ISO Speed Latitude yyy": ?[]const u8 = null,
    @"ISO Speed Latitude zzz": ?[]const u8 = null,
    ExifVersion: ?[]const u8 = null,
    DateTimeOriginal: ?[]const u8 = null,
    DateTimeDigitized: ?[]const u8 = null,
    OffsetTime: ?[]const u8 = null,
    OffsetTimeOriginal: ?[]const u8 = null,
    OffsetTimeDigitized: ?[]const u8 = null,
    ComponentsConfiguration: ?[]const u8 = null,
    CompressedBitsPerPixel: ?[]const u8 = null,
    ShutterSpeedValue: ?[]const u8 = null,
    ApertureValue: ?[]const u8 = null,
    BrightnessValue: ?[]const u8 = null,
    ExposureBiasValue: ?[]const u8 = null,
    MaxApertureValue: ?[]const u8 = null,
    SubjectDistance: ?[]const u8 = null,
    MeteringMode: ?[]const u8 = null,
    LightSource: ?[]const u8 = null,
    Flash: ?[]const u8 = null,
    FocalLength: ?[]const u8 = null,
    SubjectArea: ?[]const u8 = null,
    TIFFEPStandardID: ?[]const u8 = null,
    MakerNote: ?[]const u8 = null,
    UserComment: ?[]const u8 = null,
    SubsecTime: ?[]const u8 = null,
    SubSecTimeOriginal: ?[]const u8 = null,
    SubSecTimeDigitized: ?[]const u8 = null,
    XPTitle: ?[]const u8 = null,
    XPComment: ?[]const u8 = null,
    XPAuthor: ?[]const u8 = null,
    XPKeywords: ?[]const u8 = null,
    XPSubject: ?[]const u8 = null,
    FlashpixVersion: ?[]const u8 = null,
    ColorSpace: ?[]const u8 = null,
    PixelXDimension: ?[]const u8 = null,
    PixelYDimension: ?[]const u8 = null,
    RelatedSoundFile: ?[]const u8 = null,
    FlashEnergy: ?[]const u8 = null,
    SpatialFrequencyResponse: ?[]const u8 = null,
    FocalPlaneXResolution: ?[]const u8 = null,
    FocalPlaneYResolution: ?[]const u8 = null,
    FocalPlaneResolutionUnit: ?[]const u8 = null,
    SubjectLocation: ?[]const u8 = null,
    ExposureIndex: ?[]const u8 = null,
    SensingMethod: ?[]const u8 = null,
    FileSource: ?[]const u8 = null,
    SceneType: ?[]const u8 = null,
    CustomRendered: ?[]const u8 = null,
    ExposureMode: ?[]const u8 = null,
    WhiteBalance: ?[]const u8 = null,
    DigitalZoomRatio: ?[]const u8 = null,
    FocalLengthIn35mmFilm: ?[]const u8 = null,
    SceneCaptureType: ?[]const u8 = null,
    GainControl: ?[]const u8 = null,
    Contrast: ?[]const u8 = null,
    Saturation: ?[]const u8 = null,
    Sharpness: ?[]const u8 = null,
    DeviceSettingDescription: ?[]const u8 = null,
    SubjectDistanceRange: ?[]const u8 = null,
    ImageUniqueID: ?[]const u8 = null,
    CameraOwnerName: ?[]const u8 = null,
    BodySerialNumber: ?[]const u8 = null,
    LensSpecification: ?[]const u8 = null,
    LensMake: ?[]const u8 = null,
    LensModel: ?[]const u8 = null,
    LensSerialNumber: ?[]const u8 = null,
    // Exif 3.0 (CIPA DC-008-2023) UTF-8 creator & workflow tags
    ImageTitle: ?[]const u8 = null,
    Photographer: ?[]const u8 = null,
    ImageEditor: ?[]const u8 = null,
    CameraFirmware: ?[]const u8 = null,
    RAWDevelopingSoftware: ?[]const u8 = null,
    ImageEditingSoftware: ?[]const u8 = null,
    MetadataEditingSoftware: ?[]const u8 = null,
    // Exif 2.32 environmental tags
    Temperature: ?[]const u8 = null,
    Humidity: ?[]const u8 = null,
    Pressure: ?[]const u8 = null,
    WaterDepth: ?[]const u8 = null,
    Acceleration: ?[]const u8 = null,
    CameraElevationAngle: ?[]const u8 = null,
    CompositeImage: ?[]const u8 = null,
    SourceImageNumberOfCompositeImage: ?[]const u8 = null,
    SourceExposureTimesOfCompositeImage: ?[]const u8 = null,
    Gamma: ?[]const u8 = null,
    PrintImageMatching: ?[]const u8 = null,
    Padding: ?[]const u8 = null,

    pub fn clone(self: PhotoExifRecord, allocator: std.mem.Allocator) !PhotoExifRecord {
        @setEvalBranchQuota(20000);
        var out: PhotoExifRecord = .{ .uuid = try allocator.dupe(u8, self.uuid) };
        errdefer out.deinit(allocator);

        inline for (comptime std.meta.fieldNames(PhotoExifRecord)) |field_name| {
            if (comptime !std.mem.eql(u8, field_name, "uuid")) {
                if (@field(self, field_name)) |val| {
                    @field(out, field_name) = try allocator.dupe(u8, val);
                } else {
                    @field(out, field_name) = null;
                }
            }
        }
        return out;
    }

    pub fn deinit(self: *PhotoExifRecord, allocator: std.mem.Allocator) void {
        @setEvalBranchQuota(20000);
        allocator.free(self.uuid);
        inline for (comptime std.meta.fieldNames(PhotoExifRecord)) |field_name| {
            if (comptime !std.mem.eql(u8, field_name, "uuid")) {
                if (@field(self, field_name)) |val| {
                    allocator.free(val);
                    @field(self, field_name) = null;
                }
            }
        }
    }
};

pub const LocationRecord = struct {
    username: []const u8,
    year: []const u8,
    month: []const u8,
    extension: []const u8,
    filename: []const u8,
    storage_path: ?[]const u8 = null,

    pub fn deinit(self: LocationRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.username);
        allocator.free(self.year);
        allocator.free(self.month);
        allocator.free(self.extension);
        allocator.free(self.filename);
        if (self.storage_path) |sp| allocator.free(sp);
    }
};

pub fn photoOrderDesc(_: void, a: PhotoRecord, b: PhotoRecord) bool {
    const date_a = a.shooting_date orelse a.upload_date;
    const date_b = b.shooting_date orelse b.upload_date;
    const primary = std.mem.order(u8, date_a, date_b);
    if (primary != .eq) return primary == .gt;
    return std.mem.order(u8, a.upload_date, b.upload_date) == .gt;
}

pub fn photoOrderAsc(_: void, a: PhotoRecord, b: PhotoRecord) bool {
    const date_a = a.shooting_date orelse a.upload_date;
    const date_b = b.shooting_date orelse b.upload_date;
    const primary = std.mem.order(u8, date_a, date_b);
    if (primary != .eq) return primary == .lt;
    return std.mem.order(u8, a.upload_date, b.upload_date) == .lt;
}

pub fn insertPhoto(record: PhotoRecord) !void {
    const store = try core.getStore(record.username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(record, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_PHOTOS, .insert, aw.written());
}

pub fn updatePhotoDimensions(username: []const u8, uuid: []const u8, width: i32, height: i32) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    const existing = store.photos.get(uuid) orelse return;
    var updated = existing;
    updated.width = width;
    updated.height = height;

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(updated, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_PHOTOS, .update, aw.written());
}

pub fn getPhotoLocation(uuid: []const u8, allocator: std.mem.Allocator) !?LocationRecord {
    const io = core.global_io orelse return error.DbNotInitialized;

    var dir = std.Io.Dir.cwd().openDir(io, core.global_db_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var seen = std.StringHashMap(void).init(allocator);
    defer {
        var k_it = seen.keyIterator();
        while (k_it.next()) |k| allocator.free(k.*);
        seen.deinit();
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;

        const username: []const u8 = if (std.mem.endsWith(u8, entry.name, ".snap.json"))
            entry.name[0 .. entry.name.len - ".snap.json".len]
        else if (std.mem.endsWith(u8, entry.name, ".wal"))
            entry.name[0 .. entry.name.len - ".wal".len]
        else
            continue;

        if (username.len == 0 or std.mem.eql(u8, username, "users")) continue;
        if (seen.contains(username)) continue;
        try seen.put(try allocator.dupe(u8, username), {});

        if (try getPhotoLocationForUser(username, uuid, allocator)) |loc| {
            return loc;
        }
    }
    return null;
}

/// Like getPhotoLocation but queries only the specified user's store.
/// This is O(1) instead of O(N users) and enforces ownership by design.
pub fn getPhotoLocationForUser(username: []const u8, uuid: []const u8, allocator: std.mem.Allocator) !?LocationRecord {
    const store = core.getStore(username) catch return null;
    store.engine.readLock();
    defer store.engine.readUnlock();

    const photo = store.photos.get(uuid) orelse return null;

    const u_dup = try allocator.dupe(u8, photo.username);
    errdefer allocator.free(u_dup);
    const y_dup = try allocator.dupe(u8, photo.year);
    errdefer allocator.free(y_dup);
    const m_dup = try allocator.dupe(u8, photo.month);
    errdefer allocator.free(m_dup);
    const e_dup = try allocator.dupe(u8, photo.extension);
    errdefer allocator.free(e_dup);
    const f_dup = try allocator.dupe(u8, photo.filename);
    errdefer allocator.free(f_dup);
    const sp_dup = if (photo.storage_path) |sp| try allocator.dupe(u8, sp) else null;

    return LocationRecord{
        .username = u_dup,
        .year = y_dup,
        .month = m_dup,
        .extension = e_dup,
        .filename = f_dup,
        .storage_path = sp_dup,
    };
}

pub fn findPhotoBySha256(username: []const u8, sha256: []const u8, allocator: std.mem.Allocator) !?PhotoRecord {
    const store = core.getStore(username) catch return null;
    store.engine.readLock();
    defer store.engine.readUnlock();

    var it = store.photos.valueIterator();
    while (it.next()) |p| {
        if (!std.mem.eql(u8, p.username, username)) continue;
        if (p.sha256) |h| {
            if (std.mem.eql(u8, h, sha256)) {
                return try p.clone(allocator);
            }
        }
    }
    return null;
}

pub fn getUserPhotos(username: []const u8, allocator: std.mem.Allocator) ![]PhotoRecord {
    return getUserPhotosFiltered(username, null, allocator);
}

pub fn getUserPhotoYears(username: []const u8, allocator: std.mem.Allocator) ![][]const u8 {
    const store = try core.getStore(username);
    store.engine.readLock();
    defer store.engine.readUnlock();

    var unique = std.StringHashMap(void).init(allocator);
    defer unique.deinit();

    var list = std.ArrayList([]const u8).empty;
    errdefer {
        for (list.items) |y| allocator.free(y);
        list.deinit(allocator);
    }

    var it = store.photos.valueIterator();
    while (it.next()) |p| {
        if (!std.mem.eql(u8, p.username, username)) continue;
        if (!unique.contains(p.year)) {
            const year_dup = try allocator.dupe(u8, p.year);
            errdefer allocator.free(year_dup);
            try unique.put(year_dup, {});
            try list.append(allocator, year_dup);
        }
    }

    std.mem.sort([]const u8, list.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .gt;
        }
    }.lessThan);

    return try list.toOwnedSlice(allocator);
}

pub fn getUserPhotosFiltered(username: []const u8, year_filter: ?[]const u8, allocator: std.mem.Allocator) ![]PhotoRecord {
    const store = try core.getStore(username);
    store.engine.readLock();
    defer store.engine.readUnlock();

    const filter_year: ?[]const u8 = if (year_filter) |yf|
        if (std.mem.eql(u8, yf, "all")) null else yf
    else
        null;

    var list = std.ArrayList(PhotoRecord).empty;
    errdefer {
        for (list.items) |*r| r.deinit(allocator);
        list.deinit(allocator);
    }

    var it = store.photos.valueIterator();
    while (it.next()) |p| {
        if (!std.mem.eql(u8, p.username, username)) continue;
        if (filter_year) |fy| {
            if (!std.mem.eql(u8, p.year, fy)) continue;
        }
        try list.append(allocator, try p.clone(allocator));
    }

    std.mem.sort(PhotoRecord, list.items, {}, photoOrderDesc);
    return try list.toOwnedSlice(allocator);
}

pub fn insertPhotoExif(username: []const u8, record: PhotoExifRecord) !void {
    const store = try core.getStore(username);

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var aw: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(record, .{ .emit_null_optional_fields = false }, &aw.writer);

    if (core.global_cache_dir) |cache_dir| {
        const exif_path = try storage.cacheExifPathFromDir(a, cache_dir, record.uuid);
        try storage.writeFileAtomic(a, store.io, exif_path, aw.written());

        // Keep trimmed camera_model on the hot PhotoRecord for O(1) admin stats.
        const trimmed_model: ?[]const u8 = if (record.Model) |m| blk: {
            const t = std.mem.trim(u8, m, " \t\r\n\x00");
            break :blk if (t.len > 0) t else null;
        } else null;

        if (trimmed_model) |model| {
            store.engine.writeLock();
            defer store.engine.writeUnlock();
            if (store.photos.get(record.uuid)) |existing| {
                const same = if (existing.camera_model) |cm| std.mem.eql(u8, cm, model) else false;
                if (!same) {
                    var updated = existing;
                    updated.camera_model = model;
                    var paw: std.Io.Writer.Allocating = .init(a);
                    try std.json.Stringify.value(updated, .{ .emit_null_optional_fields = false }, &paw.writer);
                    try store.commitWalAndApplyLocked(core.COL_PHOTOS, .update, paw.written());
                }
            }
        }
        return;
    }

    store.engine.writeLock();
    defer store.engine.writeUnlock();
    try store.commitWalAndApplyLocked(core.COL_PHOTO_EXIF, .insert, aw.written());
}

pub fn getPhotoExif(username: []const u8, uuid: []const u8, allocator: std.mem.Allocator) !?PhotoExifRecord {
    const store = try core.getStore(username);

    if (core.global_cache_dir) |cache_dir| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const exif_path = try storage.cacheExifPathFromDir(a, cache_dir, uuid);
        if (std.Io.Dir.cwd().openFile(store.io, exif_path, .{})) |file| {
            defer file.close(store.io);
            var read_buf: [4096]u8 = undefined;
            var reader = file.reader(store.io, &read_buf);
            if (reader.interface.allocRemaining(a, .limited(256 * 1024))) |bytes| {
                if (std.json.parseFromSlice(PhotoExifRecord, a, bytes, .{ .ignore_unknown_fields = true })) |parsed| {
                    return try parsed.value.clone(allocator);
                } else |_| {}
            } else |_| {}
        } else |_| {}
    }

    store.engine.readLock();
    defer store.engine.readUnlock();

    return try store.photo_exif.getCloned(allocator, uuid);
}

pub fn insertVideoMetadata(username: []const u8, record: VideoMetadataRecord) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(record, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_VIDEO_META, .insert, aw.written());
}

pub fn getVideoMetadata(username: []const u8, uuid: []const u8, allocator: std.mem.Allocator) !?VideoMetadataRecord {
    const store = try core.getStore(username);
    store.engine.readLock();
    defer store.engine.readUnlock();

    return try store.video_metadata.getCloned(allocator, uuid);
}

pub fn deletePhoto(username: []const u8, uuid: []const u8) !void {
    const store = try core.getStore(username);
    {
        store.engine.writeLock();
        defer store.engine.writeUnlock();
        try store.commitWalAndApplyLocked(core.COL_PHOTOS, .delete, uuid);
    }

    if (core.global_cache_dir) |cache_dir| {
        const exif_path = storage.cacheExifPathFromDir(store.allocator, cache_dir, uuid) catch return;
        defer store.allocator.free(exif_path);
        storage.unlinkQuiet(store.allocator, exif_path);
    }
}

pub fn updatePhotoDate(
    username: []const u8,
    uuid: []const u8,
    year: []const u8,
    month: []const u8,
    day: []const u8,
    shooting_date: []const u8,
    new_storage_path: ?[]const u8,
) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    const existing = store.photos.get(uuid) orelse return;
    var updated = existing;
    updated.year = year;
    updated.month = month;
    updated.day = day;
    updated.shooting_date = shooting_date;
    if (new_storage_path) |sp| {
        updated.storage_path = sp;
    }

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(updated, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_PHOTOS, .update, aw.written());
}

pub fn updatePhotoStorageMeta(
    username: []const u8,
    uuid: []const u8,
    storage_path: ?[]const u8,
    sha256: ?[]const u8,
) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    const existing = store.photos.get(uuid) orelse return;
    var updated = existing;
    if (storage_path) |sp| updated.storage_path = sp;
    if (sha256) |h| updated.sha256 = h;

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(updated, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_PHOTOS, .update, aw.written());
}

pub fn getPhotoDate(username: []const u8, uuid: []const u8, allocator: std.mem.Allocator) !?[]const u8 {
    const store = try core.getStore(username);
    store.engine.readLock();
    defer store.engine.readUnlock();

    const photo = store.photos.get(uuid) orelse return null;
    const date_str = photo.shooting_date orelse photo.upload_date;
    return try allocator.dupe(u8, date_str);
}

pub fn bumpPhotoVersion(username: []const u8, uuid: []const u8, new_version: i64) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    const existing = store.photos.get(uuid) orelse return;
    var updated = existing;
    updated.version = new_version;

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(updated, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_PHOTOS, .update, aw.written());
}

/// Replaces a video's file metadata (extension, storage_path, dimensions, version)
/// after transcoding while intentionally preserving the original upload's `sha256`
/// so duplicate uploads of the raw camera file continue to be detected.
pub fn updatePhotoVideoReplacement(
    username: []const u8,
    uuid: []const u8,
    new_extension: []const u8,
    new_storage_path: []const u8,
    new_width: ?i32,
    new_height: ?i32,
    new_version: i64,
) !void {
    const store = try core.getStore(username);
    store.engine.writeLock();
    defer store.engine.writeUnlock();

    const existing = store.photos.get(uuid) orelse return error.PhotoNotFound;
    var updated = existing;
    updated.extension = new_extension;
    updated.storage_path = new_storage_path;
    if (new_width) |w| updated.width = w;
    if (new_height) |h| updated.height = h;
    updated.version = new_version;

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    try std.json.Stringify.value(updated, .{ .emit_null_optional_fields = false }, &aw.writer);

    try store.commitWalAndApplyLocked(core.COL_PHOTOS, .update, aw.written());
}

pub const YearCount = struct {
    photos: u64 = 0,
    videos: u64 = 0,
};

pub const UserDbSummary = struct {
    photos: u64 = 0,
    videos: u64 = 0,
    albums: u64 = 0,
};

/// Fast read-locked in-memory aggregation of a user's photos, videos, albums,
/// year distribution, extensions, and camera models. Keys inserted into the maps
/// are duped into `allocator` (expected to be an arena).
pub fn collectUserStats(
    username: []const u8,
    allocator: std.mem.Allocator,
    year_map: *std.StringHashMap(YearCount),
    ext_map: *std.StringHashMap(u64),
    camera_map: *std.StringHashMap(u64),
) !UserDbSummary {
    const store = try core.getStore(username);
    store.engine.readLock();
    defer store.engine.readUnlock();

    var summary: UserDbSummary = .{};

    var photo_it = store.photos.valueIterator();
    while (photo_it.next()) |p| {
        const is_video = storage.isVideoExtension(p.extension);
        if (is_video) {
            summary.videos += 1;
        } else {
            summary.photos += 1;
        }

        const yr = if (p.year.len > 0) p.year else "Unknown";
        const y_gop = try year_map.getOrPut(yr);
        if (!y_gop.found_existing) {
            y_gop.key_ptr.* = try allocator.dupe(u8, yr);
            y_gop.value_ptr.* = .{};
        }
        if (is_video) {
            y_gop.value_ptr.videos += 1;
        } else {
            y_gop.value_ptr.photos += 1;
        }

        var ext_buf: [16]u8 = undefined;
        const ext_len = @min(p.extension.len, ext_buf.len);
        for (p.extension[0..ext_len], 0..) |c, i| {
            ext_buf[i] = std.ascii.toLower(c);
        }
        const ext_lower = if (ext_len > 0) ext_buf[0..ext_len] else "unknown";
        const e_gop = try ext_map.getOrPut(ext_lower);
        if (!e_gop.found_existing) {
            e_gop.key_ptr.* = try allocator.dupe(u8, ext_lower);
            e_gop.value_ptr.* = 0;
        }
        e_gop.value_ptr.* += 1;

        // Camera model from hot PhotoRecord (or legacy in-memory photo_exif fallback)
        const raw_model: ?[]const u8 = p.camera_model orelse blk: {
            if (store.photo_exif.get(p.uuid)) |ex| break :blk ex.Model;
            break :blk null;
        };
        if (raw_model) |m| {
            const trimmed = std.mem.trim(u8, m, " \t\r\n\x00");
            if (trimmed.len > 0) {
                const c_gop = try camera_map.getOrPut(trimmed);
                if (!c_gop.found_existing) {
                    c_gop.key_ptr.* = try allocator.dupe(u8, trimmed);
                    c_gop.value_ptr.* = 0;
                }
                c_gop.value_ptr.* += 1;
            }
        }
    }

    var alb_it = store.albums.valueIterator();
    while (alb_it.next()) |a| {
        if (std.mem.eql(u8, a.username, username)) {
            summary.albums += 1;
        }
    }

    return summary;
}
