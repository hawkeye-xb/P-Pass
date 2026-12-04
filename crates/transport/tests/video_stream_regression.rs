//! Integration regression test for `VideoRangeStream` public API (#2298):
//! closing one stream leaves another stream to the same provider healthy, and
//! invalid / empty / pre-cancelled reads fail without breaking subsequent reads.

use std::fs;
use std::net::SocketAddr;
use std::time::Duration;

use tokio_util::sync::CancellationToken;
use transport::{
    Blobs, IrohTransport, TransportConfig, VideoRangeStream, ALPN_BLOBS, MAX_VIDEO_RANGE_READ_BYTES,
};

fn loopback_v4() -> TransportConfig {
    let mut cfg = TransportConfig::loopback(vec![ALPN_BLOBS.to_owned()]);
    cfg.bind_addr = Some(SocketAddr::from(([127, 0, 0, 1], 0)));
    cfg
}

fn deterministic_video(len: usize, seed: u64) -> Vec<u8> {
    let mut out = Vec::with_capacity(len);
    let mut s = seed;
    while out.len() < len {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        let bytes = s.to_le_bytes();
        let take = (len - out.len()).min(bytes.len());
        out.extend_from_slice(&bytes[..take]);
    }
    if out.len() >= 16 {
        out[4..12].copy_from_slice(b"ftypmp42");
    }
    out
}

#[tokio::test(flavor = "multi_thread")]
async fn independent_streams_close_isolated_and_rejected_reads_preserve_stream() {
    const TOTAL: usize = 512 * 1024;
    let dir = tempfile::tempdir().unwrap();
    let payload = deterministic_video(TOTAL, 0x2298_0002);
    let src = dir.path().join("video.mp4");
    fs::write(&src, &payload).unwrap();
    let hash = *blake3::hash(&payload).as_bytes();

    let ptp = IrohTransport::bind(loopback_v4()).await.unwrap();
    let mut pblobs = Blobs::open(&ptp, &dir.path().join("provider-store"))
        .await
        .unwrap();
    pblobs.serve();
    let ticket = pblobs.push(hash, &src).await.unwrap();

    let ctp = IrohTransport::bind(loopback_v4()).await.unwrap();
    let stream_a = VideoRangeStream::open(
        &ctp,
        &dir.path().join("stream-a"),
        &ticket,
        TOTAL as u64,
        Duration::from_secs(10),
    )
    .await
    .unwrap();
    let stream_b = VideoRangeStream::open(
        &ctp,
        &dir.path().join("stream-b"),
        &ticket,
        TOTAL as u64,
        Duration::from_secs(10),
    )
    .await
    .unwrap();

    let tok = CancellationToken::new();
    assert_eq!(
        stream_a.read_range(0, 4096, &tok).await.unwrap(),
        payload[..4096]
    );
    assert_eq!(
        stream_b.read_range(0, 4096, &tok).await.unwrap(),
        payload[..4096]
    );

    // Closing stream A must keep stream B usable on its own transport connection.
    stream_a.close().await;
    assert_eq!(
        stream_b.read_range(384 * 1024, 4096, &tok).await.unwrap(),
        payload[384 * 1024..384 * 1024 + 4096]
    );

    // Rejected/empty/cancelled reads fail or no-op cleanly without corrupting stream B.
    assert!(stream_b
        .read_range(0, MAX_VIDEO_RANGE_READ_BYTES + 1, &CancellationToken::new())
        .await
        .is_err());
    assert!(stream_b
        .read_range(0, 0, &CancellationToken::new())
        .await
        .unwrap()
        .is_empty());
    let cancelled = CancellationToken::new();
    cancelled.cancel();
    assert!(stream_b.read_range(0, 4096, &cancelled).await.is_err());

    assert_eq!(
        stream_b.read_range(262_144, 4096, &tok).await.unwrap(),
        payload[262_144..266_240]
    );

    stream_b.close().await;
    pblobs.close().await;
    ctp.close().await;
    ptp.close().await;
}
