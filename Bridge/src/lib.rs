//! Re-arms the phone after a restart by mounting Apple's Developer Disk Image,
//! from the phone itself. `ddi` is the image's whole `Restore` folder; which
//! files are in it, and how this iOS wants them, is read at run time. LocalDevVPN makes the phone's own debug service
//! reachable at 10.7.0.1, and a pairing file (made once by `pair`) signs us in.

use std::ffi::{c_char, CStr, CString};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::Path;
use std::time::Duration;

use idevice::provider::RsdProvider;
use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket,
};
use idevice::services::cryptexd::{self, Cryptex1Assets};
use idevice::services::lockdown::LockdownClient;
use idevice::services::mobile_image_mounter::ImageMounter;
use idevice::{rsd::RsdHandshake, tcp::handle::AdapterHandle, RsdService};
use tokio::net::TcpStream;

const TUNNEL: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 7, 0, 1)), 49152);

type Result<T> = std::result::Result<T, String>;

fn fail<E: std::fmt::Display>(step: &'static str) -> impl FnOnce(E) -> String {
    move |e| format!("{step}: {e}")
}

async fn dial(addr: SocketAddr) -> Result<TcpStream> {
    tokio::time::timeout(Duration::from_secs(8), TcpStream::connect(addr))
        .await
        .map_err(|_| "tunnel: LocalDevVPN is not connected".to_string())?
        .map_err(fail("tunnel"))
}

/// Returns "mounted" or "already".
async fn arm(pairing: &Path, ddi: &Path) -> Result<&'static str> {
    let mut pairing = RpPairingFile::read_from_file(pairing).await.map_err(fail("pairing file"))?;
    let stream = dial(TUNNEL).await?;
    let mut remote = RemotePairingClient::new(RpPairingSocket::new(stream), "auto-chat");
    remote.attempt_pair_verify().await.map_err(fail("pairing"))?;
    remote.validate_pairing(&mut pairing).await.map_err(fail("pairing"))?;

    let port = remote.create_tcp_listener().await.map_err(fail("tunnel listener"))?;
    let stream = dial(SocketAddr::new(TUNNEL.ip(), port)).await?;
    let tunnel = connect_tls_psk_tunnel_native(stream, remote.encryption_key())
        .await
        .map_err(fail("secure tunnel"))?;
    let client: IpAddr = tunnel.info.client_address.parse().map_err(fail("tunnel address"))?;
    let server: IpAddr = tunnel.info.server_address.parse().map_err(fail("tunnel address"))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;
    let mut adapter = idevice::tcp::adapter::Adapter::new(Box::new(tunnel.into_inner()), client, server);
    adapter.set_mss(mtu.min(8192) - 60);
    let mut adapter = adapter.to_async_handle();
    let stream = adapter.connect_to_service_port(rsd_port).await.map_err(fail("service list"))?;
    let mut rsd = RsdHandshake::new(stream).await.map_err(fail("service list"))?;

    // Already armed (by Xcode, or earlier today)?
    if let Ok(Some(_)) = cryptexd::installed_ddi(&mut adapter, &mut rsd).await {
        return Ok("already");
    }
    let mut mounter = ImageMounter::connect_rsd(&mut adapter, &mut rsd).await.map_err(fail("image mounter"))?;
    if mounter.copy_devices().await.map(|d| !d.is_empty()).unwrap_or(false) {
        return Ok("already");
    }

    // iOS releases differ in how they take the image, so find out by trying. The
    // image mounter goes first: a cryptex install crashes cryptexd on releases
    // that don't take one. Either way, the first mount after a restart asks Apple
    // to sign the image for this phone, so it needs the internet.
    let Err(mounting) = mount_image(&mut mounter, &mut adapter, &mut rsd, ddi).await else {
        return Ok("mounted");
    };
    let assets = Cryptex1Assets::load(ddi).await.map_err(|e| {
        format!("{mounting}; this developer image has no usable cryptex ({e}), so run setup again with a newer Xcode")
    })?;
    cryptexd::install_ddi(&mut adapter, &mut rsd, &assets)
        .await
        .map_err(|e| format!("{mounting}; cryptex: {e}"))?;
    Ok("mounted")
}

async fn mount_image(
    mounter: &mut ImageMounter,
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    ddi: &Path,
) -> Result<()> {
    let read = |name: &str| std::fs::read(ddi.join(name)).map_err(|e| format!("developer image {name}: {e}"));
    let manifest = read("BuildManifest.plist")?;
    let (image_path, trust_path) = personalized_paths(&manifest)?;
    let image = read(&image_path)?;
    let trust = read(&trust_path)?;

    let mut lockdown = LockdownClient::connect_rsd(adapter, rsd).await.map_err(fail("lockdown"))?;
    let chip = lockdown
        .get_value(Some("UniqueChipID"), None)
        .await
        .map_err(fail("chip id"))?
        .as_unsigned_integer()
        .ok_or("chip id: missing")?;

    mounter
        .mount_personalized_rsd(adapter, rsd, image, trust, &manifest, None, chip)
        .await
        .map_err(fail("mount"))
}

/// Where the manifest says the image and its trust cache are.
fn personalized_paths(manifest: &[u8]) -> Result<(String, String)> {
    fn path(parts: &plist::Dictionary, name: &str) -> Option<String> {
        let info = parts.get(name)?.as_dictionary()?.get("Info")?.as_dictionary()?;
        info.get("Path")?.as_string().map(str::to_string)
    }
    let manifest: plist::Dictionary = plist::from_bytes(manifest).map_err(fail("developer image manifest"))?;
    manifest
        .get("BuildIdentities")
        .and_then(|list| list.as_array())
        .into_iter()
        .flatten()
        .filter_map(|identity| identity.as_dictionary()?.get("Manifest")?.as_dictionary())
        .find_map(|parts| Some((path(parts, "PersonalizedDMG")?, path(parts, "LoadableTrustCache")?)))
        .ok_or_else(|| "developer image: its manifest has no personalized image".to_string())
}

/// Returns "mounted", "already" or "error: …". Free with `autochat_free`.
///
/// # Safety
/// Both arguments must be NUL-terminated UTF-8 paths.
#[no_mangle]
pub unsafe extern "C" fn autochat_arm(pairing: *const c_char, ddi: *const c_char) -> *mut c_char {
    let pairing = CStr::from_ptr(pairing).to_string_lossy().into_owned();
    let ddi = CStr::from_ptr(ddi).to_string_lossy().into_owned();
    // Apple's signing request needs more stack than a Swift worker thread has.
    let outcome = std::thread::Builder::new()
        .stack_size(4 * 1024 * 1024)
        .spawn(move || {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .thread_stack_size(4 * 1024 * 1024)
                .enable_all()
                .build()
                .map_err(fail("runtime"))?;
            runtime.block_on(async {
                tokio::time::timeout(Duration::from_secs(180), arm(Path::new(&pairing), Path::new(&ddi)))
                    .await
                    .map_err(|_| "timed out".to_string())?
            })
        })
        .map_err(fail("thread"))
        .and_then(|thread| thread.join().map_err(|_| "crashed while mounting".to_string())?);
    let text = match outcome {
        Ok(done) => done.to_string(),
        Err(why) => format!("error: {why}"),
    };
    CString::new(text).unwrap_or_default().into_raw()
}

/// # Safety
/// `text` must come from `autochat_arm` and be freed once.
#[no_mangle]
pub unsafe extern "C" fn autochat_free(text: *mut c_char) {
    if !text.is_null() {
        drop(CString::from_raw(text));
    }
}

#[cfg(test)]
mod tests {
    use super::personalized_paths;

    fn manifest(identities: &str) -> Vec<u8> {
        format!("<plist version=\"1.0\"><dict><key>BuildIdentities</key><array>{identities}</array></dict></plist>")
            .into_bytes()
    }

    fn entry(name: &str, path: &str) -> String {
        format!("<key>{name}</key><dict><key>Info</key><dict><key>Path</key><string>{path}</string></dict></dict>")
    }

    fn identity(entries: &[String]) -> String {
        format!("<dict><key>Manifest</key><dict>{}</dict></dict>", entries.concat())
    }

    #[test]
    fn finds_the_personalized_image_wherever_it_is_listed() {
        let cryptex = identity(&[entry("Cryptex1,GenericDmg", "c.dmg")]);
        let image = identity(&[
            entry("PersonalizedDMG", "1.dmg"),
            entry("LoadableTrustCache", "Firmware/1.dmg.trustcache"),
        ]);
        let found = personalized_paths(&manifest(&(cryptex + &image))).unwrap();
        assert_eq!(found, ("1.dmg".into(), "Firmware/1.dmg.trustcache".into()));
    }

    #[test]
    fn says_so_when_there_is_none() {
        let cryptex = identity(&[entry("Cryptex1,GenericDmg", "c.dmg")]);
        assert!(personalized_paths(&manifest(&cryptex)).is_err());
    }
}
