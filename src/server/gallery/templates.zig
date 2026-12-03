const std = @import("std");

pub var read_only_mode: bool = false;

pub fn writeTemplateWithReadOnly(writer: anytype, html: []const u8) !void {
    if (!read_only_mode) {
        try writer.writeAll(html);
        return;
    }
    const needle = "<body class=\"gallery-body\">";
    if (std.mem.indexOf(u8, html, needle)) |idx| {
        try writer.writeAll(html[0..idx]);
        try writer.writeAll("<body class=\"gallery-body read-only-mode\">");
        try writer.writeAll(html[idx + needle.len ..]);
    } else {
        try writer.writeAll(html);
    }
}
const db = @import("../../db.zig");
const storage = @import("../../storage.zig");

pub const YearMonth = struct {
    year: []const u8,
    month: []const u8,
};

pub fn getDisplayYearMonth(r: db.PhotoRecord) YearMonth {
    if (r.shooting_date) |sd| {
        if (sd.len >= 10) {
            return .{
                .year = sd[0..4],
                .month = sd[5..7],
            };
        }
    }
    if (r.upload_date.len >= 10) {
        return .{
            .year = r.upload_date[0..4],
            .month = r.upload_date[5..7],
        };
    }
    return .{ .year = "0000", .month = "00" };
}

pub fn writeEscapedHtml(writer: anytype, input: []const u8) !void {
    for (input) |c| {
        switch (c) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            '\'' => try writer.writeAll("&#x27;"),
            else => try writer.writeByte(c),
        }
    }
}

pub fn cardRatio(r: db.PhotoRecord) f64 {
    const fw: f64 = if (r.width) |w| @floatFromInt(w) else 600.0;
    const fh: f64 = if (r.height) |h| @floatFromInt(h) else 400.0;
    const raw_ratio = fw / fh;
    return if (raw_ratio > 0.1 and raw_ratio < 10.0) raw_ratio else 1.5;
}

pub fn renderMediaCard(writer: anytype, r: db.PhotoRecord, idx: usize) !void {
    const ratio = cardRatio(r);

    const loading_attr = if (idx < 12) "" else " loading=\"lazy\"";
    const priority_attr = if (idx < 4) " fetchpriority=\"high\"" else "";

    const is_video = storage.isVideoExtension(r.extension);

    var ver_buf: [32]u8 = undefined;
    const ver_q: []const u8 = if (r.version > 0)
        std.fmt.bufPrint(&ver_buf, "?v={d}", .{r.version}) catch ""
    else
        "";

    if (is_video) {
        try writer.print(
            \\        <div class="card video-card" data-uuid="{s}" data-ratio="{d:.4}" data-preview="/previews/{s}.{s}{s}" data-hover="/hover_previews/{s}.mp4{s}" style="flex:{d:.4} 1 calc({d:.4} * var(--target-h));">
            \\            <button type="button" class="card-overflow-btn" aria-label="More options">
            \\                <svg viewBox="0 0 24 24"><path d="M12 8c1.1 0 2-.9 2-2s-.9-2-2-2-2 .9-2 2 .9 2 2 2zm0 2c-1.1 0-2 .9-2 2s.9 2 2 2 2-.9 2-2-.9-2-2-2zm0 6c-1.1 0-2 .9-2 2s.9 2 2 2 2-.9 2-2-.9-2-2-2z"/></svg>
            \\            </button>
            \\            <button type="button" class="card-select-checkbox" aria-label="Select item">
            \\                <svg viewBox="0 0 24 24"><path d="M9 16.17L4.83 12l-1.42 1.41L9 19 21 7l-1.41-1.41L9 16.17z"/></svg>
            \\            </button>
            \\            <div class="card-video-play-overlay" aria-hidden="true">
            \\                <svg viewBox="0 0 24 24"><path d="M8 5v14l11-7z"/></svg>
            \\            </div>
            \\            <img src="/thumbnails/{s}.jpg{s}" decoding="async" alt="
        , .{ r.uuid, ratio, r.uuid, r.extension, ver_q, r.uuid, ver_q, ratio, ratio, r.uuid, ver_q });
    } else {
        try writer.print(
            \\        <div class="card" data-uuid="{s}" data-ratio="{d:.4}" data-preview="/previews/{s}.jpg{s}" style="flex:{d:.4} 1 calc({d:.4} * var(--target-h));">
            \\            <button type="button" class="card-overflow-btn" aria-label="More options">
            \\                <svg viewBox="0 0 24 24"><path d="M12 8c1.1 0 2-.9 2-2s-.9-2-2-2-2 .9-2 2 .9 2 2 2zm0 2c-1.1 0-2 .9-2 2s.9 2 2 2 2-.9 2-2-.9-2-2-2zm0 6c-1.1 0-2 .9-2 2s.9 2 2 2 2-.9 2-2-.9-2-2-2z"/></svg>
            \\            </button>
            \\            <button type="button" class="card-select-checkbox" aria-label="Select item">
            \\                <svg viewBox="0 0 24 24"><path d="M9 16.17L4.83 12l-1.42 1.41L9 19 21 7l-1.41-1.41L9 16.17z"/></svg>
            \\            </button>
            \\            <img src="/thumbnails/{s}.jpg{s}" decoding="async" alt="
        , .{ r.uuid, ratio, r.uuid, ver_q, ratio, ratio, r.uuid, ver_q });
    }

    try writeEscapedHtml(writer, r.filename);

    try writer.print(
        \\"{s}{s}>
        \\            <p>
    , .{ loading_attr, priority_attr });

    try writeEscapedHtml(writer, r.filename);

    try writer.writeAll(
        \\</p>
        \\        </div>
        \\
    );
}

pub fn renderAdminBtn(writer: anytype) !void {
    try writer.writeAll(
        \\      <a href="/users" class="md-header-logout-icon-btn" title="User Management" aria-label="User Management">
        \\          <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor">
        \\              <path d="M19.14 12.94c.04-.3.06-.61.06-.94 0-.32-.02-.64-.06-.94l2.03-1.58c.18-.14.23-.41.12-.61l-1.92-3.32c-.12-.22-.37-.29-.59-.22l-2.39.96c-.5-.38-1.03-.7-1.62-.94l-.36-2.54c-.05-.24-.24-.41-.48-.41h-3.84c-.24 0-.43.17-.47.41l-.36 2.54c-.59.24-1.13.56-1.62.94l-2.39-.96c-.22-.08-.47 0-.59.22l-1.92 3.32c-.12.22-.07.49-.12.61l2.03 1.58c-.04.3-.06.61-.06.94s.02.64.06.94l-2.03 1.58c-.18.14-.23.41-.12.61l1.92 3.32c.12.22.37.29.59.22l2.39-.96c.5.38 1.03.7 1.62.94l.36 2.54c.05.24.24.41.48.41h3.84c.24 0 .43-.17.47-.41l.36-2.54c.59-.24 1.13-.56 1.62-.94l2.39.96c.22.08.47 0 .59-.22l1.92-3.32c.12-.22.07-.49-.12-.61l-2.03-1.58zM12 15.6c-1.98 0-3.6-1.62-3.6-3.6s1.62-3.6 3.6-3.6 3.6 1.62 3.6 3.6-1.62 3.6-3.6 3.6z"/>
        \\          </svg>
        \\      </a>
        \\
    );
}

pub fn renderAvatarDefault(writer: anytype) !void {
    try writer.writeAll(
        \\<button type="button" class="md-header-logout-icon-btn" style="border-radius: 50%; background: var(--md-sys-color-primary-container); color: var(--md-sys-color-on-primary-container); font-weight: 500;" data-action="profile" title="Profile" aria-label="Profile">
        \\    <svg viewBox="0 0 24 24" fill="currentColor"><path d="M12 12c2.21 0 4-1.79 4-4s-1.79-4-4-4-4 1.79-4 4 1.79 4 4 4zm0 2c-2.67 0-8 1.34-8 4v2h16v-2c0-2.66-5.33-4-8-4z"/></svg>
        \\</button>
        \\
    );
}

pub fn renderAvatarImg(writer: anytype, username: []const u8, ext: []const u8) !void {
    try writer.print(
        \\<button type="button" class="md-header-logout-icon-btn" style="border-radius: 50%; padding: 0; overflow: hidden;" data-action="profile" title="Profile" aria-label="Profile">
        \\    <img src="/avatars/{s}.{s}" style="width: 40px; height: 40px; object-fit: cover; display: block;" alt="Profile">
        \\</button>
        \\
    , .{ username, ext });
}

pub fn renderLogout(writer: anytype, is_admin: bool, username: []const u8, avatar_ext: ?[]const u8) !void {
    try writer.writeAll("  <div class=\"header-user-actions when-normal\">\n");
    if (is_admin) {
        try renderAdminBtn(writer);
    }
    if (avatar_ext) |ext| {
        if (ext.len > 0) {
            try renderAvatarImg(writer, username, ext);
        } else {
            try renderAvatarDefault(writer);
        }
    } else {
        try renderAvatarDefault(writer);
    }
    try writer.writeAll(
        \\      <button type="button" class="md-header-logout-icon-btn" data-action="logout" title="Logout" aria-label="Logout">
        \\          <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
        \\              <path d="M17 7l-1.41 1.41L18.17 11H8v2h10.17l-2.58 2.58L17 17l5-5zM4 5h8V3H4c-1.1 0-2 .9-2 2v14c0 1.1.9 2 2 2h8v-2H4V5z"/>
        \\          </svg>
        \\      </button>
        \\  </div>
        \\
    );
}

pub fn renderSharedModals(writer: anytype) !void {
    try writer.writeAll(
        \\    <!-- Global Overflow Menu (Native Popover) -->
        \\    <div id="global-menu" class="md-menu" popover="auto">
        \\        <button type="button" class="md-menu-item" data-menu-action="metadata">
        \\            <svg viewBox="0 0 24 24"><path fill="currentColor" d="M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zm1 15h-2v-6h2v6zm0-8h-2V7h2v2z"/></svg>
        \\            <span>View metadata</span>
        \\        </button>
        \\        <button type="button" class="md-menu-item" data-menu-action="change-date">
        \\            <svg viewBox="0 0 24 24"><path fill="currentColor" d="M19 3h-1V1h-2v2H8V1H6v2H5c-1.1 0-2 .9-2 2v14c0 1.1.9 2 2 2h14c1.1 0 2-.9 2-2V5c0-1.1-.9-2-2-2zm0 16H5V8h14v11zM7 10h5v5H7v-5z"/></svg>
        \\            <span>Change Date/Time</span>
        \\        </button>
        \\        <button type="button" class="md-menu-item" data-menu-action="download">
        \\            <svg viewBox="0 0 24 24"><path d="M19.35 10.04C18.67 6.59 15.64 4 12 4 9.11 4 6.6 5.64 5.35 8.04 2.34 8.36 0 10.91 0 14c0 3.31 2.69 6 6 6h13c2.76 0 5-2.24 5-5 0-2.64-2.05-4.78-4.65-4.96zM17 13l-5 5-5-5h3V9h4v4h3z"/></svg>
        \\            <span>Download</span>
        \\        </button>
        \\        <button type="button" class="md-menu-item" data-menu-action="add-to-album">
        \\            <svg viewBox="0 0 24 24"><path fill="currentColor" d="M20 6h-8l-2-2H4c-1.11 0-1.99.89-1.99 2L2 18c0 1.11.89 2 2 2h16c1.11 0 2-.89 2-2V8c0-1.11-.89-2-2-2zm-1 8h-3v3h-2v-3h-3v-2h3V9h2v3h3v2z"/></svg>
        \\            <span>Add to album</span>
        \\        </button>
        \\        <button type="button" class="md-menu-item" data-menu-action="regenerate">
        \\            <svg viewBox="0 0 24 24"><path fill="currentColor" d="M17.65 6.35A7.958 7.958 0 0 0 12 4c-4.42 0-7.99 3.58-7.99 8s3.57 8 7.99 8c3.73 0 6.84-2.55 7.73-6h-2.08A5.99 5.99 0 0 1 12 18c-3.31 0-6-2.69-6-6s2.69-6 6-6c1.66 0 3.14.69 4.22 1.78L13 11h7V4l-2.35 2.35z"/></svg>
        \\            <span>Regenerate Preview</span>
        \\        </button>
        \\        <button type="button" class="md-menu-item md-menu-item--danger" data-menu-action="delete">
        \\            <svg viewBox="0 0 24 24"><path d="M6 19c0 1.1.9 2 2 2h8c1.1 0 2-.9 2-2V7H6v12zM19 4h-3.5l-1-1h-5l-1 1H5v2h14V4z"/></svg>
        \\            <span>Delete</span>
        \\        </button>
        \\    </div>
        \\
        \\    <!-- Metadata Modal -->
        \\    <dialog id="metadata-modal" class="md-dialog md-dialog--wide" closedby="any" aria-labelledby="metadata-title">
        \\        <div class="md-dialog__header">
        \\            <div>
        \\                <h1 id="metadata-title" class="md-dialog__title">Photo Metadata</h1>
        \\                <p class="md-dialog__subtitle">Details</p>
        \\            </div>
        \\            <button type="button" class="md-dialog__close" data-dialog-close aria-label="Close" autofocus>
        \\                <svg viewBox="0 0 24 24" width="24" height="24"><path fill="currentColor" d="M19 6.41L17.59 5 12 10.59 6.41 5 5 6.41 10.59 12 5 17.59 6.41 19 12 13.41 17.59 19 19 17.59 13.41 12z"/></svg>
        \\            </button>
        \\        </div>
        \\        <div class="metadata-body">
        \\            <div id="metadata-media" class="metadata-media"></div>
        \\            <div id="metadata-list" class="metadata-list"></div>
        \\        </div>
        \\    </dialog>
        \\
        \\    <!-- Album Selection Modal -->
        \\    <dialog id="album-select-modal" class="md-dialog" closedby="any" aria-labelledby="album-select-title">
        \\        <h1 id="album-select-title" class="md-dialog__title">Add to Album</h1>
        \\        <div id="album-list-container" class="album-list-container">Loading...</div>
        \\        <div class="md-dialog__actions">
        \\            <button type="button" class="md-btn-text" data-dialog-close>Cancel</button>
        \\            <button type="button" id="submit-add-to-album" class="md-btn-filled">Add</button>
        \\        </div>
        \\    </dialog>
        \\
        \\    <!-- Change Date Modal -->
        \\    <dialog id="change-date-modal" class="md-dialog md-dialog--narrow" closedby="any" aria-labelledby="change-date-title">
        \\        <h1 id="change-date-title" class="md-dialog__title">Change Date/Time</h1>
        \\        <form id="change-date-form">
        \\            <input type="datetime-local" step="1" id="change-date-input" name="date" class="md-input" autofocus />
        \\            <div class="md-dialog__actions">
        \\                <button type="button" class="md-btn-text" data-dialog-close>Cancel</button>
        \\                <button type="submit" id="submit-change-date" class="md-btn-filled">Save</button>
        \\            </div>
        \\        </form>
        \\    </dialog>
        \\
    );
}

pub fn renderSelectionActions(writer: anytype) !void {
    try writer.writeAll(
        \\  <div id="selection-actions" class="selection-actions-container when-selecting">
        \\      <button type="button" class="md-selection-icon-btn" data-selection-action="download" title="Download selected" aria-label="Download selected">
        \\          <svg viewBox="0 0 24 24"><path d="M19.35 10.04C18.67 6.59 15.64 4 12 4 9.11 4 6.6 5.64 5.35 8.04 2.34 8.36 0 10.91 0 14c0 3.31 2.69 6 6 6h13c2.76 0 5-2.24 5-5 0-2.64-2.05-4.78-4.65-4.96zM17 13l-5 5-5-5h3V9h4v4h3z"/></svg>
        \\      </button>
        \\      <button type="button" class="md-selection-icon-btn" id="bulk-add-to-album-btn" data-selection-action="add-to-album" title="Add to album" aria-label="Add to album">
        \\          <svg viewBox="0 0 24 24"><path fill="currentColor" d="M20 6h-8l-2-2H4c-1.11 0-1.99.89-1.99 2L2 18c0 1.11.89 2 2 2h16c1.11 0 2-.89 2-2V8c0-1.11-.89-2-2-2zm-1 8h-3v3h-2v-3h-3v-2h3V9h2v3h3v2z"/></svg>
        \\      </button>
        \\      <button type="button" class="md-selection-icon-btn" id="bulk-regenerate-btn" data-selection-action="regenerate" title="Regenerate previews &amp; thumbnails" aria-label="Regenerate previews &amp; thumbnails">
        \\          <svg viewBox="0 0 24 24"><path fill="currentColor" d="M17.65 6.35A7.958 7.958 0 0 0 12 4c-4.42 0-7.99 3.58-7.99 8s3.57 8 7.99 8c3.73 0 6.84-2.55 7.73-6h-2.08A5.99 5.99 0 0 1 12 18c-3.31 0-6-2.69-6-6s2.69-6 6-6c1.66 0 3.14.69 4.22 1.78L13 11h7V4l-2.35 2.35z"/></svg>
        \\      </button>
        \\      <button type="button" class="md-selection-icon-btn" data-selection-action="delete" title="Delete selected" aria-label="Delete selected" style="color: var(--md-sys-color-error, #ba1a1a);">
        \\          <svg viewBox="0 0 24 24"><path d="M6 19c0 1.1.9 2 2 2h8c1.1 0 2-.9 2-2V7H6v12zM19 4h-3.5l-1-1h-5l-1 1H5v2h14V4z"/></svg>
        \\      </button>
        \\  </div>
        \\
    );
}

pub fn renderAlbumCard(
    writer: anytype,
    uuid: []const u8,
    name: []const u8,
    photo_count: i32,
    desc: ?[]const u8,
    cover_uuid: ?[]const u8,
    cover_ext: ?[]const u8,
    idx: usize,
) !void {
    const loading_attr = if (idx < 12) "" else " loading=\"lazy\"";
    const priority_attr = if (idx < 4) " fetchpriority=\"high\"" else "";

    try writer.print(
        \\<a class="album-card" href="/albums/{s}" style="width: 220px; background: var(--md-sys-color-surface-container); border-radius: 16px; box-shadow: 0 2px 6px rgba(0,0,0,0.1); text-decoration: none; color: inherit; overflow: hidden; display: flex; flex-direction: column;">
        \\
    , .{uuid});

    if (cover_uuid) |cu| {
        _ = cover_ext;
        try writer.print(
            \\    <img src="/thumbnails/{s}.jpg" decoding="async" alt="
        , .{cu});
        try writeEscapedHtml(writer, name);
        try writer.print(
            \\" style="width: 100%; height: 160px; object-fit: cover; border-radius: 12px 12px 0 0;"{s}{s}>
            \\
        , .{ loading_attr, priority_attr });
    } else {
        try writer.writeAll(
            \\    <div style="width: 100%; height: 160px; background: var(--md-sys-color-surface-container-high); display: flex; align-items: center; justify-content: center; border-radius: 12px 12px 0 0; color: var(--md-sys-color-primary);">
            \\        <svg viewBox="0 0 24 24" fill="currentColor" width="48" height="48">
            \\            <path d="M22 16V4c0-1.1-.9-2-2-2H8c-1.1 0-2 .9-2 2v12c0 1.1.9 2 2 2h12c1.1 0 2-.9 2-2zm-11-4 2.03 2.71L16 11l4 5H8l3-4zM2 6v14c0 1.1.9 2 2 2h14v-2H4V6H2z"/>
            \\        </svg>
            \\    </div>
            \\
        );
    }

    try writer.writeAll("    <div style=\"padding: 16px; display: flex; flex-direction: column; gap: 4px;\">\n");
    try writer.writeAll("        <h3 style=\"margin: 0; font-size: 1.1rem; font-weight: 600; color: var(--md-sys-color-on-surface); white-space: nowrap; overflow: hidden; text-overflow: ellipsis;\" title=\"");
    try writeEscapedHtml(writer, name);
    try writer.writeAll("\">");
    try writeEscapedHtml(writer, name);
    try writer.writeAll("</h3>\n");

    if (photo_count == 1) {
        try writer.writeAll("        <span style=\"font-size: 0.85rem; color: var(--md-sys-color-on-surface-variant); font-weight: 500;\">1 photo</span>\n");
    } else {
        try writer.print("        <span style=\"font-size: 0.85rem; color: var(--md-sys-color-on-surface-variant); font-weight: 500;\">{d} photos</span>\n", .{photo_count});
    }

    try writer.writeAll("        <p style=\"margin: 4px 0 0 0; font-size: 0.85rem; color: var(--md-sys-color-outline); display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; min-height: 2.4em; line-height: 1.2;\" title=\"");
    if (desc) |d| {
        try writeEscapedHtml(writer, d);
    }
    try writer.writeAll("\">");
    if (desc) |d| {
        try writeEscapedHtml(writer, d);
    }
    try writer.writeAll("</p>\n");

    try writer.writeAll(
        \\    </div>
        \\</a>
        \\
    );
}

pub fn renderAlbumEmpty(writer: anytype) !void {
    try writer.writeAll(
        \\<p style="text-align: center; width: 100%; color: var(--md-sys-color-on-surface-variant); padding: 48px 0;">No albums yet.</p>
        \\
    );
}

pub fn renderAlbumPhotosEmpty(writer: anytype) !void {
    try writer.writeAll(
        \\<p style="text-align: center; width: 100%; color: var(--md-sys-color-on-surface-variant); padding: 48px 0;">No photos in this album yet.</p>
        \\
    );
}

pub fn renderGallerySpacer(writer: anytype) !void {
    try writer.writeAll(
        \\        <div class="gallery-spacer"></div>
        \\
    );
}

pub fn renderFilterSelect(writer: anytype, years: [][]const u8, active_year: ?[]const u8) !void {
    try writer.writeAll(
        \\<div class="filter-select-container when-normal"><select id="filter-year" class="md-filter-select" name="year" aria-label="Filter by Year"><option value="all">All Years</option>
        \\
    );
    for (years) |y| {
        const selected_attr = if (active_year) |ay| (if (std.mem.eql(u8, ay, y)) " selected" else "") else "";
        try writer.print("<option value=\"{s}\"{s}>{s}</option>\n", .{ y, selected_attr, y });
    }
    try writer.writeAll(
        \\</select></div>
        \\
    );
}

pub fn renderDynamicStyle(writer: anytype, thumbnail_height: i32) !void {
    try writer.print("<style>:root {{ --target-h: {d}px; --target-h-px: {d}; }}</style>\n", .{ thumbnail_height, thumbnail_height });
}

pub fn renderPreloadTag(writer: anytype, uuid: []const u8, version: i64) !void {
    if (version > 0) {
        try writer.print("<link rel=\"preload\" as=\"image\" href=\"/thumbnails/{s}.jpg?v={d}\" fetchpriority=\"high\">\n", .{ uuid, version });
    } else {
        try writer.print("<link rel=\"preload\" as=\"image\" href=\"/thumbnails/{s}.jpg\" fetchpriority=\"high\">\n", .{uuid});
    }
}

pub const UploadAlbumTarget = struct {
    uuid: []const u8,
    name: []const u8,
};

pub fn renderUploadHtml(writer: anytype, album: ?UploadAlbumTarget) !void {
    try writer.writeAll(
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\
        \\<head>
        \\    <meta charset="UTF-8">
        \\    <meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\    <title>Upload - Image Gallery</title>
        \\    <link rel="stylesheet" href="/css/styles.css">
        \\    <link rel="stylesheet" href="/css/upload.css">
        \\</head>
        \\
        \\<body class="gallery-body">
        \\    <div class="upload-container"
    );
    if (album) |a| {
        try writer.writeAll(" data-album-uuid=\"");
        try writeEscapedHtml(writer, a.uuid);
        try writer.writeAll("\" data-return-url=\"/albums/");
        try writeEscapedHtml(writer, a.uuid);
        try writer.writeAll("\"");
    } else {
        try writer.writeAll(" data-return-url=\"/\"");
    }
    try writer.writeAll(
        \\>
        \\        <h2 style="display: flex; align-items: baseline; justify-content: center;">Upload Media</h2>
        \\        <p class="subtitle">
    );
    if (album) |a| {
        try writer.writeAll("Select or drag and drop your files to upload them to album &ldquo;");
        try writeEscapedHtml(writer, a.name);
        try writer.writeAll("&rdquo;");
    } else {
        try writer.writeAll("Select or drag and drop your files to upload them to the gallery");
    }
    try writer.writeAll(
        \\</p>
        \\
        \\        <div id="dropzone" class="dropzone" tabindex="0" role="button" aria-label="Select or drop media files">
        \\            <svg viewBox="0 0 24 24">
        \\                <path d="M19.35 10.04C18.67 6.59 15.64 4 12 4 9.11 4 6.6 5.64 5.35 8.04 2.34 8.36 0 10.91 0 14c0 3.31 2.69 6 6 6h13c2.76 0 5-2.24 5-5 0-2.64-2.05-4.78-4.65-4.96zM14 13v4h-4v-4H7l5-5 5 5h-3z" />
        \\            </svg>
        \\            <p>Drag and drop media files here</p>
        \\            <span>or click to browse from files</span>
        \\            <input type="file" id="file-input" multiple accept="image/*,video/*" hidden>
        \\        </div>
        \\
        \\        <h3 id="staged-title" class="staged-title" hidden>
        \\            Staged Files (<span id="staged-count">0</span>)
        \\        </h3>
        \\        <div id="staged-list" class="staged-list" hidden></div>
        \\
        \\        <template id="staged-item-template">
        \\            <div class="staged-item">
        \\                <div class="staged-item-progress-overlay"></div>
        \\                <img alt="preview">
        \\                <div class="staged-item-details">
        \\                    <div class="staged-item-name"></div>
        \\                    <div class="staged-item-size"></div>
        \\                </div>
        \\                <div class="staged-item-pct">0%</div>
        \\                <button type="button" class="remove-btn" title="Remove file" aria-label="Remove file">
        \\                    <svg viewBox="0 0 24 24">
        \\                        <path d="M6 19c0 1.1.9 2 2 2h8c1.1 0 2-.9 2-2V7H6v12zM19 4h-3.5l-1-1h-5l-1 1H5v2h14V4z"/>
        \\                    </svg>
        \\                </button>
        \\            </div>
        \\        </template>
        \\
        \\        <div class="error-message" id="error-message" style="margin-bottom: 1.5rem; text-align: center;" hidden></div>
        \\
        \\        <div class="upload-actions">
        \\            <a href="
    );
    if (album) |a| {
        try writer.writeAll("/albums/");
        try writeEscapedHtml(writer, a.uuid);
    } else {
        try writer.writeAll("/");
    }
    try writer.writeAll(
        \\" class="secondary-btn">Cancel</a>
        \\            <button type="button" id="upload-btn" class="primary-btn" disabled>Upload</button>
        \\        </div>
        \\    </div>
        \\
        \\    <script src="/js/core.js" defer></script>
        \\    <script src="/js/upload.js" defer></script>
        \\</body>
        \\
        \\</html>
        \\
    );
}

pub fn renderLoginHtml(writer: anytype, csrf_token: []const u8, error_message: []const u8) !void {
    try writer.print(
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\    <meta charset="UTF-8">
        \\    <meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\    <title>Secure Login</title>
        \\    <link rel="stylesheet" href="/css/styles.css">
        \\</head>
        \\<body class="login-body">
        \\    <div class="login-container">
        \\        <h2>Welcome Back</h2>
        \\        <form id="loginForm" method="POST" action="/login">
        \\            <input type="hidden" name="csrf_token" value="{s}">
        \\            <div class="md-text-field">
        \\                <input type="text" id="username" name="username" required autocomplete="username" placeholder=" ">
        \\                <label for="username">Username</label>
        \\            </div>
        \\            <div class="md-text-field">
        \\                <input type="password" id="password" name="password" required autocomplete="current-password" placeholder=" ">
        \\                <label for="password">Password</label>
        \\            </div>
        \\            <button type="submit" class="submit-btn"><span>Sign In</span></button>
        \\            <div class="error-message" id="errorMessage">
    , .{csrf_token});

    try writeEscapedHtml(writer, error_message);

    try writer.writeAll(
        \\</div>
        \\        </form>
        \\    </div>
        \\</body>
        \\</html>
        \\
    );
}

pub fn renderUsersHtml(writer: anytype) !void {
    try writeTemplateWithReadOnly(writer,
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\    <meta charset="UTF-8">
        \\    <meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\    <title>User Management - Image Gallery</title>
        \\    <link rel="stylesheet" href="/css/styles.css">
        \\    <style>
        \\        .admin-container {
        \\            max-width: 1200px;
        \\            margin: 40px auto;
        \\            padding: 32px;
        \\        }
        \\        .admin-section {
        \\            margin-bottom: 40px;
        \\        }
        \\        .admin-section h2 {
        \\            margin-top: 0;
        \\            border-bottom: 1px solid var(--md-sys-color-outline-variant, #cac4d0);
        \\            padding-bottom: 8px;
        \\        }
        \\        .form-group {
        \\            margin-bottom: 16px;
        \\        }
        \\        .form-group label {
        \\            display: block;
        \\            margin-bottom: 4px;
        \\            font-weight: 500;
        \\        }
        \\        .form-group input {
        \\            width: 100%;
        \\            padding: 12px;
        \\            border-radius: 8px;
        \\            border: 1px solid var(--md-sys-color-outline, #79747e);
        \\            background: transparent;
        \\            color: var(--md-sys-color-on-surface);
        \\            font-family: inherit;
        \\        }
        \\        .users-grid {
        \\            display: grid;
        \\            grid-template-columns: repeat(auto-fill, minmax(280px, 1fr));
        \\            gap: 24px;
        \\            margin-top: 24px;
        \\        }
        \\        .user-card {
        \\            background: var(--md-sys-color-surface-container);
        \\            border-radius: var(--md-sys-shape-corner-large);
        \\            padding: 24px;
        \\            display: flex;
        \\            align-items: center;
        \\            gap: 16px;
        \\            position: relative;
        \\            box-shadow: 0 4px 6px -1px rgba(0, 0, 0, 0.1);
        \\        }
        \\        .user-avatar {
        \\            width: 48px;
        \\            height: 48px;
        \\            border-radius: 50%;
        \\            background: var(--md-sys-color-primary-container);
        \\            color: var(--md-sys-color-on-primary-container);
        \\            display: flex;
        \\            align-items: center;
        \\            justify-content: center;
        \\            font-size: 24px;
        \\            font-weight: 500;
        \\            text-transform: uppercase;
        \\            flex-shrink: 0;
        \\        }
        \\        .user-info {
        \\            flex: 1;
        \\            overflow: hidden;
        \\        }
        \\        .user-name {
        \\            font-size: 1.1rem;
        \\            font-weight: 500;
        \\            color: var(--md-sys-color-on-surface);
        \\            white-space: nowrap;
        \\            overflow: hidden;
        \\            text-overflow: ellipsis;
        \\        }
        \\        .user-admin-badge {
        \\            font-size: 0.75em;
        \\            background: var(--md-sys-color-primary-container);
        \\            color: var(--md-sys-color-on-primary-container);
        \\            padding: 2px 6px;
        \\            border-radius: 4px;
        \\            margin-left: 6px;
        \\        }
        \\        .user-subtitle {
        \\            font-size: 0.9rem;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\            white-space: nowrap;
        \\            overflow: hidden;
        \\            text-overflow: ellipsis;
        \\        }
        \\        .user-action-btn {
        \\            background: none;
        \\            border: none;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\            cursor: pointer;
        \\            width: 40px;
        \\            height: 40px;
        \\            border-radius: 50%;
        \\            display: flex;
        \\            align-items: center;
        \\            justify-content: center;
        \\            transition: background-color 0.2s;
        \\        }
        \\        .user-action-btn:hover {
        \\            background: var(--md-sys-color-surface-container-high);
        \\        }
        \\        .user-delete-btn {
        \\            color: var(--md-sys-color-error);
        \\        }
        \\        .user-delete-btn:hover {
        \\            background: var(--md-sys-color-error-container);
        \\        }
        \\        .btn-primary {
        \\            background: var(--md-sys-color-primary, #3858e9);
        \\            color: var(--md-sys-color-on-primary, #ffffff);
        \\            border: none;
        \\            padding: 10px 24px;
        \\            border-radius: 20px;
        \\            font-weight: 500;
        \\            cursor: pointer;
        \\            font-family: inherit;
        \\        }
        \\        .btn-primary:hover {
        \\            opacity: 0.9;
        \\        }
        \\        .btn-primary:disabled,
        \\        .btn-outline:disabled {
        \\            opacity: 0.5;
        \\            cursor: not-allowed;
        \\        }
        \\        .btn-outline {
        \\            background: transparent;
        \\            color: var(--md-sys-color-primary);
        \\            border: 1px solid var(--md-sys-color-outline);
        \\            padding: 10px 20px;
        \\            border-radius: 20px;
        \\            font-weight: 500;
        \\            cursor: pointer;
        \\            font-family: inherit;
        \\        }
        \\        .btn-outline:hover {
        \\            background: var(--md-sys-color-surface-container-high);
        \\        }
        \\        .admin-tabs {
        \\            display: flex;
        \\            gap: 8px;
        \\            margin-bottom: 28px;
        \\            border-bottom: 1px solid var(--md-sys-color-outline-variant, #cac4d0);
        \\            padding-bottom: 12px;
        \\        }
        \\        .admin-tab {
        \\            text-decoration: none;
        \\            padding: 8px 18px;
        \\            border-radius: 20px;
        \\            font-weight: 500;
        \\            font-size: 0.95rem;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\            transition: background-color 0.2s, color 0.2s;
        \\        }
        \\        .admin-tab:hover {
        \\            background: var(--md-sys-color-surface-container-high);
        \\            color: var(--md-sys-color-on-surface);
        \\        }
        \\        .admin-tab.active {
        \\            background: var(--md-sys-color-primary-container);
        \\            color: var(--md-sys-color-on-primary-container);
        \\        }
        \\    </style>
        \\</head>
        \\<body class="gallery-body">
        \\    <header class="md-top-app-bar">
        \\        <div class="md-top-app-bar__left">
        \\            <a href="/" class="md-header-logout-icon-btn" style="text-decoration: none;" title="Back to Gallery" aria-label="Back to Gallery">
        \\                <svg viewBox="0 0 24 24" fill="currentColor"><path d="M20 11H7.83l5.59-5.59L12 4l-8 8 8 8 1.41-1.41L7.83 13H20v-2z"/></svg>
        \\            </a>
        \\        </div>
        \\        <span class="md-top-app-bar__title">Admin</span>
        \\        <div class="md-top-app-bar__actions">
        \\            <button type="button" class="md-header-logout-icon-btn" data-action="logout" title="Logout" aria-label="Logout">
        \\                <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
        \\                    <path d="M17 7l-1.41 1.41L18.17 11H8v2h10.17l-2.58 2.58L17 17l5-5zM4 5h8V3H4c-1.1 0-2 .9-2 2v14c0 1.1.9 2 2 2h8v-2H4V5z"/>
        \\                </svg>
        \\            </button>
        \\        </div>
        \\    </header>
        \\
        \\    <main class="admin-container">
        \\        <nav class="admin-tabs" aria-label="Admin sections">
        \\            <a href="/users" class="admin-tab active" aria-current="page">Users &amp; Maintenance</a>
        \\            <a href="/admin/stats" class="admin-tab">Statistics</a>
        \\        </nav>
        \\        <section class="admin-section">
        \\            <h2>User Management</h2>
        \\            <div id="users-grid" class="users-grid"></div>
        \\        </section>
        \\
        \\        <section class="admin-section">
        \\            <h2>System Maintenance</h2>
        \\            <div style="background: var(--md-sys-color-surface-container); border-radius: var(--md-sys-shape-corner-large); padding: 24px; margin-top: 24px; box-shadow: 0 4px 6px -1px rgba(0, 0, 0, 0.1);">
        \\                <div style="display: flex; align-items: center; justify-content: space-between; gap: 16px; flex-wrap: wrap;">
        \\                    <div>
        \\                        <h3 style="margin: 0; font-size: 1.1rem; font-weight: 500; color: var(--md-sys-color-on-surface);">Refresh Metadata</h3>
        \\                        <p style="margin: 4px 0 0 0; font-size: 0.9rem; color: var(--md-sys-color-on-surface-variant);">Rescans all original media files and repopulates EXIF and video metadata tables. This may take some time.</p>
        \\                    </div>
        \\                    <button type="button" id="btn-refresh-metadata" class="btn-primary">Refresh All Metadata</button>
        \\                </div>
        \\                <div style="border-top: 1px solid var(--md-sys-color-outline-variant); margin-top: 20px; padding-top: 20px; display: flex; align-items: center; justify-content: space-between; gap: 16px; flex-wrap: wrap;">
        \\                    <div>
        \\                        <h3 style="margin: 0; font-size: 1.1rem; font-weight: 500; color: var(--md-sys-color-on-surface);">Regenerate Previews &amp; Thumbnails</h3>
        \\                        <p style="margin: 4px 0 0 0; font-size: 0.9rem; color: var(--md-sys-color-on-surface-variant);">Rebuilds image previews/thumbnails and video posters/hover clips from originals using current quality and size settings (2 background workers).</p>
        \\                        <p id="regen-status" style="margin: 8px 0 0 0; font-size: 0.85rem; font-weight: 500; color: var(--md-sys-color-primary); display: none;"></p>
        \\                    </div>
        \\                    <div style="display: flex; gap: 10px; flex-shrink: 0;">
        \\                        <button type="button" id="btn-regen-missing" class="btn-outline">Missing Only</button>
        \\                        <button type="button" id="btn-regen-all" class="btn-primary">Regenerate All</button>
        \\                    </div>
        \\                </div>
        \\                <div style="border-top: 1px solid var(--md-sys-color-outline-variant); margin-top: 20px; padding-top: 20px; display: flex; align-items: center; justify-content: space-between; gap: 16px; flex-wrap: wrap;">
        \\                    <div>
        \\                        <h3 style="margin: 0; font-size: 1.1rem; font-weight: 500; color: var(--md-sys-color-on-surface);">Migrate Storage Layout</h3>
        \\                        <p style="margin: 4px 0 0 0; font-size: 0.9rem; color: var(--md-sys-color-on-surface-variant);">Renames legacy UUID originals to human-readable timestamped filenames, computes SHA-256 hashes, and moves derivatives into the flat sharded cache (idempotent).</p>
        \\                        <p id="migrate-status" style="margin: 8px 0 0 0; font-size: 0.85rem; font-weight: 500; color: var(--md-sys-color-primary); display: none;"></p>
        \\                    </div>
        \\                    <button type="button" id="btn-migrate-storage" class="btn-outline">Migrate Storage</button>
        \\                </div>
        \\            </div>
        \\        </section>
        \\
        \\        <button type="button" id="fab-add-user" class="md-fab" title="Add User" aria-label="Add User">
        \\            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="32" height="32" fill="currentColor">
        \\                <path d="M19 13h-6v6h-2v-6H5v-2h6V5h2v6h6v2z"/>
        \\            </svg>
        \\        </button>
        \\
        \\        <dialog id="add-user-modal" class="md-dialog" closedby="any" aria-labelledby="add-user-title">
        \\            <h1 id="add-user-title" class="md-dialog__title">Add New User</h1>
        \\            <form id="add-user-form">
        \\                <div class="form-group">
        \\                    <label for="new-username">Username</label>
        \\                    <input type="text" id="new-username" required autofocus>
        \\                </div>
        \\                <div class="form-group">
        \\                    <label for="new-real-name">Real Name</label>
        \\                    <input type="text" id="new-real-name">
        \\                </div>
        \\                <div class="form-group">
        \\                    <label for="new-password">Password</label>
        \\                    <input type="password" id="new-password" required autocomplete="new-password">
        \\                </div>
        \\                <div class="form-group" style="display: flex; align-items: center; gap: 8px;">
        \\                    <input type="checkbox" id="new-is-admin" style="width: auto;">
        \\                    <label for="new-is-admin" style="margin: 0;">Is Admin?</label>
        \\                </div>
        \\                <div class="md-dialog__actions">
        \\                    <button type="button" class="md-btn-text" data-dialog-close>Cancel</button>
        \\                    <button type="submit" class="md-btn-filled">Add User</button>
        \\                </div>
        \\            </form>
        \\        </dialog>
        \\
        \\        <dialog id="edit-user-modal" class="md-dialog" closedby="any" aria-labelledby="edit-user-title">
        \\            <h1 id="edit-user-title" class="md-dialog__title">Edit User</h1>
        \\            <form id="edit-user-form">
        \\                <input type="hidden" id="edit-username">
        \\                <div class="form-group">
        \\                    <label for="edit-real-name">Real Name</label>
        \\                    <input type="text" id="edit-real-name" autofocus>
        \\                </div>
        \\                <div class="form-group">
        \\                    <label for="edit-password">New Password (leave blank to keep current)</label>
        \\                    <input type="password" id="edit-password" autocomplete="new-password">
        \\                </div>
        \\                <div class="form-group" style="display: flex; align-items: center; gap: 8px;">
        \\                    <input type="checkbox" id="edit-is-admin" style="width: auto;">
        \\                    <label for="edit-is-admin" style="margin: 0;">Is Admin?</label>
        \\                </div>
        \\                <div class="md-dialog__actions">
        \\                    <button type="button" class="md-btn-text" data-dialog-close>Cancel</button>
        \\                    <button type="submit" class="md-btn-filled">Save Changes</button>
        \\                </div>
        \\            </form>
        \\        </dialog>
        \\    </main>
        \\
        \\    <script src="/js/core.js" defer></script>
        \\    <script src="/js/users.js" defer></script>
        \\</body>
        \\</html>
        \\
    );
}

pub fn renderAdminStatsHtml(writer: anytype) !void {
    try writeTemplateWithReadOnly(writer,
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\    <meta charset="UTF-8">
        \\    <meta name="viewport" content="width=device-width, initial-scale=1.0">
        \\    <title>Statistics - Admin</title>
        \\    <link rel="stylesheet" href="/css/styles.css">
        \\    <style>
        \\        .admin-container {
        \\            max-width: 1200px;
        \\            margin: 40px auto;
        \\            padding: 32px;
        \\        }
        \\        .admin-tabs {
        \\            display: flex;
        \\            align-items: center;
        \\            justify-content: space-between;
        \\            gap: 12px;
        \\            flex-wrap: wrap;
        \\            margin-bottom: 28px;
        \\            border-bottom: 1px solid var(--md-sys-color-outline-variant, #cac4d0);
        \\            padding-bottom: 12px;
        \\        }
        \\        .admin-tabs__links {
        \\            display: flex;
        \\            gap: 8px;
        \\        }
        \\        .admin-tab {
        \\            text-decoration: none;
        \\            padding: 8px 18px;
        \\            border-radius: 20px;
        \\            font-weight: 500;
        \\            font-size: 0.95rem;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\            transition: background-color 0.2s, color 0.2s;
        \\        }
        \\        .admin-tab:hover {
        \\            background: var(--md-sys-color-surface-container-high);
        \\            color: var(--md-sys-color-on-surface);
        \\        }
        \\        .admin-tab.active {
        \\            background: var(--md-sys-color-primary-container);
        \\            color: var(--md-sys-color-on-primary-container);
        \\        }
        \\        .stats-refresh-bar {
        \\            display: flex;
        \\            align-items: center;
        \\            gap: 12px;
        \\            font-size: 0.85rem;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\        }
        \\        .btn-outline {
        \\            background: transparent;
        \\            color: var(--md-sys-color-primary);
        \\            border: 1px solid var(--md-sys-color-outline);
        \\            padding: 8px 16px;
        \\            border-radius: 20px;
        \\            font-weight: 500;
        \\            cursor: pointer;
        \\            font-family: inherit;
        \\        }
        \\        .btn-outline:hover { background: var(--md-sys-color-surface-container-high); }
        \\        .btn-outline:disabled { opacity: 0.5; cursor: not-allowed; }
        \\        .kpi-grid {
        \\            display: grid;
        \\            grid-template-columns: repeat(auto-fit, minmax(210px, 1fr));
        \\            gap: 16px;
        \\            margin-bottom: 24px;
        \\        }
        \\        .stat-card {
        \\            background: var(--md-sys-color-surface-container);
        \\            border-radius: var(--md-sys-shape-corner-large);
        \\            padding: 22px 24px;
        \\            box-shadow: 0 4px 6px -1px rgba(0, 0, 0, 0.08);
        \\        }
        \\        .kpi-label {
        \\            font-size: 0.85rem;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\            margin-bottom: 6px;
        \\        }
        \\        .kpi-value {
        \\            font-size: 1.85rem;
        \\            font-weight: 600;
        \\            color: var(--md-sys-color-on-surface);
        \\            line-height: 1.2;
        \\        }
        \\        .kpi-sub {
        \\            margin-top: 6px;
        \\            font-size: 0.85rem;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\        }
        \\        .stats-section {
        \\            margin-bottom: 24px;
        \\        }
        \\        .stats-section h2 {
        \\            margin: 0 0 16px 0;
        \\            font-size: 1.15rem;
        \\            font-weight: 600;
        \\            color: var(--md-sys-color-on-surface);
        \\        }
        \\        .stats-two-col {
        \\            display: grid;
        \\            grid-template-columns: repeat(auto-fit, minmax(320px, 1fr));
        \\            gap: 24px;
        \\            margin-bottom: 24px;
        \\        }
        \\        .stacked-bar {
        \\            display: flex;
        \\            height: 14px;
        \\            border-radius: 7px;
        \\            overflow: hidden;
        \\            background: var(--md-sys-color-surface-container-highest, rgba(128,128,128,0.18));
        \\            margin-bottom: 16px;
        \\        }
        \\        .seg-originals { background: var(--md-sys-color-primary, #3858e9); }
        \\        .seg-cache { background: #14b8a6; }
        \\        .seg-db { background: #f59e0b; }
        \\        .seg-other { background: #94a3b8; }
        \\        .seg-disk-used { background: var(--md-sys-color-primary, #3858e9); }
        \\        .legend-grid {
        \\            display: grid;
        \\            grid-template-columns: repeat(auto-fit, minmax(180px, 1fr));
        \\            gap: 12px;
        \\        }
        \\        .legend-item {
        \\            display: flex;
        \\            align-items: center;
        \\            gap: 10px;
        \\        }
        \\        .legend-dot {
        \\            width: 12px;
        \\            height: 12px;
        \\            border-radius: 3px;
        \\            flex-shrink: 0;
        \\        }
        \\        .legend-name {
        \\            font-size: 0.85rem;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\        }
        \\        .legend-val {
        \\            font-size: 0.95rem;
        \\            font-weight: 600;
        \\            color: var(--md-sys-color-on-surface);
        \\        }
        \\        .disk-divider {
        \\            border-top: 1px solid var(--md-sys-color-outline-variant, #cac4d0);
        \\            margin-top: 18px;
        \\            padding-top: 16px;
        \\        }
        \\        .year-chart {
        \\            display: flex;
        \\            flex-direction: column;
        \\            gap: 10px;
        \\        }
        \\        .year-row {
        \\            display: grid;
        \\            grid-template-columns: 64px 1fr 110px;
        \\            align-items: center;
        \\            gap: 12px;
        \\            text-decoration: none;
        \\            color: inherit;
        \\            padding: 4px 6px;
        \\            border-radius: 8px;
        \\            transition: background-color 0.15s;
        \\        }
        \\        .year-row:hover {
        \\            background: var(--md-sys-color-surface-container-high);
        \\        }
        \\        .year-label {
        \\            font-weight: 600;
        \\            font-size: 0.95rem;
        \\            color: var(--md-sys-color-on-surface);
        \\        }
        \\        .year-track {
        \\            height: 18px;
        \\            border-radius: 6px;
        \\            background: var(--md-sys-color-surface-container-highest, rgba(128,128,128,0.16));
        \\            overflow: hidden;
        \\            display: flex;
        \\        }
        \\        .year-bar-photo { background: var(--md-sys-color-primary, #3858e9); height: 100%; }
        \\        .year-bar-video { background: #14b8a6; height: 100%; }
        \\        .year-count {
        \\            text-align: right;
        \\            font-size: 0.85rem;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\            font-variant-numeric: tabular-nums;
        \\        }
        \\        .chart-legend {
        \\            display: flex;
        \\            gap: 16px;
        \\            margin-bottom: 12px;
        \\            font-size: 0.82rem;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\        }
        \\        .chart-legend span {
        \\            display: inline-flex;
        \\            align-items: center;
        \\            gap: 6px;
        \\        }
        \\        .stats-table-wrap {
        \\            overflow-x: auto;
        \\        }
        \\        .stats-table {
        \\            width: 100%;
        \\            border-collapse: collapse;
        \\            font-size: 0.92rem;
        \\        }
        \\        .stats-table th, .stats-table td {
        \\            padding: 10px 12px;
        \\            text-align: left;
        \\            border-bottom: 1px solid var(--md-sys-color-outline-variant, rgba(128,128,128,0.2));
        \\        }
        \\        .stats-table th {
        \\            color: var(--md-sys-color-on-surface-variant);
        \\            font-weight: 500;
        \\            font-size: 0.82rem;
        \\            text-transform: uppercase;
        \\            letter-spacing: 0.04em;
        \\        }
        \\        .stats-table td.num, .stats-table th.num {
        \\            text-align: right;
        \\            font-variant-numeric: tabular-nums;
        \\        }
        \\        .mini-list {
        \\            display: flex;
        \\            flex-direction: column;
        \\            gap: 10px;
        \\        }
        \\        .mini-row {
        \\            display: grid;
        \\            grid-template-columns: minmax(90px, 1fr) 1fr 72px;
        \\            align-items: center;
        \\            gap: 10px;
        \\            font-size: 0.9rem;
        \\        }
        \\        .mini-label {
        \\            overflow: hidden;
        \\            text-overflow: ellipsis;
        \\            white-space: nowrap;
        \\            color: var(--md-sys-color-on-surface);
        \\        }
        \\        .mini-track {
        \\            height: 10px;
        \\            border-radius: 5px;
        \\            background: var(--md-sys-color-surface-container-highest, rgba(128,128,128,0.16));
        \\            overflow: hidden;
        \\        }
        \\        .mini-fill {
        \\            height: 100%;
        \\            border-radius: 5px;
        \\            background: var(--md-sys-color-primary, #3858e9);
        \\        }
        \\        .mini-fill.video { background: #14b8a6; }
        \\        .mini-val {
        \\            text-align: right;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\            font-variant-numeric: tabular-nums;
        \\        }
        \\        .stats-loading, .stats-empty {
        \\            text-align: center;
        \\            padding: 36px 16px;
        \\            color: var(--md-sys-color-on-surface-variant);
        \\        }
        \\        @media (max-width: 640px) {
        \\            .admin-container { margin: 16px auto; padding: 16px; }
        \\            .year-row { grid-template-columns: 52px 1fr 86px; }
        \\        }
        \\    </style>
        \\</head>
        \\<body class="gallery-body">
        \\    <header class="md-top-app-bar">
        \\        <div class="md-top-app-bar__left">
        \\            <a href="/" class="md-header-logout-icon-btn" style="text-decoration: none;" title="Back to Gallery" aria-label="Back to Gallery">
        \\                <svg viewBox="0 0 24 24" fill="currentColor"><path d="M20 11H7.83l5.59-5.59L12 4l-8 8 8 8 1.41-1.41L7.83 13H20v-2z"/></svg>
        \\            </a>
        \\        </div>
        \\        <span class="md-top-app-bar__title">Admin</span>
        \\        <div class="md-top-app-bar__actions">
        \\            <button type="button" class="md-header-logout-icon-btn" data-action="logout" title="Logout" aria-label="Logout">
        \\                <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
        \\                    <path d="M17 7l-1.41 1.41L18.17 11H8v2h10.17l-2.58 2.58L17 17l5-5zM4 5h8V3H4c-1.1 0-2 .9-2 2v14c0 1.1.9 2 2 2h8v-2H4V5z"/>
        \\                </svg>
        \\            </button>
        \\        </div>
        \\    </header>
        \\
        \\    <main class="admin-container">
        \\        <nav class="admin-tabs" aria-label="Admin sections">
        \\            <div class="admin-tabs__links">
        \\                <a href="/users" class="admin-tab">Users &amp; Maintenance</a>
        \\                <a href="/admin/stats" class="admin-tab active" aria-current="page">Statistics</a>
        \\            </div>
        \\            <div class="stats-refresh-bar">
        \\                <span id="stats-updated">Loading...</span>
        \\                <button type="button" id="btn-refresh-stats" class="btn-outline">Refresh</button>
        \\            </div>
        \\        </nav>
        \\
        \\        <div id="stats-loading" class="stats-loading">Computing library and storage statistics...</div>
        \\
        \\        <div id="stats-content" hidden>
        \\            <section class="kpi-grid" aria-label="Library overview">
        \\                <div class="stat-card">
        \\                    <div class="kpi-label">Total Media</div>
        \\                    <div class="kpi-value" id="kpi-total">0</div>
        \\                    <div class="kpi-sub" id="kpi-media-split">0 photos · 0 videos</div>
        \\                </div>
        \\                <div class="stat-card">
        \\                    <div class="kpi-label">Storage Used</div>
        \\                    <div class="kpi-value" id="kpi-storage">0 B</div>
        \\                    <div class="kpi-sub" id="kpi-storage-sub">Originals + cache + DB</div>
        \\                </div>
        \\                <div class="stat-card">
        \\                    <div class="kpi-label">Albums</div>
        \\                    <div class="kpi-value" id="kpi-albums">0</div>
        \\                    <div class="kpi-sub">Across all users</div>
        \\                </div>
        \\                <div class="stat-card">
        \\                    <div class="kpi-label">Users</div>
        \\                    <div class="kpi-value" id="kpi-users">0</div>
        \\                    <div class="kpi-sub" id="kpi-years-span">—</div>
        \\                </div>
        \\            </section>
        \\
        \\            <section class="stat-card stats-section">
        \\                <h2>Storage Usage</h2>
        \\                <div class="stacked-bar" id="storage-bar" role="img" aria-label="Storage breakdown"></div>
        \\                <div class="legend-grid" id="storage-legend"></div>
        \\                <div class="disk-divider" id="disk-section" hidden>
        \\                    <div style="display: flex; justify-content: space-between; align-items: baseline; margin-bottom: 8px; flex-wrap: wrap; gap: 8px;">
        \\                        <strong style="font-size: 0.92rem;">Originals Filesystem Capacity</strong>
        \\                        <span id="disk-summary" style="font-size: 0.85rem; color: var(--md-sys-color-on-surface-variant);"></span>
        \\                    </div>
        \\                    <div class="stacked-bar" id="disk-bar" style="margin-bottom: 0;"></div>
        \\                </div>
        \\            </section>
        \\
        \\            <section class="stat-card stats-section">
        \\                <h2>Distribution by Year</h2>
        \\                <div class="chart-legend">
        \\                    <span><i class="legend-dot seg-originals"></i> Photos</span>
        \\                    <span><i class="legend-dot seg-cache"></i> Videos</span>
        \\                </div>
        \\                <div class="year-chart" id="year-chart"></div>
        \\            </section>
        \\
        \\            <section class="stat-card stats-section">
        \\                <h2>Per-User Breakdown</h2>
        \\                <div class="stats-table-wrap">
        \\                    <table class="stats-table">
        \\                        <thead>
        \\                            <tr>
        \\                                <th>User</th>
        \\                                <th class="num">Photos</th>
        \\                                <th class="num">Videos</th>
        \\                                <th class="num">Albums</th>
        \\                                <th class="num">Originals Size</th>
        \\                            </tr>
        \\                        </thead>
        \\                        <tbody id="users-stats-body"></tbody>
        \\                    </table>
        \\                </div>
        \\            </section>
        \\
        \\            <div class="stats-two-col">
        \\                <section class="stat-card">
        \\                    <h2>Formats</h2>
        \\                    <div class="mini-list" id="formats-list"></div>
        \\                </section>
        \\                <section class="stat-card">
        \\                    <h2>Top Cameras</h2>
        \\                    <div class="mini-list" id="cameras-list"></div>
        \\                </section>
        \\            </div>
        \\        </div>
        \\    </main>
        \\
        \\    <script src="/js/core.js" defer></script>
        \\    <script src="/js/stats.js" defer></script>
        \\</body>
        \\</html>
        \\
    );
}

pub const albums_head_start =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\    <meta charset="UTF-8">
    \\    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    \\    <title>Albums - Image Gallery</title>
    \\    <link rel="stylesheet" href="/css/styles.css">
    \\
;

pub const albums_body_top =
    \\</head>
    \\<body class="gallery-body">
    \\    <header class="md-top-app-bar" id="app-bar">
    \\        <div class="md-top-app-bar__left" id="app-bar-left">
    \\            <a href="/" class="md-header-logout-icon-btn" title="Gallery" aria-label="Gallery" style="text-decoration: none;">
    \\                <svg viewBox="0 0 24 24" fill="currentColor"><path d="M21 19V5c0-1.1-.9-2-2-2H5c-1.1 0-2 .9-2 2v14c0 1.1.9 2 2 2h14c1.1 0 2-.9 2-2zM8.5 13.5l2.5 3.01L14.5 12l4.5 6H5l3.5-4.5z"/></svg>
    \\            </a>
    \\        </div>
    \\        <span class="md-top-app-bar__title" id="app-bar-title">Albums</span>
    \\        <div class="md-top-app-bar__actions" id="app-bar-actions">
    \\
;

pub const album_detail_head_start =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\    <meta charset="UTF-8">
    \\    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    \\    <title>
;

pub const album_detail_head_end =
    \\ - Image Gallery</title>
    \\    <link rel="stylesheet" href="/css/styles.css">
    \\
;

pub const album_detail_body_top =
    \\</head>
    \\<body class="gallery-body">
    \\    <header class="md-top-app-bar" id="app-bar">
    \\        <div class="md-top-app-bar__left" id="app-bar-left">
    \\            <button type="button" id="clear-selection-btn" class="md-selection-icon-btn when-selecting" title="Clear selection" aria-label="Clear selection">
    \\                <svg viewBox="0 0 24 24"><path d="M19 6.41L17.59 5 12 10.59 6.41 5 5 6.41 10.59 12 5 17.59 6.41 19 12 13.41 17.59 19 19 17.59 13.41 12z"/></svg>
    \\            </button>
    \\            <a href="/albums" class="md-header-logout-icon-btn when-normal" title="Back to Albums" aria-label="Back to Albums" style="text-decoration: none;">
    \\                <svg viewBox="0 0 24 24" fill="currentColor"><path d="M20 11H7.83l5.59-5.59L12 4l-8 8 8 8 1.41-1.41L7.83 13H20v-2z"/></svg>
    \\            </a>
    \\        </div>
    \\        <span class="md-top-app-bar__title" id="app-bar-title">
    \\            <span id="selection-count" class="when-selecting"></span>
    \\            <span class="when-normal">
;

pub const album_detail_body_title_end =
    \\</span>
    \\        </span>
    \\        <div class="md-top-app-bar__actions" id="app-bar-actions">
    \\
;

pub const album_detail_main_start =
    \\        </div>
    \\    </header>
    \\
    \\    <main class="gallery-container">
    \\        <div class="album-info-header" style="margin-bottom: 24px;">
    \\            <h1 style="margin: 0 0 8px 0; font-size: 2rem; font-weight: 600; color: var(--md-sys-color-on-surface);">
;

pub const album_detail_desc_start =
    \\</h1>
    \\            <p style="margin: 0; color: var(--md-sys-color-on-surface-variant); font-size: 1rem;">
;

pub const album_detail_desc_end_pre =
    \\</p>
    \\        </div>
    \\        <div id="gallery-grid" data-album="
;

pub const album_detail_desc_end_post =
    \\" style="display: flex; flex-direction: column; gap: 2rem;">
    \\
;

pub const album_detail_footer =
    \\    <script src="/js/core.js" defer></script>
    \\    <script src="/js/gallery.js" defer></script>
    \\</body>
    \\</html>
    \\
;

pub const albums_main_start =
    \\    <main class="gallery-container">
    \\        <div class="gallery" id="albums-grid" style="display: flex; flex-wrap: wrap; gap: 16px;">
    \\
;

pub const albums_footer =
    \\        </div>
    \\    </main>
    \\
    \\    <button type="button" id="fab-create-album" class="md-fab" title="Create Album" aria-label="Create Album">
    \\        <svg viewBox="0 0 24 24" fill="currentColor" width="24" height="24"><path d="M19 13h-6v6h-2v-6H5v-2h6V5h2v6h6v2z"/></svg>
    \\    </button>
    \\
    \\    <!-- Create Album Modal -->
    \\    <dialog id="create-album-modal" class="md-dialog" closedby="any" aria-labelledby="create-album-title">
    \\        <h1 id="create-album-title" class="md-dialog__title">Create Album</h1>
    \\        <form id="create-album-form">
    \\            <div class="md-field">
    \\                <label for="album-name">Name</label>
    \\                <input type="text" id="album-name" name="name" class="md-input" required autofocus>
    \\            </div>
    \\            <div class="md-field">
    \\                <label for="album-desc">Description (optional)</label>
    \\                <textarea id="album-desc" name="description" rows="3" class="md-input" style="resize: vertical;"></textarea>
    \\            </div>
    \\            <div class="md-dialog__actions">
    \\                <button type="button" class="md-btn-text" data-dialog-close>Cancel</button>
    \\                <button type="submit" id="submit-create-album" class="md-btn-filled">Create</button>
    \\            </div>
    \\        </form>
    \\    </dialog>
    \\
    \\    <script src="/js/core.js" defer></script>
    \\    <script src="/js/gallery.js" defer></script>
    \\</body>
    \\</html>
    \\
;

pub const gallery_head_start =
    \\<!DOCTYPE html>
    \\<html lang="en">
    \\<head>
    \\    <meta charset="UTF-8">
    \\    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    \\    <title>Image Gallery</title>
    \\    <link rel="stylesheet" href="/css/styles.css">
    \\
;

pub const gallery_body_top =
    \\</head>
    \\<body class="gallery-body">
    \\    <header class="md-top-app-bar" id="app-bar">
    \\        <div class="md-top-app-bar__left" id="app-bar-left">
    \\            <button type="button" id="clear-selection-btn" class="md-selection-icon-btn when-selecting" title="Clear selection" aria-label="Clear selection">
    \\                <svg viewBox="0 0 24 24"><path d="M19 6.41L17.59 5 12 10.59 6.41 5 5 6.41 10.59 12 5 17.59 6.41 19 12 13.41 17.59 19 19 17.59 13.41 12z"/></svg>
    \\            </button>
    \\            <a href="/albums" class="md-header-logout-icon-btn when-normal" title="Albums" aria-label="Albums" style="text-decoration: none;">
    \\                <svg viewBox="0 0 24 24" fill="currentColor"><path d="M22 16V4c0-1.1-.9-2-2-2H8c-1.1 0-2 .9-2 2v12c0 1.1.9 2 2 2h12c1.1 0 2-.9 2-2zm-11-4l2.03 2.71L16 11l4 5H8l3-4zM2 6v14c0 1.1.9 2 2 2h14v-2H4V6H2z"/></svg>
    \\            </a>
    \\        </div>
    \\        <span class="md-top-app-bar__title" id="app-bar-title">
    \\            <span id="selection-count" class="when-selecting"></span>
    \\            <span class="when-normal">Image Gallery</span>
    \\        </span>
    \\        <div class="md-top-app-bar__actions" id="app-bar-actions">
    \\
;

pub const gallery_header_end =
    \\        </div>
    \\        <div class="scroll-progress" aria-hidden="true"></div>
    \\    </header>
    \\
;

pub const gallery_main_start =
    \\    <main class="gallery-container">
    \\        <div id="gallery-grid" style="display: flex; flex-direction: column; gap: 2rem;">
    \\
;

pub const gallery_lightbox =
    \\        </div>
    \\    </main>
    \\
    \\    <nav id="timeline-scrubber" class="timeline-scrubber" aria-label="Jump to year" hidden></nav>
    \\
    \\    <dialog id="lightbox" class="lightbox-dialog" closedby="any" aria-label="Media preview">
    \\        <div class="loader" aria-hidden="true"></div>
    \\        <button type="button" class="close-btn" data-dialog-close aria-label="Close">
    \\            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><line x1="18" y1="6" x2="6" y2="18"></line><line x1="6" y1="6" x2="18" y2="18"></line></svg>
    \\        </button>
    \\        <button type="button" id="lightbox-prev" class="lightbox-arrow left" aria-label="Previous">
    \\            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><polyline points="15 18 9 12 15 6"></polyline></svg>
    \\        </button>
    \\        <button type="button" id="lightbox-next" class="lightbox-arrow right" aria-label="Next">
    \\            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><polyline points="9 18 15 12 9 6"></polyline></svg>
    \\        </button>
    \\        <div id="lightbox-stage" class="lightbox-stage"></div>
    \\    </dialog>
    \\
;

pub const gallery_footer =
    \\    <a href="/upload" class="md-fab" title="Upload Images" aria-label="Upload Images">+</a>
    \\
    \\    <script src="/js/core.js" defer></script>
    \\    <script src="/js/gallery.js" defer></script>
    \\</body>
    \\</html>
    \\
;
