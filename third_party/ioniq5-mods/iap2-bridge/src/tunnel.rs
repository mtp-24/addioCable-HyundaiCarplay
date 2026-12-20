//! iAP2 inside the CarPlay (AirPlay) session. Once wireless CarPlay runs, the phone asks the car to
//! drop Bluetooth (disableBluetooth) and vbtd closes our SPP link about a second later (run 17), so
//! the accessory's iAP2 has to go on inside the session, as LIVI's does: the phone's iAP2 bytes
//! arrive as `iAPSendMessage` session commands and ours go back the same way. libcpaac.so in
//! AppProjection carries them between the session and two FIFOs (label '*', made by the script):
//!   up   (shim -> us): records [kind u8][len u32 BE][bytes]; 1 = session started, 2 = phone data,
//!                      3 = session ended
//!   down (us -> shim): records [len u32 BE][bytes], each sent to the phone as one iAPSendMessage
//!
//! Both FIFOs are opened read+write so neither open blocks and reads never see EOF.

use std::io::{Read, Write};
use tokio::sync::mpsc::{self, UnboundedSender};

pub const DOWN_QUEUE_CAP: usize = 128;

pub enum Up {
    Start,
    Data(Vec<u8>),
    End,
    /// End raised by the worker itself for CarPlay session `n` (AppProjection vanished); ignored if
    /// a newer session started meanwhile. Never produced by the reader.
    EndOf(u64),
}

/// The shim's largest record (cpaac.c TUN_MAX): a longer length is a garbled header.
pub const TUN_MAX: usize = 1 << 20;

/// `[kind][len BE]` at the start of `h` (5 bytes) as the shim writes it: Start/End carry nothing,
/// Data at most TUN_MAX.
fn plausible(h: &[u8]) -> bool {
    let len = u32::from_be_bytes([h[1], h[2], h[3], h[4]]) as usize;
    match h[0] {
        1 | 3 => len == 0,
        2 => len <= TUN_MAX,
        _ => false,
    }
}

/// The up-FIFO's record parser: whole records out of `acc`, the rest kept for the next read. A
/// header that cannot be the shim's (unknown kind, implausible length) loses the bytes up to the
/// next plausible header - one log line per garbled stretch - instead of waiting forever for a
/// 4 GB record or throwing away the good records behind it.
#[derive(Default)]
pub struct Parser {
    acc: Vec<u8>,
    /// bytes skipped in the current garbled stretch (0 = in sync)
    skipped: usize,
}

impl Parser {
    pub fn push(&mut self, data: &[u8]) -> Vec<Up> {
        self.acc.extend_from_slice(data);
        let mut out = Vec::new();
        let mut at = 0;
        while self.acc.len() - at >= 5 {
            let h = &self.acc[at..at + 5];
            if !plausible(h) {
                if self.skipped == 0 {
                    let len = u32::from_be_bytes([h[1], h[2], h[3], h[4]]);
                    crate::log!("tunnel: garbled record header (kind {}, {len} bytes) - dropping bytes up to the next plausible header", h[0]);
                }
                self.skipped += 1;
                at += 1;
                continue;
            }
            let len = u32::from_be_bytes([h[1], h[2], h[3], h[4]]) as usize;
            if self.acc.len() - at < 5 + len {
                break;
            }
            if self.skipped > 0 {
                crate::log!("tunnel: back in sync after {} dropped byte(s)", self.skipped);
                self.skipped = 0;
            }
            out.push(match self.acc[at] {
                1 => Up::Start,
                2 => Up::Data(self.acc[at + 5..at + 5 + len].to_vec()),
                _ => Up::End,
            });
            at += 5 + len;
        }
        self.acc.drain(..at);
        out
    }
}

pub fn spawn_reader(path: &str, tx: UnboundedSender<Up>) -> std::io::Result<()> {
    let mut f = std::fs::OpenOptions::new().read(true).write(true).open(path)?;
    std::thread::spawn(move || {
        let mut parser = Parser::default();
        let mut buf = vec![0u8; 65536];
        loop {
            let n = match f.read(&mut buf) {
                Ok(n) => n,
                Err(e) => {
                    crate::log!("tunnel fifo read error: {e}");
                    std::thread::sleep(std::time::Duration::from_millis(200));
                    continue;
                }
            };
            for up in parser.push(&buf[..n]) {
                if tx.send(up).is_err() {
                    return;
                }
            }
        }
    });
    Ok(())
}

pub fn spawn_writer(path: &str) -> std::io::Result<mpsc::Sender<Vec<u8>>> {
    let mut f = std::fs::OpenOptions::new().read(true).write(true).open(path)?;
    let (tx, mut rx) = mpsc::channel::<Vec<u8>>(DOWN_QUEUE_CAP);
    std::thread::spawn(move || {
        while let Some(data) = rx.blocking_recv() {
            let mut rec = (data.len() as u32).to_be_bytes().to_vec();
            rec.extend_from_slice(&data);
            if let Err(e) = f.write_all(&rec) {
                crate::log!("tunnel fifo write error: {e}");
            }
        }
    });
    Ok(tx)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fifo(name: &str) -> String {
        let p = std::env::temp_dir().join(format!("iap2bt-tun-{}-{name}", std::process::id()));
        let _ = std::fs::remove_file(&p);
        let c = std::ffi::CString::new(p.to_str().unwrap()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        p.to_str().unwrap().to_string()
    }

    #[test]
    fn records_both_ways() {
        let (up, down) = (fifo("up"), fifo("down"));
        let (tx, mut rx) = mpsc::unbounded_channel();
        spawn_reader(&up, tx).unwrap();
        // the shim's records, split across writes the way a pipe may deliver them
        let mut w = std::fs::OpenOptions::new().read(true).write(true).open(&up).unwrap();
        w.write_all(&[1, 0, 0, 0, 0, 2, 0, 0]).unwrap();
        w.write_all(&[0, 3, b'a', b'b', b'c', 3, 0, 0, 0, 0]).unwrap();
        let got: Vec<_> = (0..3).map(|_| rx.blocking_recv().unwrap()).collect();
        assert!(matches!(got[0], Up::Start));
        assert!(matches!(&got[1], Up::Data(d) if d == b"abc"));
        assert!(matches!(got[2], Up::End));

        let out = spawn_writer(&down).unwrap();
        let mut r = std::fs::OpenOptions::new().read(true).write(true).open(&down).unwrap();
        out.try_send(b"hello".to_vec()).unwrap();
        let mut buf = [0u8; 9];
        r.read_exact(&mut buf).unwrap();
        assert_eq!(&buf, &[0, 0, 0, 5, b'h', b'e', b'l', b'l', b'o']);
        let _ = std::fs::remove_file(&up);
        let _ = std::fs::remove_file(&down);
    }

    #[test]
    fn several_records_in_one_write_and_empty_data() {
        let up = fifo("batch");
        let (tx, mut rx) = mpsc::unbounded_channel();
        spawn_reader(&up, tx).unwrap();
        let mut w = std::fs::OpenOptions::new().read(true).write(true).open(&up).unwrap();
        // End, Start, Data("xy") in a single write (a new session right after the old one ended)
        w.write_all(&[3, 0, 0, 0, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0, 2, b'x', b'y']).unwrap();
        let got: Vec<_> = (0..3).map(|_| rx.blocking_recv().unwrap()).collect();
        assert!(matches!(got[0], Up::End));
        assert!(matches!(got[1], Up::Start));
        assert!(matches!(&got[2], Up::Data(d) if d == b"xy"));
        let _ = std::fs::remove_file(&up);
    }

    fn kinds(v: &[Up]) -> Vec<String> {
        v.iter()
            .map(|u| match u {
                Up::Start => "S".to_string(),
                Up::End => "E".to_string(),
                Up::Data(d) => format!("D{}", String::from_utf8_lossy(d)),
                Up::EndOf(n) => format!("X{n}"),
            })
            .collect()
    }

    #[test]
    fn an_unknown_kind_is_skipped_and_the_next_record_still_parses() {
        let mut p = Parser::default();
        // kind 9 garbage, then a good Data("ok") and End
        let got = p.push(&[9, 0, 0, 0, 1, 0xEE, 2, 0, 0, 0, 2, b'o', b'k', 3, 0, 0, 0, 0]);
        assert_eq!(kinds(&got), ["Dok", "E"]);
        assert_eq!(p.skipped, 0, "back in sync");
        assert!(p.acc.is_empty());
    }

    #[test]
    fn an_implausible_length_does_not_stall_the_reader() {
        let mut p = Parser::default();
        // Data claiming 4 GB: before, the reader waited for it forever
        assert!(p.push(&[2, 0xFF, 0xFF, 0xFF, 0xFF]).is_empty());
        assert!(p.skipped > 0);
        let got = p.push(&[1, 0, 0, 0, 0, 2, 0, 0, 0, 1, b'z']);
        assert_eq!(kinds(&got), ["S", "Dz"]);
        // exactly TUN_MAX is still a record (partial: kept, waiting for the rest)
        let max = (TUN_MAX as u32).to_be_bytes();
        assert!(p.push(&[2, max[0], max[1], max[2], max[3], 1, 2, 3]).is_empty());
        assert_eq!(p.skipped, 0);
        assert_eq!(p.acc.len(), 8);
        let mut q = Parser::default();
        let over = (TUN_MAX as u32 + 1).to_be_bytes();
        assert!(q.push(&[2, over[0], over[1], over[2], over[3]]).is_empty());
        assert!(q.skipped > 0, "TUN_MAX + 1 is garbled");
    }

    #[test]
    fn a_header_split_across_reads_and_start_with_a_length_resyncs() {
        let mut p = Parser::default();
        assert!(p.push(&[2, 0, 0]).is_empty());
        assert_eq!(kinds(&p.push(&[0, 1, b'q'])), ["Dq"]);
        // Start/End never carry bytes: one that claims 7 is garbage, the End after it is not
        assert_eq!(kinds(&p.push(&[1, 0, 0, 0, 7, 3, 0, 0, 0, 0])), ["E"]);
        // garbage only: everything but a possible header start is dropped, nothing piles up
        assert!(p.push(&[0xAB; 1000]).is_empty());
        assert!(p.acc.len() < 5);
        assert_eq!(kinds(&p.push(&[3, 0, 0, 0, 0])), ["E"]);
    }

    #[test]
    fn writer_queue_bounded_when_pipe_not_drained() {
        let down = fifo("bounded");
        let out = spawn_writer(&down).unwrap();
        let t0 = std::time::Instant::now();
        let mut dropped = 0usize;
        for _ in 0..DOWN_QUEUE_CAP + 16 {
            if matches!(
                out.try_send(vec![0xAA; 64 * 1024]),
                Err(mpsc::error::TrySendError::Full(_))
            ) {
                dropped += 1;
            }
        }
        assert!(t0.elapsed() < std::time::Duration::from_secs(1), "try_send must not block");
        assert!(dropped >= 14, "expected bounded channel drops, got {dropped}");
        let _ = std::fs::remove_file(&down);
    }
}
