// SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
//
// SPDX-License-Identifier: MIT

// Returns how many UTF-16 units to trim, or -1 to keep only the call name.
#[cfg(any(target_arch = "wasm32", test))]
pub(crate) fn trim(insert: &[u16], following: &[u16], call_snippet: bool) -> i32 {
    if call_snippet && following.iter().find(|&&unit| !matches!(unit, 9 | 32)) == Some(&40) {
        return -1;
    }

    if insert.ends_with(&[58, 32]) {
        return if following.starts_with(&[58]) { 2 } else { 0 };
    }

    if insert.ends_with(&[32]) && matches!(following.first(), Some(9 | 32 | 40)) {
        return 1;
    }

    0
}

#[cfg(test)]
mod tests {
    use super::trim;

    #[test]
    fn preserves_existing_parentheses_and_separators() {
        for (insert, following, call, expected) in [
            ("valid_tax_id(${1})", " \t(:tax_id)", true, -1),
            ("valid_tax_id(${1})", "\n(:tax_id)", true, 0),
            ("public?: ", ": false", false, 2),
            ("public?: ", " false", false, 0),
            ("allow_nil? ", " true", false, 1),
            ("allow_nil? ", "(", false, 1),
            ("allow_nil? ", "", false, 0),
        ] {
            assert_eq!(
                trim(
                    &insert.encode_utf16().collect::<Vec<_>>(),
                    &following.encode_utf16().collect::<Vec<_>>(),
                    call
                ),
                expected
            );
        }
    }
}
