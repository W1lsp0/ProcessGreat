(() => {
    const $ = id => document.getElementById(id);
    const filters = $('filters');

    filters?.addEventListener('click', () => {
        const panel = $('filters-panel');
        if (!panel) return;
        panel.hidden = !panel.hidden;
        filters.setAttribute('aria-expanded', String(!panel.hidden));
    });

    const status = $('dot');
    function updateState() {
        if (!status?.nextElementSibling) return;
        status.nextElementSibling.textContent = document.body.dataset.preview ? '离线演示' :
            status.classList.contains('ok') ? '服务运行中' : status.classList.contains('err') ? '服务异常' : '检查中';
    }
    if (status) {
        new MutationObserver(updateState).observe(status, { attributes: true, attributeFilter: ['class'] });
        updateState();
    }

    const focusStyle = document.createElement('style');
    focusStyle.textContent = `
        :where(button, a, input, select, textarea, [role="button"], [tabindex="0"]):focus-visible {
            outline: 3px solid var(--P) !important;
            outline-offset: 2px !important;
        }
        .esch input:focus-visible, .srch input:focus-visible, textarea.ced:focus-visible {
            box-shadow: 0 0 0 3px var(--P) !important;
        }
    `;
    document.head.appendChild(focusStyle);

    document.querySelectorAll('.tab').forEach(tab => {
        tab.setAttribute('role', 'tab');
        const sync = () => {
            const active = tab.classList.contains('active');
            tab.setAttribute('aria-pressed', String(active));
            tab.setAttribute('aria-selected', String(active));
        };
        sync();
        new MutationObserver(sync).observe(tab, { attributes: true, attributeFilter: ['class'] });
        tab.addEventListener('click', () => window.scrollTo(0, 0));
    });

    // Native buttons remain native. These are the custom controls rendered as spans/divs.
    const customControlSelector = [
        '.chip[onclick]', '.opt-card[onclick]', '.ttbtn[onclick]', '.cpre[onclick]',
        '.fslot[onclick]', '.custom-sel[onclick]', '.custom-sel-opt[onclick]',
        '.irow[onclick]'
    ].join(',');
    function enhanceInteractive(root = document) {
        const candidates = [];
        if (root.nodeType === 1 && root.matches(customControlSelector)) candidates.push(root);
        if (root.querySelectorAll) candidates.push(...root.querySelectorAll(customControlSelector));
        candidates.forEach(el => {
            if (el.closest('.mov') && !el.closest('.modal')) return;
            if (!el.hasAttribute('role')) el.setAttribute('role', 'button');
            if (!el.hasAttribute('tabindex')) el.tabIndex = 0;
        });
    }
    enhanceInteractive();
    new MutationObserver(records => records.forEach(record => {
        record.addedNodes.forEach(node => { if (node.nodeType === 1) enhanceInteractive(node); });
    })).observe(document.body, { childList: true, subtree: true });

    const dialogFocus = new WeakMap();
    const focusableSelector = [
        'button:not([disabled])', '[href]', 'input:not([disabled])', 'select:not([disabled])',
        'textarea:not([disabled])', '[tabindex]:not([tabindex="-1"])', '[contenteditable="true"]'
    ].join(',');
    function getOpenDialog() { return document.querySelector('.mov.open[role="dialog"]'); }
    function focusables(dialog) { return [...dialog.querySelectorAll(focusableSelector)].filter(el => el.offsetParent !== null); }
    function modalChanged(dialog) {
        const open = dialog.classList.contains('open');
        dialog.setAttribute('aria-hidden', String(!open));
        if (open) {
            if (!dialogFocus.has(dialog)) dialogFocus.set(dialog, document.activeElement);
            requestAnimationFrame(() => {
                const first = focusables(dialog)[0];
                (first || dialog).focus();
            });
        } else {
            const previous = dialogFocus.get(dialog);
            dialogFocus.delete(dialog);
            if (previous && previous.isConnected && typeof previous.focus === 'function') requestAnimationFrame(() => previous.focus());
        }
    }
    document.querySelectorAll('.mov[role="dialog"]').forEach(dialog => {
        dialog.setAttribute('aria-hidden', String(!dialog.classList.contains('open')));
        new MutationObserver(() => modalChanged(dialog)).observe(dialog, { attributes: true, attributeFilter: ['class'] });
    });

    function closeDialog(dialog) {
        if (!dialog) return;
        const id = dialog.id;
        const closeFns = {
            backupModal: 'closeBackupModal', batchModal: 'closeBatchModal', singleModal: 'closeSingleModal',
            customDialogModal: 'closeCustomDialog', apiRuleModal: 'closeApiRuleModal', apiSuggestModal: 'closeApiSuggestModal',
            customFreqModal: 'closeCustomModal'
        };
        const fn = window[closeFns[id]];
        if (typeof fn === 'function') fn();
        else dialog.classList.remove('open');
    }

    document.addEventListener('keydown', event => {
        const dialog = getOpenDialog();
        if (event.key === 'Escape') {
            if (dialog) { event.preventDefault(); closeDialog(dialog); }
            else if (filters?.getAttribute('aria-expanded') === 'true') { event.preventDefault(); filters.click(); }
            return;
        }
        if (dialog && event.key === 'Tab') {
            const items = focusables(dialog);
            if (!items.length) { event.preventDefault(); dialog.focus(); return; }
            const first = items[0], last = items[items.length - 1];
            if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last.focus(); }
            else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first.focus(); }
            return;
        }
        if ((event.key === 'Enter' || event.key === ' ') && event.target.matches('[role="button"], .aitem[tabindex]')) {
            event.preventDefault(); event.target.click();
        }
    });
})();
