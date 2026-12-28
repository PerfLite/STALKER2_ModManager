use crate::classify::compute_area_stats;
use crate::error::Result;
use crate::models::{Db, DiskUnit, GameLayout, ModRecord, UnitContents, UnitKind};
use crate::pak::{read_pak_index, read_utoc_index};
use sha1::{Digest, Sha1};
use std::path::{Path, PathBuf};

pub fn default_data_dir() -> PathBuf {
    if let Some(local) = dirs::data_local_dir() {
        return local.join("STALKER2ModManager");
    }
    PathBuf::from(".").join("STALKER2ModManager")
}

pub fn db_path(data_dir: &Path) -> PathBuf {
    data_dir.join("mods.json")
}

pub fn cache_dir(data_dir: &Path) -> PathBuf {
    data_dir.join("cache")
}

pub fn backup_root(data_dir: &Path) -> PathBuf {
    data_dir.join("Backups")
}

pub fn temp_root(data_dir: &Path) -> PathBuf {
    data_dir.join("tmp")
}

pub fn load_db(data_dir: &Path) -> Db {
    let _ = std::fs::create_dir_all(data_dir);
    let path = db_path(data_dir);
    let bak = data_dir.join("mods.json.bak");

    let try_read = |p: &Path| -> Option<Db> {
        let raw = std::fs::read_to_string(p).ok()?;
        let raw = raw.strip_prefix('\u{feff}').unwrap_or(&raw);
        let mut db: Db = serde_json::from_str(raw).ok()?;
        for m in &mut db.mods {
            m.units = m.units.iter().map(|u| u.to_lowercase()).collect();
        }
        if db.settings.lang != "ru" && db.settings.lang != "en" {
            db.settings.lang = "ru".to_string();
        }
        if db.settings.sort.is_empty() {
            db.settings.sort = "name".to_string();
        }
        Some(db)
    };

    if let Some(db) = try_read(&path) {
        return db;
    }
    if let Some(db) = try_read(&bak) {
        return db;
    }
    Db::default()
}

pub fn save_db(data_dir: &Path, db: &Db) -> Result<()> {
    std::fs::create_dir_all(data_dir)?;
    let path = db_path(data_dir);
    let tmp = data_dir.join("mods.json.tmp");
    let bak = data_dir.join("mods.json.bak");

    let json = serde_json::to_string_pretty(db)?;
    std::fs::write(&tmp, json.as_bytes())?;
    if path.is_file() {
        let _ = std::fs::copy(&path, &bak);
    }
    std::fs::copy(&tmp, &path)?;
    let _ = std::fs::remove_file(&tmp);
    Ok(())
}

fn sha1_hex(input: &str) -> String {
    let mut hasher = Sha1::new();
    hasher.update(input.as_bytes());
    hex::encode(hasher.finalize())
}

pub fn get_unit_contents(
    data_dir: &Path,
    game: &GameLayout,
    unit: &DiskUnit,
) -> UnitContents {
    if unit.kind != UnitKind::Pak {
        return UnitContents {
            key: unit.key.clone(),
            status: "na".into(),
            message: String::new(),
            file_count: 0,
            files: Vec::new(),
            areas: Vec::new(),
            summary: String::new(),
        };
    }

    // Prefer .utoc if present, else .pak (IoStore mods store asset index in .utoc).
    let index_file = unit
        .files
        .iter()
        .find(|f| f.ext == "utoc")
        .or_else(|| unit.files.iter().find(|f| f.ext == "pak"));

    let Some(uf) = index_file else {
        return UnitContents {
            key: unit.key.clone(),
            status: "missing".into(),
            message: String::new(),
            file_count: 0,
            files: Vec::new(),
            areas: Vec::new(),
            summary: String::new(),
        };
    };

    let mtime_secs = uf.mtime.timestamp();
    let cache_key = format!("{}|{}|{}|v2", uf.rel.to_lowercase(), uf.size, mtime_secs);
    let cache_file = cache_dir(data_dir).join(format!("{}.json", sha1_hex(&cache_key)));

    if let Ok(raw) = std::fs::read_to_string(&cache_file) {
        if let Ok(mut cached) = serde_json::from_str::<UnitContents>(&raw) {
            cached.key = cache_key;
            return cached;
        }
    }

    let abs = game.abs_in(&uf.disk_rel);
    let parsed = if uf.ext == "utoc" {
        read_utoc_index(&abs)
    } else {
        read_pak_index(&abs)
    };

    let areas = compute_area_stats(&parsed.files);
    let summary = crate::classify::area_summary(&areas, 4);
    let contents = UnitContents {
        key: cache_key,
        status: parsed.status,
        message: parsed.message,
        file_count: parsed.files.len(),
        files: parsed.files,
        areas,
        summary,
    };

    if let Ok(()) = std::fs::create_dir_all(cache_dir(data_dir)) {
        if let Ok(json) = serde_json::to_string(&contents) {
            let _ = std::fs::write(&cache_file, json);
        }
    }

    contents
}

pub fn repair_mod_record(m: &mut ModRecord) {
    if m.id.is_empty() {
        m.id = uuid::Uuid::new_v4().simple().to_string()[..10].to_string();
    }
    m.units = m.units.iter().map(|u| u.to_lowercase()).collect();
}
