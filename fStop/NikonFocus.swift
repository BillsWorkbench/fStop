import Foundation
import ImageIO

// D700 FX, 51-point phase detect. Nikon AFInfo2 0100 (ExifTool Nikon tag
// documentation). Grid calibration from capricorn8's D700 Focus-Points measurements.
nonisolated struct NikonFocus: Sendable {
    let name: String
    let point: CGPoint
    let orientation: Int

    static func read(_ url: URL) -> Self? {
        guard url.pathExtension.lowercased() == "nef",
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let tiff = props["{TIFF}"] as? [String: Any], tiff["Model"] as? String == "NIKON D700" else { return nil }
        guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return parse(bytes, orientation: props["Orientation"] as? Int ?? 1)
    }

    static func parse(_ data: Data, orientation: Int) -> Self? {
        // Edited NEFs can place the first directory after the raw image.
        let bytes = data[data.startIndex...]
        func number(_ offset: Int, _ count: Int, _ little: Bool) -> Int? {
            guard offset >= 0, offset + count <= bytes.count else { return nil }
            return (0..<count).reduce(0) { ($0 << 8) | Int(bytes[offset + (little ? count-1-$1 : $1)]) }
        }
        func tag(_ id: Int, base: Int, directory: Int? = nil) -> Int? {
            guard let order = number(base, 2, false), order == 0x4949 || order == 0x4d4d else { return nil }
            let little = order == 0x4949
            guard number(base+2, 2, little) == 42, let first = number(base+4, 4, little) else { return nil }
            let start = directory ?? base+first
            guard let count = number(start, 2, little), start+2+count*12 <= bytes.count else { return nil }
            for i in 0..<count {
                let field = start+2+i*12
                if number(field, 2, little) == id, let value = number(field+8, 4, little) { return base+value }
            }
            return nil
        }
        guard let exif = tag(0x8769, base: 0), let maker = tag(0x927c, base: 0, directory: exif),
              maker+10 <= bytes.count, bytes[maker..<(maker+6)].elementsEqual("Nikon\0".utf8),
              let af = tag(0xb7, base: maker+10), af+8 <= bytes.count,
              bytes[af..<(af+4)].elementsEqual("0100".utf8), bytes[af+6] == 1 else { return nil }
        let names = "C6 B6 A5 D6 E5 C7 B7 A6 D7 E6 C5 B5 A4 D5 E4 C8 B8 A7 D8 E7 C9 B9 A8 D9 E8 C10 B10 A9 D10 E9 C11 B11 D11 C4 B4 A3 D4 E3 C3 B3 A2 D3 E2 C2 B2 A1 D2 E1 C1 B1 D1".split(separator: " ")
        let index = Int(bytes[af+7])-1
        guard names.indices.contains(index) else { return nil }
        let name = names[index]
        let row = Int(name.utf8.first!) - 65
        let column = Int(name.dropFirst())! + (row == 0 || row == 4 ? 1 : 0)
        let x = [1068,1268,1468,1668,1908,2128,2348,2588,2788,2988,3188][column-1]
        let y = 1416 + (row-2) * ((5...7).contains(column) ? 215 : 180)
        return Self(name: String(name), point: CGPoint(x: Double(x)/4256, y: Double(y)/2832), orientation: orientation)
    }

    // Normalized top-left image coordinates, transformed in renderer order.
    func projected(_ adjustments: PhotoAdjustments) -> CGPoint? {
        var x = point.x, y = point.y
        var size = CGSize(width: 4256, height: 2832)
        if [2,4,5,7].contains(orientation) { x = 1-x }
        func turn() { (x,y) = (1-y,x); size = CGSize(width: size.height, height: size.width) }
        switch orientation {
        case 3,4: turn(); turn()
        case 5,8: turn(); turn(); turn()
        case 6,7: turn()
        default: break
        }
        let amount = adjustments.distortion * 0.0015
        if amount != 0 {
            let radius = 2 * ((x-0.5)*(x-0.5) + (y-0.5)*(y-0.5))
            var scale = 1.0
            for _ in 0..<8 { scale = (1+max(0,amount))/(1+amount*radius*scale*scale) }
            x = 0.5+(x-0.5)*scale; y = 0.5+(y-0.5)*scale
        }
        for _ in 0..<adjustments.clockwiseTurns { turn() }
        let crop = adjustments.crop, angle = crop.angle * .pi / 180
        let dx = (x-0.5)*size.width, dy = (y-0.5)*size.height
        let extent = PhotoCrop.straightenedSize(size, angle: crop.angle)
        x = (0.5+(dx*cos(angle)-dy*sin(angle))/extent.width-crop.x)/crop.width
        y = (0.5+(dx*sin(angle)+dy*cos(angle))/extent.height-crop.y)/crop.height
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }
}
