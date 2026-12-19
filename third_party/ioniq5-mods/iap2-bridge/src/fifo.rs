//! Reads the records the patched vbtd writes for every received SPP buffer: the 8-byte BT_HDR
//! (event, len, offset, layer_specific; little endian) followed by `len` payload bytes. Each record
//! is one writev of at most a few KiB, so it lands in the pipe atomically.
//!
//! The FIFO is opened read+write: holding a writer end ourselves means read() never reports EOF
//! between vbtd's per-buffer open/close cycles.

use std::io::Read;
use tokio::sync::mpsc::UnboundedSender;

pub struct Rec {
    pub event: u16,
    pub channel: u8,
    pub offset: u16,
    pub layer_specific: u16,
    pub data: Vec<u8>,
    /// when the reader thread took it off the FIFO (queue-lag logging)
    pub at: std::time::Instant,
}

pub fn spawn(path: &str, tx: UnboundedSender<Rec>) -> std::io::Result<()> {
    let mut f = std::fs::OpenOptions::new().read(true).write(true).open(path)?;
    std::thread::spawn(move || {
        let mut acc: Vec<u8> = Vec::new();
        let mut buf = vec![0u8; 65536];
        loop {
            let n = match f.read(&mut buf) {
                Ok(n) => n,
                Err(e) => {
                    crate::log!("fifo read error: {e}");
                    std::thread::sleep(std::time::Duration::from_millis(200));
                    continue;
                }
            };
            acc.extend_from_slice(&buf[..n]);
            while acc.len() >= 8 {
                let u16_at = |i: usize| u16::from_le_bytes([acc[i], acc[i + 1]]);
                let (event, len, offset, ls) = (u16_at(0), u16_at(2) as usize, u16_at(4), u16_at(6));
                if acc.len() < 8 + len {
                    break;
                }
                let data = acc[8..8 + len].to_vec();
                acc.drain(..8 + len);
                let rec = Rec { event, channel: (ls & 0xff) as u8, offset, layer_specific: ls, data, at: std::time::Instant::now() };
                if tx.send(rec).is_err() {
                    return;
                }
            }
        }
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    fn fifo(name: &str) -> String {
        let p = std::env::temp_dir().join(format!("iap2bt-fifo-{}-{name}", std::process::id()));
        let _ = std::fs::remove_file(&p);
        let c = std::ffi::CString::new(p.to_str().unwrap()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        p.to_str().unwrap().to_string()
    }

    fn hdr(event: u16, len: u16, offset: u16, ls: u16) -> Vec<u8> {
        [event, len, offset, ls].iter().flat_map(|v| v.to_le_bytes()).collect()
    }

    #[test]
    fn records_split_and_batched_are_reassembled() {
        let p = fifo("recs");
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        super::spawn(&p, tx).unwrap();
        let mut w = std::fs::OpenOptions::new().read(true).write(true).open(&p).unwrap();
        // record 1: data on channel 3, header and payload in separate writes, payload split too
        let r1 = hdr(3, 5, 0, 0x0103);
        w.write_all(&r1[..5]).unwrap();
        w.write_all(&r1[5..]).unwrap();
        w.write_all(b"he").unwrap();
        w.write_all(b"llo").unwrap();
        // records 2 and 3 in one write: the 0xF0 "channel opened" marker (no payload) and a TX-ready event
        let mut both = hdr(0xF0, 0, 7, 0x0004);
        both.extend(hdr(5, 0, 0, 0x0004));
        w.write_all(&both).unwrap();
        let a = rx.blocking_recv().unwrap();
        assert_eq!((a.event, a.channel, a.layer_specific, a.data.as_slice()), (3, 3, 0x0103, &b"hello"[..]));
        let b = rx.blocking_recv().unwrap();
        assert_eq!((b.event, b.offset, b.channel, b.data.len()), (0xF0, 7, 4, 0));
        let c = rx.blocking_recv().unwrap();
        assert_eq!((c.event, c.channel), (5, 4));
        // read timestamps are in order (queue-lag logging relies on them)
        assert!(a.at <= b.at && b.at <= c.at);
        let _ = std::fs::remove_file(&p);
    }

    #[test]
    fn a_large_record_arrives_whole() {
        let p = fifo("big");
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        super::spawn(&p, tx).unwrap();
        let mut w = std::fs::OpenOptions::new().read(true).write(true).open(&p).unwrap();
        let payload: Vec<u8> = (0..4096u32).map(|i| (i % 251) as u8).collect();
        let mut rec = hdr(3, payload.len() as u16, 0, 1);
        rec.extend(&payload);
        w.write_all(&rec).unwrap();
        let r = rx.blocking_recv().unwrap();
        assert_eq!(r.data, payload);
        let _ = std::fs::remove_file(&p);
    }
}
