import CMB3D
import Foundation
import MB3DKit
import Metal
import simd

/// A snapshot of measured display samples. Keep one per scene and content
/// revision. Project a value copy off the UI thread, never a reconstructed image.
public struct MotionCache: Sendable {
    public struct Preview: Sendable {
        public let rgba: Data
        public let width, height: Int
        /// Directly covered sampling sites per stride-four offset, in row-major order.
        public let coverage: [Int]
        public let reused: Int
        /// Optional one-ray-per-cell plan for the next preview of the same size.
        public let cells: [UInt8]?
    }

    private struct Layer: Sendable {
        let frame: Frame
        let width, height, revision: Int
        let lattice: Lattice?
        let cells: [UInt8]?
        let camera: MB3DCamera
        let lens: MB3DFrameProjection
        var expires: ContinuousClock.Instant?
    }

    private var layers: [Layer] = []
    private static let maxSamples = (1 << 18) - 1
    public init() {}

    /// Age a stationary source only once movement starts.
    public mutating func move() {
        let now = ContinuousClock.now
        layers.removeAll { ($0.expires ?? now) < now }
        for i in layers.indices where layers[i].expires == nil {
            layers[i].expires = now + .milliseconds(650)
        }
    }

    /// Supply an original dense result or one unfilled lattice. A completed
    /// dense result supersedes all previous views. Revisions identify cameras.
    public mutating func insert(_ frame: Frame, from scene: Scene, width: Int, height: Int,
                                lattice: Lattice?, revision: Int, current: Bool) {
        insert(frame, from: scene, width: width, height: height, lattice: lattice,
               revision: revision, current: current, cells: nil)
    }

    /// Keep a packed preview with the exact offsets used to render it.
    public mutating func insert(_ frame: Frame, from scene: Scene, width: Int, height: Int,
                                lattice: Lattice?, revision: Int, current: Bool, cells: [UInt8]?) {
        if let cells {
            guard lattice == Lattice(stride: 4, x: 0, y: 0), width <= 192, height <= 192,
                  cells.count == frame.depth.count else { return }
        }
        let stride = lattice?.stride ?? 1, x = lattice?.x ?? 0, y = lattice?.y ?? 0
        guard (lattice == nil || stride == 4), (0..<stride).contains(x), (0..<stride).contains(y),
              (1...4096).contains(width), (1...4096).contains(height), x < width, y < height,
              frame.width == (width-x+stride-1)/stride, frame.height == (height-y+stride-1)/stride,
              frame.depth.count == frame.width * frame.height, frame.rgba.count == frame.depth.count * 4,
              frame.depth.count <= Self.maxSamples, let camera = scene.camera,
              let lens = scene.projection(width: width, height: height) else { return }
        if lattice == nil { layers.removeAll() }
        let now = ContinuousClock.now
        layers.removeAll { ($0.expires ?? now) < now }
        layers.insert(Layer(frame: frame, width: width, height: height, revision: revision,
                            lattice: lattice, cells: cells, camera: camera, lens: lens,
                            expires: current ? nil : now + .milliseconds(650)), at: 0)
        while layers.count > 12 || layers.reduce(0, { $0 + $1.frame.depth.count }) > Self.maxSamples {
            layers.removeLast()
        }
    }

    private struct Pipelines {
        let queue: MTLCommandQueue
        let project, display, resolve, select: MTLComputePipelineState
        init?() {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: cacheSource, options: nil),
                  let a = library.makeFunction(name: "projectHits"), let b = library.makeFunction(name: "displayHits"),
                  let c = library.makeFunction(name: "resolveHistory"),
                  let selector = library.makeFunction(name: "selectCells"),
                  let select = try? device.makeComputePipelineState(function: selector),
                  let resolve = try? device.makeComputePipelineState(function: c),
                  let project = try? device.makeComputePipelineState(function: a),
                  let display = try? device.makeComputePipelineState(function: b) else { return nil }
            self.queue = queue
            self.project = project
            self.display = display
            self.resolve = resolve
            self.select = select
        }
    }
    private static let gpu = Pipelines()
    public static func prepare() -> Bool { gpu != nil }

    /// A bounded display pass on its own Metal queue. Nil leaves the caller's
    /// original preview intact. The SDK's frame, work counters and export are untouched.
    public func project(to scene: Scene, width: Int, height: Int, revision: Int) -> Preview? {
        project(to: scene, width: width, height: height, revision: revision, samplingWidth: width, samplingHeight: height)
    }

    /// Resolve directly onto the history grid. Coverage is still measured at
    /// the positions the next lattice can actually sample. Both grids have
    /// the same view, with independent rounding to whole pixels.
    public func project(to scene: Scene, width: Int, height: Int, revision: Int,
                        samplingWidth: Int, samplingHeight: Int) -> Preview? {
        project(to: scene, width: width, height: height, revision: revision,
                samplingWidth: samplingWidth, samplingHeight: samplingHeight, selectCells: false)
    }

    public func project(to scene: Scene, width: Int, height: Int, revision: Int,
                        samplingWidth: Int, samplingHeight: Int, selectCells: Bool) -> Preview? {
        let now = ContinuousClock.now
        let active = layers.filter { ($0.expires ?? now) >= now }
        let n = active.reduce(0) { $0 + $1.frame.depth.count }
        guard n > 0, (1...256).contains(width), (1...256).contains(height),
              samplingWidth > 0, samplingWidth <= width, samplingHeight > 0, samplingHeight <= height,
              let target = scene.camera, let lens = scene.projection(width: width, height: height),
              let gpu = Self.gpu, let command = gpu.queue.makeCommandBuffer() else { return nil }
        let separate = samplingWidth != width || samplingHeight != height
        let pixels = width * height
        let cellCount = ((samplingWidth + 3) / 4) * ((samplingHeight + 3) / 4)
        guard !selectCells || max(samplingWidth, samplingHeight) <= 192 else { return nil }
        func buffer(_ bytes: Int) -> MTLBuffer? {
            gpu.queue.device.makeBuffer(length: bytes, options: .storageModeShared)
        }
        guard let colors = buffer(4*n), let depths = buffer(2*n), let winners = buffer(4*pixels),
              let out = buffer(4*pixels), let counts = buffer(18*4),
              let clear = command.makeBlitCommandEncoder() else { return nil }
        clear.fill(buffer: winners, range: 0..<winners.length, value: 255)
        clear.fill(buffer: counts, range: 0..<counts.length, value: 0)
        clear.endEncoding()
        guard let enc = command.makeComputeCommandEncoder() else { return nil }
        func dispatch(_ count: Int, _ pipeline: MTLComputePipelineState) {
            enc.setComputePipelineState(pipeline)
            enc.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
        }
        typealias Vector = (Double, Double, Double)
        func vec(_ v: Vector) -> SIMD3<Double> { SIMD3(v.0, v.1, v.2) }
        enc.setBuffer(depths, offset: 0, index: 0)
        enc.setBuffer(winners, offset: 0, index: 1)
        var base: UInt32 = 0
        for layer in active {
            let frame = layer.frame, camera = layer.camera, source = layer.lens
            frame.rgba.withUnsafeBytes { bytes in
                colors.contents().advanced(by: Int(base)*4).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
            }
            frame.depth.withUnsafeBytes { bytes in
                depths.contents().advanced(by: Int(base)*2).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
            }
            // Subtract the eyes in FP64 before converting to target pixel units.
            let delta = (vec(camera.eye) - vec(target.eye)) / lens.step
            func row(_ axis: Vector) -> SIMD4<Float> {
                let t = vec(axis)
                return SIMD4(Float(dot(t,vec(camera.right))), Float(dot(t,vec(camera.up))),
                             Float(dot(t,vec(camera.forward))), Float(dot(t,delta)))
            }
            let exact = layer.revision == revision && layer.width == samplingWidth && layer.height == samplingHeight
            let params: [SIMD4<Float>] = [
                row(target.right), row(target.up), row(target.forward),
                SIMD4(Float(source.step/lens.step), Float(source.fan*source.step),
                      Float(source.inverse_z_mul), Float(source.depth_scale/lens.step)),
                SIMD4(Float(source.planar_z), Float(lens.planar_z), Float(lens.fan*lens.step), exact ? 1 : 0),
                SIMD4(Float(layer.width), Float(layer.height), Float(width), Float(height)),
                SIMD4(Float(frame.width), Float(layer.lattice?.stride ?? 1),
                      layer.cells == nil ? Float(layer.lattice?.x ?? 0) : -1, Float(layer.lattice?.y ?? 0))
            ]
            params.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 2) }
            enc.setBytes(&base, length: 4, index: 3)
            if let cells = layer.cells {
                cells.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 4) }
            } else {
                enc.setBytes(&base, length: 4, index: 4)
            }
            dispatch(frame.depth.count, gpu.project)
            base += UInt32(frame.depth.count)
        }
        enc.endEncoding()
        guard let fill = command.makeComputeCommandEncoder() else { return nil }
        let pipeline = separate ? gpu.resolve : gpu.display
        fill.setComputePipelineState(pipeline)
        for (i,b) in [winners,colors,out,counts].enumerated() { fill.setBuffer(b, offset: 0, index: i) }
        var size = SIMD4(UInt32(width), UInt32(height), UInt32(samplingWidth), UInt32(samplingHeight))
        fill.setBytes(&size, length: separate ? 16 : 8, index: 4)
        fill.dispatchThreads(MTLSize(width: pixels, height: 1, depth: 1),
                             threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
        var selection: MTLBuffer?
        if selectCells {
            guard let sites = buffer(cellCount) else { fill.endEncoding(); return nil }
            selection = sites
            var phase = UInt32(truncatingIfNeeded: revision)
            fill.setComputePipelineState(gpu.select)
            fill.setBuffer(sites, offset: 0, index: 1)
            fill.setBytes(&size, length: 16, index: 2)
            fill.setBytes(&phase, length: 4, index: 3)
            fill.dispatchThreads(MTLSize(width: cellCount, height: 1, depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: gpu.select.threadExecutionWidth, height: 1, depth: 1))
        }
        fill.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        guard command.status == .completed else { return nil }
        let stats = counts.contents().bindMemory(to: UInt32.self, capacity: 18)
        guard Int(stats[17]) * 50 <= pixels else { return nil }
        return Preview(rgba: Data(bytes: out.contents(), count: out.length), width: width, height: height,
                       coverage: (0..<16).map { Int(stats[$0]) }, reused: Int(stats[16]),
                       cells: selection.map { Array(UnsafeBufferPointer(start: $0.contents().assumingMemoryBound(to: UInt8.self),
                                                                        count: cellCount)) })
    }
}
