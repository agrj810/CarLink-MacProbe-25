// carmode_link — CarMode 5.0 `cm_link_*` C ABI 复刻（基于 CarWithin/OpenXPlay-Stream oxp-clink）。
//
// 与 CarWithin 自带 `cw_clink_*` 相比，这里保留 CarMode 的 8 个导出符号，并补齐其三条额外能力：
//   * cm_link_music                手机侧音乐 AAC 音频帧送入 CarLink media 音频通道
//   * cm_link_cancel               取消配对等待并关闭当前会话
//   * cm_link_request_receiver_home 请求车机 CarLink 接收端返回主页（协议 control/1/7, body 08 02）
// 事件不再轮询，而是通过 cm_link_open 传入的 (token, json) 回调推送给 Swift。
use oxp_clink::{
    protocol::AuthIdentity,
    session::SessionOptions,
    ClinkAddresses, ClinkListener, ClinkOutput, ClinkState, PinProvider, Result, StaticClinkLink,
    TrustStore,
};
use oxp_core::model::{
    AudioCodec, AudioFormat, AudioPacket, AudioRole, ControlEvent, MicRequest, Origin,
    OutputCapabilities, OutputSink, OutputStats, SessionPhase, SessionState, VideoCodec,
    VideoFormat, VideoFrame,
};
use serde_json::{json, Value};
use std::{
    ffi::{c_char, CStr, CString},
    fs::{self, OpenOptions},
    io::{self, Write},
    net::Ipv4Addr,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    slice,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Condvar, Mutex,
    },
    time::Duration,
};

const SESSION_ID: i64 = 1;
const DEFAULT_AUTH_PORT: u16 = 57209;
const MAX_FORMAT_BYTES: usize = 140_001;
const MAX_MUSIC_BYTES: usize = 8184;

type EventCallback = extern "C" fn(u64, *const c_char);

pub struct Session {
    output: ClinkOutput,
    client: Arc<Client>,
}

#[derive(Default)]
struct Pairing {
    pending: bool,
    cancelled: bool,
    reply_token: u64,
    reply: Option<String>,
}

struct Client {
    token: u64,
    callback: EventCallback,
    pairing: Mutex<Pairing>,
    reply_ready: Condvar,
    next_reply_token: AtomicU64,
}

impl Client {
    fn new(token: u64, callback: EventCallback) -> Self {
        Self {
            token,
            callback,
            pairing: Mutex::new(Pairing::default()),
            reply_ready: Condvar::new(),
            next_reply_token: AtomicU64::new(1),
        }
    }

    fn emit(&self, value: Value) {
        let text = value.to_string();
        if let Ok(message) = CString::new(text) {
            (self.callback)(self.token, message.as_ptr());
        }
    }

    fn ask(&self, kind: &str) -> Option<String> {
        let reply_token = self.next_reply_token.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
        let mut pairing = self.pairing.lock().unwrap();
        if pairing.cancelled {
            return None;
        }
        pairing.pending = true;
        pairing.reply_token = reply_token;
        pairing.reply = None;
        self.emit(json!({"type": kind, "token": reply_token}));
        let (mut pairing, _) = self
            .reply_ready
            .wait_timeout_while(pairing, Duration::from_secs(120), |p| {
                p.reply.is_none() && !p.cancelled
            })
            .unwrap();
        pairing.pending = false;
        pairing.reply.take()
    }

    fn cancel_pairing(&self) {
        let mut pairing = self.pairing.lock().unwrap();
        pairing.cancelled = true;
        self.reply_ready.notify_all();
    }
}

impl PinProvider for Client {
    fn request_pin(&self, _: &str) -> Option<String> {
        self.ask("pin")
            .filter(|s| s.len() == 6 && s.bytes().all(|b| b.is_ascii_digit()))
    }

    fn confirm_pairing(&self, _: &str) -> bool {
        self.ask("confirm").as_deref() == Some("approve")
    }

    fn pin_incorrect(&self, _: &str) {
        self.emit(json!({"type": "pin-incorrect"}));
    }

    fn cancel(&self) {
        self.cancel_pairing();
    }
}

impl ClinkListener for Client {
    fn state(&self, state: ClinkState) {
        self.emit(json!({"type": "state", "value": format!("{state:?}")}));
    }

    fn error(&self, error: &str) {
        let message: String = error.chars().take(240).collect();
        self.emit(json!({"type": "error", "message": message}));
    }

    fn diagnostic(&self, message: &str) {
        let message: String = message.chars().take(240).collect();
        self.emit(json!({"type": "diagnostic", "message": message}));
    }
}

impl OutputSink for Client {
    fn capabilities(&self, _: OutputCapabilities) {}
    fn stats(&self, _: OutputStats) {}
    fn request_restart(&self, _: Origin) {
        self.emit(json!({"type": "keyframe"}));
    }

    fn control(&self, event: ControlEvent) {
        match event {
            ControlEvent::Touch {
                screen: 0,
                contacts,
                ..
            } => self.emit(json!({
                "type": "touch",
                "points": contacts.iter().filter(|p| p.pressed)
                    .map(|p| json!([p.id, p.x, p.y])).collect::<Vec<_>>(),
            })),
            ControlEvent::Key {
                code, down: true, ..
            } => {
                self.emit(json!({"type": "key", "code": code.wire_code()}));
            }
            ControlEvent::KeyFrameRequest { screen: 0, .. } => {
                self.emit(json!({"type": "keyframe"}));
            }
            ControlEvent::MicPacket { stream, data, .. } => {
                use std::fmt::Write as _;
                let mut hex = String::with_capacity(data.len() * 2);
                for byte in data.iter() {
                    let _ = write!(hex, "{byte:02x}");
                }
                self.emit(json!({"type": "mic", "stream": stream, "data": hex}));
            }
            _ => {}
        }
    }
}

struct FileTrust(PathBuf);

fn read(path: &Path) -> io::Result<Option<Vec<u8>>> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn write(path: &Path, data: &[u8]) -> io::Result<()> {
    let stage = path.with_extension("tmp");
    let mut file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&stage)?;
    file.write_all(data)?;
    file.sync_all()?;
    fs::rename(stage, path)
}

impl FileTrust {
    fn peer(&self, id: &str) -> Result<PathBuf> {
        if let Ok(address) = id.parse::<Ipv4Addr>() {
            return Ok(self.0.join(format!("peer-{address}.bin")));
        }
        let mut hex = String::with_capacity(id.len() * 2);
        for byte in id.as_bytes() {
            hex.push_str(&format!("{byte:02x}"));
        }
        if hex.is_empty() {
            hex.push_str("unknown");
        }
        Ok(self.0.join(format!("peer-{hex}.bin")))
    }
}

impl TrustStore for FileTrust {
    fn load_identity(&self) -> Result<Option<AuthIdentity>> {
        let Some(bytes) = read(&self.0.join("identity.bin"))? else {
            return Ok(None);
        };
        let length = usize::from(*bytes.first().ok_or("Missing CarLink identity")?);
        let private = bytes.get(1..1 + length).ok_or("Invalid CarLink identity")?;
        Ok(Some(AuthIdentity::new(private, &bytes[1 + length..])?))
    }

    fn save_identity(&self, identity: &AuthIdentity) -> Result<()> {
        let private = identity.pkcs8()?;
        let mut bytes = vec![u8::try_from(private.len())?];
        bytes.extend(private);
        bytes.extend(identity.public_key());
        Ok(write(&self.0.join("identity.bin"), &bytes)?)
    }

    fn load_peer_key(&self, id: &str) -> Result<Option<Vec<u8>>> {
        Ok(read(&self.peer(id)?)?)
    }

    fn save_peer_key(&self, id: &str, key: &[u8]) -> Result<()> {
        Ok(write(&self.peer(id)?, key)?)
    }

    fn forget_peer(&self, id: &str) -> Result<()> {
        match fs::remove_file(self.peer(id)?) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            result => Ok(result?),
        }
    }
}

fn start(
    local: &str,
    peer: &str,
    port: u16,
    peer_id: &str,
    device_id: &str,
    directory: &Path,
    token: u64,
    callback: EventCallback,
) -> Result<Session> {
    fs::create_dir_all(directory)?;
    let local_ipv4: Ipv4Addr = local.parse()?;
    let head_unit_ipv4: Ipv4Addr = peer.parse()?;
    let mut addresses = ClinkAddresses::new(head_unit_ipv4, local_ipv4);
    if port != 0 {
        addresses.auth_port = port;
    } else {
        addresses.auth_port = DEFAULT_AUTH_PORT;
    }
    if peer_id.is_empty() {
        return Err("invalid_peer_id".into());
    }
    addresses.head_unit_id = peer_id.to_string();

    let client = Arc::new(Client::new(token, callback));
    let link = Arc::new(StaticClinkLink(addresses));
    let options = SessionOptions {
        device_id: device_id.to_string(),
        device_name: device_id.to_string(),
        output_id: "carmode".into(),
        ..Default::default()
    };
    let output = ClinkOutput::new(link, client.clone(), Arc::new(FileTrust(directory.into())))?
        .with_options(options)?
        .with_listener(client.clone());
    output.open(client.clone())?;
    output.on_session(&SessionState {
        id: SESSION_ID,
        phase: SessionPhase::Active,
        reason: None,
    });
    // CarMode 在 open 时注册 stream 0 的媒体音频格式：AAC-LC / 48 kHz / 双声道 / AudioSpecificConfig 11 90。
    let audio_config: Arc<[u8]> = Arc::from([0x11u8, 0x90u8].as_slice());
    output.on_audio_format(
        0,
        Some(Arc::new(AudioFormat {
            stream: 0,
            role: AudioRole::Media,
            codec: AudioCodec::AacLc,
            sample_rate: 48_000,
            channels: 2,
            config: Some(audio_config),
        })),
    );
    Ok(Session { output, client })
}

fn c_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok().map(str::to_owned)
}

#[no_mangle]
pub unsafe extern "C" fn cm_link_open(
    local: *const c_char,
    peer: *const c_char,
    port: u16,
    peer_id: *const c_char,
    device_id: *const c_char,
    directory: *const c_char,
    token: u64,
    callback: EventCallback,
) -> *mut Session {
    let session = (|| {
        let local = c_string(local)?;
        let peer = c_string(peer)?;
        let peer_id = c_string(peer_id)?;
        let device_id = c_string(device_id)?;
        let directory = c_string(directory)?;
        start(
            &local,
            &peer,
            port,
            &peer_id,
            &device_id,
            Path::new(&directory),
            token,
            callback,
        )
        .ok()
    })();
    session.map_or(std::ptr::null_mut(), |session| {
        Box::into_raw(Box::new(session))
    })
}

#[no_mangle]
pub unsafe extern "C" fn cm_link_format(
    session: &Session,
    config: *const u8,
    length: usize,
) -> bool {
    if length == 0 {
        session.output.on_video_format(0, None);
        return true;
    }
    if config.is_null() || length > MAX_FORMAT_BYTES {
        return false;
    }
    let bytes = slice::from_raw_parts(config, length);
    match VideoFormat::create(0, VideoCodec::H264, Arc::from(bytes), None) {
        Ok(format) => {
            session.output.on_video_format(0, Some(Arc::new(format)));
            true
        }
        Err(_) => false,
    }
}

#[no_mangle]
pub unsafe extern "C" fn cm_link_video(
    session: &Session,
    bytes: *const u8,
    length: usize,
    pts_ms: i64,
    key: bool,
) {
    if bytes.is_null() || length == 0 || length > 16 * 1024 * 1024 - 1 {
        return;
    }
    session.output.on_video_frame(VideoFrame {
        data: Arc::from(slice::from_raw_parts(bytes, length)),
        screen: 0,
        session: SESSION_ID,
        pts_us: pts_ms.saturating_mul(1000),
        key_frame: key,
        received_at_nanos: oxp_core::monotonic_nanos(),
    });
}

/// CarMode 独有：手机侧音乐（AAC）音频帧 -> CarLink media 音频通道（stream 0，pts 单位微秒）。
/// 原版 `CarLinkMusic` 传入的已经是 `uptime µs + packet * 1024000000 / 48000`，与视频的 µs 时钟一致。
#[no_mangle]
pub unsafe extern "C" fn cm_link_music(
    session: &Session,
    bytes: *const u8,
    length: usize,
    pts_us: i64,
) {
    if bytes.is_null() || length == 0 || length > MAX_MUSIC_BYTES {
        return;
    }
    session.output.on_audio_packet(AudioPacket {
        stream: 0,
        session: SESSION_ID,
        data: Arc::from(slice::from_raw_parts(bytes, length)),
        pts_us: pts_us.max(0),
    });
}

#[no_mangle]
pub unsafe extern "C" fn cm_link_reply(session: &Session, token: u64, value: *const c_char) {
    let Some(value) = c_string(value) else {
        return;
    };
    let mut pairing = session.client.pairing.lock().unwrap();
    if pairing.pending
        && !pairing.cancelled
        && pairing.reply_token == token
        && pairing.reply.is_none()
    {
        pairing.reply = Some(value);
        session.client.reply_ready.notify_all();
    }
}

/// CarMode 独有：取消正在等待的配对输入，并关闭当前 CarLink 会话。
#[no_mangle]
pub extern "C" fn cm_link_cancel(session: &Session) {
    session.client.cancel_pairing();
    session.output.close();
}

/// CarMode 独有：请求车机 CarLink 接收端回到主页（仅播放中有效）。
#[no_mangle]
pub extern "C" fn cm_link_request_receiver_home(session: &Session) -> bool {
    session.output.request_receiver_home()
}

/// 扩展 ABI：配置 CarLink 语音/通话输出通道（PCM S16LE，推荐 16000 Hz 单声道）。
#[no_mangle]
pub extern "C" fn cm_link_voice_config(
    session: &Session,
    stream: u32,
    sample_rate: u32,
    channels: u8,
) -> bool {
    if stream == 0
        || !(8_000..=48_000).contains(&sample_rate)
        || !(1..=2).contains(&channels)
        || sample_rate % 50 != 0
    {
        return false;
    }
    session.output.on_audio_format(
        stream,
        Some(Arc::new(AudioFormat {
            stream,
            role: AudioRole::Telephony,
            codec: AudioCodec::PcmS16le,
            sample_rate,
            channels: u32::from(channels),
            config: None,
        })),
    );
    true
}

#[no_mangle]
pub extern "C" fn cm_link_voice_stop(session: &Session, stream: u32) {
    session.output.on_audio_format(stream, None);
}

/// 扩展 ABI：把手机侧通话/语音 PCM 帧送入 CarLink 语音通道。
#[no_mangle]
pub unsafe extern "C" fn cm_link_voice_packet(
    session: &Session,
    stream: u32,
    bytes: *const u8,
    length: usize,
    pts_ms: i64,
) {
    if stream == 0 || bytes.is_null() || length == 0 || length > 192_000 {
        return;
    }
    session.output.on_audio_packet(AudioPacket {
        stream,
        session: SESSION_ID,
        data: Arc::from(slice::from_raw_parts(bytes, length)),
        pts_us: pts_ms.saturating_mul(1000),
    });
}

/// 扩展 ABI：向车机请求/释放麦克风采集流；车机 PCM 帧通过 `mic` 事件回传。
#[no_mangle]
pub extern "C" fn cm_link_microphone(
    session: &Session,
    stream: u32,
    enabled: bool,
    sample_rate: u32,
    channels: u8,
) -> bool {
    if !enabled {
        session.output.on_microphone(stream, None);
        return true;
    }
    if stream == 0
        || !(8_000..=48_000).contains(&sample_rate)
        || !(1..=2).contains(&channels)
        || sample_rate % 50 != 0
    {
        return false;
    }
    session.output.on_microphone(
        stream,
        Some(MicRequest {
            stream,
            codec: AudioCodec::PcmS16le,
            sample_rate,
            channels: u32::from(channels),
            frame_ms: 20,
        }),
    );
    true
}

#[no_mangle]
pub unsafe extern "C" fn cm_link_free(session: *mut Session) {
    if session.is_null() {
        return;
    }
    drop(Box::from_raw(session));
}
