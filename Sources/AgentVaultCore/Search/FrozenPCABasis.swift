import Accelerate
import Foundation

enum ProjectionFailure: LocalizedError {
    case invalidBasis, fitFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidBasis: return "The saved projection is damaged."
        case .fitFailed(let info): return "The projection fit failed (LAPACK \(info))."
        }
    }
}

/// Version 1 stores four little-endian Float32 arrays, each of length dims:
/// the normalized sample mean followed by three orthonormal projection axes.
struct FrozenPCABasis {
    let mean: [Float]
    let axes: [[Float]]
    let center: SIMD3<Float>

    init(mean: [Float], axes: [[Float]]) {
        self.mean = mean
        self.axes = axes
        center = SIMD3(Self.dot(mean, axes[0]), Self.dot(mean, axes[1]), Self.dot(mean, axes[2]))
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
        return result
    }

    static func normalized(_ data: Data, dims: Int) -> [Float]? {
        guard dims > 0, data.count % 2 == 0, data.count / 2 == dims else { return nil }
        let vector = LocalEmbeddingClient.unpackFloat16(data)
        let norm = sqrt(dot(vector, vector))
        guard norm > 0, norm.isFinite else { return nil }
        return vDSP.divide(vector, norm)
    }

    func project(_ vector: [Float]) -> SIMD3<Float> {
        SIMD3(Self.dot(vector, axes[0]), Self.dot(vector, axes[1]), Self.dot(vector, axes[2])) - center
    }

    var encoded: Data {
        (mean + axes.flatMap { $0 }).withUnsafeBytes { Data($0) } // macOS uses little-endian IEEE 754.
    }

    init(encoded: Data, dims: Int) throws {
        guard dims > 0, encoded.count % 16 == 0, encoded.count / 16 == dims else {
            throw ProjectionFailure.invalidBasis
        }
        let values = encoded.withUnsafeBytes { raw in
            (0..<(raw.count / 4)).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
        guard values.allSatisfy(\.isFinite) else { throw ProjectionFailure.invalidBasis }
        let mean = Array(values.prefix(dims))
        guard Self.dot(mean, mean) <= 1.001 else { throw ProjectionFailure.invalidBasis }
        var axes = [[Float]]()
        for i in 0..<3 {
            let axis = Array(values[((i + 1) * dims)..<((i + 2) * dims)])
            let expected: Float = i < dims ? 1 : 0
            guard abs(Self.dot(axis, axis) - expected) < 0.001,
                  axes.allSatisfy({ abs(Self.dot($0, axis)) < 0.001 }) else {
                throw ProjectionFailure.invalidBasis
            }
            axes.append(axis)
        }
        self.init(mean: mean, axes: axes)
    }

    static func fit(_ samples: [[Float]]) throws -> Self {
        let dims = samples[0].count
        let count = samples.count
        var mean = [Float](repeating: 0, count: dims)
        for sample in samples { vDSP_vadd(mean, 1, sample, 1, &mean, 1, vDSP_Length(dims)) }
        mean = vDSP.divide(mean, Float(count))
        var axes = [[Float]]()
        if count > 1 {
            // LAPACK column-major: each centered sample is one column.
            var matrix = [Float]()
            matrix.reserveCapacity(count * dims)
            for sample in samples { matrix.append(contentsOf: vDSP.subtract(sample, mean)) }
            var rows = Int32(dims), cols = Int32(count), ld = rows, ldu = rows, unusedLD: Int32 = 1
            let rank = min(count, dims)
            var singular = [Float](repeating: 0, count: rank)
            var u = [Float](repeating: 0, count: dims * rank)
            var jobU: Int8 = 83, jobVT: Int8 = 78 // S and N
            var unused: Float = 0, workspaceSize: Float = 0
            var lwork: Int32 = -1, info: Int32 = 0
            sgesvd_(&jobU, &jobVT, &rows, &cols, &matrix, &ld, &singular, &u, &ldu,
                    &unused, &unusedLD, &workspaceSize, &lwork, &info)
            guard info == 0 else { throw ProjectionFailure.fitFailed(info) }
            lwork = Int32(workspaceSize.rounded(.up))
            var work = [Float](repeating: 0, count: Int(lwork))
            sgesvd_(&jobU, &jobVT, &rows, &cols, &matrix, &ld, &singular, &u, &ldu,
                    &unused, &unusedLD, &work, &lwork, &info)
            guard info == 0 else { throw ProjectionFailure.fitFailed(info) }
            let tolerance = Float(max(dims, count)) * Float.ulpOfOne * singular[0]
            for i in 0..<min(3, rank) where singular[i] > tolerance {
                var axis = Array(u[(i * dims)..<((i + 1) * dims)])
                var pivot = 0
                for j in axis.indices where abs(axis[j]) > abs(axis[pivot]) { pivot = j }
                if axis[pivot] < 0 { axis = vDSP.multiply(-1, axis) }
                axes.append(axis)
            }
        }
        for i in 0..<dims {
            if axes.count == min(3, dims) { break }
            var axis = [Float](repeating: 0, count: dims)
            axis[i] = 1
            // Reorthogonalize to handle a canonical vector almost parallel to a learned axis.
            for _ in 0..<2 {
                for other in axes {
                    let scale = dot(other, axis)
                    axis = vDSP.subtract(axis, vDSP.multiply(scale, other))
                }
            }
            let norm = sqrt(dot(axis, axis))
            if norm > 1e-5 { axes.append(vDSP.divide(axis, norm)) }
        }
        while axes.count < 3 { axes.append([Float](repeating: 0, count: dims)) }
        return Self(mean: mean, axes: axes)
    }
}
