//! Which app is in front, read from the phone's process list, where Instruments
//! marks what is on screen with "foregroundRunning". (Its app-state
//! notifications never arrive on iOS 27.)

use std::collections::{BTreeSet, HashSet};

pub const HOME_SCREEN: &str = "com.apple.springboard";
/// System programs that are marked as on screen but are not what anyone is
/// looking at: the keyboard's host (always), and the widget renderers (on the
/// Home Screen).
fn is_a_host(bundle: &str) -> bool {
    bundle == "com.apple.InputUI" || bundle.starts_with("com.apple.chrono.")
}

#[derive(Debug, PartialEq)]
pub enum Front {
    App(String),
    /// More than one app is on screen, as there is for a second or so during a
    /// switch. Ask again.
    Switching,
    Unknown,
}

/// `processes` is what `runningProcesses` returns; `installed` the bundle ids of
/// the apps a person can open.
pub fn front(processes: &[plist::Value], installed: &HashSet<String>) -> Front {
    // SpringBoard is always marked. Without its mark the marks can't be trusted,
    // and none anywhere else would look like the Home Screen.
    let mut marks_work = false;
    let mut unnamed = false;
    let mut on_screen = BTreeSet::new();
    for process in processes.iter().filter_map(plist::Value::as_dictionary) {
        let is = |key: &str| process.get(key).and_then(plist::Value::as_boolean) == Some(true);
        if !is("foregroundRunning") {
            continue;
        }
        match process.get("bundleIdentifier").and_then(plist::Value::as_string) {
            Some(HOME_SCREEN) => marks_work = true,
            // Extensions and background programs are marked too at times.
            _ if !is("isApplication") => {}
            Some(bundle) if is_a_host(bundle) => {}
            Some(bundle) => {
                on_screen.insert(bundle);
            }
            None => unnamed = true,
        }
    }
    if !marks_work {
        return Front::Unknown;
    }
    // A system screen drawn inside an app (a share or compose sheet) doesn't
    // count against it; one on its own does.
    let apps: Vec<&str> = on_screen
        .iter()
        .copied()
        .filter(|bundle| installed.contains(*bundle))
        .collect();
    let found = if apps.is_empty() {
        on_screen.into_iter().collect()
    } else {
        apps
    };
    match found[..] {
        [] if unnamed => Front::Unknown,
        [] => Front::App(HOME_SCREEN.into()),
        [bundle] => Front::App(bundle.into()),
        _ => Front::Switching,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn process(bundle: &str, is_application: bool, foreground: bool) -> plist::Value {
        let mut entry = plist::Dictionary::new();
        if !bundle.is_empty() {
            entry.insert("bundleIdentifier".into(), bundle.into());
        }
        entry.insert("isApplication".into(), is_application.into());
        if foreground {
            entry.insert("foregroundRunning".into(), true.into());
        }
        entry.into()
    }

    /// What is marked on any iOS 27 screen, plus `more`.
    fn screen(more: &[plist::Value]) -> Front {
        let mut processes = vec![
            process(HOME_SCREEN, false, true),
            process("com.apple.InputUI", true, true),
            process("", false, true),
            process("org.example.chat", true, false),
        ];
        processes.extend_from_slice(more);
        let installed = ["org.example.chat", "com.apple.Preferences", HOME_SCREEN]
            .map(String::from)
            .into();
        front(&processes, &installed)
    }

    fn app(bundle: &str) -> Front {
        Front::App(bundle.into())
    }

    #[test]
    fn no_app_on_screen_is_the_home_screen() {
        assert_eq!(screen(&[]), app(HOME_SCREEN));
        // As seen on iOS 27.3: widgets are drawn by a program marked like an app.
        let widgets = process("com.apple.chrono.WidgetRenderer-Default", true, true);
        assert_eq!(screen(&[widgets]), app(HOME_SCREEN));
    }

    #[test]
    fn names_the_app_on_screen() {
        assert_eq!(
            screen(&[process("org.example.chat", true, true)]),
            app("org.example.chat")
        );
        assert_eq!(
            screen(&[process("com.apple.Spotlight", true, true)]),
            app("com.apple.Spotlight")
        );
    }

    #[test]
    fn two_apps_mean_a_switch_is_under_way() {
        let both = [
            process("org.example.chat", true, true),
            process("com.apple.Preferences", true, true),
        ];
        assert_eq!(screen(&both), Front::Switching);
    }

    #[test]
    fn a_system_sheet_over_an_app_is_still_that_app() {
        let sheet = [
            process("org.example.chat", true, true),
            process("com.apple.SafariViewService", true, true),
        ];
        assert_eq!(screen(&sheet), app("org.example.chat"));
    }

    #[test]
    fn says_unknown_rather_than_guess() {
        // The marks have stopped working.
        assert_eq!(
            front(&[process("org.example.chat", true, false)], &HashSet::new()),
            Front::Unknown
        );
        assert_eq!(front(&[], &HashSet::new()), Front::Unknown);
        // An app on screen with no name.
        assert_eq!(screen(&[process("", true, true)]), Front::Unknown);
    }
}
