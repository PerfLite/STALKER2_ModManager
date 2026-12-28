<script lang="ts">
  import { onMount } from 'svelte';
  import { open } from '@tauri-apps/plugin-dialog';
  import { openUrl } from '@tauri-apps/plugin-opener';
  import { getCurrentWebview } from '@tauri-apps/api/webview';
  import { api } from './lib/api';
  import { formatBytes, tr, type Lang } from './lib/i18n';
  import type { AppSnapshot, ImportPreview, MergeSuggestion, ModView, ThemeName } from './lib/types';

  let snap = $state<AppSnapshot | null>(null);
  let loading = $state(false);
  let busyText = $state('');
  let toast = $state('');
  let toastTimer: ReturnType<typeof setTimeout> | null = null;

  let filter = $state<string>('all');
  let search = $state('');
  let selectedIds = $state<string[]>([]);
  let isDragging = $state(false);
  let newProfileName = $state('');

  // Context menu state
  let ctxMenu = $state<{ x: number; y: number; mod: ModView } | null>(null);
  const ctxMoveTarget = $derived(ctxMenu ? oppositePaksFolder(ctxMenu.mod) : null);

  // Import preview queue modal state
  let importQueue = $state<string[]>([]);
  let importPreview = $state<ImportPreview | null>(null);
  let chosenVariants = $state<Record<string, string>>({});

  // Editable fields for the selected mod
  let editName = $state('');
  let editCategory = $state('');
  let editVersion = $state('');
  let editUrl = $state('');
  let editDescription = $state('');
  let editNotes = $state('');
  let lastEditId = '';

  const lang = $derived<Lang>(snap?.lang ?? 'ru');
  const theme = $derived<ThemeName>(snap?.theme ?? 'rust');
  const t = (key: string) => tr(lang, key);

  $effect(() => {
    document.documentElement.dataset.theme = theme;
  });

  const filteredMods = $derived.by(() => {
    if (!snap) return [];
    const q = search.trim().toLowerCase();
    return snap.mods.filter((m) => {
      if (filter === 'on' && m.state !== 'on' && m.state !== 'partial') return false;
      if (filter === 'off' && m.state !== 'off') return false;
      if (filter === 'conflicts' && !m.isLosingConflict && !m.isWinningConflict) return false;
      if (filter.startsWith('cat:')) {
        const cat = filter.slice(4);
        if (m.resolvedCategory !== cat) return false;
      }
      if (!q) return true;
      return (
        m.name.toLowerCase().includes(q) ||
        m.resolvedCategory.toLowerCase().includes(q) ||
        m.areaSummary.toLowerCase().includes(q) ||
        m.notes.toLowerCase().includes(q) ||
        m.internalFiles.some((f) => f.toLowerCase().includes(q)) ||
        m.diskFiles.some((f) => f.rel.toLowerCase().includes(q))
      );
    });
  });

  const activeMod = $derived<ModView | null>(
    snap && selectedIds.length > 0
      ? snap.mods.find((m) => m.id === selectedIds[0]) ?? null
      : null
  );

  const visibleCategories = $derived.by(() => {
    if (!snap) return [];
    const map = new Map<string, number>();
    for (const m of snap.mods) {
      map.set(m.resolvedCategory, (map.get(m.resolvedCategory) ?? 0) + 1);
    }
    return snap.categories
      .map((cat) => ({ cat, count: map.get(cat) ?? 0 }))
      .filter((x) => x.count > 0);
  });

  $effect(() => {
    if (activeMod && activeMod.id !== lastEditId) {
      lastEditId = activeMod.id;
      editName = activeMod.name;
      editCategory = activeMod.categoryAuto ? '' : activeMod.category;
      editVersion = activeMod.version;
      editUrl = activeMod.url;
      editDescription = activeMod.description;
      editNotes = activeMod.notes;
    } else if (!activeMod) {
      lastEditId = '';
    }
  });

  function showToast(msg: string) {
    toast = msg;
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      toast = '';
    }, 3500);
  }

  async function runBusy<T>(label: string, fn: () => Promise<T>): Promise<T | undefined> {
    loading = true;
    busyText = label;
    try {
      return await fn();
    } catch (e) {
      showToast(String(e));
      return undefined;
    } finally {
      loading = false;
      busyText = '';
    }
  }

  async function loadSnapshot(rescan = false) {
    const res = await runBusy(rescan ? 'Scanning…' : 'Loading…', () => api.getSnapshot(rescan));
    if (res) {
      snap = res;
      if (selectedIds.length === 0 && res.mods.length > 0) {
        selectedIds = [res.mods[0].id];
      }
    }
  }

  async function handleChooseGame() {
    const chosen = await open({ directory: true, multiple: false });
    if (typeof chosen === 'string') {
      const res = await runBusy('Scanning…', () => api.setGamePath(chosen));
      if (res) {
        snap = res;
        selectedIds = res.mods.length > 0 ? [res.mods[0].id] : [];
      }
    }
  }

  async function handleAutoFind() {
    const found = await runBusy('Searching…', () => api.autoFindGames());
    if (!found || found.length === 0) {
      showToast(lang === 'en' ? 'Game not found automatically.' : 'Игра не найдена автоматически.');
      return;
    }
    const res = await runBusy('Scanning…', () => api.setGamePath(found[0]));
    if (res) {
      snap = res;
      selectedIds = res.mods.length > 0 ? [res.mods[0].id] : [];
      showToast(found[0]);
    }
  }

  async function handleAddMod() {
    const chosen = await open({
      multiple: true,
      filters: [{ name: 'Mods', extensions: ['zip', '7z', 'rar', 'pak', 'utoc', 'ucas', 'asi'] }],
    });
    if (!chosen) return;
    const paths = Array.isArray(chosen) ? chosen : [chosen];
    await startImportQueue(paths);
  }

  async function handleAddFolder() {
    const chosen = await open({ directory: true, multiple: false });
    if (typeof chosen === 'string') {
      await startImportQueue([chosen]);
    }
  }

  async function startImportQueue(paths: string[]) {
    if (!snap?.game) {
      showToast(t('noGameTitle'));
      return;
    }
    importQueue = [...paths];
    await openNextImportPreview();
  }

  async function openNextImportPreview() {
    if (importQueue.length === 0) {
      importPreview = null;
      return;
    }
    const nextPath = importQueue[0];
    const prev = await runBusy('Inspecting…', () => api.previewImport(nextPath));
    if (!prev) {
      importQueue = importQueue.slice(1);
      await openNextImportPreview();
      return;
    }
    if (prev.fileCount === 0) {
      showToast(`${prev.archiveName}: no mod files found`);
      importQueue = importQueue.slice(1);
      await openNextImportPreview();
      return;
    }
    const defaults: Record<string, string> = {};
    for (const v of prev.variants) {
      defaults[v.id] = v.defaultOptionId;
    }
    chosenVariants = defaults;
    importPreview = prev;
  }

  async function confirmImport(disabled: boolean) {
    if (!importPreview) return;
    const currentPath = importPreview.sourcePath;
    const variants = Object.values(chosenVariants);
    importPreview = null;
    const res = await runBusy('Installing…', () => api.importPaths([currentPath], disabled, variants));
    if (res) {
      showToast(res.message);
      await loadSnapshot(true);
      if (res.installedIds.length > 0) {
        selectedIds = [res.installedIds[0]];
      }
    }
    importQueue = importQueue.slice(1);
    await openNextImportPreview();
  }

  async function skipCurrentImport() {
    importPreview = null;
    importQueue = importQueue.slice(1);
    await openNextImportPreview();
  }

  function cancelAllImports() {
    importPreview = null;
    importQueue = [];
  }

  async function handleToggle(m: ModView, ev?: MouseEvent) {
    ev?.stopPropagation();
    const wantOn = m.state === 'off' || m.state === 'partial';
    const res = await runBusy(wantOn ? 'Enabling…' : 'Disabling…', () =>
      api.toggleMods([m.id], wantOn)
    );
    if (res) snap = res;
  }

  function handleSelect(m: ModView, ev: MouseEvent) {
    if (ev.ctrlKey || ev.metaKey) {
      if (selectedIds.includes(m.id)) {
        selectedIds = selectedIds.filter((id) => id !== m.id);
      } else {
        selectedIds = [...selectedIds, m.id];
      }
    } else {
      selectedIds = [m.id];
    }
  }

  async function handleSaveMeta() {
    if (!activeMod) return;
    const res = await runBusy('Saving…', () =>
      api.updateModMeta({
        id: activeMod.id,
        name: editName,
        category: editCategory,
        version: editVersion,
        url: editUrl,
        description: editDescription,
        notes: editNotes,
      })
    );
    if (res) {
      snap = res;
      showToast(lang === 'en' ? 'Saved' : 'Сохранено');
    }
  }

  async function handleMakeMain(id: string) {
    const res = await runBusy('Updating order…', () => api.makeModMain(id));
    if (res) {
      snap = res;
      showToast(lang === 'en' ? 'Load order updated' : 'Порядок загрузки обновлён');
    }
  }

  async function handleDeleteSelected() {
    if (selectedIds.length === 0) return;
    if (!window.confirm(t('confirmDelete'))) return;
    const res = await runBusy('Deleting…', () => api.deleteMods(selectedIds));
    if (res) {
      snap = res;
      selectedIds = res.mods.length > 0 ? [res.mods[0].id] : [];
    }
  }

  async function handleMergeSelected() {
    if (selectedIds.length < 2) return;
    const res = await runBusy('Merging…', () => api.mergeMods(selectedIds));
    if (res) {
      snap = res;
      selectedIds = [selectedIds[0]];
    }
  }

  async function handleAcceptSuggestion(sug: MergeSuggestion) {
    const res = await runBusy('Merging…', () => api.mergeMods(sug.modIds));
    if (res) {
      snap = res;
      if (sug.modIds.length > 0) selectedIds = [sug.modIds[0]];
    }
  }

  async function handleDismissSuggestion(sug: MergeSuggestion) {
    const res = await api.dismissMergeSuggestion(sug.signature);
    snap = res;
  }

  async function handleSplit(id: string) {
    const res = await runBusy('Splitting…', () => api.splitMod(id));
    if (res) snap = res;
  }

  async function handleDisableAll() {
    if (!snap) return;
    const ids = snap.mods
      .filter((m) => m.state === 'on' || m.state === 'partial')
      .map((m) => m.id);
    if (ids.length === 0) return;
    const res = await runBusy('Disabling all…', () => api.toggleMods(ids, false));
    if (res) snap = res;
  }

  async function handleBackupAll() {
    const path = await runBusy('Backing up…', () => api.backupAll());
    if (path) showToast(`Backup: ${path}`);
  }

  async function handleSaveProfile() {
    const name = newProfileName.trim();
    if (!name) return;
    const res = await runBusy('Saving profile…', () => api.saveProfile(name));
    if (res) {
      snap = res;
      newProfileName = '';
      showToast(name);
    }
  }

  async function handleApplyProfile(name: string) {
    const res = await runBusy('Applying profile…', () => api.applyProfile(name));
    if (res) {
      snap = res;
      showToast(name);
    }
  }

  async function handleDeleteProfile(name: string) {
    const res = await runBusy('Deleting profile…', () => api.deleteProfile(name));
    if (res) snap = res;
  }

  async function handleSwitchLang(next: Lang) {
    const res = await api.setLang(next);
    snap = res;
  }

  async function handleSortChange(ev: Event) {
    const val = (ev.target as HTMLSelectElement).value;
    const res = await api.setSort(val);
    snap = res;
  }

  async function handleInstallFolderChange(ev: Event) {
    const val = (ev.target as HTMLSelectElement).value;
    const res = await api.setInstallFolder(val);
    snap = res;
    showToast(`${t('installTo')} ${val}`);
  }

  async function handleThemeChange(ev: Event) {
    const val = (ev.target as HTMLSelectElement).value as ThemeName;
    const res = await api.setTheme(val);
    snap = res;
  }

  function openContextMenu(m: ModView, ev: MouseEvent) {
    ev.preventDefault();
    ev.stopPropagation();
    if (!selectedIds.includes(m.id)) {
      selectedIds = [m.id];
    }
    const menuW = 240;
    const menuH = 340;
    const x = Math.min(ev.clientX, Math.max(8, window.innerWidth - menuW - 8));
    const y = Math.min(ev.clientY, Math.max(8, window.innerHeight - menuH - 8));
    ctxMenu = { x, y, mod: m };
  }

  function closeContextMenu() {
    ctxMenu = null;
  }

  function oppositePaksFolder(m: ModView): '~mods' | '~notmods' | null {
    if (!m.hasPak) return null;
    const inNotMods = m.folders.some((f) => f.toLowerCase().includes('~notmods'));
    return inNotMods ? '~mods' : '~notmods';
  }

  async function handleMoveFolder(m: ModView, target: '~mods' | '~notmods') {
    closeContextMenu();
    const res = await runBusy('Moving…', () => api.moveModFolder(m.id, target));
    if (res) {
      snap = res;
      showToast(`${m.name} -> ${target}`);
    }
  }

  async function handleCopy(text: string) {
    closeContextMenu();
    try {
      await navigator.clipboard.writeText(text);
      showToast(t('copied'));
    } catch {
      showToast(text);
    }
  }

  async function handleCtxToggle(m: ModView) {
    closeContextMenu();
    const ids = selectedIds.length > 1 ? selectedIds : [m.id];
    const wantOn = m.state === 'off' || m.state === 'partial';
    const res = await runBusy(wantOn ? 'Enabling…' : 'Disabling…', () =>
      api.toggleMods(ids, wantOn)
    );
    if (res) snap = res;
  }

  async function handleKeydown(ev: KeyboardEvent) {
    if (ctxMenu && ev.code === 'Escape') {
      closeContextMenu();
      return;
    }
    if (importPreview) {
      if (ev.code === 'Escape') cancelAllImports();
      return;
    }
    const tag = (ev.target as HTMLElement | null)?.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') return;
    if (ev.code === 'Space' && activeMod) {
      ev.preventDefault();
      await handleToggle(activeMod);
    }
  }

  onMount(() => {
    loadSnapshot(true);

    let unlisten: (() => void) | null = null;
    getCurrentWebview()
      .onDragDropEvent((event) => {
        if (event.payload.type === 'over' || event.payload.type === 'enter') {
          isDragging = true;
        } else if (event.payload.type === 'leave') {
          isDragging = false;
        } else if (event.payload.type === 'drop') {
          isDragging = false;
          if (event.payload.paths.length > 0) {
            startImportQueue(event.payload.paths);
          }
        }
      })
      .then((fn) => {
        unlisten = fn;
      })
      .catch(() => {});

    return () => {
      unlisten?.();
    };
  });
</script>

<svelte:window onkeydown={handleKeydown} onclick={closeContextMenu} />

<div class="shell">
  <div class="hazard-strip"></div>
  <!-- Top Bar -->
  <header class="topbar">
    <div class="brand">
      <span class="brand-mark">S2</span>
      <span class="brand-title">{t('appTitle')}</span>
      {#if snap}
        <span class="brand-ver">v{snap.appVersion}</span>
      {/if}
    </div>

    <div class="top-actions">
      <select class="theme-select" value={theme} onchange={handleThemeChange} aria-label="Theme">
        <option value="rust">{t('themeRust')}</option>
        <option value="zone">{t('themeZone')}</option>
        <option value="pda">{t('themePda')}</option>
        <option value="github-dark">{t('themeGithubDark')}</option>
      </select>
      <div class="lang-switch">
        <button class={[lang === 'ru' && 'active']} onclick={() => handleSwitchLang('ru')}>RU</button>
        <button class={[lang === 'en' && 'active']} onclick={() => handleSwitchLang('en')}>EN</button>
      </div>
      <button onclick={handleAddMod} disabled={!snap?.game}>{t('addMod')}</button>
      <button onclick={handleAddFolder} disabled={!snap?.game}>{t('addFolder')}</button>
      <button onclick={() => loadSnapshot(true)} disabled={!snap?.game}>{t('refresh')}</button>
      <button onclick={handleChooseGame}>{t('chooseGame')}</button>
      <button
        class="accent play-btn"
        disabled={!snap?.game || snap?.gameRunning || snap?.game?.isGamePass}
        onclick={() => api.launchGame().catch((e) => showToast(String(e)))}
      >
        {snap?.gameRunning ? t('gameRunning') : t('play')}
      </button>
    </div>
  </header>

  {#if snap?.game && !snap.game.writable}
    <div class="warn-banner">{t('notWritable')}</div>
  {/if}

  <!-- Main 3-pane layout -->
  <div class="body">
    <!-- Sidebar -->
    <aside class="sidebar">
      <div class="side-section">
        <button class={['side-item', filter === 'all' && 'active']} onclick={() => (filter = 'all')}>
          <span>{t('filterAll')}</span>
          <span class="count">{snap?.totalCount ?? 0}</span>
        </button>
        <button class={['side-item', filter === 'on' && 'active']} onclick={() => (filter = 'on')}>
          <span>{t('filterOn')}</span>
          <span class="count ok">{snap?.enabledCount ?? 0}</span>
        </button>
        <button class={['side-item', filter === 'off' && 'active']} onclick={() => (filter = 'off')}>
          <span>{t('filterOff')}</span>
          <span class="count">{(snap?.totalCount ?? 0) - (snap?.enabledCount ?? 0)}</span>
        </button>
        <button
          class={['side-item', filter === 'conflicts' && 'active']}
          onclick={() => (filter = 'conflicts')}
        >
          <span>{t('filterConflicts')}</span>
          <span class={['count', (snap?.conflictCount ?? 0) > 0 && 'danger']}>
            {snap?.conflictCount ?? 0}
          </span>
        </button>
      </div>

      <div class="side-section scroll-cats">
        <div class="side-title">{t('categories')}</div>
        {#each visibleCategories as item (item.cat)}
          <button
            class={['side-item', 'small', filter === `cat:${item.cat}` && 'active']}
            onclick={() => (filter = `cat:${item.cat}`)}
          >
            <span class="truncate">{item.cat}</span>
            <span class="count">{item.count}</span>
          </button>
        {/each}
      </div>

      <div class="side-section">
        <div class="side-title">{t('profiles')}</div>
        <div class="profile-add">
          <input
            type="text"
            bind:value={newProfileName}
            placeholder={t('profileNamePlaceholder')}
            onkeydown={(e) => e.key === 'Enter' && handleSaveProfile()}
          />
          <button onclick={handleSaveProfile} title={t('saveProfile')}>+</button>
        </div>
        {#each snap?.profiles ?? [] as prof (prof.Name)}
          <div class="profile-row">
            <button class="side-item small" onclick={() => handleApplyProfile(prof.Name)}>
              <span class="truncate">{prof.Name}</span>
              <span class="count">{prof.On.length}</span>
            </button>
            <button
              class="icon-del"
              title={t('deleteProfile')}
              onclick={() => handleDeleteProfile(prof.Name)}
            >
              ×
            </button>
          </div>
        {/each}
      </div>

      <div class="side-footer">
        <button onclick={handleDisableAll} disabled={!snap?.game}>{t('disableAll')}</button>
        <button onclick={handleBackupAll} disabled={!snap?.game}>{t('backupAll')}</button>
        <button onclick={() => api.openDataDir().catch(() => {})}>{t('openDataDir')}</button>
      </div>
    </aside>

    <!-- Mod List -->
    <main class="list-pane">
      {#if !snap?.game}
        <div class="empty-game">
          <h2>{t('noGameTitle')}</h2>
          <p>{t('noGameHint')}</p>
          <div class="empty-actions">
            <button class="accent" onclick={handleAutoFind}>{t('autoFind')}</button>
            <button onclick={handleChooseGame}>{t('chooseGame')}</button>
          </div>
        </div>
      {:else}
        <div class="list-toolbar">
          <input
            type="text"
            class="search"
            bind:value={search}
            placeholder={t('searchPlaceholder')}
          />
          <label class="sort-box">
            <span>{t('installTo')}</span>
            <select value={snap.installFolder} onchange={handleInstallFolderChange}>
              <option value="~notmods">~notmods</option>
              <option value="~mods">~mods</option>
            </select>
          </label>
          <label class="sort-box">
            <span>{t('sortLabel')}</span>
            <select value={snap.sort} onchange={handleSortChange}>
              <option value="name">{t('sortName')}</option>
              <option value="category">{t('sortCategory')}</option>
              <option value="state">{t('sortState')}</option>
              <option value="load">{t('sortLoad')}</option>
              <option value="size">{t('sortSize')}</option>
              <option value="date">{t('sortDate')}</option>
            </select>
          </label>
          {#if selectedIds.length >= 2}
            <button onclick={handleMergeSelected}>{t('mergeSelected')} ({selectedIds.length})</button>
          {/if}
        </div>

        {#if snap.mergeSuggestions.length > 0}
          <div class="merge-banner">
            <div class="merge-info">
              <strong>{t('mergeBanner')}:</strong>
              <span>{snap.mergeSuggestions[0].modNames.join(' + ')}</span>
            </div>
            <div class="merge-actions">
              <button class="accent" onclick={() => handleAcceptSuggestion(snap!.mergeSuggestions[0])}>
                {t('mergeNow')}
              </button>
              <button onclick={() => handleDismissSuggestion(snap!.mergeSuggestions[0])}>
                {t('dismiss')}
              </button>
            </div>
          </div>
        {/if}

        <div class="mod-list" onscroll={closeContextMenu}>
          {#if filteredMods.length === 0}
            <div class="empty-list">{t('noMods')}</div>
          {:else}
            {#each filteredMods as m (m.id)}
              <div
                class={[
                  'mod-row',
                  selectedIds.includes(m.id) && 'selected',
                  m.state === 'off' && 'disabled-row',
                ]}
                role="button"
                tabindex="0"
                onclick={(e) => handleSelect(m, e)}
                oncontextmenu={(e) => openContextMenu(m, e)}
                onkeydown={(e) => e.key === 'Enter' && (selectedIds = [m.id])}
              >
                <button
                  class={['toggle', m.state === 'on' && 'on', m.state === 'partial' && 'partial']}
                  onclick={(e) => handleToggle(m, e)}
                  aria-label="toggle mod"
                >
                  <span class="knob"></span>
                </button>

                <div class="mod-main">
                  <div class="mod-title-line">
                    <span class="mod-name truncate">{m.name}</span>
                    {#if m.version}
                      <span class="mod-ver">v{m.version}</span>
                    {/if}
                    {#if m.isLosingConflict}
                      <span class="badge conflict">{t('badgeConflict')}</span>
                    {:else if m.isWinningConflict}
                      <span class="badge overrides">{t('badgeOverrides')}</span>
                    {/if}
                    {#if m.state === 'partial'}
                      <span class="badge partial">{t('badgePartial')}</span>
                    {:else if m.state === 'missing'}
                      <span class="badge conflict">{t('badgeMissing')}</span>
                    {/if}
                  </div>
                  <div class="mod-sub-line">
                    <span class="cat-tag">{m.resolvedCategory}</span>
                    {#if m.areaSummary}
                      <span class="truncate muted">{m.areaSummary}</span>
                    {/if}
                  </div>
                </div>

                <div class="mod-meta">
                  <span class="size">{formatBytes(m.size, lang)}</span>
                  {#if m.loadPos > 0}
                    <span class="load-pos">#{m.loadPos}</span>
                  {/if}
                </div>
              </div>
            {/each}
          {/if}
        </div>
      {/if}
    </main>

    <!-- Details Panel -->
    <aside class="details">
      {#if !activeMod}
        <div class="details-empty">{t('detailsEmpty')}</div>
      {:else}
        <div class="details-scroll">
          <div class="det-head">
            <h3>{activeMod.name}</h3>
            <span class="det-sub">
              {activeMod.resolvedCategory} · {formatBytes(activeMod.size, lang)}
              {#if activeMod.loadPos > 0} · #{activeMod.loadPos}{/if}
            </span>
          </div>

          {#if activeMod.statusHint === 'encrypted'}
            <div class="info-box">{t('encrypted')}</div>
          {:else if activeMod.statusHint === 'noindex'}
            <div class="info-box">{t('noindex')}</div>
          {/if}

          <div class="det-actions">
            {#if activeMod.hasPak && activeMod.conflicts.length > 0}
              <button class="accent" onclick={() => handleMakeMain(activeMod.id)}>
                {t('makeMain')}
              </button>
            {/if}
            {#if activeMod.folders.length > 0}
              <button onclick={() => api.openModFolder(activeMod.folders[0])}>
                {t('openFolder')}
              </button>
            {/if}
            {#if activeMod.canSplit}
              <button onclick={() => handleSplit(activeMod.id)}>{t('splitMod')}</button>
            {/if}
            <button class="danger" onclick={handleDeleteSelected}>{t('deleteMod')}</button>
          </div>

          {#if activeMod.conflicts.length > 0}
            <div class="det-section">
              <div class="sec-title">{t('conflictsTitle')} ({activeMod.conflicts.length})</div>
              {#each activeMod.conflicts as c (c.otherId)}
                <div class={['conflict-card', c.active && c.winner !== 'self' && 'losing']}>
                  <div class="cf-top">
                    <span class="cf-name">{c.otherName}</span>
                    <span class="cf-status">
                      {#if !c.active}
                        {t('inactive')}
                      {:else if c.winner === 'self'}
                        {t('wins')}
                      {:else if c.winner === 'other'}
                        {t('loses')}
                      {:else}
                        {t('mixed')}
                      {/if}
                    </span>
                  </div>
                  <div class="cf-count">{c.files.length} file(s)</div>
                </div>
              {/each}
            </div>
          {/if}

          {#if activeMod.areas.length > 0}
            <div class="det-section">
              <div class="sec-title">{t('changesWhat')}</div>
              <div class="chips">
                {#each activeMod.areas.slice(0, 8) as a (a.name)}
                  <span class="chip">{a.name} ({a.count})</span>
                {/each}
              </div>
            </div>
          {/if}

          <div class="det-section">
            <label class="field">
              <span>{t('fieldName')}</span>
              <input type="text" bind:value={editName} />
            </label>
            <div class="field-row">
              <label class="field">
                <span>{t('fieldCategory')}</span>
                <select bind:value={editCategory}>
                  <option value="">{t('fieldAuto')}</option>
                  {#each snap?.categories ?? [] as cat (cat)}
                    <option value={cat}>{cat}</option>
                  {/each}
                </select>
              </label>
              <label class="field small-w">
                <span>{t('fieldVersion')}</span>
                <input type="text" bind:value={editVersion} />
              </label>
            </div>
            <label class="field">
              <span>{t('fieldUrl')}</span>
              <div class="url-row">
                <input type="text" bind:value={editUrl} placeholder="https://…" />
                {#if editUrl}
                  <button onclick={() => openUrl(editUrl).catch(() => {})}>↗</button>
                {/if}
              </div>
            </label>
            <label class="field">
              <span>{t('fieldDescription')}</span>
              <textarea rows="2" bind:value={editDescription}></textarea>
            </label>
            <label class="field">
              <span>{t('fieldNotes')}</span>
              <textarea rows="2" bind:value={editNotes}></textarea>
            </label>
            <button onclick={handleSaveMeta}>{t('saveMeta')}</button>
          </div>

          <div class="det-section">
            <div class="sec-title">{t('diskFiles')} ({activeMod.diskFiles.length})</div>
            <div class="file-list">
              {#each activeMod.diskFiles as f (f.diskRel)}
                <div class={['file-item', f.disabled && 'off']}>
                  <span class="mono truncate">{f.diskRel}</span>
                  <span class="muted">{formatBytes(f.size, lang)}</span>
                </div>
              {/each}
            </div>
          </div>

          {#if activeMod.internalFiles.length > 0}
            <div class="det-section">
              <div class="sec-title">{t('internalFiles')} ({activeMod.internalFileCount})</div>
              <div class="file-list tall">
                {#each activeMod.internalFiles as path (path)}
                  <div class="file-item mono truncate">{path}</div>
                {/each}
              </div>
            </div>
          {/if}
        </div>
      {/if}
    </aside>
  </div>

  <!-- Status Bar -->
  <footer class="statusbar">
    <span>{snap?.game ? snap.game.root : t('noGameTitle')}</span>
    <div class="status-right">
      <span>{t('total')}: {snap?.totalCount ?? 0}</span>
      <span>{t('enabled')}: {snap?.enabledCount ?? 0}</span>
      <span>{t('conflicts')}: {snap?.conflictCount ?? 0}</span>
      <span>{t('size')}: {formatBytes(snap?.totalSize ?? 0, lang)}</span>
    </div>
  </footer>

  <!-- Import Preview Modal -->
  {#if importPreview}
    <div class="modal-backdrop">
      <div class="modal">
        <div class="modal-head">
          <h3>{t('importTitle')}: {importPreview.suggestedName}</h3>
          <span class="muted">
            {importPreview.archiveName} ({importPreview.fileCount} file(s))
            {#if importQueue.length > 1} · 1/{importQueue.length}{/if}
          </span>
        </div>

        <div class="modal-body">
          {#if importPreview.targetSummary.length > 0}
            <div class="modal-sec">
              <div class="sec-title">{t('importTarget')}</div>
              {#each importPreview.targetSummary as target (target)}
                <div class="mono target-line">{target}</div>
              {/each}
            </div>
          {/if}

          {#if importPreview.existingModName}
            <div class={['info-box', !importPreview.similarName && 'danger-box']}>
              {importPreview.similarName ? t('importUpdate') : t('importDiffWarn')}
              <strong> {importPreview.existingModName}</strong>
            </div>
          {/if}

          {#if importPreview.variants.length > 0}
            <div class="modal-sec">
              <div class="sec-title">{t('importVariants')}</div>
              {#each importPreview.variants as group (group.id)}
                <div class="variant-group">
                  {#each group.options as opt (opt.id)}
                    <label class="radio-row">
                      <input
                        type="radio"
                        name={group.id}
                        value={opt.id}
                        checked={chosenVariants[group.id] === opt.id}
                        onchange={() => (chosenVariants = { ...chosenVariants, [group.id]: opt.id })}
                      />
                      <span>{opt.label}</span>
                      <span class="muted">({opt.fileCount})</span>
                    </label>
                  {/each}
                </div>
              {/each}
            </div>
          {/if}

          {#if importPreview.conflicts.length > 0}
            <div class="modal-sec">
              <div class="sec-title">{t('importConflicts')}</div>
              {#each importPreview.conflicts as cf (cf.modId)}
                <div class={['conflict-card', cf.active && 'losing']}>
                  <div class="cf-top">
                    <span>{cf.modName}</span>
                    <span class="cf-count">{cf.commonFiles.length} file(s)</span>
                  </div>
                </div>
              {/each}
            </div>
          {/if}

          {#if importPreview.readme}
            <div class="modal-sec">
              <div class="sec-title">README</div>
              <pre class="readme-box">{importPreview.readme}</pre>
            </div>
          {/if}
        </div>

        <div class="modal-foot">
          <button class="accent" onclick={() => confirmImport(false)}>{t('importInstall')}</button>
          <button onclick={() => confirmImport(true)}>{t('importInstallOff')}</button>
          {#if importQueue.length > 1}
            <button onclick={skipCurrentImport}>{t('importSkip')}</button>
          {/if}
          <button class="danger" onclick={cancelAllImports}>{t('importCancel')}</button>
        </div>
      </div>
    </div>
  {/if}

  <!-- Right-Click Context Menu -->
  {#if ctxMenu}
    <div
      class="ctx-menu"
      style={`left:${ctxMenu.x}px;top:${ctxMenu.y}px;`}
      role="menu"
      tabindex="-1"
      onclick={(e) => e.stopPropagation()}
      onkeydown={(e) => e.key === 'Escape' && closeContextMenu()}
    >
      <button class="ctx-item" onclick={() => handleCtxToggle(ctxMenu!.mod)}>
        {ctxMenu.mod.state === 'off' || ctxMenu.mod.state === 'partial'
          ? t('ctxEnable')
          : t('ctxDisable')}
        {#if selectedIds.length > 1} ({selectedIds.length}){/if}
      </button>

      {#if ctxMenu.mod.folders.length > 0}
        <button
          class="ctx-item"
          onclick={() => {
            const dir = ctxMenu!.mod.folders[0];
            closeContextMenu();
            api.openModFolder(dir).catch((e) => showToast(String(e)));
          }}
        >
          {t('openFolder')}
        </button>
      {/if}

      {#if ctxMenu.mod.diskFiles.length > 0}
        <button
          class="ctx-item"
          onclick={() => {
            const rel = ctxMenu!.mod.diskFiles[0].diskRel;
            closeContextMenu();
            api.revealInExplorer(rel).catch((e) => showToast(String(e)));
          }}
        >
          {t('ctxRevealFile')}
        </button>
      {/if}

      {#if ctxMoveTarget}
        <button class="ctx-item" onclick={() => handleMoveFolder(ctxMenu!.mod, ctxMoveTarget)}>
          {t('ctxMoveTo')} {ctxMoveTarget}
        </button>
      {/if}

      {#if ctxMenu.mod.hasPak && ctxMenu.mod.conflicts.length > 0}
        <button
          class="ctx-item accent-text"
          onclick={() => {
            const id = ctxMenu!.mod.id;
            closeContextMenu();
            handleMakeMain(id);
          }}
        >
          {t('makeMain')}
        </button>
      {/if}

      <div class="ctx-sep"></div>

      {#if ctxMenu.mod.url}
        <button
          class="ctx-item"
          onclick={() => {
            const url = ctxMenu!.mod.url;
            closeContextMenu();
            openUrl(url).catch(() => {});
          }}
        >
          {t('ctxOpenPage')}
        </button>
      {/if}

      <button class="ctx-item" onclick={() => handleCopy(ctxMenu!.mod.name)}>
        {t('ctxCopyName')}
      </button>

      {#if ctxMenu.mod.diskFiles.length > 0}
        <button class="ctx-item" onclick={() => handleCopy(ctxMenu!.mod.diskFiles[0].diskRel)}>
          {t('ctxCopyPath')}
        </button>
      {/if}

      {#if selectedIds.length >= 2}
        <div class="ctx-sep"></div>
        <button
          class="ctx-item"
          onclick={() => {
            closeContextMenu();
            handleMergeSelected();
          }}
        >
          {t('mergeSelected')} ({selectedIds.length})
        </button>
      {/if}

      {#if ctxMenu.mod.canSplit}
        <div class="ctx-sep"></div>
        <button
          class="ctx-item"
          onclick={() => {
            const id = ctxMenu!.mod.id;
            closeContextMenu();
            handleSplit(id);
          }}
        >
          {t('splitMod')}
        </button>
      {/if}

      <div class="ctx-sep"></div>
      <button
        class="ctx-item danger-text"
        onclick={() => {
          closeContextMenu();
          handleDeleteSelected();
        }}
      >
        {t('deleteMod')}
      </button>
    </div>
  {/if}

  {#if isDragging}
    <div class="drop-overlay">
      <div class="drop-box">{t('dropHint')}</div>
    </div>
  {/if}

  {#if loading}
    <div class="busy-pill">{busyText}</div>
  {/if}

  {#if toast}
    <div class="toast">{toast}</div>
  {/if}
</div>

<style>
  .shell {
    display: flex;
    flex-direction: column;
    height: 100%;
    position: relative;
  }

  .hazard-strip {
    height: 3px;
    background: var(--hazard-bar);
    flex-shrink: 0;
  }

  .theme-select {
    padding: 4px 8px;
    font-size: 11px;
    border-color: var(--line-2);
  }

  .topbar {
    height: 50px;
    background: var(--top);
    border-bottom: 1px solid var(--line);
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 0 14px;
    gap: 12px;
    flex-shrink: 0;
  }

  .brand {
    display: flex;
    align-items: center;
    gap: 10px;
  }

  .brand-mark {
    width: 28px;
    height: 28px;
    border: 2px solid var(--accent);
    color: var(--accent);
    display: grid;
    place-items: center;
    font-weight: 700;
    font-size: 12px;
    letter-spacing: 0.05em;
  }

  .brand-title {
    font-weight: 600;
    font-size: 14px;
  }

  .brand-ver {
    color: var(--text-3);
    font-size: 11px;
  }

  .top-actions {
    display: flex;
    align-items: center;
    gap: 8px;
  }

  .lang-switch {
    display: flex;
  }

  .lang-switch button {
    padding: 5px 8px;
    font-size: 11px;
    border-color: var(--line);
  }

  .lang-switch button.active {
    background: var(--accent-bg);
    border-color: var(--accent-dim);
    color: var(--accent);
  }

  .play-btn {
    padding: 6px 18px;
    letter-spacing: 0.04em;
  }

  .warn-banner {
    background: var(--danger-bg);
    border-bottom: 1px solid var(--danger-line);
    color: var(--danger-text);
    padding: 6px 14px;
    font-size: 12px;
  }

  .body {
    flex: 1;
    display: flex;
    min-height: 0;
  }

  .sidebar {
    width: 220px;
    background: var(--panel);
    border-right: 1px solid var(--line);
    display: flex;
    flex-direction: column;
    flex-shrink: 0;
    min-height: 0;
  }

  .side-section {
    padding: 10px 8px;
    border-bottom: 1px solid var(--line);
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .scroll-cats {
    flex: 1;
    overflow-y: auto;
    min-height: 0;
  }

  .side-title {
    font-size: 10px;
    text-transform: uppercase;
    letter-spacing: 0.08em;
    color: var(--text-3);
    padding: 2px 8px 6px;
  }

  .side-item {
    display: flex;
    justify-content: space-between;
    align-items: center;
    gap: 6px;
    border: 1px solid transparent;
    padding: 6px 8px;
    text-align: left;
    color: var(--text-2);
    width: 100%;
  }

  .side-item.small {
    padding: 4px 8px;
    font-size: 12px;
  }

  .side-item:hover {
    background: var(--hover);
    color: var(--text);
    border-color: transparent;
  }

  .side-item.active {
    background: var(--sel);
    color: var(--accent);
    border-color: var(--line-2);
  }

  .count {
    font-size: 11px;
    color: var(--text-3);
    flex-shrink: 0;
  }

  .count.ok {
    color: var(--ok);
  }

  .count.danger {
    color: var(--danger-text);
  }

  .profile-add {
    display: flex;
    gap: 4px;
    padding: 0 2px 4px;
  }

  .profile-add input {
    flex: 1;
    min-width: 0;
    padding: 4px 6px;
    font-size: 11px;
  }

  .profile-add button {
    padding: 2px 8px;
  }

  .profile-row {
    display: flex;
    align-items: center;
    gap: 2px;
  }

  .icon-del {
    border: none;
    padding: 2px 6px;
    color: var(--text-3);
  }

  .side-footer {
    padding: 8px;
    display: flex;
    flex-direction: column;
    gap: 4px;
  }

  .side-footer button {
    width: 100%;
    font-size: 11px;
    padding: 5px 8px;
  }

  .list-pane {
    flex: 1;
    display: flex;
    flex-direction: column;
    min-width: 0;
    min-height: 0;
    background: transparent;
  }

  .list-toolbar {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 10px 12px;
    border-bottom: 1px solid var(--line);
    background: var(--panel-2);
    flex-shrink: 0;
  }

  .search {
    flex: 1;
    min-width: 0;
  }

  .sort-box {
    display: flex;
    align-items: center;
    gap: 6px;
    font-size: 12px;
    color: var(--text-2);
  }

  .merge-banner {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
    padding: 8px 12px;
    background: var(--accent-bg);
    border-bottom: 1px solid var(--accent-dim);
    font-size: 12px;
  }

  .merge-info {
    display: flex;
    gap: 6px;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .merge-actions {
    display: flex;
    gap: 6px;
    flex-shrink: 0;
  }

  .merge-actions button {
    font-size: 11px;
    padding: 4px 10px;
  }

  .mod-list {
    flex: 1;
    overflow-y: auto;
    padding: 6px;
    display: flex;
    flex-direction: column;
    gap: 3px;
  }

  .mod-row {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 8px 10px;
    border: 1px solid transparent;
    background: var(--panel);
    cursor: pointer;
    flex-shrink: 0;
  }

  .mod-row:hover {
    background: var(--hover);
  }

  .mod-row.selected {
    background: var(--sel);
    border-color: var(--accent-dim);
  }

  .mod-row.disabled-row .mod-name {
    color: var(--text-3);
  }

  .toggle {
    width: 34px;
    height: 18px;
    border-radius: 99px;
    border: 1px solid var(--line-2);
    background: var(--field);
    padding: 2px;
    display: flex;
    align-items: center;
    flex-shrink: 0;
  }

  .toggle.on {
    background: var(--ok);
    border-color: var(--ok);
    justify-content: flex-end;
  }

  .toggle.partial {
    background: var(--accent-dim);
    border-color: var(--accent);
    justify-content: center;
  }

  .knob {
    width: 12px;
    height: 12px;
    border-radius: 50%;
    background: #15140f;
  }

  .toggle:not(.on):not(.partial) .knob {
    background: var(--text-3);
  }

  .mod-main {
    flex: 1;
    min-width: 0;
    display: flex;
    flex-direction: column;
    gap: 2px;
  }

  .mod-title-line,
  .mod-sub-line {
    display: flex;
    align-items: center;
    gap: 6px;
    min-width: 0;
  }

  .mod-name {
    font-weight: 500;
  }

  .mod-ver {
    font-size: 11px;
    color: var(--text-3);
  }

  .cat-tag {
    font-size: 11px;
    color: var(--accent-dim);
    flex-shrink: 0;
  }

  .badge {
    font-size: 9px;
    font-weight: 700;
    letter-spacing: 0.05em;
    padding: 1px 5px;
    border: 1px solid;
    flex-shrink: 0;
  }

  .badge.conflict {
    color: var(--danger-text);
    border-color: var(--danger-line);
    background: var(--danger-bg);
  }

  .badge.overrides {
    color: var(--text-2);
    border-color: var(--line-2);
  }

  .badge.partial {
    color: var(--accent);
    border-color: var(--accent-dim);
    background: var(--accent-bg);
  }

  .mod-meta {
    display: flex;
    flex-direction: column;
    align-items: flex-end;
    gap: 2px;
    flex-shrink: 0;
    font-size: 11px;
    color: var(--text-2);
  }

  .load-pos {
    color: var(--text-3);
    font-family: var(--mono);
  }

  .details {
    width: 340px;
    background: var(--panel);
    border-left: 1px solid var(--line);
    display: flex;
    flex-direction: column;
    flex-shrink: 0;
    min-height: 0;
  }

  .details-empty,
  .empty-list {
    padding: 28px 18px;
    color: var(--text-3);
    text-align: center;
  }

  .details-scroll {
    flex: 1;
    overflow-y: auto;
    padding: 14px;
    display: flex;
    flex-direction: column;
    gap: 14px;
  }

  .det-head h3 {
    font-size: 15px;
    font-weight: 600;
    margin-bottom: 4px;
    word-break: break-word;
  }

  .det-sub {
    font-size: 11px;
    color: var(--text-2);
  }

  .det-actions {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
  }

  .det-actions button {
    font-size: 11px;
    padding: 5px 10px;
  }

  .det-section {
    border-top: 1px solid var(--line);
    padding-top: 10px;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }

  .sec-title {
    font-size: 10px;
    text-transform: uppercase;
    letter-spacing: 0.08em;
    color: var(--text-3);
  }

  .info-box {
    background: var(--accent-bg);
    border: 1px solid var(--accent-dim);
    color: var(--accent);
    padding: 6px 8px;
    font-size: 12px;
  }

  .info-box.danger-box {
    background: var(--danger-bg);
    border-color: var(--danger-line);
    color: var(--danger-text);
  }

  .conflict-card {
    background: var(--panel-2);
    border: 1px solid var(--line);
    padding: 6px 8px;
    font-size: 12px;
  }

  .conflict-card.losing {
    border-color: var(--danger-line);
    background: var(--danger-bg);
  }

  .cf-top {
    display: flex;
    justify-content: space-between;
    gap: 6px;
  }

  .cf-status {
    font-size: 11px;
    color: var(--text-2);
  }

  .cf-count {
    font-size: 11px;
    color: var(--text-3);
  }

  .chips {
    display: flex;
    flex-wrap: wrap;
    gap: 4px;
  }

  .chip {
    background: var(--panel-2);
    border: 1px solid var(--line);
    padding: 2px 6px;
    font-size: 11px;
    color: var(--text-2);
  }

  .field {
    display: flex;
    flex-direction: column;
    gap: 3px;
    font-size: 11px;
    color: var(--text-2);
  }

  .field-row {
    display: flex;
    gap: 6px;
  }

  .field-row .field {
    flex: 1;
  }

  .field.small-w {
    max-width: 90px;
  }

  .url-row {
    display: flex;
    gap: 4px;
  }

  .url-row input {
    flex: 1;
    min-width: 0;
  }

  .file-list {
    display: flex;
    flex-direction: column;
    gap: 3px;
    max-height: 140px;
    overflow-y: auto;
  }

  .file-list.tall {
    max-height: 200px;
  }

  .file-item {
    display: flex;
    justify-content: space-between;
    gap: 8px;
    font-size: 11px;
    color: var(--text-2);
    background: var(--field);
    padding: 4px 6px;
    flex-shrink: 0;
  }

  .file-item.off {
    color: var(--text-3);
  }

  .empty-game {
    flex: 1;
    display: flex;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    gap: 12px;
    text-align: center;
    padding: 24px;
  }

  .empty-game p {
    color: var(--text-2);
    max-width: 420px;
  }

  .empty-actions {
    display: flex;
    gap: 8px;
  }

  .statusbar {
    height: 26px;
    background: var(--top);
    border-top: 1px solid var(--line);
    padding: 0 12px;
    display: flex;
    align-items: center;
    justify-content: space-between;
    font-size: 11px;
    color: var(--text-3);
    flex-shrink: 0;
  }

  .status-right {
    display: flex;
    gap: 14px;
  }

  .modal-backdrop {
    position: fixed;
    inset: 0;
    background: rgba(8, 9, 7, 0.78);
    display: grid;
    place-items: center;
    z-index: 80;
    padding: 20px;
  }

  .modal {
    width: min(560px, 100%);
    max-height: 85vh;
    background: var(--panel);
    border: 1px solid var(--line-2);
    display: flex;
    flex-direction: column;
  }

  .modal-head {
    padding: 14px 16px;
    border-bottom: 1px solid var(--line);
    display: flex;
    flex-direction: column;
    gap: 3px;
  }

  .modal-body {
    padding: 14px 16px;
    overflow-y: auto;
    display: flex;
    flex-direction: column;
    gap: 12px;
  }

  .modal-sec {
    display: flex;
    flex-direction: column;
    gap: 6px;
  }

  .target-line {
    font-size: 11px;
    background: var(--field);
    padding: 4px 8px;
    color: var(--accent);
  }

  .variant-group {
    display: flex;
    flex-direction: column;
    gap: 6px;
  }

  .radio-row {
    display: flex;
    align-items: center;
    gap: 8px;
    background: var(--field);
    padding: 6px 8px;
    cursor: pointer;
  }

  .readme-box {
    background: var(--field);
    border: 1px solid var(--line);
    padding: 8px;
    font-family: var(--mono);
    font-size: 11px;
    white-space: pre-wrap;
    max-height: 160px;
    overflow-y: auto;
    color: var(--text-2);
  }

  .modal-foot {
    padding: 12px 16px;
    border-top: 1px solid var(--line);
    display: flex;
    gap: 8px;
    justify-content: flex-end;
  }

  .ctx-menu {
    position: fixed;
    min-width: 220px;
    background: var(--panel-2);
    border: 1px solid var(--line-2);
    box-shadow: 0 10px 28px rgba(0, 0, 0, 0.55);
    padding: 4px;
    display: flex;
    flex-direction: column;
    gap: 1px;
    z-index: 95;
  }

  .ctx-item {
    border: none;
    text-align: left;
    padding: 6px 10px;
    font-size: 12px;
    color: var(--text);
    width: 100%;
  }

  .ctx-item:hover {
    background: var(--sel);
    color: var(--accent);
  }

  .ctx-item.accent-text {
    color: var(--accent);
  }

  .ctx-item.danger-text {
    color: var(--danger-text);
  }

  .ctx-item.danger-text:hover {
    background: var(--danger-bg);
    color: var(--danger-text);
  }

  .ctx-sep {
    height: 1px;
    background: var(--line);
    margin: 3px 4px;
  }

  .drop-overlay {
    position: absolute;
    inset: 0;
    background: rgba(15, 16, 13, 0.85);
    display: grid;
    place-items: center;
    z-index: 50;
  }

  .drop-box {
    border: 2px dashed var(--accent);
    background: var(--accent-bg);
    color: var(--accent);
    padding: 36px 48px;
    font-size: 16px;
    font-weight: 600;
  }

  .busy-pill {
    position: fixed;
    bottom: 36px;
    left: 50%;
    transform: translateX(-50%);
    background: var(--accent);
    color: #15140f;
    padding: 6px 14px;
    font-size: 12px;
    font-weight: 600;
    z-index: 60;
  }

  .toast {
    position: fixed;
    bottom: 36px;
    right: 16px;
    background: var(--panel-2);
    border: 1px solid var(--accent-dim);
    color: var(--text);
    padding: 8px 14px;
    font-size: 12px;
    max-width: 360px;
    z-index: 70;
  }

  .truncate {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .muted {
    color: var(--text-3);
    font-size: 11px;
  }

  .mono {
    font-family: var(--mono);
  }
</style>
