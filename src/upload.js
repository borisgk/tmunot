(() => {
    const { getCsrfToken } = window.Tmunot;

    const dropzone = document.getElementById('dropzone');
    const fileInput = document.getElementById('file-input');
    const stagedTitle = document.getElementById('staged-title');
    const stagedCount = document.getElementById('staged-count');
    const stagedList = document.getElementById('staged-list');
    const itemTemplate = document.getElementById('staged-item-template');
    const errorEl = document.getElementById('error-message');
    const uploadBtn = document.getElementById('upload-btn');
    const uploadContainer = document.querySelector('.upload-container');
    const albumUuid = uploadContainer?.dataset.albumUuid || '';
    const returnUrl = uploadContainer?.dataset.returnUrl || '/';
    const uploadEndpoint = albumUuid ? `/upload?album=${encodeURIComponent(albumUuid)}` : '/upload';

    if (!dropzone || !fileInput || !stagedList || !itemTemplate || !uploadBtn) return;

    const DEFAULT_THUMBNAIL = 'data:image/svg+xml;utf8,<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="%233858e9"><path d="M21 19V5c0-1.1-.9-2-2-2H5c-1.1 0-2 .9-2 2v14c0 1.1.9 2 2 2h14c1.1 0 2-.9 2-2zM8.5 13.5l2.5 3.01L14.5 12l4.5 6H5l3.5-4.5z"/></svg>';

    const queuedItems = [];
    let uploading = false;
    let errorTimer = null;

    function formatBytes(bytes) {
        if (bytes === 0) return '0 Bytes';
        const k = 1024;
        const sizes = ['Bytes', 'KB', 'MB', 'GB'];
        const i = Math.floor(Math.log(bytes) / Math.log(k));
        return `${parseFloat((bytes / Math.pow(k, i)).toFixed(2))} ${sizes[i]}`;
    }

    function showError(msg, persistent = false) {
        if (!errorEl) return;
        errorEl.textContent = msg;
        errorEl.hidden = !msg;
        if (errorTimer) clearTimeout(errorTimer);
        if (msg && !persistent) {
            errorTimer = setTimeout(() => {
                errorEl.hidden = true;
                errorEl.textContent = '';
            }, 6000);
        }
    }

    function syncView() {
        const hasFiles = queuedItems.length > 0;
        dropzone.hidden = hasFiles;
        stagedTitle.hidden = !hasFiles;
        stagedList.hidden = !hasFiles;
        stagedCount.textContent = String(queuedItems.length);
        uploadBtn.disabled = !hasFiles || uploading;
    }

    function removeItem(item) {
        if (uploading) return;
        const idx = queuedItems.indexOf(item);
        if (idx === -1) return;
        queuedItems.splice(idx, 1);
        if (item.objectUrl) URL.revokeObjectURL(item.objectUrl);
        item.el.remove();
        syncView();
    }

    function handleFiles(fileList) {
        for (const file of fileList) {
            if (!file.type.startsWith('image/') && !file.type.startsWith('video/')) {
                showError('Only image and video files are allowed.');
                continue;
            }
            if (queuedItems.some((item) => item.file.name === file.name && item.file.size === file.size)) {
                continue;
            }

            const frag = itemTemplate.content.cloneNode(true);
            const el = frag.querySelector('.staged-item');
            const progressEl = el.querySelector('.staged-item-progress-overlay');
            const imgEl = el.querySelector('img');
            const nameEl = el.querySelector('.staged-item-name');
            const sizeEl = el.querySelector('.staged-item-size');
            const pctEl = el.querySelector('.staged-item-pct');
            const removeBtn = el.querySelector('.remove-btn');

            imgEl.src = DEFAULT_THUMBNAIL;
            nameEl.textContent = file.name;
            sizeEl.textContent = formatBytes(file.size);
            pctEl.textContent = '0%';

            const item = {
                file,
                el,
                progressEl,
                imgEl,
                pctEl,
                removeBtn,
                objectUrl: null,
                error: false,
            };

            removeBtn.addEventListener('click', () => removeItem(item));
            queuedItems.push(item);
            stagedList.appendChild(el);
        }
        syncView();
    }

    function startUpload() {
        if (queuedItems.length === 0 || uploading) return;
        showError('');
        uploading = true;
        uploadBtn.disabled = true;
        for (const item of queuedItems) {
            item.removeBtn.hidden = true;
        }

        const maxConcurrent = 3;
        let nextIndex = 0;
        let activeUploads = 0;
        const activeXhrs = new Set();
        let aborted = false;

        const abortBatch = (reasonMsg) => {
            if (aborted) return;
            aborted = true;
            for (const activeXhr of Array.from(activeXhrs)) {
                activeXhr.abort();
            }
            activeXhrs.clear();
            for (const qItem of queuedItems) {
                qItem.el.classList.remove('processing');
                if (qItem.objectUrl) {
                    URL.revokeObjectURL(qItem.objectUrl);
                    qItem.objectUrl = null;
                }
            }
            uploading = false;
            showError(reasonMsg, true);
        };

        const checkAllDone = () => {
            if (aborted) return;
            if (activeUploads !== 0 || nextIndex < queuedItems.length) return;
            const errCount = queuedItems.filter((item) => item.error).length;
            if (errCount > 0) {
                showError(`${errCount} file(s) failed to upload/process properly. Redirecting...`);
                setTimeout(() => { window.location.href = returnUrl; }, 4000);
            } else {
                setTimeout(() => { window.location.href = returnUrl; }, 1150);
            }
        };

        const uploadNext = () => {
            if (aborted || nextIndex >= queuedItems.length) return;
            const item = queuedItems[nextIndex++];
            activeUploads++;

            if (item.file.size <= 50 * 1024 * 1024 && item.file.type.startsWith('image/')) {
                item.objectUrl = URL.createObjectURL(item.file);
                item.imgEl.src = item.objectUrl;
            }

            const formData = new FormData();
            formData.append('images', item.file);

            const xhr = new XMLHttpRequest();
            xhr.open('POST', uploadEndpoint, true);
            const csrfToken = getCsrfToken();
            if (csrfToken) {
                xhr.setRequestHeader('X-CSRF-Token', csrfToken);
            }

            xhr.upload.addEventListener('progress', (e) => {
                if (aborted) return;
                if (e.lengthComputable && e.total > 0) {
                    const pct = Math.min(100, Math.round((e.loaded / e.total) * 100));
                    item.progressEl.style.width = `${pct}%`;
                    item.pctEl.textContent = `${pct}%`;
                }
            });

            xhr.upload.addEventListener('load', () => {
                if (aborted) return;
                item.progressEl.style.width = '100%';
                item.pctEl.textContent = '100%';
                item.el.classList.add('processing');
            });

            const finish = (failed) => {
                if (aborted) return;
                activeUploads--;
                if (item.objectUrl) {
                    URL.revokeObjectURL(item.objectUrl);
                    item.objectUrl = null;
                }
                if (failed) {
                    item.error = true;
                    item.el.classList.remove('processing');
                } else {
                    setTimeout(() => {
                        item.el.classList.remove('processing');
                        item.el.classList.add('fade-out');
                    }, 150);
                }
                checkAllDone();
                uploadNext();
            };

            xhr.addEventListener('load', () => {
                activeXhrs.delete(xhr);
                if (aborted) return;
                if (xhr.status === 401) {
                    item.error = true;
                    abortBatch('Session expired — please sign in again.');
                    setTimeout(() => { window.location.href = '/'; }, 3000);
                    return;
                }
                if (xhr.status === 403) {
                    item.error = true;
                    abortBatch('Upload rejected (CSRF/session error) — please reload and sign in again.');
                    return;
                }
                if (xhr.status < 200 || xhr.status >= 300) {
                    finish(true);
                    return;
                }
                try {
                    const resp = JSON.parse(xhr.responseText);
                    finish(!resp.uuid || !resp.ext);
                } catch {
                    finish(true);
                }
            });

            xhr.addEventListener('error', () => {
                activeXhrs.delete(xhr);
                if (aborted) return;
                finish(true);
            });

            xhr.addEventListener('abort', () => {
                activeXhrs.delete(xhr);
            });

            activeXhrs.add(xhr);
            xhr.send(formData);
        };

        const initial = Math.min(maxConcurrent, queuedItems.length);
        for (let i = 0; i < initial; i++) {
            uploadNext();
        }
    }

    dropzone.addEventListener('click', () => fileInput.click());
    dropzone.addEventListener('keydown', (e) => {
        if (e.key === 'Enter' || e.key === ' ') {
            e.preventDefault();
            fileInput.click();
        }
    });
    dropzone.addEventListener('dragenter', (e) => {
        e.preventDefault();
        dropzone.classList.add('dragover');
    });
    dropzone.addEventListener('dragover', (e) => {
        e.preventDefault();
        dropzone.classList.add('dragover');
    });
    dropzone.addEventListener('dragleave', (e) => {
        e.preventDefault();
        dropzone.classList.remove('dragover');
    });
    dropzone.addEventListener('drop', (e) => {
        e.preventDefault();
        dropzone.classList.remove('dragover');
        if (e.dataTransfer?.files) handleFiles(e.dataTransfer.files);
    });

    fileInput.addEventListener('change', () => {
        if (fileInput.files) handleFiles(fileInput.files);
        fileInput.value = '';
    });

    uploadBtn.addEventListener('click', startUpload);
    syncView();
})();
