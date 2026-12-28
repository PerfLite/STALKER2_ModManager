use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// On-disk layout of a S.T.A.L.K.E.R. 2 installation.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GameLayout {
    pub root: String,
    pub paks_rel: String,
    pub mods_rel: String,
    pub notmods_rel: String,
    pub logic_rel: String,
    pub bin_rel: String,
    pub platform: String,
    pub exe: String,
    pub is_game_pass: bool,
    pub writable: bool,
}

impl GameLayout {
    pub fn abs_in(&self, rel: &str) -> PathBuf {
        if rel.is_empty() {
            return PathBuf::from(&self.root);
        }
        PathBuf::from(&self.root).join(rel.replace('/', "\\"))
    }
}

/// Persistent database stored in `%LOCALAPPDATA%\STALKER2ModManager\mods.json`.
/// Field names preserve PascalCase compatibility with the original PowerShell v1.3.1 database.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Db {
    #[serde(rename = "Format", default = "default_format")]
    pub format: u32,
    #[serde(rename = "GamePath", default)]
    pub game_path: String,
    #[serde(rename = "Mods", default)]
    pub mods: Vec<ModRecord>,
    #[serde(rename = "Profiles", default)]
    pub profiles: Vec<Profile>,
    #[serde(rename = "Settings", default)]
    pub settings: Settings,
}

fn default_format() -> u32 {
    2
}

impl Default for Db {
    fn default() -> Self {
        Self {
            format: 2,
            game_path: String::new(),
            mods: Vec::new(),
            profiles: Vec::new(),
            settings: Settings::default(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Settings {
    #[serde(rename = "Sort", default = "default_sort")]
    pub sort: String,
    #[serde(rename = "ShowHints", default = "default_true")]
    pub show_hints: bool,
    #[serde(rename = "Lang", default = "default_lang")]
    pub lang: String,
    #[serde(rename = "Apart", default, skip_serializing_if = "Vec::is_empty")]
    pub apart: Vec<Vec<String>>,
    #[serde(rename = "MergeDismissed", default, skip_serializing_if = "Vec::is_empty")]
    pub merge_dismissed: Vec<String>,
    #[serde(rename = "LastImportDir", default, skip_serializing_if = "String::is_empty")]
    pub last_import_dir: String,
    #[serde(rename = "InstallFolder", default = "default_install_folder")]
    pub install_folder: String,
    #[serde(rename = "Theme", default = "default_theme")]
    pub theme: String,
}

fn default_install_folder() -> String {
    "~notmods".to_string()
}

fn default_theme() -> String {
    "rust".to_string()
}

fn default_sort() -> String {
    "name".to_string()
}

fn default_true() -> bool {
    true
}

fn default_lang() -> String {
    "ru".to_string()
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            sort: default_sort(),
            show_hints: true,
            lang: default_lang(),
            apart: Vec::new(),
            merge_dismissed: Vec::new(),
            last_import_dir: String::new(),
            install_folder: default_install_folder(),
            theme: default_theme(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Profile {
    #[serde(rename = "Name")]
    pub name: String,
    #[serde(rename = "On", default)]
    pub on: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModRecord {
    #[serde(rename = "Id")]
    pub id: String,
    #[serde(rename = "Name")]
    pub name: String,
    #[serde(rename = "NameAuto", default = "default_true")]
    pub name_auto: bool,
    #[serde(rename = "Description", default)]
    pub description: String,
    #[serde(rename = "Category", default)]
    pub category: String,
    #[serde(rename = "CategoryAuto", default = "default_true")]
    pub category_auto: bool,
    #[serde(rename = "Version", default)]
    pub version: String,
    #[serde(rename = "Url", default)]
    pub url: String,
    #[serde(rename = "Notes", default)]
    pub notes: String,
    #[serde(rename = "Source", default)]
    pub source: String,
    #[serde(rename = "Units", default)]
    pub units: Vec<String>,
    #[serde(rename = "Added", default)]
    pub added: String,
    #[serde(rename = "Updated", default)]
    pub updated: String,
    #[serde(rename = "UpdatedFiles", default)]
    pub updated_files: String,
}

impl ModRecord {
    pub fn new(name: String) -> Self {
        let id = uuid::Uuid::new_v4().simple().to_string()[..10].to_string();
        Self {
            id,
            name,
            name_auto: true,
            description: String::new(),
            category: String::new(),
            category_auto: true,
            version: String::new(),
            url: String::new(),
            notes: String::new(),
            source: String::new(),
            units: Vec::new(),
            added: chrono::Local::now().format("%Y-%m-%dT%H:%M:%S").to_string(),
            updated: String::new(),
            updated_files: String::new(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UnitKind {
    Pak,
    Ue4ssCore,
    Ue4ss,
    Asi,
    Dll,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ModState {
    On,
    Off,
    Partial,
    Missing,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UnitFile {
    pub rel: String,
    pub disk_rel: String,
    pub ext: String,
    pub disabled: bool,
    pub size: u64,
    pub mtime: DateTime<Utc>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiskUnit {
    pub key: String,
    pub kind: UnitKind,
    pub label: String,
    pub dir: String,
    pub files: Vec<UnitFile>,
    pub extras: Vec<String>,
    pub state: ModState,
    pub size: u64,
    pub mtime: Option<DateTime<Utc>>,
    pub ctime: Option<DateTime<Utc>>,
    pub pak_rel: String,
    pub ue4ss_name: String,
    pub ue4ss_mods_txt: String,
    pub warn: String,
    pub product: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AreaStat {
    pub name: String,
    pub count: usize,
    pub category: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PakIndexResult {
    pub status: String,
    pub version: u32,
    pub message: String,
    pub files: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UnitContents {
    pub key: String,
    pub status: String,
    pub message: String,
    pub file_count: usize,
    pub files: Vec<String>,
    pub areas: Vec<AreaStat>,
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictEntry {
    pub other_id: String,
    pub other_name: String,
    pub files: Vec<String>,
    pub active: bool,
    /// "self", "other", or "mixed"
    pub winner: String,
}

/// Complete view model sent to the frontend for each mod.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModView {
    pub id: String,
    pub name: String,
    pub name_auto: bool,
    pub description: String,
    pub category: String,
    pub category_auto: bool,
    pub resolved_category: String,
    pub version: String,
    pub url: String,
    pub notes: String,
    pub source: String,
    pub added: String,
    pub updated: String,
    pub state: ModState,
    pub size: u64,
    pub load_pos: usize,
    pub unit_count: usize,
    pub kinds: Vec<UnitKind>,
    pub warnings: Vec<String>,
    pub area_summary: String,
    pub areas: Vec<AreaStat>,
    pub internal_files: Vec<String>,
    pub internal_file_count: usize,
    pub disk_files: Vec<DiskFileView>,
    pub folders: Vec<String>,
    pub conflicts: Vec<ConflictEntry>,
    pub active_conflicts: usize,
    pub is_losing_conflict: bool,
    pub is_winning_conflict: bool,
    pub has_pak: bool,
    pub can_split: bool,
    pub status_hint: String,
    pub mtime_ts: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiskFileView {
    pub disk_rel: String,
    pub rel: String,
    pub disabled: bool,
    pub size: u64,
    pub unit_key: String,
    pub kind: UnitKind,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppSnapshot {
    pub game: Option<GameLayout>,
    pub game_running: bool,
    pub lang: String,
    pub sort: String,
    pub install_folder: String,
    pub theme: String,
    pub show_hints: bool,
    pub mods: Vec<ModView>,
    pub profiles: Vec<Profile>,
    pub merge_suggestions: Vec<MergeSuggestion>,
    pub categories: Vec<String>,
    pub total_count: usize,
    pub enabled_count: usize,
    pub conflict_count: usize,
    pub total_size: u64,
    pub app_version: String,
    pub data_dir: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MergeSuggestion {
    pub signature: String,
    pub suggested_name: String,
    pub mod_ids: Vec<String>,
    pub mod_names: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportVariantOption {
    pub id: String,
    pub label: String,
    pub file_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportVariantGroup {
    pub id: String,
    pub label: String,
    pub options: Vec<ImportVariantOption>,
    pub default_option_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportPreview {
    pub source_path: String,
    pub archive_name: String,
    pub suggested_name: String,
    pub version: String,
    pub url: String,
    pub readme: String,
    pub file_count: usize,
    pub has_ue4ss_mods: bool,
    pub has_ue4ss_core: bool,
    pub target_summary: Vec<String>,
    pub conflicts: Vec<ImportConflict>,
    pub variants: Vec<ImportVariantGroup>,
    pub existing_mod_id: Option<String>,
    pub existing_mod_name: Option<String>,
    pub similar_name: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportConflict {
    pub mod_id: String,
    pub mod_name: String,
    pub active: bool,
    pub common_files: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportResult {
    pub installed_ids: Vec<String>,
    pub skipped: bool,
    pub message: String,
    pub file_count: usize,
}
