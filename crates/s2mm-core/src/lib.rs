pub mod classify;
pub mod conflicts;
pub mod db;
pub mod error;
pub mod game;
pub mod importer;
pub mod models;
pub mod ops;
pub mod pak;
pub mod scanner;
#[cfg(test)]
mod tests;

use crate::classify::{area_summary, category_from_areas, category_from_name, clean_mod_name, CATEGORIES};
use crate::conflicts::{build_asset_keys, build_conflict_pairs};
use crate::db::{default_data_dir, get_unit_contents, load_db, save_db, temp_root};
use crate::error::{Result, S2mmError};
use crate::game::{find_game_installs, is_game_running, launch_game, new_game_layout, resolve_game_root};
use crate::importer::{
    apply_install, build_import_preview, build_install_plan, expand_mod_archive,
    parse_archive_name,
};
use crate::models::{
    AppSnapshot, ConflictEntry, Db, DiskFileView, DiskUnit, GameLayout, ImportPreview,
    ImportResult, MergeSuggestion, ModRecord, ModState, ModView, Profile, UnitContents, UnitKind,
};
use crate::ops::{
    create_full_backup, delete_mod_to_trash, make_mod_top_priority, set_mod_state,
};
use crate::scanner::{compare_pak_order, get_disk_units, split_pak_name};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};

pub const APP_VERSION: &str = "2.0.0";

/// Stateful manager coordinating database, disk scan, cache, and conflict graph.
pub struct ModManager {
    pub data_dir: PathBuf,
    pub db: Db,
    pub game: Option<GameLayout>,
    pub disk_units: BTreeMap<String, DiskUnit>,
    pub contents_cache: HashMap<String, UnitContents>,
}

impl ModManager {
    pub fn new(data_dir: Option<PathBuf>) -> Self {
        let dir = data_dir.unwrap_or_else(default_data_dir);
        let mut db = load_db(&dir);
        let mut game = None;
        if !db.game_path.is_empty() {
            if let Some(root) = resolve_game_root(Path::new(&db.game_path)) {
                let root_str = root.to_string_lossy().trim_end_matches(['\\', '/']).to_string();
                if root_str != db.game_path {
                    db.game_path = root_str;
                    let _ = save_db(&dir, &db);
                }
                game = Some(new_game_layout(&root));
            }
        }
        Self {
            data_dir: dir,
            db,
            game,
            disk_units: BTreeMap::new(),
            contents_cache: HashMap::new(),
        }
    }

    pub fn set_game_path(&mut self, path: &str) -> Result<AppSnapshot> {
        let root = resolve_game_root(Path::new(path)).ok_or(S2mmError::GameNotSet)?;
        let root_str = root.to_string_lossy().trim_end_matches(['\\', '/']).to_string();
        self.db.game_path = root_str;
        self.game = Some(new_game_layout(&root));
        save_db(&self.data_dir, &self.db)?;
        self.sync_db()?;
        Ok(self.snapshot())
    }

    pub fn auto_find_games(&self) -> Vec<String> {
        find_game_installs(None)
    }

    pub fn sync_db(&mut self) -> Result<()> {
        let Some(game) = self.game.clone() else {
            self.disk_units.clear();
            return Ok(());
        };
        let units = get_disk_units(&game);
        let mut owned: HashSet<String> = HashSet::new();
        for m in &self.db.mods {
            for k in &m.units {
                owned.insert(k.clone());
            }
        }

        // Register newly discovered disk units, grouping subfolder mods automatically.
        let mut changed = false;
        let mut folder_groups: BTreeMap<String, Vec<String>> = BTreeMap::new();
        let mut loose_units: Vec<String> = Vec::new();

        for (key, unit) in &units {
            if owned.contains(key) {
                continue;
            }
            if unit.kind == UnitKind::Pak {
                if let Some(folder_mod) = Self::extract_paks_subfolder(&game, &unit.dir) {
                    folder_groups.entry(folder_mod).or_default().push(key.clone());
                    continue;
                }
            }
            loose_units.push(key.clone());
        }

        for (folder_name, keys) in folder_groups {
            // Check if an existing auto-record already owns units in this exact subfolder.
            let mut rec = ModRecord::new(clean_mod_name(&folder_name));
            rec.units = keys.clone();
            for k in keys {
                owned.insert(k);
            }
            self.db.mods.push(rec);
            changed = true;
        }

        for key in loose_units {
            let Some(unit) = units.get(&key) else {
                continue;
            };
            let name = match unit.kind {
                UnitKind::Ue4ssCore => "UE4SS (загрузчик скриптов)".to_string(),
                UnitKind::Dll if !unit.product.is_empty() => unit.product.clone(),
                UnitKind::Pak => clean_mod_name(&unit.label),
                _ => unit.label.clone(),
            };
            let mut rec = ModRecord::new(name);
            rec.units = vec![key.clone()];
            self.db.mods.push(rec);
            owned.insert(key);
            changed = true;
        }

        if changed {
            save_db(&self.data_dir, &self.db)?;
        }

        // Populate archive contents cache for pak units.
        for u in units.values() {
            if u.kind == UnitKind::Pak {
                let c = get_unit_contents(&self.data_dir, &game, u);
                self.contents_cache.insert(u.key.clone(), c);
            }
        }

        self.disk_units = units;
        Ok(())
    }

    pub fn snapshot(&self) -> AppSnapshot {
        let game_running = is_game_running();
        let Some(game) = &self.game else {
            return AppSnapshot {
                game: None,
                game_running,
                lang: self.db.settings.lang.clone(),
                sort: self.db.settings.sort.clone(),
                install_folder: self.db.settings.install_folder.clone(),
                theme: self.db.settings.theme.clone(),
                show_hints: self.db.settings.show_hints,
                mods: Vec::new(),
                profiles: self.db.profiles.clone(),
                merge_suggestions: Vec::new(),
                categories: CATEGORIES.iter().map(|s| (*s).to_string()).collect(),
                total_count: 0,
                enabled_count: 0,
                conflict_count: 0,
                total_size: 0,
                app_version: APP_VERSION.to_string(),
                data_dir: self.data_dir.to_string_lossy().to_string(),
            };
        };

        // Gather pak units for conflict detection and load order.
        let mut pak_entries: Vec<(&ModRecord, &DiskUnit, Vec<String>, Vec<String>)> = Vec::new();
        let mut enabled_pak_units: Vec<&DiskUnit> = Vec::new();

        for m in &self.db.mods {
            for k in &m.units {
                if let Some(u) = self.disk_units.get(k) {
                    if u.kind == UnitKind::Pak {
                        if u.state != ModState::Off {
                            enabled_pak_units.push(u);
                        }
                        let files = self
                            .contents_cache
                            .get(&u.key)
                            .map(|c| c.files.as_slice())
                            .unwrap_or(&[]);
                        let (akeys, apaths) = build_asset_keys(files);
                        pak_entries.push((m, u, akeys, apaths));
                    }
                }
            }
        }

        enabled_pak_units.sort_by(|a, b| compare_pak_order(game, a, b));
        let mut unit_load_pos: HashMap<&str, usize> = HashMap::new();
        for (i, u) in enabled_pak_units.iter().enumerate() {
            unit_load_pos.insert(u.key.as_str(), i + 1);
        }

        let pairs = build_conflict_pairs(game, &pak_entries);
        let mod_names: HashMap<&str, &str> = self
            .db
            .mods
            .iter()
            .map(|m| (m.id.as_str(), m.name.as_str()))
            .collect();

        // Precompute mod states.
        let mut mod_states: HashMap<&str, ModState> = HashMap::new();
        for m in &self.db.mods {
            let units: Vec<&DiskUnit> = m
                .units
                .iter()
                .filter_map(|k| self.disk_units.get(k))
                .collect();
            let st = if units.is_empty() {
                ModState::Missing
            } else {
                let on = units.iter().filter(|u| u.state == ModState::On).count();
                let off = units.iter().filter(|u| u.state == ModState::Off).count();
                if on == units.len() {
                    ModState::On
                } else if off == units.len() {
                    ModState::Off
                } else {
                    ModState::Partial
                }
            };
            mod_states.insert(m.id.as_str(), st);
        }

        let mut conflicts_by_mod: HashMap<&str, Vec<ConflictEntry>> = HashMap::new();
        for p in pairs {
            let st_a = mod_states.get(p.self_id.as_str()).copied().unwrap_or(ModState::Missing);
            let st_b = mod_states.get(p.other_id.as_str()).copied().unwrap_or(ModState::Missing);
            let active = st_a != ModState::Off
                && st_a != ModState::Missing
                && st_b != ModState::Off
                && st_b != ModState::Missing;
            let other_name = mod_names
                .get(p.other_id.as_str())
                .copied()
                .unwrap_or("")
                .to_string();
            let self_key = self
                .db
                .mods
                .iter()
                .find(|m| m.id == p.self_id)
                .map(|m| m.id.as_str())
                .unwrap_or("");
            if !self_key.is_empty() {
                conflicts_by_mod
                    .entry(self_key)
                    .or_default()
                    .push(ConflictEntry {
                        other_id: p.other_id,
                        other_name,
                        files: p.files,
                        active,
                        winner: p.winner,
                    });
            }
        }

        let mut views = Vec::with_capacity(self.db.mods.len());
        let mut enabled_count = 0usize;
        let mut conflict_count = 0usize;
        let mut total_size = 0u64;

        for m in &self.db.mods {
            let units: Vec<&DiskUnit> = m
                .units
                .iter()
                .filter_map(|k| self.disk_units.get(k))
                .collect();
            let state = mod_states.get(m.id.as_str()).copied().unwrap_or(ModState::Missing);
            if matches!(state, ModState::On | ModState::Partial) {
                enabled_count += 1;
            }

            let mut size = 0u64;
            let mut load_pos = 0usize;
            let mut mtime_ts = 0i64;
            let mut kinds_set: Vec<UnitKind> = Vec::new();
            let mut warnings: Vec<String> = Vec::new();
            let mut disk_files: Vec<DiskFileView> = Vec::new();
            let mut folders_set: HashSet<String> = HashSet::new();
            let mut all_internal: Vec<String> = Vec::new();
            let mut has_pak = false;
            let mut status_hint = String::new();

            for u in &units {
                size += u.size;
                if u.kind == UnitKind::Pak {
                    has_pak = true;
                    if let Some(&pos) = unit_load_pos.get(u.key.as_str()) {
                        if pos > load_pos {
                            load_pos = pos;
                        }
                    }
                    if let Some(c) = self.contents_cache.get(&u.key) {
                        if c.status == "encrypted" || c.status == "noindex" || c.status == "error" {
                            status_hint = c.status.clone();
                        }
                        all_internal.extend(c.files.iter().cloned());
                    }
                }
                if let Some(mt) = u.mtime {
                    let ts = mt.timestamp();
                    if ts > mtime_ts {
                        mtime_ts = ts;
                    }
                }
                if !kinds_set.contains(&u.kind) {
                    kinds_set.push(u.kind);
                }
                if !u.warn.is_empty() && !warnings.contains(&u.warn) {
                    warnings.push(u.warn.clone());
                }
                if !u.dir.is_empty() {
                    folders_set.insert(u.dir.clone());
                }
                for f in &u.files {
                    disk_files.push(DiskFileView {
                        disk_rel: f.disk_rel.clone(),
                        rel: f.rel.clone(),
                        disabled: f.disabled,
                        size: f.size,
                        unit_key: u.key.clone(),
                        kind: u.kind,
                    });
                }
            }

            total_size += size;
            let areas = crate::classify::compute_area_stats(&all_internal);
            let area_sum = area_summary(&areas, 4);

            let resolved_category = if !m.category_auto && !m.category.is_empty() {
                m.category.clone()
            } else if kinds_set.contains(&UnitKind::Ue4ssCore)
                || kinds_set.contains(&UnitKind::Ue4ss)
                || kinds_set.contains(&UnitKind::Asi)
            {
                "Скрипты и утилиты".to_string()
            } else {
                category_from_name(&m.name)
                    .or_else(|| category_from_areas(&areas))
                    .unwrap_or_else(|| "Другое".to_string())
            };

            let mut conflicts = conflicts_by_mod.remove(m.id.as_str()).unwrap_or_default();
            conflicts.sort_by(|a, b| b.active.cmp(&a.active).then_with(|| a.other_name.cmp(&b.other_name)));
            let active_conflicts = conflicts.iter().filter(|c| c.active).count();
            let is_losing = conflicts
                .iter()
                .any(|c| c.active && (c.winner == "other" || c.winner == "mixed"));
            let is_winning = !is_losing && conflicts.iter().any(|c| c.active && c.winner == "self");
            if is_losing {
                conflict_count += 1;
            }

            let internal_file_count = all_internal.len();
            all_internal.sort();
            all_internal.truncate(300);

            let mut folders: Vec<String> = folders_set.into_iter().collect();
            folders.sort();

            views.push(ModView {
                id: m.id.clone(),
                name: m.name.clone(),
                name_auto: m.name_auto,
                description: m.description.clone(),
                category: m.category.clone(),
                category_auto: m.category_auto,
                resolved_category,
                version: m.version.clone(),
                url: m.url.clone(),
                notes: m.notes.clone(),
                source: m.source.clone(),
                added: m.added.clone(),
                updated: m.updated.clone(),
                state,
                size,
                load_pos,
                unit_count: units.len(),
                kinds: kinds_set,
                warnings,
                area_summary: area_sum,
                areas,
                internal_files: all_internal,
                internal_file_count,
                disk_files,
                folders,
                conflicts,
                active_conflicts,
                is_losing_conflict: is_losing,
                is_winning_conflict: is_winning,
                has_pak,
                can_split: m.units.len() > 1,
                status_hint,
                mtime_ts,
            });
        }

        self.sort_views(&mut views);
        let merge_suggestions = self.compute_merge_suggestions(&views);

        AppSnapshot {
            game: Some(game.clone()),
            game_running,
            lang: self.db.settings.lang.clone(),
            sort: self.db.settings.sort.clone(),
            install_folder: self.db.settings.install_folder.clone(),
            theme: self.db.settings.theme.clone(),
            show_hints: self.db.settings.show_hints,
            total_count: views.len(),
            enabled_count,
            conflict_count,
            total_size,
            mods: views,
            profiles: self.db.profiles.clone(),
            merge_suggestions,
            categories: CATEGORIES.iter().map(|s| (*s).to_string()).collect(),
            app_version: APP_VERSION.to_string(),
            data_dir: self.data_dir.to_string_lossy().to_string(),
        }
    }

    fn sort_views(&self, views: &mut [ModView]) {
        match self.db.settings.sort.as_str() {
            "category" => views.sort_by(|a, b| {
                a.resolved_category
                    .cmp(&b.resolved_category)
                    .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            }),
            "size" => views.sort_by(|a, b| b.size.cmp(&a.size).then_with(|| a.name.cmp(&b.name))),
            "state" => views.sort_by(|a, b| {
                let rank = |s: ModState| match s {
                    ModState::Partial => 0,
                    ModState::On => 1,
                    ModState::Off => 2,
                    ModState::Missing => 3,
                };
                rank(a.state)
                    .cmp(&rank(b.state))
                    .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            }),
            "load" => views.sort_by(|a, b| {
                let pa = if a.load_pos == 0 { usize::MAX } else { a.load_pos };
                let pb = if b.load_pos == 0 { usize::MAX } else { b.load_pos };
                pa.cmp(&pb)
                    .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            }),
            "date" => views.sort_by(|a, b| b.mtime_ts.cmp(&a.mtime_ts)),
            _ => views.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase())),
        }
    }

    pub fn toggle_mods(&mut self, ids: &[String], on: bool) -> Result<AppSnapshot> {
        let game = self.game.clone().ok_or(S2mmError::GameNotSet)?;
        if !game.writable {
            return Err(S2mmError::NotWritable);
        }
        let mut errors = Vec::new();
        for id in ids {
            if let Some(m) = self.db.mods.iter().find(|m| &m.id == id) {
                if let Err(e) = set_mod_state(&game, m, &self.disk_units, on) {
                    errors.push(format!("{}: {e}", m.name));
                }
            }
        }
        self.sync_db()?;
        if !errors.is_empty() {
            return Err(S2mmError::Other(errors.join("\n")));
        }
        Ok(self.snapshot())
    }

    pub fn update_mod_meta(
        &mut self,
        id: &str,
        name: Option<String>,
        description: Option<String>,
        notes: Option<String>,
        category: Option<String>,
        version: Option<String>,
        url: Option<String>,
    ) -> Result<AppSnapshot> {
        let m = self
            .db
            .mods
            .iter_mut()
            .find(|m| m.id == id)
            .ok_or_else(|| S2mmError::ModNotFound(id.to_string()))?;
        if let Some(n) = name {
            let trimmed = n.trim().to_string();
            if !trimmed.is_empty() && trimmed != m.name {
                m.name = trimmed;
                m.name_auto = false;
            }
        }
        if let Some(d) = description {
            m.description = d;
        }
        if let Some(n) = notes {
            m.notes = n;
        }
        if let Some(c) = category {
            if c.is_empty() {
                m.category = String::new();
                m.category_auto = true;
            } else {
                m.category = c;
                m.category_auto = false;
            }
        }
        if let Some(v) = version {
            m.version = v;
        }
        if let Some(u) = url {
            m.url = u;
        }
        save_db(&self.data_dir, &self.db)?;
        Ok(self.snapshot())
    }

    pub fn make_mod_main(&mut self, id: &str) -> Result<i32> {
        let game = self.game.clone().ok_or(S2mmError::GameNotSet)?;
        if !game.writable {
            return Err(S2mmError::NotWritable);
        }
        let snap = self.snapshot();
        let mv = snap
            .mods
            .iter()
            .find(|m| m.id == id)
            .ok_or_else(|| S2mmError::ModNotFound(id.to_string()))?;
        let other_keys: Vec<String> = mv
            .conflicts
            .iter()
            .flat_map(|c| {
                self.db
                    .mods
                    .iter()
                    .find(|m| m.id == c.other_id)
                    .map(|m| m.units.clone())
                    .unwrap_or_default()
            })
            .collect();
        let m = self
            .db
            .mods
            .iter_mut()
            .find(|m| m.id == id)
            .ok_or_else(|| S2mmError::ModNotFound(id.to_string()))?;
        let target = make_mod_top_priority(&game, m, &self.disk_units, &other_keys)?;
        save_db(&self.data_dir, &self.db)?;
        self.sync_db()?;
        Ok(target)
    }

    pub fn delete_mods(&mut self, ids: &[String]) -> Result<AppSnapshot> {
        let game = self.game.clone().ok_or(S2mmError::GameNotSet)?;
        if !game.writable {
            return Err(S2mmError::NotWritable);
        }
        for id in ids {
            if let Some(m) = self.db.mods.iter().find(|m| &m.id == id) {
                delete_mod_to_trash(&game, m, &self.disk_units)?;
            }
        }
        self.db.mods.retain(|m| !ids.contains(&m.id));
        save_db(&self.data_dir, &self.db)?;
        self.sync_db()?;
        Ok(self.snapshot())
    }

    pub fn merge_mods(&mut self, ids: &[String]) -> Result<AppSnapshot> {
        if ids.len() < 2 {
            return Ok(self.snapshot());
        }
        let main_id = &ids[0];
        let mut extra_units = Vec::new();
        for m in &self.db.mods {
            if &m.id != main_id && ids.contains(&m.id) {
                extra_units.extend(m.units.iter().cloned());
            }
        }
        if let Some(main) = self.db.mods.iter_mut().find(|m| &m.id == main_id) {
            for k in extra_units {
                if !main.units.contains(&k) {
                    main.units.push(k);
                }
            }
        }
        self.db.mods.retain(|m| &m.id == main_id || !ids.contains(&m.id));
        save_db(&self.data_dir, &self.db)?;
        self.sync_db()?;
        Ok(self.snapshot())
    }

    pub fn split_mod(&mut self, id: &str) -> Result<AppSnapshot> {
        let Some(pos) = self.db.mods.iter().position(|m| m.id == id) else {
            return Err(S2mmError::ModNotFound(id.to_string()));
        };
        let units = self.db.mods[pos].units.clone();
        if units.len() <= 1 {
            return Ok(self.snapshot());
        }
        self.db.settings.apart.push(units.clone());
        self.db.mods.remove(pos);
        for k in units {
            let name = self
                .disk_units
                .get(&k)
                .map(|u| clean_mod_name(&u.label))
                .unwrap_or_else(|| k.clone());
            let mut rec = ModRecord::new(name);
            rec.units = vec![k];
            self.db.mods.push(rec);
        }
        save_db(&self.data_dir, &self.db)?;
        self.sync_db()?;
        Ok(self.snapshot())
    }

    pub fn save_profile(&mut self, name: &str) -> Result<AppSnapshot> {
        let trimmed = name.trim();
        if trimmed.is_empty() {
            return Err(S2mmError::Other("Profile name cannot be empty".into()));
        }
        let on: Vec<String> = self
            .snapshot()
            .mods
            .into_iter()
            .filter(|m| matches!(m.state, ModState::On | ModState::Partial))
            .map(|m| m.id)
            .collect();
        if let Some(p) = self.db.profiles.iter_mut().find(|p| p.name == trimmed) {
            p.on = on;
        } else {
            self.db.profiles.push(Profile {
                name: trimmed.to_string(),
                on,
            });
        }
        save_db(&self.data_dir, &self.db)?;
        Ok(self.snapshot())
    }

    pub fn apply_profile(&mut self, name: &str) -> Result<AppSnapshot> {
        let profile = self
            .db
            .profiles
            .iter()
            .find(|p| p.name == name)
            .cloned()
            .ok_or_else(|| S2mmError::ProfileNotFound(name.to_string()))?;
        let game = self.game.clone().ok_or(S2mmError::GameNotSet)?;
        if !game.writable {
            return Err(S2mmError::NotWritable);
        }
        let on_set: HashSet<&str> = profile.on.iter().map(|s| s.as_str()).collect();
        for m in &self.db.mods {
            let want = on_set.contains(m.id.as_str());
            let _ = set_mod_state(&game, m, &self.disk_units, want);
        }
        self.sync_db()?;
        Ok(self.snapshot())
    }

    pub fn delete_profile(&mut self, name: &str) -> Result<AppSnapshot> {
        self.db.profiles.retain(|p| p.name != name);
        save_db(&self.data_dir, &self.db)?;
        Ok(self.snapshot())
    }

    pub fn set_lang(&mut self, lang: &str) -> Result<AppSnapshot> {
        if lang == "ru" || lang == "en" {
            self.db.settings.lang = lang.to_string();
            save_db(&self.data_dir, &self.db)?;
        }
        Ok(self.snapshot())
    }

    pub fn set_sort(&mut self, sort: &str) -> Result<AppSnapshot> {
        self.db.settings.sort = sort.to_string();
        save_db(&self.data_dir, &self.db)?;
        Ok(self.snapshot())
    }

    pub fn set_install_folder(&mut self, folder: &str) -> Result<AppSnapshot> {
        let normalized = if folder.eq_ignore_ascii_case("~mods") {
            "~mods"
        } else {
            "~notmods"
        };
        self.db.settings.install_folder = normalized.to_string();
        save_db(&self.data_dir, &self.db)?;
        Ok(self.snapshot())
    }

    pub fn set_theme(&mut self, theme: &str) -> Result<AppSnapshot> {
        if matches!(theme, "zone" | "rust" | "pda" | "github-dark") {
            self.db.settings.theme = theme.to_string();
            save_db(&self.data_dir, &self.db)?;
        }
        Ok(self.snapshot())
    }

    /// Moves a pak mod's files between `~mods` and `~notmods`, updating `mods.json`.
    pub fn move_mod_folder(&mut self, id: &str, target_folder: &str) -> Result<AppSnapshot> {
        let game = self.game.clone().ok_or(S2mmError::GameNotSet)?;
        if !game.writable {
            return Err(S2mmError::NotWritable);
        }
        let target_base = if target_folder.eq_ignore_ascii_case("~mods") {
            game.mods_rel.clone()
        } else {
            game.notmods_rel.clone()
        };
        let m_idx = self
            .db
            .mods
            .iter()
            .position(|m| m.id == id)
            .ok_or_else(|| S2mmError::ModNotFound(id.to_string()))?;
        let unit_keys = self.db.mods[m_idx].units.clone();

        let mut renames: Vec<(String, String)> = Vec::new();
        let mut moved_paths: Vec<(PathBuf, PathBuf)> = Vec::new();

        for ukey in &unit_keys {
            let Some(u) = self.disk_units.get(ukey) else {
                continue;
            };
            if u.kind != UnitKind::Pak {
                continue;
            }
            // Compute new relative directory preserving any subfolder under ~mods / ~notmods.
            let sub = Self::strip_paks_container(&game, &u.dir);
            let new_dir = if sub.is_empty() {
                target_base.clone()
            } else {
                format!("{target_base}\\{sub}")
            };
            if new_dir.eq_ignore_ascii_case(&u.dir) {
                continue;
            }
            let new_dir_abs = game.abs_in(&new_dir);
            if let Err(e) = std::fs::create_dir_all(&new_dir_abs) {
                for (from, to) in moved_paths.into_iter().rev() {
                    let _ = std::fs::rename(&to, &from);
                }
                return Err(e.into());
            }

            for f in &u.files {
                let fname = Path::new(&f.disk_rel)
                    .file_name()
                    .map(|s| s.to_string_lossy().to_string())
                    .unwrap_or_default();
                let from_abs = game.abs_in(&f.disk_rel);
                let to_abs = new_dir_abs.join(&fname);
                if to_abs.exists() {
                    for (from, to) in moved_paths.into_iter().rev() {
                        let _ = std::fs::rename(&to, &from);
                    }
                    return Err(S2mmError::FileExists(fname));
                }
                if let Err(e) = std::fs::rename(&from_abs, &to_abs) {
                    for (from, to) in moved_paths.into_iter().rev() {
                        let _ = std::fs::rename(&to, &from);
                    }
                    return Err(crate::error::friendly_io_error(&e, &fname));
                }
                moved_paths.push((from_abs, to_abs));
            }
            // Remove old directory if it became empty (e.g. ~mods\MyMod).
            let old_abs = game.abs_in(&u.dir);
            let _ = std::fs::remove_dir(&old_abs);

            let new_key = format!("pak:{new_dir}\\{}", u.label).to_lowercase();
            renames.push((u.key.clone(), new_key));
        }

        if !renames.is_empty() {
            let m = &mut self.db.mods[m_idx];
            for k in &mut m.units {
                for (old_k, new_k) in &renames {
                    if k == old_k {
                        *k = new_k.clone();
                    }
                }
            }
            save_db(&self.data_dir, &self.db)?;
            self.sync_db()?;
        }
        Ok(self.snapshot())
    }

    fn strip_paks_container(game: &GameLayout, dir_rel: &str) -> String {
        for base in [&game.mods_rel, &game.notmods_rel, &game.logic_rel, &game.paks_rel] {
            if dir_rel.eq_ignore_ascii_case(base) {
                return String::new();
            }
            let prefix = format!("{base}\\");
            if dir_rel.len() > prefix.len()
                && dir_rel[..prefix.len()].eq_ignore_ascii_case(&prefix)
            {
                return dir_rel[prefix.len()..].to_string();
            }
        }
        String::new()
    }

    pub fn dismiss_merge_suggestion(&mut self, signature: &str) -> Result<AppSnapshot> {
        if !self.db.settings.merge_dismissed.iter().any(|s| s == signature) {
            self.db.settings.merge_dismissed.push(signature.to_string());
            save_db(&self.data_dir, &self.db)?;
        }
        Ok(self.snapshot())
    }

    pub fn preview_import(&self, path: &str) -> Result<ImportPreview> {
        let game = self.game.as_ref().ok_or(S2mmError::GameNotSet)?;
        let mut mod_states = HashMap::new();
        for m in &self.db.mods {
            let units: Vec<&DiskUnit> = m
                .units
                .iter()
                .filter_map(|k| self.disk_units.get(k))
                .collect();
            let st = if units.is_empty() {
                ModState::Missing
            } else if units.iter().all(|u| u.state == ModState::On) {
                ModState::On
            } else if units.iter().all(|u| u.state == ModState::Off) {
                ModState::Off
            } else {
                ModState::Partial
            };
            mod_states.insert(m.id.clone(), st);
        }
        build_import_preview(
            game,
            Path::new(path),
            &temp_root(&self.data_dir),
            &self.db.settings.install_folder,
            &self.db.mods,
            &mod_states,
            &self.contents_cache,
        )
    }

    pub fn import_paths(
        &mut self,
        paths: &[String],
        disabled: bool,
        selected_variants: &[String],
    ) -> Result<ImportResult> {
        let game = self.game.clone().ok_or(S2mmError::GameNotSet)?;
        if !game.writable {
            return Err(S2mmError::NotWritable);
        }
        let mut total_files = 0usize;
        let mut installed_ids = Vec::new();
        let tmp_base = temp_root(&self.data_dir);
        let variant_set: HashSet<String> = selected_variants.iter().cloned().collect();

        for raw_path in paths {
            let p = Path::new(raw_path);
            if !p.exists() {
                continue;
            }
            let ext = p
                .extension()
                .map(|e| e.to_string_lossy().to_lowercase())
                .unwrap_or_default();
            let is_archive = p.is_file() && matches!(ext.as_str(), "zip" | "7z" | "rar");

            let file_name = p
                .file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_default();
            let parsed = parse_archive_name(&file_name);

            let (work_dir, cleanup) = if is_archive {
                let d = tmp_base.join(uuid::Uuid::new_v4().simple().to_string());
                expand_mod_archive(p, &d)?;
                (d, true)
            } else {
                (p.to_path_buf(), false)
            };

            let plan = build_install_plan(
                &game,
                &work_dir,
                &parsed.name,
                &self.db.settings.install_folder,
            );
            let chosen_variants = if variant_set.is_empty() {
                plan.variants
                    .iter()
                    .map(|v| v.default_option_id.clone())
                    .collect()
            } else {
                variant_set.clone()
            };
            let installed_rels = apply_install(&game, &plan.items, &chosen_variants, disabled)?;
            total_files += installed_rels.len();

            // Register or update metadata for newly installed pak/asi units.
            let mut unit_keys = Vec::new();
            for rel in &installed_rels {
                let fname = Path::new(rel)
                    .file_name()
                    .map(|s| s.to_string_lossy().to_string())
                    .unwrap_or_default();
                let dir = Path::new(rel)
                    .parent()
                    .map(|d| d.to_string_lossy().to_string())
                    .unwrap_or_default();
                if let Some(pn) = split_pak_name(&fname) {
                    let k = format!("pak:{dir}\\{}", pn.stem).to_lowercase();
                    if !unit_keys.contains(&k) {
                        unit_keys.push(k);
                    }
                }
            }

            if !unit_keys.is_empty() {
                if let Some(existing) = self
                    .db
                    .mods
                    .iter_mut()
                    .find(|m| m.units.iter().any(|u| unit_keys.contains(u)))
                {
                    for k in &unit_keys {
                        if !existing.units.contains(k) {
                            existing.units.push(k.clone());
                        }
                    }
                    if !parsed.version.is_empty() {
                        existing.version = parsed.version;
                    }
                    if !parsed.url.is_empty() && existing.url.is_empty() {
                        existing.url = parsed.url;
                    }
                    existing.updated = chrono::Local::now().format("%Y-%m-%dT%H:%M:%S").to_string();
                    installed_ids.push(existing.id.clone());
                } else {
                    let mut rec = ModRecord::new(parsed.name.clone());
                    rec.name_auto = false;
                    rec.version = parsed.version;
                    rec.url = parsed.url;
                    rec.source = file_name;
                    rec.units = unit_keys;
                    installed_ids.push(rec.id.clone());
                    self.db.mods.push(rec);
                }
            }

            if cleanup {
                let _ = std::fs::remove_dir_all(&work_dir);
            }
        }

        if total_files == 0 {
            return Ok(ImportResult {
                installed_ids: Vec::new(),
                skipped: true,
                message: "No installable mod files found.".into(),
                file_count: 0,
            });
        }

        save_db(&self.data_dir, &self.db)?;
        self.sync_db()?;
        Ok(ImportResult {
            installed_ids,
            skipped: false,
            message: format!("Installed {total_files} file(s)."),
            file_count: total_files,
        })
    }

    fn extract_paks_subfolder(game: &GameLayout, dir_rel: &str) -> Option<String> {
        for base in [&game.mods_rel, &game.notmods_rel] {
            let prefix = format!("{base}\\");
            if dir_rel.len() > prefix.len()
                && dir_rel[..prefix.len()].eq_ignore_ascii_case(&prefix)
            {
                let rest = &dir_rel[prefix.len()..];
                let first = rest.split('\\').next().unwrap_or("");
                if !first.is_empty() {
                    return Some(first.to_string());
                }
            }
        }
        None
    }

    fn are_mods_apart(&self, a_id: &str, b_id: &str) -> bool {
        let Some(ma) = self.db.mods.iter().find(|m| m.id == a_id) else {
            return false;
        };
        let Some(mb) = self.db.mods.iter().find(|m| m.id == b_id) else {
            return false;
        };
        for group in &self.db.settings.apart {
            let has_a = ma.units.iter().any(|u| group.contains(u));
            let has_b = mb.units.iter().any(|u| group.contains(u));
            if has_a && has_b {
                return true;
            }
        }
        false
    }

    fn compute_merge_suggestions(&self, views: &[ModView]) -> Vec<MergeSuggestion> {
        let mut groups: HashMap<String, Vec<&ModView>> = HashMap::new();
        for m in views {
            if m.state == ModState::Missing || !m.has_pak {
                continue;
            }
            let words: Vec<String> = m
                .name
                .split_whitespace()
                .map(|w| w.to_lowercase())
                .filter(|w| w.len() >= 2)
                .collect();
            if words.len() < 2 {
                continue;
            }
            let key = format!("{} {}", words[0], words[1]);
            groups.entry(key).or_default().push(m);
        }

        let mut suggestions = Vec::new();
        for (prefix, list) in groups {
            if list.len() < 2 {
                continue;
            }
            // Only suggest merging mods installed within 6 hours of each other.
            let mut cluster: Vec<&ModView> = Vec::new();
            let base_ts = list[0].mtime_ts;
            for item in &list {
                if (item.mtime_ts - base_ts).abs() <= 6 * 3600 {
                    cluster.push(item);
                }
            }
            if cluster.len() < 2 {
                continue;
            }
            let mut apart = false;
            'chk: for i in 0..cluster.len() {
                for j in (i + 1)..cluster.len() {
                    if self.are_mods_apart(&cluster[i].id, &cluster[j].id) {
                        apart = true;
                        break 'chk;
                    }
                }
            }
            if apart {
                continue;
            }
            let mut ids: Vec<String> = cluster.iter().map(|m| m.id.clone()).collect();
            ids.sort();
            let sig = ids.join("|");
            if self.db.settings.merge_dismissed.contains(&sig) {
                continue;
            }
            let suggested_name = prefix
                .split_whitespace()
                .map(|w| {
                    let mut c = w.chars();
                    match c.next() {
                        Some(f) => f.to_uppercase().collect::<String>() + c.as_str(),
                        None => String::new(),
                    }
                })
                .collect::<Vec<_>>()
                .join(" ");

            suggestions.push(MergeSuggestion {
                signature: sig,
                suggested_name,
                mod_ids: cluster.iter().map(|m| m.id.clone()).collect(),
                mod_names: cluster.iter().map(|m| m.name.clone()).collect(),
            });
        }
        suggestions.sort_by(|a, b| a.suggested_name.cmp(&b.suggested_name));
        suggestions
    }

    pub fn backup_all(&self) -> Result<String> {
        let game = self.game.as_ref().ok_or(S2mmError::GameNotSet)?;
        let path = create_full_backup(game, &crate::db::backup_root(&self.data_dir))?;
        Ok(path.to_string_lossy().to_string())
    }

    pub fn launch(&self) -> Result<()> {
        let game = self.game.as_ref().ok_or(S2mmError::GameNotSet)?;
        launch_game(game)
    }
}
