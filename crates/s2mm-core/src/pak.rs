use crate::models::PakIndexResult;
use std::fs::{File, OpenOptions};
use std::io::{Cursor, Read, Seek, SeekFrom};
use std::path::Path;

const PAK_MAGIC: u32 = 0x5A6F_12E1;
const UTOC_MAGIC: &[u8; 16] = b"-==--==--==--==-";
const MAX_INDEX_BYTES: u64 = 256 * 1024 * 1024;

fn open_read_shared(path: &Path) -> std::io::Result<File> {
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE
        OpenOptions::new().read(true).share_mode(0x07).open(path)
    }
    #[cfg(not(windows))]
    {
        OpenOptions::new().read(true).open(path)
    }
}

fn read_i32<R: Read>(r: &mut R) -> std::io::Result<i32> {
    let mut b = [0u8; 4];
    r.read_exact(&mut b)?;
    Ok(i32::from_le_bytes(b))
}

fn read_u32<R: Read>(r: &mut R) -> std::io::Result<u32> {
    let mut b = [0u8; 4];
    r.read_exact(&mut b)?;
    Ok(u32::from_le_bytes(b))
}

fn read_i64<R: Read>(r: &mut R) -> std::io::Result<i64> {
    let mut b = [0u8; 8];
    r.read_exact(&mut b)?;
    Ok(i64::from_le_bytes(b))
}

fn read_u64<R: Read>(r: &mut R) -> std::io::Result<u64> {
    let mut b = [0u8; 8];
    r.read_exact(&mut b)?;
    Ok(u64::from_le_bytes(b))
}

fn read_u8<R: Read>(r: &mut R) -> std::io::Result<u8> {
    let mut b = [0u8; 1];
    r.read_exact(&mut b)?;
    Ok(b[0])
}

fn read_fstring<R: Read>(r: &mut R) -> Result<String, String> {
    let len = read_i32(r).map_err(|e| e.to_string())?;
    if len == 0 {
        return Ok(String::new());
    }
    if len > 0 {
        if len > 65_536 {
            return Err("bad string length".into());
        }
        let mut buf = vec![0u8; len as usize];
        r.read_exact(&mut buf).map_err(|e| e.to_string())?;
        if buf.last() == Some(&0) {
            buf.pop();
        }
        Ok(String::from_utf8_lossy(&buf).into_owned())
    } else {
        if len < -65_536 {
            return Err("bad string length".into());
        }
        let count = (-len) as usize;
        let mut buf = vec![0u8; count * 2];
        r.read_exact(&mut buf).map_err(|e| e.to_string())?;
        let utf16: Vec<u16> = buf
            .chunks_exact(2)
            .map(|c| u16::from_le_bytes([c[0], c[1]]))
            .collect();
        let s = String::from_utf16_lossy(&utf16);
        Ok(s.trim_end_matches('\0').to_string())
    }
}

fn normalize_mount_point(mount: &str) -> String {
    let mut mp = mount.replace('\\', "/");
    while let Some(rest) = mp.strip_prefix("../") {
        mp = rest.to_string();
    }
    mp = mp.trim_start_matches('/').to_string();
    if !mp.is_empty() && !mp.ends_with('/') {
        mp.push('/');
    }
    mp
}

/// Reads the file index from an Unreal Engine `.pak` archive (versions 1..=11).
pub fn read_pak_index(path: &Path) -> PakIndexResult {
    match read_pak_index_inner(path) {
        Ok(res) => res,
        Err(msg) => PakIndexResult {
            status: "error".into(),
            version: 0,
            message: msg,
            files: Vec::new(),
        },
    }
}

fn read_pak_index_inner(path: &Path) -> Result<PakIndexResult, String> {
    let mut fs = open_read_shared(path).map_err(|e| e.to_string())?;
    let len = fs.metadata().map_err(|e| e.to_string())?.len();

    let candidates: &[(u64, u64)] = &[(221, 17), (222, 17), (189, 17), (61, 17), (45, 1), (44, 0)];
    let mut found: Option<(u32, i64, i64, bool, bool)> = None;

    for &(size, magic_off) in candidates {
        if len < size {
            continue;
        }
        fs.seek(SeekFrom::Start(len - size + magic_off))
            .map_err(|e| e.to_string())?;
        let magic = read_u32(&mut fs).map_err(|e| e.to_string())?;
        if magic != PAK_MAGIC {
            continue;
        }
        let ver = read_u32(&mut fs).map_err(|e| e.to_string())?;
        let ok = match size {
            221 => ver == 8 || ver == 10 || ver == 11,
            222 => ver == 9,
            189 => ver == 8,
            61 => ver == 7,
            45 => (4..=6).contains(&ver),
            44 => (1..=3).contains(&ver),
            _ => false,
        };
        if !ok {
            continue;
        }
        let idx_off = read_i64(&mut fs).map_err(|e| e.to_string())?;
        let idx_len = read_i64(&mut fs).map_err(|e| e.to_string())?;
        let enc = if magic_off >= 1 {
            fs.seek(SeekFrom::Start(len - size + magic_off - 1))
                .map_err(|e| e.to_string())?;
            read_u8(&mut fs).map_err(|e| e.to_string())? != 0
        } else {
            false
        };
        found = Some((ver, idx_off, idx_len, enc, size == 189));
        break;
    }

    let Some((ver, idx_off, idx_len, enc, v8a)) = found else {
        return Ok(PakIndexResult {
            status: "unknown".into(),
            version: 0,
            message: "not a .pak file".into(),
            files: Vec::new(),
        });
    };

    if enc {
        return Ok(PakIndexResult {
            status: "encrypted".into(),
            version: ver,
            message: "file index is encrypted".into(),
            files: Vec::new(),
        });
    }

    if idx_off < 0
        || idx_len <= 0
        || (idx_off as u64).saturating_add(idx_len as u64) > len
        || (idx_len as u64) > MAX_INDEX_BYTES
    {
        return Ok(PakIndexResult {
            status: "error".into(),
            version: ver,
            message: "corrupted index".into(),
            files: Vec::new(),
        });
    }

    fs.seek(SeekFrom::Start(idx_off as u64))
        .map_err(|e| e.to_string())?;
    let mut idx = vec![0u8; idx_len as usize];
    fs.read_exact(&mut idx).map_err(|e| e.to_string())?;
    let mut ir = Cursor::new(idx);

    let mount = normalize_mount_point(&read_fstring(&mut ir)?);
    let count = read_u32(&mut ir).map_err(|e| e.to_string())?;
    let mut files = Vec::new();

    if ver >= 10 {
        let _ = read_u64(&mut ir).map_err(|e| e.to_string())?;
        if read_u32(&mut ir).map_err(|e| e.to_string())? != 0 {
            let mut skip = [0u8; 36];
            ir.read_exact(&mut skip).map_err(|e| e.to_string())?;
        }
        if read_u32(&mut ir).map_err(|e| e.to_string())? != 0 {
            let fdi_off = read_i64(&mut ir).map_err(|e| e.to_string())?;
            let fdi_len = read_i64(&mut ir).map_err(|e| e.to_string())?;
            let mut hash = [0u8; 20];
            ir.read_exact(&mut hash).map_err(|e| e.to_string())?;

            if fdi_off < 0
                || fdi_len < 0
                || (fdi_off as u64).saturating_add(fdi_len as u64) > len
                || (fdi_len as u64) > MAX_INDEX_BYTES
            {
                return Err("bad directory index".into());
            }

            fs.seek(SeekFrom::Start(fdi_off as u64))
                .map_err(|e| e.to_string())?;
            let mut fdi = vec![0u8; fdi_len as usize];
            fs.read_exact(&mut fdi).map_err(|e| e.to_string())?;
            let mut fr = Cursor::new(fdi);

            let dir_count = read_u32(&mut fr).map_err(|e| e.to_string())?;
            if dir_count > 2_000_000 {
                return Err("bad directory count".into());
            }
            for _ in 0..dir_count {
                let dn = read_fstring(&mut fr)?;
                let dn = dn.trim_start_matches('/');
                let fc = read_u32(&mut fr).map_err(|e| e.to_string())?;
                if fc > 2_000_000 {
                    return Err("bad file count".into());
                }
                for _ in 0..fc {
                    let fn_name = read_fstring(&mut fr)?;
                    let loc = read_i32(&mut fr).map_err(|e| e.to_string())?;
                    if loc == i32::MIN {
                        continue;
                    }
                    files.push(format!("{mount}{dn}{fn_name}"));
                }
            }
        } else {
            return Ok(PakIndexResult {
                status: "noindex".into(),
                version: ver,
                message: "archive has no filename index".into(),
                files: Vec::new(),
            });
        }
    } else {
        if count > 2_000_000 {
            return Err("bad entry count".into());
        }
        for _ in 0..count {
            let fn_name = read_fstring(&mut ir)?;
            files.push(format!("{mount}{}", fn_name.trim_start_matches('/')));
            let mut skip24 = [0u8; 24];
            ir.read_exact(&mut skip24).map_err(|e| e.to_string())?;
            let comp = if v8a {
                read_u8(&mut ir).map_err(|e| e.to_string())? as u32
            } else {
                read_u32(&mut ir).map_err(|e| e.to_string())?
            };
            if ver == 1 {
                let _ = read_i64(&mut ir).map_err(|e| e.to_string())?;
            }
            let mut hash = [0u8; 20];
            ir.read_exact(&mut hash).map_err(|e| e.to_string())?;
            if ver >= 3 {
                if comp != 0 {
                    let bc = read_u32(&mut ir).map_err(|e| e.to_string())?;
                    if bc > 10_000_000 {
                        return Err("bad block count".into());
                    }
                    ir.seek(SeekFrom::Current((bc as i64) * 16))
                        .map_err(|e| e.to_string())?;
                }
                let _ = read_u8(&mut ir).map_err(|e| e.to_string())?;
                let _ = read_u32(&mut ir).map_err(|e| e.to_string())?;
            }
        }
    }

    Ok(PakIndexResult {
        status: "ok".into(),
        version: ver,
        message: String::new(),
        files,
    })
}

/// Reads the file index from an Unreal Engine IoStore `.utoc` container.
pub fn read_utoc_index(path: &Path) -> PakIndexResult {
    match read_utoc_index_inner(path) {
        Ok(res) => res,
        Err(msg) => PakIndexResult {
            status: "error".into(),
            version: 0,
            message: msg,
            files: Vec::new(),
        },
    }
}

fn read_utoc_index_inner(path: &Path) -> Result<PakIndexResult, String> {
    let mut fs = open_read_shared(path).map_err(|e| e.to_string())?;
    let len = fs.metadata().map_err(|e| e.to_string())?.len();
    let mut h = [0u8; 144];
    if len < 144 {
        return Ok(PakIndexResult {
            status: "unknown".into(),
            version: 0,
            message: "file too small".into(),
            files: Vec::new(),
        });
    }
    fs.read_exact(&mut h).map_err(|e| e.to_string())?;
    if &h[0..16] != UTOC_MAGIC {
        return Ok(PakIndexResult {
            status: "unknown".into(),
            version: 0,
            message: "not a .utoc file".into(),
            files: Vec::new(),
        });
    }

    let u32_at = |o: usize| u32::from_le_bytes([h[o], h[o + 1], h[o + 2], h[o + 3]]) as u64;
    let ver = h[16] as u32;
    let hdr_size = u32_at(20);
    let entry_count = u32_at(24);
    let block_count = u32_at(28);
    let method_count = u32_at(36);
    let method_len = u32_at(40);
    let dir_idx_size = u32_at(48);
    let flags = h[80];
    let seeds = u32_at(84);
    let no_hash = u32_at(96);

    if (flags & 2) != 0 {
        return Ok(PakIndexResult {
            status: "encrypted".into(),
            version: ver,
            message: "file index is encrypted".into(),
            files: Vec::new(),
        });
    }
    if (flags & 8) == 0 || dir_idx_size == 0 {
        return Ok(PakIndexResult {
            status: "noindex".into(),
            version: ver,
            message: "container has no filename index".into(),
            files: Vec::new(),
        });
    }

    let mut off = hdr_size + entry_count * 12 + entry_count * 10;
    if ver >= 5 {
        off += seeds * 4 + no_hash * 4;
    } else if ver >= 4 {
        off += seeds * 4;
    }
    off += block_count * 12 + method_count * method_len;

    if (flags & 4) != 0 {
        fs.seek(SeekFrom::Start(off)).map_err(|e| e.to_string())?;
        let hs = read_i32(&mut fs).map_err(|e| e.to_string())? as u64;
        off += 4 + hs * 2 + block_count * 20;
    }

    if off.saturating_add(dir_idx_size) > len || dir_idx_size > MAX_INDEX_BYTES {
        return Err("bad directory index".into());
    }

    fs.seek(SeekFrom::Start(off)).map_err(|e| e.to_string())?;
    let mut buf = vec![0u8; dir_idx_size as usize];
    fs.read_exact(&mut buf).map_err(|e| e.to_string())?;
    let mut r = Cursor::new(buf);

    let mount = normalize_mount_point(&read_fstring(&mut r)?);
    let dc = read_i32(&mut r).map_err(|e| e.to_string())?;
    if !(0..=5_000_000).contains(&dc) {
        return Err("bad dir count".into());
    }
    let dc = dc as usize;
    let mut d_name = Vec::with_capacity(dc);
    let mut d_child = Vec::with_capacity(dc);
    let mut d_next = Vec::with_capacity(dc);
    let mut d_file = Vec::with_capacity(dc);
    for _ in 0..dc {
        d_name.push(read_u32(&mut r).map_err(|e| e.to_string())?);
        d_child.push(read_u32(&mut r).map_err(|e| e.to_string())?);
        d_next.push(read_u32(&mut r).map_err(|e| e.to_string())?);
        d_file.push(read_u32(&mut r).map_err(|e| e.to_string())?);
    }

    let fc = read_i32(&mut r).map_err(|e| e.to_string())?;
    if !(0..=10_000_000).contains(&fc) {
        return Err("bad file count".into());
    }
    let fc = fc as usize;
    let mut f_name = Vec::with_capacity(fc);
    let mut f_next = Vec::with_capacity(fc);
    for _ in 0..fc {
        f_name.push(read_u32(&mut r).map_err(|e| e.to_string())?);
        f_next.push(read_u32(&mut r).map_err(|e| e.to_string())?);
        let _ = read_u32(&mut r).map_err(|e| e.to_string())?;
    }

    let sc = read_i32(&mut r).map_err(|e| e.to_string())?;
    if !(0..=10_000_000).contains(&sc) {
        return Err("bad string count".into());
    }
    let sc = sc as usize;
    let mut strs = Vec::with_capacity(sc);
    for _ in 0..sc {
        strs.push(read_fstring(&mut r)?);
    }

    let none = u32::MAX;
    let mut files = Vec::new();
    if dc > 0 {
        let mut stack: Vec<(u32, String)> = vec![(0, String::new())];
        let mut guard = 0usize;
        while let Some((di_u, mut prefix)) = stack.pop() {
            guard += 1;
            if guard > 5_000_000 {
                return Err("directory loop".into());
            }
            let di = di_u as usize;
            if di >= dc {
                continue;
            }
            let nm = d_name[di];
            if nm != none && (nm as usize) < sc {
                prefix.push_str(&strs[nm as usize]);
                prefix.push('/');
            }
            let mut fi = d_file[di];
            let mut fguard = 0usize;
            while fi != none && (fi as usize) < fc && fguard < 10_000_000 {
                fguard += 1;
                let fnm = f_name[fi as usize];
                if (fnm as usize) < sc {
                    files.push(format!("{mount}{prefix}{}", strs[fnm as usize]));
                }
                fi = f_next[fi as usize];
            }
            let mut ci = d_child[di];
            let mut cguard = 0usize;
            while ci != none && (ci as usize) < dc && cguard < 5_000_000 {
                cguard += 1;
                stack.push((ci, prefix.clone()));
                ci = d_next[ci as usize];
            }
        }
    }

    Ok(PakIndexResult {
        status: "ok".into(),
        version: ver,
        message: String::new(),
        files,
    })
}
