import Foundation

#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Canvas geometry primitives unify on the system CG* types on every supported
// platform. CoreGraphics provides them on Apple targets; modern
// swift-corelibs-foundation (Swift ≥ 6.x) provides them on Linux/Windows.
// The previous custom-struct Linux fallback created a duplicate-symbol
// ambiguity once Foundation started re-exporting CGPoint/CGSize/CGRect.
public typealias CanvasFloat = CGFloat
public typealias CanvasPoint = CGPoint
public typealias CanvasSize = CGSize
public typealias CanvasRect = CGRect
