import Foundation

public extension MavFilterStep {
    /// Radius in canvas pixels. Zero bypasses the blur. Each direction uses normalized one-dimensional weights.
    static func gaussianBlur(radius: Int) -> Self { .init(kind: .gaussianBlur(radius: radius)) }
}

enum MavGaussianBlurPass {
    static func validate(_ radius: Int) throws {
        guard (0...128).contains(radius) else {
            throw MavError.recipe(.invalidParameters, "Gaussian blur radius must be in 0...128 pixels.")
        }
    }

    static func weights(_ radius: Int) -> Data {
        let sigma = max(0.5, Float(radius) / 3)
        var taps = (0...radius).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = 1 + 2 * taps.dropFirst().reduce(0, +)
        for i in taps.indices { taps[i] /= sum }
        return taps.withUnsafeBytes { Data($0) }
    }

    static func operation(_ step: MavRecipeCompiler.Step) throws -> MavOperationDescriptor {
        guard case .filter(.gaussianBlur(let radius)) = step.kind else {
            throw MavError.recipe(.invalidOperation, "The blur step is missing a radius.")
        }
        try validate(radius)
        return try .image(step, kernel: "mav_gaussian", layout: { image in
            .init(outputs: ["output": .texture(image)], temporaries: ["row": .texture(image)])
        }, passes: { e, image in
            let grid = MavDispatchDescriptor.image2D(width: image.width, height: image.height)
            let row = e.temporaryID("row")
            let source = try e.inputID()
            let destination = try e.outputID()
            for axis in 0...1 {
                try e.compute(axis == 0 ? "horizontal" : "vertical", kernel: "mav_gaussian", dispatch: grid, [
                    .texture(axis == 0 ? source : row, index: 0, access: .read),
                    .texture(axis == 0 ? row : destination, index: 1, access: .write),
                    .parameter(slot: 0, index: 0, length: (radius + 1) * 4, alignment: 4),
                    .parameter(slot: axis + 1, index: 1, length: 8, alignment: 8)
                ])
            }
        })
    }
}
