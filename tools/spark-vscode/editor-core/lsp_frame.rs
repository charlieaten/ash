// SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
//
// SPDX-License-Identifier: MIT

use std::ops::Range;

#[cfg(any(target_arch = "wasm32", test))]
fn prepare_frame(frame: &mut Vec<u8>, body_len: usize) {
    use std::io::Write;

    frame.clear();
    write!(frame, "Content-Length: {body_len}\r\n\r\n").unwrap();
    frame.resize(frame.len() + body_len, 0);
}

fn content_length(headers: &[u8]) -> Option<usize> {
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
        let length: i32 = std::str::from_utf8(value).ok()?.parse().ok()?;
        Some(length as usize)
    })
}

#[derive(Default)]
struct Decoder {
    bytes: Vec<u8>,
    consumed: usize,
    scan: usize,
    body: Option<Range<usize>>,
}

impl Decoder {
    fn append(&mut self, length: usize) -> &mut [u8] {
        if self.consumed >= self.bytes.len() / 2 && self.consumed != 0 {
            self.bytes.drain(..self.consumed);
            self.scan -= self.consumed;
            if let Some(body) = &mut self.body {
                body.start -= self.consumed;
                body.end -= self.consumed;
            }
            self.consumed = 0;
        }

        let start = self.bytes.len();
        self.bytes.resize(start + length, 0);
        &mut self.bytes[start..]
    }

    fn next(&mut self) -> Result<Option<&[u8]>, ()> {
        if self.body.is_none() {
            let tail = &self.bytes[self.scan..];
            let Some(relative) = tail.windows(4).position(|bytes| bytes == b"\r\n\r\n") else {
                self.scan += tail.len().saturating_sub(3);
                return Ok(None);
            };
            let boundary = self.scan + relative;
            let length = content_length(&self.bytes[self.consumed..boundary]).ok_or(())?;
            let start = boundary + 4;
            self.body = Some(start..start.checked_add(length).ok_or(())?);
        }

        let body = self.body.as_ref().unwrap();
        let Some(payload) = self.bytes.get(body.clone()) else {
            return Ok(None);
        };
        self.consumed = body.end;
        self.scan = body.end;
        self.body = None;
        Ok(Some(payload))
    }
}

#[cfg(target_arch = "wasm32")]
mod wasm {
    use super::{Decoder, prepare_frame};
    use std::cell::RefCell;

    thread_local! {
        static OUTGOING: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
    }

    #[unsafe(no_mangle)]
    extern "C" fn lsp_frame_prepare(body_len: usize) -> u64 {
        OUTGOING.with_borrow_mut(|frame| {
            prepare_frame(frame, body_len);
            ((frame.as_ptr() as u64) << 32) | frame.len() as u64
        })
    }

    #[unsafe(no_mangle)]
    extern "C" fn lsp_decoder_new() -> *mut Decoder {
        Box::into_raw(Box::new(Decoder::default()))
    }

    #[unsafe(no_mangle)]
    unsafe extern "C" fn lsp_decoder_drop(decoder: *mut Decoder) {
        // The JS stream owns this handle and releases it once on close.
        drop(unsafe { Box::from_raw(decoder) });
    }

    #[unsafe(no_mangle)]
    unsafe extern "C" fn lsp_decoder_append(decoder: *mut Decoder, length: usize) -> *mut u8 {
        unsafe { &mut *decoder }.append(length).as_mut_ptr()
    }

    #[unsafe(no_mangle)]
    unsafe extern "C" fn lsp_decoder_next(decoder: *mut Decoder) -> u64 {
        match unsafe { &mut *decoder }.next() {
            Ok(Some(payload)) => ((payload.as_ptr() as u64) << 32) | payload.len() as u64,
            Ok(None) => u64::MAX,
            Err(()) => u64::MAX - 1,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Decoder, content_length, prepare_frame};

    #[test]
    fn encodes_multibyte_payloads_and_reuses_the_frame_buffer() {
        let mut frame = Vec::new();
        for (body, length) in [(r#"{"name":"🧭"}"#, "15"), ("{}", "2")] {
            prepare_frame(&mut frame, body.len());
            let body_start = frame.len() - body.len();
            frame[body_start..].copy_from_slice(body.as_bytes());
            assert_eq!(
                frame,
                format!("Content-Length: {length}\r\n\r\n{body}").as_bytes()
            );
        }
    }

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

    #[test]
    fn accepts_frames_split_at_every_byte_and_multiple_frames_per_read() {
        let first = b"Content-Length: 4\r\n\r\n\xf0\x9f\xa7\xad";
        let second = b"Content-Length: 2\r\n\r\n{}";
        let stream = [first.as_slice(), second].concat();
        for split in 0..=stream.len() {
            let mut decoder = Decoder::default();
            let mut frames = Vec::new();
            for chunk in [&stream[..split], &stream[split..]] {
                decoder.append(chunk.len()).copy_from_slice(chunk);
                while let Some(body) = decoder.next().unwrap() {
                    frames.push(body.to_vec());
                }
            }
            assert_eq!(frames, ["🧭".as_bytes(), b"{}"]);
        }
    }

    #[test]
    fn reports_invalid_headers_after_they_arrive() {
        let mut decoder = Decoder::default();
        decoder.append(10).copy_from_slice(b"Other: 2\r\n");
        assert_eq!(decoder.next(), Ok(None));
        decoder.append(2).copy_from_slice(b"\r\n");
        assert_eq!(decoder.next(), Err(()));
    }
}
