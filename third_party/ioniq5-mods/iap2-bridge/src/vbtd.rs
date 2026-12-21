//! vbtd over D-Bus. vbtd is a CommonAPI-DBus service on the app manager's session bus; its object
//! paths were never observed (the VM has no Bluetooth chip, so vbtd never registers there), so
//! nothing here is hardcoded: we find vbtd's connections by process id, introspect them, and pick
//! objects by the methods they offer (Adapter: ListenSPP, Device: ConnectSPP, SerialPort: SendData).

use std::time::Duration;
use zbus::Connection;

/// every call into vbtd is bounded: a hung vbtd must not freeze the caller (review round 1)
const CALL_TIMEOUT: Duration = Duration::from_secs(2);
use zbus::fdo::DBusProxy;
use zbus::names::BusName;

#[derive(Debug, Clone)]
pub struct Obj {
    pub bus: String,
    pub path: String,
    pub iface: String,
    pub methods: Vec<String>,
}

impl Obj {
    pub fn has(&self, m: &str) -> bool {
        self.methods.iter().any(|x| x == m)
    }
}

pub fn session_address(env_file: &str) -> Option<String> {
    std::fs::read_to_string(env_file)
        .ok()?
        .lines()
        .find_map(|l| l.strip_prefix("DBUS_SESSION_BUS_ADDRESS="))
        .map(|a| a.trim().trim_matches('"').to_string())
}

pub async fn connect(address: &str) -> zbus::Result<Connection> {
    zbus::connection::Builder::address(address).build().await
}

/// The running vbtd: /proc/<pid>/exe resolves into /app/bin/vbtd-NN (or the bind-mounted copy).
pub fn vbtd_pid() -> Option<u32> {
    std::fs::read_dir("/proc").ok()?.flatten().find_map(|e| {
        let pid: u32 = e.file_name().to_str()?.parse().ok()?;
        let comm = std::fs::read_to_string(format!("/proc/{pid}/comm")).ok()?;
        comm.trim().starts_with("vbtd").then_some(pid)
    })
}

pub async fn discover(conn: &Connection, pid: u32) -> Vec<Obj> {
    walk(conn, pid).await.0
}

/// Every object, without skipping the device sub-nodes that never matter here: for diagnostics.
pub async fn discover_full(conn: &Connection, pid: u32) -> Vec<Obj> {
    walk_tree(conn, pid, false).await.0
}

/// One walk per D-Bus *connection* vbtd owns (vbtd has more than one, with different trees: run 11
/// showed the SPP/device tree on one and com.lge.hkmc.avn.BluetoothService on another). Each
/// connection is walked once under its unique name (":1.N", stable for the process's life) instead
/// of once per name, which walked the same tree several times. `complete` is false when any
/// Introspect failed or timed out, so callers can ignore a partial picture (review rounds 1-3).
pub async fn walk(conn: &Connection, pid: u32) -> (Vec<Obj>, bool) {
    walk_tree(conn, pid, true).await
}

/// `prune`: skip the device sub-nodes [`should_skip_child`] names.
async fn walk_tree(conn: &Connection, pid: u32, prune: bool) -> (Vec<Obj>, bool) {
    let mut out = Vec::new();
    let Ok(Ok(dbus)) = tokio::time::timeout(CALL_TIMEOUT, DBusProxy::new(conn)).await else {
        return (out, false);
    };
    // the bus daemon's answers count too: a failed listing or lookup is a partial picture (round 5)
    let Ok(Ok(names)) = tokio::time::timeout(CALL_TIMEOUT, dbus.list_names()).await else {
        return (out, false);
    };
    let mut owners: Vec<String> = Vec::new();
    let mut complete = true;
    for name in names {
        let n = name.as_str().to_string();
        let Ok(bus) = BusName::try_from(n.as_str()) else { continue };
        match tokio::time::timeout(CALL_TIMEOUT, dbus.get_connection_unix_process_id(bus.clone())).await {
            Ok(Ok(p)) if p == pid => {}
            Ok(Ok(_)) => continue,
            Ok(Err(_)) => continue, // the name went away between the listing and the lookup
            Err(_) => {
                complete = false;
                continue;
            }
        }
        let owner = if n.starts_with(':') {
            n
        } else {
            match tokio::time::timeout(CALL_TIMEOUT, dbus.get_name_owner(bus)).await {
                Ok(Ok(o)) => o.to_string(),
                Ok(Err(_)) => n,
                Err(_) => {
                    complete = false;
                    n
                }
            }
        };
        if !owners.contains(&owner) {
            owners.push(owner);
        }
    }
    if owners.is_empty() {
        return (out, false);
    }
    'conns: for n in owners {
        let mut stack = vec!["/".to_string()];
        while let Some(path) = stack.pop() {
            let xml = match introspect(conn, &n, &path).await {
                Ok(Some(x)) => x,
                Ok(None) => continue, // an error reply: an empty node, not a partial walk
                Err(()) => {
                    // timed out: vbtd is not answering, so stop instead of trying every node at 2 s each
                    complete = false;
                    break 'conns;
                }
            };
            let (ifaces, children) = parse(&xml);
            for (iface, methods) in ifaces {
                // keep one copy per object, or ListenSPP would run twice per UUID
                let dup = out.iter().any(|o: &Obj| o.path == path && o.iface == iface);
                if !iface.starts_with("org.freedesktop.DBus.") && !dup {
                    out.push(Obj { bus: n.clone(), path: path.clone(), iface, methods });
                }
            }
            for c in children {
                if prune && should_skip_child(&path, &c) {
                    continue;
                }
                stack.push(if path == "/" { format!("/{c}") } else { format!("{path}/{c}") });
            }
        }
    }
    (out, complete)
}

/// Child nodes anywhere below a device node (a path starting with `/dev_`) that never carry ListenSPP, ConnectSPP, SendData or
/// getConnectedAttribute: the profile, media, phonebook and message objects, plus (seen on Gen5W_L
/// 260319) the OBEX session/transfer, message-access and voice-call objects. Skipping them roughly
/// halves a walk. Rule from upstream (177770e), extended with session/mas/voicecall.
fn should_skip_child(parent_path: &str, child: &str) -> bool {
    if !parent_path.starts_with("/dev_") {
        return false;
    }
    let lower = child.to_ascii_lowercase();
    lower.starts_with("service")
        || lower == "player"
        || lower.starts_with("media")
        || lower.starts_with("phonebook")
        || lower.starts_with("handsfree")
        || lower.starts_with("message")
        || lower.starts_with("avrcp")
        || lower.starts_with("obex")
        || lower.starts_with("map")
        || lower.starts_with("session")
        || lower.starts_with("mas")
        || lower.starts_with("voicecall")
}

/// Err = no reply in time; Ok(None) = an error reply or an unreadable body.
async fn introspect(conn: &Connection, bus: &str, path: &str) -> Result<Option<String>, ()> {
    let reply = conn
        .call_method(Some(bus), path, Some("org.freedesktop.DBus.Introspectable"), "Introspect", &());
    match tokio::time::timeout(CALL_TIMEOUT, reply).await {
        Err(_) => Err(()),
        Ok(Err(_)) => Ok(None),
        Ok(Ok(r)) => Ok(r.body().deserialize::<String>().ok()),
    }
}

/// Minimal introspection XML scan (both quote styles): interfaces with their methods, child nodes.
fn parse(xml: &str) -> (Vec<(String, Vec<String>)>, Vec<String>) {
    let attr = |tag: &str, s: &str| -> Option<String> {
        let rest = &s[s.find(tag)? + tag.len()..];
        let q = rest.chars().next()?;
        let rest = &rest[1..];
        Some(rest[..rest.find(q)?].to_string())
    };
    let mut ifaces = Vec::new();
    let mut children = Vec::new();
    for (i, piece) in xml.split('<').enumerate() {
        if i == 0 {
            continue;
        }
        if piece.starts_with("interface ") {
            if let Some(n) = attr("name=", piece) {
                ifaces.push((n, Vec::new()));
            }
        } else if piece.starts_with("method ") {
            if let (Some(m), Some(last)) = (attr("name=", piece), ifaces.last_mut()) {
                last.1.push(m);
            }
        } else if piece.starts_with("node ")
            && let Some(n) = attr("name=", piece)
            && !n.is_empty()
            && !n.starts_with('/')
        {
            children.push(n);
        }
    }
    (ifaces, children)
}

pub async fn call_i32_timeout<B>(
    conn: &Connection,
    o: &Obj,
    method: &str,
    body: &B,
    timeout: Duration,
) -> Result<i32, String>
where
    B: serde::Serialize + zbus::zvariant::DynamicType,
{
    let reply = conn
        .call_method(Some(o.bus.as_str()), o.path.as_str(), Some(o.iface.as_str()), method, body);
    let reply = tokio::time::timeout(timeout, reply)
        .await
        .map_err(|_| format!("{method}: no reply in {} ms", timeout.as_millis()))?
        .map_err(|e| e.to_string())?;
    reply.body().deserialize::<i32>().map_err(|e| e.to_string())
}

pub async fn call_i32<B>(conn: &Connection, o: &Obj, method: &str, body: &B) -> Result<i32, String>
where
    B: serde::Serialize + zbus::zvariant::DynamicType,
{
    call_i32_timeout(conn, o, method, body, CALL_TIMEOUT).await
}

pub async fn attr(conn: &Connection, o: &Obj, method: &str) -> Option<String> {
    let reply = conn
        .call_method(Some(o.bus.as_str()), o.path.as_str(), Some(o.iface.as_str()), method, &());
    let reply = tokio::time::timeout(CALL_TIMEOUT, reply).await.ok()?.ok()?;
    reply.body().deserialize::<String>().ok()
}

/// A boolean attribute getter (CommonAPI `getXAttribute`, out type "b"), e.g. a Device's Connected.
/// Like attr_bool, but a timeout is Err (vbtd slow) and an error reply is Ok(None) (object gone).
pub async fn attr_bool_timed(conn: &Connection, o: &Obj, method: &str) -> Result<Option<bool>, ()> {
    let reply = conn
        .call_method(Some(o.bus.as_str()), o.path.as_str(), Some(o.iface.as_str()), method, &());
    let reply = tokio::time::timeout(CALL_TIMEOUT, reply).await.map_err(|_| ())?;
    Ok(reply.ok().and_then(|r| r.body().deserialize::<bool>().ok()))
}

/// A string-array attribute getter (CommonAPI `getXAttribute`, out type "as"), e.g. `getUUIDsAttribute`.
pub async fn attr_vec(conn: &Connection, o: &Obj, method: &str) -> Option<Vec<String>> {
    let reply = tokio::time::timeout(
        CALL_TIMEOUT,
        conn.call_method(Some(o.bus.as_str()), o.path.as_str(), Some(o.iface.as_str()), method, &()),
    )
    .await
    .ok()?
    .ok()?;
    reply.body().deserialize::<Vec<String>>().ok()
}

/// A u16 attribute getter (CommonAPI `getXAttribute`, out type "q"), e.g. `getVendorIdAttribute`.
pub async fn attr_u16(conn: &Connection, o: &Obj, method: &str) -> Option<u16> {
    let reply = tokio::time::timeout(
        CALL_TIMEOUT,
        conn.call_method(Some(o.bus.as_str()), o.path.as_str(), Some(o.iface.as_str()), method, &()),
    )
    .await
    .ok()?
    .ok()?;
    reply.body().deserialize::<u16>().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn skips_media_and_profile_subnodes_but_keeps_adapters_devices_and_serial_ports() {
        // Never skip top-level children of `/`
        assert!(!should_skip_child("/", "lge1"));
        assert!(!should_skip_child("/", "dev_58_0F_A5_3F_11_96"));
        assert!(!should_skip_child("/", "service_unexpected_top"));

        // Under a device node, keep SerialPort / SPP nodes
        assert!(!should_skip_child(
            "/dev_58_0F_A5_3F_11_96",
            "serial_00000000_deca_fade_deca_deafdecacafe"
        ));
        assert!(!should_skip_child("/dev_58_0F_A5_3F_11_96", "spp_0"));

        // Skip heavy A2DP / AVRCP / HFP / PBAP / MAP / MediaPlayer subtrees
        for noisy in [
            "serviceA2DP",
            "serviceAVRCP",
            "serviceHFP",
            "servicePBAP",
            "serviceMAP",
            "player",
            "mediaplayer",
            "mediatransport",
            "phonebook",
        ] {
            assert!(
                should_skip_child("/dev_58_0F_A5_3F_11_96", noisy),
                "expected {noisy} to be skipped"
            );
        }
    }

    #[test]
    fn parse_and_prune_real_vbtd_introspection_tree() {
        let dev_xml = r#"
            <!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
             "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
            <node>
              <interface name="org.freedesktop.DBus.Introspectable"><method name="Introspect"/></interface>
              <interface name="org.bluez.Device.Device.v2_0">
                <method name="ConnectSPP"/>
                <method name="DisconnectSPP"/>
                <method name="getConnectedAttribute"/>
                <method name="getAddressAttribute"/>
              </interface>
              <node name="serviceA2DP"/>
              <node name="serviceAVRCP"/>
              <node name="serviceHFP"/>
              <node name="servicePBAP"/>
              <node name="serviceMAP"/>
              <node name="player"/>
              <node name="mediatransport"/>
              <node name="phonebook"/>
              <node name="serial_00000000_deca_fade_deca_deafdecacafe"/>
            </node>
        "#;
        let (ifaces, children) = parse(dev_xml);
        assert!(ifaces.iter().any(|(n, m)| n == "org.bluez.Device.Device.v2_0" && m.contains(&"ConnectSPP".to_string())));
        let kept: Vec<_> = children
            .into_iter()
            .filter(|c| !should_skip_child("/dev_58_0F_A5_3F_11_96", c))
            .collect();
        assert_eq!(kept, vec!["serial_00000000_deca_fade_deca_deafdecacafe"]);
    }

    #[test]
    fn skips_260319_obex_session_mas_and_voicecall_nodes() {
        for noisy in ["session00", "mas00", "voicecallmanager", "phonebookaccess", "mediamanager"] {
            assert!(should_skip_child("/dev_00_11_22_33_44_55", noisy), "{noisy}");
        }
        assert!(!should_skip_child("/dev_00_11_22_33_44_55", "serial_00000000_deca_fade_deca_deafdecacafe"));
        assert!(!should_skip_child("/", "lge1"));
        assert!(!should_skip_child("/lge", "hkmc"));
    }

    #[test]
    fn prunes_only_below_device_nodes() {
        // outside a /dev_* subtree nothing is skipped, whatever the name
        for parent in ["/", "/lge1", "/com/lge/car", "/org/bluez/hci0"] {
            for child in ["serviceA2DP", "player", "mediaplayer", "session00", "mas00", "voicecallmanager"] {
                assert!(!should_skip_child(parent, child), "{parent} {child}");
            }
        }
        // deeper below a device node the rule still applies; SerialPorts stay
        assert!(should_skip_child("/dev_00_11_22_33_44_55/serial_x", "session01"));
        assert!(!should_skip_child("/dev_00_11_22_33_44_55/serial_x", "spp_0"));
    }
}
