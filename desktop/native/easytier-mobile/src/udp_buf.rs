use socket2::SockRef;
use tokio::net::UdpSocket;

/// Target UDP socket buffer size (4 MiB) for high-bitrate GameStream video bursts.
pub const UDP_SOCKET_BUFFER_SIZE: usize = 4 << 20;

/// Best-effort tuning of `SO_RCVBUF` and `SO_SNDBUF` on a local loopback `UdpSocket`.
///
/// Mobile OS kernels (iOS `kern.ipc.maxsockbuf` and Android `rmem_max`/`wmem_max`) may cap
/// single-socket buffers below 4 MiB, returning `ENOBUFS` or clamping. Stepping down cleanly
/// (`4 MiB -> 2 MiB -> 1 MiB -> 512 KiB`) maximizes burst headroom without failing socket creation.
pub fn tune_local_udp_socket(socket: &UdpSocket) -> (Option<usize>, Option<usize>) {
    let sock_ref = SockRef::from(socket);
    let rcv = set_buffer_with_fallback(
        |sz| sock_ref.set_recv_buffer_size(sz),
        || sock_ref.recv_buffer_size(),
    );
    let snd = set_buffer_with_fallback(
        |sz| sock_ref.set_send_buffer_size(sz),
        || sock_ref.send_buffer_size(),
    );
    (rcv, snd)
}

fn set_buffer_with_fallback<Set, Get>(set: Set, get: Get) -> Option<usize>
where
    Set: Fn(usize) -> std::io::Result<()>,
    Get: Fn() -> std::io::Result<usize>,
{
    for target in [
        UDP_SOCKET_BUFFER_SIZE,
        UDP_SOCKET_BUFFER_SIZE / 2,
        UDP_SOCKET_BUFFER_SIZE / 4,
        UDP_SOCKET_BUFFER_SIZE / 8,
    ] {
        if set(target).is_ok() {
            return get().ok().or(Some(target));
        }
    }
    get().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn tune_local_udp_socket_succeeds_without_error() {
        let sock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let (rcv, snd) = tune_local_udp_socket(&sock);
        assert!(rcv.unwrap_or(0) > 0);
        assert!(snd.unwrap_or(0) > 0);
    }
}
