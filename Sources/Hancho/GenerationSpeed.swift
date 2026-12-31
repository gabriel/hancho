import FritzChatCore

/// A warm, short-context estimate. Keep this independent of live memory
/// pressure, catalog quality scores and the measured rate of the last reply.
struct GenerationSpeed {
    private static let hardware = LocalModelHardware.current

    // Rounded Llama 7B Q4_0 Metal generation rates, averaging GPU variants
    // within each chip name. https://github.com/ggml-org/llama.cpp/discussions/4167
    private static let reference: [String: Double] = [
        "Apple M1": 14, "Apple M1 Pro": 36, "Apple M1 Max": 58, "Apple M1 Ultra": 79,
        "Apple M2": 22, "Apple M2 Pro": 38, "Apple M2 Max": 63, "Apple M2 Ultra": 91,
        "Apple M3": 21, "Apple M3 Pro": 31, "Apple M3 Max": 61, "Apple M3 Ultra": 90,
        "Apple M4": 24, "Apple M4 Pro": 50, "Apple M4 Max": 77,
        "Apple M5": 32, "Apple M5 Pro": 67, "Apple M5 Max": 120, "Apple M5 Ultra": 179,
        "Apple M6": 36,
    ]

    let chip: String
    let tokensPerSecond: ClosedRange<Int>

    init?(_ model: LocalModel, on mac: LocalModelHardware = hardware) {
        guard model.format == .gguf, mac.appleSilicon, mac.canRun(memoryGB: model.memoryGB, requiresMetal: model.requiresMetal),
              let chip = mac.chip, let reference = Self.reference[chip],
              let total = model.modelSpecs?.parametersB, total.isFinite, total > 0,
              let active = model.modelSpecs?.activeParametersB, active > 0, active <= total,
              model.residentWeightBytes > 0 else { return nil }

        let residentGiB = Double(model.residentWeightBytes) / 1_073_741_824
        guard residentGiB < Double(mac.memoryGB) else { return nil }

        // Approximate time per token as active weight traffic plus overhead.
        // The fixed term bounds tiny models. The sparse term is calibrated
        // to Hancho's M2 Pro Qwen4 IQ3_XXS run (docs/local-inference.md).
        let fraction = active / total
        let overhead = 1.0 + 4.8 * (1 - fraction)
        let rate = reference * (3.56 + 1) / (residentGiB * fraction + overhead)
        guard rate >= 1 else { return nil }
        self.chip = chip
        tokensPerSecond = Int((rate * 0.75).rounded())...Int((rate * 1.25).rounded())
    }

    var summary: String {
        "\(tokensPerSecond.lowerBound)–\(tokensPerSecond.upperBound) tokens/s on \(chip)"
    }
}
