use s2mm_core::models::{AppSnapshot, ImportPreview, ImportResult};
use s2mm_core::ModManager;
use std::path::Path;
use std::sync::Mutex;
use tauri::State;

struct AppState(Mutex<ModManager>);

fn map_err(e: s2mm_core::error::S2mmError) -> String {
    e.to_string()
}

#[tauri::command]
fn get_snapshot(state: State<'_, AppState>, rescan: bool) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    if rescan || (mgr.game.is_some() && mgr.disk_units.is_empty()) {
        mgr.sync_db().map_err(map_err)?;
    }
    Ok(mgr.snapshot())
}

#[tauri::command]
fn set_game_path(state: State<'_, AppState>, path: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.set_game_path(&path).map_err(map_err)
}

#[tauri::command]
fn auto_find_games(state: State<'_, AppState>) -> Result<Vec<String>, String> {
    let mgr = state.0.lock().map_err(|e| e.to_string())?;
    Ok(mgr.auto_find_games())
}

#[tauri::command]
fn toggle_mods(state: State<'_, AppState>, ids: Vec<String>, on: bool) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.toggle_mods(&ids, on).map_err(map_err)
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
fn update_mod_meta(
    state: State<'_, AppState>,
    id: String,
    name: Option<String>,
    description: Option<String>,
    notes: Option<String>,
    category: Option<String>,
    version: Option<String>,
    url: Option<String>,
) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.update_mod_meta(&id, name, description, notes, category, version, url)
        .map_err(map_err)
}

#[tauri::command]
fn make_mod_main(state: State<'_, AppState>, id: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.make_mod_main(&id).map_err(map_err)?;
    Ok(mgr.snapshot())
}

#[tauri::command]
fn delete_mods(state: State<'_, AppState>, ids: Vec<String>) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.delete_mods(&ids).map_err(map_err)
}

#[tauri::command]
fn merge_mods(state: State<'_, AppState>, ids: Vec<String>) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.merge_mods(&ids).map_err(map_err)
}

#[tauri::command]
fn split_mod(state: State<'_, AppState>, id: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.split_mod(&id).map_err(map_err)
}

#[tauri::command]
fn save_profile(state: State<'_, AppState>, name: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.save_profile(&name).map_err(map_err)
}

#[tauri::command]
fn apply_profile(state: State<'_, AppState>, name: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.apply_profile(&name).map_err(map_err)
}

#[tauri::command]
fn delete_profile(state: State<'_, AppState>, name: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.delete_profile(&name).map_err(map_err)
}

#[tauri::command]
fn set_lang(state: State<'_, AppState>, lang: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.set_lang(&lang).map_err(map_err)
}

#[tauri::command]
fn set_sort(state: State<'_, AppState>, sort: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.set_sort(&sort).map_err(map_err)
}

#[tauri::command]
fn set_install_folder(state: State<'_, AppState>, folder: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.set_install_folder(&folder).map_err(map_err)
}

#[tauri::command]
fn set_theme(state: State<'_, AppState>, theme: String) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.set_theme(&theme).map_err(map_err)
}

#[tauri::command]
fn move_mod_folder(
    state: State<'_, AppState>,
    id: String,
    target_folder: String,
) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.move_mod_folder(&id, &target_folder).map_err(map_err)
}

#[tauri::command]
fn dismiss_merge_suggestion(
    state: State<'_, AppState>,
    signature: String,
) -> Result<AppSnapshot, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.dismiss_merge_suggestion(&signature).map_err(map_err)
}

#[tauri::command]
fn preview_import(state: State<'_, AppState>, path: String) -> Result<ImportPreview, String> {
    let mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.preview_import(&path).map_err(map_err)
}

#[tauri::command]
fn import_paths(
    state: State<'_, AppState>,
    paths: Vec<String>,
    disabled: bool,
    selected_variants: Option<Vec<String>>,
) -> Result<ImportResult, String> {
    let mut mgr = state.0.lock().map_err(|e| e.to_string())?;
    let variants = selected_variants.unwrap_or_default();
    mgr.import_paths(&paths, disabled, &variants).map_err(map_err)
}

#[tauri::command]
fn backup_all(state: State<'_, AppState>) -> Result<String, String> {
    let mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.backup_all().map_err(map_err)
}

#[tauri::command]
fn launch_game(state: State<'_, AppState>) -> Result<(), String> {
    let mgr = state.0.lock().map_err(|e| e.to_string())?;
    mgr.launch().map_err(map_err)
}

#[tauri::command]
fn open_mod_folder(state: State<'_, AppState>, rel_dir: String) -> Result<(), String> {
    let mgr = state.0.lock().map_err(|e| e.to_string())?;
    let game = mgr.game.as_ref().ok_or("Game path not set")?;
    let abs = game.abs_in(&rel_dir);
    open_path_in_explorer(&abs)
}

#[tauri::command]
fn reveal_in_explorer(state: State<'_, AppState>, rel_path: String) -> Result<(), String> {
    let mgr = state.0.lock().map_err(|e| e.to_string())?;
    let game = mgr.game.as_ref().ok_or("Game path not set")?;
    let abs = game.abs_in(&rel_path);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let native = abs.to_string_lossy().replace('/', "\\");
        if abs.exists() {
            // explorer.exe requires quotes only around the path, not around the whole /select,... argument.
            std::process::Command::new("explorer.exe")
                .raw_arg(format!("/select,\"{native}\""))
                .spawn()
                .map_err(|e| e.to_string())?;
        } else if let Some(parent) = abs.parent() {
            let p_native = parent.to_string_lossy().replace('/', "\\");
            std::process::Command::new("explorer.exe")
                .raw_arg(format!("\"{p_native}\""))
                .spawn()
                .map_err(|e| e.to_string())?;
        } else {
            return Err(format!("Path does not exist: {native}"));
        }
        Ok(())
    }
    #[cfg(not(windows))]
    {
        let _ = abs;
        Err("Not supported on this OS".into())
    }
}

#[tauri::command]
fn open_data_dir(state: State<'_, AppState>) -> Result<(), String> {
    let mgr = state.0.lock().map_err(|e| e.to_string())?;
    open_path_in_explorer(&mgr.data_dir)
}

fn open_path_in_explorer(path: &Path) -> Result<(), String> {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let native = path.to_string_lossy().replace('/', "\\");
        std::process::Command::new("explorer.exe")
            .raw_arg(format!("\"{native}\""))
            .spawn()
            .map_err(|e| e.to_string())?;
        Ok(())
    }
    #[cfg(not(windows))]
    {
        let _ = path;
        Err("Not supported on this OS".into())
    }
}

pub fn run() {
    let mgr = ModManager::new(None);
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .manage(AppState(Mutex::new(mgr)))
        .invoke_handler(tauri::generate_handler![
            get_snapshot,
            set_game_path,
            auto_find_games,
            toggle_mods,
            update_mod_meta,
            make_mod_main,
            delete_mods,
            merge_mods,
            split_mod,
            save_profile,
            apply_profile,
            delete_profile,
            set_lang,
            set_sort,
            set_install_folder,
            set_theme,
            move_mod_folder,
            dismiss_merge_suggestion,
            preview_import,
            import_paths,
            backup_all,
            launch_game,
            open_mod_folder,
            reveal_in_explorer,
            open_data_dir,
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
