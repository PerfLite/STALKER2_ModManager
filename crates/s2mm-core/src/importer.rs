use crate::conflicts::build_asset_keys;
use crate::error::{Result, S2mmError};
use crate::models::{
    GameLayout, ImportConflict, ImportPreview, ImportVariantGroup, ImportVariantOption, ModRecord,
    ModState, UnitContents,
};
use crate::pak::{read_pak_index, read_utoc_index};
use crate::scanner::split_pak_name;
use once_cell::sync::Lazy;
use regex::Regex;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use walkdir::WalkDir;

static NEXUS_RX: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"^(?P<name>.+?)-(?P<id>\d{1,7})-(?P<ver>[0-9a-zA-Z]+(?:-[0-9a-zA-Z]+)*?)-(?P<ts>\d{9,11})$")
        .unwrap()
});

#[derive(Debug, Clone)]
pub struct ParsedArchiveName {
    pub name: String,
    pub version: String,
    pub nexus_id: String,
    pub url: String,
}

/// Parses NexusMods-style archive filenames: `Name-123-1-2-3-1700000000.zip`.
pub fn parse_archive_name(file_name: &str) -> ParsedArchiveName {
    let base = Path::new(file_name)
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| file_name.to_string());

    let mut name = base.clone();
    let mut version = String::new();
    let mut nexus_id = String::new();
    let mut url = String::new();

    if let Some(caps) = NEXUS_RX.captures(&base) {
        name = caps["name"].to_string();
        nexus_id = caps["id"].to_string();
        version = caps["ver"].replace('-', ".");
        url = format!("https://www.nexusmods.com/stalker2heartofchornobyl/mods/{nexus_id}");
    }

    let mut clean = name.replace('_', " ");
    if !clean.contains(' ') {
        let rx = Regex::new(r"([a-zа-я])([A-ZА-Я])").unwrap();
        clean = rx.replace_all(&clean, "$1 $2").into_owned();
    }
    let clean = clean.split_whitespace().collect::<Vec<_>>().join(" ");
    if !clean.is_empty() {
        name = clean;
    }

    ParsedArchiveName {
        name,
        version,
        nexus_id,
        url,
    }
}

pub fn sanitize_folder_name(name: &str) -> String {
    let bad = ['<', '>', ':', '"', '/', '\\', '|', '?', '*'];
    let cleaned: String = name
        .chars()
        .map(|c| if bad.contains(&c) || c.is_control() { '_' } else { c })
        .collect();
    let trimmed = cleaned.trim().trim_end_matches('.');
    if trimmed.is_empty() {
        "Mod".to_string()
    } else {
        trimmed.to_string()
    }
}

pub fn expand_mod_archive(archive: &Path, dest: &Path) -> Result<()> {
    std::fs::create_dir_all(dest)?;
    let ext = archive
        .extension()
        .map(|e| e.to_string_lossy().to_lowercase())
        .unwrap_or_default();

    let mut errors = Vec::new();
    if ext == "zip" {
        match expand_zip_safe(archive, dest) {
            Ok(()) => return Ok(()),
            Err(e) => errors.push(e.to_string()),
        }
    }

    if let Some(seven) = find_7zip() {
        let status = std::process::Command::new(&seven)
            .arg("x")
            .arg(format!("-o{}", dest.to_string_lossy().trim_end_matches('\\')))
            .arg("-y")
            .arg("--")
            .arg(archive)
            .status();
        match status {
            Ok(s) if s.success() => return Ok(()),
            Ok(s) => errors.push(format!("7-Zip exit code: {}", s.code().unwrap_or(-1))),
            Err(e) => errors.push(format!("7-Zip error: {e}")),
        }
    }

    if let Some(rar) = find_winrar() {
        let status = std::process::Command::new(&rar)
            .arg("x")
            .arg("-ibck")
            .arg("-y")
            .arg("-o+")
            .arg(archive)
            .arg(format!("{}\\", dest.to_string_lossy().trim_end_matches('\\')))
            .status();
        match status {
            Ok(s) if s.success() => return Ok(()),
            Ok(s) => errors.push(format!("WinRAR exit code: {}", s.code().unwrap_or(-1))),
            Err(e) => errors.push(format!("WinRAR error: {e}")),
        }
    }

    #[cfg(windows)]
    {
        let tar = PathBuf::from(std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into()))
            .join(r"System32\tar.exe");
        if tar.is_file() {
            let status = std::process::Command::new(&tar)
                .arg("-xf")
                .arg(archive)
                .arg("-C")
                .arg(dest)
                .status();
            match status {
                Ok(s) if s.success() => return Ok(()),
                Ok(s) => errors.push(format!("tar exit code: {}", s.code().unwrap_or(-1))),
                Err(e) => errors.push(format!("tar error: {e}")),
            }
        }
    }

    Err(S2mmError::ArchiveError(if errors.is_empty() {
        "Install 7-Zip or WinRAR to extract .7z/.rar archives.".into()
    } else {
        errors.join("; ")
    }))
}

fn expand_zip_safe(archive: &Path, dest: &Path) -> Result<()> {
    let file = std::fs::File::open(archive)?;
    let mut zip = zip::ZipArchive::new(file)
        .map_err(|e| S2mmError::ArchiveError(e.to_string()))?;

    for i in 0..zip.len() {
        let mut entry = zip
            .by_index(i)
            .map_err(|e| S2mmError::ArchiveError(e.to_string()))?;
        if entry.is_dir() {
            continue;
        }
        let Some(rel) = entry.enclosed_name() else {
            continue;
        };
        let target = dest.join(rel);
        if let Some(parent) = target.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let mut out = std::fs::File::create(&target)?;
        std::io::copy(&mut entry, &mut out)?;
    }
    Ok(())
}

fn find_7zip() -> Option<PathBuf> {
    for c in [
        r"C:\Program Files\7-Zip\7z.exe",
        r"C:\Program Files (x86)\7-Zip\7z.exe",
    ] {
        let p = PathBuf::from(c);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

fn find_winrar() -> Option<PathBuf> {
    for c in [
        r"C:\Program Files\WinRAR\WinRAR.exe",
        r"C:\Program Files (x86)\WinRAR\WinRAR.exe",
    ] {
        let p = PathBuf::from(c);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

#[derive(Debug, Clone)]
pub struct StagedFile {
    pub src: PathBuf,
    pub dst_rel: String,
    pub variant_option_id: Option<String>,
}

#[derive(Debug, Clone)]
pub struct InstallPlan {
    pub items: Vec<StagedFile>,
    pub variants: Vec<ImportVariantGroup>,
    pub has_ue4ss_mods: bool,
    pub has_ue4ss_core: bool,
}

pub fn target_paks_dir(game: &GameLayout, install_folder: &str) -> String {
    if install_folder.eq_ignore_ascii_case("~mods") {
        game.mods_rel.clone()
    } else {
        game.notmods_rel.clone()
    }
}

/// Unwraps a single wrapper folder when an archive contains one outer folder
/// wrapping the actual mod folder(s) (e.g. `SurvivalHUD-2846-1-5/SurvivalHUD/...`).
fn effective_root(src_root: &Path) -> (PathBuf, Option<String>) {
    let Ok(entries) = std::fs::read_dir(src_root) else {
        return (src_root.to_path_buf(), None);
    };
    let mut dirs = Vec::new();
    let mut files = Vec::new();
    for e in entries.flatten() {
        let p = e.path();
        if p.is_dir() {
            dirs.push(p);
        } else if p.is_file() {
            let name = e.file_name().to_string_lossy().to_lowercase();
            // Ignore top-level readme/license files when checking for a single wrapper folder.
            if !name.ends_with(".txt") && !name.ends_with(".md") {
                files.push(p);
            }
        }
    }
    if files.is_empty() && dirs.len() == 1 {
        let single = &dirs[0];
        let single_name = single
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();
        // Check if this single folder itself only contains another single folder (wrapper).
        if let Ok(inner) = std::fs::read_dir(single) {
            let mut inner_dirs = Vec::new();
            let mut inner_files = Vec::new();
            for ie in inner.flatten() {
                if ie.path().is_dir() {
                    inner_dirs.push(ie.path());
                } else {
                    inner_files.push(ie.path());
                }
            }
            if inner_files.is_empty() && inner_dirs.len() == 1 {
                let inner_name = inner_dirs[0]
                    .file_name()
                    .map(|s| s.to_string_lossy().to_lowercase())
                    .unwrap_or_default();
                // Do not unwrap `Windows` (folder-mod convention `ModName/Windows/...`).
                if inner_name != "windows" && inner_name != "scripts" && inner_name != "dlls" {
                    return (single.clone(), None);
                }
            }
        }
        return (single.clone(), Some(single_name));
    }
    (src_root.to_path_buf(), None)
}

/// Inspects a staged folder or file and builds a full install plan, including
/// mutually exclusive variant detection and `~notmods\<ModFolder>` layout.
pub fn build_install_plan(
    game: &GameLayout,
    src_path: &Path,
    default_mod_name: &str,
    install_folder: &str,
) -> InstallPlan {
    let paks_target = target_paks_dir(game, install_folder);
    let mod_folder = sanitize_folder_name(default_mod_name);

    let mut plan = InstallPlan {
        items: Vec::new(),
        variants: Vec::new(),
        has_ue4ss_mods: false,
        has_ue4ss_core: false,
    };

    if src_path.is_file() {
        let fname = src_path
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();
        if split_pak_name(&fname).is_some() {
            plan.items.push(StagedFile {
                src: src_path.to_path_buf(),
                dst_rel: format!("{paks_target}\\{mod_folder}\\{fname}"),
                variant_option_id: None,
            });
        } else if fname.to_lowercase().ends_with(".asi") {
            plan.items.push(StagedFile {
                src: src_path.to_path_buf(),
                dst_rel: format!("{}\\{fname}", game.bin_rel),
                variant_option_id: None,
            });
        }
        return plan;
    }

    let (work_root, unwrapped_name) = effective_root(src_path);
    let folder_name = unwrapped_name
        .filter(|n| {
            let low = n.to_lowercase();
            low != "~mods" && low != "~notmods" && low != "paks" && low != "stalker2" && low != "content"
        })
        .map(|n| sanitize_folder_name(&n))
        .unwrap_or_else(|| mod_folder.clone());

    // Check for mutually exclusive sibling variant folders at `work_root`.
    let mut top_pak_groups: BTreeMap<String, Vec<PathBuf>> = BTreeMap::new();
    if let Ok(entries) = std::fs::read_dir(&work_root) {
        for entry in entries.flatten() {
            let p = entry.path();
            if !p.is_dir() {
                continue;
            }
            let dname = entry.file_name().to_string_lossy().to_string();
            let dlow = dname.to_lowercase();
            if matches!(
                dlow.as_str(),
                "windows" | "~mods" | "~notmods" | "logicmods" | "stalker2" | "ue4ss" | "scripts"
            ) {
                continue;
            }
            let mut paks = Vec::new();
            for sub in WalkDir::new(&p).follow_links(false).into_iter().flatten() {
                if sub.file_type().is_file() {
                    let fnm = sub.file_name().to_string_lossy().to_string();
                    if split_pak_name(&fnm).is_some() {
                        paks.push(sub.path().to_path_buf());
                    }
                }
            }
            if !paks.is_empty() {
                top_pak_groups.insert(dname, paks);
            }
        }
    }

    // Two or more sibling folders are mutually exclusive variants if they touch overlapping asset keys
    // OR have identical pak filenames.
    let mut variant_dirs: HashSet<String> = HashSet::new();
    if top_pak_groups.len() >= 2 {
        let mut group_keys: HashMap<String, HashSet<String>> = HashMap::new();
        for (gname, files) in &top_pak_groups {
            let mut set = HashSet::new();
            for f in files {
                let ext = f
                    .extension()
                    .map(|e| e.to_string_lossy().to_lowercase())
                    .unwrap_or_default();
                let parsed = if ext == "utoc" {
                    read_utoc_index(f)
                } else if ext == "pak" {
                    read_pak_index(f)
                } else {
                    continue;
                };
                let (ak, _) = build_asset_keys(&parsed.files);
                for k in ak {
                    set.insert(k);
                }
                if let Some(stem) = f.file_name() {
                    set.insert(format!("__file:{}", stem.to_string_lossy().to_lowercase()));
                }
            }
            group_keys.insert(gname.clone(), set);
        }

        let names: Vec<String> = top_pak_groups.keys().cloned().collect();
        let mut has_overlap = false;
        'outer: for i in 0..names.len() {
            for j in (i + 1)..names.len() {
                if let (Some(a), Some(b)) = (group_keys.get(&names[i]), group_keys.get(&names[j])) {
                    if a.intersection(b).next().is_some() {
                        has_overlap = true;
                        break 'outer;
                    }
                }
            }
        }

        if has_overlap {
            let mut options = Vec::new();
            for (idx, name) in names.iter().enumerate() {
                variant_dirs.insert(name.clone());
                let opt_id = format!("opt_{idx}");
                let files = &top_pak_groups[name];
                options.push(ImportVariantOption {
                    id: opt_id.clone(),
                    label: name.clone(),
                    file_count: files.len(),
                });
                let base_dir = work_root.join(name);
                for f in files {
                    let rel = f
                        .strip_prefix(&base_dir)
                        .unwrap_or(f)
                        .to_string_lossy()
                        .replace('/', "\\");
                    plan.items.push(StagedFile {
                        src: f.clone(),
                        dst_rel: format!("{paks_target}\\{folder_name}\\{rel}"),
                        variant_option_id: Some(opt_id.clone()),
                    });
                }
            }
            if let Some(first) = options.first() {
                plan.variants.push(ImportVariantGroup {
                    id: "main_variant".to_string(),
                    label: default_mod_name.to_string(),
                    default_option_id: first.id.clone(),
                    options,
                });
            }
        }
    }

    for entry in WalkDir::new(&work_root).follow_links(false).into_iter().flatten() {
        if !entry.file_type().is_file() {
            continue;
        }
        let rel = entry
            .path()
            .strip_prefix(&work_root)
            .unwrap_or(entry.path())
            .to_string_lossy()
            .replace('/', "\\");
        let first_seg = rel.split('\\').next().unwrap_or("");
        if variant_dirs.contains(first_seg) {
            continue;
        }

        let fname = entry.file_name().to_string_lossy().to_string();
        let low = rel.to_lowercase();

        if low.ends_with("ue4ss.dll") {
            plan.has_ue4ss_core = true;
        }
        if let Some(pos) = low.find(r"ue4ss\mods\") {
            plan.has_ue4ss_mods = true;
            let sub = &rel[pos + r"ue4ss\mods\".len()..];
            plan.items.push(StagedFile {
                src: entry.path().to_path_buf(),
                dst_rel: format!("{}\\ue4ss\\Mods\\{sub}", game.bin_rel),
                variant_option_id: None,
            });
            continue;
        }
        if let Some(pos) = low.find(r"logicmods\") {
            let sub = &rel[pos + r"logicmods\".len()..];
            plan.items.push(StagedFile {
                src: entry.path().to_path_buf(),
                dst_rel: format!("{}\\{sub}", game.logic_rel),
                variant_option_id: None,
            });
            continue;
        }
        if let Some(pos) = low.find(r"~notmods\") {
            let sub = &rel[pos + r"~notmods\".len()..];
            plan.items.push(StagedFile {
                src: entry.path().to_path_buf(),
                dst_rel: format!("{paks_target}\\{sub}"),
                variant_option_id: None,
            });
            continue;
        }
        if let Some(pos) = low.find(r"~mods\") {
            let sub = &rel[pos + r"~mods\".len()..];
            plan.items.push(StagedFile {
                src: entry.path().to_path_buf(),
                dst_rel: format!("{paks_target}\\{sub}"),
                variant_option_id: None,
            });
            continue;
        }
        if split_pak_name(&fname).is_some() {
            plan.items.push(StagedFile {
                src: entry.path().to_path_buf(),
                dst_rel: format!("{paks_target}\\{folder_name}\\{rel}"),
                variant_option_id: None,
            });
            continue;
        }
        if fname.to_lowercase().ends_with(".asi") {
            plan.items.push(StagedFile {
                src: entry.path().to_path_buf(),
                dst_rel: format!("{}\\{fname}", game.bin_rel),
                variant_option_id: None,
            });
        }
    }

    plan
}

pub fn find_readme(root: &Path) -> String {
    if !root.is_dir() {
        return String::new();
    }
    let mut candidates: Vec<(usize, usize, PathBuf)> = Vec::new();
    for entry in WalkDir::new(root).follow_links(false).into_iter().flatten() {
        if !entry.file_type().is_file() {
            continue;
        }
        let ext = entry
            .path()
            .extension()
            .map(|e| e.to_string_lossy().to_lowercase())
            .unwrap_or_default();
        if ext != "txt" && ext != "md" {
            continue;
        }
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        if meta.len() < 10 || meta.len() > 200_000 {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_lowercase();
        if name.starts_with("enabled")
            || name.starts_with("mods")
            || name.starts_with("license")
            || name.starts_with("licence")
            || name.starts_with("changelog")
        {
            continue;
        }
        let prio = if name.contains("readme")
            || name.contains("описание")
            || name.contains("description")
            || name.contains("install")
        {
            0
        } else {
            1
        };
        candidates.push((prio, entry.path().to_string_lossy().len(), entry.path().to_path_buf()));
    }
    candidates.sort_by_key(|(p, l, _)| (*p, *l));
    if let Some((_, _, p)) = candidates.first() {
        if let Ok(text) = std::fs::read_to_string(p) {
            let trimmed = text.trim();
            if trimmed.len() > 2500 {
                return format!("{}…", &trimmed[..trimmed.floor_char_boundary(2500)]);
            }
            return trimmed.to_string();
        }
    }
    String::new()
}

fn name_squash(s: &str) -> String {
    s.to_lowercase()
        .chars()
        .filter(|c| c.is_alphanumeric())
        .collect()
}

pub fn is_similar_name(a: &str, b: &str) -> bool {
    let sa = name_squash(a);
    let sb = name_squash(b);
    if sa.is_empty() || sb.is_empty() {
        return false;
    }
    if sa == sb || sa.contains(&sb) || sb.contains(&sa) {
        return true;
    }
    let prefix_len = sa.chars().zip(sb.chars()).take_while(|(x, y)| x == y).count();
    prefix_len >= 5
}

/// Builds an `ImportPreview` for a single archive, folder, or mod file.
#[allow(clippy::too_many_arguments)]
pub fn build_import_preview(
    game: &GameLayout,
    source_path: &Path,
    temp_base: &Path,
    install_folder: &str,
    existing_mods: &[ModRecord],
    mod_states: &HashMap<String, ModState>,
    contents_cache: &HashMap<String, UnitContents>,
) -> Result<ImportPreview> {
    let file_name = source_path
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_default();
    let parsed = parse_archive_name(&file_name);

    let ext = source_path
        .extension()
        .map(|e| e.to_string_lossy().to_lowercase())
        .unwrap_or_default();
    let is_archive = source_path.is_file() && matches!(ext.as_str(), "zip" | "7z" | "rar");

    let (work_dir, cleanup) = if is_archive {
        let d = temp_base.join(format!("prev_{}", uuid::Uuid::new_v4().simple()));
        expand_mod_archive(source_path, &d)?;
        (d, true)
    } else {
        (source_path.to_path_buf(), false)
    };

    let plan = build_install_plan(game, &work_dir, &parsed.name, install_folder);
    let readme = find_readme(&work_dir);

    // Filter items by default variant selection for conflict checking.
    let default_opts: HashSet<&str> = plan
        .variants
        .iter()
        .map(|v| v.default_option_id.as_str())
        .collect();
    let active_items: Vec<&StagedFile> = plan
        .items
        .iter()
        .filter(|it| match &it.variant_option_id {
            None => true,
            Some(opt) => default_opts.contains(opt.as_str()),
        })
        .collect();

    // Collect asset keys from staged pak/utoc files.
    let mut staged_keys: HashSet<String> = HashSet::new();
    let mut staged_unit_keys: HashSet<String> = HashSet::new();
    let mut target_dirs: HashSet<String> = HashSet::new();

    for it in &active_items {
        if let Some(parent) = Path::new(&it.dst_rel).parent() {
            target_dirs.insert(parent.to_string_lossy().to_string());
        }
        let fnm = Path::new(&it.dst_rel)
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();
        let dir = Path::new(&it.dst_rel)
            .parent()
            .map(|d| d.to_string_lossy().to_string())
            .unwrap_or_default();
        if let Some(pn) = split_pak_name(&fnm) {
            staged_unit_keys.insert(format!("pak:{dir}\\{}", pn.stem).to_lowercase());
            let parsed_idx = if pn.ext == "utoc" {
                read_utoc_index(&it.src)
            } else if pn.ext == "pak" {
                read_pak_index(&it.src)
            } else {
                continue;
            };
            let (ak, _) = build_asset_keys(&parsed_idx.files);
            for k in ak {
                staged_keys.insert(k);
            }
        }
    }

    // Detect existing mod match (update) and conflicts against installed mods.
    let mut existing_mod_id = None;
    let mut existing_mod_name = None;
    let mut similar_name = false;

    for m in existing_mods {
        if m.units.iter().any(|u| staged_unit_keys.contains(u)) {
            existing_mod_id = Some(m.id.clone());
            existing_mod_name = Some(m.name.clone());
            similar_name = is_similar_name(&parsed.name, &m.name);
            break;
        }
    }

    let mut conflicts = Vec::new();
    if !staged_keys.is_empty() {
        for m in existing_mods {
            if existing_mod_id.as_deref() == Some(m.id.as_str()) {
                continue;
            }
            let mut common = Vec::new();
            for ukey in &m.units {
                if let Some(c) = contents_cache.get(ukey) {
                    let (ak, ap) = build_asset_keys(&c.files);
                    for (k, p) in ak.into_iter().zip(ap.into_iter()) {
                        if staged_keys.contains(&k) {
                            common.push(p);
                        }
                    }
                }
            }
            if !common.is_empty() {
                common.sort();
                common.dedup();
                let st = mod_states.get(&m.id).copied().unwrap_or(ModState::Off);
                let active = matches!(st, ModState::On | ModState::Partial);
                conflicts.push(ImportConflict {
                    mod_id: m.id.clone(),
                    mod_name: m.name.clone(),
                    active,
                    common_files: common,
                });
            }
        }
    }
    conflicts.sort_by(|a, b| b.active.cmp(&a.active).then_with(|| b.common_files.len().cmp(&a.common_files.len())));

    let mut target_summary: Vec<String> = target_dirs.into_iter().collect();
    target_summary.sort();

    if cleanup {
        let _ = std::fs::remove_dir_all(&work_dir);
    }

    Ok(ImportPreview {
        source_path: source_path.to_string_lossy().to_string(),
        archive_name: file_name,
        suggested_name: parsed.name,
        version: parsed.version,
        url: parsed.url,
        readme,
        file_count: active_items.len(),
        has_ue4ss_mods: plan.has_ue4ss_mods,
        has_ue4ss_core: plan.has_ue4ss_core,
        target_summary,
        conflicts,
        variants: plan.variants,
        existing_mod_id,
        existing_mod_name,
        similar_name,
    })
}

/// Copies planned files into the game directory (optionally appending `.disabled`).
pub fn apply_install(
    game: &GameLayout,
    items: &[StagedFile],
    selected_variants: &HashSet<String>,
    disabled: bool,
) -> Result<Vec<String>> {
    let mut installed_rels = Vec::new();
    for item in items {
        if let Some(opt) = &item.variant_option_id {
            if !selected_variants.is_empty() && !selected_variants.contains(opt) {
                continue;
            }
        }
        let mut dst_rel = item.dst_rel.clone();
        if disabled && !dst_rel.to_lowercase().ends_with(".disabled") {
            dst_rel.push_str(".disabled");
        }
        let abs = game.abs_in(&dst_rel);
        if let Some(parent) = abs.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::copy(&item.src, &abs)?;
        installed_rels.push(item.dst_rel.clone());
    }
    Ok(installed_rels)
}
