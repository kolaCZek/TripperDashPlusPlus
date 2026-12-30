//
//  TileColorTransform.swift
//  TripperDashPP
//
//  A CPU-side, background-safe recolour applied to an assembled tile
//  composite. The dark map palette is NOT a second set of tiles — it is
//  the light OSM raster run through one colour matrix at composite time.
//
//  Why a CPU matrix and not CoreImage / Metal:
//  the whole tile pipeline is CPU-only on purpose. CoreImage's default
//  CIContext is GPU-backed and Metal/GPU work is killed the moment the
//  phone locks (`IOGPUMetalError`) — the exact "phone in pocket while
//  riding" case this app exists for (see `OSMTileFetcher` header). So the
//  recolour is a single integer 4×4 matrix multiply over interleaved
//  ARGB8888 pixels via Accelerate's vImage, which runs fine in the
//  background and is fast enough to do per composite (one 1280×1280 pass
//  for the base layer).
//
//  Why invert *and* hue-rotate, not just invert:
//  a plain lightness invert flips hue too — OSM water (#AAD3DF, blue)
//  would come out orange, forests magenta. Composing invert with a
//  180° hue-rotate cancels the hue flip, so the dark map keeps OSM's
//  semantics: water reads blue, parks green, roads warm — just tonally
//  inverted onto a dark ground. The two operations are both affine in
//  RGB, so they collapse into ONE matrix (no two-pass cost).
//
//  The matrix + its integer form were derived and verified against a
//  float reference AND a real OSM tile before shipping; the Python
//  mirror `tools/fake_dash/tests/test_tile_color_transform.py` pins the
//  exact coefficients so a future edit can't silently drift them.
//

import Accelerate
import CoreGraphics
import Foundation

/// A recolour applied in place to an assembled tile composite: `.contrast`
/// for the standard light map, `.darkInvert` for the dark one, or another
/// look's (`MapStyle.colorTransform`; nil = as served). Parameterised as a
/// vImage integer matrix so it stays on the CPU and runs while the device is locked.
nonisolated struct TileColorTransform: Sendable {

    /// 4×4 Int16 coefficients for `vImageMatrixMultiply_ARGB8888`, in the
    /// **column-major layout that function actually consumes**. This is a
    /// sharp Accelerate gotcha: despite "row" naming elsewhere, the kernel
    /// treats the flat array as 4 consecutive **input-channel columns**,
    /// computing per pixel and per output channel `i`:
    ///
    ///     out[i] = clamp( ( Σ_j matrix[j*4 + i] · src[j] ) / divisor, 0, 255 )
    ///
    /// i.e. output channel `i` reads entries `matrix[0*4+i], matrix[1*4+i],
    /// matrix[2*4+i], matrix[3*4+i]` — the i-th *column*. Channels are in
    /// R, G, B, A memory order (the `premultipliedLast` ARGB8888 bitmap
    /// `RouteTileCache.stitch` allocates on little-endian iOS). No
    /// pre/post bias vector. The human-readable per-channel formulas in
    /// `darkInvert` below therefore map to the **columns** of `matrix`,
    /// not its rows — the literal is the mathematical matrix transposed.
    let matrix: [Int16]   // exactly 16 entries, column-major for vImage
    let divisor: Int32

    /// invert(1) ∘ hue-rotate(180°).
    ///
    /// Derivation: invert is `out = 1 − in`; hue-rotate(180°) is the W3C
    /// `feColorMatrix type="hueRotate"` luma-preserving matrix with
    /// cos = −1, sin = 0. Composing them (`HueRotate · (1 − in)`) gives a
    /// linear part `−HueRotate` plus a constant `HueRotate · [1,1,1] =
    /// [1,1,1]` (luma rows sum to 1). The composite bitmap is fully
    /// opaque (alpha = 255 everywhere after the land fill), so that
    /// `+1.0` constant is folded into the **alpha column** of each RGB
    /// row (`256` → `256·255/256 = 255` added) instead of a separate
    /// post-bias. The alpha row is identity so opacity is preserved.
    ///
    /// Float→Int (×256) coefficients, verified to within 1/255 of the
    /// float reference on real OSM pixels:
    ///
    ///     R' = ( 147·R − 366·G −  37·B + 256·A ) / 256
    ///     G' = (−109·R − 110·G −  37·B + 256·A ) / 256
    ///     B' = (−109·R − 366·G + 219·B + 256·A ) / 256
    ///     A' = A
    ///
    /// Those formulas are the mathematical matrix in row form. Because
    /// vImage reads `matrix` column-major (see `matrix` above), the literal
    /// below is that matrix **transposed**: each *column* of the literal is
    /// one of the formulas above (column 0 = R', column 1 = G', column 2 =
    /// B', column 3 = A'). Shipping it untransposed produced an all-blue
    /// dark map (every land/water/white pixel collapsed to ~(0,0,130)).
    static let darkInvert = TileColorTransform(
        matrix: [
             147, -109, -109,   0,
            -366, -110, -366,   0,
             -37,  -37,  219,   0,
             256,  256,  256, 256,
        ],
        divisor: 256
    )

    /// Contrast lift towards white for the light palette (the dark one
    /// gets `darkInvert` instead): `out = 1.5·in − 127.5` per channel, so white
    /// stays white and the rest darkens (OSM Carto land #F2EFE9 → #EBE7DE),
    /// raising the faint white-road-on-land contrast that the dash's 4:2:0
    /// H.264 otherwise washes out (#257 audit). Same layout as
    /// `darkInvert`: diagonal 1.5 × 256, the −127.5 in the alpha row.
    // ponytail: one fixed strength; tune `384`/`-128` together (k·256,
    // −(k−1)·256) after a ride test.
    static let contrast = TileColorTransform(
        matrix: [
             384,    0,    0,   0,
               0,  384,    0,   0,
               0,    0,  384,   0,
            -128, -128, -128, 256,
        ],
        divisor: 256
    )

    // The other map styles (`MapLook`), same layout. Each is one of the two
    // above with its saturation and contrast changed, folded into one matrix.
    // Tuned on rendered frames (`tools/map-style-previews.py`), not on glass.

    /// Saturation 0.75, then contrast 2.2 towards white.
    static let highContrast = TileColorTransform(
        matrix: [
             464,   42,   42,   0,
              83,  505,   83,   0,
              16,   16,  438,   0,
            -307, -307, -307, 256,
        ],
        divisor: 256
    )

    /// `darkInvert`, then saturation 0.55, 1.9 times brighter, black
    /// lifted a little.
    static let highContrastDark = TileColorTransform(
        matrix: [
             126, -142, -142,   0,
            -567, -299, -567,   0,
             -45,  -45,  222,   0,
             494,  494,  494, 256,
        ],
        divisor: 256
    )

    /// Saturation 0.25, then contrast 1.35.
    static let muted = TileColorTransform(
        matrix: [
             164,   78,   78,   0,
             152,  239,  152,   0,
              30,   30,  116,   0,
             -92,  -92,  -92, 256,
        ],
        divisor: 256
    )

    /// `darkInvert`, then saturation 0.25, a fifth darker, black lifted a
    /// little.
    static let mutedDark = TileColorTransform(
        matrix: [
              10,  -41,  -41,   0,
            -203, -151, -203,   0,
             -12,  -12,   39,   0,
             215,  215,  215, 256,
        ],
        divisor: 256
    )

    /// `darkInvert`, 0.62 as bright, black lifted a touch: OpenTopoMap's dark houses and contour
    /// lines would glare at night.
    static let topoDark = TileColorTransform(
        matrix: [
              91,  -68,  -68,   0,
            -227,  -68, -227,   0,
             -23,  -23,  136,   0,
             163,  163,  163, 256,
        ],
        divisor: 256
    )

    /// Mild 3×3 sharpen of a finished composite (centre 2, edge neighbours
    /// −¼ each), so edges survive the frame's resample and the 4:2:0 H.264
    /// on the dash (#257 audit). The kernel sums to 1: flat areas and the
    /// opaque alpha are unchanged.
    // ponytail: fixed strength; raise the centre/divisor pair (8/4 → 12/8
    // halves it) if the ride test shows halos.
    static func sharpenInPlace(_ context: CGContext) {
        guard let data = context.data else { return }
        let h = context.height, rowBytes = context.bytesPerRow
        guard let scratch = malloc(rowBytes * h) else { return }
        defer { free(scratch) }
        var src = vImage_Buffer(data: data, height: vImagePixelCount(h),
                                width: vImagePixelCount(context.width), rowBytes: rowBytes)
        var dst = vImage_Buffer(data: scratch, height: src.height, width: src.width, rowBytes: rowBytes)
        let kernel: [Int16] = [0, -1, 0,
                               -1, 8, -1,
                               0, -1, 0]
        let err = vImageConvolve_ARGB8888(&src, &dst, nil, 0, 0, kernel, 3, 3, 4, nil,
                                          vImage_Flags(kvImageEdgeExtend))
        guard err == kvImageNoError else { return }
        memcpy(data, scratch, rowBytes * h)
    }

    /// Recolour the pixels backing `context` **in place**.
    ///
    /// Requirements (all satisfied by `RouteTileCache.stitch`'s
    /// context): 8-bit ARGB8888, `premultipliedLast`, a readable backing
    /// store (`context.data != nil`, true for a CG-allocated bitmap
    /// context). vImage reads and writes the same buffer (a per-pixel
    /// matrix multiply is order-independent, so in-place is defined), and
    /// any CoreGraphics drawing that follows sees the recoloured pixels.
    func applyInPlace(to context: CGContext) {
        guard let data = context.data else { return }
        var buffer = vImage_Buffer(
            data: data,
            height: vImagePixelCount(context.height),
            width: vImagePixelCount(context.width),
            rowBytes: context.bytesPerRow
        )
        matrix.withUnsafeBufferPointer { m in
            // src == dest: in-place. nil pre/post bias — the only constant
            // (the invert's +1.0) already lives in the alpha column.
            _ = vImageMatrixMultiply_ARGB8888(
                &buffer, &buffer,
                m.baseAddress!, divisor,
                nil, nil,
                vImage_Flags(kvImageNoFlags)
            )
        }
    }
}
