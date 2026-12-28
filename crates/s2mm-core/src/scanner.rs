use crate::models::{DiskUnit, GameLayout, ModState, UnitFile, UnitKind};
use chrono::{DateTime, Utc};
use once_cell::sync::Lazy;
use regex::Regex;
use std::collections::BTreeMap;
use std::path::Path;
use walkdir::WalkDir;

pub const UE4SS_BUILTIN: &[&str] = &[
    "actordumpermod",
    "bpml_genericfunctions",
    "bpmodloadermod",
    "cheatmanagerenablermod",
    "consolecommandsmod",
    "consoleenablermod",
    "jsbluaprofilermod",
    "keybinds",
    "linetracemod",
    "splitscreenmod",
    "shared",
];

pub const PROXY_DLLS: &[&str] = &[
    "dxgi.dll",
    "d3d11.dll",
    "d3d12.dll",
    "d3d9.dll",
    "dinput8.dll",
    "winmm.dll",
    "version.dll",
    "dsound.dll",
    "wininet.dll",
    "winhttp.dll",
    "nvngx.dll",
    "xinput1_3.dll",
    "xinput1_4.dll",
    "dwmapi.dll",
    "opengl32.dll",
];

static PAK_NAME_RX: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"(?i)^(?P<stem>.+)\.(?P<ext>pak|utoc|ucas|sig)(?P<dis>\.disabled)?$").unwrap());
static ASI_NAME_RX: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"(?i)^(?P<stem>.+)\.asi(?P<dis>\.disabled)?$").unwrap());
static MODS_TXT_RX: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"^\s*([^:;#]+?)\s*:\s*([01])\s*$").unwrap());
static PAK_PRIO_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?i)_(\d+)_p$").unwrap());
static PAK_P_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?i)_p$").unwrap());
static PAK_CHUNK_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?i)^pakchunk\d+(_s\d+)?-").unwrap());

pub struct PakNameParts {
    pub stem: String,
    pub ext: String,
    pub ext_raw: String,
    pub disabled: bool,
}

pub fn split_pak_name(name: &str) -> Option<PakNameParts> {
    let caps = PAK_NAME_RX.captures(name)?;
    let ext_raw = caps.name("ext")?.as_str().to_string();
    Some(PakNameParts {
        stem: caps.name("stem")?.as_str().to_string(),
        ext: ext_raw.to_lowercase(),
        ext_raw,
        disabled: caps.name("dis").is_some(),
    })
}

pub fn rel_in(root: &Path, abs: &Path) -> String {
    let r = root.to_string_lossy().trim_end_matches(['\\', '/']).to_string();
    let a = abs.to_string_lossy().to_string();
    let stripped = if a.len() >= r.len() && a[..r.len()].eq_ignore_ascii_case(&r) {
        &a[r.len()..]
    } else {
        &a
    };
    stripped.trim_start_matches(['\\', '/']).replace('/', "\\")
}

pub fn join_rel(a: &str, b: &str) -> String {
    if a.is_empty() {
        return b.to_string();
    }
    if b.is_empty() {
        return a.to_string();
    }
    format!(
        "{}\\{}",
        a.trim_end_matches(['\\', '/']),
        b.trim_start_matches(['\\', '/'])
    )
}

fn new_unit(kind: UnitKind, key: String, label: String, dir: String) -> DiskUnit {
    DiskUnit {
        key,
        kind,
        label,
        dir,
        files: Vec::new(),
        extras: Vec::new(),
        state: ModState::Off,
        size: 0,
        mtime: None,
        ctime: None,
        pak_rel: String::new(),
        ue4ss_name: String::new(),
        ue4ss_mods_txt: String::new(),
        warn: String::new(),
        product: String::new(),
    }
}

fn add_unit_file(
    unit: &mut DiskUnit,
    canon_rel: String,
    ext: String,
    disabled: bool,
    size: u64,
    mtime: DateTime<Utc>,
    ctime: Option<DateTime<Utc>>,
) {
    if let Some(ct) = ctime {
        if unit.ctime.is_none_or(|cur| ct < cur) {
            unit.ctime = Some(ct);
        }
    }
    for f in &mut unit.files {
        if f.rel.eq_ignore_ascii_case(&canon_rel) {
            if !disabled {
                f.disabled = false;
                f.disk_rel = canon_rel;
            }
            unit.warn = "dup".to_string();
            return;
        }
    }
    let disk_rel = if disabled {
        format!("{canon_rel}.disabled")
    } else {
        canon_rel.clone()
    };
    unit.files.push(UnitFile {
        rel: canon_rel,
        disk_rel,
        ext,
        disabled,
        size,
        mtime,
    });
    unit.size += size;
    if unit.mtime.is_none_or(|cur| mtime > cur) {
        unit.mtime = Some(mtime);
    }
}

pub struct Ue4ssInfo {
    pub present: bool,
    pub mods_rel: String,
    pub proxy_rel: String,
    pub proxy_disabled: bool,
}

pub fn get_ue4ss_info(game: &GameLayout) -> Ue4ssInfo {
    let bin = game.abs_in(&game.bin_rel);
    let mut info = Ue4ssInfo {
        present: false,
        mods_rel: String::new(),
        proxy_rel: String::new(),
        proxy_disabled: false,
    };
    if !bin.is_dir() {
        return info;
    }
    let new_layout = bin.join(r"ue4ss\UE4SS.dll").is_file();
    let old_layout = bin.join("UE4SS.dll").is_file();
    if !(new_layout || old_layout) {
        if bin.join(r"ue4ss\Mods").is_dir() {
            info.mods_rel = join_rel(&game.bin_rel, r"ue4ss\Mods");
        }
        return info;
    }
    info.present = true;
    info.mods_rel = if new_layout {
        join_rel(&game.bin_rel, r"ue4ss\Mods")
    } else {
        join_rel(&game.bin_rel, "Mods")
    };
    for p in ["dwmapi.dll", "xinput1_3.dll"] {
        if bin.join(p).is_file() {
            info.proxy_rel = join_rel(&game.bin_rel, p);
            info.proxy_disabled = false;
            break;
        }
        if bin.join(format!("{p}.disabled")).is_file() {
            info.proxy_rel = join_rel(&game.bin_rel, p);
            info.proxy_disabled = true;
            break;
        }
    }
    info
}

pub struct ModsTxt {
    pub exists: bool,
    pub lines: Vec<String>,
    pub map: BTreeMap<String, (usize, String, String)>,
    pub newline: String,
}

pub fn read_mods_txt(path: &Path) -> ModsTxt {
    let mut res = ModsTxt {
        exists: false,
        lines: Vec::new(),
        map: BTreeMap::new(),
        newline: "\r\n".to_string(),
    };
    let Ok(raw) = std::fs::read_to_string(path) else {
        return res;
    };
    res.exists = true;
    let text = raw.strip_prefix('\u{feff}').unwrap_or(&raw);
    if !text.contains("\r\n") {
        res.newline = "\n".to_string();
    }
    let normalized = text.replace("\r\n", "\n");
    for (i, line) in normalized.split('\n').enumerate() {
        res.lines.push(line.to_string());
        if let Some(caps) = MODS_TXT_RX.captures(line) {
            let name = caps[1].to_string();
            let val = caps[2].to_string();
            res.map.insert(name.to_lowercase(), (i, name, val));
        }
    }
    res
}

pub fn write_mods_txt(path: &Path, mt: &ModsTxt) -> std::io::Result<()> {
    let text = mt.lines.join(&mt.newline);
    std::fs::write(path, text)
}

fn meta_times(meta: &std::fs::Metadata) -> (DateTime<Utc>, Option<DateTime<Utc>>) {
    let mtime = meta
        .modified()
        .map(DateTime::<Utc>::from)
        .unwrap_or_else(|_| Utc::now());
    let ctime = meta.created().ok().map(DateTime::<Utc>::from);
    (mtime, ctime)
}

pub fn get_disk_units(game: &GameLayout) -> BTreeMap<String, DiskUnit> {
    let mut units: BTreeMap<String, DiskUnit> = BTreeMap::new();
    let root = Path::new(&game.root);

    // 1) .pak / .utoc / .ucas / .sig mods
    let paks_abs = game.abs_in(&game.paks_rel);
    if paks_abs.is_dir() {
        let mut pak_files = Vec::new();
        for sub in ["~mods", "~notmods", "LogicMods"] {
            let d = paks_abs.join(sub);
            if d.is_dir() {
                for entry in WalkDir::new(&d).follow_links(false).into_iter().flatten() {
                    if entry.file_type().is_file() {
                        pak_files.push(entry.path().to_path_buf());
                    }
                }
            }
        }
        // Loose _P mods placed directly in Paks directory.
        if let Ok(entries) = std::fs::read_dir(&paks_abs) {
            for entry in entries.flatten() {
                let p = entry.path();
                if p.is_file() {
                    let name = entry.file_name().to_string_lossy().to_string();
                    if let Some(pn) = split_pak_name(&name) {
                        if PAK_P_RX.is_match(&pn.stem) && !PAK_CHUNK_RX.is_match(&pn.stem) {
                            pak_files.push(p);
                        }
                    }
                }
            }
        }

        for f in pak_files {
            let Some(file_name) = f.file_name().map(|s| s.to_string_lossy().to_string()) else {
                continue;
            };
            let Some(pn) = split_pak_name(&file_name) else {
                continue;
            };
            let Some(parent) = f.parent() else {
                continue;
            };
            let rel_dir = rel_in(root, parent);
            let key = format!("pak:{}\\{}", rel_dir, pn.stem).to_lowercase();
            let unit = units
                .entry(key.clone())
                .or_insert_with(|| new_unit(UnitKind::Pak, key, pn.stem.clone(), rel_dir.clone()));
            if let Ok(meta) = std::fs::metadata(&f) {
                let (mtime, ctime) = meta_times(&meta);
                let canon_rel = format!("{rel_dir}\\{}.{}", pn.stem, pn.ext_raw);
                add_unit_file(unit, canon_rel, pn.ext, pn.disabled, meta.len(), mtime, ctime);
            }
        }

        for u in units.values_mut() {
            if u.kind == UnitKind::Pak {
                for f in &u.files {
                    if f.ext == "pak" {
                        u.pak_rel = f.rel.clone();
                    }
                }
                if u.pak_rel.is_empty() && u.warn.is_empty() {
                    u.warn = "nopak".to_string();
                }
            }
        }
    }

    // 2) Binaries: UE4SS, ASI, proxy DLLs
    let bin_abs = game.abs_in(&game.bin_rel);
    if bin_abs.is_dir() {
        let ue = get_ue4ss_info(game);
        if ue.present && !ue.proxy_rel.is_empty() {
            let key = format!("ue4ss-core:{}", game.bin_rel.to_lowercase());
            let mut u = new_unit(UnitKind::Ue4ssCore, key.clone(), "UE4SS".into(), game.bin_rel.clone());
            let disk_rel = if ue.proxy_disabled {
                format!("{}.disabled", ue.proxy_rel)
            } else {
                ue.proxy_rel.clone()
            };
            let full = game.abs_in(&disk_rel);
            if let Ok(meta) = std::fs::metadata(&full) {
                let (mtime, ctime) = meta_times(&meta);
                add_unit_file(&mut u, ue.proxy_rel.clone(), "dll".into(), ue.proxy_disabled, meta.len(), mtime, ctime);
                units.insert(key, u);
            }
        }

        // UE4SS Lua/C++ mods
        if !ue.mods_rel.is_empty() {
            let mods_abs = game.abs_in(&ue.mods_rel);
            if mods_abs.is_dir() {
                let mt = read_mods_txt(&mods_abs.join("mods.txt"));
                if let Ok(entries) = std::fs::read_dir(&mods_abs) {
                    for entry in entries.flatten() {
                        let d = entry.path();
                        if !d.is_dir() {
                            continue;
                        }
                        let dname = entry.file_name().to_string_lossy().to_string();
                        let dlow = dname.to_lowercase();
                        if UE4SS_BUILTIN.contains(&dlow.as_str()) {
                            continue;
                        }
                        let has_code = d.join(r"Scripts\main.lua").is_file()
                            || d.join(r"scripts\main.lua").is_file()
                            || d.join(r"dlls\main.dll").is_file()
                            || d.join("enabled.txt").is_file()
                            || d.join("enabled.txt.disabled").is_file()
                            || mt.map.contains_key(&dlow);
                        if !has_code {
                            continue;
                        }
                        let rel = rel_in(root, &d);
                        let key = format!("ue4ss:{rel}").to_lowercase();
                        let mut u = new_unit(UnitKind::Ue4ss, key.clone(), dname.clone(), rel.clone());
                        u.ue4ss_name = dname;
                        u.ue4ss_mods_txt = join_rel(&ue.mods_rel, "mods.txt");
                        if let Ok(dm) = std::fs::metadata(&d) {
                            u.ctime = dm.created().ok().map(DateTime::<Utc>::from);
                        }
                        for x in WalkDir::new(&d).follow_links(false).into_iter().flatten() {
                            if x.file_type().is_file() {
                                if let Ok(xm) = x.metadata() {
                                    u.size += xm.len();
                                    let (mt_x, _) = meta_times(&xm);
                                    if u.mtime.is_none_or(|cur| mt_x > cur) {
                                        u.mtime = Some(mt_x);
                                    }
                                }
                                u.extras.push(rel_in(root, x.path()));
                            }
                        }
                        let mut on = mt.map.get(&dlow).is_some_and(|(_, _, v)| v == "1");
                        if d.join("enabled.txt").is_file() {
                            on = true;
                        }
                        u.state = if on { ModState::On } else { ModState::Off };
                        if !ue.present {
                            u.warn = "noue4ss".to_string();
                        } else if ue.proxy_disabled {
                            u.warn = "ue4ssoff".to_string();
                        }
                        units.insert(key, u);
                    }
                }
            }
        }

        // ASI plugins
        for sub in ["", "plugins", "scripts"] {
            let d = if sub.is_empty() {
                bin_abs.clone()
            } else {
                bin_abs.join(sub)
            };
            if !d.is_dir() {
                continue;
            }
            if let Ok(entries) = std::fs::read_dir(&d) {
                for entry in entries.flatten() {
                    let f = entry.path();
                    if !f.is_file() {
                        continue;
                    }
                    let fname = entry.file_name().to_string_lossy().to_string();
                    let Some(caps) = ASI_NAME_RX.captures(&fname) else {
                        continue;
                    };
                    let stem = caps["stem"].to_string();
                    let disabled = caps.name("dis").is_some();
                    let rel_dir = rel_in(root, &d);
                    let key = format!("asi:{rel_dir}\\{stem}").to_lowercase();
                    let unit = units
                        .entry(key.clone())
                        .or_insert_with(|| new_unit(UnitKind::Asi, key, stem.clone(), rel_dir.clone()));
                    if let Ok(meta) = std::fs::metadata(&f) {
                        let (mtime, ctime) = meta_times(&meta);
                        add_unit_file(
                            unit,
                            format!("{rel_dir}\\{stem}.asi"),
                            "asi".into(),
                            disabled,
                            meta.len(),
                            mtime,
                            ctime,
                        );
                    }
                }
            }
        }

        // Known proxy DLLs (simple filename heuristic without heavy PE parsing)
        if let Ok(entries) = std::fs::read_dir(&bin_abs) {
            for entry in entries.flatten() {
                let f = entry.path();
                if !f.is_file() {
                    continue;
                }
                let fname = entry.file_name().to_string_lossy().to_string();
                let lower = fname.to_lowercase();
                let (base_name, disabled) = match lower.strip_suffix(".disabled") {
                    Some(b) => (b, true),
                    None => (lower.as_str(), false),
                };
                if !PROXY_DLLS.contains(&base_name) {
                    continue;
                }
                let raw_name = fname
                    .strip_suffix(".disabled")
                    .or_else(|| fname.strip_suffix(".DISABLED"))
                    .unwrap_or(&fname);
                let rel = join_rel(&game.bin_rel, raw_name);
                if ue.present && !ue.proxy_rel.is_empty() && rel.eq_ignore_ascii_case(&ue.proxy_rel) {
                    continue;
                }
                // Detect well-known tools by companion config/log files
                let product = detect_dll_product(&bin_abs, base_name);
                if product.is_empty() {
                    continue;
                }
                let key = format!("dll:{rel}").to_lowercase();
                let mut u = new_unit(UnitKind::Dll, key.clone(), product.clone(), game.bin_rel.clone());
                u.product = product;
                if let Ok(meta) = std::fs::metadata(&f) {
                    let (mtime, ctime) = meta_times(&meta);
                    add_unit_file(&mut u, rel, "dll".into(), disabled, meta.len(), mtime, ctime);
                }
                for extra in ["ReShade.ini", "ReShade.log", "OptiScaler.ini", "OptiScaler.log"] {
                    if bin_abs.join(extra).is_file() {
                        u.extras.push(join_rel(&game.bin_rel, extra));
                    }
                }
                units.insert(key, u);
            }
        }
    }

    // Compute state for non-UE4SS units
    for u in units.values_mut() {
        if u.kind == UnitKind::Ue4ss {
            continue;
        }
        let on = u.files.iter().filter(|f| !f.disabled).count();
        let off = u.files.iter().filter(|f| f.disabled).count();
        u.state = if on > 0 && off == 0 {
            ModState::On
        } else if on == 0 {
            ModState::Off
        } else {
            ModState::Partial
        };
    }

    units
}

fn detect_dll_product(bin_abs: &Path, dll_lower: &str) -> String {
    if (dll_lower == "dxgi.dll" || dll_lower == "d3d11.dll" || dll_lower == "d3d12.dll")
        && bin_abs.join("ReShade.ini").is_file()
    {
        return "ReShade".into();
    }
    if bin_abs.join("OptiScaler.ini").is_file()
        && matches!(dll_lower, "dxgi.dll" | "winmm.dll" | "version.dll" | "dbghelp.dll" | "nvngx.dll")
    {
        return "OptiScaler".into();
    }
    if dll_lower == "dinput8.dll" || dll_lower == "winmm.dll" {
        if bin_abs.join("plugins").is_dir() || bin_abs.join("scripts").is_dir() {
            return "Ultimate ASI Loader".into();
        }
    }
    String::new()
}

pub fn get_pak_priority(stem: &str) -> i32 {
    if let Some(caps) = PAK_PRIO_RX.captures(stem) {
        if let Ok(n) = caps[1].parse::<i32>() {
            if n >= 1 {
                return 100 * (n + 1);
            }
        }
        return 100;
    }
    if PAK_P_RX.is_match(stem) {
        return 100;
    }
    0
}

pub fn get_pak_sort_path(game: &GameLayout, unit: &DiskUnit) -> String {
    let mut p = if unit.pak_rel.is_empty() {
        unit.key.clone()
    } else {
        unit.pak_rel.clone()
    };
    let prefix = format!("{}\\", game.paks_rel);
    if p.len() >= prefix.len() && p[..prefix.len()].eq_ignore_ascii_case(&prefix) {
        p = p[prefix.len()..].to_string();
    }
    p.replace('\\', "/").to_lowercase()
}

pub fn compare_pak_order(game: &GameLayout, a: &DiskUnit, b: &DiskUnit) -> std::cmp::Ordering {
    let pa = get_pak_priority(&a.label);
    let pb = get_pak_priority(&b.label);
    if pa != pb {
        return pa.cmp(&pb);
    }
    get_pak_sort_path(game, a).cmp(&get_pak_sort_path(game, b))
}
