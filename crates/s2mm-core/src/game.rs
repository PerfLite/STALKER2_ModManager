use crate::error::{Result, S2mmError};
use crate::models::GameLayout;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use sysinfo::System;

pub fn resolve_game_root(path: &Path) -> Option<PathBuf> {
    let mut cur = if path.is_file() {
        path.parent()?.to_path_buf()
    } else if path.is_dir() {
        path.to_path_buf()
    } else {
        return None;
    };

    for _ in 0..8 {
        if cur.join(r"Stalker2\Content\Paks").is_dir() {
            return Some(cur);
        }
        if cur.join(r"Content\Stalker2\Content\Paks").is_dir() {
            return Some(cur.join("Content"));
        }
        let Some(parent) = cur.parent() else {
            break;
        };
        if parent == cur {
            break;
        }
        cur = parent.to_path_buf();
    }

    // User might have selected a parent folder containing the game directory.
    if let Ok(entries) = std::fs::read_dir(path) {
        for entry in entries.flatten() {
            let p = entry.path();
            if p.is_dir() {
                if p.join(r"Stalker2\Content\Paks").is_dir() {
                    return Some(p);
                }
                if p.join(r"Content\Stalker2\Content\Paks").is_dir() {
                    return Some(p.join("Content"));
                }
            }
        }
    }
    None
}

pub fn new_game_layout(root: &Path) -> GameLayout {
    let root_str = root.to_string_lossy().trim_end_matches(['\\', '/']).to_string();
    let mut bin_rel = r"Stalker2\Binaries\Win64".to_string();
    let mut platform = "Win64".to_string();
    let mut is_game_pass = false;

    for plat in ["Win64", "WinGDK"] {
        let rel = format!(r"Stalker2\Binaries\{plat}");
        if root.join(&rel).is_dir() {
            bin_rel = rel;
            platform = plat.to_string();
            break;
        }
    }
    if platform == "WinGDK" {
        is_game_pass = true;
    }

    let mut exe = String::new();
    let candidates = [
        "Stalker2.exe".to_string(),
        format!(r"{bin_rel}\Stalker2-{platform}-Shipping.exe"),
    ];
    for c in candidates {
        if root.join(&c).is_file() {
            exe = c;
            break;
        }
    }

    let writable = test_game_writable(root);

    GameLayout {
        root: root_str,
        paks_rel: r"Stalker2\Content\Paks".to_string(),
        mods_rel: r"Stalker2\Content\Paks\~mods".to_string(),
        notmods_rel: r"Stalker2\Content\Paks\~notmods".to_string(),
        logic_rel: r"Stalker2\Content\Paks\LogicMods".to_string(),
        bin_rel,
        platform,
        exe,
        is_game_pass,
        writable,
    }
}

pub fn test_game_writable(root: &Path) -> bool {
    let dir = root.join(r"Stalker2\Content\Paks");
    if !dir.is_dir() {
        return false;
    }
    let probe = dir.join(format!(
        ".s2mm-write-test-{}",
        &uuid::Uuid::new_v4().simple().to_string()[..6]
    ));
    match std::fs::write(&probe, b"test") {
        Ok(()) => {
            let _ = std::fs::remove_file(&probe);
            true
        }
        Err(_) => false,
    }
}

pub fn find_game_installs(extra_search_dir: Option<&Path>) -> Vec<String> {
    let mut found = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    let mut try_path = |p: &Path| {
        if let Some(root) = resolve_game_root(p) {
            let s = root.to_string_lossy().trim_end_matches(['\\', '/']).to_string();
            let key = s.to_lowercase();
            if seen.insert(key) {
                found.push(s);
            }
        }
    };

    if let Some(dir) = extra_search_dir {
        try_path(dir);
    }

    #[cfg(windows)]
    {
        use winreg::enums::*;
        use winreg::RegKey;

        let name_rx = regex::Regex::new(r"(?i)s\.?t\.?a\.?l\.?k\.?e\.?r\.?\s*2|сталкер\s*2").unwrap();
        let uninstall_paths = [
            (HKEY_LOCAL_MACHINE, r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"),
            (HKEY_LOCAL_MACHINE, r"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"),
            (HKEY_CURRENT_USER, r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"),
        ];

        for (hive, subkey) in uninstall_paths {
            if let Ok(key) = RegKey::predef(hive).open_subkey(subkey) {
                for name in key.enum_keys().flatten() {
                    if let Ok(entry) = key.open_subkey(&name) {
                        let dn: String = entry.get_value("DisplayName").unwrap_or_default();
                        if name_rx.is_match(&dn) {
                            if let Ok(loc) = entry.get_value::<String, _>("InstallLocation") {
                                try_path(Path::new(&loc));
                            }
                            if let Ok(loc) = entry.get_value::<String, _>("InstallDir") {
                                try_path(Path::new(&loc));
                            }
                        }
                    }
                }
            }
        }

        for (hive, subkey) in [
            (HKEY_LOCAL_MACHINE, r"SOFTWARE\WOW6432Node\GOG.com\Games"),
            (HKEY_LOCAL_MACHINE, r"SOFTWARE\GOG.com\Games"),
        ] {
            if let Ok(key) = RegKey::predef(hive).open_subkey(subkey) {
                for name in key.enum_keys().flatten() {
                    if let Ok(entry) = key.open_subkey(&name) {
                        let gn: String = entry.get_value("gameName").unwrap_or_default();
                        if name_rx.is_match(&gn) {
                            if let Ok(loc) = entry.get_value::<String, _>("path") {
                                try_path(Path::new(&loc));
                            }
                        }
                    }
                }
            }
        }

        let dir_rx = regex::Regex::new(r"(?i)stalker|сталкер|chornobyl|chernobyl").unwrap();
        let subs = [
            "",
            "Games",
            "Game",
            "Игры",
            "GOG Games",
            "GOG",
            "Program Files",
            "Program Files (x86)",
            r"Program Files (x86)\GOG Galaxy\Games",
            r"Program Files\GOG Galaxy\Games",
            "XboxGames",
            r"SteamLibrary\steamapps\common",
            r"Steam\steamapps\common",
            r"Program Files (x86)\Steam\steamapps\common",
            "Epic Games",
            "Torrent",
            "Torrents",
            "Downloads",
        ];

        for letter in b'A'..=b'Z' {
            let drive = format!("{}:\\", letter as char);
            let drive_path = Path::new(&drive);
            if !drive_path.is_dir() {
                continue;
            }
            for sub in subs {
                let parent = if sub.is_empty() {
                    drive_path.to_path_buf()
                } else {
                    drive_path.join(sub)
                };
                if let Ok(entries) = std::fs::read_dir(&parent) {
                    for e in entries.flatten() {
                        let p = e.path();
                        if p.is_dir() {
                            let name = e.file_name().to_string_lossy().to_string();
                            if dir_rx.is_match(&name) {
                                try_path(&p);
                            }
                        }
                    }
                }
            }
        }
    }

    found
}

pub fn is_game_running() -> bool {
    let mut sys = System::new();
    sys.refresh_processes(sysinfo::ProcessesToUpdate::All, true);
    let targets = [
        "stalker2-win64-shipping.exe",
        "stalker2-wingdk-shipping.exe",
        "stalker2.exe",
        "stalker2-win64-shipping",
        "stalker2-wingdk-shipping",
        "stalker2",
    ];
    for process in sys.processes().values() {
        let name = process.name().to_string_lossy().to_lowercase();
        if targets.iter().any(|t| name == *t) {
            return true;
        }
    }
    false
}

pub fn launch_game(game: &GameLayout) -> Result<()> {
    if game.is_game_pass {
        return Err(S2mmError::Other(
            "Game Pass version must be launched via the Xbox app.".into(),
        ));
    }
    if game.exe.is_empty() {
        return Err(S2mmError::Other("Game executable not found.".into()));
    }
    let exe_abs = game.abs_in(&game.exe);
    let work_dir = exe_abs.parent().unwrap_or_else(|| Path::new(&game.root));
    std::process::Command::new(&exe_abs)
        .current_dir(work_dir)
        .spawn()
        .map_err(|e| S2mmError::Io {
            path: exe_abs.to_string_lossy().to_string(),
            message: e.to_string(),
        })?;
    Ok(())
}
