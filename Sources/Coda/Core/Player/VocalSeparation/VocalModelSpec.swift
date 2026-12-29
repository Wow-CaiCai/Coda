import CoreML
import Foundation

/// Describes a compiled UVR-MDX-NET CoreML vocal-separation model and its DSP geometry.
struct VocalModelSpec: Codable, Equatable, Sendable {
    enum StemKind: String, Codable, Equatable, Sendable {
        /// Model outputs instrumental spectrogram (default for UVR-MDX-NET-Inst_*).
        case instrumental
        /// Model outputs vocal spectrogram (e.g. UVR-MDX-NET-Voc_FT).
        case vocals
    }

    var version: String
    var displayName: String
    var inputName: String
    var outputName: String
    var sampleRate: Double
    var nFFT: Int
    var hopLength: Int
    var dimF: Int
    var dimT: Int
    var compensate: Float
    var outputStem: StemKind
    /// Relative path inside the active model directory (e.g. `UVRMDXNet.mlmodelc`).
    var modelRelativePath: String
    var installedSizeBytes: Int64
    var importedAt: Date
    var sha256: String?

    /// Number of time-domain samples corresponding to one fixed-shape CoreML window.
    var chunkSamples: Int {
        max(hopLength, (dimT - 1) * hopLength)
    }

    /// Optional manifest bundled beside an imported model package (`manifest.json`).
    struct ManifestOverride: Codable, Equatable, Sendable {
        var version: String?
        var displayName: String?
        var name: String?
        var inputName: String?
        var outputName: String?
        var sampleRate: Double?
        var nFFT: Int?
        var hopLength: Int?
        var dimF: Int?
        var dimT: Int?
        var compensate: Float?
        var outputStem: StemKind?
        var sha256: String?

        enum CodingKeys: String, CodingKey {
            case version
            case displayName = "display_name"
            case name
            case inputName = "input_name"
            case outputName = "output_name"
            case sampleRate = "sample_rate"
            case nFFT = "n_fft"
            case hopLength = "hop_length"
            case dimF = "dim_f"
            case dimT = "dim_t"
            case compensate
            case outputStem = "output_stem"
            case sha256
        }
    }

    enum InspectionError: LocalizedError, Equatable {
        case missingMultiArrayInput
        case missingMultiArrayOutput
        case unsupportedInputShape([Int])
        case invalidDSPParameters(String)

        var errorDescription: String? {
            switch self {
            case .missingMultiArrayInput:
                return String(localized: "模型缺少有效的 MultiArray 输入节点")
            case .missingMultiArrayOutput:
                return String(localized: "模型缺少有效的 MultiArray 输出节点")
            case .unsupportedInputShape(let shape):
                return String(localized: "模型输入形状不受支持：\(shape.map(String.init).joined(separator: "×"))（需要 [1, 4, dim_f, dim_t]）")
            case .invalidDSPParameters(let detail):
                return String(localized: "模型 DSP 参数无效：\(detail)")
            }
        }
    }

    /// Inspects a loaded CoreML model's description and combines it with an optional
    /// `manifest.json` override and sensible UVR-MDX-NET defaults.
    static func inspect(
        modelDescription: MLModelDescription,
        manifest: ManifestOverride?,
        fallbackName: String,
        modelRelativePath: String,
        installedSizeBytes: Int64,
        sha256: String?
    ) throws -> VocalModelSpec {
        let inputs = modelDescription.inputDescriptionsByName
        let outputs = modelDescription.outputDescriptionsByName

        let selectedInputName: String
        let inputConstraint: MLMultiArrayConstraint
        if let requested = manifest?.inputName,
           let desc = inputs[requested],
           let constraint = desc.multiArrayConstraint {
            selectedInputName = requested
            inputConstraint = constraint
        } else if let found = inputs.first(where: { $0.value.multiArrayConstraint != nil }),
                  let constraint = found.value.multiArrayConstraint {
            selectedInputName = found.key
            inputConstraint = constraint
        } else {
            throw InspectionError.missingMultiArrayInput
        }

        let selectedOutputName: String
        let outputConstraint: MLMultiArrayConstraint
        if let requested = manifest?.outputName,
           let constraint = outputs[requested]?.multiArrayConstraint {
            selectedOutputName = requested
            outputConstraint = constraint
        } else if let found = outputs.first(where: { $0.value.multiArrayConstraint != nil }),
                  let constraint = found.value.multiArrayConstraint {
            selectedOutputName = found.key
            outputConstraint = constraint
        } else {
            throw InspectionError.missingMultiArrayOutput
        }

        let rawShape = inputConstraint.shape.map(\.intValue)
        guard rawShape.count == 4, rawShape[0] == 1, rawShape[1] == 4, rawShape[2] > 0, rawShape[3] > 1 else {
            throw InspectionError.unsupportedInputShape(rawShape)
        }
        let outShape = outputConstraint.shape.map(\.intValue)
        if !outShape.isEmpty {
            let expectedTotal = rawShape.reduce(1, *)
            let actualTotal = outShape.reduce(1, *)
            guard outShape == rawShape || actualTotal == expectedTotal else {
                throw InspectionError.invalidDSPParameters("模型输出形状 \(outShape) 与输入形状 \(rawShape) 不匹配")
            }
        }

        let dimF = manifest?.dimF ?? rawShape[2]
        let dimT = manifest?.dimT ?? rawShape[3]
        guard dimF == rawShape[2], dimT == rawShape[3] else {
            throw InspectionError.invalidDSPParameters("manifest dim_f/dim_t 与模型输入形状不匹配")
        }

        let sampleRate = manifest?.sampleRate ?? 44_100
        let hopLength = manifest?.hopLength ?? 1024
        // Default UVR-MDX-NET n_fft: 6144 when dimF <= 3072 (covers Inst_HQ_5 / 3072 & 2560),
        // otherwise next valid 2*dimF (or 7680).
        let inferredNFFT: Int = {
            if let explicit = manifest?.nFFT { return explicit }
            if dimF <= 3072 { return 6144 }
            return dimF * 2
        }()

        guard sampleRate > 0, hopLength > 0, inferredNFFT >= dimF * 2, inferredNFFT % 2 == 0 else {
            throw InspectionError.invalidDSPParameters("n_fft=\(inferredNFFT), hop=\(hopLength), dim_f=\(dimF)")
        }

        let compensate = manifest?.compensate ?? 1.035
        guard compensate.isFinite, compensate > 0.1, compensate < 10.0 else {
            throw InspectionError.invalidDSPParameters("compensate=\(compensate)")
        }

        let inferredStem: StemKind = {
            if let explicit = manifest?.outputStem { return explicit }
            let lower = (manifest?.displayName ?? manifest?.name ?? fallbackName).lowercased()
            if lower.contains("voc_") || lower.contains("vocal") && !lower.contains("inst") {
                return .vocals
            }
            return .instrumental
        }()

        let displayName = manifest?.displayName
            ?? manifest?.name
            ?? fallbackName
        let version = manifest?.version ?? "imported"

        return VocalModelSpec(
            version: version,
            displayName: displayName,
            inputName: selectedInputName,
            outputName: selectedOutputName,
            sampleRate: sampleRate,
            nFFT: inferredNFFT,
            hopLength: hopLength,
            dimF: dimF,
            dimT: dimT,
            compensate: compensate,
            outputStem: inferredStem,
            modelRelativePath: modelRelativePath,
            installedSizeBytes: installedSizeBytes,
            importedAt: Date(),
            sha256: sha256 ?? manifest?.sha256
        )
    }

    var shapeSummary: String {
        "[1, 4, \(dimF), \(dimT)] · n_fft \(nFFT)"
    }
}
