use crate::error::{friendly_io_error, Result, S2mmError};
use crate::models::{DiskUnit, GameLayout, ModRecord, UnitKind};
use crate::scanner::{read_mods_txt, write_mods_txt};
use once_cell::sync::Lazy;
use regex::Regex;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

static STEM_BASE_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?i)(_\d+)?_p$").unwrap());
static STEM_NUM_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?i)_(\d+)_p$").unwrap());
static STEM_P_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?i)_p$").unwrap());

enum UndoOp {
    Move { from: PathBuf, to: PathBuf },
    Text { path: PathBuf, old: String },
}

fn undo_ops(ops: Vec<UndoOp>) {
    for op in ops.into_iter().rev() {
        match op {
            UndoOp::Move { from, to } => {
                let _ = std::fs::rename(&to, &from);
            }
            UndoOp::Text { path, old } => {
                let _ = std::fs::write(&path, old);
            }
        }
    }
}

fn move_file_safe(from: &Path, to: &Path, ops: &mut Vec<UndoOp>) -> Result<()> {
    if to.exists() {
        let name = to
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();
        return Err(S2mmError::FileExists(name));
    }
    std::fs::rename(from, to).map_err(|e| {
        let fname = from
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();
        friendly_io_error(&e, &fname)
    })?;
    ops.push(UndoOp::Move {
        from: from.to_path_buf(),
        to: to.to_path_buf(),
    });
    Ok(())
}

fn set_unit_state(game: &GameLayout, unit: &DiskUnit, on: bool, ops: &mut Vec<UndoOp>) -> Result<()> {
    if unit.kind == UnitKind::Ue4ss {
        let mt_path = game.abs_in(&unit.ue4ss_mods_txt);
        let dir_abs = game.abs_in(&unit.dir);
        let en = dir_abs.join("enabled.txt");
        let en_off = dir_abs.join("enabled.txt.disabled");
        let mut mt = read_mods_txt(&mt_path);
        let old = if mt.exists {
            std::fs::read_to_string(&mt_path).unwrap_or_default()
        } else {
            String::new()
        };
        let key = unit.ue4ss_name.to_lowercase();
        let mut changed_txt = false;

        if on {
            if en_off.is_file() {
                move_file_safe(&en_off, &en, ops)?;
            }
            if let Some((idx, name, val)) = mt.map.get(&key).cloned() {
                if val != "1" {
                    mt.lines[idx] = format!("{name} : 1");
                    changed_txt = true;
                }
            } else if !en.is_file() {
                let line = format!("{} : 1", unit.ue4ss_name);
                let mut insert_at = mt.lines.len();
                for (i, l) in mt.lines.iter().enumerate() {
                    let low = l.trim_start().to_lowercase();
                    if (low.starts_with(';') && low.contains("keybinds"))
                        || low.starts_with("keybinds")
                    {
                        insert_at = i;
                        break;
                    }
                }
                while insert_at > 0
                    && insert_at == mt.lines.len()
                    && mt.lines[insert_at - 1].is_empty()
                {
                    insert_at -= 1;
                }
                mt.lines.insert(insert_at, line);
                changed_txt = true;
            }
        } else {
            if en.is_file() {
                move_file_safe(&en, &en_off, ops)?;
            }
            if let Some((idx, name, val)) = mt.map.get(&key).cloned() {
                if val != "0" {
                    mt.lines[idx] = format!("{name} : 0");
                    changed_txt = true;
                }
            }
        }

        if changed_txt {
            ops.push(UndoOp::Text {
                path: mt_path.clone(),
                old,
            });
            write_mods_txt(&mt_path, &mt)?;
        }
        return Ok(());
    }

    for f in &unit.files {
        if on && f.disabled {
            move_file_safe(&game.abs_in(&f.disk_rel), &game.abs_in(&f.rel), ops)?;
        } else if !on && !f.disabled {
            move_file_safe(
                &game.abs_in(&f.disk_rel),
                &game.abs_in(&format!("{}.disabled", f.rel)),
                ops,
            )?;
        }
    }
    Ok(())
}

/// Enables or disables all disk units belonging to a mod with transactional rollback on error.
pub fn set_mod_state(
    game: &GameLayout,
    mod_rec: &ModRecord,
    disk_units: &BTreeMap<String, DiskUnit>,
    on: bool,
) -> Result<()> {
    let units: Vec<&DiskUnit> = mod_rec
        .units
        .iter()
        .filter_map(|k| disk_units.get(k))
        .collect();
    if units.is_empty() {
        return Err(S2mmError::FilesMissing);
    }
    let mut ops = Vec::new();
    for u in units {
        if let Err(e) = set_unit_state(game, u, on, &mut ops) {
            undo_ops(ops);
            return Err(e);
        }
    }
    Ok(())
}

pub fn stem_base(stem: &str) -> String {
    STEM_BASE_RX.replace(stem, "").into_owned()
}

pub fn stem_number(stem: &str) -> i32 {
    if let Some(caps) = STEM_NUM_RX.captures(stem) {
        return caps[1].parse::<i32>().unwrap_or(0);
    }
    if STEM_P_RX.is_match(stem) {
        return 0;
    }
    -1
}

/// Renames a mod's `.pak/.utoc/.ucas` files to `_N_P` so it loads after all conflicting mods.
pub fn make_mod_top_priority(
    game: &GameLayout,
    mod_rec: &mut ModRecord,
    disk_units: &BTreeMap<String, DiskUnit>,
    other_unit_keys: &[String],
) -> Result<i32> {
    let pak_units: Vec<&DiskUnit> = mod_rec
        .units
        .iter()
        .filter_map(|k| disk_units.get(k))
        .filter(|u| u.kind == UnitKind::Pak)
        .collect();
    if pak_units.is_empty() {
        return Err(S2mmError::NoPakFiles);
    }
    let other_units: Vec<&DiskUnit> = other_unit_keys
        .iter()
        .filter_map(|k| disk_units.get(k))
        .filter(|u| u.kind == UnitKind::Pak)
        .collect();
    if other_units.is_empty() {
        return Err(S2mmError::NoConflicts);
    }

    let max_n = other_units
        .iter()
        .map(|u| stem_number(&u.label))
        .max()
        .unwrap_or(0);
    let target = max_n.max(0) + 1;

    let mut ops = Vec::new();
    let mut renames: Vec<(String, String)> = Vec::new();

    for u in pak_units {
        let new_stem = format!("{}_{}_P", stem_base(&u.label), target);
        if new_stem == u.label {
            continue;
        }
        let new_key = format!("pak:{}\\{}", u.dir, new_stem).to_lowercase();
        for f in &u.files {
            let ext = Path::new(&f.rel)
                .extension()
                .map(|e| e.to_string_lossy().to_string())
                .unwrap_or_default();
            let new_rel = format!("{}\\{}.{}", u.dir, new_stem, ext);
            let new_disk = if f.disabled {
                format!("{new_rel}.disabled")
            } else {
                new_rel
            };
            if let Err(e) = move_file_safe(&game.abs_in(&f.disk_rel), &game.abs_in(&new_disk), &mut ops) {
                undo_ops(ops);
                return Err(e);
            }
        }
        renames.push((u.key.clone(), new_key));
    }

    for k in &mut mod_rec.units {
        for (old_k, new_k) in &renames {
            if k == old_k {
                *k = new_k.clone();
            }
        }
    }
    mod_rec.updated = chrono::Local::now().format("%Y-%m-%dT%H:%M:%S").to_string();
    Ok(target)
}

/// Sends all files belonging to a mod to the OS Recycle Bin / Trash.
pub fn delete_mod_to_trash(
    game: &GameLayout,
    mod_rec: &ModRecord,
    disk_units: &BTreeMap<String, DiskUnit>,
) -> Result<()> {
    let mut paths_to_trash: Vec<PathBuf> = Vec::new();
    for key in &mod_rec.units {
        if let Some(u) = disk_units.get(key) {
            if u.kind == UnitKind::Ue4ss {
                let abs = game.abs_in(&u.dir);
                if abs.exists() {
                    paths_to_trash.push(abs);
                }
            } else {
                for f in &u.files {
                    let abs = game.abs_in(&f.disk_rel);
                    if abs.exists() {
                        paths_to_trash.push(abs);
                    }
                }
            }
        }
    }
    if !paths_to_trash.is_empty() {
        trash::delete_all(&paths_to_trash)
            .map_err(|e| S2mmError::Other(format!("Failed to move files to Recycle Bin: {e}")))?;
    }
    Ok(())
}

/// Creates a full backup copy of `~mods`, `LogicMods`, and `ue4ss/Mods`.
pub fn create_full_backup(game: &GameLayout, backup_root: &Path) -> Result<PathBuf> {
    let stamp = chrono::Local::now().format("%Y-%m-%d_%H-%M-%S").to_string();
    let dst = backup_root.join(format!("Full_{stamp}"));
    std::fs::create_dir_all(&dst)?;

    let folders = [
        game.mods_rel.clone(),
        game.notmods_rel.clone(),
        game.logic_rel.clone(),
        format!(r"{}\ue4ss\Mods", game.bin_rel),
    ];

    for rel in folders {
        let src = game.abs_in(&rel);
        if !src.is_dir() {
            continue;
        }
        let target = dst.join(&rel);
        copy_dir_recursive(&src, &target)?;
    }

    Ok(dst)
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in walkdir::WalkDir::new(src).follow_links(false).into_iter().flatten() {
        let rel = entry.path().strip_prefix(src).unwrap_or(entry.path());
        if rel.as_os_str().is_empty() {
            continue;
        }
        let out = dst.join(rel);
        if entry.file_type().is_dir() {
            std::fs::create_dir_all(&out)?;
        } else if entry.file_type().is_file() {
            if let Some(parent) = out.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::copy(entry.path(), &out)?;
        }
    }
    Ok(())
}
