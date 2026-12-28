//! A file encrypted with a password: a backup (`archive::export_backup`) with one set.
//!
//! The password makes an AES-256 key (Argon2id with a random salt of the file's own). The content is
//! cut into chunks of 1 MiB, each sealed with AES-256-GCM under a random nonce, so it can be written
//! and read in any order without the plain content ever being on the disk. What is sealed with a
//! chunk (its place, and whether it is the last one) makes chunks that were moved, dropped or cut
//! off at the end show as damage.
//!
//! Layout: header (magic, Argon2 cost, chunk size, salt, nonce, tag: an empty message sealed with
//! the key, which tells a wrong password from a damaged file), then the chunks (nonce, content, tag).
use anyhow::{bail, Context};
use rand::RngCore;
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, AES_256_GCM};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;
use zeroize::Zeroizing;

const MAGIC: &[u8; 8] = b"TLSEALD1";
const CHUNK: usize = 1 << 20;
const NONCE: usize = 12;
const TAG: usize = 16;
/// Magic, cost (memory in KiB, passes, lanes), chunk size, salt, nonce; then the tag.
const PLAIN_HEADER: usize = 8 + 4 * 4 + 16 + NONCE;
const HEADER: usize = PLAIN_HEADER + TAG;
const SEALED_CHUNK: u64 = (NONCE + CHUNK + TAG) as u64;

/// What making the key costs: 64 MiB, three passes (a phone does it in well under a second).
const COST: Cost = Cost { memory: 64 * 1024, passes: 3, lanes: 1 };
#[derive(Clone, Copy)]
struct Cost { memory: u32, passes: u32, lanes: u32 }

/// The password is not the file's.
#[derive(Debug)]
pub struct WrongPassword;
impl std::fmt::Display for WrongPassword { fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { f.write_str(&tr!("pack.wrongPassword")) } }
impl std::error::Error for WrongPassword {}

fn damaged() -> io::Error { io::Error::new(io::ErrorKind::InvalidData, tr!("pack.sealedDamaged").to_string()) }

struct Cipher { key: LessSafeKey, salt: [u8; 16] }

impl Cipher {
    fn new(password: &str, salt: [u8; 16], cost: Cost) -> anyhow::Result<Cipher> {
        let params = argon2::Params::new(cost.memory, cost.passes, cost.lanes, Some(32)).map_err(|e| anyhow::anyhow!("{e}"))?;
        let mut key = Zeroizing::new([0u8; 32]);
        argon2::Argon2::new(argon2::Algorithm::Argon2id, argon2::Version::V0x13, params)
            .hash_password_into(password.as_bytes(), &salt, key.as_mut()).map_err(|e| anyhow::anyhow!("{e}"))?;
        let key = UnboundKey::new(&AES_256_GCM, key.as_ref()).map_err(|_| anyhow::anyhow!("key"))?;
        Ok(Cipher { key: LessSafeKey::new(key), salt })
    }

    fn about(&self, index: u64, last: bool) -> [u8; 25] {
        let mut a = [0u8; 25];
        a[..16].copy_from_slice(&self.salt);
        a[16..24].copy_from_slice(&index.to_le_bytes());
        a[24] = last as u8;
        a
    }

    /// Nonce, content, tag. The nonce is a new random one every time, also when a chunk is written again.
    fn seal(&self, index: u64, last: bool, plain: &[u8]) -> io::Result<Vec<u8>> {
        let mut nonce = [0u8; NONCE];
        rand::rngs::OsRng.fill_bytes(&mut nonce);
        let mut out = Vec::with_capacity(NONCE + plain.len() + TAG);
        out.extend_from_slice(&nonce);
        out.extend_from_slice(plain);
        let tag = self.key.seal_in_place_separate_tag(Nonce::assume_unique_for_key(nonce), Aad::from(self.about(index, last)), &mut out[NONCE..])
            .map_err(|_| io::Error::other("seal"))?;
        out.extend_from_slice(tag.as_ref());
        Ok(out)
    }

    fn open(&self, index: u64, last: bool, mut sealed: Vec<u8>) -> io::Result<Vec<u8>> {
        if sealed.len() < NONCE + TAG { return Err(damaged()); }
        let nonce: [u8; NONCE] = sealed[..NONCE].try_into().unwrap();
        let n = self.key.open_in_place(Nonce::assume_unique_for_key(nonce), Aad::from(self.about(index, last)), &mut sealed[NONCE..])
            .map_err(|_| damaged())?.len();
        sealed.copy_within(NONCE..NONCE + n, 0);
        sealed.truncate(n);
        Ok(sealed)
    }
}

fn place(index: u64) -> u64 { HEADER as u64 + index * SEALED_CHUNK }

/// The bytes of a chunk, given how long the whole content is.
fn chunk_len(index: u64, len: u64) -> usize { len.saturating_sub(index * CHUNK as u64).min(CHUNK as u64) as usize }

fn moved(from: SeekFrom, pos: u64, len: u64) -> io::Result<u64> {
    let (base, by) = match from { SeekFrom::Start(p) => return Ok(p), SeekFrom::Current(d) => (pos, d), SeekFrom::End(d) => (len, d) };
    base.checked_add_signed(by).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "seek before the start"))
}

/// Writes a sealed file. `finish` must be called: without it the file does not open.
pub struct SealedWriter { file: File, cipher: Cipher, len: u64, pos: u64, index: u64, chunk: Vec<u8>, dirty: bool }

impl SealedWriter {
    pub fn create(path: &Path, password: &str) -> anyhow::Result<SealedWriter> { Self::create_at(path, password, COST) }

    fn create_at(path: &Path, password: &str, cost: Cost) -> anyhow::Result<SealedWriter> {
        if password.is_empty() { bail!(tr!("pack.needsPassword")); }
        let mut salt = [0u8; 16];
        rand::rngs::OsRng.fill_bytes(&mut salt);
        let mut nonce = [0u8; NONCE];
        rand::rngs::OsRng.fill_bytes(&mut nonce);
        let cipher = Cipher::new(password, salt, cost)?;
        let mut header = Vec::with_capacity(HEADER);
        header.extend_from_slice(MAGIC);
        for n in [cost.memory, cost.passes, cost.lanes, CHUNK as u32] { header.extend_from_slice(&n.to_le_bytes()); }
        header.extend_from_slice(&salt);
        header.extend_from_slice(&nonce);
        let tag = cipher.key.seal_in_place_separate_tag(Nonce::assume_unique_for_key(nonce), Aad::from(&header[..]), &mut []).map_err(|_| anyhow::anyhow!("seal"))?;
        header.extend_from_slice(tag.as_ref());
        let mut file = File::options().read(true).write(true).create(true).truncate(true).open(path)?;
        file.write_all(&header)?;
        Ok(SealedWriter { file, cipher, len: 0, pos: 0, index: 0, chunk: Vec::with_capacity(CHUNK), dirty: false })
    }

    fn store(&mut self, last: bool) -> io::Result<()> {
        let sealed = self.cipher.seal(self.index, last, &self.chunk)?;
        self.file.seek(SeekFrom::Start(place(self.index)))?;
        self.file.write_all(&sealed)?;
        self.dirty = false;
        Ok(())
    }

    fn load(&mut self, index: u64) -> io::Result<()> {
        if index == self.index { return Ok(()); }
        if self.dirty && !self.chunk.is_empty() { self.store(false)?; }
        let n = chunk_len(index, self.len);
        let plain = if n == 0 { Vec::with_capacity(CHUNK) } else {
            let mut sealed = vec![0u8; NONCE + n + TAG];
            self.file.seek(SeekFrom::Start(place(index)))?;
            self.file.read_exact(&mut sealed)?;
            self.cipher.open(index, false, sealed)?
        };
        (self.index, self.chunk, self.dirty) = (index, plain, false);
        Ok(())
    }

    /// Drops everything past the current position.
    pub fn truncate_here(&mut self) -> io::Result<()> {
        self.load(self.pos / CHUNK as u64)?;
        self.chunk.truncate((self.pos % CHUNK as u64) as usize);
        self.len = self.pos;
        self.dirty = true;
        self.file.set_len(place(self.index))
    }

    pub fn finish(mut self) -> io::Result<()> {
        self.load(self.len.saturating_sub(1) / CHUNK as u64)?;
        self.store(true)?;
        self.file.set_len(place(self.index) + (NONCE + self.chunk.len() + TAG) as u64)?;
        self.file.sync_all()
    }
}

impl Write for SealedWriter {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        if b.is_empty() { return Ok(0); }
        if self.pos > self.len { return Err(io::Error::new(io::ErrorKind::InvalidInput, "write past the end")); }
        self.load(self.pos / CHUNK as u64)?;
        let at = (self.pos % CHUNK as u64) as usize;
        let n = b.len().min(CHUNK - at);
        let over = n.min(self.chunk.len() - at);
        self.chunk[at..at + over].copy_from_slice(&b[..over]);
        self.chunk.extend_from_slice(&b[over..n]);
        self.dirty = true;
        self.pos += n as u64;
        self.len = self.len.max(self.pos);
        Ok(n)
    }
    fn flush(&mut self) -> io::Result<()> { Ok(()) }
}

impl Seek for SealedWriter {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> { self.pos = moved(to, self.pos, self.len)?; Ok(self.pos) }
}

/// Whether this file is sealed (its first bytes say so).
pub fn is_sealed(path: &Path) -> bool {
    let mut magic = [0u8; 8];
    File::open(path).and_then(|mut f| f.read_exact(&mut magic)).is_ok() && &magic == MAGIC
}

/// Reads a sealed file, from any place.
pub struct SealedReader { file: File, cipher: Cipher, len: u64, last: u64, pos: u64, index: u64, chunk: Vec<u8> }

impl SealedReader {
    pub fn open(path: &Path, password: &str) -> anyhow::Result<SealedReader> {
        if password.is_empty() { bail!(tr!("pack.needsPassword")); }
        let mut file = File::open(path)?;
        let size = file.metadata()?.len();
        let mut header = [0u8; HEADER];
        file.read_exact(&mut header).ok().context(tr!("pack.sealedDamaged"))?;
        let number = |i: usize| u32::from_le_bytes(header[8 + i * 4..12 + i * 4].try_into().unwrap());
        let cost = Cost { memory: number(0), passes: number(1), lanes: number(2) };
        // (a made-up file must not take all the memory, or forever)
        if &header[..8] != MAGIC || number(3) as usize != CHUNK || cost.memory > 256 * 1024 || !(1..=16).contains(&cost.passes) || !(1..=4).contains(&cost.lanes) {
            bail!(tr!("pack.sealedDamaged"));
        }
        let cipher = Cipher::new(password, header[24..40].try_into().unwrap(), cost)?;
        let nonce: [u8; NONCE] = header[40..PLAIN_HEADER].try_into().unwrap();
        let mut tag = header[PLAIN_HEADER..].to_vec();
        if cipher.key.open_in_place(Nonce::assume_unique_for_key(nonce), Aad::from(&header[..PLAIN_HEADER]), &mut tag).is_err() { return Err(WrongPassword.into()); }
        let body = size - HEADER as u64;
        let rest = body % SEALED_CHUNK;
        if body == 0 || (rest > 0 && rest < (NONCE + TAG) as u64) { bail!(tr!("pack.sealedDamaged")); }
        let last = body.div_ceil(SEALED_CHUNK) - 1;
        let len = body - (last + 1) * (NONCE + TAG) as u64;
        let mut r = SealedReader { file, cipher, len, last, pos: 0, index: u64::MAX, chunk: vec![] };
        // the end first: a file that was cut off is refused before anything is taken from it
        r.load(last)?;
        Ok(r)
    }

    fn load(&mut self, index: u64) -> io::Result<()> {
        if index == self.index { return Ok(()); }
        let mut sealed = vec![0u8; NONCE + chunk_len(index, self.len) + TAG];
        self.file.seek(SeekFrom::Start(place(index)))?;
        self.file.read_exact(&mut sealed)?;
        self.index = u64::MAX;
        self.chunk = self.cipher.open(index, index == self.last, sealed)?;
        self.index = index;
        Ok(())
    }
}

impl Read for SealedReader {
    fn read(&mut self, b: &mut [u8]) -> io::Result<usize> {
        if self.pos >= self.len || b.is_empty() { return Ok(0); }
        self.load(self.pos / CHUNK as u64)?;
        let at = (self.pos % CHUNK as u64) as usize;
        let n = b.len().min(self.chunk.len() - at);
        b[..n].copy_from_slice(&self.chunk[at..at + n]);
        self.pos += n as u64;
        Ok(n)
    }
}

impl Seek for SealedReader {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> { self.pos = moved(to, self.pos, self.len)?; Ok(self.pos) }
}

#[cfg(test)]
mod tests {
    use super::*;

    const QUICK: Cost = Cost { memory: 64, passes: 1, lanes: 1 };
    fn file(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("tl-sealed-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        d.join(name)
    }
    fn write(path: &Path, content: &[u8]) {
        let mut w = SealedWriter::create_at(path, "密码 1", QUICK).unwrap();
        w.write_all(content).unwrap();
        w.finish().unwrap();
    }
    fn read(path: &Path) -> anyhow::Result<Vec<u8>> {
        let mut v = vec![];
        SealedReader::open(path, "密码 1")?.read_to_end(&mut v)?;
        Ok(v)
    }
    fn bytes(n: usize) -> Vec<u8> { (0..n).map(|i| (i * 7 + i / 251) as u8).collect() }

    #[test]
    fn every_length_comes_back_and_nothing_shows() {
        for n in [0, 1, CHUNK - 1, CHUNK, CHUNK + 1, 2 * CHUNK, 2 * CHUNK + 5] {
            let p = file(&format!("len{n}"));
            write(&p, &bytes(n));
            assert!(is_sealed(&p));
            assert_eq!(read(&p).unwrap(), bytes(n), "{n}");
        }
        let p = file("plain-text");
        write(&p, b"the words of a post");
        assert!(!std::fs::read(&p).unwrap().windows(5).any(|w| w == b"words"));
    }

    /// As a file on disk would be: written over, cut and added to anywhere.
    #[test]
    fn writes_like_a_plain_file() {
        let p = file("like-plain");
        let mut w = SealedWriter::create_at(&p, "密码 1", QUICK).unwrap();
        let mut plain = io::Cursor::new(Vec::<u8>::new());
        let mut seed = 7u64;
        let mut next = |n: u64| { seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407); (seed >> 33) % n };
        for _ in 0..60 {
            let len = plain.get_ref().len() as u64;
            match next(4) {
                0 => { let to = next(len + 1); w.seek(SeekFrom::Start(to)).unwrap(); plain.set_position(to); }
                1 if next(3) == 0 => { w.truncate_here().unwrap(); let at = plain.position() as usize; plain.get_mut().truncate(at); }
                2 => { w.seek(SeekFrom::End(0)).unwrap(); plain.set_position(len); }
                _ => { let b = bytes(next(900_000) as usize); w.write_all(&b).unwrap(); plain.write_all(&b).unwrap(); }
            }
            assert_eq!(w.len, plain.get_ref().len() as u64);
        }
        // cut exactly between two chunks
        w.seek(SeekFrom::End(0)).unwrap(); plain.seek(SeekFrom::End(0)).unwrap();
        w.write_all(&bytes(3 * CHUNK)).unwrap(); plain.write_all(&bytes(3 * CHUNK)).unwrap();
        w.seek(SeekFrom::Start(2 * CHUNK as u64)).unwrap();
        w.truncate_here().unwrap();
        plain.get_mut().truncate(2 * CHUNK);
        w.finish().unwrap();
        assert!(read(&p).unwrap() == *plain.get_ref());
    }

    #[test]
    fn a_wrong_password_and_damage_are_told_apart() {
        let p = file("damage");
        write(&p, &bytes(2 * CHUNK + 100));
        let whole = std::fs::read(&p).unwrap();
        let why = |e: anyhow::Error| e.to_string();
        assert_eq!(why(SealedReader::open(&p, "密码 2").err().unwrap()), tr!("pack.wrongPassword"));
        assert_eq!(why(SealedReader::open(&p, "").err().unwrap()), tr!("pack.needsPassword"));
        let sealed = SEALED_CHUNK as usize;
        let cases: Vec<(&str, Vec<u8>)> = vec![
            ("one bit", { let mut v = whole.clone(); v[HEADER + 500] ^= 1; v }),
            ("cut inside the last chunk", whole[..whole.len() - 1].to_vec()),
            ("the last chunk gone", whole[..HEADER + 2 * sealed].to_vec()),
            ("two chunks swapped", [&whole[..HEADER], &whole[HEADER + sealed..HEADER + 2 * sealed], &whole[HEADER..HEADER + sealed], &whole[HEADER + 2 * sealed..]].concat()),
            ("only the header", whole[..HEADER].to_vec()),
            ("half a header", whole[..20].to_vec()),
        ];
        for (what, content) in cases {
            std::fs::write(&p, content).unwrap();
            assert_eq!(why(read(&p).err().expect(what)), tr!("pack.sealedDamaged"), "{what}");
        }
        // a cost nobody would write is refused, not tried
        let mut greedy = whole.clone();
        greedy[8..12].copy_from_slice(&u32::MAX.to_le_bytes());
        std::fs::write(&p, greedy).unwrap();
        assert!(read(&p).is_err());
    }
}
