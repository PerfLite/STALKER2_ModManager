# S.T.A.L.K.E.R. 2 Mod Manager v2.0

Offline desktop mod manager for **S.T.A.L.K.E.R. 2: Heart of Chornobyl**, rewritten in **Rust + Tauri v2 + Svelte 5 + TypeScript**.

> The original PowerShell v1.3.1 version is preserved in [`legacy/`](legacy/).

## Features

- Works completely offline directly with the game folder (Steam / GOG / standalone / Game Pass detection).
- Supports `~notmods` (default install target), `~mods`, `LogicMods`, `UE4SS` (core + Lua/C++ mods), `.asi` plugins, and known proxy DLLs (`ReShade`, `OptiScaler`, `Ultimate ASI Loader`).
- Enable/disable mods without deleting them (`.disabled` suffix / `mods.txt`).
- Binary index reader for Unreal `.pak` (v1–v11) and IoStore `.utoc` (v4/v5+) archives with local caching.
- Asset-level conflict detection with load-order resolution (`_N_P` renaming).
- Import preview before installation: target folder, conflicts with installed mods, update detection, README viewer, and mutually exclusive variant selection.
- Archive support: `.zip` built-in; `.7z` / `.rar` via 7-Zip, WinRAR, or `tar.exe`.
- Profiles (mod presets), full backup, Recycle Bin deletion, manual merge/split, and auto-merge suggestions.
- Right-click context menu: toggle, open folder, reveal file in Explorer, move between `~notmods` and `~mods`, make main, copy name/path, merge/split, delete.
- Themes: **Rust**, **Zone**, **PDA**, **GitHub Dark**.
- Bilingual UI: **RU / EN**.
- Compatible with existing `%LOCALAPPDATA%\STALKER2ModManager\mods.json` databases from v1.3.1.

## Project Structure

```text
crates/s2mm-core/   # Core Rust library (no UI dependencies)
src-tauri/          # Tauri v2 backend commands, capabilities, icons
src/                # Svelte 5 + TypeScript frontend
legacy/             # Original PowerShell v1.3.1 implementation
```

## Development

Prerequisites: Rust (edition 2024), Node.js, and WebView2 (preinstalled on Windows 10/11).

```powershell
npm install
npm run tauri dev
```

Run tests and frontend checks:

```powershell
cargo test -p s2mm-core
npm run check
```

## Release Build

```powershell
npm run tauri build
```

Output bundles are generated under `target/release/`:
- `target/release/stalker2-mod-manager.exe`
- `target/release/bundle/nsis/` (`-setup.exe`)
- `target/release/bundle/msi/` (`.msi`)

## License

[MIT](LICENSE)
