//! The display stream. The phone silently drops synthetic touches and key
//! presses unless a CoreDevice media stream is running, so one is kept open for
//! as long as we serve. The video itself is thrown away.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use idevice::core_device::{
    build_frame_ack, build_liveness, build_rctl, build_screen_audio_offer, build_screen_video_offer,
    build_start_audio_parameters, build_start_video_parameters, is_rtcp, CallInfoBlob, DisplayServiceClient,
    ReportBlock, RtpPacket, SenderReport,
};
use idevice::tcp::handle::{AdapterHandle, UdpSocketHandle};
use idevice::{rsd::RsdHandshake, ReadWrite, RsdService};
use tokio::task::JoinHandle;
use uuid::Uuid;

use crate::device::{fail, within};

/// The phone ends a stream after the hour we ask for, so replace it before then.
const MAX_AGE: Duration = Duration::from_secs(50 * 60);
/// Nothing at all from the phone for this long means the stream has stopped.
const MAX_SILENCE: Duration = Duration::from_secs(60);
const CNAME: &str = "auto-chat";

pub struct Stream {
    service: DisplayServiceClient<Box<dyn ReadWrite>>,
    drain: JoinHandle<()>,
    heard: Arc<Mutex<Instant>>,
    started: Instant,
}

impl Drop for Stream {
    fn drop(&mut self) {
        self.drain.abort();
    }
}

fn random() -> u32 {
    Uuid::new_v4().as_u128() as u32
}

impl Stream {
    pub async fn start(adapter: &mut AdapterHandle, rsd: &mut RsdHandshake) -> Result<Self, String> {
        let mut service = DisplayServiceClient::<Box<dyn ReadWrite>>::connect_rsd(adapter, rsd)
            .await
            .map_err(fail("display service"))?;
        let features = match within(3, "media support", service.get_media_support_info()).await {
            Ok(info) => {
                eprintln!("media support: {info:?}");
                supported_features(&info).unwrap_or(0)
            }
            Err(why) => {
                eprintln!("{why}");
                0
            }
        };
        let audio = adapter.bind_udp(0).await.map_err(fail("media socket"))?;
        let video = adapter.bind_udp(0).await.map_err(fail("media socket"))?;
        let (ours, theirs) = (adapter.host_ip().to_string(), adapter.peer_ip().to_string());
        let session = Uuid::new_v4();
        let ssrc = random();
        let caller = CallInfoBlob {
            call_id: random(),
            client_version: 1,
            device_type: "Mac".into(),
            framework_version: "1.0".into(),
            os_version: "14.0".into(),
            device_name: Some(CNAME.into()),
            audio_device_uid: None,
        };

        // A stream left over from a killed run makes the first try fail, so try twice.
        let mut failure = String::new();
        for attempt in 0..2 {
            if attempt > 0 {
                let _ = within(3, "stop stream", service.stop_media_stream()).await;
            }
            // Audio goes first: it sets up the session the video stream joins.
            let offer = build_screen_audio_offer(&Uuid::new_v4().to_string(), &caller).map_err(fail("audio offer"))?;
            let port = audio.local_port();
            let parameters = build_start_audio_parameters(&ours, port, &theirs, port, offer, features, session);
            if let Err(why) = within(5, "audio stream", service.start_media_stream(parameters)).await {
                eprintln!("{why}");
            }
            let offer =
                build_screen_video_offer(&Uuid::new_v4().to_string(), &caller, ssrc).map_err(fail("video offer"))?;
            let port = video.local_port();
            let parameters = build_start_video_parameters(&ours, port, &theirs, port, offer, features, 1, session);
            match within(8, "video stream", service.start_media_stream(parameters)).await {
                Ok(_) => {
                    let heard = Arc::new(Mutex::new(Instant::now()));
                    let drain = tokio::spawn(drain(video, audio, ssrc, heard.clone()));
                    return Ok(Self {
                        service,
                        drain,
                        heard,
                        started: Instant::now(),
                    });
                }
                Err(why) => failure = why,
            }
        }
        Err(failure)
    }

    /// True once the tunnel under the stream has gone.
    pub fn dead(&self) -> bool {
        self.drain.is_finished()
    }

    /// True when the stream should be replaced before relying on it.
    pub fn stale(&self) -> bool {
        let silent = self.heard.lock().map(|at| at.elapsed()).unwrap_or(MAX_SILENCE);
        self.dead() || self.started.elapsed() > MAX_AGE || silent > MAX_SILENCE
    }

    pub async fn stop(mut self) {
        let _ = within(3, "stop stream", self.service.stop_media_stream()).await;
    }
}

/// What has arrived on one socket, for the receiver reports.
#[derive(Default)]
struct Received {
    from_port: Option<u16>,
    source: u32,
    highest: u16,
    packets: u16,
    last_report: u32,
}

impl Received {
    /// Takes a datagram; returns the frame's timestamp if it finished a frame.
    fn take(&mut self, port: u16, data: &[u8]) -> Option<u32> {
        self.from_port = Some(port);
        if is_rtcp(data) {
            if let Some(report) = SenderReport::parse_first(data) {
                self.last_report = report.ntp_middle;
            }
            return None;
        }
        let packet = RtpPacket::parse(data)?;
        self.source = packet.ssrc;
        self.highest = packet.sequence_number;
        self.packets = self.packets.wrapping_add(1);
        packet.marker.then_some(packet.timestamp)
    }
}

/// Reads and discards the media, and answers often enough that the phone keeps sending.
async fn drain(video: UdpSocketHandle, audio: UdpSocketHandle, ssrc: u32, heard: Arc<Mutex<Instant>>) {
    let sockets = [video, audio];
    let mut received = [Received::default(), Received::default()];
    let mut tick = tokio::time::interval(Duration::from_secs(1));
    let start = Instant::now();
    loop {
        let (which, datagram) = tokio::select! {
            datagram = sockets[0].recv() => (0, Some(datagram)),
            datagram = sockets[1].recv() => (1, Some(datagram)),
            _ = tick.tick() => (0, None),
        };
        match datagram {
            Some(Ok(datagram)) => {
                if let Ok(mut at) = heard.lock() {
                    *at = Instant::now();
                }
                let finished = received[which].take(datagram.source_port, &datagram.data);
                if let (0, Some(timestamp)) = (which, finished) {
                    let ack = build_frame_ack(ssrc, timestamp);
                    let _ = sockets[0].send_to(datagram.source_port, ack).await;
                }
            }
            Some(Err(e)) => {
                eprintln!("display stream ended: {e}");
                return;
            }
            None => {
                for (socket, state) in sockets.iter().zip(&received) {
                    let Some(port) = state.from_port else { continue };
                    let block = ReportBlock {
                        source_ssrc: state.source,
                        highest_seq: state.highest.into(),
                        lsr: state.last_report,
                        ..Default::default()
                    };
                    let mut report = build_liveness(ssrc, CNAME, &[block]);
                    let clock = start.elapsed().as_millis() as u16;
                    report.extend(build_rctl(ssrc, clock, state.packets, state.highest));
                    let _ = socket.send_to(port, report).await;
                }
            }
        }
    }
}

/// The feature bits the phone says it supports, wherever the reply keeps them.
fn supported_features(info: &plist::Value) -> Option<u64> {
    match info {
        plist::Value::Dictionary(entries) => entries
            .iter()
            .find_map(|(key, value)| {
                key.to_ascii_lowercase()
                    .ends_with("supportedfeatures")
                    .then(|| number(value))
                    .flatten()
            })
            .or_else(|| entries.values().find_map(supported_features)),
        plist::Value::Array(values) => values.iter().find_map(supported_features),
        _ => None,
    }
}

/// An integer, or one wrapped as {"rawValue": n}.
fn number(value: &plist::Value) -> Option<u64> {
    value
        .as_unsigned_integer()
        .or_else(|| value.as_dictionary()?.get("rawValue")?.as_unsigned_integer())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_feature_bits_or_nothing() {
        let mut wrapped = plist::Dictionary::new();
        wrapped.insert("rawValue".into(), 5u64.into());
        let mut inner = plist::Dictionary::new();
        inner.insert("supportedFeatures".into(), wrapped.into());
        let mut outer = plist::Dictionary::new();
        outer.insert("info".into(), inner.into());
        assert_eq!(supported_features(&outer.into()), Some(5));
        assert_eq!(supported_features(&plist::Value::Boolean(true)), None);
    }

    #[test]
    fn a_marker_packet_finishes_a_frame() {
        let mut received = Received::default();
        let packet = [0x80, 0x80 | 100, 0, 7, 0, 0, 0, 9, 0, 0, 0, 3, 1];
        assert_eq!(received.take(5000, &packet), Some(9));
        assert_eq!(
            (received.from_port, received.source, received.highest, received.packets),
            (Some(5000), 3, 7, 1)
        );
    }
}
