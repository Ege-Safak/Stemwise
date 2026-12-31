import Foundation
import MLX
import StemFission

// Imported MLX graphs reuse thread-local Metal streams. A serial DispatchQueue
// can migrate between threads, so keep all MLX calls on one sleeping worker.
final class InferenceThread: @unchecked Sendable {
    static let shared = InferenceThread()
    static let jobs = DispatchGroup()
    private let condition = NSCondition()
    private var pending = [@Sendable () -> Void]()

    private init() {
        let thread = Thread { [self] in
            while true {
                let job = condition.withLock {
                    while pending.isEmpty { condition.wait() }
                    return pending.removeFirst()
                }
                let previousLimit = Memory.memoryLimit
                autoreleasepool(invoking: job)
                Memory.memoryLimit = previousLimit
                Memory.clearCache()
                Self.jobs.leave()
            }
        }
        thread.name = "Stemwise.inference"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func submit(_ job: @escaping @Sendable () -> Void) {
        condition.withLock {
            Self.jobs.enter()
            pending.append(job)
            condition.signal()
        }
    }

    typealias Predict = (Data) throws -> [Float]

    // Both models return frame-major stereo pairs in mixer order. Full sees
    // the valid tail length so its encoder runs before separator padding.
    static func load(_ model: Model) throws -> Predict {
        // Backpressure on queued Metal work is separate from the cache of
        // reusable buffers. A single operation can exceed the soft limit.
        let budget = model.quality == .draft ? 512 : 1792
        Memory.memoryLimit = min(Memory.memoryLimit, budget * 1024 * 1024)
        Memory.cacheLimit = 128 * 1024 * 1024
        let predict: (MLXArray) -> MLXArray
        switch model.quality {
        case .draft:
            let graph = try importFunction(from: model.resources.appending(path: "draft.mlxfn"))
            predict = MLX.compile(inputs: []) { (x: MLXArray) -> MLXArray in
                // Reject failed traces with the output shape check below.
                (try? graph(x).first) ?? MLXArray(0)
            }
        case .full:
            let network = try StemFission(
                weights: model.resources, encoderHash: model.encoder, separatorHash: model.separator)
            predict = network.predict
        }
        return { data in
            let frames = data.count / PCM.floatStereoBytes
            let x = MLXArray(data, [frames, 2], type: Float.self)
            return try withError {
                let y = predict(x).contiguous()
                guard y.dtype == .float32, y.shape == [frames, PCM.channels] else {
                    throw AudioFailure("The \(model.quality.rawValue) model is incompatible.")
                }
                return y.asArray(Float.self)
            }
        }
    }
}
