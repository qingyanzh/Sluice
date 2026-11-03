//! One IP packet per frame: u32 big-endian length, followed by the packet.
//! Keeps Unix stream boundaries from leaking into the IP stack.
use std::{
    io,
    pin::Pin,
    task::{Context, Poll},
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

pub struct PacketBridge<S> {
    wire: S,
    head: [u8; 4],
    head_len: usize,
    packet: Vec<u8>,
    packet_len: usize,
    output: Vec<u8>,
    output_at: usize,
}
impl<S> PacketBridge<S> {
    pub fn new(wire: S) -> Self {
        Self {
            wire,
            head: [0; 4],
            head_len: 0,
            packet: Vec::new(),
            packet_len: 0,
            output: Vec::new(),
            output_at: 0,
        }
    }
}
impl<S: AsyncRead + Unpin> AsyncRead for PacketBridge<S> {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        out: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let this = self.get_mut();
        while this.head_len < 4 {
            let mut buf = ReadBuf::new(&mut this.head[this.head_len..]);
            std::task::ready!(Pin::new(&mut this.wire).poll_read(cx, &mut buf))?;
            let count = buf.filled().len();
            if count == 0 {
                return if this.head_len == 0 {
                    Poll::Ready(Ok(()))
                } else {
                    Poll::Ready(Err(io::ErrorKind::UnexpectedEof.into()))
                };
            }
            this.head_len += count;
        }
        let length = u32::from_be_bytes(this.head) as usize;
        if !(20..=65535).contains(&length) || length > out.remaining() {
            return Poll::Ready(Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid IP packet length",
            )));
        }
        this.packet.resize(length, 0);
        while this.packet_len < length {
            let mut buf = ReadBuf::new(&mut this.packet[this.packet_len..]);
            std::task::ready!(Pin::new(&mut this.wire).poll_read(cx, &mut buf))?;
            let count = buf.filled().len();
            if count == 0 {
                return Poll::Ready(Err(io::ErrorKind::UnexpectedEof.into()));
            }
            this.packet_len += count;
        }
        out.put_slice(&this.packet);
        this.head_len = 0;
        this.packet_len = 0;
        Poll::Ready(Ok(()))
    }
}
impl<S: AsyncWrite + Unpin> AsyncWrite for PacketBridge<S> {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        packet: &[u8],
    ) -> Poll<io::Result<usize>> {
        let this = self.get_mut();
        if this.output.is_empty() {
            if packet.len() > 65535 {
                return Poll::Ready(Err(io::ErrorKind::InvalidInput.into()));
            }
            this.output
                .extend_from_slice(&(packet.len() as u32).to_be_bytes());
            this.output.extend_from_slice(packet);
        }
        while this.output_at < this.output.len() {
            let count = std::task::ready!(
                Pin::new(&mut this.wire).poll_write(cx, &this.output[this.output_at..])
            )?;
            if count == 0 {
                return Poll::Ready(Err(io::ErrorKind::WriteZero.into()));
            }
            this.output_at += count;
        }
        let count = this.output.len() - 4;
        this.output.clear();
        this.output_at = 0;
        Poll::Ready(Ok(count))
    }
    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().wire).poll_flush(cx)
    }
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.get_mut().wire).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    #[tokio::test]
    async fn segmented_frames_keep_packet_boundaries_and_reject_truncation() {
        let (mut sender, receiver) = tokio::io::duplex(7);
        let task = tokio::spawn(async move {
            for byte in (24u32.to_be_bytes())
                .into_iter()
                .chain([0x45; 24])
                .chain(20u32.to_be_bytes())
                .chain([0x60; 20])
            {
                sender.write_all(&[byte]).await.unwrap();
            }
            sender.write_all(&[0, 0]).await.unwrap();
        });
        let mut bridge = PacketBridge::new(receiver);
        let mut packet = [0; 1500];
        assert_eq!(bridge.read(&mut packet).await.unwrap(), 24);
        assert_eq!(&packet[..24], &[0x45; 24]);
        assert_eq!(bridge.read(&mut packet).await.unwrap(), 20);
        assert_eq!(&packet[..20], &[0x60; 20]);
        assert_eq!(
            bridge.read(&mut packet).await.unwrap_err().kind(),
            io::ErrorKind::UnexpectedEof
        );
        task.await.unwrap();
    }
    #[tokio::test]
    async fn partial_writes_emit_exactly_one_frame() {
        let (sender, mut receiver) = tokio::io::duplex(3);
        let task = tokio::spawn(async move {
            let mut bridge = PacketBridge::new(sender);
            bridge.write_all(&[0x45; 30]).await.unwrap();
            bridge.shutdown().await.unwrap();
        });
        let mut bytes = Vec::new();
        receiver.read_to_end(&mut bytes).await.unwrap();
        assert_eq!(&bytes[..4], &30u32.to_be_bytes());
        assert_eq!(&bytes[4..], &[0x45; 30]);
        task.await.unwrap();
    }
}
