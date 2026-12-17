use socket2::SockRef;
use tokio::net::UdpSocket;

/// Target UDP socket buffer size (4 MiB) for high-bitrate GameStream video bursts.
pub const UDP_SOCKET_BUFFER_SIZE: usize = 4 << 20;

/// Best-effort tuning of `SO_RCVBUF` and `SO_SNDBUF` on a local loopback `UdpSocket`.
///
/// On macOS, `kern.ipc.maxsockbuf` often caps single-socket buffers below 4 MiB, returning
/// `ENOBUFS`, so we step down cleanly (`4 MiB -> 2 MiB -> 1 MiB -> 512 KiB`) instead of
/// failing socket creation. On Windows, we also disable `SIO_UDP_CONNRESET` so transient
/// ICMP port-unreachable packets never abort the forwarding loop.
pub fn tune_local_udp_socket(socket: &UdpSocket) -> (Option<usize>, Option<usize>) {
    let sock_ref = SockRef::from(socket);
    let rcv = set_buffer_with_fallback(|sz| sock_ref.set_recv_buffer_size(sz), || {
        sock_ref.recv_buffer_size()
    });
    let snd = set_buffer_with_fallback(|sz| sock_ref.set_send_buffer_size(sz), || {
        sock_ref.send_buffer_size()
    });
    disable_udp_conn_reset(socket);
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

#[cfg(windows)]
fn disable_udp_conn_reset(socket: &UdpSocket) {
    use std::os::windows::io::AsRawSocket;
    use windows_sys::Win32::Networking::WinSock::{SIO_UDP_CONNRESET, SOCKET, WSAIoctl};

    let raw = socket.as_raw_socket() as SOCKET;
    let mut enable: u32 = 0;
    let mut bytes_returned: u32 = 0;
    unsafe {
        let _ = WSAIoctl(
            raw,
            SIO_UDP_CONNRESET,
            (&mut enable as *mut u32).cast(),
            std::mem::size_of::<u32>() as u32,
            std::ptr::null_mut(),
            0,
            &mut bytes_returned,
            std::ptr::null_mut(),
            None,
        );
    }
}

#[cfg(not(windows))]
fn disable_udp_conn_reset(_socket: &UdpSocket) {}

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
