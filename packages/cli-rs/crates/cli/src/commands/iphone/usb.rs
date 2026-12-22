//! Asks the OpenCode app on an iPhone for its status over USB. macOS's usbmuxd opens a TCP connection to a port on the
//! phone and hands the socket over. Mirrors `packages/util/src/usbmux.ts` and `packages/util/src/iphone.ts`.

use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

use serde::Deserialize;

pub const SOCKET: &str = "/var/run/usbmuxd";
/// `PhoneServer.port` in packages/iphone.
const PORT: u16 = 41434;
const HEADER: usize = 16;
const MAX_REPLY: usize = 1024 * 1024;
const TIMEOUT: Duration = Duration::from_secs(5);
const CONNECTION_REFUSED: u32 = 3;

const NO_ANSWER: &str = "The OpenCode app on the iPhone didn't answer. Reopen it and try again.";

/// `GET /status` from the iPhone app.
#[derive(Deserialize)]
pub struct Status {
    state: State,
    detail: Option<String>,
    model: Option<Model>,
    speed: Option<Speed>,
    thermal: String,
    memory: Option<u64>,
}

#[derive(Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "lowercase")]
enum State {
    Empty,
    Downloading,
    Loading,
    Ready,
    Failed,
}

#[derive(Deserialize)]
struct Model {
    id: String,
    name: String,
    context: u64,
}

#[derive(Deserialize)]
struct Speed {
    prefill: f64,
    decode: f64,
}

impl Status {
    pub fn report(&self) -> String {
        let state = match self.state {
            State::Empty => "empty",
            State::Downloading => "downloading",
            State::Loading => "loading",
            State::Ready => "ready",
            State::Failed => "failed",
        };
        let detail = self.detail.as_deref().filter(|detail| !detail.is_empty());
        let mut rows = vec![
            ("iPhone", "connected over USB".to_owned()),
            ("State", detail.map_or(state.to_owned(), |detail| format!("{state} ({detail})"))),
        ];
        if let Some(model) = &self.model {
            rows.push(("Model", format!("{}, {}k context", model.name, model.context / 1024)));
        }
        if let Some(speed) = &self.speed {
            rows.push(("Speed", format!("{} tok/s, reads {} tok/s", speed.decode.round(), speed.prefill.round())));
        }
        rows.push(("Thermal", self.thermal.clone()));
        if let Some(memory) = self.memory {
            #[expect(clippy::cast_precision_loss, reason = "a phone's memory is far below 2^53 bytes")]
            rows.push(("Memory", format!("{:.1} GB left for the app", memory as f64 / 1e9)));
        }
        if let Some(model) = self.model.as_ref().filter(|_| self.state == State::Ready) {
            rows.push(("Use it", format!("opencode run -m iphone/{} \"...\"", model.id)));
        }
        rows.iter().map(|(label, value)| format!("{label:<10}{value}\n")).collect()
    }
}

pub fn status(socket: &Path) -> Result<Status, String> {
    let mut phone = connect(socket)?;
    let mut response = Vec::new();
    phone
        .write_all(b"GET /status HTTP/1.1\r\nHost: iphone\r\nConnection: close\r\n\r\n")
        .and_then(|()| phone.take(MAX_REPLY as u64).read_to_end(&mut response))
        .map_err(|_| NO_ANSWER)?;
    let response = String::from_utf8_lossy(&response);
    let (head, body) = response.split_once("\r\n\r\n").ok_or(NO_ANSWER)?;
    if !head.starts_with("HTTP/1.1 200 ") {
        return Err("The iPhone app reported an error.".to_owned());
    }
    serde_json::from_str(body)
        .map_err(|_| "The iPhone app and this version of OpenCode don't match. Rebuild the app.".to_owned())
}

/// Connects to the app on the first iPhone attached by cable.
fn connect(socket: &Path) -> Result<UnixStream, String> {
    let (_, devices) = exchange(socket, "<key>MessageType</key><string>ListDevices</string>")?;
    let device = usb_device(&devices).ok_or("No iPhone is connected by USB. Plug it in and unlock it.")?;
    // usbmuxd reads the port as the integer its big-endian bytes make on a little-endian machine.
    let port = PORT.swap_bytes();
    let (phone, reply) = exchange(
        socket,
        &format!(
            "<key>MessageType</key><string>Connect</string><key>DeviceID</key><integer>{device}</integer>\
             <key>PortNumber</key><integer>{port}</integer>"
        ),
    )?;
    match value(&reply, "Number", "integer").and_then(|number| number.parse().ok()) {
        Some(0) => Ok(phone),
        Some(CONNECTION_REFUSED) => {
            Err("The iPhone is connected, but the OpenCode app isn't open on it. Open it and keep it on screen."
                .to_owned())
        }
        Some(code) => Err(format!("The iPhone refused the USB connection (usbmuxd {code}).")),
        None => Err("usbmuxd sent an unreadable reply.".to_owned()),
    }
}

/// A phone paired for Wi-Fi sync is listed a second time as a network device, which only answers over Wi-Fi.
fn usb_device(plist: &str) -> Option<u32> {
    plist
        .split("<key>Properties</key>")
        .skip(1)
        .find(|properties| value(properties, "ConnectionType", "string") == Some("USB"))
        .and_then(|properties| value(properties, "DeviceID", "integer")?.parse().ok())
}

fn value<'a>(plist: &'a str, key: &str, tag: &str) -> Option<&'a str> {
    let (_, rest) = plist.split_once(&format!("<key>{key}</key>"))?;
    rest.trim_start().strip_prefix(&format!("<{tag}>"))?.split_once(&format!("</{tag}>")).map(|(value, _)| value)
}

/// Sends one request on a new connection. After a successful Connect, the returned socket is the phone's.
fn exchange(socket: &Path, entries: &str) -> Result<(UnixStream, String), String> {
    let body = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>\
         <key>ClientVersionString</key><string>opencode</string><key>ProgName</key><string>opencode</string>\
         {entries}</dict></plist>"
    );
    let unavailable = |_| "Can't reach macOS's USB service (usbmuxd).".to_owned();
    let mut stream = UnixStream::connect(socket).map_err(unavailable)?;
    stream.set_read_timeout(Some(TIMEOUT)).map_err(unavailable)?;
    stream.set_write_timeout(Some(TIMEOUT)).map_err(unavailable)?;
    let size = u32::try_from(HEADER + body.len()).map_err(|_| "The request to usbmuxd is too long.")?;
    // The plist protocol (1), a plist message (8), and a tag that only matters when requests share a connection.
    let mut request: Vec<u8> = [size, 1, 8, 1].iter().flat_map(|word| word.to_le_bytes()).collect();
    request.extend_from_slice(body.as_bytes());
    stream.write_all(&request).map_err(unavailable)?;
    let mut header = [0; HEADER];
    stream.read_exact(&mut header).map_err(unavailable)?;
    let size = u32::from_le_bytes([header[0], header[1], header[2], header[3]]) as usize;
    if !(HEADER..=MAX_REPLY).contains(&size) {
        return Err("usbmuxd sent an unreadable reply.".to_owned());
    }
    let mut reply = vec![0; size - HEADER];
    stream.read_exact(&mut reply).map_err(unavailable)?;
    Ok((stream, String::from_utf8_lossy(&reply).into_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixListener;
    use std::path::PathBuf;
    use std::thread;

    fn device(id: u32, connection: &str) -> String {
        format!(
            "<dict><key>DeviceID</key><integer>{id}</integer><key>Properties</key><dict><key>ConnectionType</key>\
             <string>{connection}</string><key>DeviceID</key><integer>{id}</integer></dict></dict>"
        )
    }

    /// Speaks usbmuxd's side of the protocol: lists `devices`, answers a Connect to device 2 with `result`, then answers
    /// as the phone.
    fn usbmuxd(name: &str, devices: String, result: u32, response: &'static str) -> PathBuf {
        let path = std::env::temp_dir().join(format!("opencode-usb-{}-{name}", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let listener = UnixListener::bind(&path).unwrap();
        thread::spawn(move || {
            for stream in listener.incoming() {
                let mut stream = stream.unwrap();
                let mut header = [0; HEADER];
                stream.read_exact(&mut header).unwrap();
                let mut body = vec![0; u32::from_le_bytes(header[..4].try_into().unwrap()) as usize - HEADER];
                stream.read_exact(&mut body).unwrap();
                let request = String::from_utf8(body).unwrap();
                let connecting = request.contains("<string>Connect</string>");
                let reply = if connecting {
                    assert!(request.contains("<key>DeviceID</key><integer>2</integer>"));
                    // 41434 is 0xA1DA, sent with its bytes swapped.
                    assert!(request.contains(&format!("<key>PortNumber</key><integer>{}</integer>", 0xdaa1)));
                    format!("<key>Number</key><integer>{result}</integer>")
                } else {
                    format!("<key>DeviceList</key><array>{devices}</array>")
                };
                let size = u32::try_from(HEADER + reply.len()).unwrap();
                stream.write_all(&size.to_le_bytes()).unwrap();
                stream.write_all(&[0; HEADER - 4]).unwrap();
                stream.write_all(reply.as_bytes()).unwrap();
                if connecting && result == 0 {
                    let mut request = [0; 1024];
                    let read = stream.read(&mut request).unwrap();
                    assert!(request[..read].starts_with(b"GET /status HTTP/1.1\r\n"));
                    stream.write_all(response.as_bytes()).unwrap();
                }
            }
        });
        path
    }

    #[test]
    fn reports_the_model_on_the_phone_attached_by_cable() {
        let socket = usbmuxd(
            "ready",
            device(3, "Network") + &device(2, "USB"),
            0,
            concat!(
                "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n",
                r#"{"memory":1540000000,"model":{"context":65536,"family":"gemma","id":"e4b","name":"E4B","output":4096},"#,
                r#""speed":{"decode":54.04,"prefill":152.5},"state":"ready","thermal":"cool"}"#
            ),
        );
        assert_eq!(
            status(&socket).unwrap_or_else(|error| panic!("{error}")).report(),
            "iPhone    connected over USB\n\
             State     ready\n\
             Model     E4B, 64k context\n\
             Speed     54 tok/s, reads 153 tok/s\n\
             Thermal   cool\n\
             Memory    1.5 GB left for the app\n\
             Use it    opencode run -m iphone/e4b \"...\"\n"
        );
    }

    #[test]
    fn says_why_the_phone_cannot_be_reached() {
        let reason = |socket: PathBuf| status(&socket).err().unwrap();
        assert!(reason(usbmuxd("wifi", device(3, "Network"), 0, "")).contains("Plug it in"));
        assert!(reason(usbmuxd("closed", device(2, "USB"), 3, "")).contains("isn't open"));
        assert!(reason(usbmuxd("silent", device(2, "USB"), 0, "")).contains("didn't answer"));
        assert!(reason(std::env::temp_dir().join("opencode-usb-missing")).contains("USB service"));
    }
}
