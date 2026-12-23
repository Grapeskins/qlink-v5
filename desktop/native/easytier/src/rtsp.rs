use std::collections::HashMap;
use std::io;

use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes128Gcm, Nonce};
use anyhow::{Result, bail};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};

const RTSP_SERVER_PORT_PREFIX: &[u8] = b"server_port=";
const ENCRYPTED_RTSP_BIT: u32 = 0x8000_0000;
const ENCRYPTED_RTSP_HEADER_SIZE: usize = 24;
const MAX_ENCRYPTED_RTSP_SIZE: usize = 1024 * 1024;

/// Builds the 12-byte AES-128-GCM IV used by Moonlight/Sunshine `rtspenc://`:
/// `[seq_le32, 0, 0, 0, 0, 0, 0, source ('H' or 'C'), 'R']`.
pub fn build_encrypted_rtsp_iv(seq: u32, source: u8) -> [u8; 12] {
    let mut iv = [0u8; 12];
    iv[0..4].copy_from_slice(&seq.to_le_bytes());
    iv[10] = source;
    iv[11] = b'R';
    iv
}

/// Parses a 32-hex-char AES-128 key, or returns `Ok(None)` when `raw_hex` is empty/whitespace.
pub fn parse_rtsp_key_hex(raw_hex: &str) -> Result<Option<[u8; 16]>> {
    let trimmed = raw_hex.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }
    let decoded = hex::decode(trimmed)
        .map_err(|_| anyhow::anyhow!("riKeyHex must be exactly 32 hexadecimal characters"))?;
    if decoded.len() != 16 {
        bail!("riKeyHex must be exactly 32 hexadecimal characters");
    }
    let mut key = [0u8; 16];
    key.copy_from_slice(&decoded);
    Ok(Some(key))
}

fn index_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() {
        return Some(0);
    }
    if needle.len() > haystack.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn longest_prefix_match_suffix(data: &[u8], prefix: &[u8]) -> usize {
    let max_len = (prefix.len().saturating_sub(1)).min(data.len());
    for n in (1..=max_len).rev() {
        if data[data.len() - n..] == prefix[..n] {
            return n;
        }
    }
    0
}

/// Synchronous in-memory rewrite of `server_port=<remotePort>` tokens.
pub fn rewrite_rtsp_server_ports_bytes(data: &[u8], port_map: &HashMap<u16, u16>) -> Vec<u8> {
    if port_map.is_empty() || data.is_empty() {
        return data.to_vec();
    }
    let mut out = Vec::with_capacity(data.len());
    let mut rest = data;
    while !rest.is_empty() {
        let Some(idx) = index_bytes(rest, RTSP_SERVER_PORT_PREFIX) else {
            out.extend_from_slice(rest);
            break;
        };
        if idx > 0 {
            out.extend_from_slice(&rest[..idx]);
        }
        let after_prefix = &rest[idx + RTSP_SERVER_PORT_PREFIX.len()..];
        let digits = after_prefix
            .iter()
            .take_while(|b| b.is_ascii_digit())
            .count();
        let after_start = &after_prefix[digits..];
        let (has_range, end_digits) = if after_start.first() == Some(&b'-') {
            let count = after_start[1..]
                .iter()
                .take_while(|b| b.is_ascii_digit())
                .count();
            (count > 0, count)
        } else {
            (false, 0)
        };
        let token_len = RTSP_SERVER_PORT_PREFIX.len()
            + digits
            + if has_range { 1 + end_digits } else { 0 };
        let mut rewritten = false;
        if (1..=5).contains(&digits)
            && let Ok(num_str) = std::str::from_utf8(&after_prefix[..digits])
            && let Ok(remote_port) = num_str.parse::<u16>()
            && let Some(&local_port) = port_map.get(&remote_port)
        {
            out.extend_from_slice(RTSP_SERVER_PORT_PREFIX);
            out.extend_from_slice(local_port.to_string().as_bytes());
            if has_range {
                out.push(b'-');
                let end_slice = &after_start[1..1 + end_digits];
                if (1..=5).contains(&end_digits)
                    && let Ok(end_str) = std::str::from_utf8(end_slice)
                    && let Ok(remote_end) = end_str.parse::<u16>()
                    && let Some(&local_end) = port_map.get(&remote_end)
                {
                    out.extend_from_slice(local_end.to_string().as_bytes());
                } else {
                    out.extend_from_slice(end_slice);
                }
            }
            rewritten = true;
        }
        if !rewritten {
            out.extend_from_slice(&rest[idx..idx + token_len]);
        }
        rest = &rest[idx + token_len..];
    }
    out
}

/// Copies a plaintext RTSP server->client stream from `src` to `dst`, rewriting matching
/// `server_port=<remotePort>` tokens safely across arbitrary TCP chunk boundaries.
pub async fn copy_with_rtsp_server_port_rewrite<R, W>(
    mut src: R,
    mut dst: W,
    port_map: &HashMap<u16, u16>,
) -> io::Result<u64>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    if port_map.is_empty() {
        return tokio::io::copy(&mut src, &mut dst).await;
    }

    let mut written: u64 = 0;
    let mut read_buf = vec![0u8; 32 * 1024];
    let mut pending: Vec<u8> = Vec::new();

    async fn flush_chunk<W: AsyncWrite + Unpin>(
        dst: &mut W,
        written: &mut u64,
        bytes: &[u8],
    ) -> io::Result<()> {
        if bytes.is_empty() {
            return Ok(());
        }
        dst.write_all(bytes).await?;
        *written += bytes.len() as u64;
        Ok(())
    }

    async fn process_pending<W: AsyncWrite + Unpin>(
        pending: &mut Vec<u8>,
        dst: &mut W,
        written: &mut u64,
        port_map: &HashMap<u16, u16>,
        eof: bool,
    ) -> io::Result<()> {
        while !pending.is_empty() {
            let Some(idx) = index_bytes(pending, RTSP_SERVER_PORT_PREFIX) else {
                let keep = if eof {
                    0
                } else {
                    longest_prefix_match_suffix(pending, RTSP_SERVER_PORT_PREFIX)
                };
                let flush_len = pending.len() - keep;
                flush_chunk(dst, written, &pending[..flush_len]).await?;
                if keep > 0 {
                    pending.copy_within(flush_len.., 0);
                    pending.truncate(keep);
                } else {
                    pending.clear();
                }
                return Ok(());
            };

            if idx > 0 {
                flush_chunk(dst, written, &pending[..idx]).await?;
                pending.drain(..idx);
            }

            let after_prefix = &pending[RTSP_SERVER_PORT_PREFIX.len()..];
            let digits = after_prefix
                .iter()
                .take_while(|b| b.is_ascii_digit())
                .count();

            // Wait for more bytes if the port digits may still be incomplete at chunk end.
            if digits == after_prefix.len() && !eof && digits <= 5 {
                return Ok(());
            }

            let token_len = RTSP_SERVER_PORT_PREFIX.len() + digits;
            let mut rewritten = false;
            if (1..=5).contains(&digits)
                && let Ok(num_str) = std::str::from_utf8(&after_prefix[..digits])
                && let Ok(remote_port) = num_str.parse::<u16>()
                && let Some(&local_port) = port_map.get(&remote_port)
            {
                let replacement = format!("server_port={local_port}");
                flush_chunk(dst, written, replacement.as_bytes()).await?;
                rewritten = true;
            }
            if !rewritten {
                flush_chunk(dst, written, &pending[..token_len]).await?;
            }
            pending.drain(..token_len);
        }
        Ok(())
    }

    loop {
        let n = src.read(&mut read_buf).await?;
        if n == 0 {
            process_pending(&mut pending, &mut dst, &mut written, port_map, true).await?;
            dst.flush().await?;
            return Ok(written);
        }
        pending.extend_from_slice(&read_buf[..n]);
        process_pending(&mut pending, &mut dst, &mut written, port_map, false).await?;
    }
}

/// Copies a host->client RTSP stream supporting both plaintext `rtsp://` and AES-128-GCM
/// encrypted `rtspenc://` frames. Matches `desktop/native/tsnet/forward.go` 1:1.
pub async fn copy_with_rtsp_rewrite_or_encrypted<R, W>(
    src: R,
    mut dst: W,
    port_map: &HashMap<u16, u16>,
    key: Option<[u8; 16]>,
) -> io::Result<u64>
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    if port_map.is_empty() {
        let mut src = src;
        return tokio::io::copy(&mut src, &mut dst).await;
    }

    let Some(key_bytes) = key else {
        return copy_with_rtsp_server_port_rewrite(src, dst, port_map).await;
    };

    let mut br = BufReader::with_capacity(32 * 1024, src);
    let peek = br.fill_buf().await?;
    if peek.is_empty() {
        return Ok(0);
    }
    // Plaintext RTSP begins with ASCII (MSB 0); encrypted frames set 0x80000000 (MSB 1).
    if peek[0] & 0x80 == 0 {
        return copy_with_rtsp_server_port_rewrite(br, dst, port_map).await;
    }

    let cipher = Aes128Gcm::new_from_slice(&key_bytes)
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, format!("aes-128-gcm init: {e}")))?;

    let mut written: u64 = 0;

    loop {
        let mut hdr = [0u8; ENCRYPTED_RTSP_HEADER_SIZE];
        let mut filled = 0;
        while filled < ENCRYPTED_RTSP_HEADER_SIZE {
            let n = br.read(&mut hdr[filled..]).await?;
            if n == 0 {
                if filled == 0 {
                    dst.flush().await?;
                    return Ok(written);
                }
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "truncated encrypted RTSP header",
                ));
            }
            filled += n;
        }

        let type_and_len = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
        if type_and_len & ENCRYPTED_RTSP_BIT == 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "unexpected unencrypted frame in encrypted RTSP stream",
            ));
        }
        let payload_len = (type_and_len & !ENCRYPTED_RTSP_BIT) as usize;
        if payload_len > MAX_ENCRYPTED_RTSP_SIZE {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "encrypted RTSP payload length {payload_len} exceeds limit {MAX_ENCRYPTED_RTSP_SIZE}"
                ),
            ));
        }
        let seq = u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
        let tag = &hdr[8..24];

        let mut ciphertext = vec![0u8; payload_len];
        br.read_exact(&mut ciphertext).await?;

        let iv = build_encrypted_rtsp_iv(seq, b'H');
        let nonce = Nonce::from_slice(&iv);
        let mut combined = Vec::with_capacity(payload_len + tag.len());
        combined.extend_from_slice(&ciphertext);
        combined.extend_from_slice(tag);

        let plaintext = cipher.decrypt(nonce, combined.as_ref()).map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                format!("decrypt RTSP frame seq={seq} failed"),
            )
        })?;

        let rewritten = rewrite_rtsp_server_ports_bytes(&plaintext, port_map);
        if rewritten == plaintext {
            dst.write_all(&hdr).await?;
            dst.write_all(&ciphertext).await?;
            written += (hdr.len() + ciphertext.len()) as u64;
            continue;
        }

        let sealed = cipher.encrypt(nonce, rewritten.as_ref()).map_err(|_| {
            io::Error::other(format!("re-encrypt RTSP frame seq={seq} failed"))
        })?;
        let new_len = rewritten.len();
        let new_ciphertext = &sealed[..new_len];
        let new_tag = &sealed[new_len..];

        let mut out_hdr = [0u8; ENCRYPTED_RTSP_HEADER_SIZE];
        out_hdr[0..4].copy_from_slice(&(ENCRYPTED_RTSP_BIT | (new_len as u32)).to_be_bytes());
        out_hdr[4..8].copy_from_slice(&seq.to_be_bytes());
        out_hdr[8..24].copy_from_slice(new_tag);

        dst.write_all(&out_hdr).await?;
        dst.write_all(new_ciphertext).await?;
        written += (out_hdr.len() + new_ciphertext.len()) as u64;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::pin::Pin;
    use std::task::{Context, Poll};

    struct ChunkedReader {
        chunks: Vec<Vec<u8>>,
        idx: usize,
    }

    impl AsyncRead for ChunkedReader {
        fn poll_read(
            mut self: Pin<&mut Self>,
            _cx: &mut Context<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> Poll<io::Result<()>> {
            if self.idx >= self.chunks.len() {
                return Poll::Ready(Ok(()));
            }
            let idx = self.idx;
            let chunk = &self.chunks[idx];
            let take = chunk.len().min(buf.remaining());
            buf.put_slice(&chunk[..take]);
            if take == chunk.len() {
                self.idx += 1;
            } else {
                let remaining = chunk[take..].to_vec();
                self.chunks[idx] = remaining;
            }
            Poll::Ready(Ok(()))
        }
    }

    fn seal_host_rtsp_frame(key: &[u8; 16], seq: u32, plaintext: &str) -> Vec<u8> {
        let cipher = Aes128Gcm::new_from_slice(key).unwrap();
        let iv = build_encrypted_rtsp_iv(seq, b'H');
        let sealed = cipher
            .encrypt(Nonce::from_slice(&iv), plaintext.as_bytes())
            .unwrap();
        let ct = &sealed[..plaintext.len()];
        let tag = &sealed[plaintext.len()..];

        let mut frame = Vec::with_capacity(ENCRYPTED_RTSP_HEADER_SIZE + ct.len());
        frame.extend_from_slice(&(ENCRYPTED_RTSP_BIT | (ct.len() as u32)).to_be_bytes());
        frame.extend_from_slice(&seq.to_be_bytes());
        frame.extend_from_slice(tag);
        frame.extend_from_slice(ct);
        frame
    }

    fn unseal_host_rtsp_frames(key: &[u8; 16], raw: &[u8]) -> Vec<String> {
        let cipher = Aes128Gcm::new_from_slice(key).unwrap();
        let mut frames = Vec::new();
        let mut offset = 0;
        while offset < raw.len() {
            assert!(raw.len() - offset >= ENCRYPTED_RTSP_HEADER_SIZE);
            let type_and_len = u32::from_be_bytes(raw[offset..offset + 4].try_into().unwrap());
            assert_ne!(type_and_len & ENCRYPTED_RTSP_BIT, 0);
            let payload_len = (type_and_len & !ENCRYPTED_RTSP_BIT) as usize;
            let seq = u32::from_be_bytes(raw[offset + 4..offset + 8].try_into().unwrap());
            let tag = &raw[offset + 8..offset + 24];
            offset += ENCRYPTED_RTSP_HEADER_SIZE;
            let ct = &raw[offset..offset + payload_len];
            offset += payload_len;

            let iv = build_encrypted_rtsp_iv(seq, b'H');
            let mut combined = Vec::with_capacity(payload_len + tag.len());
            combined.extend_from_slice(ct);
            combined.extend_from_slice(tag);
            let pt = cipher
                .decrypt(Nonce::from_slice(&iv), combined.as_ref())
                .expect("decrypt frame");
            frames.push(String::from_utf8(pt).unwrap());
        }
        frames
    }

    #[tokio::test]
    async fn plaintext_rtsp_rewrite_matches_tsnet_vectors_across_split_chunks() {
        let port_map = HashMap::from([(47998, 51001), (47999, 51002), (48000, 51003)]);
        let input = concat!(
            "RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: unicast;server_port=47998-47999;source=10.126.126.50\r\n\r\n",
            "RTSP/1.0 200 OK\r\nCSeq: 3\r\nTransport: unicast;server_port=47999\r\n\r\n",
            "RTSP/1.0 200 OK\r\nCSeq: 4\r\nTransport: unicast;server_port=48000;source=10.126.126.50\r\n\r\n",
            "RTSP/1.0 200 OK\r\nCSeq: 5\r\nTransport: unicast;server_port=12345;server_port=479980\r\n\r\n",
        );
        let want = concat!(
            "RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: unicast;server_port=51001-47999;source=10.126.126.50\r\n\r\n",
            "RTSP/1.0 200 OK\r\nCSeq: 3\r\nTransport: unicast;server_port=51002\r\n\r\n",
            "RTSP/1.0 200 OK\r\nCSeq: 4\r\nTransport: unicast;server_port=51003;source=10.126.126.50\r\n\r\n",
            "RTSP/1.0 200 OK\r\nCSeq: 5\r\nTransport: unicast;server_port=12345;server_port=479980\r\n\r\n",
        );

        for chunk_size in [1, 2, 3, 5, 7, 13, input.len()] {
            let chunks: Vec<Vec<u8>> = input
                .as_bytes()
                .chunks(chunk_size)
                .map(|c| c.to_vec())
                .collect();
            let mut out = Vec::new();
            copy_with_rtsp_server_port_rewrite(
                ChunkedReader { chunks, idx: 0 },
                &mut out,
                &port_map,
            )
            .await
            .unwrap();
            assert_eq!(
                String::from_utf8(out).unwrap(),
                want,
                "failed for chunk_size={chunk_size}"
            );
        }
    }

    #[tokio::test]
    async fn encrypted_rtsp_rewrite_handles_length_changes_and_plaintext_fallback() {
        let key = parse_rtsp_key_hex("00112233445566778899AABBCCDDEEFF")
            .unwrap()
            .unwrap();

        let port_map = HashMap::from([
            (47998, 5101),  // 5 -> 4 digits (shrink)
            (4799, 51002),  // 4 -> 5 digits (grow)
            (48000, 51003), // 5 -> 5 digits
        ]);

        let plain_frames = [
            "RTSP/1.0 200 OK\r\nCSeq: 1\r\n\r\na=x-ss-general.featureFlags:1\n",
            "RTSP/1.0 200 OK\r\nCSeq: 2\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=47998\r\nX-SS-Ping-Payload: AAAA\r\n\r\n",
            "RTSP/1.0 200 OK\r\nCSeq: 3\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=4799\r\nX-SS-Connect-Data: 1234\r\n\r\n",
            "RTSP/1.0 200 OK\r\nCSeq: 4\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=48000\r\nX-SS-Ping-Payload: AAAA\r\n\r\n",
        ];
        let want_frames = vec![
            plain_frames[0].to_string(),
            "RTSP/1.0 200 OK\r\nCSeq: 2\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=5101\r\nX-SS-Ping-Payload: AAAA\r\n\r\n".to_string(),
            "RTSP/1.0 200 OK\r\nCSeq: 3\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=51002\r\nX-SS-Connect-Data: 1234\r\n\r\n".to_string(),
            "RTSP/1.0 200 OK\r\nCSeq: 4\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=51003\r\nX-SS-Ping-Payload: AAAA\r\n\r\n".to_string(),
        ];

        let mut wire = Vec::new();
        for (i, pf) in plain_frames.iter().enumerate() {
            wire.extend_from_slice(&seal_host_rtsp_frame(&key, (i + 1) as u32, pf));
        }

        for chunk_size in [1, 5, 19, 64, wire.len()] {
            let chunks: Vec<Vec<u8>> = wire.chunks(chunk_size).map(|c| c.to_vec()).collect();
            let mut out = Vec::new();
            copy_with_rtsp_rewrite_or_encrypted(
                ChunkedReader { chunks, idx: 0 },
                &mut out,
                &port_map,
                Some(key),
            )
            .await
            .unwrap();
            let got = unseal_host_rtsp_frames(&key, &out);
            assert_eq!(got, want_frames, "failed for chunk_size={chunk_size}");
        }

        // Plaintext fallback when key is configured
        let plaintext = b"RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: server_port=47998\r\n\r\n";
        let mut plain_out = Vec::new();
        copy_with_rtsp_rewrite_or_encrypted(&plaintext[..], &mut plain_out, &port_map, Some(key))
            .await
            .unwrap();
        assert_eq!(
            String::from_utf8(plain_out).unwrap(),
            "RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: server_port=5101\r\n\r\n"
        );
    }

    #[test]
    fn parse_rtsp_key_hex_validation() {
        assert_eq!(parse_rtsp_key_hex("").unwrap(), None);
        assert_eq!(parse_rtsp_key_hex("   ").unwrap(), None);
        assert!(parse_rtsp_key_hex("00112233445566778899AABBCCDDEEFF").is_ok());
        assert!(parse_rtsp_key_hex("0011").is_err());
        assert!(parse_rtsp_key_hex("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz").is_err());
    }
}
