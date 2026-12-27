//! File name rules for both sides of the cable.

use unicode_normalization::UnicodeNormalization;

/// A name from the phone, made safe to use as a single path component on the Mac.
///
/// The phone's names are untrusted: one that holds a separator or is `..` must never be able to
/// steer a download outside the folder the person chose.
pub fn for_mac(name: &str) -> String {
    let clean: String = name
        .chars()
        .map(|c| if c == '/' || c == '\0' { '_' } else { c })
        .collect();
    match clean.as_str() {
        "" => "Untitled".into(),
        "." | ".." => clean.replace('.', "_"),
        _ => clean,
    }
}

/// A Mac name, made acceptable to Android's shared storage.
///
/// macOS hands out decomposed accents and allows characters that Android refuses.
pub fn for_phone(name: &str) -> String {
    let clean: String = name
        .nfc()
        .map(|c| match c {
            '"' | '*' | '/' | ':' | '<' | '>' | '?' | '\\' | '|' | '\u{7f}' => '_',
            c if (c as u32) < 0x20 => '_',
            c => c,
        })
        .collect();
    if clean.trim().is_empty() || clean == "." || clean == ".." {
        "Untitled".into()
    } else {
        clean
    }
}

/// Splits `photo.jpg` into `photo` and `.jpg`. Folders and dotfiles have no extension.
fn split(name: &str, is_dir: bool) -> (&str, &str) {
    if is_dir {
        return (name, "");
    }
    match name.rfind('.') {
        Some(i) if i > 0 => name.split_at(i),
        _ => (name, ""),
    }
}

/// The first free Finder-style variant: `photo 2.jpg`, `photo 3.jpg`, and so on.
pub fn numbered(name: &str, is_dir: bool, taken: impl Fn(&str) -> bool) -> String {
    if !taken(name) {
        return name.into();
    }
    let (stem, ext) = split(name, is_dir);
    (2u32..)
        .map(|n| format!("{stem} {n}{ext}"))
        .find(|c| !taken(c))
        .unwrap()
}

/// The name Finder gives a duplicate: `photo copy.jpg`, `photo copy 2.jpg`, and so on.
pub fn duplicate(name: &str, is_dir: bool, taken: impl Fn(&str) -> bool) -> String {
    let (stem, ext) = split(name, is_dir);
    numbered(&format!("{stem} copy{ext}"), is_dir, taken)
}

/// Files macOS scatters around that have no business on a phone.
pub fn is_mac_clutter(name: &str) -> bool {
    name == ".DS_Store" || name == ".localized" || name.starts_with("._")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn phone_names_cannot_escape_the_destination() {
        assert_eq!(for_mac("../../.zshrc"), ".._.._.zshrc");
        assert_eq!(for_mac(".."), "__");
        assert_eq!(for_mac(""), "Untitled");
        assert_eq!(for_mac("holiday.jpg"), "holiday.jpg");
    }

    #[test]
    fn mac_names_become_valid_on_android() {
        assert_eq!(for_phone("Notes: 10/12?.txt"), "Notes_ 10_12_.txt");
        assert_eq!(for_phone("Cafe\u{301}.txt"), "Café.txt");
    }

    #[test]
    fn numbering_matches_finder() {
        let taken = |n: &str| ["a.jpg", "a 2.jpg", "a copy.jpg", "v1.2"].contains(&n);
        assert_eq!(numbered("a.jpg", false, taken), "a 3.jpg");
        assert_eq!(numbered("v1.2", true, taken), "v1.2 2");
        assert_eq!(duplicate("a.jpg", false, taken), "a copy 2.jpg");
        assert_eq!(duplicate(".env", false, taken), ".env copy");
    }
}
