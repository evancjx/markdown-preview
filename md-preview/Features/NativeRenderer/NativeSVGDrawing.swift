//
//  NativeSVGDrawing.swift
//  md-preview
//
//  An SVG drawing that the core draws: one with an animation in it.
//

import Foundation
import MDCore

/// The core's drawing of an SVG file (`mdcore_svg_open_image`, `svg.odin`). The
/// core draws the part of SVG that export tools write, with its
/// animation, which the system does not play and draws wrong. A file
/// with something else does not open here, and the store draws it with
/// the system; a file that the core rejects is not given another decoder.
nonisolated final class NativeSVGDrawing: NativeVectorDrawing, @unchecked Sendable {
    /// The drawing of the core. One thread at a time uses it: the store
    /// has a lock for each picture.
    private let handle: UnsafeMutableRawPointer
    let width: Double
    let height: Double
    let duration: Double
    let repeats: Bool

    private init(_ opened: UnsafeMutableRawPointer) {
        handle = opened
        var width = 0.0, height = 0.0, duration = 0.0, repeats = false
        mdcore_svg_info(opened, &width, &height, &duration, &repeats)
        self.width = width
        self.height = height
        self.duration = duration
        self.repeats = repeats
    }

    private static func open(_ data: Data) -> NativeVectorDrawingOpen {
        var refuseFallback = false
        let opened = data.withUnsafeBytes { mdcore_svg_open_image($0.baseAddress, $0.count, &refuseFallback) }
        guard let opened else { return refuseFallback ? .rejected : .unsupported }
        return .opened(NativeSVGDrawing(opened))
    }

    deinit {
        mdcore_svg_close(handle)
    }

    /// The last picture that was drawn, with the state of the animation
    /// and the size that it is of: a time with the same state (a wait in
    /// the animation) is the same picture, with no draw.
    private var last: (state: UInt64, width: Int, height: Int, bytes: Data)?

    func draw(time: Double, width: Int, height: Int) -> Data? {
        guard width > 0, height > 0 else { return nil }
        let state = duration > 0 ? mdcore_svg_state(handle, time) : 0
        if let last, last.state == state, last.width == width, last.height == height { return last.bytes }
        var bytes = Data(count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes {
            mdcore_svg_draw(handle, time, width, height, $0.baseAddress, width * 4)
        }
        guard drawn else { return nil }
        last = (state, width, height, bytes)
        return bytes
    }

    /// The store opens each SVG with the core first, from now on.
    static func register() {
        NativeVectorDrawings.open = { open($0) }
    }
}
