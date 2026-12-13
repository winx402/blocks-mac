import SwiftUI

/// Two cubic halves with horizontal tangents. Every rail uses the same x
/// parameters so the order at the endpoints is maintained along the curve.
struct DeviceCurveLayout {
    let count: Int
    let size: CGSize

    var spacing: CGFloat { min(40, (size.height - 28) / CGFloat(max(count - 1, 1))) }
    func center(_ index: Int) -> CGFloat {
        size.height / 2 + (CGFloat(index) - CGFloat(count - 1) / 2) * spacing
    }
    func port(_ index: Int) -> CGFloat {
        let offset = CGFloat(index) - CGFloat(count - 1) / 2
        return size.height / 2 + offset * min(5, 24 / CGFloat(max(count - 1, 1)))
    }
    func point(_ index: Int, progress t: CGFloat, right: Bool) -> CGPoint {
        let v = t * t * (3 - 2 * t)
        let distance = max(1, size.width / 2 - 25)
        let x = 5 + distance * (3 * (1-t) * (1-t) * t * 0.42 + 3 * (1-t) * t * t * 0.58 + t*t*t)
        return CGPoint(x: right ? size.width - x : x, y: port(index) + (center(index) - port(index)) * v)
    }
    func rail(_ index: Int, right: Bool) -> Path {
        let a = point(index, progress: 0, right: right)
        let b = point(index, progress: 1, right: right)
        let dx = (b.x - a.x) * 0.42
        var path = Path()
        path.move(to: a)
        path.addCurve(to: b, control1: CGPoint(x: a.x + dx, y: a.y), control2: CGPoint(x: b.x - dx, y: b.y))
        return path
    }
    func hit(_ point: CGPoint) -> Int? {
        guard count > 0, size.width > 50 else { return nil }
        var best: (Int, CGFloat)?
        for i in 0..<count {
            let right = point.x > size.width / 2
            let x = right ? size.width - point.x : point.x
            var low: CGFloat = 0, high: CGFloat = 1
            for _ in 0..<10 {
                let t = (low + high) / 2
                if self.point(i, progress: t, right: false).x < x { low = t } else { high = t }
            }
            let distance = abs(self.point(i, progress: (low + high) / 2, right: right).y - point.y)
            if distance <= 10, distance < (best?.1 ?? .infinity) { best = (i, distance) }
        }
        return best?.0
    }
}
