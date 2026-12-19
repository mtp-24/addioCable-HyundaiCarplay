//! iap2bt - accessory side of wireless CarPlay's Bluetooth bootstrap for the Gen5W_L head unit.
//!
//!   iap2bt run       <conf>   the bridge (listens, runs iAP2 sessions until killed)
//!   iap2bt mfi-test  <conf>   read-only auth-chip probe
//!   iap2bt info-test <conf>   ask the car's CarPlay receiver for its identity (GET /info)
//!   iap2bt dbus-test <conf>   list vbtd's D-Bus objects and SerialPort attributes, change nothing
//!   iap2bt dhcpd     <conf>   DHCP server on the config's wifi_iface (the head unit has none)
//!   iap2bt hud-demo  <conf>   a made-up CarPlay route on the cluster/HUD (hud.rs), ~45 s
//!   iap2bt wlcmd <iface> <cmd...>   one bcmdhd private driver command, e.g. `COUNTRY DK` (no conf)
//!
//! Data path: phone -RFCOMM-> vbtd (patched to tee every received buffer into a FIFO) -> here ->
//! LIVI's iAP2 link + accessory state machine -> replies via vbtd's D-Bus SerialPort.SendData.
//! Everything is logged to stdout with a monotonic timestamp; the car script captures it.

mod conf;
mod dhcpd;
mod ev;
mod fifo;
mod hud;
mod mdns;
mod mfi;
mod nowplaying;
mod receiver;
mod sniff;
mod tunnel;
mod vbtd;
mod wlcmd;

use std::collections::HashMap;
use std::sync::{Arc, LazyLock, OnceLock};
use std::time::{Duration, Instant};

use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, ReadHalf, WriteHalf};
use tokio::sync::{mpsc, watch};
use zbus::Connection;

use iap2_link::LinkConfig;
use iap2_mfi::{AuthCoprocessor, NoCoprocessor};
use livi_helper_stack::bringup::{BringupEvent, CpConfig, run_accessory};
use livi_helper_stack::driver::spawn_link_stream;
use livi_helper_stack::ident::{Identity, Transport};
use livi_helper_stack::mfi_async::SharedCoprocessor;
use livi_helper_stack::vehicle::{Fuels, Plugs, Vehicle, VehicleFeed};
use livi_wifi::{Channel, OnAir, Security};

static START: LazyLock<Instant> = LazyLock::new(Instant::now);
static CONF: OnceLock<conf::Conf> = OnceLock::new();

#[macro_export]
macro_rules! log {
    ($($a:tt)*) => {
        {
            use std::io::Write as _;
            // a full or failing log file must not kill the worker (panic = abort) mid-CarPlay
            let _ = writeln!(std::io::stdout(), "[{:9.3}] {}", $crate::START.elapsed().as_secs_f64(), format!($($a)*));
        }
    };
}

/// `text` with every occurrence of `secret` replaced (an empty secret leaves it as is).
fn redact(text: &str, secret: &str) -> String {
    if secret.is_empty() {
        return text.to_string();
    }
    // Debug output escapes quotes and backslashes: hide that spelling too
    let escaped: String = secret.escape_debug().collect();
    text.replace(secret, "<redacted>").replace(&escaped, "<redacted>")
}

/// The pid of AppProjection (the CarPlay receiver), from /proc - a few ms, run once per CarPlay start.
fn appprojection_pid() -> Option<u32> {
    // several can exist briefly (one dying, one starting): prefer the one that loaded the shim
    let rd = std::fs::read_dir("/proc").ok()?;
    let mut any = None;
    for e in rd.flatten() {
        let name = e.file_name();
        let Some(pid) = name.to_str().and_then(|s| s.parse::<u32>().ok()) else { continue };
        if let Ok(c) = std::fs::read_to_string(format!("/proc/{pid}/comm")) {
            if c.trim_end() == "AppProjection" {
                let shim = std::fs::read_to_string(format!("/proc/{pid}/maps")).is_ok_and(|m| m.contains("libcpaac"));
                if shim {
                    return Some(pid);
                }
                any.get_or_insert(pid);
            }
        }
    }
    any
}

fn hex(d: &[u8], max: usize) -> String {
    let s: String = d.iter().take(max).map(|b| format!("{b:02x}")).collect();
    if d.len() > max { format!("{s}..") } else { s }
}

/// Milestones, one per line, for the car script's summary.
fn state(stage: &str) {
    let Some(c) = CONF.get() else { return };
    use std::io::Write;
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&c.state_file) {
        let _ = writeln!(f, "{:.1} {stage}", START.elapsed().as_secs_f64());
    }
}

fn tool(name: &str) -> String {
    ["/usr/sbin", "/sbin", "/usr/bin", "/bin"]
        .iter()
        .map(|d| format!("{d}/{name}"))
        .find(|p| std::path::Path::new(p).exists())
        .unwrap_or_else(|| name.to_string())
}

/// What the access point is really doing: wpa_supplicant's status, else `iw dev <if> info` (ssid +
/// channel), else the configured values if iw is missing and the interface is up. LIVI's bring-up
/// waits until this reports our SSID.
fn ap_on_air() -> Option<OnAir> {
    let c = CONF.get()?;
    // wpa_supplicant's own view first: this bcmdhd never prints a channel for an AP in `iw`
    // (run 4), and the AP is a wpa_supplicant mode=2 network - "mode=AP" + "wpa_state=COMPLETED"
    let st = std::process::Command::new(tool("wpa_cli"))
        .args(["-p", "/var/run/wpa_supplicant", "-i", &c.wifi_iface, "status"])
        .output()
        .map(|o| String::from_utf8_lossy(&o.stdout).to_string())
        .unwrap_or_default();
    let kv = |k: &str| st.lines().find_map(|l| l.strip_prefix(k)?.strip_prefix('=').map(str::to_string));
    if kv("mode").as_deref() == Some("AP") && kv("wpa_state").as_deref() == Some("COMPLETED") {
        let freq: u32 = kv("freq").and_then(|f| f.parse().ok()).unwrap_or(0);
        let ch = match freq {
            2484 => 14,
            2412..=2472 => (freq - 2407) / 5,
            5000..=5900 => (freq - 5000) / 5,
            _ => c.channel,
        };
        if let Some(ssid) = kv("ssid") {
            return Some(OnAir { ssid, channel: Channel::of_number(ch), security: Security::Wpa2 });
        }
    }
    let out = std::process::Command::new(tool("iw"))
        .args(["dev", &c.wifi_iface, "info"])
        .output()
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).to_string())
        .unwrap_or_default();
    let field = |k: &str| {
        out.lines().find_map(|l| l.trim().strip_prefix(k).map(|v| v.trim().to_string()))
    };
    // an AP that is really beaconing reports its channel; `ssid` alone can be stale (run 3: a killed
    // AP's SSID lingered with no channel line, and the phone was sent that dead network)
    if let Some(ssid) = field("ssid ") {
        let ch: u32 = field("channel ").and_then(|v| v.split_whitespace().next()?.parse().ok())?;
        return Some(OnAir { ssid, channel: Channel::of_number(ch), security: Security::Wpa2 });
    }
    if !out.trim().is_empty() {
        return None; // iw answered: interface known, not an AP on air
    }
    let up = std::fs::read_to_string(format!("/sys/class/net/{}/operstate", c.wifi_iface))
        .is_ok_and(|s| s.trim() == "up");
    up.then(|| OnAir {
        ssid: c.ssid.clone(),
        channel: Channel::of_number(c.channel),
        security: Security::Wpa2,
    })
}

fn identity(c: &conf::Conf) -> Identity {
    Identity {
        name: c.name.clone(),
        ssid: c.ssid.clone(),
        bt_mac: c.bt_mac,
        fuels: Fuels { electric: true, ..Default::default() },
        plugs: if c.ev { Plugs::parse(ev::PLUGS) } else { Plugs::default() },
        theme: None,
    }
}

fn cp_config(c: &conf::Conf) -> CpConfig {
    CpConfig {
        wifi_iface: c.wifi_iface.clone(),
        ssid: c.ssid.clone(),
        passphrase: c.passphrase.clone(),
        channel: Channel::of_number(c.channel),
        airplay_port: c.airplay_ports.first().copied().unwrap_or(7000),
        source_version: c.source_version.clone(),
        public_key: c.public_key.clone(),
        transport: Transport::Wireless,
        av_iface: None,
        av_address: None,
        av_iface_late: None,
        available_current_ma: 0,
        device_id: c.device_id.clone(),
        ap_mac: None,
        ap_on_air: Some(ap_on_air),
        on_cable: None,
        start_again: None,
        theme: None,
    }
}

fn open_mfi(c: &conf::Conf) -> Box<dyn AuthCoprocessor + Send> {
    match mfi::FixedCp::open(&c.mfi_dev, c.mfi_addr) {
        Ok((mut cp, how)) => {
            log!("MFi {} @0x{:02x} opened via {how}", c.mfi_dev, c.mfi_addr);
            match cp.selftest() {
                Ok(s) => {
                    log!("MFi self-test OK: {s}");
                    state("mfi_ok");
                }
                Err(e) => {
                    log!("MFi self-test FAILED: {e}");
                    state("mfi_fail");
                }
            }
            Box::new(cp)
        }
        Err(e) => {
            log!("MFi open FAILED: {e} - continuing without a coprocessor (auth will fail)");
            state("mfi_fail");
            Box::new(NoCoprocessor)
        }
    }
}

async fn bus(c: &conf::Conf) -> Option<Connection> {
    let addr = vbtd::session_address(&c.session_env);
    log!("session bus address: {addr:?} (from {})", c.session_env);
    let addr = addr?;
    for i in 0..30 {
        match vbtd::connect(&addr).await {
            Ok(conn) => {
                log!("connected to session bus as {:?}", conn.unique_name());
                return Some(conn);
            }
            Err(e) => {
                log!("bus connect attempt {i}: {e}");
                tokio::time::sleep(Duration::from_secs(2)).await;
            }
        }
    }
    None
}

async fn dump_objects(conn: &Connection, objs: &[vbtd::Obj]) {
    for o in objs {
        log!("  obj {} {} [{}] methods: {}", o.bus, o.path, o.iface, o.methods.join(","));
        if o.has("SendData") || o.has("ConnectSPP") {
            for a in ["getLocalUUIDAttribute", "getRemoteUUIDAttribute", "getDeviceAttribute",
                      "getStatusAttribute", "getServiceNameAttribute", "getInterfaceNameAttribute",
                      "getAddressAttribute", "getNameAttribute", "getConnectedAttribute"] {
                if o.has(a) {
                    log!("      {a} = {:?}", vbtd::attr(conn, o, a).await);
                }
            }
        }
    }
}

async fn wait_for_adapter(conn: &Connection) -> Vec<vbtd::Obj> {
    let deadline = Instant::now() + Duration::from_secs(180);
    let mut last = usize::MAX;
    loop {
        let pid = vbtd::vbtd_pid();
        let objs = match pid {
            Some(p) => vbtd::discover(conn, p).await,
            None => Vec::new(),
        };
        if objs.len() != last {
            log!("vbtd pid {pid:?}: {} D-Bus objects", objs.len());
            last = objs.len();
        }
        if objs.iter().any(|o| o.has("ListenSPP")) || Instant::now() > deadline {
            return objs;
        }
        // short: at boot vbtd starts auto-connecting the phone the moment its objects appear, and
        // our ListenSPP has to be in before the phone looks for the iAP2 record
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
}

/// Parse `GET /switch?addr=AA%3ABB%3A... HTTP/1.1` from the BluetoothHMI QML switcher button.
fn parse_switch_addr(req: &str) -> Option<String> {
    let line = req.lines().next()?;
    let path = line.split_whitespace().nth(1)?;
    let query = path.strip_prefix("/switch?")?;
    for pair in query.split('&') {
        if let Some(raw) = pair.strip_prefix("addr=") {
            let decoded = raw.replace("%3A", ":").replace("%3a", ":").trim().to_string();
            if decoded.len() >= 12 && decoded.len() <= 24 && decoded.bytes().all(|b| b.is_ascii_hexdigit() || b == b':' || b == b'-') {
                return Some(decoded);
            }
        }
    }
    None
}

fn mac_eq(a: &str, b: &str) -> bool {
    let mut ia = a.bytes().filter(|x| x.is_ascii_hexdigit()).map(|x| x.to_ascii_uppercase());
    let mut ib = b.bytes().filter(|x| x.is_ascii_hexdigit()).map(|x| x.to_ascii_uppercase());
    let mut n = 0usize;
    loop {
        match (ia.next(), ib.next()) {
            (Some(x), Some(y)) if x == y => n += 1,
            (None, None) => return n == 12,
            _ => return false,
        }
    }
}

/// Loopback HTTP trigger (`127.0.0.1:7099/switch?addr=<MAC>`) called by BluetoothHMI's QML
/// CarPlay button so the driver can switch wireless CarPlay between paired iPhones from the HU.
fn spawn_switch_server(tx: mpsc::Sender<String>) {
    tokio::spawn(async move {
        let listener = match tokio::net::TcpListener::bind("127.0.0.1:7099").await {
            Ok(l) => {
                log!("switch: listening on 127.0.0.1:7099 for BluetoothHMI CarPlay switcher");
                l
            }
            Err(e) => {
                log!("switch: bind 127.0.0.1:7099 failed ({e}) - UI switcher off");
                return;
            }
        };
        loop {
            let Ok((mut sock, _)) = listener.accept().await else { continue };
            let tx = tx.clone();
            tokio::spawn(async move {
                let mut buf = [0u8; 512];
                let n = match tokio::time::timeout(Duration::from_secs(1), sock.read(&mut buf)).await {
                    Ok(Ok(n)) if n > 0 => n,
                    _ => return,
                };
                let req = String::from_utf8_lossy(&buf[..n]);
                let body = if let Some(addr) = parse_switch_addr(&req) {
                    let _ = tx.try_send(addr);
                    "OK"
                } else {
                    "NO"
                };
                let resp = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body);
                let _ = sock.write_all(resp.as_bytes()).await;
            });
        }
    });
}

/// Car-side iAP2 connection: ConnectSPP(phone UUID) on every vbtd Device object.
async fn connect_phone(conn: &Connection, uuid: &str, busy: &std::sync::atomic::AtomicBool) {
    let Some(pid) = vbtd::vbtd_pid() else { return };
    for d in vbtd::discover(conn, pid).await.iter().filter(|o| o.has("ConnectSPP")) {
        // `busy` = the loop is not idle (a session carries data, or CarPlay runs)
        if busy.load(std::sync::atomic::Ordering::Relaxed) {
            log!("ConnectSPP skipped: a session started meanwhile");
            return;
        }
        let r = vbtd::call_i32(conn, d, "ConnectSPP", &(uuid, "iAP2")).await;
        log!("ConnectSPP({uuid}) on {}: {r:?}", d.path);
    }
}

async fn serial_ports(conn: &Connection) -> Vec<String> {
    let Some(pid) = vbtd::vbtd_pid() else { return Vec::new() };
    vbtd::discover(conn, pid)
        .await
        .into_iter()
        .filter(|o| o.has("SendData"))
        .map(|o| o.path)
        .collect()
}

/// Our replies go to the TX thread the vbtd patch starts (D-Bus SerialPort.SendData is useless in
/// this build: it hands VBTSppManager an empty address, so every send ends in "Not connected"). Fixed
/// 1028-byte FIFO frames - u16 UIPC channel, u16 length, up to 1024 payload bytes - so each atomic
/// write is exactly one frame for the reader. The write end stays open for the whole session.
async fn tx_pump(mut rd: ReadHalf<DuplexStream>, mut chan: watch::Receiver<Option<u16>>, path: String,
                 sid: u64, current: Arc<std::sync::atomic::AtomicU64>) {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut fifo: Option<std::fs::File> = None;
    let mut buf = vec![0u8; 8192];
    loop {
        let n = match rd.read(&mut buf).await {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        let data = buf[..n].to_vec();
        if current.load(std::sync::atomic::Ordering::Relaxed) != sid {
            log!("TX: {n} bytes from ended session #{sid} - dropped");
            continue;
        }
        log!("TX len={n} {}", hex(&data, 48));
        let ch = match tokio::time::timeout(Duration::from_secs(3), chan.wait_for(Option::is_some)).await {
            Ok(Ok(v)) => v.unwrap_or(0),
            _ => {
                log!("TX: no UIPC channel known yet - DROPPED {n} bytes");
                state("tx_fail");
                continue;
            }
        };
        for chunk in data.chunks(1024) {
            let mut frame = [0u8; 1028];
            frame[..2].copy_from_slice(&ch.to_le_bytes());
            frame[2..4].copy_from_slice(&(chunk.len() as u16).to_le_bytes());
            frame[4..4 + chunk.len()].copy_from_slice(chunk);
            let mut ok = false;
            for attempt in 0..50 {
                if fifo.is_none() {
                    match std::fs::OpenOptions::new().write(true).custom_flags(libc::O_NONBLOCK).open(&path) {
                        Ok(f) => fifo = Some(f),
                        Err(e) => {
                            if attempt == 0 {
                                log!("TX: open {path}: {e} (is the vbtd TX thread reading?)");
                            }
                            tokio::time::sleep(Duration::from_millis(100)).await;
                            continue;
                        }
                    }
                }
                match fifo.as_mut().map(|f| f.write(&frame)) {
                    Some(Ok(1028)) => {
                        ok = true;
                        break;
                    }
                    Some(Err(e)) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        tokio::time::sleep(Duration::from_millis(20)).await
                    }
                    other => {
                        log!("TX: FIFO write failed: {other:?}");
                        fifo = None;
                    }
                }
            }
            if !ok {
                log!("TX: DROPPED {} bytes", chunk.len());
                state("tx_fail");
            }
        }
    }
}

fn event_stage(ev: &BringupEvent) -> Option<&'static str> {
    Some(match ev {
        BringupEvent::Identified => "identified",
        BringupEvent::Authenticated => "authenticated",
        BringupEvent::Subscribed => "subscribed",
        BringupEvent::WifiConfigSent => "wifi_config_sent",
        BringupEvent::CarPlayStartSent { .. } => "carplay_start_sent",
        BringupEvent::Failed(_) => "session_failed",
        BringupEvent::Closed => "session_closed",
        BringupEvent::Incoming { .. } => return None,
    })
}

fn iface_ipv4(iface: &str) -> Option<std::net::Ipv4Addr> {
    let out = std::process::Command::new(tool("ip")).args(["-4", "-o", "addr", "show", "dev", iface]).output().ok()?;
    let text = String::from_utf8_lossy(&out.stdout).to_string();
    let mut it = text.split_whitespace();
    it.find(|t| *t == "inet")?;
    it.next()?.split('/').next()?.parse().ok()
}

/// True once `iface` has an IPv6 link-local (`fe80::`) address, which CarPlayStartSession needs.
fn iface_has_ll6(iface: &str) -> bool {
    let Ok(text) = std::fs::read_to_string("/proc/net/if_inet6") else {
        return false;
    };
    text.lines().any(|line| {
        let mut parts = line.split_whitespace();
        let addr = parts.next().unwrap_or("");
        let dev = parts.nth(4).unwrap_or("");
        dev == iface && addr.len() >= 4 && addr[..4].eq_ignore_ascii_case("fe80")
    })
}

/// A source_version set in the config (the script's 950.7.1) wins over what the receiver reports.
fn conf_srcvers() -> Option<String> {
    CONF.get().map(|c| c.source_version.clone()).filter(|v| !v.is_empty())
}

/// Fill CarPlayStartSession's receiver fields from the car's own receiver: its Bonjour TXT first
/// (this libAirPlay refuses GET /info when idle), then GET /info. Logs only when the outcome
/// changes. True once deviceid and pk are known.
/// The receiver's pairing public key as libcpaac.so wrote it ("pk=<64 hex>"): this SDK puts no pk in
/// its Bonjour record and /info, and LIVI's CarPlayStartSession always carries one (run 26: pk_len=0).
fn shim_public_key(path: &str) -> Option<String> {
    let text = std::fs::read_to_string(path).ok()?;
    let pk = text.lines().find_map(|l| l.strip_prefix("pk="))?.trim();
    (pk.len() == 64 && pk.bytes().all(|b| b.is_ascii_hexdigit())).then(|| pk.to_ascii_lowercase())
}

async fn fill_receiver(cp: &mut CpConfig, ports: &[u32], iface: &str, shim: &str, last: &mut String) -> bool {
    if cp.public_key.is_empty() {
        if let Some(pk) = shim_public_key(shim) {
            log!("receiver public key from libcpaac.so ({shim}): {}...", &pk[..16]);
            cp.public_key = pk;
        }
    }
    let ip = iface_ipv4(iface);
    let m = tokio::task::spawn_blocking(move || mdns::query(ip)).await.unwrap_or_else(|e| Err(e.to_string()));
    let (summary, ok) = match m {
        Ok(f) => {
            let s = format!("mDNS _airplay._tcp: instance={:?} port={:?} deviceid={:?} srcvers={:?} pk={:?} txt={:?}",
                            f.instance, f.port, f.device_id, f.source_version, f.public_key, f.txt);
            if let Some(p) = f.port {
                cp.airplay_port = p as u32;
            }
            if cp.device_id.is_none() {
                cp.device_id = f.device_id.clone();
            }
            if cp.public_key.is_empty() {
                cp.public_key = f.public_key.clone().unwrap_or_default();
            }
            if let Some(v) = f.source_version.filter(|_| conf_srcvers().is_none()) {
                cp.source_version = v;
            }
            (s, f.device_id.is_some() && f.public_key.is_some())
        }
        Err(me) => match receiver::fetch(ports).await {
            Ok(info) => {
                cp.airplay_port = info.port;
                if cp.device_id.is_none() {
                    cp.device_id = info.device_id.clone();
                }
                if cp.public_key.is_empty() {
                    cp.public_key = info.public_key.clone().unwrap_or_default();
                }
                if let Some(v) = info.source_version.as_ref().filter(|_| conf_srcvers().is_none()) {
                    cp.source_version = v.clone();
                }
                (format!("receiver /info: {info:?} (mDNS: {me})"), info.device_id.is_some() && info.public_key.is_some())
            }
            Err(ie) => (format!("receiver identity not available yet - mDNS: {me}; /info: {ie}"), false),
        },
    };
    if summary != *last {
        log!("{summary}");
        *last = summary;
    }
    if ok {
        state("receiver_info_ok");
    }
    ok
}

async fn run(c: conf::Conf) {
    state("start");
    let auth = SharedCoprocessor::new(open_mfi(&c));

    let id = identity(&c);
    log!("identity: name={:?} bt_mac={} (from {}) ssid={:?}", id.name, hex(&id.bt_mac, 6),
         c.bt_mac_source, id.ssid);
    if id.bt_mac == [0; 6] {
        state("bt_mac_missing");
    }
    // Apple Maps EV routing: what the phone gets when it asks for the vehicle status (ev.rs)
    let vehicle = Arc::new(Vehicle::default());
    if c.ev {
        // a fixed charge from the config, else the car's last one and then every change of it
        let live = c.ev_soc.is_none().then(|| ev::read_soc(&c.ev_soc_file)).flatten();
        let st = ev::status(c.ev_soc.or(live), c.ev_range);
        log!("ev: EV routing on - plugs {}, charge {}, status {st}", ev::PLUGS, match (c.ev_soc, live) {
            (Some(_), _) => "fixed from the config".to_string(),
            (None, Some(_)) => format!("last seen on the bus ({})", c.ev_soc_file),
            (None, None) => format!("not yet seen ({} empty)", c.ev_soc_file),
        });
        vehicle.push_status(&serde_json::from_str(&st).expect("ev status json"));
        if c.ev_soc.is_none() {
            tokio::spawn(ev::follow(vehicle.clone(), c.ev_soc_file.clone(), live));
        }
    } else {
        log!("ev: EV routing off (ev=0)");
    }
    let feed = |on: bool| if on { vehicle.feed() } else { VehicleFeed::quiet() };

    let Some(conn) = bus(&c).await else {
        log!("FATAL: no session bus");
        state("bus_fail");
        return;
    };
    let objs = wait_for_adapter(&conn).await;
    let adapters: Vec<_> = objs.iter().filter(|o| o.has("ListenSPP")).cloned().collect();
    if adapters.is_empty() {
        log!("FATAL: no vbtd object offers ListenSPP");
        state("no_adapter");
        return;
    }
    state("adapter_found");
    for (uuid, name) in &c.listen {
        for a in &adapters {
            // vbtd only refuses a repeat while an earlier call is still in flight (5 s), and it
            // answers at once, so retrying quickly is safe. At boot the first call can come ~0.1 s
            // before vbtd's SPP layer is enabled: Ok(7) (cold start 2026-11-28).
            for attempt in 0..120 {
                let r = vbtd::call_i32(&conn, a, "ListenSPP", &(uuid.as_str(), name.as_str())).await;
                if r == Ok(0) || attempt % 20 == 0 {
                    log!("ListenSPP({uuid}, {name}) on {} attempt {attempt}: {r:?}", a.path);
                }
                if r == Ok(0) {
                    state(&format!("listen_ok {name}"));
                    break;
                }
                tokio::time::sleep(Duration::from_millis(250)).await;
            }
        }
    }
    let listened = Instant::now();
    // the object dump and the receiver lookup (~1.5 s) come after ListenSPP: the phone may be
    // connecting already (start at boot)
    {
        // diagnostic only, with up to 18 attribute calls: not on the way to the first session (round 5)
        let (cn, o) = (conn.clone(), objs.clone());
        tokio::spawn(async move { dump_objects(&cn, &o).await });
    }

    // the receiver may still be (re)starting; LIVI's default source version stands in until it answers
    let mut cp = cp_config(&c);
    if cp.source_version.is_empty() {
        cp.source_version = "320.17".to_string();
    }
    // one try now (the receiver may not be up yet at boot); the main loop keeps retrying without holding up advertising
    let mut last_rx_err = String::new();
    // the first try also runs off-loop (receiver_tick fires at once): it cost ~1.2 s before the loop
    let mut have_receiver = false;
    if !have_receiver {
        state("receiver_info_pending");
    }
    log!("CarPlayStartSession will say: port={} device_id={:?} pk_len={} srcvers={}",
         cp.airplay_port, cp.device_id, cp.public_key.len(), cp.source_version);

    let (rec_tx, mut rec_rx) = mpsc::unbounded_channel();
    if let Err(e) = fifo::spawn(&c.fifo, rec_tx) {
        log!("FATAL: open {}: {e}", c.fifo);
        state("fifo_fail");
        return;
    }
    log!("reading {} - waiting for the iPhone", c.fifo);
    state("waiting_for_phone");

    let (ev_tx, mut ev_rx) = mpsc::channel::<(u64, BringupEvent)>(64);
    let (end_tx, mut end_rx) = mpsc::unbounded_channel::<u64>();
    let mut session: Option<Sess> = None;
    let mut sid = 0u64;
    // A dead link while the phone is still connected would otherwise meet mid-stream bytes (run 5:
    // "peer does not speak iAP2" over and over). So a session started on an OLD connection is
    // gated: it sends the detect marker and drops input until the phone's own marker comes back.
    let mut fresh_conn = true;
    let mut resyncs = 0u32;
    let mut dropped_idle = 0usize;
    // UIPC channel of the current connection, from the tap's open marker (or the first data)
    let (chan_tx, chan_rx) = watch::channel::<Option<u16>>(None);
    let mut tx_confirmed = false;
    let mut connect_tick = tokio::time::interval(Duration::from_secs(30));
    connect_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    connect_tick.tick().await;
    let mut early: Vec<tokio::time::Instant> =
        c.connect_early.iter().map(|s| tokio::time::Instant::from_std(listened) + Duration::from_secs(*s)).collect();
    if !early.is_empty() {
        log!("car-side ConnectSPP {:?} s after ListenSPP unless the phone connects first", c.connect_early);
    }
    // the phone's Device objects (paired phones), polled for Connected while nothing is open. At
    // boot vbtd registers them only after its adapter (car log 2026-11-28: 0 at ListenSPP), so an
    // empty list is looked up again, once a second, for the first 2 minutes, and periodically while
    // idle thereafter so newly paired phones or walk-away reconnects are caught.
    let is_dev = |o: &vbtd::Obj| o.has("ConnectSPP") && o.has("getConnectedAttribute");
    let mut bt_devs: Vec<vbtd::Obj> = objs.iter().filter(|o| is_dev(o)).cloned().collect();
    let mut bt_watch = BtReconnectWatch::new(c.connect_after_bt);
    // Connected polling of the phone's Device objects, off-loop (review round 3)
    let bt_poll_armed = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (devs_tx, devs_rx) = watch::channel::<Vec<vbtd::Obj>>(Vec::new());
    let (btst_tx, mut btst_rx) = mpsc::channel::<Vec<(vbtd::Obj, Option<bool>)>>(1);
    let _ = devs_tx.send(bt_devs.clone());
    {
        let (conn, armed, devs_rx) = (conn.clone(), bt_poll_armed.clone(), devs_rx.clone());
        tokio::spawn(async move {
            loop {
                // poll first, then wait: 500 ms throughout (a walk-away return is caught as quickly as boot)
                if !armed.load(std::sync::atomic::Ordering::Relaxed) {
                    tokio::time::sleep(Duration::from_millis(500)).await;
                    continue;
                }
                let devs = devs_rx.borrow().clone();
                let mut st = Vec::with_capacity(devs.len());
                for d in devs {
                    match vbtd::attr_bool_timed(&conn, &d, "getConnectedAttribute").await {
                        Ok(v) => st.push((d, v)),
                        Err(()) => {} // timed out: no news about this device this round
                    }
                }
                if btst_tx.send(st).await.is_err() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
        });
    }
    if let Some(n) = c.connect_after_bt {
        log!("car-side ConnectSPP {n} s after the phone's Bluetooth connects unless it opens iAP2 first ({} device object(s))",
             bt_devs.len());
    } else {
        log!("car-side ConnectSPP after Bluetooth reconnect: armed after first session (default {} s, {} device object(s))",
             bt_watch.delay_secs(), bt_devs.len());
    }
    // LIVI's link opens by sending the iAP2 detect marker itself, so a session must start when vbtd
    // reports a new SPP connection, not only once the phone has sent something.
    // The scan walks vbtd's whole D-Bus tree (1-2 s on Gen5W_L 260319). Run inside the select loop it
    // held up the phone's records for seconds at a time (handshake lag grew 2 s -> 21 s), so it runs
    // in its own task, pauses while a session exists, and the loop only receives its results.
    // the scan task's first result is the baseline (connections present at start are ignored)
    let mut known_ports: Vec<String> = Vec::new();
    let ports_paused = Arc::new(std::sync::atomic::AtomicBool::new(false));
    // car-side ConnectSPP calls skip themselves when the loop is no longer idle
    let conn_busy = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let tun_active = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (ports_tx, mut ports_rx) = mpsc::channel::<(Vec<String>, bool, Vec<vbtd::Obj>)>(1);
    {
        let (conn, paused, tun_active) = (conn.clone(), ports_paused.clone(), tun_active.clone());
        let txlock = std::path::Path::new(&c.fifo).with_file_name("txlock");
        tokio::spawn(async move {
            // the tap's 0xF0 marker reports every new connection; the scan is the fallback and the
            // source of the phone's Device objects (1 s while none are known, as at boot, then 4 s)
            let mut was_paused = true;
            let mut have_devs = false;
            let first_pid = vbtd::vbtd_pid();
            let mut restart_noted = false;
            let mut first = true;
            loop {
                if !first {
                    let early = listened.elapsed() < Duration::from_secs(120);
                    let secs = if !have_devs && early { 1 } else if early { 4 } else { 15 };
                    tokio::time::sleep(Duration::from_secs(secs)).await;
                }
                first = false;
                // a restarted vbtd has no TX thread (the patch's txlock survives it) and forgot our
                // ListenSPP: clear the lock and exit so the keeper starts a fresh worker (review round 2)
                let pid = vbtd::vbtd_pid();
                let first_gone = first_pid.is_some_and(|p| {
                    !std::fs::read_to_string(format!("/proc/{p}/comm")).is_ok_and(|c| c.starts_with("vbtd"))
                });
                if first_gone && pid.is_some() {
                    if !restart_noted {
                        log!("vbtd restarted (pid {first_pid:?} -> {pid:?}) - clearing {}; worker restarts {}",
                             txlock.display(), if tun_active.load(std::sync::atomic::Ordering::Relaxed) { "when CarPlay ends" } else { "now" });
                        let _ = std::fs::remove_file(&txlock);
                        restart_noted = true;
                    }
                    if !tun_active.load(std::sync::atomic::Ordering::Relaxed) {
                        std::process::exit(3);
                    }
                    continue;
                }
                if paused.load(std::sync::atomic::Ordering::Relaxed) {
                    was_paused = true;
                    continue;
                }
                let Some(p) = pid else { continue };
                let t0 = Instant::now();
                let (objs, complete) = vbtd::walk(&conn, p).await;
                let ms = t0.elapsed().as_millis();
                if ms > 1000 {
                    log!("vbtd scan took {ms} ms");
                }
                if !complete {
                    // a timed-out Introspect: a partial picture would make known ports look new
                    log!("vbtd scan incomplete ({} object(s)) - ignored", objs.len());
                    continue;
                }
                let ports: Vec<String> = objs.iter().filter(|o| o.has("SendData")).map(|o| o.path.clone()).collect();
                let devs: Vec<vbtd::Obj> = objs.into_iter()
                    .filter(|o| o.has("ConnectSPP") && o.has("getConnectedAttribute")).collect();
                have_devs = !devs.is_empty();
                // the first result after a pause only refreshes the known list: the connection that
                // started the paused session must not count as new
                if ports_tx.send((ports, was_paused, devs)).await.is_err() {
                    break;
                }
                was_paused = false;
            }
        });
    }
    // the receiver lookup (~1.5 s) also runs outside the loop
    let mut receiver_tick = tokio::time::interval(Duration::from_secs(10));
    receiver_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let (recv_tx, mut recv_rx) = mpsc::channel::<(CpConfig, bool, String)>(1);
    let mut recv_busy = false;
    // watchdog: an ungated session that has heard nothing from the phone for this long before
    // Identified is dead (the phone gave up); without it the link sits in Normal forever (run 8)
    const WATCHDOG: Duration = Duration::from_secs(12);
    let mut wd_sid = 0u64;
    let mut wd_last_rx = tokio::time::Instant::now();
    let mut wd_identified = false;
    let mut session_seen = false;
    // CarPlay (AirPlay) is up from the shim's Start to its End, whatever happens to the tunnel link
    let mut cp_active = false;
    let mut tun_stalled = false;
    let mut no_tun_drops = 0u64;
    // an identified BT session with no CarPlay and nothing from the phone for this long is dead (round 5)
    const REAP: Duration = Duration::from_secs(180); // long enough for a first-time "Use CarPlay?" prompt
    let mut recv_tries = 0u32;
    let mut defer_logged = false;
    let mut defer_since: Option<Instant> = None;
    // after a link ends: is the SPP connection still there? asked off-loop, answered here
    let (endscan_tx, mut endscan_rx) = mpsc::channel::<(u64, bool)>(4);
    // the session whose TX may reach the FIFO; an old session's leftovers are dropped (review round 1)
    let tx_sid = Arc::new(std::sync::atomic::AtomicU64::new(0));
    let link = LinkConfig {
        max_outstanding: 4,
        control_version: 2,
        max_packet_len: c.link_max_packet,
        retransmit_timeout_ms: c.link_rto_ms,
        max_retransmits: c.link_retries,
        ..Default::default()
    };
    log!("iAP2 link: max_packet_len={} retransmit={} ms x {}", link.max_packet_len,
         link.retransmit_timeout_ms, link.max_retransmits);
    let np_path = std::path::Path::new(&c.tunnel_down)
        .parent()
        .map(|p| p.join("cpnp.down").to_string_lossy().into_owned())
        .unwrap_or_else(|| "/run/iap2bt/cpnp.down".to_string());
    let np = nowplaying::Bridge::open(&np_path);
    let start = |why: &str, cp: &CpConfig, sid: u64, gated: bool| -> Sess {
        log!("starting iAP2 session #{sid} ({why}){}", if gated { " - gated until the phone's detect marker" } else { "" });
        state(if gated { "session_resync" } else { "session_start" });
        let (ours, theirs) = tokio::io::duplex(1 << 16);
        let (rd, wr) = tokio::io::split(ours);
        let (channel, mut art_rx) = spawn_link_stream(theirs, link.clone(), false);
        let np_art = np.clone();
        tokio::spawn(async move {
            while let Some(data) = art_rx.recv().await {
                np_art.on_artwork(data);
            }
        });
        tx_sid.store(sid, std::sync::atomic::Ordering::Relaxed);
        tokio::spawn(tx_pump(rd, chan_rx.clone(), c.tx_fifo.clone(), sid, tx_sid.clone()));
        let (auth, id, cp, ev_tx, end_tx, vfeed) =
            (auth.clone(), id.clone(), cp.clone(), ev_tx.clone(), end_tx.clone(), feed(c.ev));
        // at boot the shim may write the receiver key only after our first lookup
        let mut cp = cp;
        if cp.public_key.is_empty() {
            if let Some(pk) = shim_public_key(&c.shim_identity) {
                log!("receiver public key from libcpaac.so ({}): {}...", c.shim_identity, &pk[..16]);
                cp.public_key = pk;
            }
        }
        // tag this session's events with its id, so a replaced session cannot speak for the new one
        let (pev_tx, mut pev_rx) = mpsc::channel::<BringupEvent>(64);
        tokio::spawn(async move {
            while let Some(e) = pev_rx.recv().await {
                if ev_tx.send((sid, e)).await.is_err() {
                    break;
                }
            }
            // run_accessory has returned (its sender is gone): report the end after its last event
            let _ = end_tx.send(sid);
        });
        tokio::spawn(async move {
            run_accessory(ev::EvChannel(channel), auth, id, cp, pev_tx, vfeed).await;
        });
        Sess { sid, ch: None, wr, gated, dropped: 0 }
    };

    // iAP2 inside the CarPlay session (tunnel.rs): the shim's FIFOs exist only when the script set
    // them up; LIVI's tunnel link settings
    let tun_link = LinkConfig { max_outstanding: 4, control_version: 2, zero_ack: true, ..Default::default() };
    let (tun_tx, mut tun_rx) = mpsc::unbounded_channel::<tunnel::Up>();
    // AppProjection dying mid-CarPlay sends no End: the pid check below sends one itself (round 6)
    let tun_end_tx = tun_tx.clone();
    let (tev_tx, mut tev_rx) = mpsc::channel::<BringupEvent>(64);
    let mut tun_down: Option<mpsc::Sender<Vec<u8>>> = None;
    if std::path::Path::new(&c.tunnel_up).exists() && std::path::Path::new(&c.tunnel_down).exists() {
        match (tunnel::spawn_reader(&c.tunnel_up, tun_tx), tunnel::spawn_writer(&c.tunnel_down)) {
            (Ok(()), Ok(down)) => {
                log!("tunnel: iAP2 inside the CarPlay session via {} / {}", c.tunnel_up, c.tunnel_down);
                tun_down = Some(down);
            }
            (r, w) => log!("tunnel: FIFOs unusable ({:?} / {:?}) - off", r.err(), w.err()),
        }
    } else {
        log!("tunnel: no FIFOs ({}) - off", c.tunnel_up);
    }
    let mut tun: Option<WriteHalf<DuplexStream>> = None;
    let mut tun_n = 0u64;
    let mut hud = hud::Hud::new_for_car(&c.hud_tty, &c.hud_profile, &c.name);
    hud.own = c.hud_own.clone();
    let mut hud_tick = tokio::time::interval(Duration::from_millis(200));
    let mut ap_tick = tokio::time::interval(Duration::from_secs(2));
    ap_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut ap_pid: Option<u32> = None;
    // sessions up to this id predate the CarPlay session; End closes only those
    let mut cp_start_sid = 0u64;
    let (switch_tx, mut switch_rx) = mpsc::channel::<String>(8);
    spawn_switch_server(switch_tx);

    loop {
        let bt_idle = !cp_active && tun.is_none() && session.as_ref().is_none_or(|s| s.gated && s.ch.is_none());
        if !bt_idle {
            bt_watch.cancel_pending();
        }
        let bt_armed = bt_watch.is_enabled(sid, tun_n);
        let bt_due = bt_watch.pending_at();
        ports_paused.store(!bt_idle || bt_due.is_some(), std::sync::atomic::Ordering::Relaxed);
        conn_busy.store(!bt_idle, std::sync::atomic::Ordering::Relaxed);
        tun_active.store(cp_active || tun.is_some(), std::sync::atomic::Ordering::Relaxed);
        bt_poll_armed.store(bt_armed && bt_idle && bt_due.is_none(), std::sync::atomic::Ordering::Relaxed);
        if session.is_some() {
            session_seen = true;
        }
        if session.is_none() {
            tx_sid.store(0, std::sync::atomic::Ordering::Relaxed);
        }
        if let Some(s) = &session {
            if s.sid != wd_sid {
                wd_sid = s.sid;
                wd_last_rx = tokio::time::Instant::now();
                wd_identified = false;
            }
        }
        let wd_armed = !wd_identified && !cp_active && tun.is_none() && session.as_ref().is_some_and(|s| !s.gated);
        let reap_armed = wd_identified && !cp_active && tun.is_none() && session.as_ref().is_some_and(|s| !s.gated);
        if bt_due.is_none() {
            defer_logged = false;
            defer_since = None;
        }
        tokio::select! {
            biased;
            Some(rec) = rec_rx.recv() => {
                let lag = rec.at.elapsed().as_millis();
                if lag > 200 {
                    log!("RX queue lag {lag} ms (event {})", rec.event);
                }
                if rec.event != 3 {
                    // markers from the vbtd tap: 0xF0 = channel opened + RX-ready sent (offset field
                    // = ioctl result), 4 = RX_DATA_READY notification, anything else = other UIPC event
                    match rec.event {
                        0xF0 => {
                            log!("TAP: channel {} opened, RX_READY requested (ioctl result {})",
                                 rec.layer_specific, rec.offset);
                            let _ = chan_tx.send(Some(rec.layer_specific));
                            bt_watch.cancel_pending();
                            // a new RFCOMM connection: a session that already carried data (or a
                            // dead-link resync) belongs to the old one. An ungated session without
                            // data yet was started by this connection's SerialPort object, which can
                            // show up a moment before this marker (run 6).
                            if session.as_ref().is_some_and(|s| s.ch.is_some() || s.gated) {
                                if let Some(mut old) = session.take() {
                                    log!("new connection while session #{} runs - closing it", old.sid);
                                    let _ = old.wr.shutdown().await;
                                }
                                // start the new one now: the phone waits for us to speak first, and its
                                // SerialPort object keeps the old path, so the port poll never sees it
                                // as new (run 17: reconnect after CarPlay, no session, no CarPlay pop-up)
                                sid += 1;
                                session = Some(start(&format!("new connection on channel {}", rec.layer_specific), &cp, sid, false));
                            } else if let Some(s) = &session {
                                log!("channel opened for session #{} (no data yet) - keeping it", s.sid);
                            } else {
                                // walk-away / post-CarPlay reconnect when session is None and vbtd
                                // kept the old SerialPort path (so ports_tick cannot treat it as fresh)
                                sid += 1;
                                session = Some(start(&format!("new connection on channel {}", rec.layer_specific), &cp, sid, false));
                            }
                            fresh_conn = false;
                            resyncs = 0;
                            dropped_idle = 0;
                        }
                        0xF1 => {
                            if rec.offset != 0 {
                                log!("TAP: BrcmSpp_send failed on channel {} (result {})", rec.layer_specific, rec.offset);
                                continue;
                            }
                            if !tx_confirmed {
                                log!("TAP: vbtd sent our first frame on channel {} (BrcmSpp_send result {})",
                                     rec.layer_specific, rec.offset);
                                tx_confirmed = true;
                                state("tx_sent");
                            }
                            continue;
                        }
                        0xF2 => log!("TAP: vbtd TX thread running"),
                        4 => log!("TAP: RX_DATA_READY on channel {}", rec.layer_specific),
                        e => log!("TAP: UIPC event {e} on channel {}", rec.layer_specific),
                    }
                    if rec.event != 5 {
                        // event 5 = TX-ready, one per send: not worth a state-file append each
                        state(&format!("tap_event {}", rec.event));
                    }
                    continue;
                }
                log!("RX ch={} ls=0x{:04x} ev={} len={} {}", rec.channel, rec.layer_specific,
                     rec.event, rec.data.len(), hex(&rec.data, 48));
                if chan_rx.borrow().is_none() {
                    let _ = chan_tx.send(Some(rec.layer_specific));
                }
                let marker = find(&rec.data, &DETECT_MARKER);
                if session.is_none() {
                    if marker.is_some() || fresh_conn {
                        state("bt_data");
                        sid += 1;
                        fresh_conn = false;
                        bt_watch.cancel_pending();
                        session = Some(start(&format!("data on uipc channel {}", rec.channel), &cp, sid, false));
                    } else if resyncs < MAX_RESYNCS {
                        resyncs += 1;
                        sid += 1;
                        session = Some(start(&format!("resync {resyncs}/{MAX_RESYNCS}: data from a dead link"), &cp, sid, true));
                    } else {
                        if dropped_idle == 0 {
                            log!("no session and resyncs used up - dropping data until a new connection");
                        }
                        dropped_idle += rec.data.len();
                        continue;
                    }
                }
                if let Some(s) = session.as_mut() {
                    let ch = *s.ch.get_or_insert(rec.channel);
                    if rec.channel != ch {
                        log!("(data on uipc channel {} ignored; session is on {ch})", rec.channel);
                        continue;
                    }
                    let mut data = &rec.data[..];
                    if s.gated {
                        match marker {
                            Some(pos) => {
                                log!("resync: the phone's detect marker arrived after {} dropped bytes", s.dropped);
                                s.gated = false;
                                data = &rec.data[pos..];
                            }
                            None => {
                                if s.dropped == 0 {
                                    log!("resync: dropping mid-stream data until the phone answers our detect");
                                }
                                s.dropped += data.len();
                                continue;
                            }
                        }
                    }
                    wd_last_rx = tokio::time::Instant::now();
                    match tokio::time::timeout(Duration::from_millis(500), s.wr.write_all(data)).await {
                        Ok(Ok(())) => {}
                        Ok(Err(e)) => log!("link input closed: {e}"),
                        Err(_) => {
                            // the link is not draining (stuck behind TX): end it rather than freeze the loop
                            log!("session #{} link input stalled 500 ms - closing it", s.sid);
                            if let Some(mut old) = session.take() {
                                let _ = old.wr.shutdown().await;
                            }
                        }
                    }
                }
            }
            _ = receiver_tick.tick(), if !have_receiver && !recv_busy && tun.is_none() && (recv_tries < 3 || cp.public_key.is_empty()) => {
                recv_busy = true;
                recv_tries += 1;
                let (mut cp2, ports, iface, shim, mut last2, tx) = (cp.clone(), c.airplay_ports.clone(),
                    c.wifi_iface.clone(), c.shim_identity.clone(), last_rx_err.clone(), recv_tx.clone());
                tokio::spawn(async move {
                    let ok = fill_receiver(&mut cp2, &ports, &iface, &shim, &mut last2).await;
                    let _ = tx.send((cp2, ok, last2)).await;
                });
            }
            Some((cp2, ok, last2)) = recv_rx.recv() => {
                recv_busy = false;
                last_rx_err = last2;
                cp = cp2; // partial info too (port, device id, srcvers), as upstream mutated it in place
                have_receiver = ok;
            }
            _ = tokio::time::sleep_until(wd_last_rx + WATCHDOG), if wd_armed => {
                if let Some(mut old) = session.take() {
                    log!("watchdog: session #{} heard nothing from the phone for {} s before Identified - closing it",
                         old.sid, WATCHDOG.as_secs());
                    state("session_watchdog");
                    let _ = old.wr.shutdown().await;
                }
                if resyncs < MAX_RESYNCS {
                    resyncs += 1;
                    sid += 1;
                    session = Some(start(&format!("resync {resyncs}/{MAX_RESYNCS} after the watchdog"), &cp, sid, true));
                } else {
                    log!("ready for a new connection");
                }
            }
            _ = ap_tick.tick(), if cp_active => {
                // not found at Start (it may have been starting): keep looking while CarPlay runs
                if ap_pid.is_none() {
                    ap_pid = appprojection_pid();
                    if let Some(p) = ap_pid { log!("AppProjection pid {p} found - watching it"); }
                    continue;
                }
                let p = ap_pid.unwrap_or(0);
                if !std::path::Path::new(&format!("/proc/{p}")).exists() {
                    log!("AppProjection pid {p} is gone without a CarPlay end - ending the session here");
                    ap_pid = None;
                    let _ = tun_end_tx.send(tunnel::Up::EndOf(tun_n));
                }
            }
            _ = tokio::time::sleep_until(wd_last_rx + REAP), if reap_armed => {
                if let Some(mut old) = session.take() {
                    log!("session #{} identified but no CarPlay and nothing from the phone for {} s - closing it",
                         old.sid, REAP.as_secs());
                    state("session_reaped");
                    let _ = old.wr.shutdown().await;
                }
            }
            Some((now, after_pause, fresh_devs)) = ports_rx.recv() => {
                // device objects for the Bluetooth-reconnect watch (no tree walk in the loop any more)
                let changed = fresh_devs.len() != bt_devs.len()
                    || fresh_devs.iter().zip(&bt_devs).any(|(a, b)| a.path != b.path || a.bus != b.bus);
                if changed {
                    log!("{} device object(s) {:.1} s after ListenSPP", fresh_devs.len(), listened.elapsed().as_secs_f32());
                    bt_devs = fresh_devs;
                    let _ = devs_tx.send(bt_devs.clone());
                }
                // L4: a session that came and went between two results also makes this a baseline
                let after_pause = after_pause || session_seen;
                session_seen = session.is_some();
                if session.is_none() && !after_pause {
                    let fresh: Vec<_> = now.iter().filter(|p| !known_ports.contains(p)).cloned().collect();
                    if !fresh.is_empty() {
                        log!("new SPP connection object(s): {fresh:?}");
                        state("spp_connected");
                        sid += 1;
                        fresh_conn = false;
                        bt_watch.cancel_pending();
                        session = Some(start(&format!("new SerialPort {fresh:?}"), &cp, sid, false));
                    }
                }
                known_ports = now;
            }
            Some((esid, ev)) = ev_rx.recv() => {
                let current = session.as_ref().is_some_and(|s| s.sid == esid);
                match &ev {
                    BringupEvent::Incoming { msg_id, frame } => {
                        if *msg_id != 0x5001 {
                            // 0x5001 NowPlaying arrives twice a second while music plays
                            log!("iAP2 <- 0x{msg_id:04X} ({} bytes)", frame.len());
                        }
                        hud.on_frame(frame);
                        np.on_frame(*msg_id, frame);
                    }
                    other => log!("BRINGUP: {other:?}"),
                }
                if !current {
                    continue; // from a session that was already replaced
                }
                if matches!(ev, BringupEvent::Identified) {
                    resyncs = 0;
                    wd_identified = true;
                }
                if let Some(s) = event_stage(&ev) {
                    state(s);
                }
            }
            Some(g) = end_rx.recv() => {
                if session.as_ref().is_none_or(|s| s.sid != g) {
                    continue; // an older session, already replaced
                }
                let dropped = session.take().map_or(0, |s| s.dropped);
                log!("iAP2 session #{g} ended{}", if dropped > 0 { format!(" ({dropped} bytes dropped while gated)") } else { String::new() });
                // still connected (and no Wi-Fi tunnel running)? then re-open the link right away (gated)
                if !cp_active && tun.is_none() && resyncs < MAX_RESYNCS {
                    let (conn, tx) = (conn.clone(), endscan_tx.clone());
                    tokio::spawn(async move {
                        let open = !serial_ports(&conn).await.is_empty();
                        let _ = tx.send((g, open)).await;
                    });
                } else {
                    log!("ready for a new connection");
                }
            }
            Some((g, open)) = endscan_rx.recv() => {
                // only if nothing else started meanwhile
                if open && !cp_active && session.is_none() && tun.is_none() && resyncs < MAX_RESYNCS && sid == g {
                    resyncs += 1;
                    sid += 1;
                    session = Some(start(&format!("resync {resyncs}/{MAX_RESYNCS} after the link ended"), &cp, sid, true));
                } else if !open {
                    log!("ready for a new connection");
                }
            }
            Some(up) = tun_rx.recv() => match up {
                tunnel::Up::Start => {
                    let Some(down) = tun_down.clone() else { continue };
                    cp_active = true;
                    cp_start_sid = sid;
                    tun_stalled = false;
                    ap_pid = appprojection_pid();
                    log!("CarPlay started (AppProjection pid {:?})", ap_pid);
                    if let Some(mut old) = tun.take() {
                        let _ = old.shutdown().await;
                    }
                    if session.as_ref().is_some_and(|s| s.gated) {
                        if let Some(mut old) = session.take() {
                            log!("tunnel started - closing idle BT resync session #{}", old.sid);
                            let _ = old.wr.shutdown().await;
                        }
                    }
                    bt_watch.on_tunnel_start();
                    tun_n += 1;
                    log!("tunnel: CarPlay session started - iAP2 session T{tun_n} inside it");
                    state("tunnel_start");
                    let (ours, theirs) = tokio::io::duplex(1 << 16);
                    let (mut rd, wr) = tokio::io::split(ours);
                    let (channel, mut art_rx) = spawn_link_stream(theirs, tun_link.clone(), true);
                    let np_art = np.clone();
                    tokio::spawn(async move {
                        while let Some(data) = art_rx.recv().await {
                            np_art.on_artwork(data);
                        }
                    });
                    tokio::spawn(async move {
                        let mut buf = vec![0u8; 65536];
                        let mut drops = 0u64;
                        while let Ok(n) = rd.read(&mut buf).await {
                            if n == 0 {
                                break;
                            }
                            let pkt = buf[..n].to_vec();
                            match tokio::time::timeout(Duration::from_millis(250), down.send(pkt)).await {
                                Ok(Ok(())) => {}
                                Ok(Err(_)) => break,
                                Err(_) => {
                                    drops += 1;
                                    if drops == 1 || drops % 100 == 0 {
                                        log!("tunnel: cptun.down stalled/full, dropped {drops} packet(s)");
                                    }
                                }
                            }
                        }
                    });
                    let (auth, id, cp, tev_tx, vfeed) = (auth.clone(), id.clone(), cp.clone(), tev_tx.clone(), feed(c.ev));
                    tokio::spawn(async move {
                        run_accessory(ev::EvChannel(channel), auth, id, cp, tev_tx, vfeed).await;
                        log!("tunnel: iAP2 session T{tun_n} ended");
                    });
                    tun = Some(wr);
                }
                tunnel::Up::Data(d) => match tun.as_mut() {
                    Some(wr) => {
                        let wait = Duration::from_millis(if tun_stalled { 1 } else { 500 });
                        let r = match tokio::time::timeout(wait, wr.write_all(&d)).await {
                            Ok(r) => {
                                tun_stalled = false;
                                r
                            }
                            Err(_) => {
                                // CarPlay itself keeps running (audio/video are not on this link): drop, keep the session
                                if !tun_stalled {
                                    log!("tunnel: link input stalled - dropping until it drains");
                                }
                                tun_stalled = true;
                                Ok(())
                            }
                        };
                        if let Err(e) = r {
                            log!("tunnel: link input closed: {e}");
                            tun = None;
                            tun_stalled = false;
                            resyncs = 0;
                            dropped_idle = 0;
                            bt_watch.on_tunnel_end(Instant::now());
                        }
                    }
                    None => {
                        no_tun_drops += 1;
                        if no_tun_drops == 1 || no_tun_drops % 100 == 0 {
                            log!("tunnel: {} bytes from the phone with no tunnel session - dropped (#{no_tun_drops})", d.len());
                        }
                    }
                },
                tunnel::Up::EndOf(n) if n != tun_n => {
                    log!("stale end for CarPlay session T{n} ignored (T{tun_n} runs)");
                }
                tunnel::Up::End | tunnel::Up::EndOf(_) => {
                    // the clean-up runs even if the tunnel link already died (tun gone) while CarPlay ran
                    if !cp_active && tun.is_none() {
                        continue; // a second End (the pid check and the shim both reported it)
                    }
                    cp_active = false;
                    ap_pid = None;
                    log!("tunnel: CarPlay session ended - closing iAP2 session T{tun_n}");
                    state("tunnel_end");
                    hud.end("the CarPlay session ended");
                    if let Some(mut old) = tun.take() {
                        let _ = old.shutdown().await;
                    }
                    // only a session from before CarPlay started: a fresh one the phone just opened stays
                    if session.as_ref().is_some_and(|s| s.sid <= cp_start_sid) {
                        if let Some(mut old_sess) = session.take() {
                            log!("tunnel ended - closing stale BT session #{}", old_sess.sid);
                            let _ = old_sess.wr.shutdown().await;
                        }
                    }
                    resyncs = 0;
                    dropped_idle = 0;
                    tun_stalled = false;
                    bt_watch.on_tunnel_end(Instant::now());
                }
            },
            Some(ev) = tev_rx.recv() => {
                match &ev {
                    BringupEvent::Incoming { msg_id, frame } => {
                        if *msg_id != 0x5001 {
                            log!("tunnel iAP2 <- 0x{msg_id:04X} ({} bytes)", frame.len());
                        }
                        hud.on_frame(frame);
                        np.on_frame(*msg_id, frame);
                    }
                    other => log!("tunnel BRINGUP: {other:?}"),
                }
                if let Some(s) = event_stage(&ev) {
                    state(&format!("tunnel_{s}"));
                }
            }
            Some(target_addr) = switch_rx.recv() => {
                log!("switch: UI requested wireless CarPlay on {target_addr}");
                if let Some(pid) = vbtd::vbtd_pid() {
                    let mut matched = None;
                    for d in vbtd::discover(&conn, pid).await.into_iter().filter(|o| o.has("ConnectSPP")) {
                        if let Some(addr) = vbtd::attr(&conn, &d, "getAddressAttribute").await {
                            if mac_eq(&addr, &target_addr) {
                                matched = Some(d);
                                break;
                            }
                        }
                    }
                    if let Some(d) = matched {
                        bt_watch.cancel_pending();
                        if let Some(mut old) = session.take() {
                            log!("switch: closing BT session #{} before switching to {}", old.sid, d.path);
                            let _ = old.wr.shutdown().await;
                        }
                        state("ui_switch");
                        let r = vbtd::call_i32(&conn, &d, "ConnectSPP", &(c.phone_uuid.as_str(), "iAP2")).await;
                        log!("switch: ConnectSPP({}) on {}: {r:?}", c.phone_uuid, d.path);
                    } else {
                        log!("switch: no paired vbtd device matched {target_addr}");
                    }
                } else {
                    log!("switch: vbtd not running");
                }
            }
            _ = hud_tick.tick() => hud.tick(),
            _ = connect_tick.tick(), if session.is_none() && tun.is_none() && !cp_active && c.connect_out => {
                let (cn, u, b) = (conn.clone(), c.phone_uuid.clone(), conn_busy.clone());
                tokio::spawn(async move { connect_phone(&cn, &u, &b).await });
            }
            _ = tokio::time::sleep_until(early.first().copied().unwrap_or_else(tokio::time::Instant::now)), if !early.is_empty() => {
                early.remove(0);
                // only while the phone has opened nothing at all: no session, no channel
                if sid == 0 && chan_rx.borrow().is_none() {
                    log!("no iAP2 connection from the phone {} s after ListenSPP - connecting from the car",
                         listened.elapsed().as_secs());
                    state("connect_early");
                    let (cn, u, b) = (conn.clone(), c.phone_uuid.clone(), conn_busy.clone());
                    tokio::spawn(async move { connect_phone(&cn, &u, &b).await });
                } else {
                    early.clear();
                }
            }
            Some(st) = btst_rx.recv() => {
                if !(bt_armed && bt_idle && bt_due.is_none()) {
                    continue;
                }
                let states: Vec<(&vbtd::Obj, Option<bool>)> = st.iter().map(|(d, v)| (d, *v)).collect();
                let now = Instant::now();
                if let Some((fire_at, d)) = bt_watch.observe(now, bt_idle, sid, tun_n, &states) {
                    let n = fire_at.saturating_duration_since(now).as_secs();
                    log!("phone Bluetooth connected ({}) {:.1} s after ListenSPP - car-side ConnectSPP in {n} s unless it opens iAP2 first",
                         d.path, listened.elapsed().as_secs_f32());
                    state("phone_bt_connected");
                }
            }
            _ = tokio::time::sleep_until(bt_due.map(tokio::time::Instant::from_std).unwrap_or_else(tokio::time::Instant::now)), if bt_due.is_some() => {
                if let Some(due) = bt_due {
                    let now = Instant::now().max(due);
                    if let Some(d) = bt_watch.take_due(now, bt_idle) {
                        // wpa_cli/iw run on a blocking thread, bounded: a hung control socket must not freeze the loop
                        static PROBING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
                        let on_air = if PROBING.swap(true, std::sync::atomic::Ordering::AcqRel) {
                            false // the previous probe is still running (hung wpa_cli): treat as not ready
                        } else {
                            let r = tokio::time::timeout(Duration::from_millis(300), tokio::task::spawn_blocking(|| {
                                let r = ap_on_air().is_some();
                                PROBING.store(false, std::sync::atomic::Ordering::Release);
                                r
                            })).await;
                            matches!(r, Ok(Ok(true)))
                        };
                        let wifi_ready = on_air && iface_has_ll6(&c.wifi_iface);
                        if !wifi_ready {
                            if !defer_logged {
                                log!("ConnectSPP deferred: waiting for Wi-Fi AP + link-local on {}", c.wifi_iface);
                                defer_logged = true;
                                defer_since = Some(now);
                            }
                            // re-check every second for 30 s, then every 5 s (Wi-Fi switched off on the phone side)
                            let long = defer_since.is_some_and(|t| now.duration_since(t) > Duration::from_secs(30));
                            bt_watch.defer_for(now, d, if long { 5 } else { BT_DEFER_SECS });
                        } else {
                            defer_logged = false;
                            defer_since = None;
                            log!("no iAP2 connection from the phone - connecting from the car");
                            state("connect_after_bt");
                            let (cn, u, b) = (conn.clone(), c.phone_uuid.clone(), conn_busy.clone());
                            tokio::spawn(async move {
                                if b.load(std::sync::atomic::Ordering::Relaxed) {
                                    log!("ConnectSPP skipped: a session started meanwhile");
                                    return;
                                }
                                let r = vbtd::call_i32(&cn, &d, "ConnectSPP", &(u.as_str(), "iAP2")).await;
                                log!("ConnectSPP({u}) on {}: {r:?}", d.path);
                            });
                            // the fixed timers stay as the backstop, but none sooner than 15 s from now
                            let min = tokio::time::Instant::now() + Duration::from_secs(15);
                            early = early.into_iter().map(|t| t.max(min)).collect();
                            early.dedup();
                        }
                    }
                }
            }
        }
    }
}

const MAX_RESYNCS: u32 = 5;
const DETECT_MARKER: [u8; 6] = [0xFF, 0x55, 0x02, 0x00, 0xEE, 0x10];
const DEFAULT_BT_RECONNECT_DELAY_SECS: u64 = 3;
const TUNNEL_END_COOLDOWN_SECS: u64 = 5;
const BT_RETRY_MAX: u8 = 3;
/// past the cap, slow retries (every 5 min) for at most this many more tries per connection episode
const BT_SLOW_RETRY_MAX: u8 = 6;
const BT_RETRY_INTERVAL_SECS: u64 = 20;
const BT_DEFER_SECS: u64 = 1;

/// Tracks Bluetooth device connection transitions so the bridge issues bounded car-side
/// `ConnectSPP` attempts (up to `BT_RETRY_MAX` per BT connection episode, spaced by
/// `BT_RETRY_INTERVAL_SECS`) whenever no SPP session or Wi-Fi CarPlay tunnel is active.
/// Keeps working after the first session for walk-away / quick-stop / crash-recovery reconnects.
struct BtReconnectWatch {
    configured_delay: Option<u64>,
    cooldown_until: Option<Instant>,
    attempts: HashMap<String, (u8, Instant)>,
    pending: Option<(Instant, vbtd::Obj)>,
}

impl BtReconnectWatch {
    fn new(configured_delay: Option<u64>) -> Self {
        Self {
            configured_delay,
            cooldown_until: None,
            attempts: HashMap::new(),
            pending: None,
        }
    }

    fn is_enabled(&self, sid: u64, tun_n: u64) -> bool {
        self.configured_delay.is_some() || tun_n > 0 || sid > 0
    }

    fn delay_secs(&self) -> u64 {
        self.configured_delay.unwrap_or(DEFAULT_BT_RECONNECT_DELAY_SECS)
    }

    fn pending_at(&self) -> Option<Instant> {
        self.pending.as_ref().map(|(at, _)| *at)
    }

    fn cancel_pending(&mut self) {
        self.pending = None;
    }

    fn on_tunnel_start(&mut self) {
        self.pending = None;
        self.cooldown_until = None;
        self.attempts.clear();
    }

    fn on_tunnel_end(&mut self, now: Instant) {
        self.pending = None;
        self.attempts.clear();
        self.cooldown_until = Some(now + Duration::from_secs(TUNNEL_END_COOLDOWN_SECS));
    }

    fn observe(
        &mut self,
        now: Instant,
        idle: bool,
        sid: u64,
        tun_n: u64,
        states: &[(&vbtd::Obj, Option<bool>)],
    ) -> Option<(Instant, vbtd::Obj)> {
        if !idle || !self.is_enabled(sid, tun_n) {
            self.pending = None;
            return None;
        }
        if self.pending.is_some() {
            return None;
        }
        if self.cooldown_until.is_some_and(|until| now < until) {
            for (dev, connected) in states {
                if !matches!(connected, Some(true)) {
                    self.attempts.remove(&dev.path);
                }
            }
            return None;
        }
        self.cooldown_until = None;

        let delay = self.delay_secs();
        let mut scheduled = None;
        for (dev, connected) in states {
            match connected {
                Some(true) => {
                    if scheduled.is_none() {
                        match self.attempts.get(&dev.path) {
                            None => {
                                let fire_at = now + Duration::from_secs(delay);
                                self.pending = Some((fire_at, (*dev).clone()));
                                scheduled = Some((fire_at, (*dev).clone()));
                            }
                            Some(&(count, next_at)) if count < BT_RETRY_MAX && now >= next_at => {
                                self.pending = Some((now, (*dev).clone()));
                                scheduled = Some((now, (*dev).clone()));
                            }
                            // past the cap: one more try every 5 minutes while the phone stays connected
                            Some(&(count, next_at)) if count < BT_RETRY_MAX + BT_SLOW_RETRY_MAX && now >= next_at + Duration::from_secs(300) => {
                                self.pending = Some((now, (*dev).clone()));
                                scheduled = Some((now, (*dev).clone()));
                            }
                            _ => {}
                        }
                    }
                }
                Some(false) | None => {
                    self.attempts.remove(&dev.path);
                }
            }
        }
        scheduled
    }

    fn take_due(&mut self, now: Instant, idle: bool) -> Option<vbtd::Obj> {
        if !idle {
            self.pending = None;
            return None;
        }
        let (fire_at, _) = self.pending.as_ref()?;
        if now < *fire_at {
            return None;
        }
        let (_, dev) = self.pending.take()?;
        let next_at = now + Duration::from_secs(BT_RETRY_INTERVAL_SECS);
        let entry = self.attempts.entry(dev.path.clone()).or_insert((0, next_at));
        entry.0 = entry.0.saturating_add(1);
        entry.1 = next_at;
        Some(dev)
    }

    /// Re-queue a ConnectSPP that was deferred because Wi-Fi AP / link-local was not ready yet,
    /// without consuming a retry attempt.
    #[allow(dead_code)] // kept for the unit tests
    fn defer(&mut self, now: Instant, dev: vbtd::Obj) {
        self.defer_for(now, dev, BT_DEFER_SECS);
    }

    fn defer_for(&mut self, now: Instant, dev: vbtd::Obj, secs: u64) {
        if let Some(entry) = self.attempts.get_mut(&dev.path) {
            if entry.0 <= 1 {
                self.attempts.remove(&dev.path);
            } else {
                entry.0 -= 1;
            }
        }
        self.pending = Some((now + Duration::from_secs(secs), dev));
    }
}

/// One iAP2 session over the SPP channel: input end of LIVI's link, and whether its input is still
/// gated (dropped) until the phone's detect marker shows up.
struct Sess {
    sid: u64,
    ch: Option<u8>,
    wr: WriteHalf<DuplexStream>,
    gated: bool,
    dropped: usize,
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() {
    LazyLock::force(&START);
    let args: Vec<String> = std::env::args().collect();
    let mode = args.get(1).map(String::as_str).unwrap_or("run");
    if mode == "wlcmd" {
        let iface = args.get(2).map(String::as_str).unwrap_or("wlan0");
        let cmd = args[3.min(args.len())..].join(" ");
        match wlcmd::run(iface, &cmd) {
            Ok((rc, reply)) => println!("wlcmd {iface} '{cmd}' -> rc={rc} reply='{reply}'"),
            Err(e) => {
                println!("wlcmd {iface} '{cmd}' -> FAILED: {e}");
                std::process::exit(1);
            }
        }
        return;
    }
    if mode == "sniff" {
        let iface = args.get(2).map(String::as_str).unwrap_or("wlan0");
        let out = args.get(3).map(String::as_str).unwrap_or("/rw_data/om/iap2-udp.pcap");
        let secs = args.get(4).and_then(|s| s.parse().ok()).unwrap_or(900);
        match sniff::run(iface, out, secs) {
            Ok((n, b)) => println!("sniff {iface}: {n} UDP datagrams, {b} bytes -> {out}"),
            Err(e) => {
                println!("sniff {iface}: FAILED: {e}");
                std::process::exit(1);
            }
        }
        return;
    }
    let path = args.get(2).map(String::as_str).unwrap_or("/rw_data/om/b/iap2bt.conf");
    log!("iap2bt {} mode={mode} conf={path} pid={} uid={} smack={:?}", env!("CARGO_PKG_VERSION"),
         std::process::id(), unsafe { libc::getuid() },
         std::fs::read_to_string("/proc/self/attr/current").ok().map(|s| s.trim().to_string()));
    let c = match conf::Conf::load(path) {
        Ok(c) => c,
        Err(e) => {
            log!("FATAL: config: {e}");
            std::process::exit(2);
        }
    };
    // the hotspot passphrase stays out of logs (they get copied to sticks and shared)
    log!("config: {}", redact(&format!("{c:?}"), &c.passphrase));
    let _ = CONF.set(c.clone());

    match mode {
        "run" => run(c).await,
        "mfi-test" => drop(open_mfi(&c)),
        "hud-demo" => {
            let mut hud = hud::Hud::new_for_car(&c.hud_tty, &c.hud_profile, &c.name);
            hud.own = c.hud_own.clone();
            for (ms, frame) in hud::demo_route() {
                tokio::time::sleep(Duration::from_millis(ms)).await;
                hud.on_frame(&frame);
                hud.tick();
            }
            tokio::time::sleep(Duration::from_secs(2)).await; // let the writer finish
            log!("hud-demo done");
        }
        "dhcpd" => {
            // the interface's own address: `ip -4 -o addr show dev <if>` -> "... inet 10.42.0.1/24 ..."
            let out = std::process::Command::new(tool("ip"))
                .args(["-4", "-o", "addr", "show", "dev", &c.wifi_iface])
                .output()
                .map(|o| String::from_utf8_lossy(&o.stdout).to_string())
                .unwrap_or_default();
            let cidr = out.split_whitespace().skip_while(|t| *t != "inet").nth(1).unwrap_or("");
            let parsed = cidr.split_once('/').and_then(|(a, p)| Some((a.parse().ok()?, p.parse().ok()?)));
            let Some((addr, prefix)) = parsed else {
                log!("FATAL: dhcpd: no IPv4 address on {}", c.wifi_iface);
                std::process::exit(2);
            };
            if let Err(e) = dhcpd::serve(&c.wifi_iface, addr, prefix) {
                log!("FATAL: dhcpd: {e}");
                std::process::exit(2);
            }
        }
        "info-test" => match receiver::fetch(&c.airplay_ports).await {
            Ok(i) => log!("receiver /info: {i:?}"),
            Err(e) => log!("receiver /info FAILED: {e}"),
        },
        "dbus-test" => {
            let Some(conn) = bus(&c).await else { return };
            let pid = vbtd::vbtd_pid();
            log!("vbtd pid {pid:?}");
            if let Some(p) = pid {
                dump_objects(&conn, &vbtd::discover(&conn, p).await).await;
            }
        }
        other => log!("unknown mode {other}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dev(path: &str) -> vbtd::Obj {
        vbtd::Obj {
            bus: "com.lge.car.vbt".to_string(),
            path: path.to_string(),
            iface: "com.lge.car.vbt.Device".to_string(),
            methods: vec!["ConnectSPP".to_string(), "getConnectedAttribute".to_string()],
        }
    }

    #[test]
    fn shim_public_key_reads_64_hex() {
        let p = std::env::temp_dir().join(format!("iap2bt-pk-{}", std::process::id()));
        std::fs::write(&p, "pk=000102030405060708090A0B0C0D0E0F101112131415161718191a1b1c1d1e1f\npi=x\n").unwrap();
        let path = p.to_str().unwrap();
        assert_eq!(super::shim_public_key(path).as_deref(), Some("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"));
        std::fs::write(&p, "pk=0102\n").unwrap();
        assert_eq!(super::shim_public_key(path), None);
        let _ = std::fs::remove_file(&p);
        assert_eq!(super::shim_public_key(path), None);
    }

    #[test]
    fn bt_reconnect_cold_boot_fires_once_without_spam() {
        let mut watch = BtReconnectWatch::new(Some(3));
        let phone = dev("/dev/iphone1");
        let t0 = Instant::now();

        // Phone initially disconnected
        assert!(watch.observe(t0, true, 0, 0, &[(&phone, Some(false))]).is_none());
        assert!(watch.pending_at().is_none());

        // Phone connects BT -> schedules ConnectSPP in 3 s
        let (fire_at, target) = watch
            .observe(t0 + Duration::from_secs(1), true, 0, 0, &[(&phone, Some(true))])
            .expect("should schedule ConnectSPP on initial BT connect");
        assert_eq!(target.path, phone.path);
        assert_eq!(fire_at, t0 + Duration::from_secs(4));

        // Not due before 3 s elapses; polling again while pending does not reschedule
        assert!(watch.take_due(t0 + Duration::from_secs(3), true).is_none());
        assert!(watch.observe(t0 + Duration::from_secs(2), true, 0, 0, &[(&phone, Some(true))]).is_none());

        // Fires once at t = 4 s
        let fired = watch.take_due(t0 + Duration::from_secs(4), true).expect("should fire at deadline");
        assert_eq!(fired.path, phone.path);
        assert!(watch.pending_at().is_none());

        // Phone stays BT-connected without starting CarPlay -> must NOT spam ConnectSPP
        for dt in 5..15 {
            assert!(watch.observe(t0 + Duration::from_secs(dt), true, 0, 0, &[(&phone, Some(true))]).is_none());
            assert!(watch.pending_at().is_none());
        }
    }

    #[test]
    fn bt_reconnect_walk_away_and_return_fires_again() {
        let mut watch = BtReconnectWatch::new(None);
        let phone = dev("/dev/iphone1");
        let t0 = Instant::now();

        // Manual `on` mode (`connect_after_bt = None`) stays opt-in before any session occurs
        assert!(!watch.is_enabled(0, 0));
        assert!(watch.observe(t0, true, 0, 0, &[(&phone, Some(true))]).is_none());

        // First wireless CarPlay session starts (`sid = 1`, `tun_n = 1`) -> clears seen_connected
        watch.on_tunnel_start();
        assert!(watch.is_enabled(1, 1));
        assert!(watch.observe(t0 + Duration::from_secs(10), false, 1, 1, &[(&phone, Some(true))]).is_none());

        // User walks away -> tunnel ends at t = 100 s (5 s cooldown) and BT drops out of range
        let t_end = t0 + Duration::from_secs(100);
        watch.on_tunnel_end(t_end);
        assert!(watch.observe(t_end + Duration::from_secs(6), true, 1, 1, &[(&phone, Some(false))]).is_none());

        // User walks back at t = 300 s -> BT reconnects -> default 3 s delay fires ConnectSPP!
        let t_back = t0 + Duration::from_secs(300);
        let (fire_at, target) = watch
            .observe(t_back, true, 1, 1, &[(&phone, Some(true))])
            .expect("should schedule ConnectSPP on walk-back BT reconnect");
        assert_eq!(target.path, phone.path);
        assert_eq!(fire_at, t_back + Duration::from_secs(DEFAULT_BT_RECONNECT_DELAY_SECS));

        let fired = watch.take_due(fire_at, true).expect("should fire ConnectSPP");
        assert_eq!(fired.path, phone.path);

        // Phone stays BT-connected while ignoring SPP -> no spam
        assert!(watch.observe(fire_at + Duration::from_secs(2), true, 1, 1, &[(&phone, Some(true))]).is_none());

        // Phone briefly drops (attr None or false) and reconnects -> re-arms once
        assert!(watch.observe(fire_at + Duration::from_secs(10), true, 1, 1, &[(&phone, None)]).is_none());
        let (fire2, _) = watch
            .observe(fire_at + Duration::from_secs(12), true, 1, 1, &[(&phone, Some(true))])
            .expect("should re-arm after attribute None");
        assert!(watch.take_due(fire2, true).is_some());
    }

    #[test]
    fn bt_reconnect_tunnel_ends_with_bt_already_connected_respects_cooldown_and_fires_once() {
        let mut watch = BtReconnectWatch::new(Some(3));
        let phone = dev("/dev/iphone1");
        let t0 = Instant::now();

        // Boot connect saw phone before CarPlay started
        assert!(watch.observe(t0, true, 0, 0, &[(&phone, Some(true))]).is_some());
        assert!(watch.take_due(t0 + Duration::from_secs(3), true).is_some());

        // CarPlay tunnel starts -> clears seen_connected
        watch.on_tunnel_start();
        let t_end = t0 + Duration::from_secs(60);
        watch.on_tunnel_end(t_end);

        // BT is already connected when tunnel ends -> held off during 5 s cooldown
        assert!(watch.observe(t_end, true, 1, 1, &[(&phone, Some(true))]).is_none());
        assert!(watch.observe(t_end + Duration::from_secs(4), true, 1, 1, &[(&phone, Some(true))]).is_none());
        assert!(watch.pending_at().is_none());

        // After cooldown expires -> schedules once (fire_at = t_end + 5 + 3)
        let t_after_cd = t_end + Duration::from_secs(TUNNEL_END_COOLDOWN_SECS);
        let (fire_at, _) = watch
            .observe(t_after_cd, true, 1, 1, &[(&phone, Some(true))])
            .expect("should schedule once cooldown expires");
        assert_eq!(fire_at, t_after_cd + Duration::from_secs(3));
        assert!(watch.take_due(fire_at, true).is_some());

        // Remains connected afterwards -> does not spam
        assert!(watch.observe(fire_at + Duration::from_secs(5), true, 1, 1, &[(&phone, Some(true))]).is_none());
    }

    #[test]
    fn bt_reconnect_session_start_cancels_pending_connect() {
        let mut watch = BtReconnectWatch::new(Some(3));
        let phone = dev("/dev/iphone1");
        let t0 = Instant::now();

        let (fire_at, _) = watch
            .observe(t0, true, 1, 1, &[(&phone, Some(true))])
            .expect("should schedule");
        assert!(watch.pending_at().is_some());

        // Phone opened SPP itself (`0xF0`) -> session starts -> cancels pending ConnectSPP
        watch.cancel_pending();
        assert!(watch.pending_at().is_none());
        assert!(watch.take_due(fire_at, true).is_none());

        // Even if session becomes non-idle before cancel, take_due rejects non-idle
        watch.observe(t0 + Duration::from_secs(10), true, 2, 1, &[(&phone, Some(false))]);
        let (fire2, _) = watch
            .observe(t0 + Duration::from_secs(11), true, 2, 1, &[(&phone, Some(true))])
            .expect("should schedule");
        assert!(watch.take_due(fire2, false).is_none());
        assert!(watch.pending_at().is_none());
    }

    #[test]
    fn bt_reconnect_bounded_retries_and_defer_without_burning_attempts() {
        let mut watch = BtReconnectWatch::new(Some(3));
        let phone = dev("/dev/iphone1");
        let t0 = Instant::now();

        // Initial schedule at t0 + 3 s
        let (fire1, _) = watch.observe(t0, true, 0, 0, &[(&phone, Some(true))]).expect("attempt 1");
        let d1 = watch.take_due(fire1, true).expect("due 1");

        // Wi-Fi AP not ready yet -> defer by 3 s without consuming attempt #1
        watch.defer(fire1, d1);
        let fire1_deferred = fire1 + Duration::from_secs(BT_DEFER_SECS);
        assert!(watch.take_due(fire1 + Duration::from_millis(BT_DEFER_SECS * 1000 / 2), true).is_none());
        assert!(watch.take_due(fire1_deferred, true).is_some(), "attempt 1 fires after defer");

        // Before 20 s retry interval -> no spam
        assert!(watch.observe(fire1_deferred + Duration::from_secs(19), true, 0, 0, &[(&phone, Some(true))]).is_none());

        // Attempt 2 at +20 s
        let t2 = fire1_deferred + Duration::from_secs(BT_RETRY_INTERVAL_SECS);
        let (fire2, _) = watch.observe(t2, true, 0, 0, &[(&phone, Some(true))]).expect("attempt 2");
        assert!(watch.take_due(fire2, true).is_some());

        // Attempt 3 at +40 s
        let t3 = t2 + Duration::from_secs(BT_RETRY_INTERVAL_SECS);
        let (fire3, _) = watch.observe(t3, true, 0, 0, &[(&phone, Some(true))]).expect("attempt 3");
        assert!(watch.take_due(fire3, true).is_some());

        // After BT_RETRY_MAX (3) attempts -> stops for 5 minutes (until BT disconnects or tunnel starts/ends)
        let t4 = t3 + Duration::from_secs(BT_RETRY_INTERVAL_SECS + 10);
        assert!(watch.observe(t4, true, 0, 0, &[(&phone, Some(true))]).is_none());
        // ...then one more try every 5 minutes while the phone stays connected
        let t5 = t3 + Duration::from_secs(BT_RETRY_INTERVAL_SECS + 300);
        assert!(watch.observe(t5, true, 0, 0, &[(&phone, Some(true))]).is_some());
    }

    #[test]
    fn bt_reconnect_past_cap_then_disconnect_rearms_with_configured_delay() {
        let mut watch = BtReconnectWatch::new(Some(1));
        let phone = dev("/dev/iphone1");
        let mut t = Instant::now();
        for i in 0..BT_RETRY_MAX {
            let (f, _) = watch.observe(t, true, 0, 0, &[(&phone, Some(true))]).unwrap_or_else(|| panic!("attempt {}", i + 1));
            assert!(watch.take_due(f, true).is_some());
            t = f + Duration::from_secs(BT_RETRY_INTERVAL_SECS);
        }
        // capped: no attempt inside the 5-minute window
        assert!(watch.observe(t + Duration::from_secs(60), true, 0, 0, &[(&phone, Some(true))]).is_none());
        // the phone drops Bluetooth: the count resets, a reconnect schedules after the configured 1 s
        assert!(watch.observe(t + Duration::from_secs(61), true, 0, 0, &[(&phone, Some(false))]).is_none());
        let back = t + Duration::from_secs(62);
        let (f, _) = watch.observe(back, true, 0, 0, &[(&phone, Some(true))]).expect("re-armed after disconnect");
        assert_eq!(f, back + Duration::from_secs(1));
    }

    #[test]
    fn bt_reconnect_slow_retries_are_bounded() {
        // a phone that never starts CarPlay (Android, CarPlay off) must not get ConnectSPP forever
        let mut watch = BtReconnectWatch::new(Some(1));
        let phone = dev("/dev/phone");
        let mut t = Instant::now();
        let mut fired = 0;
        for _ in 0..40 {
            if let Some((f, _)) = watch.observe(t, true, 0, 0, &[(&phone, Some(true))]) {
                if watch.take_due(f, true).is_some() {
                    fired += 1;
                }
                t = f;
            }
            t += Duration::from_secs(301);
        }
        assert_eq!(fired, (BT_RETRY_MAX + BT_SLOW_RETRY_MAX) as usize);
    }

    #[test]
    fn bt_reconnect_defer_for_requeues_without_spending_an_attempt() {
        let mut watch = BtReconnectWatch::new(Some(1));
        let phone = dev("/dev/iphone1");
        let t0 = Instant::now();
        let (f, _) = watch.observe(t0, true, 0, 0, &[(&phone, Some(true))]).expect("attempt 1");
        let d = watch.take_due(f, true).expect("due");
        watch.defer_for(f, d, 5);
        assert!(watch.take_due(f + Duration::from_secs(4), true).is_none(), "not before 5 s");
        assert!(watch.take_due(f + Duration::from_secs(5), true).is_some(), "due after 5 s");
        // the deferral did not count: two more regular attempts are still allowed
        let t2 = f + Duration::from_secs(5 + BT_RETRY_INTERVAL_SECS);
        let (f2, _) = watch.observe(t2, true, 0, 0, &[(&phone, Some(true))]).expect("attempt 2");
        assert!(watch.take_due(f2, true).is_some());
        let t3 = f2 + Duration::from_secs(BT_RETRY_INTERVAL_SECS);
        assert!(watch.observe(t3, true, 0, 0, &[(&phone, Some(true))]).is_some(), "attempt 3");
    }

    #[test]
    fn bt_reconnect_not_idle_drops_the_pending_attempt() {
        let mut watch = BtReconnectWatch::new(Some(1));
        let phone = dev("/dev/iphone1");
        let t0 = Instant::now();
        let (f, _) = watch.observe(t0, true, 0, 0, &[(&phone, Some(true))]).expect("scheduled");
        // a session started meanwhile (loop not idle): nothing fires, and nothing fires later either
        assert!(watch.take_due(f, false).is_none());
        assert!(watch.take_due(f + Duration::from_secs(1), true).is_none());
    }

    #[test]
    fn bt_reconnect_tunnel_end_starts_a_cooldown() {
        let mut watch = BtReconnectWatch::new(Some(1));
        let phone = dev("/dev/iphone1");
        let t0 = Instant::now();
        watch.on_tunnel_end(t0);
        assert!(watch.observe(t0 + Duration::from_secs(1), true, 0, 0, &[(&phone, Some(true))]).is_none(),
                "no ConnectSPP right after CarPlay ended");
        let later = t0 + Duration::from_secs(TUNNEL_END_COOLDOWN_SECS + 1);
        assert!(watch.observe(later, true, 0, 0, &[(&phone, Some(true))]).is_some(), "allowed after the cooldown");
    }

    #[test]
    fn redact_hides_the_passphrase_everywhere() {
        let s = super::redact("Conf { ssid: \"Car\", passphrase: \"s3cret-key\", x: \"s3cret-key\" }", "s3cret-key");
        assert!(!s.contains("s3cret-key"));
        assert_eq!(s.matches("<redacted>").count(), 2);
        assert_eq!(super::redact("no secret here", ""), "no secret here");
        // a passphrase with a quote, as it appears inside {:?} output
        let k = "pa\"ss";
        let shown = format!("{:?}", k);
        assert!(!super::redact(&shown, k).contains("pa\\\"ss"));
    }

    #[test]
    fn switch_http_parser_and_mac_matching() {
        assert_eq!(
            super::parse_switch_addr("GET /switch?addr=AA%3ABB%3ACC%3ADD%3AEE%3AFF HTTP/1.1\r\nHost: 127.0.0.1\r\n"),
            Some("AA:BB:CC:DD:EE:FF".to_string())
        );
        assert_eq!(
            super::parse_switch_addr("GET /switch?addr=aa%3abb%3acc%3add%3aee%3aff HTTP/1.1\r\n"),
            Some("aa:bb:cc:dd:ee:ff".to_string())
        );
        assert_eq!(super::parse_switch_addr("GET /other?addr=AA:BB:CC:DD:EE:FF HTTP/1.1\r\n"), None);
        assert_eq!(super::parse_switch_addr("GET /switch?addr=bad! HTTP/1.1\r\n"), None);
        assert!(super::mac_eq("AA:BB:CC:DD:EE:FF", "aabbccddeeff"));
        assert!(super::mac_eq("aa-bb-cc-dd-ee-ff", "AA:BB:CC:DD:EE:FF"));
        assert!(!super::mac_eq("AA:BB:CC:DD:EE:FF", "AA:BB:CC:DD:EE:00"));
    }
}
