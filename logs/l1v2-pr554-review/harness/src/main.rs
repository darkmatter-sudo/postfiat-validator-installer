//! Review harness for postfiatorg/postfiatl1v2 PR #554 (crates/state_engine, head 6286023).
//! Every subcommand prints plain `KEY k=v ...` lines; edge.py drives the cases.
//!   vectors DIR          Part S section 6 fixture through the engine: the 11 table values
//!   recovery DIR         the six section 6 height-one recovery examples
//!   write DIR ACK N      create or open, submit heights up to N, append each returned tip to ACK
//!                        env: CKPT_EVERY (cut at every k-th height), BIG (first value size),
//!                        RESERVE (disk reserve), KILL_AT=event:n + KILL_PHASE=submit|ckpt|any
//!                        (SIGKILL inside the engine's I/O hook), TRACE_EVENTS=1
//!   inspect DIR [ACK]    fresh open; tip, root, independent model root, row equality, ack check
//!                        (env ANCHOR=height:tip_id:CURRENT opens with a trusted anchor)
//!   files DIR            read-only listing: GENESIS, CURRENT, manifests, segments, tree digest
//!   hold DIR SECS        open and keep the writer for SECS seconds
//!   create DIR           create an empty store (two-process create race)
use postfiat_state_engine::*;
use sha2::Sha256;
use sha3::{Digest, Sha3_384};
use std::{
    collections::BTreeMap,
    env, fs,
    io::{self, Write},
    path::Path,
    process::exit,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc,
    },
};

type Rows = BTreeMap<Vec<u8>, Vec<u8>>;

fn h384(t: u8, parts: &[&[u8]]) -> Hash {
    let mut h = Sha3_384::new();
    h.update([t]);
    for p in parts {
        h.update(p);
    }
    h.finalize().into()
}
fn sha(b: &[u8]) -> String {
    hexs(&Sha256::digest(b))
}
fn hexs(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}
fn invalid(m: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, m)
}
fn envnum(name: &str, default: u64) -> u64 {
    env::var(name).ok().map_or(default, |v| v.parse().expect(name))
}
fn out(line: String) {
    println!("{line}");
    io::stdout().flush().unwrap();
}

/// Independent sorted recursive fold of the Part S tree (the construction of the spec's
/// scripts/test-ledger-state-spec state_root), written without the engine's tree code.
fn model_root(rows: &Rows) -> Hash {
    fn fold(e: &[(Hash, Hash)], bit: usize) -> Hash {
        match e {
            [] => [0; 48],
            [(_, leaf)] => *leaf,
            _ => {
                let mid = e.partition_point(|(p, _)| p[bit / 8] & (0x80 >> (bit % 8)) == 0);
                h384(1, &[&fold(&e[..mid], bit + 1), &fold(&e[mid..], bit + 1)])
            }
        }
    }
    let mut entries: Vec<(Hash, Hash)> = rows
        .iter()
        .map(|(k, v)| {
            let p = h384(3, &[k]);
            (p, h384(0, &[&p, &h384(2, &[v])]))
        })
        .collect();
    entries.sort();
    fold(&entries, 0)
}
fn wrapped(root: &Hash) -> Hash {
    wrap(b"T", &[0; 48], 1, root).unwrap()
}

// ---- deterministic workload: evidence = tag (D due / N) + ops (klen u8, key, vlen u32 | u32::MAX = delete, value)
fn mix(s: &mut u64) -> u64 {
    *s = s.wrapping_add(0x9e3779b97f4a7c15);
    let mut x = *s;
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d049bb133111eb);
    x ^ (x >> 31)
}
fn evidence(h: u64, big: usize) -> Vec<u8> {
    let mut s = h ^ 0x7072_3535_34;
    let mut e = vec![if h % 4 == 0 { b'D' } else { b'N' }];
    for i in 0..3 + h % 5 {
        let r = mix(&mut s);
        let key = format!("k{:02}", r % 97).into_bytes();
        e.push(key.len() as u8);
        e.extend(&key);
        if r % 7 == 0 {
            e.extend(u32::MAX.to_be_bytes());
        } else {
            let n = if big > 0 && i == 0 { big } else { (r >> 8) as usize % 200 };
            e.extend((n as u32).to_be_bytes());
            e.extend((0..n).map(|j| (r >> 16) as u8 ^ j as u8));
        }
    }
    e
}
/// Ops in evidence order; a later op on the same key wins.
fn parse(e: &[u8]) -> io::Result<(bool, BTreeMap<Vec<u8>, Option<Vec<u8>>>)> {
    let (&tag, mut rest) = e.split_first().ok_or_else(|| invalid("empty evidence"))?;
    let mut ops = BTreeMap::new();
    while !rest.is_empty() {
        let kl = rest[0] as usize;
        if rest.len() < 5 + kl {
            return Err(invalid("short op"));
        }
        let key = rest[1..1 + kl].to_vec();
        let n = u32::from_be_bytes(rest[1 + kl..5 + kl].try_into().unwrap());
        rest = &rest[5 + kl..];
        if n == u32::MAX {
            ops.insert(key, None);
        } else {
            let n = n as usize;
            if rest.len() < n {
                return Err(invalid("short value"));
            }
            ops.insert(key, Some(rest[..n].to_vec()));
            rest = &rest[n..];
        }
    }
    Ok((tag == b'D', ops))
}
fn apply(rows: &mut Rows, ops: &BTreeMap<Vec<u8>, Option<Vec<u8>>>) {
    for (k, v) in ops {
        match v {
            Some(v) => rows.insert(k.clone(), v.clone()),
            None => rows.remove(k),
        };
    }
}
/// Deterministic interpreter. Deletes of absent keys are dropped; due heights sign the
/// wrapped root of the independently folded post-state.
fn verify(p: &View, e: &[u8]) -> io::Result<Block> {
    let (due, ops) = parse(e)?;
    let mut changes = vec![];
    for (k, v) in &ops {
        match v {
            Some(v) => changes.push(Change::Put(k.clone(), v.clone())),
            None if p.get(k)?.is_some() => changes.push(Change::Delete(k.clone())),
            None => {}
        }
    }
    let signed_root = if due {
        let mut rows = Rows::new();
        p.visit(|k, v| {
            rows.insert(k.to_vec(), v.to_vec());
            Ok(())
        })?;
        apply(&mut rows, &ops);
        Some(wrapped(&model_root(&rows)))
    } else {
        None
    };
    Ok(Block {
        height: p.height() + 1,
        parent: p.id(),
        id: h384(7, &[&p.id(), e]),
        version: 1,
        prior: p.checkpoint(),
        due,
        signed_root,
        receipts: vec![],
        changes,
    })
}
fn cfg(record: usize, reserve: u64) -> Config {
    Config::new(
        Origin {
            chain_id: b"T".to_vec(),
            genesis_digest: [0; 48],
            version: 1,
            parent_id: [0; 48],
            wrapped_root: wrapped(&[0; 48]),
        },
        Limits {
            record,
            stage: 8 << 20,
            resident: 1 << 30,
            leases: 16,
            disk_reserve: reserve,
        },
        &(0..32).collect::<Vec<u8>>(),
    )
    .unwrap()
}
fn unhex(s: &str) -> Vec<u8> {
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
}
/// ANCHOR=height:tip_id_hex:current_hex provisions a trusted anchor (taken by the driver from
/// the writer's own CKPT output, i.e. outside the store) for inspect.
fn work_cfg() -> Config {
    let c = cfg(1 << 20, envnum("RESERVE", 1 << 20));
    match env::var("ANCHOR") {
        Ok(a) => {
            let f: Vec<&str> = a.split(':').collect();
            c.with_anchor(Anchor {
                chain_id: b"T".to_vec(),
                genesis_digest: [0; 48],
                height: f[0].parse().unwrap(),
                tip_id: unhex(f[1]).try_into().unwrap(),
                manifest: unhex(f[2]).try_into().unwrap(),
            })
        }
        Err(_) => c,
    }
}

// ---- file listing (never writes)
fn segs(dir: &Path, sub: &str) -> String {
    let mut v: Vec<_> = fs::read_dir(dir.join(sub))
        .map(|r| {
            r.filter_map(|e| e.ok())
                .map(|e| {
                    let len = e.metadata().map(|m| m.len()).unwrap_or(0);
                    format!("{}:{}", e.file_name().to_string_lossy(), len)
                })
                .collect()
        })
        .unwrap_or_default();
    v.sort();
    if v.is_empty() {
        "-".into()
    } else {
        v.join(",")
    }
}
fn tree_digest(dir: &Path) -> String {
    fn walk(base: &Path, d: &Path, acc: &mut Vec<(String, Vec<u8>)>) {
        let Ok(rd) = fs::read_dir(d) else { return };
        for e in rd.flatten() {
            let p = e.path();
            let rel = p.strip_prefix(base).unwrap().to_string_lossy().into_owned();
            if p.is_dir() {
                acc.push((rel + "/", vec![]));
                walk(base, &p, acc);
            } else {
                acc.push((rel, fs::read(&p).unwrap_or_else(|_| b"<unreadable>".to_vec())));
            }
        }
    }
    let mut acc = vec![];
    walk(dir, dir, &mut acc);
    acc.sort();
    let mut h = Sha256::new();
    for (p, b) in &acc {
        h.update((p.len() as u64).to_be_bytes());
        h.update(p.as_bytes());
        h.update((b.len() as u64).to_be_bytes());
        h.update(b);
    }
    format!("{} files={}", hexs(&h.finalize()), acc.len())
}
fn files(dir: &Path) {
    let rd = |n: &str| fs::read(dir.join(n)).map(|b| hexs(&b)).unwrap_or_else(|e| format!("<{e}>"));
    let current = rd("CURRENT");
    out(format!("FILES GENESIS={} CURRENT={}", rd("GENESIS"), current));
    if let Ok(m) = fs::read(dir.join("gen").join(&current).join("manifest")) {
        let rows = fs::read(dir.join("gen").join(&current).join("rows")).unwrap_or_default();
        out(format!(
            "FILES manifest_len={} manifest_sha256={} sha256_matches_CURRENT={} rows_len={} rows_sha256={}",
            m.len(),
            sha(&m),
            sha(&m) == current,
            rows.len(),
            sha(&rows)
        ));
        out(format!("FILES manifest_hex={}", hexs(&m)));
    } else {
        out("FILES manifest=<missing for CURRENT>".into());
    }
    out(format!(
        "FILES gen=[{}] wal=[{}] archive=[{}]",
        segs(dir, "gen"),
        segs(dir, "wal"),
        segs(dir, "archive")
    ));
    out(format!("FILES tree_sha256={}", tree_digest(dir)));
}

fn last_wal_len(dir: &Path) -> u64 {
    let mut v: Vec<_> = fs::read_dir(dir.join("wal")).unwrap().flatten().map(|e| e.path()).collect();
    v.sort();
    v.last().map_or(0, |p| fs::metadata(p).unwrap().len())
}
fn checkpoint(db: &mut Engine) -> io::Result<()> {
    let c = db.begin_checkpoint(0)?;
    let built = c.build()?;
    db.finish_checkpoint(built)?;
    db.collect()
}

fn write(dir: &Path, ack: &Path, n: u64) {
    let every = envnum("CKPT_EVERY", 0);
    let big = envnum("BIG", 0) as usize;
    let in_ckpt = Arc::new(AtomicBool::new(false));
    let kill = env::var("KILL_AT").ok().map(|s| {
        let (name, nth) = s.rsplit_once(':').expect("KILL_AT=event:n");
        (name.to_string(), nth.parse::<u64>().unwrap())
    });
    let phase = env::var("KILL_PHASE").unwrap_or_else(|_| "any".into());
    let trace = env::var("TRACE_EVENTS").is_ok_and(|v| v == "1");
    let seen = Arc::new(AtomicU64::new(0));
    let flag = in_ckpt.clone();
    let c = work_cfg().with_io_hook(move |name| {
        let ck = flag.load(Ordering::SeqCst);
        if trace {
            eprintln!("EVENT phase={} name={name}", if ck { "ckpt" } else { "submit" });
        }
        if let Some((k, nth)) = &kill {
            let armed = match phase.as_str() {
                "ckpt" => ck,
                "submit" => !ck,
                _ => true,
            };
            if armed && name == k && seen.fetch_add(1, Ordering::SeqCst) + 1 == *nth {
                out(format!("SIGKILL self at event=\"{name}\" occurrence={nth} phase={phase}"));
                unsafe { libc::kill(libc::getpid(), libc::SIGKILL) };
            }
        }
        Ok(())
    });
    let opened = if dir.exists() {
        Engine::open(dir, c, verify, None)
    } else {
        Engine::create(dir, c, std::iter::empty(), verify, None)
    };
    let mut db = match opened {
        Ok(db) => db,
        Err(e) => {
            out(format!("OPEN_ERR kind={:?} err={e}", e.kind()));
            exit(2)
        }
    };
    let mut acks = fs::OpenOptions::new().create(true).append(true).open(ack).unwrap();
    let start = db.view().unwrap().height() + 1;
    out(format!("WRITE start={start} target={n} ckpt_every={every} big={big}"));
    for h in start..=n {
        let e = evidence(h, big);
        let id = h384(7, &[&db.view().unwrap().id(), &e]);
        match db.submit(h, id, &e) {
            Ok(t) => {
                writeln!(acks, "{} {}", t.0, hexs(&t.1)).unwrap();
                acks.sync_data().unwrap();
                out(format!("ACK h={h} id={} wal_end={}", hexs(&t.1), last_wal_len(dir)));
            }
            Err(err) => {
                out(format!("SUBMIT_ERR h={h} kind={:?} err={err} wal_end={}", err.kind(), last_wal_len(dir)));
                exit(3)
            }
        }
        if every > 0 && h % every == 0 {
            in_ckpt.store(true, Ordering::SeqCst);
            let r = checkpoint(&mut db);
            in_ckpt.store(false, Ordering::SeqCst);
            match r {
                Ok(()) => out(format!("CKPT h={h} CURRENT={}", hexs(&fs::read(dir.join("CURRENT")).unwrap()))),
                Err(err) => {
                    out(format!("CKPT_ERR h={h} kind={:?} err={err}", err.kind()));
                    exit(4)
                }
            }
        }
    }
    out(format!("DONE height={}", db.view().unwrap().height()));
}

fn inspect(dir: &Path, ack: Option<&Path>) {
    let big = envnum("BIG", 0) as usize;
    let db = match Engine::open(dir, work_cfg(), verify, None) {
        Ok(db) => db,
        Err(e) => {
            out(format!("OPEN_ERR kind={:?} err={e}", e.kind()));
            return;
        }
    };
    let v = db.view().unwrap();
    let h = v.height();
    let mut rows = Rows::new();
    for i in 1..=h {
        apply(&mut rows, &parse(&evidence(i, big)).unwrap().1);
    }
    let model = model_root(&rows);
    let mut mismatched = 0;
    for (k, val) in &rows {
        if v.get(k).unwrap().as_ref() != Some(val) {
            mismatched += 1;
        }
    }
    let mut visited = 0u64;
    v.visit(|_, _| {
        visited += 1;
        Ok(())
    })
    .unwrap();
    out(format!(
        "OPEN_OK height={h} id={} root={} wrapped={} checkpoint_h={} checkpoint_id={} rows={}",
        hexs(&v.id()),
        hexs(&v.root()),
        hexs(&v.wrapped()),
        v.checkpoint().0,
        hexs(&v.checkpoint().1),
        v.rows()
    ));
    out(format!(
        "MODEL height={h} independent_root={} root_match={} model_rows={} visited_rows={} row_value_mismatches={mismatched}",
        hexs(&model),
        model == v.root(),
        rows.len(),
        visited
    ));
    if let Some(ack) = ack {
        let text = fs::read_to_string(ack).unwrap_or_default();
        let acked: Vec<(u64, String)> = text
            .lines()
            .filter_map(|l| l.split_once(' ').map(|(a, b)| (a.parse().unwrap(), b.to_string())))
            .collect();
        let (ah, aid) = acked.last().cloned().unwrap_or((0, String::new()));
        let id_ok = if h == ah && !acked.is_empty() { (hexs(&v.id()) == aid).to_string() } else { "n/a".into() };
        out(format!(
            "ACKCHECK last_acked_h={ah} recovered_h={h} acked_prefix_kept={} unacked_extra={} id_equals_last_ack={id_ok}",
            h >= ah,
            h.saturating_sub(ah)
        ));
    }
    drop(v);
    drop(db);
    files(dir);
}

// ---- Part S section 6 fixture
fn spec_rows(h: u64) -> Rows {
    let mut r = Rows::new();
    match h {
        1 => {
            r.insert(b"a".to_vec(), vec![]);
        }
        2 | 3 => {
            for (k, v) in [(b"a", b"v".as_slice()), (b"b", b"v"), (b"d", b""), (b"e", b"x")] {
                r.insert(k.to_vec(), v.to_vec());
            }
            if h == 3 {
                r.remove(b"e".as_slice());
            }
        }
        _ => {}
    }
    r
}
fn spec_verify(p: &View, e: &[u8]) -> io::Result<Block> {
    let put = |k: &[u8], v: &[u8]| Change::Put(k.to_vec(), v.to_vec());
    let (id, due, changes) = match (e, p.height()) {
        (b"X", 0) => ([0x11; 48], true, vec![put(b"a", b"")]),
        (b"Y", 1) => ([0x22; 48], false, vec![put(b"a", b"v"), put(b"b", b"v"), put(b"d", b""), put(b"e", b"x")]),
        (b"Z", 2) => ([0x33; 48], true, vec![Change::Delete(b"e".to_vec())]),
        _ => return Err(io::Error::other("not in the fixture")),
    };
    Ok(Block {
        height: p.height() + 1,
        parent: p.id(),
        id,
        version: 1,
        prior: p.checkpoint(),
        due,
        signed_root: due.then(|| wrapped(&model_root(&spec_rows(p.height() + 1)))),
        receipts: vec![],
        changes,
    })
}
fn vectors(dir: &Path) {
    let wal = |n: u64| fs::read(dir.join("wal").join(format!("{n:016x}"))).unwrap();
    let mut db = Engine::create(dir, cfg(1 << 20, 0), std::iter::empty(), spec_verify, None).unwrap();
    db.submit(1, [0x11; 48], b"X").unwrap();
    let v1 = db.view().unwrap();
    let rec1 = wal(1);
    checkpoint(&mut db).unwrap();
    db.submit(2, [0x22; 48], b"Y").unwrap();
    let rec2_len = wal(2).len();
    db.submit(3, [0x33; 48], b"Z").unwrap();
    let w2 = wal(2);
    checkpoint(&mut db).unwrap();
    let current = fs::read(dir.join("CURRENT")).unwrap();
    let g = dir.join("gen").join(hexs(&current));
    let manifest = fs::read(g.join("manifest")).unwrap();
    let pair = bare_root([(b"b".as_slice(), b"v".as_slice()), (b"a".as_slice(), b"".as_slice())]).unwrap();
    let vals: [(&str, String); 11] = [
        ("put_a_empty_root (engine view at 1)", hexs(&v1.root())),
        ("then_put_b_v_root (crate bare_root, reverse order)", hexs(&pair)),
        ("wrapped_root_at_1 (engine view)", hexs(&v1.wrapped())),
        ("mac_a_empty (bytes len-80..len-32 of WAL record 1)", hexs(&rec1[rec1.len() - 80..rec1.len() - 32])),
        ("sha256_record_1 (wal/..01)", sha(&rec1)),
        ("sha256_record_2 (wal/..02 prefix)", sha(&w2[..rec2_len])),
        ("sha256_record_3 (wal/..02 suffix)", sha(&w2[rec2_len..])),
        ("rows_at_3 (gen/CURRENT/rows)", hexs(&fs::read(g.join("rows")).unwrap())),
        ("archive_commitment_A3 (manifest[258..290])", hexs(&manifest[258..290])),
        ("manifest_at_3", hexs(&manifest)),
        ("CURRENT_at_3", hexs(&current)),
    ];
    out(format!("VECTOR record_1_len={} (spec: 377)", rec1.len()));
    out(format!(
        "VECTOR independent_fold_matches_engine at1={} at3={}",
        model_root(&spec_rows(1)) == v1.root(),
        model_root(&spec_rows(3)) == db.view().unwrap().root()
    ));
    for (i, (name, v)) in vals.iter().enumerate() {
        out(format!("VECTOR {} {name} = {v}", i + 1));
    }
    out(format!(
        "VECTOR archive/..01={} archive/..02={}",
        hexs(&fs::read(dir.join("archive/0000000000000001")).unwrap()),
        hexs(&fs::read(dir.join("archive/0000000000000002")).unwrap())
    ));
}

fn recovery(base: &Path) {
    fs::create_dir_all(base).unwrap();
    let spec_cfg = || cfg(1024, 0);
    let wal1 = |d: &Path| d.join("wal/0000000000000001");
    let fresh = |name: &str| {
        let d = base.join(name);
        drop(Engine::create(&d, spec_cfg(), std::iter::empty(), spec_verify, None).unwrap());
        d
    };
    let open = |d: &Path| Engine::open(d, spec_cfg(), spec_verify, None);
    let d = fresh("source");
    let mut db = open(&d).unwrap();
    db.submit(1, [0x11; 48], b"X").unwrap();
    drop(db);
    let rec = fs::read(wal1(&d)).unwrap();
    out(format!("RECOVERY record_len={} sha256={}", rec.len(), sha(&rec)));
    let mut matched = 0;
    let mut report = |n: &str, expected: &str, actual: String, ok: bool| {
        matched += ok as u32;
        out(format!(
            "RECOVERY {n} expected=\"{expected}\" actual=\"{actual}\" {}",
            if ok { "MATCH" } else { "MISMATCH" }
        ));
    };
    // 1. first 376 bytes: truncate to zero, sync, keep genesis
    let d1 = fresh("r1");
    fs::write(wal1(&d1), &rec[..376]).unwrap();
    let r = open(&d1).map(|db| db.view().unwrap().height());
    let len = fs::metadata(wal1(&d1)).unwrap().len();
    report("1 first-376-bytes", "open ok, height 0, wal/..01 truncated to 0", format!("{r:?} wal_len={len}"), matches!(r, Ok(0)) && len == 0);
    // 2. same 376 bytes, declared total 378: halt
    let d2 = fresh("r2");
    let mut wrong = rec[..376].to_vec();
    wrong[..8].copy_from_slice(&378u64.to_be_bytes());
    fs::write(wal1(&d2), &wrong).unwrap();
    let r = open(&d2).map(|_| ());
    let same = fs::read(wal1(&d2)).unwrap() == wrong;
    report("2 declared-total-378", "open refused, bytes unchanged", format!("{:?} unchanged={same}", r.err().map(|e| e.to_string())), open(&d2).is_err() && same);
    // 3. wrong first magic byte, or length alone 0 / 219 / 1025: halt before truncation
    let mut magic = rec[..9].to_vec();
    magic[8] ^= 1;
    for (n, defect) in [
        ("3a magic-byte-flipped", magic),
        ("3b length-0", 0u64.to_be_bytes().to_vec()),
        ("3c length-219", 219u64.to_be_bytes().to_vec()),
        ("3d length-1025", 1025u64.to_be_bytes().to_vec()),
    ] {
        let dn = fresh(&n[..2]);
        fs::write(wal1(&dn), &defect).unwrap();
        let r = open(&dn).map(|_| ());
        let same = fs::read(wal1(&dn)).unwrap() == defect;
        report(n, "open refused, bytes unchanged", format!("{:?} unchanged={same}", r.as_ref().err().map(|e| e.to_string())), r.is_err() && same);
    }
    // 4. all 377 bytes, no acknowledgement: replay once; retry (1, 11..11, X) returns that tip
    let d4 = fresh("r4");
    fs::write(wal1(&d4), &rec).unwrap();
    let mut db = open(&d4).unwrap();
    let h = db.view().unwrap().height();
    let retry = db.submit(1, [0x11; 48], b"X").map(|t| (t.0, hexs(&t.1[..2])));
    drop(db);
    let same = fs::read(wal1(&d4)).unwrap() == rec;
    report("4 complete-unacked", "height 1, retry returns (1, 1111..), wal unchanged", format!("height={h} retry={retry:?} wal_unchanged={same}"), h == 1 && matches!(&retry, Ok((1, s)) if s == "1111") && same);
    // 5. all 377 bytes + empty successor 2: resume in 2; a successor named 3 is a gap
    let d5 = fresh("r5");
    fs::write(wal1(&d5), &rec).unwrap();
    fs::write(d5.join("wal/0000000000000003"), b"").unwrap();
    let gap = open(&d5).map(|_| ());
    fs::rename(d5.join("wal/0000000000000003"), d5.join("wal/0000000000000002")).unwrap();
    let mut db = open(&d5).unwrap();
    let h = db.view().unwrap().height();
    let y = db.submit(2, [0x22; 48], b"Y").map(|t| t.0);
    let l2 = fs::metadata(d5.join("wal/0000000000000002")).unwrap().len();
    let same1 = fs::read(wal1(&d5)).unwrap() == rec;
    drop(db);
    report("5 empty-successor", "successor 3 refused as gap; with 2: height 1, next record appended to ..02, ..01 unchanged",
        format!("gap={:?} height={h} submit2={y:?} wal2_len={l2} wal1_unchanged={same1}", gap.as_ref().err().map(|e| e.to_string())),
        gap.is_err() && h == 1 && matches!(y, Ok(2)) && l2 > 0 && same1);
    // 6. CURRENT selects cut 1, WAL at 1 and 2: start at 2; segment 1 reclaimable after lease release
    let d6 = fresh("r6");
    fs::write(wal1(&d6), &rec).unwrap();
    fs::write(d6.join("wal/0000000000000002"), b"").unwrap();
    let mut db = open(&d6).unwrap();
    let pin = db.view().unwrap();
    checkpoint(&mut db).unwrap();
    drop(db);
    let both = wal1(&d6).exists() && d6.join("wal/0000000000000002").exists();
    let mut db = open(&d6).unwrap();
    let h = db.view().unwrap().height();
    let cut = db.view().unwrap().checkpoint().0;
    let y = db.submit(2, [0x22; 48], b"Y").map(|t| t.0);
    let held = wal1(&d6).exists();
    drop(pin);
    db.collect().unwrap();
    let gone = !wal1(&d6).exists();
    report("6 cut-1-wal-1-and-2", "reopen at height 1 (cut 1), next record goes to ..02, ..01 kept while leased and reclaimed after release",
        format!("both_after_cut={both} height={h} cut={cut} submit2={y:?} wal1_while_leased={held} wal1_reclaimed={gone}"),
        both && h == 1 && cut == 1 && matches!(y, Ok(2)) && held && gone);
    out(format!("RECOVERY matched {matched}/9 checks (6 examples; example 3 has 4 variants)"));
}

fn main() {
    let a: Vec<String> = env::args().collect();
    let p = |i: usize| Path::new(&a[i]);
    match a.get(1).map(String::as_str) {
        Some("vectors") => vectors(p(2)),
        Some("recovery") => recovery(p(2)),
        Some("write") => write(p(2), p(3), a[4].parse().unwrap()),
        Some("inspect") => inspect(p(2), a.get(3).map(Path::new)),
        Some("files") => files(p(2)),
        Some("hold") => {
            match Engine::open(p(2), work_cfg(), verify, None) {
                Ok(db) => {
                    out(format!("HOLDING height={}", db.view().unwrap().height()));
                    std::thread::sleep(std::time::Duration::from_secs(a[3].parse().unwrap()));
                    drop(db);
                    out("RELEASED".into());
                }
                Err(e) => out(format!("OPEN_ERR kind={:?} err={e}", e.kind())),
            }
        }
        Some("create") => match Engine::create(p(2), work_cfg(), std::iter::empty(), verify, None) {
            Ok(_) => out("CREATE_OK".into()),
            Err(e) => out(format!("CREATE_ERR kind={:?} err={e}", e.kind())),
        },
        _ => {
            eprintln!("usage: pr554-edge vectors|recovery|write|inspect|files|hold|create ...");
            exit(64)
        }
    }
}
