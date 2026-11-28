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
    const scrubberEl = document.getElementById('timeline-scrubber');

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

    // --- Spatial-Time Slab Manager (Bi-Directional Hydration + LRU Dehydration) ---
    const MAX_HYDRATED_SLABS = 8;
    const MAX_CACHED_SLABS = 250;
    const FLING_DEBOUNCE_MS = 60;

    const slabCache = new Map();
    const inFlightControllers = new Map();
    const inFlightPromises = new Map();
    const pendingTimers = new Map();
    const hydratedSlabs = new Set();

    let slabObserver = null;
    let yearObserver = null;
    let activeMenuUuid = null;
    let activeMenuCard = null;
    let activePhotoUuid = null;
    let activeLightboxCard = null;

    function touchSlabCache(key, html) {
        if (!key) return;
        if (slabCache.has(key)) slabCache.delete(key);
        slabCache.set(key, html);
        while (slabCache.size > MAX_CACHED_SLABS) {
            const oldestKey = slabCache.keys().next().value;
            slabCache.delete(oldestKey);
        }
    }

    function slabIsProtected(slab) {
        if (!slab) return false;
        if (activeMenuCard && slab.contains(activeMenuCard)) return true;
        if (lightbox?.open && activeLightboxCard && slab.contains(activeLightboxCard)) return true;
        if (selected.size > 0 && slab.querySelector('.card.selected')) return true;
        return false;
    }

    function restoreSelectedInSlab(slab) {
        if (selected.size === 0) return;
        slab.querySelectorAll('.card').forEach((card) => {
            if (selected.has(card.dataset.uuid)) {
                card.classList.add('selected');
            }
        });
    }

    function getSlabBounds(slab) {
        if (!slab.classList.contains('hydrated')) {
            return slab.getBoundingClientRect();
        }
        // Hydrated slabs use display:contents so they dissolve seamlessly into .year-gallery;
        // measure bounds from their first and last child cards.
        const first = slab.firstElementChild;
        const last = slab.lastElementChild;
        if (!first || !last) return { top: 0, bottom: 0, height: 0 };
        const fr = first.getBoundingClientRect();
        const lr = last.getBoundingClientRect();
        return { top: fr.top, bottom: lr.bottom, height: Math.max(0, lr.bottom - fr.top) };
    }

    function findVisibleAnchorCard(excludeSlab) {
        if (!grid) return null;
        const vh = window.innerHeight || 900;
        for (const slab of hydratedSlabs) {
            if (slab === excludeSlab || !slab.isConnected) continue;
            const bounds = getSlabBounds(slab);
            if (bounds.bottom <= 0 || bounds.top >= vh) continue;
            for (const card of slab.children) {
                const r = card.getBoundingClientRect();
                if (r.bottom > 64 && r.top < vh) return card;
            }
        }
        return null;
    }

    function withScrollAnchorCompensation(slab, mutateFn) {
        const bounds = getSlabBounds(slab);
        const anchor = bounds.bottom < 0 ? findVisibleAnchorCard(slab) : null;
        const topBefore = anchor ? anchor.getBoundingClientRect().top : 0;

        mutateFn();

        if (anchor && anchor.isConnected) {
            const delta = anchor.getBoundingClientRect().top - topBefore;
            if (Math.abs(delta) >= 1) {
                window.scrollBy(0, delta);
            }
        }
    }

    function applySlabHtml(slab, html) {
        withScrollAnchorCompensation(slab, () => {
            slab.innerHTML = html;
            slab.classList.remove('loading');
            slab.classList.add('hydrated');
            slab.style.removeProperty('min-height');
            restoreSelectedInSlab(slab);
            hydratedSlabs.add(slab);
        });
        pruneHydratedSlabs();
    }

    function dehydrateSlab(slab) {
        if (!slab || !slab.classList.contains('hydrated') || slabIsProtected(slab)) return false;
        const key = slab.dataset.slab;
        if (key) {
            touchSlabCache(key, slab.innerHTML);
        }
        const h = Math.round(getSlabBounds(slab).height);
        withScrollAnchorCompensation(slab, () => {
            if (h > 0) {
                slab.style.minHeight = `${h}px`;
            }
            slab.replaceChildren();
            slab.classList.remove('hydrated', 'loading');
            hydratedSlabs.delete(slab);
        });
        if (slabObserver) {
            slabObserver.unobserve(slab);
            slabObserver.observe(slab);
        }
        return true;
    }

    function pruneHydratedSlabs() {
        if (hydratedSlabs.size <= MAX_HYDRATED_SLABS) return;
        const vh = window.innerHeight || 900;
        const centerY = vh * 0.5;

        const candidates = [];
        for (const slab of hydratedSlabs) {
            if (!slab.isConnected) {
                hydratedSlabs.delete(slab);
                continue;
            }
            if (slabIsProtected(slab)) continue;
            const rect = getSlabBounds(slab);
            // Never dehydrate anything close to the viewport
            if (rect.bottom > -1500 && rect.top < vh + 1500) continue;
            const dist = Math.abs((rect.top + rect.height * 0.5) - centerY);
            candidates.push({ slab, dist });
        }

        candidates.sort((a, b) => b.dist - a.dist);
        for (const { slab } of candidates) {
            if (hydratedSlabs.size <= MAX_HYDRATED_SLABS) break;
            dehydrateSlab(slab);
        }
    }

    function buildSlabUrl(slab) {
        const params = new URLSearchParams();
        if (slab.dataset.start) params.set('start', slab.dataset.start);
        if (slab.dataset.offset) params.set('offset', slab.dataset.offset);
        if (slab.dataset.count) params.set('limit', slab.dataset.count);
        if (slab.dataset.year) params.set('year', slab.dataset.year);
        if (grid?.dataset.album) params.set('album', grid.dataset.album);
        return `/api/gallery/slab?${params.toString()}`;
    }

    function hydrateSlab(slab, { priority = false } = {}) {
        if (!slab || !slab.isConnected) return Promise.resolve();
        if (slab.classList.contains('hydrated')) return Promise.resolve();

        const key = slab.dataset.slab;
        if (key && slabCache.has(key)) {
            const cached = slabCache.get(key);
            touchSlabCache(key, cached);
            applySlabHtml(slab, cached);
            return Promise.resolve();
        }

        if (inFlightPromises.has(slab)) {
            return inFlightPromises.get(slab);
        }

        const pendingTimer = pendingTimers.get(slab);
        if (pendingTimer) {
            clearTimeout(pendingTimer);
            pendingTimers.delete(slab);
        }

        const controller = new AbortController();
        inFlightControllers.set(slab, controller);
        slab.classList.add('loading');

        const promise = fetch(buildSlabUrl(slab), { signal: controller.signal })
            .then((res) => {
                if (!res.ok) throw new Error(`Slab HTTP ${res.status}`);
                return res.text();
            })
            .then((html) => {
                if (!slab.isConnected) return;
                if (key) touchSlabCache(key, html);
                applySlabHtml(slab, html);
            })
            .catch((err) => {
                if (err?.name !== 'AbortError') {
                    console.error('Failed to hydrate slab:', key, err);
                }
                slab.classList.remove('loading');
            })
            .finally(() => {
                if (inFlightControllers.get(slab) === controller) {
                    inFlightControllers.delete(slab);
                }
                if (inFlightPromises.get(slab) === promise) {
                    inFlightPromises.delete(slab);
                }
            });

        if (priority) {
            // Mark controller so IntersectionObserver leave won't abort a lightbox-critical fetch
            controller._priority = true;
        }
        inFlightPromises.set(slab, promise);
        return promise;
    }

    function cancelSlabWork(slab) {
        const timer = pendingTimers.get(slab);
        if (timer) {
            clearTimeout(timer);
            pendingTimers.delete(slab);
        }
        const controller = inFlightControllers.get(slab);
        if (controller && !controller._priority) {
            controller.abort();
            inFlightControllers.delete(slab);
            inFlightPromises.delete(slab);
            slab.classList.remove('loading');
        }
    }

    function teardownSlabEngine() {
        if (slabObserver) {
            slabObserver.disconnect();
            slabObserver = null;
        }
        if (yearObserver) {
            yearObserver.disconnect();
            yearObserver = null;
        }
        for (const timer of pendingTimers.values()) clearTimeout(timer);
        pendingTimers.clear();
        for (const controller of inFlightControllers.values()) controller.abort();
        inFlightControllers.clear();
        inFlightPromises.clear();
        hydratedSlabs.clear();
        slabCache.clear();
    }

    function updateGridWidthVar() {
        if (!grid) return;
        const w = Math.max(320, Math.round(grid.clientWidth));
        const prev = grid.style.getPropertyValue('--grid-w');
        if (prev === String(w)) return;
        grid.style.setProperty('--grid-w', String(w));
        // Release frozen pixel heights on dehydrated slabs so CSS recomputes for the new width
        grid.querySelectorAll('.slab:not(.hydrated)').forEach((slab) => {
            if (slab.style.minHeight) slab.style.removeProperty('min-height');
        });
    }

    // --- Zero-API Time Warp Scrubber Rail ---
    let scrubberTicks = [];
    let scrubberPill = null;
    let scrubberEntries = [];
    let scrubberDragging = false;
    let scrubberHideTimer = null;

    function buildTimelineScrubber() {
        if (!scrubberEl || !grid) return;
        scrubberEl.replaceChildren();
        scrubberTicks = [];
        scrubberEntries = [];

        const sections = Array.from(grid.querySelectorAll('.year-section'));
        const slabs = Array.from(grid.querySelectorAll('.slab'));
        if (slabs.length < 2 || sections.length === 0) {
            scrubberEl.hidden = true;
            return;
        }

        const totalPhotos = sections.reduce((sum, s) => sum + (parseInt(s.dataset.count || '0', 10) || 1), 0);
        if (totalPhotos === 0) {
            scrubberEl.hidden = true;
            return;
        }

        // Build cumulative slab ranges for hover/drag month lookup
        let running = 0;
        for (const slab of slabs) {
            const count = parseInt(slab.dataset.count || '0', 10) || 1;
            scrubberEntries.push({
                slab,
                year: slab.dataset.year || '',
                months: slab.dataset.months || '',
                startFrac: running / totalPhotos,
                endFrac: (running + count) / totalPhotos,
            });
            running += count;
        }

        const track = document.createElement('div');
        track.className = 'timeline-track';

        scrubberPill = document.createElement('div');
        scrubberPill.className = 'timeline-pill';
        scrubberPill.setAttribute('aria-hidden', 'true');
        scrubberEl.append(scrubberPill, track);

        let seen = 0;
        let lastPct = -10;
        for (const section of sections) {
            const year = section.dataset.year || '';
            const count = parseInt(section.dataset.count || '0', 10) || 1;
            const pct = (seen / totalPhotos) * 100;
            seen += count;

            // Avoid overlapping year labels on dense timelines while keeping the first & last
            if (pct - lastPct < 4.5 && section !== sections[sections.length - 1]) continue;
            lastPct = pct;

            const btn = document.createElement('button');
            btn.type = 'button';
            btn.className = 'timeline-tick';
            btn.dataset.year = year;
            btn.style.top = `${Math.min(96, pct)}%`;
            btn.textContent = year;
            btn.addEventListener('click', (e) => {
                e.stopPropagation();
                section.scrollIntoView({ behavior: 'smooth', block: 'start' });
            });
            track.appendChild(btn);
            scrubberTicks.push(btn);
        }

        scrubberEl.hidden = false;

        // Track active year with IntersectionObserver (zero scroll layout reads)
        yearObserver = new IntersectionObserver((entries) => {
            for (const entry of entries) {
                if (entry.isIntersecting) {
                    const y = entry.target.dataset.year;
                    scrubberTicks.forEach((t) => t.classList.toggle('active', t.dataset.year === y));
                    break;
                }
            }
        }, { rootMargin: '-15% 0px -75% 0px' });

        sections.forEach((s) => yearObserver.observe(s));
        if (scrubberTicks[0]) scrubberTicks[0].classList.add('active');
    }

    function updateScrubberAtClientY(clientY, doScroll) {
        if (!scrubberEl || !scrubberPill || scrubberEntries.length === 0) return;
        const rect = scrubberEl.getBoundingClientRect();
        if (rect.height <= 0) return;
        const frac = Math.max(0, Math.min(1, (clientY - rect.top) / rect.height));

        const entry = scrubberEntries.find((e) => frac >= e.startFrac && frac <= e.endFrac)
            || scrubberEntries[scrubberEntries.length - 1];
        const label = entry.months ? `${entry.year} · ${entry.months}` : entry.year;

        scrubberPill.textContent = label;
        scrubberPill.style.top = `${frac * rect.height}px`;
        scrubberPill.classList.add('visible');

        if (doScroll) {
            const maxScroll = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
            window.scrollTo({ top: Math.round(frac * maxScroll), behavior: 'instant' });
        }
    }

    if (scrubberEl) {
        scrubberEl.addEventListener('pointerdown', (e) => {
            if (e.target.closest('.timeline-tick')) return;
            scrubberDragging = true;
            scrubberEl.setPointerCapture(e.pointerId);
            updateScrubberAtClientY(e.clientY, true);
        });
        scrubberEl.addEventListener('pointermove', (e) => {
            if (scrubberHideTimer) {
                clearTimeout(scrubberHideTimer);
                scrubberHideTimer = null;
            }
            updateScrubberAtClientY(e.clientY, scrubberDragging);
        });
        scrubberEl.addEventListener('pointerup', (e) => {
            if (!scrubberDragging) return;
            scrubberDragging = false;
            try { scrubberEl.releasePointerCapture(e.pointerId); } catch {}
            scrubberHideTimer = setTimeout(() => scrubberPill?.classList.remove('visible'), 600);
        });
        scrubberEl.addEventListener('pointerleave', () => {
            if (!scrubberDragging) {
                scrubberPill?.classList.remove('visible');
            }
        });
    }

    function initSlabEngine() {
        if (!grid) return;
        teardownSlabEngine();
        updateGridWidthVar();

        const slabs = Array.from(grid.querySelectorAll('.slab'));
        for (const slab of slabs) {
            if (slab.classList.contains('hydrated')) {
                hydratedSlabs.add(slab);
                if (slab.dataset.slab) {
                    touchSlabCache(slab.dataset.slab, slab.innerHTML);
                }
            }
        }

        if (slabs.length > 0) {
            slabObserver = new IntersectionObserver((entries) => {
                const entering = [];
                for (const entry of entries) {
                    const slab = entry.target;
                    if (entry.isIntersecting) {
                        if (!slab.classList.contains('hydrated')) {
                            entering.push(slab);
                        }
                    } else {
                        cancelSlabWork(slab);
                    }
                }

                if (entering.length === 0) return;

                // Immediate hydration for cached slabs or normal scrolling; short debounce on rapid multi-slab flings
                const isFling = entering.length > 2 || inFlightControllers.size >= 2;
                for (const slab of entering) {
                    const key = slab.dataset.slab;
                    if ((key && slabCache.has(key)) || !isFling) {
                        hydrateSlab(slab);
                    } else {
                        if (pendingTimers.has(slab)) clearTimeout(pendingTimers.get(slab));
                        pendingTimers.set(slab, setTimeout(() => {
                            pendingTimers.delete(slab);
                            hydrateSlab(slab);
                        }, FLING_DEBOUNCE_MS));
                    }
                }
            }, { rootMargin: '1200px 0px' });

            slabs.forEach((slab) => slabObserver.observe(slab));
        }

        buildTimelineScrubber();
    }

    if (grid) {
        const ro = new ResizeObserver(updateGridWidthVar);
        ro.observe(grid);
        initSlabEngine();
    }

    // --- Card Overflow Popover Menu ---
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

    // --- Virtual-Aware Lightbox (<dialog>) ---
    let lightboxStepSeq = 0;

    function renderLightboxItem(card) {
        if (!lightboxStage || !card) return;
        const preview = card.dataset.preview;
        if (!preview) return;
        const isVideo = card.classList.contains('video-card');

        activeLightboxCard = card;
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

        prefetchAdjacentSlabs(card);
    }

    function prefetchAdjacentSlabs(card) {
        if (!grid || !card) return;
        const slab = card.closest('.slab');
        if (!slab) return;
        const cards = Array.from(slab.querySelectorAll('.card'));
        const idx = cards.indexOf(card);
        const slabs = Array.from(grid.querySelectorAll('.slab'));
        const slabIdx = slabs.indexOf(slab);
        if (slabIdx === -1 || slabs.length <= 1) return;

        if (idx >= cards.length - 3) {
            const nextSlab = slabs[(slabIdx + 1) % slabs.length];
            if (nextSlab && !nextSlab.classList.contains('hydrated')) {
                hydrateSlab(nextSlab, { priority: true });
            }
        }
        if (idx <= 2) {
            const prevSlab = slabs[(slabIdx - 1 + slabs.length) % slabs.length];
            if (prevSlab && !prevSlab.classList.contains('hydrated')) {
                hydrateSlab(prevSlab, { priority: true });
            }
        }
    }

    function openLightbox(card) {
        if (!lightbox || !card) return;
        renderLightboxItem(card);
        if (!lightbox.open) {
            lightbox.showModal();
        }
    }

    async function stepLightbox(delta) {
        if (!lightbox?.open || !activeLightboxCard || !grid) return;
        const seq = ++lightboxStepSeq;

        const currentSlab = activeLightboxCard.closest('.slab');
        if (!currentSlab) {
            const allCards = Array.from(grid.querySelectorAll('.card'));
            const idx = allCards.indexOf(activeLightboxCard);
            if (idx !== -1 && allCards.length > 0) {
                renderLightboxItem(allCards[(idx + delta + allCards.length) % allCards.length]);
            }
            return;
        }

        const slabCards = Array.from(currentSlab.querySelectorAll('.card'));
        const idx = slabCards.indexOf(activeLightboxCard);
        const targetIdx = idx + delta;

        if (targetIdx >= 0 && targetIdx < slabCards.length) {
            renderLightboxItem(slabCards[targetIdx]);
            return;
        }

        // Cross into the adjacent slab (hydrating on demand if needed)
        const slabs = Array.from(grid.querySelectorAll('.slab'));
        const slabIdx = slabs.indexOf(currentSlab);
        if (slabIdx === -1 || slabs.length === 0) return;

        for (let hop = 1; hop <= slabs.length; hop++) {
            const nextSlabIdx = (slabIdx + delta * hop + slabs.length * hop) % slabs.length;
            const nextSlab = slabs[nextSlabIdx];
            await hydrateSlab(nextSlab, { priority: true });
            if (seq !== lightboxStepSeq || !lightbox.open) return;

            const nextCards = Array.from(nextSlab.querySelectorAll('.card'));
            if (nextCards.length > 0) {
                renderLightboxItem(delta > 0 ? nextCards[0] : nextCards[nextCards.length - 1]);
                return;
            }
        }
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
            lightboxStepSeq++;
            if (lightboxStage) lightboxStage.replaceChildren();
            activeLightboxCard = null;
            pruneHydratedSlabs();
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

    // --- In-Place Slab-Aware Delete & Regenerate ---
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

            let scrubberNeedsRebuild = false;
            if (grid) {
                const touchedSlabs = new Set();
                for (const uuid of uuids) {
                    const card = grid.querySelector(`[data-uuid="${CSS.escape(uuid)}"]`);
                    if (card) {
                        const slab = card.closest('.slab');
                        const section = card.closest('.year-section');
                        const cardRatio = parseFloat(card.dataset.ratio || '1.5');
                        card.remove();

                        if (slab) {
                            const prevRatio = parseFloat(slab.style.getPropertyValue('--ratio-sum') || '0');
                            slab.style.setProperty('--ratio-sum', Math.max(0.5, prevRatio - cardRatio).toFixed(4));
                            const prevCount = parseInt(slab.dataset.count || '1', 10);
                            slab.dataset.count = String(Math.max(0, prevCount - 1));
                            touchedSlabs.add(slab);
                        }
                        if (section) {
                            const secCount = parseInt(section.dataset.count || '1', 10);
                            section.dataset.count = String(Math.max(0, secCount - 1));
                        }
                    }
                    selected.delete(uuid);
                }

                for (const slab of touchedSlabs) {
                    const remaining = slab.querySelectorAll('.card');
                    const key = slab.dataset.slab;
                    if (remaining.length === 0) {
                        const section = slab.closest('.year-section');
                        slabObserver?.unobserve(slab);
                        hydratedSlabs.delete(slab);
                        if (key) slabCache.delete(key);
                        slab.remove();
                        if (section && !section.querySelector('.slab')) {
                            yearObserver?.unobserve(section);
                            section.remove();
                            scrubberNeedsRebuild = true;
                        }
                    } else {
                        slab.dataset.start = remaining[0].dataset.uuid || slab.dataset.start;
                        if (key) touchSlabCache(key, slab.innerHTML);
                    }
                }
            }

            if (scrubberNeedsRebuild) {
                buildTimelineScrubber();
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
                const touchedSlabs = new Set();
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
                    const slab = card.closest('.slab');
                    if (slab) touchedSlabs.add(slab);
                }
                for (const slab of touchedSlabs) {
                    if (slab.dataset.slab) touchSlabCache(slab.dataset.slab, slab.innerHTML);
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

    // --- Year Filter (Partial Slab Grid Fetch + History API) ---
    async function loadYearGrid(year, pushHistory) {
        if (!grid) return;
        const isAll = !year || year === 'all';
        const partialUrl = isAll ? '/?partial=1' : `/?year=${encodeURIComponent(year)}&partial=1`;
        const displayUrl = isAll ? '/' : `/?year=${encodeURIComponent(year)}`;

        try {
            const res = await fetch(partialUrl);
            if (!res.ok) throw new Error(`HTTP ${res.status}`);
            teardownSlabEngine();
            grid.innerHTML = await res.text();
            clearSelection();
            initSlabEngine();
            window.scrollTo({ top: 0, behavior: 'instant' });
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
