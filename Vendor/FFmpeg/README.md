# FFmpeg for MotionSentry

FFmpeg 8 dynamic frameworks (LGPL v3) from github.com/kingslay/FFmpegKit, cut down
to the iPhone/iPad (ios-arm64) slice only:

- Libavformat — network protocols and containers (RTSP, RTMP, UDP, MPEG-TS, FLV)
- Libavcodec — decoders; H.264/H.265 go through Apple's VideoToolbox hardware decoder
- Libavutil, Libswresample, libzvbi — runtime dependencies of the two above

Each framework's Info.plist was edited: CFBundleIdentifier set to
com.connor.parkingsentry.ffmpeg.<name> and MinimumOSVersion to 17.0, so App Store
Connect validation accepts them. Xcode re-signs them on embed.

Used only by Sources/MotionSentry/StreamFeed.swift.
