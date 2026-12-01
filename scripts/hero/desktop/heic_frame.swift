// Writes one image of a (dynamic) HEIC wallpaper as JPEG: swift heic_frame.swift in.heic out.jpg index
// macOS wallpapers keep a light and a dark version (and sometimes more) in one file.
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 4, let index = Int(args[3]),
      let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil) else {
    FileHandle.standardError.write("usage: heic_frame.swift in.heic out.jpg index\n".data(using: .utf8)!)
    exit(2)
}
let count = CGImageSourceGetCount(source)
guard let image = CGImageSourceCreateImageAtIndex(source, min(index, count - 1), nil),
      let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL,
                                                        UTType.jpeg.identifier as CFString, 1, nil) else { exit(1) }
CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
exit(CGImageDestinationFinalize(destination) ? 0 : 1)
