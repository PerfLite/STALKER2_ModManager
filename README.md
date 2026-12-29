<div align="center">

<img src="assets/banner.svg" alt="S.T.A.L.K.E.R. 2 Mod Manager" width="100%">

<p>
  <a href="#english">🇬🇧 English</a> ·
  <a href="#русский">🇷🇺 Русский</a>
</p>

<p>
  <img src="https://img.shields.io/github/license/PerfLite/STALKER2_ModManager?style=flat-square" alt="license">
  <img src="https://img.shields.io/github/languages/top/PerfLite/STALKER2_ModManager?style=flat-square" alt="language">
  <img src="https://img.shields.io/github/stars/PerfLite/STALKER2_ModManager?style=flat-square" alt="stars">
  <img src="https://img.shields.io/github/v/release/PerfLite/STALKER2_ModManager?style=flat-square&color=d46932" alt="release">
</p>

</div>

## ⬇️ Download / Скачать

| File / Файл | Description / Описание | Link / Ссылка |
|---|---|---|
| `STALKER 2 Mod Manager_2.0.0_x64-setup.exe` | Windows Installer (NSIS, ~2.8 MB) · Установщик для Windows | [Releases](https://github.com/PerfLite/STALKER2_ModManager/releases/latest) |
| `STALKER 2 Mod Manager_2.0.0_x64_en-US.msi` | Windows Installer (MSI, ~4.3 MB) · MSI-установщик | [Releases](https://github.com/PerfLite/STALKER2_ModManager/releases/latest) |
| `stalker2-mod-manager.exe` | Portable executable · Портативная версия | [Releases](https://github.com/PerfLite/STALKER2_ModManager/releases/latest) |

---

## English

A fast, offline desktop mod manager for **S.T.A.L.K.E.R. 2: Heart of Chornobyl**, rewritten in **Rust + Tauri v2 + Svelte 5 + TypeScript**. Works directly with the game folder — no Steam client, Vortex, or internet connection required.

> The original PowerShell v1.3.1 version is preserved in [`legacy/`](legacy/).

### Features

- **Direct folder management**: detects Steam / GOG / standalone / Game Pass installations automatically.
- **`~notmods` & `~mods` support**: installs mods into `Stalker2\Content\Paks\~notmods\<ModFolder>` by default (switchable to `~mods` in the toolbar).
- **Non-destructive toggling**: enable/disable mods via `.disabled` suffix (or `mods.txt` / `enabled.txt` for UE4SS) with transactional rollback on error.
- **Multi-format support**: `.pak` / `.utoc` / `.ucas` / `.sig`, `LogicMods`, `UE4SS` (loader + Lua/C++ mods), `.asi` plugins, and known proxy DLLs (`ReShade`, `OptiScaler`, `Ultimate ASI Loader`).
- **Binary archive inspection**: reads Unreal `.pak` (v1–v11) and IoStore `.utoc` (v4/v5+) file indexes with local caching.
- **Conflict detection & resolution**: highlights asset-level conflicts and resolves them by renaming files (`_N_P` load-order priority).
- **Import preview before install**: shows target folder, conflicts with installed mods, update detection, README viewer, and mutually exclusive variant selection.
- **Archive extraction**: built-in `.zip` support; `.7z` / `.rar` via 7-Zip, WinRAR, or `tar.exe`.
- **Right-click context menu**: toggle, open folder, reveal file in Explorer, move between `~notmods` and `~mods`, make main, open mod page, copy name/path, merge/split, and delete to Recycle Bin.
- **Profiles, backups & merging**: save/apply mod presets, full backup of mod folders, manual merge/split, and automatic merge suggestions.
- **4 themes**: **Rust**, **Zone**, **PDA**, and **GitHub Dark**.
- **Bilingual UI**: full `EN` / `RU` localization.
- **Database compatibility**: reuses `%LOCALAPPDATA%\STALKER2ModManager\mods.json` from PowerShell v1.3.1.

### Requirements

| Dependency | Version |
|---|---|
| OS | Windows `10 / 11` (x64) |
| WebView2 | Preinstalled on Windows 10/11 |
| 7-Zip / WinRAR | Optional (for `.7z` / `.rar` archives) |

### Build

```powershell
npm install
cargo test -p s2mm-core
npm run tauri build
```

---

## Русский

Быстрый офлайн-менеджер модов для **S.T.A.L.K.E.R. 2: Heart of Chornobyl**, переписанный на **Rust + Tauri v2 + Svelte 5 + TypeScript**. Работает напрямую с папкой игры — без Steam, Vortex и интернета.

> Оригинальная версия на PowerShell v1.3.1 сохранена в папке [`legacy/`](legacy/).

### Возможности

- **Работа напрямую с игрой**: автопоиск установок (Steam / GOG / standalone / Game Pass).
- **Поддержка `~notmods` и `~mods`**: по умолчанию ставит моды в `Stalker2\Content\Paks\~notmods\<ПапкаМода>` (переключается в тулбаре).
- **Включение без удаления**: переключает моды через суффикс `.disabled` (или `mods.txt` / `enabled.txt` для UE4SS) с откатом при ошибке.
- **Поддерживаемые типы**: `.pak` / `.utoc` / `.ucas` / `.sig`, `LogicMods`, `UE4SS` (загрузчик и Lua/C++ моды), `.asi`-плагины и известные proxy-DLL (`ReShade`, `OptiScaler`, `Ultimate ASI Loader`).
- **Чтение архивов**: бинарный парсинг индексов Unreal `.pak` (v1–v11) и IoStore `.utoc` (v4/v5+) с локальным кэшем.
- **Поиск и решение конфликтов**: пересечения на уровне ассетов и повышение приоритета загрузки (`_N_P`).
- **Превью перед установкой**: целевая папка, конфликты с установленными модами, проверка обновлений, просмотр README и выбор взаимоисключающих вариантов.
- **Распаковка архивов**: `.zip` встроен; `.7z` / `.rar` через 7-Zip, WinRAR или `tar.exe`.
- **Контекстное меню по ПКМ**: вкл/выкл, открыть папку, показать файл в Проводнике, перенести между `~notmods` и `~mods`, сделать главным, открыть страницу мода, копировать название/путь, объединить/разделить, удалить в Корзину.
- **Наборы, бэкапы и объединение**: сохранение/применение пресетов, полный бэкап папок модов, ручное и авто-объединение частей мода.
- **4 темы**: **Ржавчина**, **Зона**, **КПК** и **GitHub Dark**.
- **Два языка**: полная локализация `RU` / `EN`.
- **Совместимость**: использует существующую базу `%LOCALAPPDATA%\STALKER2ModManager\mods.json` от v1.3.1.

### Требования

| Зависимость | Версия |
|---|---|
| ОС | Windows `10 / 11` (x64) |
| WebView2 | Встроен в Windows 10/11 |
| 7-Zip / WinRAR | Опционально (для `.7z` / `.rar`) |

### Сборка

```powershell
npm install
cargo test -p s2mm-core
npm run tauri build
```

## License / Лицензия

MIT
