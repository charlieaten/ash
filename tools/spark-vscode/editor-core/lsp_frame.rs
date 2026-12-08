// SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
//
// SPDX-License-Identifier: MIT

fn content_length(headers: &[u8]) -> Option<i32> {
    headers.split(|&byte| byte == b'\n').find_map(|line| {
        let separator = line.iter().position(|&byte| byte == b':')?;
        let (name, value) = line.split_at(separator);
        if !name.eq_ignore_ascii_case(b"Content-Length") {
            return None;
        }
        let value = value[1..].trim_ascii();
        if value.is_empty() || !value.iter().all(u8::is_ascii_digit) {
            return None;
        }
        std::str::from_utf8(value).ok()?.parse().ok()
    })
}

#[cfg(target_arch = "wasm32")]
mod wasm {
    #[link(wasm_import_module = "editor")]
    unsafe extern "C" {
        fn header_byte(offset: u32) -> u8;
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn lsp_content_length(header_length: u32) -> i32 {
        let bytes: Vec<_> = (0..header_length)
            .map(|offset| unsafe { header_byte(offset) })
            .collect();
        super::content_length(&bytes).unwrap_or(-1)
    }
}

#[cfg(test)]
mod tests {
    use super::content_length;

    #[test]
    fn reads_byte_lengths_from_lsp_headers() {
        assert_eq!(
            content_length(b"Content-Type: application/vscode-jsonrpc\r\ncOnTeNt-LeNgTh:\t47 "),
            Some(47),
        );
        assert_eq!(content_length(b"Content-Length: 0"), Some(0));
        assert_eq!(content_length(b"Content-Length: 2147483648"), None);
        assert_eq!(content_length(b"Content-Length: 12x"), None);
        assert_eq!(content_length(b"Other: 2"), None);
    }
}
