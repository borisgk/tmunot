(() => {
    const { showToast } = window.Tmunot;

    const grid = document.getElementById('gallery-grid');
    const menu = document.getElementById('global-menu');
    const lightbox = document.getElementById('lightbox');
    const lightboxStage = document.getElementById('lightbox-stage');
    const metadataModal = document.getElementById('metadata-modal');
    const albumSelectModal = document.getElementById('album-select-modal');
    const changeDateModal = document.getElementById('change-date-modal');
    const createAlbumModal = document.getElementById('create-album-modal');
    const filterYear = document.getElementById('filter-year');

    const supportsPopover = 'popover' in HTMLElement.prototype;

    // --- Selection state (O(1) Set + CSS body.selection-mode) ---
    const selected = new Set();
    const selectionCountEl = document.getElementById('selection-count');

    function syncSelectionUI() {
        const count = selected.size;
        document.body.classList.toggle('selection-mode', count > 0);
        if (selectionCountEl) {
            selectionCountEl.textContent = count > 0 ? `${count} selected` : '';
        }
    }

    function toggleSelection(card) {
        const uuid = card.dataset.uuid;
        if (!uuid) return;
        if (selected.has(uuid)) {
            selected.delete(uuid);
            card.classList.remove('selected');
        } else {
            selected.add(uuid);
            card.classList.add('selected');
        }
        syncSelectionUI();
    }

    function clearSelection() {
        if (selected.size === 0) return;
        if (grid) {
            grid.querySelectorAll('.card.selected').forEach((el) => el.classList.remove('selected'));
        }
        selected.clear();
        syncSelectionUI();
    }

    document.getElementById('clear-selection-btn')?.addEventListener('click', clearSelection);

    // --- Card Overflow Popover Menu ---
    let activeMenuUuid = null;
    let activeMenuCard = null;
    let activePhotoUuid = null;

    function clearMenuHighlight() {
        if (activeMenuCard) {
            activeMenuCard.classList.remove('menu-open');
            activeMenuCard = null;
        }
    }

    function closeMenu() {
        if (!menu) return;
        if (supportsPopover) {
            if (menu.matches(':popover-open')) menu.hidePopover();
        } else {
            menu.classList.remove('active');
        }
        clearMenuHighlight();
        activeMenuUuid = null;
    }

    function openMenu(card, anchorBtn) {
        if (!menu) return;
        const uuid = card.dataset.uuid;
        if (!uuid) return;

        const isOpen = supportsPopover ? menu.matches(':popover-open') : menu.classList.contains('active');
        if (isOpen && activeMenuUuid === uuid) {
            closeMenu();
            return;
        }

        clearMenuHighlight();
        activeMenuUuid = uuid;
        activeMenuCard = card;
        card.classList.add('menu-open');

        if (supportsPopover) {
            if (!menu.matches(':popover-open')) menu.showPopover();
        } else {
            menu.classList.add('active');
        }

        // Viewport-clamped positioning anchored to the clicked button
        const rect = anchorBtn.getBoundingClientRect();
        const menuWidth = menu.offsetWidth || 180;
        const menuHeight = menu.offsetHeight || 220;
        let left = rect.right - menuWidth;
        let top = rect.bottom + 4;

        if (left + menuWidth > window.innerWidth - 12) left = window.innerWidth - menuWidth - 12;
        if (left < 12) left = 12;
        if (top + menuHeight > window.innerHeight - 12) top = rect.top - menuHeight - 4;
        if (top < 12) top = 12;

        menu.style.left = `${left}px`;
        menu.style.top = `${top}px`;
    }

    if (menu) {
        if (supportsPopover) {
            menu.addEventListener('toggle', (e) => {
                if (e.newState === 'closed') {
                    clearMenuHighlight();
                    activeMenuUuid = null;
                }
            });
        } else {
            document.addEventListener('click', (e) => {
                if (menu.classList.contains('active') && !menu.contains(e.target) && !e.target.closest('.card-overflow-btn')) {
                    closeMenu();
                }
            });
            document.addEventListener('keydown', (e) => {
                if (e.key === 'Escape' && menu.classList.contains('active')) closeMenu();
            });
        }

        menu.addEventListener('click', (e) => {
            const btn = e.target.closest('[data-menu-action]');
            if (!btn) return;
            const uuid = activeMenuUuid;
            const action = btn.dataset.menuAction;
            closeMenu();
            if (!uuid) return;

            switch (action) {
                case 'metadata':
                    openMetadataModal(uuid);
                    break;
                case 'change-date':
                    openChangeDateModal(uuid);
                    break;
                case 'download':
                    downloadPhotos([uuid]);
                    break;
                case 'add-to-album':
                    openAddToAlbumModal(uuid);
                    break;
                case 'regenerate':
                    regeneratePhotosByUuids([uuid]);
                    break;
                case 'delete':
                    if (confirm('Are you sure you want to delete this photo?')) {
                        deletePhotosByUuids([uuid]);
                    }
                    break;
            }
        });
    }

    // --- Selection Toolbar Actions ---
    document.getElementById('selection-actions')?.addEventListener('click', (e) => {
        const btn = e.target.closest('[data-selection-action]');
        if (!btn) return;
        const uuids = Array.from(selected);
        if (uuids.length === 0) return;

        switch (btn.dataset.selectionAction) {
            case 'download':
                downloadPhotos(uuids);
                break;
            case 'add-to-album':
                openAddToAlbumModal(null);
                break;
            case 'regenerate':
                regeneratePhotosByUuids(uuids);
                break;
            case 'delete': {
                const label = uuids.length === 1 ? 'this photo' : `${uuids.length} photos`;
                if (confirm(`Are you sure you want to delete ${label}?`)) {
                    deletePhotosByUuids(uuids);
                }
                break;
            }
        }
    });

    function downloadPhotos() {
        showToast('Download is not implemented yet');
    }

    // --- Lightbox (<dialog>) ---
    let lightboxCards = [];
    let lightboxIndex = -1;

    function renderLightboxItem(card) {
        if (!lightboxStage || !card) return;
        const preview = card.dataset.preview;
        if (!preview) return;
        const isVideo = card.classList.contains('video-card');

        lightboxStage.replaceChildren();
        if (isVideo) {
            const video = document.createElement('video');
            video.id = 'lightbox-video';
            video.src = preview;
            video.controls = true;
            video.autoplay = true;
            video.loop = true;
            lightboxStage.appendChild(video);
        } else {
            const img = document.createElement('img');
            img.id = 'lightbox-img';
            img.src = preview;
            img.alt = card.querySelector('p')?.textContent || 'Preview';
            lightboxStage.appendChild(img);
        }
    }

    function openLightbox(card) {
        if (!lightbox || !grid) return;
        lightboxCards = Array.from(grid.querySelectorAll('.card'));
        lightboxIndex = lightboxCards.indexOf(card);
        if (lightboxIndex === -1) return;

        renderLightboxItem(card);
        if (!lightbox.open) {
            lightbox.showModal();
        }
    }

    function stepLightbox(delta) {
        if (!lightbox?.open || lightboxCards.length === 0) return;
        lightboxIndex = (lightboxIndex + delta + lightboxCards.length) % lightboxCards.length;
        renderLightboxItem(lightboxCards[lightboxIndex]);
    }

    if (lightbox) {
        document.getElementById('lightbox-prev')?.addEventListener('click', (e) => {
            e.stopPropagation();
            stepLightbox(-1);
        });
        document.getElementById('lightbox-next')?.addEventListener('click', (e) => {
            e.stopPropagation();
            stepLightbox(1);
        });
        lightbox.addEventListener('click', (e) => {
            if (e.target === lightbox || e.target === lightboxStage) {
                lightbox.close();
            }
        });
        lightbox.addEventListener('keydown', (e) => {
            if (e.key === 'ArrowLeft') {
                e.preventDefault();
                stepLightbox(-1);
            } else if (e.key === 'ArrowRight') {
                e.preventDefault();
                stepLightbox(1);
            }
        });
        lightbox.addEventListener('close', () => {
            if (lightboxStage) lightboxStage.replaceChildren();
            lightboxCards = [];
            lightboxIndex = -1;
        });
    }

    // --- Delegated Grid Events (Click, Video Hover, Thumbnail Error Fallback) ---
    if (grid) {
        grid.addEventListener('click', (e) => {
            const overflowBtn = e.target.closest('.card-overflow-btn');
            if (overflowBtn) {
                e.stopPropagation();
                const card = overflowBtn.closest('.card');
                if (card) openMenu(card, overflowBtn);
                return;
            }

            const checkboxBtn = e.target.closest('.card-select-checkbox');
            if (checkboxBtn) {
                e.stopPropagation();
                const card = checkboxBtn.closest('.card');
                if (card) toggleSelection(card);
                return;
            }

            const card = e.target.closest('.card');
            if (!card) return;

            if (selected.size > 0) {
                toggleSelection(card);
            } else {
                openLightbox(card);
            }
        });

        // On-demand video hover preview (zero per-card DOM until hovered)
        let hoveredVideoCard = null;
        let activeHoverVideo = null;

        function clearHoverVideo() {
            if (activeHoverVideo) {
                activeHoverVideo.remove();
                activeHoverVideo = null;
            }
            hoveredVideoCard = null;
        }

        grid.addEventListener('pointerover', (e) => {
            if (e.pointerType !== 'mouse') return;
            const card = e.target.closest('.video-card');
            if (!card || card === hoveredVideoCard) return;

            clearHoverVideo();
            const hoverSrc = card.dataset.hover;
            if (!hoverSrc) return;

            hoveredVideoCard = card;
            const video = document.createElement('video');
            video.className = 'card-hover-video';
            video.src = hoverSrc;
            video.autoplay = true;
            video.loop = true;
            video.muted = true;
            video.playsInline = true;
            video.addEventListener('timeupdate', () => {
                if (video.currentTime >= 3) video.currentTime = 0;
            });
            card.prepend(video);
            activeHoverVideo = video;
        });

        grid.addEventListener('pointerout', (e) => {
            if (!hoveredVideoCard) return;
            const nextCard = e.relatedTarget?.closest?.('.video-card');
            if (nextCard !== hoveredVideoCard) {
                clearHoverVideo();
            }
        });

        // Video poster fallback if thumbnail image fails to load
        grid.addEventListener('error', (e) => {
            const img = e.target;
            if (!(img instanceof HTMLImageElement)) return;
            const card = img.closest('.video-card');
            if (!card || card.querySelector('.card-fallback-video')) return;

            img.hidden = true;
            const preview = card.dataset.preview;
            if (!preview) return;
            const video = document.createElement('video');
            video.className = 'card-fallback-video';
            video.src = `${preview}#t=0.1`;
            video.preload = 'metadata';
            video.muted = true;
            video.playsInline = true;
            card.prepend(video);
        }, true);
    }

    // --- Metadata Modal (<dialog>) ---
    function formatMetadataLabel(key) {
        return key
            .replace(/_/g, ' ')
            .replace(/([a-z0-9])([A-Z])/g, '$1 $2')
            .replace(/([A-Z])([A-Z][a-z])/g, '$1 $2')
            .replace(/^./, (c) => c.toUpperCase())
            .trim();
    }

    async function openMetadataModal(uuid) {
        if (!metadataModal) return;
        activePhotoUuid = uuid;

        const titleEl = document.getElementById('metadata-title');
        const mediaEl = document.getElementById('metadata-media');
        const listEl = document.getElementById('metadata-list');
        const card = grid?.querySelector(`[data-uuid="${CSS.escape(uuid)}"]`);

        if (titleEl) {
            titleEl.textContent = card?.querySelector('p')?.textContent || 'Photo Metadata';
        }

        if (mediaEl) {
            mediaEl.replaceChildren();
            if (card) {
                const isVideo = card.classList.contains('video-card');
                if (isVideo && card.dataset.hover) {
                    const video = document.createElement('video');
                    video.src = card.dataset.hover;
                    video.controls = true;
                    video.autoplay = true;
                    video.loop = true;
                    video.muted = true;
                    mediaEl.appendChild(video);
                } else if (card.dataset.preview) {
                    const img = document.createElement('img');
                    img.src = card.dataset.preview;
                    img.alt = titleEl?.textContent || 'Preview';
                    mediaEl.appendChild(img);
                }
            }
        }

        if (listEl) {
            listEl.replaceChildren();
            const loading = document.createElement('div');
            loading.className = 'metadata-status';
            loading.textContent = 'Loading metadata...';
            listEl.appendChild(loading);
        }

        metadataModal.showModal();

        try {
            const res = await fetch(`/api/photos/${encodeURIComponent(uuid)}/metadata`);
            if (!res.ok) {
                renderMetadataError(listEl, 'Metadata not found');
                return;
            }
            const data = await res.json();
            renderMetadataTable(listEl, data);
        } catch (err) {
            console.error(err);
            renderMetadataError(listEl, 'Failed to load metadata');
        }
    }

    function renderMetadataError(container, msg) {
        if (!container) return;
        container.replaceChildren();
        const errEl = document.createElement('div');
        errEl.className = 'metadata-error';
        errEl.textContent = msg;
        container.appendChild(errEl);
    }

    function renderMetadataTable(container, data) {
        if (!container) return;
        container.replaceChildren();

        const entries = Object.entries(data || {}).filter(
            ([k, v]) => k !== 'uuid' && v !== null && v !== undefined && v !== ''
        );

        if (entries.length === 0) {
            const empty = document.createElement('div');
            empty.className = 'metadata-status';
            empty.textContent = 'No metadata available';
            container.appendChild(empty);
            return;
        }

        const table = document.createElement('table');
        table.className = 'metadata-table';
        const tbody = document.createElement('tbody');

        for (const [key, value] of entries) {
            const tr = document.createElement('tr');
            const th = document.createElement('th');
            th.scope = 'row';
            th.textContent = formatMetadataLabel(key);
            const td = document.createElement('td');
            td.textContent = String(value);
            tr.append(th, td);
            tbody.appendChild(tr);
        }

        table.appendChild(tbody);
        container.appendChild(table);
    }

    metadataModal?.addEventListener('close', () => {
        document.getElementById('metadata-media')?.replaceChildren();
        activePhotoUuid = null;
    });

    // --- Change Date Modal (<dialog>) ---
    async function openChangeDateModal(uuid) {
        if (!changeDateModal) return;
        activePhotoUuid = uuid;
        const input = document.getElementById('change-date-input');
        if (input) input.value = '';
        changeDateModal.showModal();

        try {
            const res = await fetch(`/api/photos/${encodeURIComponent(uuid)}/date`);
            if (res.ok) {
                const data = await res.json();
                if (data?.date && input) {
                    input.value = data.date.trim().replace(' ', 'T');
                }
            }
        } catch (err) {
            console.error('Error fetching photo date:', err);
        }
    }

    document.getElementById('change-date-form')?.addEventListener('submit', async (e) => {
        e.preventDefault();
        const input = document.getElementById('change-date-input');
        const saveBtn = document.getElementById('submit-change-date');
        if (!input || !activePhotoUuid) return;

        if (!input.value) {
            showToast('Please select a date and time.');
            return;
        }

        if (saveBtn) {
            saveBtn.disabled = true;
            saveBtn.textContent = 'Saving...';
        }

        try {
            const res = await fetch(`/api/photos/${encodeURIComponent(activePhotoUuid)}/date`, {
                method: 'PUT',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ date: input.value }),
            });
            if (res.ok) {
                changeDateModal.close();
                showToast('Photo date updated');
                if (filterYear) {
                    await loadYearGrid(filterYear.value, false);
                } else {
                    window.location.reload();
                }
            } else {
                const text = await res.text();
                showToast(`Failed to update date: ${text || res.status}`);
            }
        } catch (err) {
            console.error(err);
            showToast('Error updating photo date');
        } finally {
            if (saveBtn) {
                saveBtn.disabled = false;
                saveBtn.textContent = 'Save';
            }
        }
    });

    changeDateModal?.addEventListener('close', () => {
        activePhotoUuid = null;
    });

    // --- Add to Album Modal (<dialog>) ---
    async function openAddToAlbumModal(singleUuid) {
        if (!albumSelectModal) return;
        activePhotoUuid = singleUuid;
        const container = document.getElementById('album-list-container');
        if (container) container.textContent = 'Loading...';
        albumSelectModal.showModal();

        try {
            const res = await fetch('/api/albums');
            if (!res.ok) throw new Error('Failed to load albums');
            const albums = await res.json();
            if (!container) return;
            container.replaceChildren();

            if (!Array.isArray(albums) || albums.length === 0) {
                const p = document.createElement('p');
                p.className = 'album-list-empty';
                p.textContent = 'No albums created yet.';
                container.appendChild(p);
                return;
            }

            for (const album of albums) {
                const label = document.createElement('label');
                label.className = 'album-radio-option';

                const radio = document.createElement('input');
                radio.type = 'radio';
                radio.name = 'selected-album';
                radio.value = album.uuid;

                const info = document.createElement('div');
                info.className = 'album-radio-info';

                const nameEl = document.createElement('span');
                nameEl.className = 'album-radio-name';
                nameEl.textContent = album.name;

                const countEl = document.createElement('span');
                countEl.className = 'album-radio-count';
                countEl.textContent = `${album.photo_count} ${album.photo_count === 1 ? 'photo' : 'photos'}`;

                info.append(nameEl, countEl);
                label.append(radio, info);
                container.appendChild(label);
            }
        } catch (err) {
            console.error(err);
            if (container) container.textContent = 'Failed to load albums.';
        }
    }

    document.getElementById('submit-add-to-album')?.addEventListener('click', async () => {
        const checked = document.querySelector('input[name="selected-album"]:checked');
        if (!checked) {
            showToast('Please select an album.');
            return;
        }
        const photos = activePhotoUuid ? [activePhotoUuid] : Array.from(selected);
        if (photos.length === 0) return;

        const btn = document.getElementById('submit-add-to-album');
        btn.disabled = true;
        btn.textContent = 'Adding...';
        try {
            const res = await fetch(`/api/albums/${encodeURIComponent(checked.value)}/photos`, {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ photos }),
            });
            if (res.ok) {
                albumSelectModal.close();
                clearSelection();
                showToast('Photos added to album');
            } else {
                showToast('Failed to add photos to album');
            }
        } catch (err) {
            console.error(err);
            showToast('Error adding photos to album');
        } finally {
            btn.disabled = false;
            btn.textContent = 'Add';
        }
    });

    albumSelectModal?.addEventListener('close', () => {
        activePhotoUuid = null;
    });

    // --- Create Album Modal (/albums page) ---
    document.getElementById('fab-create-album')?.addEventListener('click', () => {
        createAlbumModal?.showModal();
    });

    document.getElementById('create-album-form')?.addEventListener('submit', async (e) => {
        e.preventDefault();
        const form = e.currentTarget;
        const btn = document.getElementById('submit-create-album');
        const name = form.elements.name.value.trim();
        const description = form.elements.description.value.trim();
        if (!name) return;

        if (btn) {
            btn.disabled = true;
            btn.textContent = 'Creating...';
        }
        try {
            const res = await fetch('/api/albums', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ name, description }),
            });
            if (res.ok) {
                createAlbumModal.close();
                window.location.reload();
            } else {
                const text = await res.text();
                showToast(`Failed to create album: ${text || res.status}`);
            }
        } catch (err) {
            console.error(err);
            showToast('Error creating album');
        } finally {
            if (btn) {
                btn.disabled = false;
                btn.textContent = 'Create';
            }
        }
    });

    createAlbumModal?.addEventListener('close', () => {
        document.getElementById('create-album-form')?.reset();
    });

    // --- In-Place Delete & Regenerate ---
    async function deletePhotosByUuids(uuids) {
        try {
            const body = `uuids=${encodeURIComponent(uuids.join(','))}`;
            const res = await fetch('/delete-batch', {
                method: 'POST',
                headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
                body,
            });
            if (!res.ok) {
                const text = await res.text();
                showToast(`Failed to delete: ${text || res.status}`);
                return;
            }

            if (grid) {
                for (const uuid of uuids) {
                    const card = grid.querySelector(`[data-uuid="${CSS.escape(uuid)}"]`);
                    if (card) {
                        const section = card.closest('.year-section');
                        card.remove();
                        if (section && !section.querySelector('.card')) {
                            section.remove();
                        }
                    }
                    selected.delete(uuid);
                }
            }
            syncSelectionUI();
            showToast(uuids.length === 1 ? 'Photo deleted' : `Deleted ${uuids.length} photos`);
        } catch (err) {
            console.error(err);
            showToast('Error deleting photo(s)');
        }
    }

    function setVersionQuery(url, version) {
        if (!url) return url;
        return `${url.split('?')[0]}?v=${version}`;
    }

    async function regeneratePhotosByUuids(uuids) {
        showToast(uuids.length === 1 ? 'Regenerating preview & thumbnail...' : `Regenerating ${uuids.length} items...`);
        try {
            const res = await fetch('/api/photos/regenerate', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ uuids }),
            });
            if (!res.ok) {
                const text = await res.text();
                showToast(`Failed to regenerate: ${text || res.status}`);
                return;
            }
            const data = await res.json();
            const ts = data.version || Date.now();
            if (grid) {
                for (const uuid of uuids) {
                    const card = grid.querySelector(`[data-uuid="${CSS.escape(uuid)}"]`);
                    if (!card) continue;
                    if (card.dataset.preview) {
                        card.dataset.preview = setVersionQuery(card.dataset.preview, ts);
                    }
                    if (card.dataset.hover) {
                        card.dataset.hover = setVersionQuery(card.dataset.hover, ts);
                    }
                    const img = card.querySelector('img');
                    if (img && img.src) {
                        img.hidden = false;
                        img.src = setVersionQuery(img.src, ts);
                        card.querySelector('.card-fallback-video')?.remove();
                    }
                }
            }
            clearSelection();
            const msg = data.failed > 0
                ? `Regenerated ${data.regenerated} (${data.failed} failed)`
                : `Regenerated ${data.regenerated} preview${data.regenerated === 1 ? '' : 's'} & thumbnail${data.regenerated === 1 ? '' : 's'}`;
            showToast(msg);
        } catch (err) {
            console.error(err);
            showToast('Error regenerating previews');
        }
    }

    // --- Year Filter (Partial Grid Fetch + History API) ---
    async function loadYearGrid(year, pushHistory) {
        if (!grid) return;
        const isAll = !year || year === 'all';
        const partialUrl = isAll ? '/?partial=1' : `/?year=${encodeURIComponent(year)}&partial=1`;
        const displayUrl = isAll ? '/' : `/?year=${encodeURIComponent(year)}`;

        try {
            const res = await fetch(partialUrl);
            if (!res.ok) throw new Error(`HTTP ${res.status}`);
            grid.innerHTML = await res.text();
            clearSelection();
            if (pushHistory) {
                window.history.pushState({ year: isAll ? 'all' : year }, '', displayUrl);
            }
        } catch (err) {
            console.error('Failed to filter gallery:', err);
            window.location.href = displayUrl;
        }
    }

    if (filterYear) {
        filterYear.addEventListener('change', () => {
            loadYearGrid(filterYear.value, true);
        });
        window.addEventListener('popstate', () => {
            const year = new URLSearchParams(window.location.search).get('year') || 'all';
            filterYear.value = year;
            loadYearGrid(year, false);
        });
    }
})();
