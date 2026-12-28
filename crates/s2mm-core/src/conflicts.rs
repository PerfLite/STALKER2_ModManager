use crate::classify::{asset_key, is_ignored_asset};
use crate::models::{DiskUnit, GameLayout, ModRecord};
use crate::scanner::compare_pak_order;
use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone)]
pub struct ConflictPair {
    pub self_id: String,
    pub other_id: String,
    pub files: Vec<String>,
    /// "self", "other", or "mixed"
    pub winner: String,
}

/// Normalizes internal archive files into deduplicated conflict keys and representative paths.
pub fn build_asset_keys(files: &[String]) -> (Vec<String>, Vec<String>) {
    let mut keys = Vec::new();
    let mut paths = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    for f in files {
        if is_ignored_asset(f) {
            continue;
        }
        let k = asset_key(f);
        if seen.insert(k.clone()) {
            keys.push(k);
            paths.push(f.clone());
        }
    }
    (keys, paths)
}

/// Computes all pairwise file-level conflicts across pak units.
pub fn build_conflict_pairs(
    game: &GameLayout,
    entries: &[(&ModRecord, &DiskUnit, Vec<String>, Vec<String>)],
) -> Vec<ConflictPair> {
    // key -> (first_unit_idx, first_path_idx)
    let mut first: HashMap<&str, (usize, usize)> = HashMap::new();
    let mut coll: HashMap<&str, Vec<usize>> = HashMap::new();

    for (i, (_, _, akeys, _)) in entries.iter().enumerate() {
        for (p, k) in akeys.iter().enumerate() {
            if let Some(&(first_i, _)) = first.get(k.as_str()) {
                let list = coll.entry(k.as_str()).or_insert_with(|| vec![first_i]);
                list.push(i);
            } else {
                first.insert(k.as_str(), (i, p));
            }
        }
    }

    if coll.is_empty() {
        return Vec::new();
    }

    // Rank units by load order (higher rank wins).
    let mut sorted: Vec<usize> = (0..entries.len()).collect();
    sorted.sort_by(|&a, &b| compare_pak_order(game, entries[a].1, entries[b].1));
    let mut rank = vec![0usize; entries.len()];
    for (r, &idx) in sorted.iter().enumerate() {
        rank[idx] = r;
    }

    // Group collisions by exact set of colliding unit indices.
    let mut combos: HashMap<Vec<usize>, Vec<String>> = HashMap::new();
    for (key, idx_list) in coll {
        let &(fi, fp) = first.get(key).unwrap();
        let path = entries[fi].3[fp].clone();
        combos.entry(idx_list).or_default().push(path);
    }

    struct PairAcc {
        self_id: String,
        other_id: String,
        files: HashSet<String>,
        wins: usize,
        loses: usize,
    }

    let mut pairs: HashMap<(String, String), PairAcc> = HashMap::new();

    for (idx, paths) in combos {
        let count = paths.len();
        for &ix in &idx {
            for &iy in &idx {
                if ix == iy {
                    continue;
                }
                let a = entries[ix].0;
                let b = entries[iy].0;
                if a.id == b.id {
                    continue;
                }
                let pk = (a.id.clone(), b.id.clone());
                let acc = pairs.entry(pk).or_insert_with(|| PairAcc {
                    self_id: a.id.clone(),
                    other_id: b.id.clone(),
                    files: HashSet::new(),
                    wins: 0,
                    loses: 0,
                });
                for p in &paths {
                    acc.files.insert(p.clone());
                }
                if rank[ix] > rank[iy] {
                    acc.wins += count;
                } else {
                    acc.loses += count;
                }
            }
        }
    }

    pairs
        .into_values()
        .map(|acc| {
            let winner = if acc.loses > 0 && acc.wins == 0 {
                "other"
            } else if acc.loses > 0 {
                "mixed"
            } else {
                "self"
            }
            .to_string();
            let mut files: Vec<String> = acc.files.into_iter().collect();
            files.sort();
            ConflictPair {
                self_id: acc.self_id,
                other_id: acc.other_id,
                files,
                winner,
            }
        })
        .collect()
}
