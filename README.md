# CloudPhone iOS

Pure Swift iOS client for cloud & personal Android devices.

- Hardware H.264 decoding via `AVSampleBufferDisplayLayer` (off-main-thread).
- Low-latency WebSocket transport via `Network.framework` (`TCP_NODELAY`) with isolated control lane.
- Native CoreAudio (`AVAudioEngine`) playback with soft limiter.
- Optional sync endpoint configurable in-app or via `SYNC_ENDPOINT` GitHub Actions secret.
