use idevice::{
    lockdown::LockdownClient,
    provider::IdeviceProvider,
    remote_pairing::{RemotePairingLockdownService, RpPairingFile},
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection},
    IdeviceService,
};
use serde_json::json;
use std::path::PathBuf;

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let target_udid = arg_value(&args, "--udid");
    let rp_out = arg_value(&args, "--rp-out").map(PathBuf::from);
    let lockdown_out = arg_value(&args, "--lockdown-out").map(PathBuf::from);

    match run(target_udid.as_deref(), rp_out.as_deref(), lockdown_out.as_deref()).await {
        Ok(val) => {
            println!("{val}");
        }
        Err(err) => {
            println!(
                "{}",
                json!({
                    "success": false,
                    "error": err
                })
            );
            std::process::exit(1);
        }
    }
}

fn arg_value(args: &[String], flag: &str) -> Option<String> {
    args.windows(2)
        .find(|w| w[0] == flag)
        .map(|w| w[1].trim().to_string())
        .filter(|s| !s.is_empty())
}

async fn run(
    target_udid: Option<&str>,
    rp_out: Option<&std::path::Path>,
    lockdown_out: Option<&std::path::Path>,
) -> Result<serde_json::Value, String> {
    let mut usbmuxd = UsbmuxdConnection::default()
        .await
        .map_err(|e| format!("Failed to connect to Apple usbmuxd: {e}"))?;

    let devices = usbmuxd
        .get_devices()
        .await
        .map_err(|e| format!("Failed to list USB devices: {e}"))?;

    let device = devices
        .into_iter()
        .filter(|d| d.connection_type == Connection::Usb)
        .find(|d| match target_udid {
            Some(u) => d.udid.eq_ignore_ascii_case(u),
            None => true,
        })
        .ok_or_else(|| "No matching USB iOS device connected.".to_string())?;

    let udid = device.udid.clone();
    let provider = device.to_provider(UsbmuxdAddr::default(), "SideLink");

    // 1. Standard Lockdown pairing file (for iOS <= 16 & USB session verification)
    let mut has_lockdown = false;
    let mut lockdown_error: Option<String> = None;
    if let Some(path) = lockdown_out {
        match obtain_lockdown_pairing(&provider, &udid).await {
            Ok(bytes) => {
                if let Some(parent) = path.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                std::fs::write(path, &bytes)
                    .map_err(|e| format!("Failed writing lockdown pairing file: {e}"))?;
                has_lockdown = true;
            }
            Err(e) => lockdown_error = Some(e),
        }
    }

    // 2. iOS 17.4+ / 18+ Remote Pairing (RPPairing) record over USB lockdown channel
    let mut has_rp = false;
    let mut rp_error: Option<String> = None;
    if let Some(path) = rp_out {
        match generate_rp_pairing(&provider).await {
            Ok(bytes) => {
                if let Some(parent) = path.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                std::fs::write(path, &bytes)
                    .map_err(|e| format!("Failed writing RP pairing file: {e}"))?;
                has_rp = true;
            }
            Err(e) => rp_error = Some(e),
        }
    }

    if !has_rp && !has_lockdown {
        return Err(format!(
            "Failed to generate pairing records (RP: {:?}, Lockdown: {:?})",
            rp_error, lockdown_error
        ));
    }

    Ok(json!({
        "success": true,
        "udid": udid,
        "hasRp": has_rp,
        "hasLockdown": has_lockdown,
        "rpError": rp_error,
        "lockdownError": lockdown_error
    }))
}

async fn obtain_lockdown_pairing(
    provider: &impl IdeviceProvider,
    udid: &str,
) -> Result<Vec<u8>, String> {
    if let Ok(mut existing) = provider.get_pairing_file().await {
        existing.udid = Some(udid.to_string());
        if let Ok(bytes) = existing.serialize() {
            return Ok(bytes);
        }
    }

    let mut usbmuxd = UsbmuxdConnection::default()
        .await
        .map_err(|e| format!("usbmuxd error: {e}"))?;
    let buid = usbmuxd
        .get_buid()
        .await
        .map_err(|e| format!("get_buid error: {e}"))?;

    let mut lockdown = LockdownClient::connect(provider)
        .await
        .map_err(|e| format!("lockdown connect error: {e}"))?;
    let host_id = uuid::Uuid::new_v4().to_string().to_uppercase();
    let mut file = lockdown
        .pair(host_id, buid, Some("SideLink".to_string()))
        .await
        .map_err(|e| format!("lockdown pair error: {e}"))?;
    file.udid = Some(udid.to_string());
    file.serialize()
        .map_err(|e| format!("lockdown serialize error: {e}"))
}

async fn generate_rp_pairing(provider: &impl IdeviceProvider) -> Result<Vec<u8>, String> {
    let mut file = RpPairingFile::generate("SideLink");
    for _ in 0..2 {
        let svc = RemotePairingLockdownService::connect(provider)
            .await
            .map_err(|e| format!("RemotePairingLockdownService connect failed: {e}"))?;
        let mut client = svc
            .into_client("SideLink")
            .map_err(|e| format!("RemotePairing into_client failed: {e}"))?;
        client
            .connect(&mut file, || async { "000000".to_string() })
            .await
            .map_err(|e| format!("RemotePairing handshake failed: {e}"))?;
    }
    Ok(file.to_bytes())
}

