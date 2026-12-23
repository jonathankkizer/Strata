import Foundation

/// How one object gets from its key to another, and which event that raises.
///
/// Within an account the service does the copying itself and nothing passes through this
/// Mac. Between accounts neither side can read the other, so it's downloaded and uploaded.
struct CopyPlan: Sendable, Hashable {
    var byteCount: Int64
    var target: UploadTarget
    /// Whether the bytes come through this Mac.
    var isRelayed: Bool

    /// The most S3 copies in one request. Beyond it a copy is assembled from parts, as a
    /// large upload is.
    static let s3SingleRequestLimit: Int64 = 5 * 1024 * 1024 * 1024

    var predictedEvent: PredictedWriteEvent {
        if isRelayed { return UploadPlan(byteCount: byteCount, target: target).predictedEvent }
        switch target {
        case .azureBlob:
            let api = BlobWriteAPI.copyBlob
            return PredictedWriteEvent(
                eventName: api.rawValue,
                systemName: "Event Grid",
                operationSummary: "Copy Blob",
                emissionSummary: "BlobCreated \u{00B7} api: \(api.rawValue)",
                summary: String(localized: "emits BlobCreated with api: \(api.rawValue)"),
                confidence: .warns(String(localized: "A subscription filtered to PutBlob or PutBlockList won\u{2019}t fire: this commits as CopyBlob."))
            )
        case .s3:
            guard byteCount <= Self.s3SingleRequestLimit else {
                return UploadPlan(byteCount: byteCount, target: .s3).predictedEvent
            }
            let operation = S3WriteOperation.copy
            return PredictedWriteEvent(
                eventName: operation.rawValue,
                systemName: "Event Notifications",
                operationSummary: "CopyObject",
                emissionSummary: operation.rawValue,
                summary: String(localized: "emits \(operation.rawValue)"),
                confidence: .warns(String(localized: "A notification filtered to s3:ObjectCreated:Put won\u{2019}t fire: this commits as Copy."))
            )
        }
    }
}

/// A link that lets anyone holding it read one object until it expires.
struct TemporaryLink: Sendable, Equatable {
    var url: URL
    /// When it really stops working. Sooner than asked when the credentials that signed
    /// it run out first, since a link never outlives them.
    var expires: Date
}
