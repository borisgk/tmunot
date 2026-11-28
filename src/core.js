(() => {
    function getCsrfToken() {
        const match = document.cookie.match(/(?:^|; )csrf_token=([^;]+)/);
        return match ? match[1] : null;
    }

    // Automatically attach X-CSRF-Token to mutating fetch requests once globally
    const originalFetch = window.fetch.bind(window);
    window.fetch = function (resource, config) {
        if (config && config.method) {
            const method = config.method.toUpperCase();
            if (method === 'POST' || method === 'PUT' || method === 'DELETE' || method === 'PATCH') {
                const token = getCsrfToken();
                if (token) {
                    if (config.headers instanceof Headers) {
                        if (!config.headers.has('X-CSRF-Token')) {
                            config.headers.set('X-CSRF-Token', token);
                        }
                    } else {
                        config = { ...config, headers: { ...(config.headers || {}), 'X-CSRF-Token': token } };
                    }
                }
            }
        }
        return originalFetch(resource, config);
    };

    let toastTimer = null;
    const supportsPopover = 'popover' in HTMLElement.prototype;
    function showToast(message) {
        let region = document.getElementById('toast-region');
        if (!region) {
            region = document.createElement('div');
            region.id = 'toast-region';
            region.className = 'toast-region';
            region.setAttribute('role', 'status');
            region.setAttribute('aria-live', 'polite');
            region.setAttribute('aria-atomic', 'true');
            if (supportsPopover) region.setAttribute('popover', 'manual');
            document.body.appendChild(region);
        }
        region.textContent = message;
        if (supportsPopover && !region.matches(':popover-open')) {
            region.showPopover();
        }
        region.classList.add('show');
        if (toastTimer) clearTimeout(toastTimer);
        toastTimer = setTimeout(() => {
            region.classList.remove('show');
            setTimeout(() => {
                if (!region.classList.contains('show') && supportsPopover && region.matches(':popover-open')) {
                    region.hidePopover();
                }
            }, 260);
        }, 3000);
    }

    // Safari fallback for <dialog closedby="any">
    function bindDialogLightDismiss(dialog) {
        if (!dialog || 'closedBy' in HTMLDialogElement.prototype) return;
        if (dialog.dataset.lightDismissBound) return;
        dialog.dataset.lightDismissBound = '1';

        const isOutside = (e) => {
            const r = dialog.getBoundingClientRect();
            return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
        };

        let pressedOutside = false;
        dialog.addEventListener('pointerdown', (e) => {
            pressedOutside = isOutside(e);
        });
        dialog.addEventListener('pointerup', (e) => {
            if (pressedOutside && isOutside(e)) {
                dialog.close();
            }
            pressedOutside = false;
        });
    }

    function initDialogs() {
        document.querySelectorAll('dialog[closedby="any"]').forEach(bindDialogLightDismiss);
    }

    let profileDialog = null;
    async function openProfileModal() {
        if (!profileDialog) {
            profileDialog = document.createElement('dialog');
            profileDialog.id = 'profile-modal';
            profileDialog.className = 'md-dialog';
            profileDialog.setAttribute('closedby', 'any');
            profileDialog.setAttribute('aria-labelledby', 'profile-title');
            profileDialog.innerHTML = `
                <h1 id="profile-title" class="md-dialog__title">My Profile</h1>
                <form id="profile-form">
                    <div class="md-field">
                        <label for="profile-username">Username</label>
                        <input type="text" id="profile-username" name="username" class="md-input" readonly autocomplete="username" tabindex="-1" style="opacity: 0.7;">
                    </div>
                    <div class="md-field">
                        <label for="profile-real-name">Real Name</label>
                        <input type="text" id="profile-real-name" name="real_name" class="md-input" autocomplete="name" autofocus>
                    </div>
                    <div class="md-field">
                        <label for="profile-password">New Password (leave blank to keep current)</label>
                        <input type="password" id="profile-password" name="password" class="md-input" autocomplete="new-password">
                    </div>
                    <div class="md-dialog__actions">
                        <button type="button" class="md-btn-text" data-dialog-close>Cancel</button>
                        <button type="submit" id="submit-profile" class="md-btn-filled">Save</button>
                    </div>
                </form>
            `;
            document.body.appendChild(profileDialog);
            bindDialogLightDismiss(profileDialog);

            const form = profileDialog.querySelector('#profile-form');
            form.addEventListener('submit', async (e) => {
                e.preventDefault();
                const submitBtn = profileDialog.querySelector('#submit-profile');
                const realName = profileDialog.querySelector('#profile-real-name').value;
                const password = profileDialog.querySelector('#profile-password').value;

                const payload = { real_name: realName };
                if (password) payload.password = password;

                submitBtn.disabled = true;
                submitBtn.textContent = 'Saving...';
                try {
                    const res = await fetch('/api/users/me', {
                        method: 'PUT',
                        headers: { 'Content-Type': 'application/json' },
                        body: JSON.stringify(payload),
                    });
                    if (res.ok) {
                        profileDialog.close();
                        showToast('Profile updated');
                    } else {
                        const text = await res.text();
                        showToast(text || 'Failed to update profile');
                    }
                } catch (err) {
                    console.error(err);
                    showToast('Error updating profile');
                } finally {
                    submitBtn.disabled = false;
                    submitBtn.textContent = 'Save';
                }
            });
        }

        const usernameInput = profileDialog.querySelector('#profile-username');
        const realNameInput = profileDialog.querySelector('#profile-real-name');
        const passwordInput = profileDialog.querySelector('#profile-password');
        passwordInput.value = '';

        try {
            const res = await fetch('/api/users/me');
            if (!res.ok) throw new Error('Failed to load profile');
            const user = await res.json();
            usernameInput.value = user.username || '';
            realNameInput.value = user.real_name || '';
            profileDialog.showModal();
        } catch (err) {
            console.error(err);
            showToast('Error loading profile');
        }
    }

    async function logout() {
        try {
            await fetch('/logout', { method: 'POST' });
        } finally {
            window.location.href = '/';
        }
    }

    // Delegated global actions (dialog close, logout, profile)
    document.addEventListener('click', (e) => {
        const closeBtn = e.target.closest('[data-dialog-close]');
        if (closeBtn) {
            const dialog = closeBtn.closest('dialog');
            if (dialog) dialog.close();
            return;
        }

        const actionEl = e.target.closest('[data-action]');
        if (!actionEl) return;
        const action = actionEl.dataset.action;
        if (action === 'logout') {
            logout();
        } else if (action === 'profile') {
            openProfileModal();
        }
    });

    // Sticky app bar elevation shadow on scroll
    const header = document.querySelector('.md-top-app-bar');
    if (header) {
        window.addEventListener('scroll', () => {
            header.classList.toggle('scrolled', window.scrollY > 0);
        }, { passive: true });
    }

    initDialogs();

    window.Tmunot = {
        getCsrfToken,
        showToast,
        bindDialogLightDismiss,
        openProfileModal,
        logout,
    };
    window.showToast = showToast;
})();
