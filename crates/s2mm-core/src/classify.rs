use crate::models::AreaStat;
use once_cell::sync::Lazy;
use regex::Regex;
use std::collections::{HashMap, HashSet};

pub const CATEGORIES: &[&str] = &[
    "Оружие",
    "Снаряжение",
    "Предметы и лут",
    "Торговля",
    "НПС и мутанты",
    "Мир и погода",
    "Геймплей",
    "Графика",
    "Интерфейс и тексты",
    "Звук",
    "Анимации",
    "Квесты и диалоги",
    "Производительность",
    "Исправления",
    "Скрипты и утилиты",
    "Другое",
];

static IGNORE_RX: Lazy<Regex> = Lazy::new(|| {
    Regex::new(
        r"(?i)(^|/)(assetregistry\.bin|shaderarchive-[^/]*|shaderassetinfo-[^/]*)$|\.(ushaderbytecode|upipelinecache|ushadercode)$",
    )
    .unwrap()
});

static ASSET_RX: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"(?i)\.(uasset|uexp|ubulk|uptnl|umap|bnk|wem|locres|locmeta|ufont|ttf|otf|png|bik|bk2|mp4)$")
        .unwrap()
});

static ASSET_EXT_STRIP_RX: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"(?i)\.(uasset|uexp|ubulk|uptnl)$").unwrap());

static ASSET_RULES: Lazy<Vec<(&'static str, Regex)>> = Lazy::new(|| {
    vec![
        ("Интерфейс", Regex::new(r"/ui/|/hud|widget|/wbp_|/icons?/|/fonts?/|\.(ufont|ttf|otf)$|/menus?/|crosshair|compass|minimap|/umg/").unwrap()),
        ("Тексты и перевод", Regex::new(r"localization|\.(locres|locmeta)$|stringtable").unwrap()),
        ("Звук", Regex::new(r"\.(bnk|wem)$|wwise|/audio|/sounds?/|/music|/sfx").unwrap()),
        ("Анимации", Regex::new(r"/anim|/a_[^/]*$|/am_[^/]*$|/abp_[^/]*$|montage").unwrap()),
        ("Визуальные эффекты", Regex::new(r"/vfx|/fx/|niagara|/particles|/ps_[^/]*$").unwrap()),
        ("Освещение и цвет", Regex::new(r"postprocess|lighting|/luts?/|colorgrad|exposure|bloom").unwrap()),
        ("Мир и локации", Regex::new(r"\.umap$|/maps?/|/levels?/|worldmap|landscape|/world").unwrap()),
        ("Видео", Regex::new(r"\.(bik|bk2|mp4)$|/movies?/").unwrap()),
        ("Текстуры", Regex::new(r"/textures?/|/t_[^/]*$|\.png$").unwrap()),
        ("Материалы", Regex::new(r"/materials?/|/m_[^/]*$|/mi_[^/]*$|/mf_[^/]*$").unwrap()),
        ("Модели", Regex::new(r"/meshes/|/mesh/|/sm_[^/]*$|/sk_[^/]*$|/skeletal").unwrap()),
        ("Игровая логика", Regex::new(r"/blueprints?/|/bp_[^/]*$|/b_[^/]*$").unwrap()),
        ("Прочие ассеты", Regex::new(r".").unwrap()),
    ]
});

static CFG_RULES: Lazy<Vec<(&'static str, Regex)>> = Lazy::new(|| {
    vec![
        ("Патроны", Regex::new(r"ammo|cartridge|bullet").unwrap()),
        ("Оружие", Regex::new(r"weapon|grenade|melee|knife|/scopes?/|silencer|muzzle|attachprototypes|/attach").unwrap()),
        ("Броня", Regex::new(r"armor|armour|outfit|helmet|exoskeleton|backpack").unwrap()),
        ("Апгрейды", Regex::new(r"upgrade").unwrap()),
        ("Артефакты", Regex::new(r"artifact").unwrap()),
        ("Медицина и еда", Regex::new(r"consumable|medkit|/food|drink|bandage|/drugs?/").unwrap()),
        ("Торговля", Regex::new(r"trade|trader|barter|/prices?|economy").unwrap()),
        ("Лут и тайники", Regex::new(r"itemgenerator|loot|dropprototypes|/drop|stash|reward").unwrap()),
        ("Износ и ремонт", Regex::new(r"durab|repair|qualityprototypes|/condition").unwrap()),
        ("Фракции и отношения", Regex::new(r"relation|faction").unwrap()),
        ("Поведение ИИ", Regex::new(r"/ai/|aiprototypes|/ai[a-z]*prototypes|behavio|combat|tactic|perception|smartobject|/aiglobal").unwrap()),
        ("Спавн и A-Life", Regex::new(r"spawn|alife|a-life|lair|squad|population|scenario").unwrap()),
        ("Мутанты и НПС", Regex::new(r"mutant|creature|monster|npcprototypes|npcobj|/npcs?/|/characters?/").unwrap()),
        ("Персонажи и игрок", Regex::new(r"objprototypes|player|stamina|/pawn").unwrap()),
        ("Сложность", Regex::new(r"difficult").unwrap()),
        ("Эффекты и урон", Regex::new(r"effectprototypes|/effects?/|bleed|radiation|hitprototypes|damage|protection|immun").unwrap()),
        ("Аномалии и выбросы", Regex::new(r"anomal|emission|psy").unwrap()),
        ("Погода", Regex::new(r"weather|/sky|fog|climate|/rain").unwrap()),
        ("Квесты", Regex::new(r"quest|journal|marker").unwrap()),
        ("Диалоги", Regex::new(r"dialog").unwrap()),
        ("Общие параметры", Regex::new(r"corevariables|globalvariables|gameconstants|/core/").unwrap()),
        ("Интерфейс", Regex::new(r"/ui/|/hud|widget|crosshair|compass|minimap").unwrap()),
        ("Звук", Regex::new(r"/audio|/sounds?/|/music").unwrap()),
        ("Настройки движка", Regex::new(r"\.ini$|/config/").unwrap()),
        ("Игровые параметры", Regex::new(r"\.(cfg|json|xml|txt|lua)$").unwrap()),
    ]
});

fn area_to_category(area: &str) -> &'static str {
    match area {
        "Патроны" | "Оружие" => "Оружие",
        "Броня" | "Апгрейды" => "Снаряжение",
        "Артефакты" | "Медицина и еда" | "Лут и тайники" | "Износ и ремонт" => "Предметы и лут",
        "Торговля" => "Торговля",
        "Фракции и отношения" | "Поведение ИИ" | "Спавн и A-Life" | "Мутанты и НПС" => "НПС и мутанты",
        "Персонажи и игрок" | "Сложность" | "Эффекты и урон" | "Общие параметры"
        | "Игровые параметры" | "Игровая логика" => "Геймплей",
        "Аномалии и выбросы" | "Погода" | "Мир и локации" => "Мир и погода",
        "Квесты" | "Диалоги" => "Квесты и диалоги",
        "Тексты и перевод" | "Интерфейс" => "Интерфейс и тексты",
        "Звук" => "Звук",
        "Анимации" => "Анимации",
        "Текстуры" | "Материалы" | "Модели" | "Визуальные эффекты" | "Освещение и цвет" | "Видео" => "Графика",
        "Настройки движка" => "Производительность",
        _ => "Другое",
    }
}

static NAME_RULES: &[(&str, &[&str])] = &[
    ("Скрипты и утилиты", &["ue4ss", "framework", "loader", "lua", "asi", "reshade", "скрипт"]),
    ("Производительность", &["performance", "fps", "stutter", "optimization", "optimized", "optimizer", "optimize", "dlss", "fsr", "fsr3", "xess", "upscaler", "framegen", "optiscaler", "производительность", "оптимизация"]),
    ("Оружие", &["weapon", "weapons", "gun", "guns", "rifle", "rifles", "pistol", "pistols", "shotgun", "sniper", "recoil", "ballistic", "ballistics", "scope", "scopes", "ammo", "reload", "firearm", "firearms", "grenade", "grenades", "оружие", "оружия", "ствол", "стволы", "патроны", "отдача"]),
    ("Снаряжение", &["armor", "armour", "armors", "outfit", "outfits", "suit", "suits", "helmet", "helmets", "exo", "exoskeleton", "backpack", "gear", "upgrade", "upgrades", "броня", "брони", "костюм", "костюмы", "шлем", "апгрейд", "апгрейды"]),
    ("Торговля", &["trade", "trader", "traders", "trading", "price", "prices", "economy", "money", "vendor", "vendors", "barter", "торговля", "торговцы", "цены", "экономика"]),
    ("Предметы и лут", &["loot", "item", "items", "artifact", "artifacts", "stash", "stashes", "drop", "drops", "consumable", "consumables", "medkit", "medkits", "food", "repair", "durability", "лут", "тайник", "тайники", "артефакт", "артефакты", "предметы", "ремонт"]),
    ("НПС и мутанты", &["ai", "npc", "npcs", "enemy", "enemies", "mutant", "mutants", "faction", "factions", "spawn", "spawns", "alife", "squad", "squads", "stalkers", "bandit", "bandits", "monolith", "нпс", "мутанты", "мутант", "спавн", "группировки", "враги"]),
    ("Мир и погода", &["weather", "rain", "storm", "fog", "sky", "night", "nights", "emission", "emissions", "anomaly", "anomalies", "blowout", "погода", "аномалии", "выброс", "выбросы", "ночь", "ночи"]),
    ("Графика", &["graphic", "graphics", "visual", "visuals", "texture", "textures", "lighting", "light", "shader", "shaders", "color", "colour", "lut", "4k", "hd", "sharpen", "sharpening", "retexture", "графика", "текстуры", "освещение"]),
    ("Интерфейс и тексты", &["ui", "hud", "interface", "inventory", "map", "minimap", "crosshair", "reticle", "menu", "font", "fonts", "icon", "icons", "compass", "marker", "markers", "localization", "translation", "русификатор", "перевод", "интерфейс", "худ", "прицел", "карта"]),
    ("Звук", &["sound", "sounds", "audio", "music", "ambient", "voice", "voices", "radio", "sfx", "звук", "звуки", "музыка", "озвучка"]),
    ("Анимации", &["animation", "animations", "anim", "anims", "анимации", "анимация"]),
    ("Квесты и диалоги", &["quest", "quests", "dialog", "dialogue", "dialogues", "story", "квест", "квесты", "диалоги"]),
    ("Исправления", &["fix", "fixes", "fixed", "bugfix", "bugfixes", "bug", "bugs", "patch", "hotfix", "unofficial", "фикс", "исправление", "исправления", "патч"]),
    ("Геймплей", &["gameplay", "hardcore", "realistic", "realism", "survival", "balance", "rebalance", "weight", "carry", "stamina", "health", "hunger", "sleep", "bleed", "bleeding", "difficulty", "overhaul", "immersion", "immersive", "геймплей", "хардкор", "реализм", "вес", "выносливость", "баланс"]),
];

pub fn is_ignored_asset(path: &str) -> bool {
    let s = format!("/{}", path.to_lowercase().replace('\\', "/"));
    IGNORE_RX.is_match(&s)
}

pub fn asset_key(path: &str) -> String {
    let k = path.to_lowercase().replace('\\', "/");
    ASSET_EXT_STRIP_RX.replace(&k, "").into_owned()
}

pub fn area_for_path(path: &str) -> &'static str {
    let s = format!("/{}", path.to_lowercase().replace('\\', "/"));
    if IGNORE_RX.is_match(&s) {
        return "-";
    }
    let rules = if ASSET_RX.is_match(&s) {
        &*ASSET_RULES
    } else {
        &*CFG_RULES
    };
    for (label, rx) in rules {
        if rx.is_match(&s) {
            return label;
        }
    }
    "Прочее"
}

pub fn compute_area_stats(files: &[String]) -> Vec<AreaStat> {
    let mut counts: HashMap<&'static str, usize> = HashMap::new();
    let mut seen: HashSet<String> = HashSet::new();
    for f in files {
        let k = asset_key(f);
        if !seen.insert(k) {
            continue;
        }
        let area = area_for_path(f);
        if area == "-" {
            continue;
        }
        *counts.entry(area).or_insert(0) += 1;
    }
    let mut list: Vec<AreaStat> = counts
        .into_iter()
        .map(|(name, count)| AreaStat {
            name: name.to_string(),
            count,
            category: area_to_category(name).to_string(),
        })
        .collect();
    list.sort_by(|a, b| b.count.cmp(&a.count).then_with(|| a.name.cmp(&b.name)));
    list
}

pub fn category_from_areas(areas: &[AreaStat]) -> Option<String> {
    if areas.is_empty() {
        return None;
    }
    let mut by_cat: HashMap<&str, usize> = HashMap::new();
    let mut total = 0usize;
    for a in areas {
        if a.name == "Прочее" {
            continue;
        }
        *by_cat.entry(a.category.as_str()).or_insert(0) += a.count;
        total += a.count;
    }
    if total == 0 {
        return None;
    }
    let (best_cat, best_n) = by_cat.iter().max_by_key(|(_, v)| **v)?;
    if (*best_n as f64) / (total as f64) >= 0.5 {
        return Some((*best_cat).to_string());
    }
    if by_cat.len() >= 3 {
        return Some("Геймплей".to_string());
    }
    Some((*best_cat).to_string())
}

pub fn category_from_name(name: &str) -> Option<String> {
    let split_camel1 = Regex::new(r"([a-z])([A-Z])").unwrap();
    let split_camel2 = Regex::new(r"([A-Z]+)([A-Z][a-z])").unwrap();
    let s = split_camel1.replace_all(name, "$1 $2");
    let s = split_camel2.replace_all(&s, "$1 $2").to_lowercase();
    let tokens: Vec<&str> = s
        .split(|c: char| !c.is_alphanumeric())
        .filter(|t| !t.is_empty())
        .collect();
    if tokens.is_empty() {
        return None;
    }
    for (cat, words) in NAME_RULES {
        for t in &tokens {
            if words.contains(t) {
                return Some((*cat).to_string());
            }
        }
    }
    None
}

pub fn area_summary(areas: &[AreaStat], max: usize) -> String {
    let names: Vec<String> = areas
        .iter()
        .filter(|a| a.name != "Прочее" && a.name != "Прочие ассеты")
        .take(max)
        .map(|a| a.name.to_lowercase())
        .collect();
    if names.is_empty() {
        return String::new();
    }
    let more = areas.len().saturating_sub(names.len());
    let mut s = names.join(", ");
    if more > 1 {
        s.push_str(" и др.");
    }
    let mut chars = s.chars();
    match chars.next() {
        Some(c) => c.to_uppercase().collect::<String>() + chars.as_str(),
        None => String::new(),
    }
}

static CLEAN_P_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?i)(_\d+)?_p$").unwrap());
static CLEAN_WIN_RX: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"(?i)(Stalker2)?-Windows(NoEditor)?(-[A-Za-z]*Content)?$").unwrap());
static CLEAN_PREFIX_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"^[~!z]{2,}[_\-\s]*").unwrap());
static CLEAN_Z_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"(?i)^z_").unwrap());
static CLEAN_NUM_RX: Lazy<Regex> =
    Lazy::new(|| Regex::new(r"^[0-9]{1,3}[_\-\s]+([A-Za-zА-Яа-я])").unwrap());
static CLEAN_CAMEL_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"([a-zа-я])([A-ZА-Я])").unwrap());
static CLEAN_WS_RX: Lazy<Regex> = Lazy::new(|| Regex::new(r"\s+").unwrap());

pub fn clean_mod_name(stem: &str) -> String {
    let s = CLEAN_P_RX.replace(stem, "");
    let s = CLEAN_WIN_RX.replace(&s, "");
    let s = CLEAN_PREFIX_RX.replace(&s, "");
    let s = CLEAN_Z_RX.replace(&s, "");
    let s = CLEAN_NUM_RX.replace(&s, "$1");
    let s = CLEAN_CAMEL_RX.replace_all(&s, "$1 $2");
    let s = s.replace(['_', '-'], " ");
    let s = CLEAN_WS_RX.replace_all(&s, " ").trim().to_string();
    if s.is_empty() {
        stem.to_string()
    } else {
        s
    }
}

pub fn convert_old_category(c: &str) -> String {
    match c {
        "Броня и экипировка" => "Снаряжение",
        "Фракции и AI" => "НПС и мутанты",
        "Mod Framework / UE4SS" => "Скрипты и утилиты",
        "Погода" => "Мир и погода",
        "Фиксы" => "Исправления",
        "Интерфейс" => "Интерфейс и тексты",
        other => other,
    }
    .to_string()
}
