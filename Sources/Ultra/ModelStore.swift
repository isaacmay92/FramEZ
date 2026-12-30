import CoreML
import Foundation

/// The Stable Diffusion files, which the build copies into the app already compiled.
enum ModelStore {
    static func url(_ name: String, _ ext: String) throws -> URL {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext) else {
            throw UpscaleError.missingModel
        }
        return url
    }

    static func load(_ name: String, units: MLComputeUnits) throws -> MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        return try MLModel(contentsOf: url(name, "mlmodelc"), configuration: configuration)
    }
}
