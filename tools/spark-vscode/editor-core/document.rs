// SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
//
// SPDX-License-Identifier: MIT

fn lines(text: &[u16]) -> impl Iterator<Item = (usize, usize)> + '_ {
    let mut start = 0;
    std::iter::from_fn(move || {
        let tail = text.get(start..)?;
        let end = start
            + tail
                .iter()
                .position(|&unit| matches!(unit, 10 | 13))
                .unwrap_or(tail.len());
        let bounds = (start, end);
        start = end
            + if text.get(end..end + 2) == Some(&[13, 10]) {
                2
            } else {
                1
            };
        Some(bounds)
    })
}

#[cfg(any(target_arch = "wasm32", test))]
fn utf8_offsets(text: &[u16], cursor: usize, end: usize) -> (usize, usize) {
    let mut bytes = 0;
    let mut cursor_bytes = 0;
    let mut i = 0;

    while i < end {
        if i == cursor {
            cursor_bytes = bytes;
        }
        let unit = text[i];
        if (0xd800..=0xdbff).contains(&unit)
            && i + 1 < end
            && (0xdc00..=0xdfff).contains(&text[i + 1])
        {
            if i + 1 == cursor {
                // A prefix ending inside a surrogate pair encodes a replacement character.
                cursor_bytes = bytes + 3;
            }
            i += 2;
            bytes += 4;
        } else {
            i += 1;
            bytes += match unit {
                0..=0x7f => 1,
                0x80..=0x7ff => 2,
                _ => 3,
            };
        }
    }

    (if cursor == end { bytes } else { cursor_bytes }, bytes)
}

#[cfg(any(target_arch = "wasm32", test))]
fn diagnostic_columns(line: &[u16], start: Option<usize>, end: Option<usize>) -> (usize, usize) {
    // Match editor whitespace for fallback spans on compiler messages without columns.
    let whitespace = |unit: u16| {
        unit == 0xfeff
            || (unit != 0x85 && char::from_u32(u32::from(unit)).is_some_and(char::is_whitespace))
    };
    let indentation = line.iter().take_while(|&&unit| whitespace(unit)).count();
    let width = line[indentation..]
        .iter()
        .take_while(|&&unit| !whitespace(unit))
        .count();
    let start = start.unwrap_or(indentation).min(line.len());
    let end = end.unwrap_or(start + width).clamp(start, line.len());
    (start, end)
}

#[cfg(target_arch = "wasm32")]
mod wasm {
    use std::cell::RefCell;

    thread_local! {
        static DOCUMENT: RefCell<Vec<u16>> = const { RefCell::new(Vec::new()) };
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn document_buffer(length: usize) -> *mut u16 {
        DOCUMENT.with_borrow_mut(|text| {
            text.resize(length, 0);
            text.as_mut_ptr()
        })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn document_line(line: usize) -> u64 {
        DOCUMENT.with_borrow(|text| {
            super::lines(text)
                .nth(line)
                .map_or(u64::MAX, |(start, end)| pack(start, end))
        })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn document_end() -> u64 {
        DOCUMENT.with_borrow(|text| {
            // Every document has at least one line, even when empty.
            let (line, (start, end)) = super::lines(text).enumerate().last().unwrap();
            pack(line, end - start)
        })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn document_utf8_offsets(cursor: usize, end: usize) -> u64 {
        DOCUMENT.with_borrow(|text| {
            if cursor > end || end > text.len() {
                return u64::MAX;
            }
            let (cursor, end) = super::utf8_offsets(text, cursor, end);
            pack(cursor, end)
        })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn completion_trim(insert_end: usize, call_snippet: bool) -> i32 {
        DOCUMENT.with_borrow(|text| {
            let (insert, following) = text.split_at(insert_end);
            crate::completion_edit::trim(insert, following, call_snippet)
        })
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn document_diagnostic_columns(line: usize, start: i32, end: i32) -> u64 {
        DOCUMENT.with_borrow(|text| {
            super::lines(text)
                .nth(line)
                .map_or(u64::MAX, |(first, last)| {
                    let (start, end) = super::diagnostic_columns(
                        &text[first..last],
                        usize::try_from(start).ok(),
                        usize::try_from(end).ok(),
                    );
                    pack(start, end)
                })
        })
    }

    fn pack(first: usize, second: usize) -> u64 {
        ((first as u64) << 32) | second as u64
    }
}

#[cfg(test)]
mod tests {
    use super::{diagnostic_columns, lines, utf8_offsets};

    #[test]
    fn counts_byte_offsets_at_and_between_unicode_boundaries() {
        let text: Vec<_> = "ä🧭β\r\n".encode_utf16().collect();
        assert_eq!(utf8_offsets(&text, 3, 6), (6, 10));
        assert_eq!(utf8_offsets(&text, 2, 4), (5, 8));
        assert_eq!(utf8_offsets(&text, 2, 2), (5, 5));
        assert_eq!(utf8_offsets(&[0xdc00], 0, 1), (0, 3));
        assert_eq!(utf8_offsets(&[], 0, 0), (0, 0));
    }

    #[test]
    fn preserves_excerpt_columns_and_bounds_compiler_fallbacks() {
        let text: Vec<_> = "  🧭 field".encode_utf16().collect();
        assert_eq!(diagnostic_columns(&text, None, None), (2, 4));
        assert_eq!(diagnostic_columns(&text, Some(5), Some(10)), (5, 10));
        assert_eq!(diagnostic_columns(&text, Some(5), Some(2)), (5, 5));
        assert_eq!(diagnostic_columns(&text, Some(50), Some(100)), (10, 10));
        assert_eq!(diagnostic_columns(&[], None, None), (0, 0));
    }

    #[test]
    fn keeps_utf16_offsets_across_mixed_line_endings() {
        let source: Vec<_> = "a🧭\r\nb\rc\n".encode_utf16().collect();
        assert_eq!(
            lines(&source).collect::<Vec<_>>(),
            [(0, 3), (5, 6), (7, 8), (9, 9)]
        );
        assert_eq!(lines(&[]).collect::<Vec<_>>(), [(0, 0)]);
    }
}
