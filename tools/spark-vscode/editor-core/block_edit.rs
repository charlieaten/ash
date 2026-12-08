// SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
//
// SPDX-License-Identifier: MIT

#[derive(Clone, Copy, PartialEq, Eq)]
enum BlockToken {
    Open(u32),
    Close(u32),
}

fn should_insert_end(
    opener: u32,
    mut tokens: impl Iterator<Item = BlockToken>,
    closer_matches_indentation: impl FnOnce(u32) -> bool,
    next_line_is_indented: impl FnOnce() -> bool,
) -> bool {
    if tokens.next() != Some(BlockToken::Open(opener)) {
        return false;
    }

    let mut depth = 1;
    for token in tokens {
        match token {
            BlockToken::Open(_) => depth += 1,
            BlockToken::Close(offset) => {
                depth -= 1;
                if depth == 0 {
                    return !closer_matches_indentation(offset) && !next_line_is_indented();
                }
            }
        }
    }

    !next_line_is_indented()
}

#[cfg(target_arch = "wasm32")]
mod wasm {
    use super::{BlockToken, should_insert_end};

    #[link(wasm_import_module = "editor")]
    unsafe extern "C" {
        fn next_keyword() -> i32;
        fn closing_matches_indentation(offset: u32) -> bool;
        fn next_line_is_indented() -> bool;
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn insert_block_end(opener: u32) -> bool {
        // The editor supplies UTF-16 positions as signed, one-based offsets.
        // Positive is a do, negative is an end, and zero is exhaustion.
        let tokens = std::iter::from_fn(|| match unsafe { next_keyword() } {
            0 => None,
            open if open > 0 => Some(BlockToken::Open(open as u32 - 1)),
            close => Some(BlockToken::Close(close.unsigned_abs() - 1)),
        });

        should_insert_end(
            opener,
            tokens,
            |offset| unsafe { closing_matches_indentation(offset) },
            || unsafe { next_line_is_indented() },
        )
    }
}

#[cfg(test)]
mod tests {
    use super::{BlockToken::*, should_insert_end};

    #[test]
    fn closes_only_the_selected_unfinished_block() {
        assert!(should_insert_end(
            4,
            [Open(4)].into_iter(),
            |_| false,
            || false
        ));
        assert!(!should_insert_end(
            4,
            [Open(8)].into_iter(),
            |_| false,
            || false
        ));
        assert!(!should_insert_end(
            4,
            [Open(4)].into_iter(),
            |_| false,
            || true
        ));

        let nested = [Open(4), Open(13), Close(26), Close(40)];
        assert!(!should_insert_end(
            4,
            nested.into_iter(),
            |offset| offset == 40,
            || false
        ));
        assert!(should_insert_end(
            4,
            nested.into_iter(),
            |offset| offset == 26,
            || false
        ));
    }
}
