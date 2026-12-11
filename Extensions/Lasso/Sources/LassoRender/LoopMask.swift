import Accelerate
import CoreGraphics
import Metal
import simd

/// The "lit" area inside finished loops, as a small feathered coverage texture
/// (one texel per four points; the soft edge hides the low resolution). Drawn on the CPU with Core Graphics only when
/// the set of loops changes; the shader samples it smoothly.
enum LoopMask {
    static let texelsPerPoint: CGFloat = 0.25

    /// Draws the mask and encodes its upload into `commandBuffer`, into a
    /// private (GPU-tiled) texture: sampling it every pixel stays cheap.
    static func texture(for loops: [PathSample], size: CGSize, commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        let device = commandBuffer.device
        let w = max(Int((size.width * texelsPerPoint).rounded(.up)), 1)
        let h = max(Int((size.height * texelsPerPoint).rounded(.up)), 1)
        let rowBytes = (w + 15) & ~15
        var pixels = [UInt8](repeating: 0, count: rowBytes * h)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: rowBytes, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            // Display-local points, y down, onto the texture's top-left origin.
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: texelsPerPoint, y: -texelsPerPoint)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.setShouldAntialias(true)
            for loop in loops where loop.count > 2 {
                ctx.beginPath()
                ctx.move(to: CGPoint(x: CGFloat(loop.points[0].x), y: CGFloat(loop.points[0].y)))
                for p in loop.points.dropFirst() { ctx.addLine(to: CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))) }
                ctx.closePath()
                // Non-zero winding: going round twice still lights the middle.
                ctx.fillPath(using: .winding)
            }
            return true
        }
        guard drawn else { return nil }
        feather(&pixels, width: w, height: h, rowBytes: rowBytes)

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc),
              let staging = pixels.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }),
              let blit = commandBuffer.makeBlitCommandEncoder() else { return nil }
        tex.label = "Lasso loops"
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: rowBytes, sourceBytesPerImage: rowBytes * h,
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: tex, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin())
        blit.endEncoding()
        return tex
    }

    /// Two tent passes, close to a Gaussian, for a soft spotlight edge.
    private static func feather(_ pixels: inout [UInt8], width: Int, height: Int, rowBytes: Int) {
        var scratch = [UInt8](repeating: 0, count: pixels.count)
        let kernel: UInt32 = 5
        pixels.withUnsafeMutableBytes { a in
            scratch.withUnsafeMutableBytes { b in
                var src = vImage_Buffer(data: a.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
                var dst = vImage_Buffer(data: b.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
                vImageTentConvolve_Planar8(&src, &dst, nil, 0, 0, kernel, kernel, 0, vImage_Flags(kvImageEdgeExtend))
                vImageTentConvolve_Planar8(&dst, &src, nil, 0, 0, kernel, kernel, 0, vImage_Flags(kvImageEdgeExtend))
            }
        }
    }

    /// A 1×1 black texture for "no loops".
    static func empty(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        var zero: UInt8 = 0
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 1)
        return tex
    }
}
