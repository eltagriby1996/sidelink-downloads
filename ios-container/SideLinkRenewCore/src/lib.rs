use std::ffi::{c_char, c_void, CStr, CString};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

use idevice::core_device_proxy::CoreDeviceProxy;
use idevice::pairing_file::PairingFile;
use idevice::provider::TcpProvider;
use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::adapter::Adapter;
use idevice::IdeviceService;
use isideload::anisette::remote_v3::RemoteV3AnisetteProvider;
use isideload::auth::apple_account::{
    AppleAccount, TrustedNumber, TwoFactorCallbackParams, TwoFactorCallbackResponse,
};
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::devices::DevicesApi;
use isideload::sideload::builder::{ExtensionsBehavior, ExtensionsBehaviorSelection, MaxCertsBehavior};
use isideload::sideload::install::{install_app, install_app_rsd};
use isideload::sideload::{SideloaderBuilder, TeamSelection};
use isideload::util::callbacks::{ExtensionsBehaviorCallbackBox, MaxCertsCallbackBox};
use isideload::util::fs_storage::FsStorage;
use serde::Serialize;
use serde_json::json;
use tokio::net::TcpStream;

pub type SlTwoFaCb = Option<
    extern "C" fn(ctx: *mut c_void, prompt_json: *const c_char, out_buf: *mut c_char, buf_len: usize) -> i32,
>;
pub type SlProgressCb = Option<extern "C" fn(ctx: *mut c_void, percent: i32, message: *const c_char)>;

#[derive(Clone, Copy)]
struct SendPtr(*mut c_void);
unsafe impl Send for SendPtr {}
unsafe impl Sync for SendPtr {}

impl SendPtr {
    #[inline]
    fn as_ptr(self) -> *mut c_void {
        self.0
    }
}

static CRYPTO_INIT: OnceLock<()> = OnceLock::new();
static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();

fn ensure_runtime() -> Result<&'static tokio::runtime::Runtime, String> {
    CRYPTO_INIT.get_or_init(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let _ = isideload::init();
    });
    if let Some(rt) = RUNTIME.get() {
        return Ok(rt);
    }
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("Runtime init failed: {e}"))?;
    let _ = RUNTIME.set(rt);
    Ok(RUNTIME.get().expect("runtime initialized"))
}

fn cstr(s: String) -> *mut c_char {
    CString::new(s.replace('\0', " "))
        .unwrap_or_else(|_| CString::new("error").unwrap())
        .into_raw()
}

unsafe fn read_cstr(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .trim()
        .to_string()
}

unsafe fn write_out(out: *mut *mut c_char, msg: String) {
    if !out.is_null() {
        unsafe { *out = cstr(msg) };
    }
}

fn emit_progress(cb: SlProgressCb, ptr: SendPtr, pct: i32, msg: &str) {
    if let Some(f) = cb {
        let c = cstr(msg.to_string());
        f(ptr.as_ptr(), pct, c);
        unsafe { sl_string_free(c) };
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn sl_renew_ping() -> *const c_char {
    c"SideLinkRenewCore ready".as_ptr()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(unsafe { CString::from_raw(ptr) });
    }
}

#[derive(Serialize)]
struct TwoFaPromptPayload {
    sms: bool,
    unknown: bool,
    last_error: Option<String>,
    selected_number_id: Option<u32>,
    numbers: Vec<TrustedNumber>,
}

const BUILTIN_ANISETTE_V3_SERVERS: &[&str] = &[
    "https://ani.idevicehacked.com",
    "https://mac-ani.jkcoxson.com",
    "https://ani.iloader.app",
];

fn sanitize_host_slug(url: &str) -> String {
    let trimmed = url
        .trim()
        .trim_start_matches("https://")
        .trim_start_matches("http://");
    trimmed
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '.' || c == '-' { c } else { '_' })
        .collect()
}

fn is_transient_anisette_error(err_lower: &str) -> bool {
    err_lower.contains("anisette")
        || err_lower.contains("provisioning")
        || err_lower.contains("provision")
        || err_lower.contains("deadline has elapsed")
        || err_lower.contains("timed out")
        || err_lower.contains("client info")
        || err_lower.contains("websocket")
}

async fn verify_pro_subscription(
    api_base: &str,
    pro_key: &str,
    device_udid: &str,
) -> Result<Vec<String>, String> {
    let key = pro_key.trim().to_uppercase();
    if key.is_empty() {
        return Err("يرجى إدخال كود اشتراك SideLink Pro أولاً.".to_string());
    }
    let base = api_base.trim().trim_end_matches('/');
    let url = format!("{base}/api/mobile/pro-status");

    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(|e| format!("HTTP init error: {e}"))?;

    let resp = client
        .post(&url)
        .json(&json!({
            "key": key,
            "udid": device_udid.trim().to_uppercase(),
            "bind": true
        }))
        .send()
        .await
        .map_err(|e| format!("تعذر الاتصال بخادم التحقق: {e}"))?;

    let body: serde_json::Value = resp
        .json()
        .await
        .map_err(|e| format!("استجابة غير صالحة من الخادم: {e}"))?;

    if body.get("valid").and_then(|v| v.as_bool()) == Some(true) {
        let mut servers: Vec<String> = Vec::new();
        if let Some(arr) = body.get("anisetteV3Servers").and_then(|v| v.as_array()) {
            for item in arr {
                if let Some(s) = item.as_str() {
                    let clean = s.trim().trim_end_matches('/').to_string();
                    if !clean.is_empty() && !servers.contains(&clean) {
                        servers.push(clean);
                    }
                }
            }
        }
        for &builtin in BUILTIN_ANISETTE_V3_SERVERS {
            let clean = builtin.to_string();
            if !servers.contains(&clean) {
                servers.push(clean);
            }
        }
        Ok(servers)
    } else {
        let reason = body
            .get("reason")
            .and_then(|v| v.as_str())
            .unwrap_or("انتهت صلاحية اشتراك التجديد الذاتي. جدد الكود أو استخدم الكمبيوتر للتجديد المجاني.");
        Err(reason.to_string())
    }
}

async fn login_apple_account(
    apple_id: &str,
    password: &str,
    storage_dir: &Path,
    anisette_servers: &[String],
    twofa_cb: SlTwoFaCb,
    ctx: SendPtr,
) -> Result<AppleAccount, String> {
    let mut last_err: Option<String> = None;

    for server_url in anisette_servers {
        let slug = sanitize_host_slug(server_url);
        let anisette_dir = storage_dir.join("anisette").join(slug);
        let _ = std::fs::create_dir_all(&anisette_dir);

        let anisette = match RemoteV3AnisetteProvider::new(
            server_url,
            Box::new(FsStorage::new(anisette_dir)),
            "0".to_string(),
        ) {
            Ok(p) => p,
            Err(e) => {
                last_err = Some(format!("Anisette setup failed ({server_url}): {e}"));
                continue;
            }
        };

        let twofa_handler = move |params: TwoFactorCallbackParams| {
            let cb = twofa_cb;
            let ctx_ptr = ctx;
            async move {
                let Some(cb_fn) = cb else {
                    return Ok::<TwoFactorCallbackResponse, rootcause::Report>(
                        TwoFactorCallbackResponse::Abort,
                    );
                };
                let prompt_str = serde_json::to_string(&TwoFaPromptPayload {
                    sms: params.sms,
                    unknown: params.unknown,
                    last_error: params.last_error,
                    selected_number_id: params.selected_number_id,
                    numbers: params.numbers,
                })
                .unwrap_or_else(|_| "{}".to_string());
                let c_prompt = cstr(prompt_str);
                let mut buf = vec![0i8; 64];
                let accepted = cb_fn(
                    ctx_ptr.as_ptr(),
                    c_prompt,
                    buf.as_mut_ptr() as *mut c_char,
                    buf.len(),
                );
                unsafe { sl_string_free(c_prompt) };
                if accepted != 1 {
                    return Ok::<TwoFactorCallbackResponse, rootcause::Report>(
                        TwoFactorCallbackResponse::Abort,
                    );
                }
                let raw = unsafe { CStr::from_ptr(buf.as_ptr() as *const c_char) }
                    .to_string_lossy()
                    .trim()
                    .to_string();
                if raw.is_empty() {
                    Ok(TwoFactorCallbackResponse::Abort)
                } else if raw.eq_ignore_ascii_case("d") || raw.eq_ignore_ascii_case("devices") {
                    Ok(TwoFactorCallbackResponse::SendToDevices)
                } else if raw.eq_ignore_ascii_case("r") || raw.eq_ignore_ascii_case("resend") {
                    Ok(TwoFactorCallbackResponse::ResendCode)
                } else if let Some(rest) = raw.strip_prefix('p').or_else(|| raw.strip_prefix('P')) {
                    if let Ok(num_id) = rest.trim().parse::<u32>() {
                        Ok(TwoFactorCallbackResponse::SendSms(num_id))
                    } else {
                        Ok(TwoFactorCallbackResponse::SubmitCode(raw))
                    }
                } else {
                    Ok(TwoFactorCallbackResponse::SubmitCode(raw))
                }
            }
        };

        match AppleAccount::builder(apple_id)
            .anisette_provider(anisette)
            .login(password, twofa_handler)
            .await
        {
            Ok(account) => return Ok(account),
            Err(e) => {
                let err_str = format!("فشل تسجيل دخول Apple ID: {e}");
                let lower = err_str.to_ascii_lowercase();
                if is_transient_anisette_error(&lower) {
                    last_err = Some(err_str);
                    continue;
                }
                return Err(err_str);
            }
        }
    }

    Err(last_err.unwrap_or_else(|| "فشل الاتصال بجميع خوادم Anisette V3.".to_string()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_apple_login(
    apple_id: *const c_char,
    password: *const c_char,
    pro_key: *const c_char,
    device_udid: *const c_char,
    api_base_url: *const c_char,
    storage_dir: *const c_char,
    twofa_cb: SlTwoFaCb,
    ctx: *mut c_void,
    out_message: *mut *mut c_char,
) -> i32 {
    let apple_id = unsafe { read_cstr(apple_id) };
    let password = unsafe { read_cstr(password) };
    let pro_key = unsafe { read_cstr(pro_key) };
    let device_udid = unsafe { read_cstr(device_udid) };
    let api_base = unsafe { read_cstr(api_base_url) };
    let storage = PathBuf::from(unsafe { read_cstr(storage_dir) });
    let send_ctx = SendPtr(ctx);

    let rt = match ensure_runtime() {
        Ok(r) => r,
        Err(e) => {
            unsafe { write_out(out_message, e) };
            return 1;
        }
    };

    let res = rt.block_on(async move {
        let anisette_servers = verify_pro_subscription(&api_base, &pro_key, &device_udid).await?;
        let mut account = login_apple_account(
            &apple_id,
            &password,
            &storage,
            &anisette_servers,
            twofa_cb,
            send_ctx,
        )
        .await?;
        let _dev = DeveloperSession::from_account(&mut account)
            .await
            .map_err(|e| format!("تعذر فتح جلسة المطور: {e}"))?;
        Ok::<(), String>(())
    });

    match res {
        Ok(()) => {
            unsafe { write_out(out_message, "تم توثيق حساب Apple ID بنجاح.".to_string()) };
            0
        }
        Err(e) => {
            unsafe { write_out(out_message, e) };
            1
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_refresh_cert_only(
    apple_id: *const c_char,
    password: *const c_char,
    pro_key: *const c_char,
    device_udid: *const c_char,
    api_base_url: *const c_char,
    storage_dir: *const c_char,
    twofa_cb: SlTwoFaCb,
    progress_cb: SlProgressCb,
    ctx: *mut c_void,
    out_message: *mut *mut c_char,
) -> i32 {
    let apple_id = unsafe { read_cstr(apple_id) };
    let password = unsafe { read_cstr(password) };
    let pro_key = unsafe { read_cstr(pro_key) };
    let device_udid = unsafe { read_cstr(device_udid) };
    let api_base = unsafe { read_cstr(api_base_url) };
    let storage = PathBuf::from(unsafe { read_cstr(storage_dir) });
    let send_ctx = SendPtr(ctx);

    let rt = match ensure_runtime() {
        Ok(r) => r,
        Err(e) => {
            unsafe { write_out(out_message, e) };
            return 1;
        }
    };

    let res = rt.block_on(async move {
        emit_progress(progress_cb, send_ctx, 10, "التحقق من اشتراك SideLink Pro...");
        let anisette_servers = verify_pro_subscription(&api_base, &pro_key, &device_udid).await?;

        emit_progress(progress_cb, send_ctx, 30, "الاتصال بحساب Apple ID...");
        let mut account = login_apple_account(
            &apple_id,
            &password,
            &storage,
            &anisette_servers,
            twofa_cb,
            send_ctx,
        )
        .await?;

        let dev_session = DeveloperSession::from_account(&mut account)
            .await
            .map_err(|e| format!("فشل إنشاء جلسة المطور مع أبل: {e}"))?;

        let sl_storage = storage.join("sideloader");
        let _ = std::fs::create_dir_all(&sl_storage);

        let mut sideloader = SideloaderBuilder::<MaxCertsCallbackBox, ExtensionsBehaviorCallbackBox>::new(
            dev_session,
            apple_id.clone(),
        )
        .team_selection(TeamSelection::First)
        .max_certs_behavior(MaxCertsBehavior::Revoke)
        .storage(Box::new(FsStorage::new(sl_storage)))
        .machine_name("SideLink".to_string())
        .build();

        emit_progress(progress_cb, send_ctx, 60, "جلب وتحديث شهادة الـ 7 أيام...");
        let team = sideloader
            .get_team()
            .await
            .map_err(|e| format!("تعذر جلب فريق المطور: {e}"))?;

        let p12_bytes = sideloader
            .refresh_certificate_p12(&team, "sidelink")
            .await
            .map_err(|e| format!("فشل جلب شهادة التوقيع: {e}"))?;

        emit_progress(progress_cb, send_ctx, 90, "تفعيل الشهادة داخل SideLink...");
        if let Some(docs_dir) = storage.parent() {
            std::fs::write(docs_dir.join("cert.p12"), &p12_bytes)
                .map_err(|e| format!("فشل حفظ الشهادة: {e}"))?;
            std::fs::write(docs_dir.join("pass.txt"), b"sidelink")
                .map_err(|e| format!("فشل حفظ كلمة مرور الشهادة: {e}"))?;
        }

        emit_progress(progress_cb, send_ctx, 100, "تم تحديث شهادة الـ 7 أيام بنجاح!");
        Ok::<(), String>(())
    });

    match res {
        Ok(()) => {
            unsafe {
                write_out(
                    out_message,
                    "تم تجديد شهادة الـ 7 أيام وتفعيلها فوراً!".to_string(),
                )
            };
            0
        }
        Err(e) => {
            unsafe { write_out(out_message, e) };
            1
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_self_renew_install(
    apple_id: *const c_char,
    password: *const c_char,
    pro_key: *const c_char,
    device_udid: *const c_char,
    api_base_url: *const c_char,
    storage_dir: *const c_char,
    bundle_app_path: *const c_char,
    rp_pairing_path: *const c_char,
    lockdown_pairing_path: *const c_char,
    target_ip: *const c_char,
    twofa_cb: SlTwoFaCb,
    progress_cb: SlProgressCb,
    ctx: *mut c_void,
    out_message: *mut *mut c_char,
) -> i32 {
    let apple_id = unsafe { read_cstr(apple_id) };
    let password = unsafe { read_cstr(password) };
    let pro_key = unsafe { read_cstr(pro_key) };
    let device_udid = unsafe { read_cstr(device_udid) };
    let api_base = unsafe { read_cstr(api_base_url) };
    let storage = PathBuf::from(unsafe { read_cstr(storage_dir) });
    let app_src = PathBuf::from(unsafe { read_cstr(bundle_app_path) });
    let rp_path_str = unsafe { read_cstr(rp_pairing_path) };
    let ld_path_str = unsafe { read_cstr(lockdown_pairing_path) };
    let ip_str = unsafe { read_cstr(target_ip) };
    let send_ctx = SendPtr(ctx);

    let rt = match ensure_runtime() {
        Ok(r) => r,
        Err(e) => {
            unsafe { write_out(out_message, e) };
            return 1;
        }
    };

    let res = rt.block_on(async move {
        emit_progress(progress_cb, send_ctx, 5, "التحقق من اشتراك SideLink Pro...");
        let anisette_servers = verify_pro_subscription(&api_base, &pro_key, &device_udid).await?;

        emit_progress(progress_cb, send_ctx, 15, "الاتصال بحساب Apple ID...");
        let mut account = login_apple_account(
            &apple_id,
            &password,
            &storage,
            &anisette_servers,
            twofa_cb,
            send_ctx,
        )
        .await?;

        let dev_session = DeveloperSession::from_account(&mut account)
            .await
            .map_err(|e| format!("فشل إنشاء جلسة المطور مع أبل: {e}"))?;

        let sl_storage = storage.join("sideloader");
        let _ = std::fs::create_dir_all(&sl_storage);

        let mut sideloader = SideloaderBuilder::<MaxCertsCallbackBox, ExtensionsBehaviorCallbackBox>::new(
            dev_session,
            apple_id.clone(),
        )
        .team_selection(TeamSelection::First)
        .max_certs_behavior(MaxCertsBehavior::Revoke)
        .extensions_behavior(ExtensionsBehaviorSelection::Fixed(
            ExtensionsBehavior::ReuseMain,
        ))
        .storage(Box::new(FsStorage::new(sl_storage)))
        .machine_name("SideLink".to_string())
        .delete_app_after_install(false)
        .preserve_bundle_id(true)
        .build();

        emit_progress(progress_cb, send_ctx, 25, "تسجيل الجهاز وجلب الشهادة...");
        let team = sideloader
            .get_team()
            .await
            .map_err(|e| format!("تعذر جلب فريق المطور: {e}"))?;

        if !device_udid.is_empty() && !device_udid.starts_with("IDFV-") {
            let _ = sideloader
                .get_dev_session()
                .ensure_device_registered(&team, "SideLink iPhone", &device_udid, None)
                .await;
        }

        emit_progress(progress_cb, send_ctx, 35, "تجهيز حزمة SideLink لإعادة التوقيع...");
        let stage_root = std::env::temp_dir().join("SideLinkSelfRenewStage");
        let _ = std::fs::remove_dir_all(&stage_root);
        let staged_app = stage_root.join("SideLink.app");
        copy_app_bundle(&app_src, &staged_app)
            .map_err(|e| format!("فشل تجهيز ملفات التطبيق: {e}"))?;

        emit_progress(progress_cb, send_ctx, 45, "توقيع SideLink بشهادة 7 أيام جديدة...");
        let (signed_app_path, _) = sideloader
            .sign_app(
                staged_app,
                Some(team),
                true,
                None::<fn(f32) -> std::future::Ready<()>>,
                None,
                if device_udid.is_empty() {
                    None
                } else {
                    Some(device_udid.as_str())
                },
            )
            .await
            .map_err(|e| format!("فشل التوقيع: {e}"))?;

        // Persist the renewed cert.p12 + pass.txt into Documents so AppDelegate syncs it immediately.
        if let Some(docs_dir) = storage.parent() {
            let bundled_cert = signed_app_path.join("cert.p12");
            if bundled_cert.exists() {
                let _ = std::fs::copy(&bundled_cert, docs_dir.join("cert.p12"));
                let _ = std::fs::write(docs_dir.join("pass.txt"), b"sidelink");
            }
        }

        emit_progress(progress_cb, send_ctx, 60, "الاتصال بالآيفون عبر LocalDevVPN...");
        let target: IpAddr = ip_str
            .parse()
            .unwrap_or(IpAddr::V4(Ipv4Addr::new(10, 7, 0, 1)));

        let rp_path = (!rp_path_str.is_empty()).then(|| PathBuf::from(&rp_path_str));
        let ld_path = (!ld_path_str.is_empty()).then(|| PathBuf::from(&ld_path_str));

        install_via_localdevvpn(
            target,
            rp_path.as_deref(),
            ld_path.as_deref(),
            &signed_app_path,
            progress_cb,
            send_ctx,
        )
        .await?;

        let _ = std::fs::remove_dir_all(&stage_root);
        let _ = std::fs::remove_dir_all(&signed_app_path);
        emit_progress(progress_cb, send_ctx, 100, "تم تجديد SideLink بنجاح لـ 7 أيام جديدة!");
        Ok::<(), String>(())
    });

    match res {
        Ok(()) => {
            unsafe {
                write_out(
                    out_message,
                    "تم تجديد الشهادة وإعادة تثبيت SideLink بنجاح لمدة 7 أيام!".to_string(),
                )
            };
            0
        }
        Err(e) => {
            unsafe { write_out(out_message, e) };
            1
        }
    }
}

fn copy_app_bundle(src: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if name_str == "_CodeSignature" || name_str == "SC_Info" {
            continue;
        }
        let target = dst.join(&name);
        let meta = entry.metadata()?;
        if meta.is_dir() {
            copy_app_bundle(&entry.path(), &target)?;
        } else {
            std::fs::copy(entry.path(), target)?;
        }
    }
    Ok(())
}

async fn install_via_localdevvpn(
    target_ip: IpAddr,
    rp_path: Option<&Path>,
    ld_path: Option<&Path>,
    signed_app_path: &Path,
    progress_cb: SlProgressCb,
    send_ctx: SendPtr,
) -> Result<(), String> {
    let mut last_ld_err: Option<String> = None;

    // Try fast direct Lockdown install over 10.7.0.1 first (matches SideStore speed)
    if let Some(path) = ld_path.filter(|p| p.exists()) {
        match install_via_lockdown(target_ip, path, signed_app_path, progress_cb, send_ctx).await {
            Ok(()) => return Ok(()),
            Err(e) => last_ld_err = Some(e),
        }
    }

    if let Some(path) = rp_path.filter(|p| p.exists()) {
        match install_via_remote_pairing(target_ip, path, signed_app_path, progress_cb, send_ctx).await {
            Ok(()) => return Ok(()),
            Err(rp_err) => {
                return Err(match last_ld_err {
                    Some(ld_e) => format!(
                        "تعذر الاتصال عبر LocalDevVPN (تأكد من تشغيل LocalDevVPN وتفعيل نمط المطور). تفاصيل: {ld_e} | {rp_err}"
                    ),
                    None => format!(
                        "تعذر الاتصال عبر LocalDevVPN (تأكد من تشغيل LocalDevVPN وتفعيل نمط المطور). تفاصيل: {rp_err}"
                    ),
                });
            }
        }
    }

    Err(format!(
        "تعذر الاتصال عبر LocalDevVPN (تأكد من تشغيل LocalDevVPN وتفعيل نمط المطور). تفاصيل: {}",
        last_ld_err.unwrap_or_else(|| "لم يتم العثور على ملف الاقتران".to_string())
    ))
}

fn should_skip_backup_rel(rel: &str, skip_prefixes: &[String]) -> bool {
    let norm = rel.replace('\\', "/");
    for prefix in skip_prefixes {
        let p = prefix.trim().trim_matches('/');
        if p.is_empty() {
            continue;
        }
        if norm == p || norm.starts_with(&format!("{p}/")) || norm.ends_with(&format!("/{p}")) || norm.contains(&format!("/{p}/")) {
            return true;
        }
    }
    false
}

fn zip_dir_recursive(
    base: &Path,
    current: &Path,
    writer: &mut zip::ZipWriter<std::io::BufWriter<std::fs::File>>,
    skip_prefixes: &[String],
    file_count: &mut u64,
) -> Result<(), String> {
    let entries = std::fs::read_dir(current).map_err(|e| format!("فشل قراءة المجلد: {e}"))?;
    let options = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);

    for entry in entries {
        let entry = entry.map_err(|e| format!("خطأ في قراءة عنصر: {e}"))?;
        let path = entry.path();
        let meta = std::fs::symlink_metadata(&path).map_err(|e| format!("خطأ قراءة بيانات الملف: {e}"))?;
        if meta.file_type().is_symlink() {
            continue;
        }
        let rel = path
            .strip_prefix(base)
            .map_err(|e| format!("مسار نسبي غير صالح: {e}"))?
            .to_string_lossy()
            .replace('\\', "/");

        if should_skip_backup_rel(&rel, skip_prefixes) {
            continue;
        }

        if meta.is_dir() {
            let dir_name = if rel.ends_with('/') {
                rel.clone()
            } else {
                format!("{rel}/")
            };
            let _ = writer.add_directory(dir_name, options);
            zip_dir_recursive(base, &path, writer, skip_prefixes, file_count)?;
        } else if meta.is_file() {
            writer
                .start_file(&rel, options)
                .map_err(|e| format!("فشل إضافة الملف ({rel}): {e}"))?;
            let mut f = std::fs::File::open(&path)
                .map_err(|e| format!("تعذر فتح الملف ({rel}): {e}"))?;
            std::io::copy(&mut f, writer)
                .map_err(|e| format!("فشل ضغط الملف ({rel}): {e}"))?;
            *file_count += 1;
        }
    }
    Ok(())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_backup_create_zip(
    src_dir: *const c_char,
    dest_zip: *const c_char,
    skip_prefixes_csv: *const c_char,
    out_message: *mut *mut c_char,
) -> i32 {
    let src_str = unsafe { read_cstr(src_dir) };
    let dst_str = unsafe { read_cstr(dest_zip) };
    let skip_csv = unsafe { read_cstr(skip_prefixes_csv) };

    let src = PathBuf::from(&src_str);
    let dst = PathBuf::from(&dst_str);

    if !src.exists() || !src.is_dir() {
        unsafe { write_out(out_message, "مجلد البيانات المصدر غير موجود.".to_string()) };
        return 1;
    }
    if let Some(parent) = dst.parent() {
        let _ = std::fs::create_dir_all(parent);
    }

    let tmp_dst = PathBuf::from(format!("{dst_str}.tmp"));
    let _ = std::fs::remove_file(&tmp_dst);

    let skip_prefixes: Vec<String> = skip_csv
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    let res = (|| -> Result<u64, String> {
        let file = std::fs::File::create(&tmp_dst)
            .map_err(|e| format!("تعذر إنشاء ملف النسخة الاحتياطية: {e}"))?;
        let buf = std::io::BufWriter::with_capacity(64 * 1024, file);
        let mut writer = zip::ZipWriter::new(buf);
        let mut count = 0u64;
        zip_dir_recursive(&src, &src, &mut writer, &skip_prefixes, &mut count)?;
        writer
            .finish()
            .map_err(|e| format!("فشل إغلاق أرشيف النسخة الاحتياطية: {e}"))?;
        if dst.exists() {
            let _ = std::fs::remove_file(&dst);
        }
        std::fs::rename(&tmp_dst, &dst)
            .map_err(|e| format!("فشل حفظ ملف النسخة الاحتياطية: {e}"))?;
        Ok(count)
    })();

    match res {
        Ok(count) => {
            unsafe {
                write_out(
                    out_message,
                    format!("تم إنشاء النسخة الاحتياطية بنجاح ({count} ملف)."),
                )
            };
            0
        }
        Err(e) => {
            let _ = std::fs::remove_file(&tmp_dst);
            unsafe { write_out(out_message, e) };
            1
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_backup_extract_zip(
    src_zip: *const c_char,
    dest_dir: *const c_char,
    out_message: *mut *mut c_char,
) -> i32 {
    let src_str = unsafe { read_cstr(src_zip) };
    let dst_str = unsafe { read_cstr(dest_dir) };

    let src = PathBuf::from(&src_str);
    let dst = PathBuf::from(&dst_str);

    if !src.exists() || !src.is_file() {
        unsafe { write_out(out_message, "ملف النسخة الاحتياطية غير موجود.".to_string()) };
        return 1;
    }

    let res = (|| -> Result<u64, String> {
        std::fs::create_dir_all(&dst)
            .map_err(|e| format!("تعذر إنشاء مجلد الاستعادة: {e}"))?;
        let file = std::fs::File::open(&src)
            .map_err(|e| format!("تعذر فتح ملف النسخة الاحتياطية: {e}"))?;
        let mut archive = zip::ZipArchive::new(std::io::BufReader::new(file))
            .map_err(|e| format!("ملف النسخة الاحتياطية تالف أو غير صالح: {e}"))?;

        let mut restored = 0u64;
        for i in 0..archive.len() {
            let mut entry = archive
                .by_index(i)
                .map_err(|e| format!("فشل قراءة عنصر من الأرشيف: {e}"))?;
            let Some(rel_path) = entry.enclosed_name().map(|p| p.to_path_buf()) else {
                continue;
            };
            let out_path = dst.join(rel_path);
            if entry.is_dir() {
                std::fs::create_dir_all(&out_path)
                    .map_err(|e| format!("فشل إنشاء مجلد أثناء الاستعادة: {e}"))?;
            } else {
                if let Some(parent) = out_path.parent() {
                    std::fs::create_dir_all(parent)
                        .map_err(|e| format!("فشل إنشاء مسار الملف: {e}"))?;
                }
                let mut outfile = std::fs::File::create(&out_path)
                    .map_err(|e| format!("فشل كتابة الملف المستعاد: {e}"))?;
                std::io::copy(&mut entry, &mut outfile)
                    .map_err(|e| format!("فشل استخراج الملف: {e}"))?;
                restored += 1;
            }
        }
        Ok(restored)
    })();

    match res {
        Ok(count) => {
            unsafe {
                write_out(
                    out_message,
                    format!("تمت استعادة النسخة الاحتياطية بنجاح ({count} ملف)."),
                )
            };
            0
        }
        Err(e) => {
            unsafe { write_out(out_message, e) };
            1
        }
    }
}

async fn install_via_remote_pairing(
    target_ip: IpAddr,
    rp_path: &Path,
    signed_app_path: &Path,
    progress_cb: SlProgressCb,
    send_ctx: SendPtr,
) -> Result<(), String> {
    let bytes = std::fs::read(rp_path).map_err(|e| format!("قراءة RPPairing فشلت: {e}"))?;
    let mut rp_file =
        RpPairingFile::from_bytes(&bytes).map_err(|e| format!("ملف RPPairing غير صالح: {e}"))?;

    let stream = tokio::time::timeout(
        Duration::from_secs(5),
        TcpStream::connect(SocketAddr::new(target_ip, 49152)),
    )
    .await
    .map_err(|_| "انتهت مهلة الاتصال بـ LocalDevVPN (10.7.0.1:49152) — تأكد من تشغيل VPN.".to_string())?
    .map_err(|e| format!("تعذر فتح منفذ LocalDevVPN (49152): {e}"))?;

    let mut control = RemotePairingClient::new(RpPairingSocket::new(stream), "SideLink");
    control
        .attempt_pair_verify()
        .await
        .map_err(|e| format!("فشل التحقق من RemotePairing: {e}"))?;
    control
        .validate_pairing(&mut rp_file)
        .await
        .map_err(|e| format!("فشل مصادقة ملف RPPairing: {e}"))?;

    let tunnel_port = control
        .create_tcp_listener()
        .await
        .map_err(|e| format!("فشل إنشاء نفق التجديد: {e}"))?;

    let tunnel_stream = tokio::time::timeout(
        Duration::from_secs(5),
        TcpStream::connect(SocketAddr::new(target_ip, tunnel_port)),
    )
    .await
    .map_err(|_| "انتهت مهلة فتح نفق التثبيت.".to_string())?
    .map_err(|e| format!("تعذر فتح بورت نفق التثبيت ({tunnel_port}): {e}"))?;

    let tunnel = connect_tls_psk_tunnel_native(tunnel_stream, control.encryption_key())
        .await
        .map_err(|e| format!("فشل TLS-PSK مع الآيفون: {e}"))?;

    let client_ip: IpAddr = tunnel
        .info
        .client_address
        .parse()
        .map_err(|e| format!("Invalid tunnel client IP: {e}"))?;
    let server_ip: IpAddr = tunnel
        .info
        .server_address
        .parse()
        .map_err(|e| format!("Invalid tunnel server IP: {e}"))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;

    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mtu.saturating_sub(60).clamp(536, 1380));
    let mut handle = adapter.to_async_handle();
    let rsd_stream = handle
        .connect(rsd_port)
        .await
        .map_err(|e| format!("RSD connect failed: {e}"))?;
    let mut rsd = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("RSD handshake failed: {e}"))?;

    emit_progress(progress_cb, send_ctx, 72, "جاري رفع وتثبيت التحديث داخل الجهاز...");
    install_app_rsd(&mut handle, &mut rsd, signed_app_path, |pct| {
        let mapped = 72 + ((pct as f64 * 0.27) as i32);
        emit_progress(
            progress_cb,
            send_ctx,
            mapped.clamp(72, 99),
            &format!("جاري التثبيت على الآيفون ({pct}%)..."),
        );
    })
    .await
    .map_err(|e| format!("فشل التثبيت عبر RSD: {e}"))?;

    Ok(())
}

async fn install_via_lockdown(
    target_ip: IpAddr,
    ld_path: &Path,
    signed_app_path: &Path,
    progress_cb: SlProgressCb,
    send_ctx: SendPtr,
) -> Result<(), String> {
    let bytes = std::fs::read(ld_path).map_err(|e| format!("قراءة PairingFile فشلت: {e}"))?;
    let pairing_file =
        PairingFile::from_bytes(&bytes).map_err(|e| format!("ملف PairingFile غير صالح: {e}"))?;

    let provider = TcpProvider {
        addr: target_ip,
        scope_id: None,
        pairing_file,
        label: "SideLink".to_string(),
    };

    emit_progress(progress_cb, send_ctx, 72, "جاري تثبيت التحديث على نفس التطبيق...");
    match install_app(&provider, signed_app_path, |pct| {
        let mapped = 72 + ((pct as f64 * 0.27) as i32);
        emit_progress(
            progress_cb,
            send_ctx,
            mapped.clamp(72, 99),
            &format!("جاري التثبيت على الآيفون ({pct}%)..."),
        );
    })
    .await
    {
        Ok(()) => return Ok(()),
        Err(direct_err) => {
            if let Ok(proxy) = CoreDeviceProxy::connect(&provider).await {
                let rsd_port = proxy.tunnel_info().server_rsd_port;
                if let Ok(adapter) = proxy.create_software_tunnel() {
                    let mut handle = adapter.to_async_handle();
                    if let Ok(rsd_stream) = handle.connect(rsd_port).await {
                        if let Ok(mut rsd) = RsdHandshake::new(rsd_stream).await {
                            emit_progress(progress_cb, send_ctx, 72, "جاري التثبيت عبر CoreDevice...");
                            install_app_rsd(&mut handle, &mut rsd, signed_app_path, |pct| {
                                let mapped = 72 + ((pct as f64 * 0.27) as i32);
                                emit_progress(
                                    progress_cb,
                                    send_ctx,
                                    mapped.clamp(72, 99),
                                    &format!("جاري التثبيت على الآيفون ({pct}%)..."),
                                );
                            })
                            .await
                            .map_err(|e| format!("Lockdown: {direct_err} | CoreDevice RSD: {e}"))?;
                            return Ok(());
                        }
                    }
                }
            }
            Err(format!("Lockdown: {direct_err}"))
        }
    }
}

