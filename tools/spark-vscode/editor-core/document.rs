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

    fn pack(first: usize, second: usize) -> u64 {
        ((first as u64) << 32) | second as u64
    }
}

#[cfg(test)]
mod tests {
    use super::lines;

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
