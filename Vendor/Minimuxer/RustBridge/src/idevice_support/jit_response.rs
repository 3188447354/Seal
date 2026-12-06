/// Interpret GDB remote replies before reporting that an attach/detach succeeded.
pub(crate) fn is_success(reply: Option<&str>, is_detach: bool) -> bool {
    match reply {
        Some("OK") => true,
        Some(value) if !is_detach => {
            let bytes = value.as_bytes();
            bytes.len() >= 3
                && matches!(bytes[0], b'T' | b'S')
                && bytes[1].is_ascii_hexdigit()
                && bytes[2].is_ascii_hexdigit()
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::is_success;

    #[test]
    fn rejects_missing_error_and_unexpected_replies() {
        assert!(is_success(Some("T05thread:123;"), false));
        assert!(is_success(Some("S05"), false));
        assert!(is_success(Some("OK"), true));
        assert!(!is_success(Some("E01"), false));
        assert!(!is_success(Some("ServerError"), false));
        assert!(!is_success(Some("Tzz"), false));
        assert!(!is_success(None, false));
        assert!(!is_success(Some(""), true));
        assert!(!is_success(Some("T05"), true));
    }
}

fn installed_path(value: &str) -> &str {
    let path = value.strip_prefix("file://").unwrap_or(value);
    path.strip_prefix("/private/var/")
        .map_or(path, |_| &path["/private".len()..])
}

pub(super) fn is_live_container_helper(host: &str, executable: &str) -> bool {
    let host = installed_path(host).trim_end_matches('/');
    host.starts_with('/')
        && host.ends_with(".app")
        && installed_path(executable).strip_prefix(host)
            == Some("/PlugIns/LiveProcess.appex/LiveProcess")
}

#[cfg(test)]
#[test]
fn verifies_only_the_liveprocess_inside_the_same_installed_bundle() {
    let host = "/private/var/containers/Bundle/Application/A/LiveContainer.app";
    assert!(is_live_container_helper(host, "file:///var/containers/Bundle/Application/A/LiveContainer.app/PlugIns/LiveProcess.appex/LiveProcess"));
    assert!(!is_live_container_helper(host, "/var/containers/Bundle/Application/B/LiveContainer.app/PlugIns/LiveProcess.appex/LiveProcess"));
    assert!(!is_live_container_helper(
        host,
        "/var/containers/Bundle/Application/A/LiveContainer.app/PlugIns/Other.appex/LiveProcess"
    ));
    assert!(!is_live_container_helper(host, "/var/containers/Bundle/Application/A/LiveContainer.app-copy/PlugIns/LiveProcess.appex/LiveProcess"));
}
