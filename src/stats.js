(() => {
    const { showToast } = window.Tmunot;

    const loadingEl = document.getElementById('stats-loading');
    const contentEl = document.getElementById('stats-content');
    const updatedEl = document.getElementById('stats-updated');
    const refreshBtn = document.getElementById('btn-refresh-stats');

    const kpiTotal = document.getElementById('kpi-total');
    const kpiMediaSplit = document.getElementById('kpi-media-split');
    const kpiStorage = document.getElementById('kpi-storage');
    const kpiStorageSub = document.getElementById('kpi-storage-sub');
    const kpiAlbums = document.getElementById('kpi-albums');
    const kpiUsers = document.getElementById('kpi-users');
    const kpiYearsSpan = document.getElementById('kpi-years-span');

    const storageBar = document.getElementById('storage-bar');
    const storageLegend = document.getElementById('storage-legend');
    const diskSection = document.getElementById('disk-section');
    const diskSummary = document.getElementById('disk-summary');
    const diskBar = document.getElementById('disk-bar');
    const yearChart = document.getElementById('year-chart');
    const usersBody = document.getElementById('users-stats-body');
    const formatsList = document.getElementById('formats-list');
    const camerasList = document.getElementById('cameras-list');

    const numFmt = new Intl.NumberFormat();

    function formatBytes(bytes) {
        if (!bytes || bytes <= 0) return '0 B';
        const units = ['B', 'KB', 'MB', 'GB', 'TB'];
        const i = Math.min(units.length - 1, Math.floor(Math.log(bytes) / Math.log(1024)));
        const val = bytes / Math.pow(1024, i);
        return `${val >= 100 || i === 0 ? val.toFixed(0) : val >= 10 ? val.toFixed(1) : val.toFixed(2)} ${units[i]}`;
    }

    function renderStorage(storage) {
        storageBar.replaceChildren();
        storageLegend.replaceChildren();

        const segments = [
            { label: 'Originals', bytes: storage.originals_bytes, files: storage.originals_files, cls: 'seg-originals' },
            { label: 'Derivatives Cache', bytes: storage.cache_bytes, files: storage.cache_files, cls: 'seg-cache' },
            { label: 'Database', bytes: storage.db_bytes, files: storage.db_files, cls: 'seg-db' },
            { label: 'Avatars & Tmp', bytes: storage.other_bytes, files: storage.other_files, cls: 'seg-other' },
        ];

        const total = storage.total_bytes || 1;
        for (const seg of segments) {
            if (seg.bytes > 0) {
                const el = document.createElement('div');
                el.className = seg.cls;
                el.style.width = `${Math.max(0.5, (seg.bytes / total) * 100)}%`;
                el.title = `${seg.label}: ${formatBytes(seg.bytes)}`;
                storageBar.appendChild(el);
            }

            const item = document.createElement('div');
            item.className = 'legend-item';

            const dot = document.createElement('span');
            dot.className = `legend-dot ${seg.cls}`;

            const textWrap = document.createElement('div');
            const nameEl = document.createElement('div');
            nameEl.className = 'legend-name';
            nameEl.textContent = `${seg.label} (${numFmt.format(seg.files)} files)`;

            const valEl = document.createElement('div');
            valEl.className = 'legend-val';
            const pct = storage.total_bytes > 0 ? ((seg.bytes / storage.total_bytes) * 100).toFixed(1) : '0.0';
            valEl.textContent = `${formatBytes(seg.bytes)} · ${pct}%`;

            textWrap.append(nameEl, valEl);
            item.append(dot, textWrap);
            storageLegend.appendChild(item);
        }

        if (storage.disk && storage.disk.total_bytes > 0) {
            diskSection.hidden = false;
            const usedPct = (storage.disk.used_bytes / storage.disk.total_bytes) * 100;
            const freePct = 100 - usedPct;
            diskSummary.textContent = `${formatBytes(storage.disk.used_bytes)} used of ${formatBytes(storage.disk.total_bytes)} (${formatBytes(storage.disk.free_bytes)} / ${freePct.toFixed(1)}% free)`;
            diskBar.replaceChildren();
            const fill = document.createElement('div');
            fill.className = 'seg-disk-used';
            fill.style.width = `${Math.min(100, Math.max(0.5, usedPct))}%`;
            diskBar.appendChild(fill);
        } else {
            diskSection.hidden = true;
        }
    }

    function renderYears(byYear) {
        yearChart.replaceChildren();
        if (!byYear || byYear.length === 0) {
            const empty = document.createElement('div');
            empty.className = 'stats-empty';
            empty.textContent = 'No media uploaded yet.';
            yearChart.appendChild(empty);
            return;
        }

        const maxCount = Math.max(1, ...byYear.map((y) => y.total));
        for (const y of byYear) {
            const isUnknown = y.year === 'Unknown';
            const row = document.createElement(isUnknown ? 'div' : 'a');
            row.className = 'year-row';
            if (!isUnknown) {
                row.href = `/?year=${encodeURIComponent(y.year)}`;
                row.title = `View ${y.year} in gallery (${numFmt.format(y.photos)} photos, ${numFmt.format(y.videos)} videos)`;
            }

            const label = document.createElement('span');
            label.className = 'year-label';
            label.textContent = y.year;

            const track = document.createElement('div');
            track.className = 'year-track';

            if (y.photos > 0) {
                const pBar = document.createElement('div');
                pBar.className = 'year-bar-photo';
                pBar.style.width = `${(y.photos / maxCount) * 100}%`;
                track.appendChild(pBar);
            }
            if (y.videos > 0) {
                const vBar = document.createElement('div');
                vBar.className = 'year-bar-video';
                vBar.style.width = `${(y.videos / maxCount) * 100}%`;
                track.appendChild(vBar);
            }

            const countEl = document.createElement('span');
            countEl.className = 'year-count';
            countEl.textContent = y.videos > 0
                ? `${numFmt.format(y.total)} (${numFmt.format(y.videos)}v)`
                : numFmt.format(y.total);

            row.append(label, track, countEl);
            yearChart.appendChild(row);
        }
    }

    function renderUsers(byUser) {
        usersBody.replaceChildren();
        for (const u of byUser || []) {
            const tr = document.createElement('tr');

            const nameTd = document.createElement('td');
            const display = u.real_name ? `${u.real_name} (${u.username})` : u.username;
            nameTd.textContent = display;

            const photosTd = document.createElement('td');
            photosTd.className = 'num';
            photosTd.textContent = numFmt.format(u.photos);

            const videosTd = document.createElement('td');
            videosTd.className = 'num';
            videosTd.textContent = numFmt.format(u.videos);

            const albumsTd = document.createElement('td');
            albumsTd.className = 'num';
            albumsTd.textContent = numFmt.format(u.albums);

            const sizeTd = document.createElement('td');
            sizeTd.className = 'num';
            sizeTd.textContent = formatBytes(u.originals_bytes);

            tr.append(nameTd, photosTd, videosTd, albumsTd, sizeTd);
            usersBody.appendChild(tr);
        }
    }

    function renderMiniList(container, items, getLabel, getCount, isVideoFn, emptyText) {
        container.replaceChildren();
        if (!items || items.length === 0) {
            const empty = document.createElement('div');
            empty.className = 'stats-empty';
            empty.style.padding = '16px 0';
            empty.textContent = emptyText;
            container.appendChild(empty);
            return;
        }
        const maxVal = Math.max(1, ...items.map(getCount));
        for (const item of items) {
            const row = document.createElement('div');
            row.className = 'mini-row';

            const label = document.createElement('div');
            label.className = 'mini-label';
            const labelText = getLabel(item);
            label.textContent = labelText;
            label.title = labelText;

            const track = document.createElement('div');
            track.className = 'mini-track';

            const fill = document.createElement('div');
            fill.className = isVideoFn && isVideoFn(item) ? 'mini-fill video' : 'mini-fill';
            fill.style.width = `${Math.max(2, (getCount(item) / maxVal) * 100)}%`;
            track.appendChild(fill);

            const val = document.createElement('div');
            val.className = 'mini-val';
            val.textContent = numFmt.format(getCount(item));

            row.append(label, track, val);
            container.appendChild(row);
        }
    }

    async function loadStats(forceRefresh = false) {
        if (refreshBtn) refreshBtn.disabled = true;
        if (updatedEl) updatedEl.textContent = forceRefresh ? 'Refreshing...' : 'Loading...';
        try {
            const url = forceRefresh ? '/api/admin/stats?refresh=1' : '/api/admin/stats';
            const res = await fetch(url);
            if (!res.ok) throw new Error(`HTTP ${res.status}`);
            const data = await res.json();

            kpiTotal.textContent = numFmt.format(data.total_items);
            kpiMediaSplit.textContent = `${numFmt.format(data.total_photos)} photos · ${numFmt.format(data.total_videos)} videos`;
            kpiStorage.textContent = formatBytes(data.storage.total_bytes);
            kpiStorageSub.textContent = `${formatBytes(data.storage.originals_bytes)} originals · ${formatBytes(data.storage.cache_bytes)} cache`;
            kpiAlbums.textContent = numFmt.format(data.total_albums);
            kpiUsers.textContent = numFmt.format(data.total_users);

            const knownYears = (data.by_year || []).map((y) => y.year).filter((y) => y !== 'Unknown');
            if (knownYears.length >= 2) {
                kpiYearsSpan.textContent = `${knownYears[knownYears.length - 1]} – ${knownYears[0]} (${knownYears.length} yrs)`;
            } else if (knownYears.length === 1) {
                kpiYearsSpan.textContent = `Year ${knownYears[0]}`;
            } else {
                kpiYearsSpan.textContent = 'No dated media';
            }

            renderStorage(data.storage);
            renderYears(data.by_year);
            renderUsers(data.by_user);
            renderMiniList(
                formatsList,
                data.by_extension,
                (x) => `.${x.ext}`,
                (x) => x.count,
                (x) => x.is_video,
                'No files yet.',
            );
            renderMiniList(
                camerasList,
                data.top_cameras,
                (x) => x.model,
                (x) => x.count,
                null,
                'No EXIF camera models recorded.',
            );

            const dt = new Date(data.generated_at * 1000);
            updatedEl.textContent = `Updated ${dt.toLocaleTimeString()}`;
            loadingEl.hidden = true;
            contentEl.hidden = false;
        } catch (err) {
            console.error(err);
            loadingEl.textContent = 'Failed to load statistics.';
            showToast('Failed to load statistics');
        } finally {
            if (refreshBtn) refreshBtn.disabled = false;
        }
    }

    refreshBtn?.addEventListener('click', () => loadStats(true));
    loadStats(false);
})();
