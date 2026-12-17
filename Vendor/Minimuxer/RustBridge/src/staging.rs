// Both AFC transports accept one path component. Only the bridge chooses the file.
pub(crate) const ROOT: &str = "PublicStaging";
pub(crate) const FILE: &str = "app.ipa";

pub(crate) fn directory(bundle: &str) -> Option<String> {
    if bundle.is_empty() || bundle == "." || bundle == ".." || bundle.len() > 255
        || bundle.chars().any(|ch| ch.is_control() || ch.is_whitespace()
            || matches!(ch, '/' | '\\' | ':'))
    {
        return None;
    }
    Some(format!("{ROOT}/{bundle}"))
}

pub(crate) fn regular_file(kind: &str, links: &str, has_target: bool) -> bool {
    kind == "S_IFREG" && links == "1" && !has_target
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn single_component_only() {
        for id in ["", ".", "..", "a/b", "a\\b", "a:b", "a\0b", "a b", "a\nb", &"a".repeat(256)] {
            assert_eq!(directory(id), None);
        }
        for id in ["org.example.app", "org.example.🦭"] {
            assert_eq!(directory(id), Some(format!("PublicStaging/{id}")));
        }
    }
    #[test]
    fn refuse_links_directories_and_unknown_metadata() {
        assert!(regular_file("S_IFREG", "1", false));
        assert!(!regular_file("S_IFREG", "2", false));
        assert!(!regular_file("S_IFREG", "1", true));
        for kind in ["", "S_IFDIR", "S_IFLNK"] {
            assert!(!regular_file(kind, "1", false));
        }
    }
}
