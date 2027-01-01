//! Mounts Apple's Developer Disk Image over USB, which is what makes the screen,
//! touch and app services appear. `ddi` is the image's whole `Restore` folder.

use std::path::Path;

use idevice::provider::RsdProvider;
use idevice::services::cryptexd::{self, Cryptex1Assets};
use idevice::services::lockdown::LockdownClient;
use idevice::services::mobile_image_mounter::ImageMounter;
use idevice::{rsd::RsdHandshake, tcp::handle::AdapterHandle, RsdService};

use crate::device::fail;

/// Returns "mounted" or "already".
pub async fn mount(udid: &str, ddi: &Path) -> Result<&'static str, String> {
    if !ddi.join("BuildManifest.plist").is_file() {
        return Err(format!(
            "{} is not a developer image Restore folder (no BuildManifest.plist)",
            ddi.display()
        ));
    }
    let crate::device::Tunnel { mut adapter, rsd_port, control: _control, .. } = crate::device::tunnel(udid).await?;
    let stream = adapter
        .connect_to_service_port(rsd_port)
        .await
        .map_err(fail("service list"))?;
    let mut rsd = RsdHandshake::new(stream).await.map_err(fail("service list"))?;

    if let Ok(Some(_)) = cryptexd::installed_ddi(&mut adapter, &mut rsd).await {
        return Ok("already");
    }
    let mut mounter = ImageMounter::connect_rsd(&mut adapter, &mut rsd)
        .await
        .map_err(fail("image mounter (is Developer Mode on?)"))?;
    if mounter.copy_devices().await.is_ok_and(|mounted| !mounted.is_empty()) {
        return Ok("already");
    }
    // iOS releases differ in how they take the image, so find out by trying, the
    // image mounter first. The first mount after a restart asks Apple to sign the
    // image for this phone, so it needs the internet.
    let Err(mounting) = mount_image(&mut mounter, &mut adapter, &mut rsd, ddi).await else {
        return Ok("mounted");
    };
    let assets = Cryptex1Assets::load(ddi)
        .await
        .map_err(|e| format!("{mounting}; this developer image has no usable cryptex ({e}), so try a newer Xcode's"))?;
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
) -> Result<(), String> {
    let read = |name: &str| std::fs::read(ddi.join(name)).map_err(|e| format!("developer image {name}: {e}"));
    let manifest = read("BuildManifest.plist")?;
    let (image_path, trust_path) = personalized_paths(&manifest)?;
    let image = read(&image_path)?;
    let trust = read(&trust_path)?;

    let mut lockdown = LockdownClient::connect_rsd(adapter, rsd)
        .await
        .map_err(fail("lockdown"))?;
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
fn personalized_paths(manifest: &[u8]) -> Result<(String, String), String> {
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
        let found = personalized_paths(&manifest(&(cryptex.clone() + &image))).unwrap();
        assert_eq!(found, ("1.dmg".into(), "Firmware/1.dmg.trustcache".into()));
        assert!(personalized_paths(&manifest(&cryptex)).is_err());
    }
}
