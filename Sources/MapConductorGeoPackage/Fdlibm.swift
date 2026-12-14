import Foundation

/**
 The few transcendental functions the tiler uses, as fdlibm computes them.

 Why not the platform's: the same file has to give the same tiles on every
 platform, and a coordinate is rounded to a whole tile unit -- so a result one
 bit apart can move a vertex, which moves what a simplified line keeps and
 what falls inside a tile's buffer. Browsers (V8's ieee754) and Java's
 StrictMath both compute these with fdlibm; Apple's libm gives a different
 last bit for about a fifth to a third of the arguments a tile needs.

 Ported from V8's `src/base/ieee754.cc` (itself fdlibm by way of FreeBSD's
 msun), with the constants written as their bit patterns. Only the argument
 ranges the tiler reaches are reduced here: cos and tan below 3π/4 in
 magnitude, sinh below 22. Outside them the platform's function answers.
 */
enum Fdlibm {
    @inline(__always) private static func high(_ x: Double) -> Int32 {
        Int32(bitPattern: UInt32(truncatingIfNeeded: x.bitPattern >> 32))
    }

    @inline(__always) private static func low(_ x: Double) -> UInt32 {
        UInt32(truncatingIfNeeded: x.bitPattern)
    }

    @inline(__always) private static func with(high: Int32, low: UInt32) -> Double {
        Double(bitPattern: UInt64(UInt32(bitPattern: high)) << 32 | UInt64(low))
    }

    @inline(__always) private static func withHigh(_ x: Double, _ high: Int32) -> Double {
        with(high: high, low: low(x))
    }

    @inline(__always) private static func withLowZero(_ x: Double) -> Double {
        Double(bitPattern: x.bitPattern & 0xFFFF_FFFF_0000_0000)
    }

    @inline(__always) private static func bits(_ pattern: UInt64) -> Double {
        Double(bitPattern: pattern)
    }

    // MARK: log

    private static let ln2Hi = bits(0x3FE6_2E42_FEE0_0000)
    private static let ln2Lo = bits(0x3DEA_39EF_3579_3C76)
    private static let two54 = bits(0x4350_0000_0000_0000)
    private static let lg1 = bits(0x3FE5_5555_5555_5593)
    private static let lg2 = bits(0x3FD9_9999_9997_FA04)
    private static let lg3 = bits(0x3FD2_4924_9422_9359)
    private static let lg4 = bits(0x3FCC_71C5_1D8E_78AF)
    private static let lg5 = bits(0x3FC7_4664_96CB_03DE)
    private static let lg6 = bits(0x3FC3_9A09_D078_C69F)
    private static let lg7 = bits(0x3FC2_F112_DF3E_5244)

    static func log(_ value: Double) -> Double {
        var x = value
        var hx = high(x)
        let lx = low(x)
        var k: Int32 = 0
        if hx < 0x0010_0000 { // x < 2**-1022
            if (hx & 0x7FFF_FFFF) | Int32(bitPattern: lx) == 0 { return -Double.infinity }
            if hx < 0 { return Double.nan }
            k -= 54
            x *= two54 // subnormal: scale up
            hx = high(x)
        }
        if hx >= 0x7FF0_0000 { return x + x }
        k += (hx >> 20) - 1023
        hx &= 0x000F_FFFF
        let i = (hx + 0x95F64) & 0x10_0000
        x = withHigh(x, hx | (i ^ 0x3FF0_0000)) // normalize x or x/2
        k += i >> 20
        let f = x - 1.0
        let dk = Double(k)
        if (0x000F_FFFF & (2 + hx)) < 3 { // -2**-20 <= f < 2**-20
            if f == 0 { return k == 0 ? 0 : dk * ln2Hi + dk * ln2Lo }
            let r = f * f * (0.5 - 0.33333333333333333 * f)
            return k == 0 ? f - r : dk * ln2Hi - ((r - dk * ln2Lo) - f)
        }
        let s = f / (2.0 + f)
        let z = s * s
        var i2 = hx - 0x6147A
        let w = z * z
        let j = 0x6B851 - hx
        let t1 = w * (lg2 + w * (lg4 + w * lg6))
        let t2 = z * (lg1 + w * (lg3 + w * (lg5 + w * lg7)))
        i2 |= j
        let r = t2 + t1
        if i2 > 0 {
            let hfsq = 0.5 * f * f
            return k == 0 ? f - (hfsq - s * (hfsq + r)) : dk * ln2Hi - ((hfsq - (s * (hfsq + r) + dk * ln2Lo)) - f)
        }
        return k == 0 ? f - s * (f - r) : dk * ln2Hi - ((s * (f - r) - dk * ln2Lo) - f)
    }

    // MARK: atan

    private static let atanHi = [
        bits(0x3FDD_AC67_0561_BB4F), bits(0x3FE9_21FB_5444_2D18),
        bits(0x3FEF_730B_D281_F69B), bits(0x3FF9_21FB_5444_2D18),
    ]
    private static let atanLo = [
        bits(0x3C7A_2B7F_222F_65E2), bits(0x3C81_A626_3314_5C07),
        bits(0x3C70_0788_7AF0_CBBD), bits(0x3C91_A626_3314_5C07),
    ]
    private static let aT = [
        bits(0x3FD5_5555_5555_550D), bits(0xBFC9_9999_9998_EBC4), bits(0x3FC2_4924_9200_83FF),
        bits(0xBFBC_71C6_FE23_1671), bits(0x3FB7_45CD_C54C_206E), bits(0xBFB3_B0F2_AF74_9A6D),
        bits(0x3FB1_0D66_A0D0_3D51), bits(0xBFAD_DE2D_52DE_FD9A), bits(0x3FA9_7B4B_2476_0DEB),
        bits(0xBFA2_B444_2C6A_6C2F), bits(0x3F90_AD3A_E322_DA11),
    ]

    static func atan(_ value: Double) -> Double {
        var x = value
        let hx = high(x)
        let ix = hx & 0x7FFF_FFFF
        let id: Int
        if ix >= 0x4410_0000 { // |x| >= 2^66
            if x.isNaN { return x + x }
            return hx > 0 ? atanHi[3] + atanLo[3] : -atanHi[3] - atanLo[3]
        }
        if ix < 0x3FDC_0000 { // |x| < 0.4375
            if ix < 0x3E40_0000 { return x } // |x| < 2^-27
            id = -1
        } else {
            x = abs(x)
            if ix < 0x3FF3_0000 { // |x| < 1.1875
                if ix < 0x3FE6_0000 { // 7/16 <= |x| < 11/16
                    id = 0
                    x = (2.0 * x - 1.0) / (2.0 + x)
                } else { // 11/16 <= |x| < 19/16
                    id = 1
                    x = (x - 1.0) / (x + 1.0)
                }
            } else {
                if ix < 0x4003_8000 { // |x| < 2.4375
                    id = 2
                    x = (x - 1.5) / (1.0 + 1.5 * x)
                } else { // 2.4375 <= |x| < 2^66
                    id = 3
                    x = -1.0 / x
                }
            }
        }
        let z = x * x
        let w = z * z
        let s1 = z * (aT[0] + w * (aT[2] + w * (aT[4] + w * (aT[6] + w * (aT[8] + w * aT[10])))))
        let s2 = w * (aT[1] + w * (aT[3] + w * (aT[5] + w * (aT[7] + w * aT[9]))))
        if id < 0 { return x - x * (s1 + s2) }
        let r = atanHi[id] - ((x * (s1 + s2) - atanLo[id]) - x)
        return hx < 0 ? -r : r
    }

    // MARK: sinh, through expm1

    private static let invLn2 = bits(0x3FF7_1547_652B_82FE)
    private static let q1 = bits(0xBFA1_1111_1111_10F4)
    private static let q2 = bits(0x3F5A_01A0_19FE_5585)
    private static let q3 = bits(0xBF14_CE19_9EAA_DBB7)
    private static let q4 = bits(0x3ED0_CFCA_86E6_5239)
    private static let q5 = bits(0xBE8A_FDB7_6E09_C32D)

    /// exp(x) - 1, for |x| below 56 ln 2: all ``sinh(_:)`` asks of it.
    private static func expm1(_ value: Double) -> Double {
        var x = value
        var hx = UInt32(bitPattern: high(x))
        let xsb = hx & 0x8000_0000 // sign bit of x
        hx &= 0x7FFF_FFFF // high word of |x|
        if hx >= 0x4043_687A { return Foundation.expm1(value) } // |x| >= 56 ln 2: not reached
        var k: Int32 = 0
        var c = 0.0
        if hx > 0x3FD6_2E42 { // |x| > 0.5 ln2
            var hi: Double
            var lo: Double
            if hx < 0x3FF0_A2B2 { // and |x| < 1.5 ln2
                if xsb == 0 {
                    hi = x - ln2Hi
                    lo = ln2Lo
                    k = 1
                } else {
                    hi = x + ln2Hi
                    lo = -ln2Lo
                    k = -1
                }
            } else {
                k = Int32(invLn2 * x + (xsb == 0 ? 0.5 : -0.5))
                let t = Double(k)
                hi = x - t * ln2Hi // t*ln2Hi is exact here
                lo = t * ln2Lo
            }
            x = hi - lo
            c = (hi - x) - lo
        } else if hx < 0x3C90_0000 { // |x| < 2**-54
            return x
        }
        let hfx = 0.5 * x
        let hxs = x * hfx
        let r1 = 1.0 + hxs * (q1 + hxs * (q2 + hxs * (q3 + hxs * (q4 + hxs * q5))))
        var t = 3.0 - r1 * hfx
        var e = hxs * ((r1 - t) / (6.0 - x * t))
        if k == 0 { return x - (x * e - hxs) }
        e = x * (e - c) - c
        e -= hxs
        if k == -1 { return 0.5 * (x - e) - 0.5 }
        if k == 1 { return x < -0.25 ? -2.0 * (e - (x + 0.5)) : 1.0 + 2.0 * (x - e) }
        var y: Double
        if k <= -2 || k > 56 { // exp(x) - 1 is enough
            y = 1.0 - (e - x)
            y = withHigh(y, high(y) &+ (k << 20))
            return y - 1.0
        }
        if k < 20 {
            t = with(high: 0x3FF0_0000 - (0x20_0000 >> k), low: 0) // 1 - 2^-k
            y = t - (e - x)
            y = withHigh(y, high(y) &+ (k << 20))
        } else {
            t = with(high: (0x3FF - k) << 20, low: 0) // 2^-k
            y = x - (e + t)
            y += 1.0
            y = withHigh(y, high(y) &+ (k << 20))
        }
        return y
    }

    static func sinh(_ x: Double) -> Double {
        let h = x < 0 ? -0.5 : 0.5
        let ax = abs(x)
        guard ax < 22 else { return Foundation.sinh(x) } // not reached
        if ax < bits(0x3E30_0000_0000_0000) { return x } // |x| < 2^-28
        let t = expm1(ax)
        if ax < 1 { return h * (2.0 * t - t * t / (t + 1.0)) }
        return h * (t + t / (t + 1.0))
    }

    // MARK: cos and tan

    private static let c1 = bits(0x3FA5_5555_5555_554C)
    private static let c2 = bits(0xBF56_C16C_16C1_5177)
    private static let c3 = bits(0x3EFA_01A0_19CB_1590)
    private static let c4 = bits(0xBE92_7E4F_809C_52AD)
    private static let c5 = bits(0x3E21_EE9E_BDB4_B1C4)
    private static let c6 = bits(0xBDA8_FAE9_BE88_38D4)

    private static func kernelCos(_ x: Double, _ y: Double) -> Double {
        let ix = high(x) & 0x7FFF_FFFF
        if ix < 0x3E40_0000, Int(x) == 0 { return 1.0 } // |x| < 2**-27
        let z = x * x
        let r = z * (c1 + z * (c2 + z * (c3 + z * (c4 + z * (c5 + z * c6)))))
        if ix < 0x3FD3_3333 { return 1.0 - (0.5 * z - (z * r - x * y)) } // |x| < 0.3
        let qx = ix > 0x3FE9_0000 ? 0.28125 : with(high: ix - 0x0020_0000, low: 0) // x/4
        let hz = 0.5 * z - qx
        let a = 1.0 - qx
        return a - (hz - (z * r - x * y))
    }

    private static let s1 = bits(0xBFC5_5555_5555_5549)
    private static let s2 = bits(0x3F81_1111_1110_F8A6)
    private static let s3 = bits(0xBF2A_01A0_19C1_61D5)
    private static let s4 = bits(0x3EC7_1DE3_57B1_FE7D)
    private static let s5 = bits(0xBE5A_E5E6_8A2B_9CEB)
    private static let s6 = bits(0x3DE5_D93A_5ACF_D57C)

    private static func kernelSin(_ x: Double, _ y: Double, _ iy: Int) -> Double {
        let ix = high(x) & 0x7FFF_FFFF
        if ix < 0x3E40_0000, Int(x) == 0 { return x } // |x| < 2**-27
        let z = x * x
        let v = z * x
        let r = s2 + z * (s3 + z * (s4 + z * (s5 + z * s6)))
        if iy == 0 { return x + v * (s1 + z * r) }
        return x - ((z * (0.5 * y - v * r) - y) - v * s1)
    }

    private static let tanT = [
        bits(0x3FD5_5555_5555_5563), bits(0x3FC1_1111_1110_FE7A), bits(0x3FAB_A1BA_1BB3_41FE),
        bits(0x3F96_64F4_8406_D637), bits(0x3F82_26E3_E96E_8493), bits(0x3F6D_6D22_C956_0328),
        bits(0x3F57_DBC8_FEE0_8315), bits(0x3F43_44D8_F2F2_6501), bits(0x3F30_26F7_1A8D_1068),
        bits(0x3F14_7E88_A037_92A6), bits(0x3F12_B80F_32F0_A7E9), bits(0xBEF3_75CB_DB60_5373),
        bits(0x3EFB_2A70_74BF_7AD4),
    ]
    private static let pio4 = bits(0x3FE9_21FB_5444_2D18)
    private static let pio4lo = bits(0x3C81_A626_3314_5C07)

    private static func kernelTan(_ xIn: Double, _ yIn: Double, _ iy: Int) -> Double {
        var x = xIn
        var y = yIn
        let hx = high(x)
        let ix = hx & 0x7FFF_FFFF
        if ix < 0x3E30_0000, Int(x) == 0 { // |x| < 2**-28
            if (Int(ix) | Int(low(x)) | (iy + 1)) == 0 { return 1.0 / abs(x) }
            if iy == 1 { return x }
            let w = x + y
            let z = withLowZero(w)
            let v = y - (z - x)
            let a = -1.0 / w
            let t = withLowZero(a)
            let s = 1.0 + t * z
            return t + a * (s + t * v)
        }
        if ix >= 0x3FE5_9428 { // |x| >= 0.6744
            if hx < 0 {
                x = -x
                y = -y
            }
            let z = pio4 - x
            let w = pio4lo - y
            x = z + w
            y = 0.0
        }
        let z = x * x
        var w = z * z
        var r = tanT[1] + w * (tanT[3] + w * (tanT[5] + w * (tanT[7] + w * (tanT[9] + w * tanT[11]))))
        var v = z * (tanT[2] + w * (tanT[4] + w * (tanT[6] + w * (tanT[8] + w * (tanT[10] + w * tanT[12])))))
        let s = z * x
        r = y + z * (s * (r + v) + y)
        r += tanT[0] * s
        w = x + r
        if ix >= 0x3FE5_9428 {
            v = Double(iy)
            return Double(1 - ((hx >> 30) & 2)) * (v - 2.0 * (x - (w * w / (w + v) - r)))
        }
        if iy == 1 { return w }
        // -1 / (x + r), computed carefully
        let z2 = withLowZero(w)
        v = r - (z2 - x)
        let a = -1.0 / w
        let t = withLowZero(a)
        let s2 = 1.0 + t * z2
        return t + a * (s2 + t * v)
    }

    private static let pio2_1 = bits(0x3FF9_21FB_5440_0000)
    private static let pio2_1t = bits(0x3DD0_B461_1A62_6331)
    private static let pio2_2 = bits(0x3DD0_B461_1A60_0000)
    private static let pio2_2t = bits(0x3BA3_198A_2E03_7073)

    /// x reduced by a multiple n of π/2 to y0 + y1, for |x| below 3π/4; nil beyond.
    private static func remPio2(_ x: Double) -> (n: Int, y0: Double, y1: Double)? {
        let hx = high(x)
        let ix = hx & 0x7FFF_FFFF
        if ix <= 0x3FE9_21FB { return (0, x, 0) } // |x| ~<= π/4
        guard ix < 0x4002_D97C else { return nil } // |x| >= 3π/4: not reached
        if hx > 0 {
            var z = x - pio2_1
            if ix != 0x3FF9_21FB { // 33+53 bit π is good enough
                let y0 = z - pio2_1t
                return (1, y0, (z - y0) - pio2_1t)
            }
            z -= pio2_2 // near π/2: 33+33+53 bit π
            let y0 = z - pio2_2t
            return (1, y0, (z - y0) - pio2_2t)
        }
        var z = x + pio2_1
        if ix != 0x3FF9_21FB {
            let y0 = z + pio2_1t
            return (-1, y0, (z - y0) + pio2_1t)
        }
        z += pio2_2
        let y0 = z + pio2_2t
        return (-1, y0, (z - y0) + pio2_2t)
    }

    static func cos(_ x: Double) -> Double {
        let ix = high(x) & 0x7FFF_FFFF
        if ix <= 0x3FE9_21FB { return kernelCos(x, 0) }
        if ix >= 0x7FF0_0000 { return x - x }
        guard let (n, y0, y1) = remPio2(x) else { return Foundation.cos(x) }
        switch n & 3 {
        case 0: return kernelCos(y0, y1)
        case 1: return -kernelSin(y0, y1, 1)
        case 2: return -kernelCos(y0, y1)
        default: return kernelSin(y0, y1, 1)
        }
    }

    static func tan(_ x: Double) -> Double {
        let ix = high(x) & 0x7FFF_FFFF
        if ix <= 0x3FE9_21FB { return kernelTan(x, 0, 1) }
        if ix >= 0x7FF0_0000 { return x - x }
        guard let (n, y0, y1) = remPio2(x) else { return Foundation.tan(x) }
        return kernelTan(y0, y1, 1 - ((n & 1) << 1))
    }
}
