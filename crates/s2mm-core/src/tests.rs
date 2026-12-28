#[cfg(test)]
mod tests {
    use crate::classify::{area_for_path, category_from_name, clean_mod_name};
    use crate::importer::{build_install_plan, parse_archive_name};
    use crate::scanner::{get_pak_priority, split_pak_name};
    use crate::ModManager;
    use std::path::PathBuf;

    fn make_temp_game(tag: &str) -> (PathBuf, PathBuf) {
        let base = std::env::temp_dir().join(format!(
            "s2mm_test_{}_{}",
            tag,
            uuid::Uuid::new_v4().simple()
        ));
        let game_root = base.join("Game");
        let data_dir = base.join("Data");
        std::fs::create_dir_all(game_root.join(r"Stalker2\Content\Paks\~mods")).unwrap();
        std::fs::create_dir_all(game_root.join(r"Stalker2\Content\Paks\~notmods")).unwrap();
        std::fs::create_dir_all(game_root.join(r"Stalker2\Binaries\Win64")).unwrap();
        std::fs::create_dir_all(&data_dir).unwrap();
        (game_root, data_dir)
    }

    #[test]
    fn parses_nexus_archive_name() {
        let p = parse_archive_name("BetterBallistics-129-1-4-2-1732100000.zip");
        assert_eq!(p.name, "Better Ballistics");
        assert_eq!(p.nexus_id, "129");
        assert_eq!(p.version, "1.4.2");
        assert!(p.url.ends_with("/mods/129"));
    }

    #[test]
    fn cleans_mod_names_and_priorities() {
        assert_eq!(clean_mod_name("zzz_WeaponBalance_2_P"), "Weapon Balance");
        assert_eq!(get_pak_priority("Foo_P"), 100);
        assert_eq!(get_pak_priority("Foo_2_P"), 300);
        assert_eq!(get_pak_priority("Foo_10_P"), 1100);
        assert!(split_pak_name("MyMod_P.pak.disabled").unwrap().disabled);
    }

    #[test]
    fn classifies_paths_and_names() {
        assert_eq!(area_for_path("Stalker2/Content/GameLite/GameData/WeaponData/WeaponPrototypes.cfg"), "Оружие");
        assert_eq!(area_for_path("Stalker2/Content/GameLite/GameData/TradePrototypes.cfg"), "Торговля");
        assert_eq!(category_from_name("Ultra FPS Optimizer").as_deref(), Some("Производительность"));
    }

    #[test]
    fn scans_notmods_and_installs_into_notmods_folder() {
        let (game_root, data_dir) = make_temp_game("notmods");
        let existing_dir = game_root.join(r"Stalker2\Content\Paks\~notmods\SurvivalHUD");
        std::fs::create_dir_all(&existing_dir).unwrap();
        std::fs::write(existing_dir.join("SurvivalHUD_P.pak"), b"dummy").unwrap();

        let mut mgr = ModManager::new(Some(data_dir.clone()));
        let snap = mgr.set_game_path(game_root.to_str().unwrap()).unwrap();
        assert_eq!(snap.install_folder, "~notmods");
        assert_eq!(snap.mods.len(), 1);
        assert_eq!(snap.mods[0].name, "Survival HUD");

        // Stage a folder mod and verify install plan places it into ~notmods\<Folder>
        let src_dir = game_root.parent().unwrap().join("CoolMod");
        std::fs::create_dir_all(&src_dir).unwrap();
        std::fs::write(src_dir.join("CoolMod_P.pak"), b"dummy2").unwrap();

        let game = mgr.game.as_ref().unwrap();
        let plan = build_install_plan(game, &src_dir, "CoolMod", &mgr.db.settings.install_folder);
        assert_eq!(plan.items.len(), 1);
        assert!(plan.items[0].dst_rel.contains(r"~notmods\CoolMod\CoolMod_P.pak"));

        // Install and toggle off -> .disabled
        let res = mgr
            .import_paths(&[src_dir.to_string_lossy().to_string()], false, &[])
            .unwrap();
        assert_eq!(res.file_count, 1);
        let snap2 = mgr.toggle_mods(&res.installed_ids, false).unwrap();
        let installed = snap2.mods.iter().find(|m| m.id == res.installed_ids[0]).unwrap();
        assert_eq!(installed.state, crate::models::ModState::Off);

        let _ = std::fs::remove_dir_all(game_root.parent().unwrap());
    }
}
