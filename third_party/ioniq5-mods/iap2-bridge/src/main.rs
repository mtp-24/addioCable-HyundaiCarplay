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

/// iAP2 control messages that carry the hotspot passphrase: AccessoryWiFiConfigurationInformation
/// and CarPlayStartSession.
const SECRET_MSGS: [u16; 2] = [0x5703, 0x4301];

/// The first passphrase-carrying control message in `d`, found by its session header
/// (`40 40 <len:2> <id:2>`) anywhere in the buffer (a buffer can hold several link packets).
fn secret_msg_in(d: &[u8]) -> Option<u16> {
    d.windows(6)
        .filter(|w| w[0] == 0x40 && w[1] == 0x40)
        .map(|w| u16::from_be_bytes([w[4], w[5]]))
        .find(|id| SECRET_MSGS.contains(id))
}

/// True when `hay` holds any `run`-byte piece of `secret` (all of it when shorter).
fn shares_run(hay: &[u8], secret: &[u8], run: usize) -> bool {
    if secret.is_empty() {
        return false;
    }
    let n = run.min(secret.len());
    secret.windows(n).any(|w| hay.windows(n).any(|h| h == w))
}

/// Log text for an SPP buffer: up to `max` bytes as hex - unless it is (or holds) a message that
/// carries the hotspot passphrase, or any 4-byte piece of the passphrase would show, as bytes or in
/// the text itself. Then only its length and message id.
fn frame_hex(d: &[u8], max: usize, secret: &str) -> String {
    let sb = secret.as_bytes();
    if let Some(id) = secret_msg_in(d) {
        return format!("<iAP2 0x{id:04X}: Wi-Fi credentials, payload not shown>");
    }
    if shares_run(d, sb, 4) {
        return "<payload not shown>".to_string();
    }
    let text = hex(d, max);
    if shares_run(text.as_bytes(), sb, 4) {
        return "<payload not shown>".to_string();
    }
    text
}

/// The configured hotspot passphrase (empty before the config is loaded).
fn passphrase() -> &'static str {
    CONF.get().map_or("", |c| c.passphrase.as_str())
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
        fuels: fuels(c),
        plugs: if c.ev { Plugs::parse(ev::PLUGS) } else { Plugs::default() },
        theme: None,
    }
}

/// The engine type(s) the identification reports: `fuel=` exactly when set; else Electric with
/// `ev=1` (upstream's Ioniq 5/6 default, unchanged) and with `ev=0` LIVI's own default, no engine
/// type at all - the phone then assumes nothing (no fuel-specific range fields, no EV routing),
/// where guessing Gasoline would be wrong for a diesel and the other way round.
fn fuels(c: &conf::Conf) -> Fuels {
    match c.fuel {
        Some(f) => f,
        None if c.ev => Fuels { electric: true, ..Default::default() },
        None => Fuels::default(),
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

/// Which car-side connect path got ConnectSPP Ok(0).
enum CarConnect {
    Early,
    Tick,
}

/// What a background ConnectSPP task asks of the select loop, which owns the FIFO record queue.
enum SppCtl {
    /// a stale SerialPort is about to be closed: its records are stale from now on (not fed to a
    /// gated or new session)
    Teardown,
    /// the old SerialPort under `prefix` is gone: purge what it left queued and clear the channel
    /// before ConnectSPP. `ack` answers true when a new connection's 0xF0 open marker was seen
    /// meanwhile (it is kept, never purged).
    Purge { prefix: String, ack: tokio::sync::oneshot::Sender<bool> },
}

/// After ConnectSPP answers Ok(0) the link still takes 0.5-4.5 s to open (the tap's 0xF0): no other
/// car-side ConnectSPP in that window.
const SPP_SETTLE: Duration = Duration::from_secs(6);
/// No ConnectSPP sequence (walks, teardown, connect, retry) holds the in-flight lock longer.
const SPP_SEQ_MAX: Duration = Duration::from_secs(20);

/// Shared by all ConnectSPP tasks: one sequence at a time, and a settling window after a
/// successful ConnectSPP until the new link opens.
struct SppGate {
    inflight: Arc<tokio::sync::Mutex<()>>,
    settle_until: std::sync::Mutex<Option<Instant>>,
}

impl SppGate {
    fn new() -> Self {
        Self { inflight: Arc::new(tokio::sync::Mutex::new(())), settle_until: std::sync::Mutex::new(None) }
    }

    fn settling(&self, now: Instant) -> bool {
        self.settle_until.lock().is_ok_and(|g| g.is_some_and(|t| now < t))
    }

    /// ConnectSPP answered Ok(0): the link is on its way.
    fn mark_connected(&self, now: Instant) {
        if let Ok(mut g) = self.settle_until.lock() {
            *g = Some(now + SPP_SETTLE);
        }
    }

    /// The tap reported the new channel (0xF0): settled.
    fn clear_settling(&self) {
        if let Ok(mut g) = self.settle_until.lock() {
            *g = None;
        }
    }

    /// Car-side attempts (`car`) skip while another sequence runs or a link is settling; the UI
    /// switch waits for the lock and ignores the settling window.
    async fn acquire(&self, car: bool, what: &str) -> Option<tokio::sync::OwnedMutexGuard<()>> {
        if !car {
            return Some(self.inflight.clone().lock_owned().await);
        }
        if self.settling(Instant::now()) {
            log!("{what}: skipped - the last ConnectSPP's link is still opening");
            return None;
        }
        match self.inflight.clone().try_lock_owned() {
            Ok(g) => Some(g),
            Err(_) => {
                log!("{what}: skipped - another ConnectSPP is in flight");
                None
            }
        }
    }
}

/// What a car-side ConnectSPP task needs: the bus, the phone UUID, the loop's control channel, the
/// gate shared by all ConnectSPP tasks, and (car-side retries only) the loop's busy flag:
/// set = a session carries data or CarPlay runs.
#[derive(Clone)]
struct SppCtx {
    conn: Connection,
    uuid: String,
    ctl: mpsc::Sender<SppCtl>,
    busy: Option<Arc<std::sync::atomic::AtomicBool>>,
    gate: Arc<SppGate>,
}

impl SppCtx {
    fn busy(&self) -> bool {
        self.busy.as_ref().is_some_and(|b| b.load(std::sync::atomic::Ordering::Relaxed))
    }

    async fn acquire(&self, what: &str) -> Option<tokio::sync::OwnedMutexGuard<()>> {
        self.gate.acquire(self.busy.is_some(), what).await
    }

    /// ConnectSPP, noting an Ok(0) for the settling window.
    async fn connect_call(&self, dev: &vbtd::Obj) -> Result<i32, String> {
        let r = vbtd::call_i32(&self.conn, dev, "ConnectSPP", &(self.uuid.as_str(), "iAP2")).await;
        if r == Ok(0) {
            self.gate.mark_connected(Instant::now());
        }
        r
    }
}

async fn disconnect_spp_on(conn: &Connection, dev: &vbtd::Obj, uuid: &str) {
    if dev.has("DisconnectSPP") {
        let r = vbtd::call_i32(conn, dev, "DisconnectSPP", &(uuid,)).await;
        log!("DisconnectSPP({uuid}) on {}: {r:?}", dev.path);
    }
}

/// Waits (up to `max_wait`) until a complete walk shows no SerialPort under `dev_path`. An
/// incomplete walk tells nothing: it is not taken as "closed".
async fn wait_spp_closed(conn: &Connection, dev_path: &str, max_wait: Duration) {
    let prefix = format!("{dev_path}/");
    let deadline = Instant::now() + max_wait;
    tokio::time::sleep(Duration::from_millis(350)).await;
    while Instant::now() < deadline {
        if serial_ports_checked(conn).await.is_some_and(|ports| !ports.iter().any(|p| p.starts_with(&prefix))) {
            return;
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
    }
    log!("SerialPort under {dev_path} not seen gone within {} ms - going on", max_wait.as_millis());
}

/// DisconnectSPP, wait for the SerialPort to go, then have the loop purge the stale FIFO records
/// (it owns the queue). True = go on with ConnectSPP.
async fn spp_teardown(ctx: &SppCtx, dev: &vbtd::Obj) -> bool {
    let prefix = format!("{}/", dev.path);
    let _ = ctx.ctl.send(SppCtl::Teardown).await;
    disconnect_spp_on(&ctx.conn, dev, &ctx.uuid).await;
    wait_spp_closed(&ctx.conn, &dev.path, Duration::from_millis(2000)).await;
    let (ack, ack_rx) = tokio::sync::oneshot::channel();
    if ctx.ctl.send(SppCtl::Purge { prefix, ack }).await.is_err() {
        return false;
    }
    let saw_open = match tokio::time::timeout(Duration::from_secs(2), ack_rx).await {
        Ok(Ok(v)) => v,
        _ => return false, // the loop is gone or stuck
    };
    if saw_open && ctx.busy.is_some() {
        log!("ConnectSPP skipped: the phone opened a connection itself meanwhile");
        return false;
    }
    true
}

/// ConnectSPP with teardown of a stale/zombie RFCOMM SerialPort under `dev` first (`stale`: known
/// from the caller's walk; None = look it up), and one DisconnectSPP + retry on `Ok(6)` (already
/// connected). Runs in a background task, never in the select loop.
async fn connect_spp_clean(ctx: &SppCtx, dev: &vbtd::Obj, stale: Option<bool>) -> Option<Result<i32, String>> {
    let _guard = ctx.acquire("ConnectSPP").await?;
    match tokio::time::timeout(SPP_SEQ_MAX, connect_spp_locked(ctx, dev, stale)).await {
        Ok(r) => r,
        Err(_) => {
            log!("ConnectSPP on {}: gave up after {} s", dev.path, SPP_SEQ_MAX.as_secs());
            None
        }
    }
}

/// [`connect_spp_clean`] for a caller that holds the in-flight guard.
async fn connect_spp_locked(ctx: &SppCtx, dev: &vbtd::Obj, stale: Option<bool>) -> Option<Result<i32, String>> {
    if ctx.busy() {
        log!("ConnectSPP skipped: a session started meanwhile");
        return None;
    }
    let prefix = format!("{}/", dev.path);
    let stale = match stale {
        Some(s) => s,
        // an incomplete walk: assume a stale port (a needless DisconnectSPP only costs a moment)
        None => serial_ports_checked(&ctx.conn).await.is_none_or(|ports| ports.iter().any(|p| p.starts_with(&prefix))),
    };
    if stale {
        log!("stale SerialPort under {} - disconnecting before ConnectSPP", dev.path);
        if !spp_teardown(ctx, dev).await {
            return None;
        }
        if ctx.busy() {
            log!("ConnectSPP skipped: a session started meanwhile");
            return None;
        }
    }
    let uuid = ctx.uuid.as_str();
    let r = ctx.connect_call(dev).await;
    if matches!(r, Ok(6)) {
        if ctx.busy() {
            // "already connected" because the phone just connected itself: keep that connection
            log!("ConnectSPP({uuid}) on {} returned Ok(6) and the phone connected itself meanwhile - leaving it", dev.path);
            return None;
        }
        log!("ConnectSPP({uuid}) on {} returned Ok(6) (already connected) - forcing DisconnectSPP + retry", dev.path);
        if !spp_teardown(ctx, dev).await || ctx.busy() {
            return None;
        }
        let r2 = ctx.connect_call(dev).await;
        log!("ConnectSPP({uuid}) retry on {}: {r2:?}", dev.path);
        return Some(r2);
    }
    log!("ConnectSPP({uuid}) on {}: {r:?}", dev.path);
    Some(r)
}

/// Car-side iAP2 connection: ConnectSPP(phone UUID) on every vbtd Device object (one tree walk
/// gives both the devices and their SerialPorts), under one hold of the in-flight guard.
async fn connect_phone(ctx: &SppCtx) -> bool {
    let Some(_guard) = ctx.acquire("car-side ConnectSPP").await else { return false };
    let Some(pid) = vbtd::vbtd_pid() else { return false };
    let Ok((objs, complete)) = tokio::time::timeout(SPP_SEQ_MAX, vbtd::walk(&ctx.conn, pid)).await else {
        log!("car-side ConnectSPP: device lookup gave up after {} s", SPP_SEQ_MAX.as_secs());
        return false;
    };
    let ports: Vec<&str> = objs.iter().filter(|o| o.has("SendData")).map(|o| o.path.as_str()).collect();
    let mut linked = false;
    for d in objs.iter().filter(|o| o.has("ConnectSPP")) {
        if ctx.busy() {
            log!("ConnectSPP skipped: a session started meanwhile");
            break;
        }
        let prefix = format!("{}/", d.path);
        // a port missing from an incomplete walk is unknown, not absent: look again
        let stale = ports.iter().any(|p| p.starts_with(&prefix)).then_some(true).or(complete.then_some(false));
        // the time cap is per device, so one zombie port cannot starve the phones after it
        match tokio::time::timeout(SPP_SEQ_MAX, connect_spp_locked(ctx, d, stale)).await {
            Ok(Some(Ok(0))) => linked = true,
            Ok(_) => {}
            Err(_) => log!("ConnectSPP on {}: gave up after {} s", d.path, SPP_SEQ_MAX.as_secs()),
        }
    }
    linked
}

/// The select loop's FIFO record queue, with room to put back one record (a 0xF0 open marker met
/// while purging stale records, so it is never lost).
struct RecQueue {
    front: Option<fifo::Rec>,
    rx: mpsc::UnboundedReceiver<fifo::Rec>,
}

impl RecQueue {
    /// Cancel-safe: a put-back record is returned on the first poll.
    async fn recv(&mut self) -> Option<fifo::Rec> {
        if let Some(r) = self.front.take() {
            return Some(r);
        }
        self.rx.recv().await
    }
}

/// Drop records a closed RFCOMM channel left in the queue, clear the active UIPC channel and forget
/// the device's SerialPorts (so the reused path counts as new), before a new ConnectSPP. Stops at a
/// 0xF0 open marker and keeps it, and everything after it, queued. Returns (dropped, saw_open).
fn purge_stale_rx(
    q: &mut RecQueue,
    chan_tx: &watch::Sender<Option<u16>>,
    known_ports: &mut Vec<String>,
    dev_prefix: &str,
) -> (usize, bool) {
    let mut dropped = 0usize;
    let mut saw_open = false;
    if let Some(r) = q.front.take() {
        if r.event == 0xF0 {
            q.front = Some(r);
            saw_open = true;
        } else {
            dropped += 1;
        }
    }
    while !saw_open {
        match q.rx.try_recv() {
            Ok(r) if r.event == 0xF0 => {
                q.front = Some(r);
                saw_open = true;
            }
            Ok(_) => dropped += 1,
            Err(_) => break,
        }
    }
    let _ = chan_tx.send(None);
    known_ports.retain(|p| !p.starts_with(dev_prefix));
    (dropped, saw_open)
}

/// SerialPort paths from a complete walk; None when the walk was incomplete (a partial picture).
async fn serial_ports_checked(conn: &Connection) -> Option<Vec<String>> {
    let pid = vbtd::vbtd_pid()?;
    let (objs, complete) = vbtd::walk(conn, pid).await;
    complete.then(|| objs.into_iter().filter(|o| o.has("SendData")).map(|o| o.path).collect())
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
        log!("TX len={n} {}", frame_hex(&data, 48, passphrase()));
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

/// `iface`'s MAC as `AA:BB:CC:DD:EE:FF` (the deviceID libcpaac.so puts into the receiver's /info).
fn iface_mac_colon(iface: &str) -> Option<String> {
    let raw = std::fs::read_to_string(format!("/sys/class/net/{iface}/address")).ok()?;
    let mac = raw.trim().to_ascii_uppercase();
    let valid = mac.len() == 17
        && mac.split(':').count() == 6
        && mac.split(':').all(|b| b.len() == 2 && b.bytes().all(|c| c.is_ascii_hexdigit()))
        && mac != "00:00:00:00:00:00";
    valid.then_some(mac)
}

/// True once AppProjection has loaded `libcpaac.so` (written `cpaac.pk`) AND listens on its AirPlay
/// RTSP port (:7000), so CarPlayStartSession carries a valid key and the iPhone does not hit
/// `Connection refused` while AppManager (re)starts AppProjection (e.g. for the reversing camera).
/// Loopback connects only, 150 ms cap each.
async fn receiver_ready(ports: &[u32], shim_pk: &str) -> bool {
    if shim_public_key(shim_pk).is_none() {
        return false;
    }
    let check_ports: &[u32] = if ports.is_empty() { &[7000] } else { ports };
    for &p in check_ports {
        let Ok(port) = u16::try_from(p) else { continue };
        if matches!(
            tokio::time::timeout(Duration::from_millis(150), tokio::net::TcpStream::connect(("127.0.0.1", port))).await,
            Ok(Ok(_))
        ) {
            return true;
        }
    }
    false
}

/// Wi-Fi AP on air (wpa_cli/iw on a blocking thread, bounded) + IPv6 link-local on the interface.
/// The link-local check (a file read) comes first: without it no wpa_cli is forked.
async fn wifi_ready(iface: &str) -> bool {
    if !iface_has_ll6(iface) {
        return false;
    }
    // a hung control socket must not pile up probes: one at a time, the rest count as not ready
    static PROBING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    let on_air = if PROBING.swap(true, std::sync::atomic::Ordering::AcqRel) {
        false
    } else {
        // runs in the probe task, not the loop: room for a slow wpa_cli; PROBING keeps a hung one
        // from piling up probes
        let r = tokio::time::timeout(Duration::from_secs(3), tokio::task::spawn_blocking(|| {
            let r = ap_on_air().is_some();
            PROBING.store(false, std::sync::atomic::Ordering::Release);
            r
        })).await;
        matches!(r, Ok(Ok(true)))
    };
    on_air
}

/// The last readiness probe: (Wi-Fi AP + link-local, AirPlay receiver key + :7000), and when.
type Readiness = (bool, bool, Instant);

/// A probe result older than this counts as not ready.
const READY_MAX_AGE: Duration = Duration::from_secs(10);

/// True when a cached readiness result is fresh and says both parts are ready.
fn ready_now(r: &Readiness, now: Instant) -> (bool, bool) {
    let fresh = now.saturating_duration_since(r.2) < READY_MAX_AGE;
    let wifi = fresh && r.0;
    (wifi, wifi && r.1)
}

/// Probes readiness for car-side ConnectSPP off the select loop, while `wanted` is set: every
/// second, every 5 s after 30 s of not ready. The loop reads only the cached result.
fn spawn_ready_probe(iface: String, ports: Vec<u32>, shim: String, wanted: Arc<std::sync::atomic::AtomicBool>)
    -> watch::Receiver<Readiness> {
    let (tx, rx) = watch::channel::<Readiness>((false, false, Instant::now()));
    tokio::spawn(async move {
        let mut not_ready_since: Option<Instant> = None;
        let mut was_wanted = false;
        loop {
            if !wanted.load(std::sync::atomic::Ordering::Relaxed) {
                if was_wanted {
                    // mostly keeps an earlier attempt's result from counting for the next one: this
                    // runs up to 250 ms after `wanted` drops, so an attempt wanted again sooner can
                    // still read the previous result (at most READY_MAX_AGE old)
                    let _ = tx.send((false, false, Instant::now()));
                    was_wanted = false;
                }
                not_ready_since = None;
                tokio::time::sleep(Duration::from_millis(250)).await;
                continue;
            }
            was_wanted = true;
            let wifi = wifi_ready(&iface).await;
            // receiver_ready reads cpaac.pk before it tries the loopback port
            let rx_ok = wifi && receiver_ready(&ports, &shim).await;
            let now = Instant::now();
            if tx.send((wifi, rx_ok, now)).is_err() {
                return;
            }
            let secs = if wifi && rx_ok {
                not_ready_since = None;
                1
            } else if now.duration_since(*not_ready_since.get_or_insert(now)) > Duration::from_secs(30) {
                5
            } else {
                1
            };
            tokio::time::sleep(Duration::from_secs(secs)).await;
        }
    });
    rx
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

/// The CarPlay framework shim is bind-mounted, so libcpaac.so will write `cpaac.pk` once
/// AppProjection is up.
fn fw_shim_mounted() -> bool {
    std::fs::read_to_string("/proc/mounts")
        .map(|m| m.contains(" /app/lib/libCarPlayAppFramework.so "))
        .unwrap_or(false)
}

async fn fill_receiver(cp: &mut CpConfig, ports: &[u32], iface: &str, shim: &str, last: &mut String) -> bool {
    if cp.public_key.is_empty() {
        if let Some(pk) = shim_public_key(shim) {
            log!("receiver public key from libcpaac.so ({shim}): {}...", &pk[..16]);
            cp.public_key = pk;
        }
    }
    if cp.device_id.is_none() {
        cp.device_id = iface_mac_colon(iface);
    }
    // fast path: the shim's key plus the interface MAC (the deviceID libcpaac.so puts into /info)
    // are all CarPlayStartSession needs - no mDNS timeouts, no libAirPlay idle `455`
    if !cp.public_key.is_empty() && cp.device_id.is_some() {
        let summary = format!("receiver identity ready from shim + {iface}: port={} device_id={:?} pk={}...",
                              cp.airplay_port, cp.device_id, &cp.public_key[..16.min(cp.public_key.len())]);
        if summary != *last {
            log!("{summary}");
            *last = summary;
        }
        state("receiver_info_ok");
        return true;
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
    log!("identity: name={:?} bt_mac={} (from {}) ssid={:?} engines={:?}{}", id.name, hex(&id.bt_mac, 6),
         c.bt_mac_source, id.ssid, id.fuels.engine_types(),
         match (c.fuel.is_some(), c.fuel_ignored.is_empty()) {
             (_, true) => String::new(),
             (true, false) => format!(" (fuel={:?}: {:?} not understood - ignored)", c.fuel_raw, c.fuel_ignored),
             (false, false) => format!(" (fuel={:?} not understood - ignored, default used)", c.fuel_raw),
         });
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
        log!("ev: EV routing off ({})", if c.fuel.is_some_and(|f| !f.electric) { "fuel has no Electric" } else { "ev=0" });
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
    // set by the loop while no BT session, tunnel or CarPlay is active (for the object dump)
    let dump_quiet = Arc::new(std::sync::atomic::AtomicBool::new(false));
    // the object dump and the receiver lookup (~1.5 s) come after ListenSPP: the phone may be
    // connecting already (start at boot)
    {
        // diagnostic only, with up to 18 attribute calls: not on the way to the first session (round 5).
        // A full walk (no pruning) so the listing is complete - once, and only while no BT session
        // and no CarPlay runs (checked every 5 s; given up after 5 minutes).
        let (cn, quiet) = (conn.clone(), dump_quiet.clone());
        tokio::spawn(async move {
            let deadline = Instant::now() + Duration::from_secs(300);
            loop {
                tokio::time::sleep(Duration::from_secs(5)).await;
                if quiet.load(std::sync::atomic::Ordering::Relaxed) {
                    break;
                }
                if Instant::now() > deadline {
                    log!("object dump skipped: never idle within 5 minutes");
                    return;
                }
            }
            if let Some(p) = vbtd::vbtd_pid() {
                dump_objects(&cn, &vbtd::discover_full(&cn, p).await).await;
            }
        });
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

    let (rec_tx, rec_rx) = mpsc::unbounded_channel();
    if let Err(e) = fifo::spawn(&c.fifo, rec_tx) {
        log!("FATAL: open {}: {e}", c.fifo);
        state("fifo_fail");
        return;
    }
    let mut recq = RecQueue { front: None, rx: rec_rx };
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
    // background ConnectSPP tasks (stale-SerialPort teardown) ask the loop to purge the FIFO queue
    let (sppctl_tx, mut sppctl_rx) = mpsc::channel::<SppCtl>(8);
    let car_spp = SppCtx {
        conn: conn.clone(),
        uuid: c.phone_uuid.clone(),
        ctl: sppctl_tx.clone(),
        busy: Some(conn_busy.clone()),
        gate: Arc::new(SppGate::new()),
    };
    // the UI switch is the driver's explicit choice: it does not yield to a busy loop
    let ui_spp = SppCtx { busy: None, ..car_spp.clone() };
    // set while a stale SerialPort is being torn down: its records are dropped, not fed to a session
    let mut teardown_until: Option<tokio::time::Instant> = None;
    let mut open_since_teardown = false;
    let mut teardown_dropped = 0usize;
    // readiness for car-side ConnectSPP (Wi-Fi AP + link-local, receiver key + :7000), probed off-loop
    let ready_wanted = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let ready_rx = spawn_ready_probe(c.wifi_iface.clone(), c.airplay_ports.clone(), c.shim_identity.clone(),
                                     ready_wanted.clone());
    let mut early_defer_since: Option<Instant> = None;
    // early / periodic car-side connects that linked report back for the reconnect hold-off
    let (holdoff_tx, mut holdoff_rx) = mpsc::channel::<CarConnect>(4);
    // the UI switch's device lookup runs off-loop; the match comes back here
    let (switch_dev_tx, mut switch_dev_rx) = mpsc::channel::<(vbtd::Obj, bool)>(2);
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
    // CarPlayStartSession sent and no CarPlay for this long: close the session for a retry (upstream's
    // 60 s post-start limit; the phone normally joins the hotspot within seconds)
    const POST_START_STALL: Duration = Duration::from_secs(60);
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
        let (shim_path, wifi_if, ev_on) = (c.shim_identity.clone(), c.wifi_iface.clone(), c.ev);
        let will_wait = cp.public_key.is_empty() && fw_shim_mounted() && START.elapsed() < Duration::from_secs(35);
        let pk_wait = Arc::new(std::sync::atomic::AtomicBool::new(will_wait));
        let pk_wait2 = pk_wait.clone();
        tokio::spawn(async move {
            // a phone that connects at cold boot can beat AppProjection to writing cpaac.pk: wait a
            // little (the link layer's SYN/ACK goes on meanwhile) so CarPlayStartSession never goes
            // out with pk_len=0
            if will_wait {
                // at most 10 s, under the 12 s watchdog (which also stays unarmed meanwhile)
                for _ in 0..40 {
                    tokio::time::sleep(Duration::from_millis(250)).await;
                    if let Some(pk) = shim_public_key(&shim_path) {
                        log!("receiver public key arrived during early session #{sid}: {}...", &pk[..16]);
                        cp.public_key = pk;
                        break;
                    }
                }
            }
            pk_wait2.store(false, std::sync::atomic::Ordering::Relaxed);
            if cp.device_id.is_none() {
                cp.device_id = iface_mac_colon(&wifi_if);
            }
            if ev_on {
                run_accessory(ev::EvChannel(channel), auth, id, cp, pev_tx, vfeed).await;
            } else {
                run_accessory(channel, auth, id, cp, pev_tx, vfeed).await;
            }
        });
        Sess { sid, ch: None, wr, gated, dropped: 0, start_sent_at: None, pk_wait }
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
    hud_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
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
        dump_quiet.store(session.is_none() && tun.is_none() && !cp_active, std::sync::atomic::Ordering::Relaxed);
        let early_soon = early.first().is_some_and(|t| t.saturating_duration_since(tokio::time::Instant::now()) < Duration::from_secs(3));
        ready_wanted.store(bt_due.is_some() || (early_soon && sid == 0), std::sync::atomic::Ordering::Relaxed);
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
        if session.as_ref().is_some_and(|s| s.pk_wait.load(std::sync::atomic::Ordering::Relaxed)) {
            // the accessory side has not started yet: the watchdog counts from when it does
            wd_last_rx = tokio::time::Instant::now();
        }
        let pk_waiting = session.as_ref().is_some_and(|s| s.pk_wait.load(std::sync::atomic::Ordering::Relaxed));
        let wd_armed = !pk_waiting && !wd_identified && !cp_active && tun.is_none() && session.as_ref().is_some_and(|s| !s.gated);
        let reap_armed = wd_identified && !cp_active && tun.is_none() && session.as_ref().is_some_and(|s| !s.gated);
        // CarPlayStartSession went out but no CarPlay came: the Wi-Fi handover failed
        let post_start_deadline = if cp_active || tun.is_some() {
            None
        } else {
            session.as_ref().and_then(|s| s.start_sent_at).map(|t| tokio::time::Instant::from_std(t + POST_START_STALL))
        };
        if bt_due.is_none() {
            defer_logged = false;
            defer_since = None;
        }
        tokio::select! {
            biased;
            Some(rec) = recq.recv() => {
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
                            // a new connection ends any stale-port teardown (its data is live) and
                            // the settling window of a car-side ConnectSPP
                            teardown_until = None;
                            car_spp.gate.clear_settling();
                            open_since_teardown = true;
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
                if teardown_until.is_some_and(|t| tokio::time::Instant::now() < t) && session.as_ref().is_none_or(|s| s.gated) {
                    // from the SerialPort being torn down: must not start or feed a (resync) session
                    teardown_dropped += rec.data.len();
                    continue;
                }
                log!("RX ch={} ls=0x{:04x} ev={} len={} {}", rec.channel, rec.layer_specific,
                     rec.event, rec.data.len(), frame_hex(&rec.data, 48, passphrase()));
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
            Some(ctl) = sppctl_rx.recv() => match ctl {
                SppCtl::Teardown => {
                    // DisconnectSPP + up to 2 s waiting for the port to go + walks: 10 s covers it; a
                    // Purge or a 0xF0 ends it sooner
                    teardown_until = Some(tokio::time::Instant::now() + Duration::from_secs(10));
                    open_since_teardown = false;
                    teardown_dropped = 0;
                }
                SppCtl::Purge { prefix, ack } => {
                    teardown_until = None;
                    // runs after the old SerialPort is gone and before ConnectSPP. A 0xF0 met in the
                    // queue stays queued; one already served means the new connection is live and
                    // nothing of it may be cleared.
                    // so does a live (ungated) session: its records are current
                    let live = session.as_ref().is_some_and(|s| !s.gated);
                    let saw_open = open_since_teardown || live || {
                        let (n, saw) = purge_stale_rx(&mut recq, &chan_tx, &mut known_ports, &prefix);
                        if n > 0 || teardown_dropped > 0 {
                            log!("purged {n} stale SPP FIFO record(s) (+{teardown_dropped} bytes during teardown) before ConnectSPP");
                        }
                        saw
                    };
                    teardown_dropped = 0;
                    let _ = ack.send(saw_open);
                }
            },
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
            _ = tokio::time::sleep_until(post_start_deadline.unwrap_or_else(tokio::time::Instant::now)), if post_start_deadline.is_some() => {
                if let Some(mut old) = session.take() {
                    log!("session #{} sent CarPlayStartSession {} s ago and no CarPlay started - closing it for a retry",
                         old.sid, POST_START_STALL.as_secs());
                    state("session_stalled");
                    let _ = old.wr.shutdown().await;
                    resyncs = 0;
                    dropped_idle = 0;
                    bt_watch.on_bringup_failed(Instant::now());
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
                if matches!(ev, BringupEvent::CarPlayStartSent { .. }) {
                    if let Some(s) = session.as_mut() {
                        s.start_sent_at.get_or_insert_with(Instant::now);
                    }
                }
                if let Some(s) = event_stage(&ev) {
                    state(s);
                }
            }
            Some(g) = end_rx.recv() => {
                if session.as_ref().is_none_or(|s| s.sid != g) {
                    continue; // an older session, already replaced
                }
                let prev = session.take();
                let dropped = prev.as_ref().map_or(0, |s| s.dropped);
                let start_sent = prev.as_ref().is_some_and(|s| s.start_sent_at.is_some());
                log!("iAP2 session #{g} ended{}", if dropped > 0 { format!(" ({dropped} bytes dropped while gated)") } else { String::new() });
                // No DisconnectSPP here (it raced the phone's packets): a stale SerialPort is torn down
                // right before the next ConnectSPP (connect_spp_clean).
                if !cp_active && tun.is_none() && start_sent {
                    // CarPlayStartSession went out over BT: give the iPhone time to join Wi-Fi before
                    // car-side ConnectSPP comes back as the fallback
                    log!("CarPlayStartSession was sent - waiting up to {HANDOVER_WAIT_SECS} s for the Wi-Fi tunnel");
                    bt_watch.on_cooldown(Instant::now(), HANDOVER_WAIT_SECS);
                    log!("ready for a new connection");
                    continue;
                }
                if !cp_active && tun.is_none() {
                    // the bring-up failed before CarPlayStartSession: retry after the short cooldown
                    dropped_idle = 0;
                    bt_watch.on_bringup_failed(Instant::now());
                }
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
                    np.reset();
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
                    let ev_on = c.ev;
                    tokio::spawn(async move {
                        if ev_on {
                            run_accessory(ev::EvChannel(channel), auth, id, cp, tev_tx, vfeed).await;
                        } else {
                            run_accessory(channel, auth, id, cp, tev_tx, vfeed).await;
                        }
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
                // the device lookup walks vbtd's tree and asks each device its address: off-loop
                let (cn, tx) = (conn.clone(), switch_dev_tx.clone());
                tokio::spawn(async move {
                    let Some(pid) = vbtd::vbtd_pid() else {
                        log!("switch: vbtd not running");
                        return;
                    };
                    let objs = vbtd::discover(&cn, pid).await;
                    for d in objs.iter().filter(|o| o.has("ConnectSPP")) {
                        if let Some(addr) = vbtd::attr(&cn, d, "getAddressAttribute").await {
                            if mac_eq(&addr, &target_addr) {
                                let prefix = format!("{}/", d.path);
                                let stale = objs.iter().any(|o| o.has("SendData") && o.path.starts_with(&prefix));
                                let _ = tx.send((d.clone(), stale)).await;
                                return;
                            }
                        }
                    }
                    log!("switch: no paired vbtd device matched {target_addr}");
                });
            }
            Some((d, stale)) = switch_dev_rx.recv() => {
                bt_watch.cancel_pending();
                if let Some(mut old_tun) = tun.take() {
                    log!("switch: closing active/stale Wi-Fi tunnel before switching to {}", d.path);
                    let _ = old_tun.shutdown().await;
                    tun_stalled = false;
                }
                if let Some(mut old) = session.take() {
                    log!("switch: closing BT session #{} before switching to {}", old.sid, d.path);
                    let _ = old.wr.shutdown().await;
                }
                np.reset();
                resyncs = 0;
                dropped_idle = 0;
                state("ui_switch");
                let ctx = ui_spp.clone();
                tokio::spawn(async move {
                    // our session's SerialPort under that device (if any) is torn down first
                    let _ = connect_spp_clean(&ctx, &d, Some(stale)).await;
                });
            }
            Some(which) = holdoff_rx.recv() => {
                // a car-side ConnectSPP linked (Ok(0)): the Bluetooth-reconnect path holds off for
                // 15 s, as that path pushes the early timers back by 15 s
                match which {
                    // the early attempt stands in for the reconnect one: fresh count afterwards
                    CarConnect::Early => bt_watch.on_cooldown(Instant::now(), CAR_CONNECT_HOLDOFF_SECS),
                    // the periodic connect leaves the reconnect path's attempt count alone
                    CarConnect::Tick => bt_watch.hold_off(Instant::now(), CAR_CONNECT_HOLDOFF_SECS),
                }
            }
            _ = hud_tick.tick() => hud.tick(),
            _ = connect_tick.tick(), if session.is_none() && tun.is_none() && !cp_active && c.connect_out => {
                let (ctx, tx) = (car_spp.clone(), holdoff_tx.clone());
                tokio::spawn(async move {
                    if connect_phone(&ctx).await {
                        let _ = tx.send(CarConnect::Tick).await;
                    }
                });
            }
            _ = tokio::time::sleep_until(early.first().copied().unwrap_or_else(tokio::time::Instant::now)), if !early.is_empty() => {
                // only while the phone has opened nothing at all: no session, no channel
                if sid == 0 && chan_rx.borrow().is_none() {
                    // the same readiness gate as the Bluetooth-reconnect path (cached by the probe task)
                    let (_, rx_ok) = ready_now(&ready_rx.borrow(), Instant::now());
                    if !rx_ok {
                        // re-check every second for 30 s, then every 5 s, as the probe does
                        let since = *early_defer_since.get_or_insert_with(Instant::now);
                        let secs = if since.elapsed() > Duration::from_secs(30) { 5 } else { BT_DEFER_SECS };
                        early[0] = tokio::time::Instant::now() + Duration::from_secs(secs);
                        continue;
                    }
                    early_defer_since = None;
                    early.remove(0);
                    log!("no iAP2 connection from the phone {} s after ListenSPP - connecting from the car",
                         listened.elapsed().as_secs());
                    state("connect_early");
                    let ctx = car_spp.clone();
                    let tx = holdoff_tx.clone();
                    tokio::spawn(async move {
                        if connect_phone(&ctx).await {
                            let _ = tx.send(CarConnect::Early).await;
                        }
                    });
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
                        // the probe task's cached answer: no wpa_cli or connect in the loop
                        let (wifi_ok, rx_ok) = ready_now(&ready_rx.borrow(), now);
                        if !rx_ok {
                            if !defer_logged {
                                log!("ConnectSPP deferred: waiting for Wi-Fi AP + link-local on {} ({wifi_ok}) and the AirPlay receiver (cpaac.pk + listening) ({rx_ok})",
                                     c.wifi_iface);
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
                            let ctx = car_spp.clone();
                            // the stale-port check uses the scan's latest picture (no extra tree walk);
                            // a port it missed still shows as Ok(6) and is torn down then
                            let prefix = format!("{}/", d.path);
                            let stale = known_ports.iter().any(|p| p.starts_with(&prefix));
                            tokio::spawn(async move {
                                let _ = connect_spp_clean(&ctx, &d, Some(stale)).await;
                            });
                            // the fixed timers stay as the backstop, but none sooner than 15 s from now
                            let min = tokio::time::Instant::now() + Duration::from_secs(CAR_CONNECT_HOLDOFF_SECS);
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
/// after CarPlayStartSession went out over BT: how long the iPhone gets to join Wi-Fi
const HANDOVER_WAIT_SECS: u64 = 15;
/// after one car-side ConnectSPP path fires, how long the other paths hold off
const CAR_CONNECT_HOLDOFF_SECS: u64 = 15;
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
        self.on_cooldown(now, TUNNEL_END_COOLDOWN_SECS);
    }

    /// No car-side ConnectSPP for `secs`, then a fresh count of attempts.
    fn on_cooldown(&mut self, now: Instant, secs: u64) {
        self.pending = None;
        self.attempts.clear();
        self.cooldown_until = Some(now + Duration::from_secs(secs));
    }

    /// No car-side ConnectSPP for `secs` (a longer cooldown already set stays); unlike
    /// [`Self::on_cooldown`] the attempt counts stay.
    fn hold_off(&mut self, now: Instant, secs: u64) {
        self.pending = None;
        let until = now + Duration::from_secs(secs);
        if self.cooldown_until.is_none_or(|t| t < until) {
            self.cooldown_until = Some(until);
        }
    }

    /// An SPP bring-up failed or stalled before CarPlay. The per-device attempt count stays (the
    /// retries remain bounded, so a phone that never starts CarPlay does not loop), but the next
    /// attempt may come right after the short cooldown instead of the full retry interval.
    fn on_bringup_failed(&mut self, now: Instant) {
        self.pending = None;
        let retry_at = now + Duration::from_secs(TUNNEL_END_COOLDOWN_SECS);
        for (_, next_at) in self.attempts.values_mut() {
            if *next_at > retry_at {
                *next_at = retry_at;
            }
        }
        self.cooldown_until = Some(retry_at);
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
    /// when this session sent CarPlayStartSession (the phone should move to Wi-Fi next)
    start_sent_at: Option<Instant>,
    /// set while the session waits for the receiver key before starting the accessory side
    pk_wait: Arc<std::sync::atomic::AtomicBool>,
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
                dump_objects(&conn, &vbtd::discover_full(&conn, p).await).await;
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
    fn the_identity_reports_the_configured_engine() {
        use iap2_csm::messages::identification::EngineType;
        use livi_helper_stack::vehicle::Plugs;
        let load = |extra: &str| {
            let path = std::env::temp_dir().join(format!("iap2bt-fuel-{}-{}", std::process::id(), extra.len()));
            std::fs::write(&path, format!("ssid=x\npassphrase=s3cret-key\nbt_mac=02:00:00:00:00:01\n{extra}")).unwrap();
            let c = super::conf::Conf::load(path.to_str().unwrap()).unwrap();
            let _ = std::fs::remove_file(&path);
            c
        };
        // upstream's Ioniq default: electric with the EV plugs
        let c = load("");
        let id = super::identity(&c);
        assert_eq!(id.fuels.engine_types(), [EngineType::Electric]);
        assert_ne!(id.plugs, Plugs::default());
        // ev=0 without a fuel: no engine type claimed, no plugs
        let c = load("ev=0\n");
        let id = super::identity(&c);
        assert!(id.fuels.engine_types().is_empty());
        assert_eq!(id.plugs, Plugs::default());
        // the Sportage: diesel, and EV routing off even though ev defaults to 1
        let c = load("fuel=Diesel\n");
        let id = super::identity(&c);
        assert_eq!(id.fuels.engine_types(), [EngineType::Diesel]);
        assert!(!c.ev && id.plugs == Plugs::default());
        let c = load("fuel=Hybrid\nev=0\n");
        assert_eq!(super::identity(&c).fuels.engine_types(), [EngineType::Gas, EngineType::Electric]);
        // the config line in the log still hides the passphrase with the new fields
        let shown = super::redact(&format!("{c:?}"), &c.passphrase);
        assert!(!shown.contains("s3cret-key") && shown.contains("fuel: Some(") && shown.contains("fuel_raw: \"Hybrid\""));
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

    #[tokio::test]
    async fn receiver_ready_requires_both_pk_and_listening_port() {
        let pk_file = std::env::temp_dir().join(format!("iap2bt-pk-test-{}", std::process::id()));
        let _ = std::fs::remove_file(&pk_file);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let port = listener.local_addr().unwrap().port() as u32;

        // listener up, cpaac.pk missing -> not ready
        assert!(!super::receiver_ready(&[port], pk_file.to_str().unwrap()).await);

        // a valid 64-hex pk -> ready
        std::fs::write(&pk_file, "pk=f6ac9e3cfd1484100123456789abcdef0123456789abcdef0123456789abcdef\n").unwrap();
        assert!(super::receiver_ready(&[port], pk_file.to_str().unwrap()).await);

        // listener gone (AppProjection stopped by AppManager, e.g. for the reversing camera) -> not ready
        drop(listener);
        assert!(!super::receiver_ready(&[port], pk_file.to_str().unwrap()).await);
        let _ = std::fs::remove_file(&pk_file);
    }

    #[test]
    fn bt_bringup_failure_retries_after_cooldown_and_stays_bounded() {
        let mut watch = BtReconnectWatch::new(Some(3));
        let phone = dev("/dev/iphone1");
        let mut t = Instant::now();

        // attempt 1 fires at t + 3 s
        let (f, _) = watch.observe(t, true, 0, 0, &[(&phone, Some(true))]).expect("attempt 1");
        assert!(watch.take_due(f, true).is_some());
        t = f + Duration::from_secs(10);

        // each failed bring-up: nothing inside the 5 s cooldown, then the next attempt at once
        // (instead of after the 20 s retry interval)
        for i in 2..=BT_RETRY_MAX {
            watch.on_bringup_failed(t);
            assert!(watch.observe(t + Duration::from_secs(4), true, 1, 0, &[(&phone, Some(true))]).is_none());
            let (f, _) = watch
                .observe(t + Duration::from_secs(TUNNEL_END_COOLDOWN_SECS), true, 1, 0, &[(&phone, Some(true))])
                .unwrap_or_else(|| panic!("attempt {i} after the cooldown"));
            assert!(watch.take_due(f, true).is_some());
            t = f + Duration::from_secs(8);
        }

        // past BT_RETRY_MAX: no quick retry (a phone that never starts CarPlay must not loop)
        watch.on_bringup_failed(t);
        assert!(watch.observe(t + Duration::from_secs(30), true, 1, 0, &[(&phone, Some(true))]).is_none());
    }

    #[test]
    fn bt_handover_wait_holds_off_connect_spp() {
        let mut watch = BtReconnectWatch::new(Some(1));
        let phone = dev("/dev/iphone1");
        let t0 = Instant::now();
        watch.on_cooldown(t0, HANDOVER_WAIT_SECS);
        assert!(watch.observe(t0 + Duration::from_secs(HANDOVER_WAIT_SECS - 1), true, 1, 0, &[(&phone, Some(true))]).is_none());
        assert!(watch.observe(t0 + Duration::from_secs(HANDOVER_WAIT_SECS), true, 1, 0, &[(&phone, Some(true))]).is_some());
    }

    fn rec(event: u16, data: &[u8]) -> fifo::Rec {
        fifo::Rec { event, channel: 13, offset: 0, layer_specific: 13, data: data.to_vec(), at: Instant::now() }
    }

    #[test]
    fn purge_stale_rx_drops_old_records_and_known_ports() {
        let (tx, rx) = mpsc::unbounded_channel();
        let mut q = RecQueue { front: None, rx };
        let (chan_tx, chan_rx) = watch::channel(Some(13u16));
        let mut known_ports = vec![
            "/dev_58_0F_A5_3F_11_96/serial_00000000_deca_fade_deca_deafdecacafe".to_string(),
            "/dev_AA_BB_CC_DD_EE_FF/serial_other".to_string(),
        ];
        tx.send(rec(3, &[0xff, 0x5a])).unwrap();
        tx.send(rec(5, &[])).unwrap();

        let (n, saw_open) = super::purge_stale_rx(&mut q, &chan_tx, &mut known_ports, "/dev_58_0F_A5_3F_11_96/");
        assert_eq!((n, saw_open), (2, false));
        assert!(q.front.is_none());
        assert!(q.rx.try_recv().is_err());
        assert_eq!(*chan_rx.borrow(), None);
        assert_eq!(known_ports, vec!["/dev_AA_BB_CC_DD_EE_FF/serial_other".to_string()]);
    }

    #[tokio::test]
    async fn purge_stale_rx_never_drops_an_open_marker() {
        let (tx, rx) = mpsc::unbounded_channel();
        let mut q = RecQueue { front: None, rx };
        let (chan_tx, _chan_rx) = watch::channel(Some(13u16));
        let mut known_ports = Vec::new();
        tx.send(rec(3, &[0xff, 0x5a])).unwrap();
        tx.send(rec(0xF0, &[])).unwrap();
        tx.send(rec(3, &[0xff, 0x55, 0x02, 0x00, 0xee, 0x10])).unwrap();

        let (n, saw_open) = super::purge_stale_rx(&mut q, &chan_tx, &mut known_ports, "/dev_x/");
        assert_eq!((n, saw_open), (1, true));
        // the marker comes out first, then what followed it, in order
        assert_eq!(q.recv().await.map(|r| r.event), Some(0xF0));
        assert_eq!(q.recv().await.map(|r| r.data), Some(vec![0xff, 0x55, 0x02, 0x00, 0xee, 0x10]));

        // a marker already put back survives a second purge as well
        q.front = Some(rec(0xF0, &[]));
        let (n, saw_open) = super::purge_stale_rx(&mut q, &chan_tx, &mut known_ports, "/dev_x/");
        assert_eq!((n, saw_open), (0, true));
        assert_eq!(q.recv().await.map(|r| r.event), Some(0xF0));
    }

    #[test]
    fn iface_mac_colon_rejects_missing_interface() {
        assert_eq!(super::iface_mac_colon("no-such-iface-iap2bt"), None);
    }

    /// No `run`-byte piece of `secret` in `text`, neither as ASCII nor as hex.
    fn leaks(text: &str, secret: &str, run: usize) -> bool {
        let lower = text.to_ascii_lowercase();
        secret.as_bytes().windows(run).any(|w| {
            let ascii = String::from_utf8_lossy(w).to_ascii_lowercase();
            let hexed: String = w.iter().map(|b| format!("{b:02x}")).collect();
            lower.contains(&ascii) || lower.contains(&hexed)
        })
    }

    /// A link packet (FF 5A header, 9 bytes) carrying one control message with the SSID and
    /// passphrase as parameters.
    fn iap2_frame(msg_id: u16, ssid: &str, pass: &str) -> Vec<u8> {
        let mut params = Vec::new();
        for (id, v) in [(0u16, ssid), (1u16, pass)] {
            let len = (4 + v.len() + 1) as u16;
            params.extend_from_slice(&len.to_be_bytes());
            params.extend_from_slice(&id.to_be_bytes());
            params.extend_from_slice(v.as_bytes());
            params.push(0);
        }
        let mut msg = vec![0x40, 0x40];
        msg.extend_from_slice(&((6 + params.len()) as u16).to_be_bytes());
        msg.extend_from_slice(&msg_id.to_be_bytes());
        msg.extend_from_slice(&params);
        let total = (9 + msg.len() + 1) as u16;
        let mut f = vec![0xFF, 0x5A];
        f.extend_from_slice(&total.to_be_bytes());
        f.extend_from_slice(&[0x40, 0x2b, 0x1a, 0x0a, 0x00]);
        f.extend_from_slice(&msg);
        f.push(0x00);
        f
    }

    #[test]
    fn frame_logs_never_show_the_passphrase() {
        let pass = "Kx9#mPq!w7Lz@sorento";
        for id in [0x5703u16, 0x4301] {
            let f = iap2_frame(id, "MyCar", pass);
            for max in [16, 48, 4096] {
                let text = super::frame_hex(&f, max, pass);
                assert!(!leaks(&text, pass, 4), "0x{id:04X}: {text}");
                assert!(text.contains(&format!("0x{id:04X}")), "{text}");
            }
            // also when the message is not the first packet in the buffer, or with no passphrase known
            let mut two = iap2_frame(0x1d00, "x", "y");
            two.extend_from_slice(&f);
            assert!(!leaks(&super::frame_hex(&two, 4096, pass), pass, 4));
            assert!(!leaks(&super::frame_hex(&f, 4096, ""), pass, 4));
        }
        // any other message carrying the passphrase is hidden too
        let other = iap2_frame(0x1234, "MyCar", pass);
        let text = super::frame_hex(&other, 4096, pass);
        assert!(!leaks(&text, pass, 4), "{text}");
        // ordinary frames still show as hex
        let plain = iap2_frame(0x1d00, "MyCar", "nothing-secret");
        assert!(super::frame_hex(&plain, 8, pass).starts_with("ff5a"));
    }

    #[test]
    fn frame_hex_hides_text_that_spells_a_hex_like_passphrase() {
        // a passphrase made of hex digits could show up in the hex text by itself
        let pass = "deadbeef";
        let text = super::frame_hex(&[0xde, 0xad, 0x00, 0xbe], 48, pass);
        assert!(!leaks(&text, pass, 4), "{text}");
    }

    #[test]
    fn cached_readiness_expires() {
        let t = Instant::now();
        assert_eq!(super::ready_now(&(true, true, t), t + Duration::from_secs(1)), (true, true));
        assert_eq!(super::ready_now(&(true, false, t), t), (true, false));
        assert_eq!(super::ready_now(&(false, true, t), t), (false, false));
        assert_eq!(super::ready_now(&(true, true, t), t + READY_MAX_AGE), (false, false));
    }

    #[tokio::test]
    async fn spp_gate_settling_window() {
        let gate = super::SppGate::new();
        let t = Instant::now();
        assert!(!gate.settling(t));
        assert!(gate.acquire(true, "test").await.is_some(), "car-side free at first");

        // ConnectSPP answered Ok(0): car-side attempts skip until the link opens
        gate.mark_connected(Instant::now());
        assert!(gate.settling(Instant::now()));
        assert!(gate.acquire(true, "test").await.is_none(), "car-side skips while settling");
        // the UI switch ignores the window
        assert!(gate.acquire(false, "test").await.is_some(), "UI ignores settling");
        // and the window ends by itself
        assert!(!gate.settling(Instant::now() + SPP_SETTLE));

        // the tap's 0xF0 clears it
        gate.clear_settling();
        assert!(!gate.settling(Instant::now()));
        assert!(gate.acquire(true, "test").await.is_some(), "car-side free after 0xF0");
    }

    #[tokio::test]
    async fn spp_gate_one_sequence_at_a_time() {
        let gate = super::SppGate::new();
        let held = gate.acquire(true, "first").await.expect("first");
        assert!(gate.acquire(true, "second").await.is_none(), "car-side skips while one runs");
        // the UI switch waits for the lock instead
        let ui = tokio::time::timeout(Duration::from_millis(50), gate.acquire(false, "ui")).await;
        assert!(ui.is_err(), "UI waits while held");
        drop(held);
        assert!(tokio::time::timeout(Duration::from_millis(50), gate.acquire(false, "ui")).await.is_ok_and(|g| g.is_some()));
    }

    #[test]
    fn bt_hold_off_keeps_the_attempt_count() {
        let mut watch = BtReconnectWatch::new(Some(1));
        let phone = dev("/dev/iphone1");
        let mut t = Instant::now();
        for i in 0..BT_RETRY_MAX {
            let (f, _) = watch.observe(t, true, 0, 0, &[(&phone, Some(true))]).unwrap_or_else(|| panic!("attempt {}", i + 1));
            assert!(watch.take_due(f, true).is_some());
            t = f + Duration::from_secs(BT_RETRY_INTERVAL_SECS);
        }
        // a periodic connect linked: hold off, but the cap stays reached
        watch.hold_off(t, CAR_CONNECT_HOLDOFF_SECS);
        assert!(watch.observe(t + Duration::from_secs(1), true, 0, 0, &[(&phone, Some(true))]).is_none());
        assert!(watch.observe(t + Duration::from_secs(CAR_CONNECT_HOLDOFF_SECS + 1), true, 0, 0, &[(&phone, Some(true))]).is_none(),
                "no quick retry past the cap");
        // a shorter hold-off does not cut a longer cooldown
        let mut w2 = BtReconnectWatch::new(Some(1));
        w2.on_cooldown(t, HANDOVER_WAIT_SECS);
        w2.hold_off(t, 1);
        assert!(w2.observe(t + Duration::from_secs(5), true, 0, 0, &[(&phone, Some(true))]).is_none());
    }
}
