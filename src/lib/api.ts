import { invoke } from '@tauri-apps/api/core';
import type { AppSnapshot, ImportPreview, ImportResult } from './types';

export const api = {
  getSnapshot: (rescan = false) => invoke<AppSnapshot>('get_snapshot', { rescan }),
  setGamePath: (path: string) => invoke<AppSnapshot>('set_game_path', { path }),
  autoFindGames: () => invoke<string[]>('auto_find_games'),
  toggleMods: (ids: string[], on: boolean) => invoke<AppSnapshot>('toggle_mods', { ids, on }),
  updateModMeta: (payload: {
    id: string;
    name?: string;
    description?: string;
    notes?: string;
    category?: string;
    version?: string;
    url?: string;
  }) => invoke<AppSnapshot>('update_mod_meta', payload),
  makeModMain: (id: string) => invoke<AppSnapshot>('make_mod_main', { id }),
  deleteMods: (ids: string[]) => invoke<AppSnapshot>('delete_mods', { ids }),
  mergeMods: (ids: string[]) => invoke<AppSnapshot>('merge_mods', { ids }),
  splitMod: (id: string) => invoke<AppSnapshot>('split_mod', { id }),
  saveProfile: (name: string) => invoke<AppSnapshot>('save_profile', { name }),
  applyProfile: (name: string) => invoke<AppSnapshot>('apply_profile', { name }),
  deleteProfile: (name: string) => invoke<AppSnapshot>('delete_profile', { name }),
  setLang: (lang: 'ru' | 'en') => invoke<AppSnapshot>('set_lang', { lang }),
  setSort: (sort: string) => invoke<AppSnapshot>('set_sort', { sort }),
  setInstallFolder: (folder: string) => invoke<AppSnapshot>('set_install_folder', { folder }),
  setTheme: (theme: string) => invoke<AppSnapshot>('set_theme', { theme }),
  moveModFolder: (id: string, targetFolder: string) =>
    invoke<AppSnapshot>('move_mod_folder', { id, targetFolder }),
  dismissMergeSuggestion: (signature: string) =>
    invoke<AppSnapshot>('dismiss_merge_suggestion', { signature }),
  previewImport: (path: string) => invoke<ImportPreview>('preview_import', { path }),
  importPaths: (paths: string[], disabled = false, selectedVariants: string[] = []) =>
    invoke<ImportResult>('import_paths', { paths, disabled, selectedVariants }),
  backupAll: () => invoke<string>('backup_all'),
  launchGame: () => invoke<void>('launch_game'),
  openModFolder: (relDir: string) => invoke<void>('open_mod_folder', { relDir }),
  revealInExplorer: (relPath: string) => invoke<void>('reveal_in_explorer', { relPath }),
  openDataDir: () => invoke<void>('open_data_dir'),
};
