//! Run once on the Mac with the iPhone on USB. Writes the pairing file that lets
//! the app re-arm the phone later with no Mac.
//!
//!     pair <output.plist> [udid]

use idevice::remote_pairing::{RemotePairingLockdownService, RpPairingFile};
use idevice::usbmuxd::{UsbmuxdAddr, UsbmuxdConnection};
use idevice::IdeviceService;

#[tokio::main]
async fn main() {
    if let Err(e) = run().await {
        eprintln!("pairing failed: {e}");
        std::process::exit(1);
    }
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let out = args.next().ok_or("usage: pair <output.plist> [udid]")?;
    let udid = args.next();

    let mut mux = UsbmuxdConnection::default().await?;
    let device = mux
        .get_devices()
        .await?
        .into_iter()
        .find(|d| udid.as_deref().map_or(true, |u| d.udid == u))
        .ok_or("no iPhone found over USB")?;
    let provider = device.to_provider(UsbmuxdAddr::default(), "auto-chat");

    let service = RemotePairingLockdownService::connect(&provider).await?;
    let mut client = service.into_client("auto-chat")?;
    let mut file = RpPairingFile::generate("auto-chat");
    // USB is already trusted, so no PIN is asked for.
    client.connect(&mut file, || async { "000000".to_string() }).await?;
    file.write_to_file(&out).await?;
    println!("paired");
    Ok(())
}
