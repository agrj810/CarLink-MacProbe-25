#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$root/.local/carlink-direct"
upstream="$work/upstream"
revision=5bedbd0713d6262c6f58cdbb75e31c2aaca2b598
manifest="$root/Native/CarLinkDirect/Cargo.toml"

if [[ ! -f "$upstream/rust/oxp-clink/Cargo.toml" ]]; then
    mkdir -p "$upstream"
    git -C "$upstream" init -q
    git -C "$upstream" fetch -q --depth=1 https://github.com/OpenXPlay/OpenXPlay-Stream.git "$revision"
    git -C "$upstream" checkout -q --detach FETCH_HEAD
fi
[[ "$(git -C "$upstream" rev-parse HEAD)" == "$revision" ]]

# 1) The upstream raw TCP connector supplies sockaddr_in.sin_len on macOS.
#    iOS uses the same Darwin socket layout.
python3 - "$upstream/rust/oxp-clink/src/bound_socket.rs" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
original = '#[cfg(target_os = "macos")]'
patched = '#[cfg(target_vendor = "apple")]'
if original in source:
    assert source.count(original) == 1
    path.write_text(source.replace(original, patched))
else:
    assert patched in source
PY

# 2) CarMode-only `cm_link_request_receiver_home` support (not in upstream 5bedbd):
#    - Shared.receiver_home AtomicBool
#    - ClinkSession::request_receiver_home() (only while playing)
#    - run_inner sends control/1/7 body [0x08,0x02] (kind 2) when flagged
#    - ClinkOutput::request_receiver_home() bridge
python3 - "$upstream/rust/oxp-clink/src/session.rs" "$upstream/rust/oxp-clink/src/output.rs" <<'PY'
from pathlib import Path
import sys

session = Path(sys.argv[1])
source = session.read_text()
if "receiver_home" not in source:
    old = "    stop_requested: AtomicBool,\n    sequence: AtomicU32,"
    new = "    stop_requested: AtomicBool,\n    receiver_home: AtomicBool,\n    sequence: AtomicU32,"
    assert source.count(old) == 1
    source = source.replace(old, new)

    old = "                stop_requested: AtomicBool::new(false),\n                sequence: AtomicU32::new(10),"
    new = "                stop_requested: AtomicBool::new(false),\n                receiver_home: AtomicBool::new(false),\n                sequence: AtomicU32::new(10),"
    assert source.count(old) == 1
    source = source.replace(old, new)

    old = "    fn dial(&self, port: u16) -> Result<Arc<dyn ClinkStream>> {"
    new = """    pub fn request_receiver_home(&self) -> bool {
        if !self.is_playing() {
            return false;
        }
        self.shared.receiver_home.store(true, Ordering::Release);
        true
    }
    fn dial(&self, port: u16) -> Result<Arc<dyn ClinkStream>> {"""
    assert source.count(old) == 1
    source = source.replace(old, new)

    old = """            owner.update_microphone()?;
            if self.is_playing() {
                started_playing = true;
            }"""
    new = """            if self.shared.receiver_home.swap(false, Ordering::AcqRel)
                && owner.sockets.contains_key(&ports.control)
            {
                if let Err(error) = owner.send(ports.control, 1, 7, &[0x08, 0x02], 2, None, 1) {
                    self.listener.error(&format!("receiver_home send_failed: {error}"));
                }
            }
            owner.update_microphone()?;
            if self.is_playing() {
                started_playing = true;
            }"""
    assert source.count(old) == 1
    source = source.replace(old, new)
    session.write_text(source)

output = Path(sys.argv[2])
source = output.read_text()
if "fn request_receiver_home" not in source:
    old = "impl Drop for ClinkOutput {"
    new = """impl ClinkOutput {
    pub fn request_receiver_home(&self) -> bool {
        let run = self.current.lock().unwrap().clone();
        let Some(run) = run else {
            return false;
        };
        let session = run.session.lock().unwrap().clone();
        let Some(session) = session else {
            return false;
        };
        session.request_receiver_home()
    }
}
impl Drop for ClinkOutput {"""
    assert source.count(old) == 1
    output.write_text(source.replace(old, new))
PY

# 3) Stability: tolerate silent CarLink links and missing voice ACKs.
#    - 30 s heartbeat timeout (was 15 s; long quiet periods on real head units dropped the session)
#    - Voice tail/stop ACK timeout is logged as diagnostic instead of killing the whole session
python3 - "$upstream/rust/oxp-clink/src/session.rs" <<'PYSESSION'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()

if "const HEARTBEAT_TIMEOUT" not in source:
    old = "const RECEIVE_TIMEOUT: Duration = Duration::from_secs(15);\n"
    new = ("const RECEIVE_TIMEOUT: Duration = Duration::from_secs(15);\n"
           "const HEARTBEAT_TIMEOUT: Duration = Duration::from_secs(30);\n")
    assert source.count(old) == 1
    source = source.replace(old, new)

old = 'require(elapsed <= RECEIVE_TIMEOUT, "heartbeat_timeout")?;'
new = 'require(elapsed <= HEARTBEAT_TIMEOUT, "heartbeat_timeout")?;'
if old in source:
    assert source.count(old) == 1
    source = source.replace(old, new)
else:
    assert new in source

old = """                        Err(mpsc::RecvTimeoutError::Timeout) => {
                            require(Instant::now() < deadline, "audio_ack_timeout")?
                        }"""
new = """                        Err(mpsc::RecvTimeoutError::Timeout) => {
                            if Instant::now() >= deadline {
                                self.listener.diagnostic(&format!(
                                    "audio_ack_timeout ignored: service={service} category={category} method={method} seq={seq}"
                                ));
                                break;
                            }
                        }"""
if old in source:
    assert source.count(old) == 1
    source = source.replace(old, new)
else:
    assert new in source

# Adapt upstream unit test to the longer heartbeat window.
old = "                .update_link(&mut health, start + Duration::from_secs(16), received)"
new = "                .update_link(&mut health, start + Duration::from_secs(31), received)"
if old in source:
    assert source.count(old) == 1
    source = source.replace(old, new)

path.write_text(source)
PYSESSION

export CARGO_TARGET_DIR="$work/target"
cargo build --release --manifest-path "$manifest" --target aarch64-apple-ios
cat > "$work/output.xcconfig.tmp" <<'XCCONFIG'
CARLINK_DIRECT_SWIFT_FLAGS[sdk=iphoneos*] = CARLINK_DIRECT
CARLINK_DIRECT_LINK_FLAGS[sdk=iphoneos*] = "$(SRCROOT)/.local/carlink-direct/target/aarch64-apple-ios/release/libcarmode_link.a" -Wl,-u,_cm_link_request_receiver_home -lresolv -liconv -framework Security -framework SystemConfiguration
XCCONFIG
mv "$work/output.xcconfig.tmp" "$work/output.xcconfig"
