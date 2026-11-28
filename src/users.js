(() => {
    const { showToast } = window.Tmunot;

    const addModal = document.getElementById('add-user-modal');
    const addForm = document.getElementById('add-user-form');
    const fab = document.getElementById('fab-add-user');
    const usernameInput = document.getElementById('new-username');
    const passwordInput = document.getElementById('new-password');
    const realNameInput = document.getElementById('new-real-name');
    const newIsAdminInput = document.getElementById('new-is-admin');

    const editModal = document.getElementById('edit-user-modal');
    const editForm = document.getElementById('edit-user-form');
    const editUsernameInput = document.getElementById('edit-username');
    const editRealNameInput = document.getElementById('edit-real-name');
    const editPasswordInput = document.getElementById('edit-password');
    const editIsAdminInput = document.getElementById('edit-is-admin');

    const usersGrid = document.getElementById('users-grid');

    const EDIT_ICON = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24" fill="currentColor"><path d="M3 17.25V21h3.75L17.81 9.94l-3.75-3.75L3 17.25zM20.71 7.04c.39-.39.39-1.02 0-1.41l-2.34-2.34a.995.995 0 0 0-1.41 0l-1.83 1.83 3.75 3.75 1.83-1.83z"/></svg>';
    const DELETE_ICON = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24" height="24" fill="currentColor"><path d="M15 4V3H9v1H4v2h1v13c0 1.1.9 2 2 2h10c1.1 0 2-.9 2-2V6h1V4h-5zm2 15H7V6h10v13zM9 8h2v9H9zm4 0h2v9h-2z"/></svg>';

    fab?.addEventListener('click', () => addModal?.showModal());
    addModal?.addEventListener('close', () => addForm?.reset());
    editModal?.addEventListener('close', () => editForm?.reset());

    function openEditModal(user) {
        editUsernameInput.value = user.username;
        editRealNameInput.value = user.real_name || '';
        editPasswordInput.value = '';
        editIsAdminInput.checked = Boolean(user.is_admin);
        editModal?.showModal();
    }

    const usersByUsername = new Map();

    async function loadUsers() {
        try {
            const res = await fetch('/api/admin/users');
            if (!res.ok) throw new Error('Failed to load users');
            const users = await res.json();

            usersByUsername.clear();
            usersGrid.replaceChildren();

            for (const u of users) {
                usersByUsername.set(u.username, u);
                const realName = u.real_name || u.username;

                const card = document.createElement('div');
                card.className = 'user-card';
                card.dataset.username = u.username;

                const avatar = document.createElement('div');
                avatar.className = 'user-avatar';
                avatar.textContent = realName.charAt(0).toUpperCase();

                const info = document.createElement('div');
                info.className = 'user-info';

                const nameEl = document.createElement('div');
                nameEl.className = 'user-name';
                nameEl.title = realName;
                nameEl.textContent = realName;
                if (u.is_admin) {
                    const badge = document.createElement('span');
                    badge.className = 'user-admin-badge';
                    badge.textContent = 'Admin';
                    nameEl.appendChild(badge);
                }

                const subtitleEl = document.createElement('div');
                subtitleEl.className = 'user-subtitle';
                subtitleEl.title = u.username;
                subtitleEl.textContent = u.username;

                info.append(nameEl, subtitleEl);

                const actions = document.createElement('div');
                actions.style.display = 'flex';
                actions.style.gap = '8px';

                const editBtn = document.createElement('button');
                editBtn.type = 'button';
                editBtn.className = 'user-action-btn';
                editBtn.title = 'Edit User';
                editBtn.setAttribute('aria-label', `Edit ${u.username}`);
                editBtn.dataset.userAction = 'edit';
                editBtn.innerHTML = EDIT_ICON;

                const deleteBtn = document.createElement('button');
                deleteBtn.type = 'button';
                deleteBtn.className = 'user-action-btn user-delete-btn';
                deleteBtn.title = 'Delete User';
                deleteBtn.setAttribute('aria-label', `Delete ${u.username}`);
                deleteBtn.dataset.userAction = 'delete';
                deleteBtn.innerHTML = DELETE_ICON;

                actions.append(editBtn, deleteBtn);
                card.append(avatar, info, actions);
                usersGrid.appendChild(card);
            }
        } catch (err) {
            console.error(err);
            showToast('Error loading users');
        }
    }

    usersGrid?.addEventListener('click', async (e) => {
        const btn = e.target.closest('[data-user-action]');
        if (!btn) return;
        const card = btn.closest('.user-card');
        const username = card?.dataset.username;
        if (!username) return;

        if (btn.dataset.userAction === 'edit') {
            const user = usersByUsername.get(username);
            if (user) openEditModal(user);
        } else if (btn.dataset.userAction === 'delete') {
            if (!confirm(`Are you sure you want to delete user '${username}'?`)) return;
            try {
                const res = await fetch('/api/admin/users/' + encodeURIComponent(username), { method: 'DELETE' });
                if (!res.ok) {
                    const errText = await res.text();
                    throw new Error(errText || 'Delete failed');
                }
                showToast('User deleted');
                loadUsers();
            } catch (err) {
                console.error(err);
                showToast('Error deleting user: ' + err.message);
            }
        }
    });

    addForm?.addEventListener('submit', async (e) => {
        e.preventDefault();
        try {
            const res = await fetch('/api/admin/users', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({
                    username: usernameInput.value,
                    password: passwordInput.value,
                    real_name: realNameInput.value,
                    is_admin: newIsAdminInput.checked,
                }),
            });
            if (!res.ok) {
                throw new Error(res.status === 409 ? 'User already exists' : 'Add user failed');
            }
            showToast('User added successfully');
            addModal.close();
            loadUsers();
        } catch (err) {
            console.error(err);
            showToast(err.message || 'Error adding user');
        }
    });

    editForm?.addEventListener('submit', async (e) => {
        e.preventDefault();
        const username = editUsernameInput.value;
        try {
            const payload = { is_admin: editIsAdminInput.checked };
            const rn = editRealNameInput.value.trim();
            const pwd = editPasswordInput.value;
            if (rn) payload.real_name = rn;
            if (pwd) payload.password = pwd;

            const res = await fetch('/api/admin/users/' + encodeURIComponent(username), {
                method: 'PUT',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify(payload),
            });
            if (!res.ok) throw new Error('Edit user failed');
            showToast('User updated successfully');
            editModal.close();
            loadUsers();
        } catch (err) {
            console.error(err);
            showToast('Error updating user');
        }
    });

    // --- System Maintenance ---
    document.getElementById('btn-refresh-metadata')?.addEventListener('click', async (e) => {
        const btn = e.currentTarget;
        btn.disabled = true;
        try {
            const res = await fetch('/api/admin/refresh-metadata', { method: 'POST' });
            showToast(res.ok ? 'Metadata refresh started in background.' : 'Failed to start metadata refresh.');
        } catch (err) {
            console.error(err);
            showToast('Error starting metadata refresh.');
        } finally {
            btn.disabled = false;
        }
    });

    let regenPollTimer = null;
    const btnRegenAll = document.getElementById('btn-regen-all');
    const btnRegenMissing = document.getElementById('btn-regen-missing');

    function setRegenButtonsDisabled(disabled) {
        if (btnRegenAll) btnRegenAll.disabled = disabled;
        if (btnRegenMissing) btnRegenMissing.disabled = disabled;
    }

    async function pollRegenerateStatus(announceDone = false) {
        const statusEl = document.getElementById('regen-status');
        try {
            const res = await fetch('/api/admin/regenerate-thumbnails/status');
            if (!res.ok) return;
            const st = await res.json();
            if (st.running) {
                setRegenButtonsDisabled(true);
                if (statusEl) {
                    statusEl.style.display = 'block';
                    const totalText = st.total > 0 ? `${st.completed} / ${st.total}` : 'scanning library...';
                    statusEl.textContent = `Regenerating: ${totalText} (skipped: ${st.skipped}, failed: ${st.failed})`;
                }
                if (!regenPollTimer) {
                    regenPollTimer = setInterval(() => pollRegenerateStatus(true), 1500);
                }
            } else {
                setRegenButtonsDisabled(false);
                if (regenPollTimer) {
                    clearInterval(regenPollTimer);
                    regenPollTimer = null;
                }
                if (st.total > 0 && statusEl) {
                    statusEl.style.display = 'block';
                    const rebuilt = Math.max(0, st.completed - st.skipped - st.failed);
                    statusEl.textContent = `Last run complete: ${rebuilt} regenerated, ${st.skipped} skipped, ${st.failed} failed (out of ${st.total}).`;
                    if (announceDone) {
                        showToast(`Regeneration finished (${rebuilt} rebuilt, ${st.failed} failed)`);
                    }
                }
            }
        } catch (err) {
            console.error('Failed to poll regeneration status:', err);
        }
    }

    async function startRegenerateThumbnails(missingOnly) {
        const promptMsg = missingOnly
            ? 'Generate any missing previews and thumbnails across all users?'
            : 'Regenerate ALL previews and thumbnails across all users? This will run in the background.';
        if (!confirm(promptMsg)) return;

        setRegenButtonsDisabled(true);
        try {
            const url = missingOnly
                ? '/api/admin/regenerate-thumbnails?missing_only=1'
                : '/api/admin/regenerate-thumbnails';
            const res = await fetch(url, { method: 'POST' });
            if (res.status === 409) {
                showToast('Regeneration is already running.');
                pollRegenerateStatus(true);
                return;
            }
            if (!res.ok) {
                setRegenButtonsDisabled(false);
                showToast('Failed to start regeneration.');
                return;
            }
            showToast('Preview & thumbnail regeneration started.');
            pollRegenerateStatus(true);
        } catch (err) {
            console.error(err);
            setRegenButtonsDisabled(false);
            showToast('Error starting regeneration.');
        }
    }

    btnRegenMissing?.addEventListener('click', () => startRegenerateThumbnails(true));
    btnRegenAll?.addEventListener('click', () => startRegenerateThumbnails(false));

    let migratePollTimer = null;
    const btnMigrate = document.getElementById('btn-migrate-storage');

    async function pollMigrateStatus(announceDone = false) {
        const statusEl = document.getElementById('migrate-status');
        try {
            const res = await fetch('/api/admin/migrate-storage/status');
            if (!res.ok) return;
            const st = await res.json();
            if (st.running) {
                if (btnMigrate) btnMigrate.disabled = true;
                if (statusEl) {
                    statusEl.style.display = 'block';
                    const totalText = st.total > 0 ? `${st.completed} / ${st.total}` : 'scanning library...';
                    statusEl.textContent = `Migrating: ${totalText} (migrated: ${st.migrated}, skipped: ${st.skipped}, failed: ${st.failed})`;
                }
                if (!migratePollTimer) {
                    migratePollTimer = setInterval(() => pollMigrateStatus(true), 1000);
                }
            } else {
                if (btnMigrate) btnMigrate.disabled = false;
                if (migratePollTimer) {
                    clearInterval(migratePollTimer);
                    migratePollTimer = null;
                }
                if (st.total > 0 && statusEl) {
                    statusEl.style.display = 'block';
                    statusEl.textContent = `Last migration: ${st.migrated} migrated, ${st.skipped} already up-to-date, ${st.failed} failed (out of ${st.total}).`;
                    if (announceDone) {
                        showToast(`Storage migration finished (${st.migrated} migrated, ${st.failed} failed)`);
                    }
                }
            }
        } catch (err) {
            console.error('Failed to poll migration status:', err);
        }
    }

    btnMigrate?.addEventListener('click', async () => {
        if (!confirm('Migrate legacy originals to human-readable filenames and move derivatives into the sharded cache? This is idempotent and safe to re-run.')) return;
        btnMigrate.disabled = true;
        try {
            const res = await fetch('/api/admin/migrate-storage', { method: 'POST' });
            if (res.status === 409) {
                showToast('Storage migration is already running.');
                pollMigrateStatus(true);
                return;
            }
            if (!res.ok) {
                btnMigrate.disabled = false;
                showToast('Failed to start storage migration.');
                return;
            }
            showToast('Storage layout migration started.');
            pollMigrateStatus(true);
        } catch (err) {
            console.error(err);
            btnMigrate.disabled = false;
            showToast('Error starting storage migration.');
        }
    });

    loadUsers();
    pollRegenerateStatus(false);
    pollMigrateStatus(false);
})();
