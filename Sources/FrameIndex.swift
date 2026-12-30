import CoreGraphics
import Libavcodec
import Libavformat
import Libavutil

/// Lists the timestamp of every video frame using FFmpeg, so it works for MKV as well as MP4
/// and stays correct with a variable frame rate. Nothing is decoded; only packets are read.
enum FrameIndex {
    /// The picture size as shown, allowing for phone videos stored sideways.
    static func size(of url: URL) -> CGSize {
        var context: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&context, url.path, nil, nil) >= 0 else { return .zero }
        defer { avformat_close_input(&context) }
        guard let format = context, avformat_find_stream_info(format, nil) >= 0 else { return .zero }
        let video = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard video >= 0, let parameters = format.pointee.streams?[Int(video)]?.pointee.codecpar else { return .zero }

        let size = CGSize(width: Int(parameters.pointee.width), height: Int(parameters.pointee.height))
        var sideways = false
        if let data = av_packet_side_data_get(parameters.pointee.coded_side_data,
                                              parameters.pointee.nb_coded_side_data,
                                              AV_PKT_DATA_DISPLAYMATRIX),
           let bytes = data.pointee.data {
            let angle = bytes.withMemoryRebound(to: Int32.self, capacity: 9) { av_display_rotation_get($0) }
            sideways = angle.isFinite && Int(abs(angle).rounded()) % 180 == 90
        }
        return sideways ? CGSize(width: size.height, height: size.width) : size
    }

    static func times(of url: URL) -> [Double] {
        var context: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&context, url.path, nil, nil) >= 0 else { return [] }
        defer { avformat_close_input(&context) }
        guard let format = context, avformat_find_stream_info(format, nil) >= 0 else { return [] }

        let video = av_find_best_stream(format, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard video >= 0, let streams = format.pointee.streams else { return [] }
        for i in 0..<Int(format.pointee.nb_streams) where i != Int(video) {
            streams[i]?.pointee.discard = AVDISCARD_ALL
        }
        guard let stream = streams[Int(video)], stream.pointee.time_base.den != 0 else { return [] }

        let unit = Double(stream.pointee.time_base.num) / Double(stream.pointee.time_base.den)
        let noValue = Int64.min  // AV_NOPTS_VALUE
        // The player counts time from the start of the file, so do the same.
        let start = format.pointee.start_time == noValue ? 0 : Double(format.pointee.start_time) / 1_000_000

        var buffer = av_packet_alloc()
        defer { av_packet_free(&buffer) }
        guard let packet = buffer else { return [] }

        var times: [Double] = []
        while !Task.isCancelled, av_read_frame(format, packet) >= 0 {
            let discarded = packet.pointee.flags & 0x0004 != 0  // AV_PKT_FLAG_DISCARD
            if packet.pointee.stream_index == video && !discarded {
                let stamp = packet.pointee.pts != noValue ? packet.pointee.pts : packet.pointee.dts
                if stamp != noValue { times.append(Double(stamp) * unit - start) }
            }
            av_packet_unref(packet)
        }
        return times.filter { $0 > -0.001 }.sorted()
    }

    /// The frame on screen at a given time.
    static func nearest(to time: Double, in times: [Double]) -> Int {
        var low = 0
        var high = times.count - 1
        while low < high {
            let mid = (low + high) / 2
            if times[mid] < time { low = mid + 1 } else { high = mid }
        }
        if low > 0 && time - times[low - 1] <= times[low] - time { return low - 1 }
        return max(low, 0)
    }
}
