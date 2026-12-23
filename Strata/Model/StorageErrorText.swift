import Foundation

/// What to tell someone when a storage operation fails.
///
/// One place, because the same failure used to be worded five different ways across
/// the list, the columns, the transfer rows, the connect path and the picker, and an
/// S3 "access denied" was being explained as a missing Azure role. The wording depends
/// on the cloud, so the caller says which one it was talking to. No AppKit, so it's
/// testable.
enum StorageErrorText {

    /// A headline and, where there's something to do about it, what to do.
    struct Message: Equatable {
        var summary: String
        var suggestion: String?

        /// Both, as a paragraph pair for a message view.
        var full: String {
            suggestion.map { "\(summary)\n\n\($0)" } ?? summary
        }
    }

    static func message(for error: any Error, kind: ProviderKind) -> Message {
        switch error {
        case StorageProviderError.dataPlaneForbidden(let account):
            switch kind {
            case .azureBlob:
                return Message(
                    summary: "This sign-in can\u{2019}t read blob data in \u{201C}\(account)\u{201D}.",
                    suggestion: "It needs the Storage Blob Data Reader or Contributor role. Owner, Contributor and Reader on the account don\u{2019}t include access to the data itself."
                )
            case .s3:
                return Message(
                    summary: "Access to \u{201C}\(account)\u{201D} was denied.",
                    suggestion: "Check the IAM policy for this profile and the bucket\u{2019}s own policy."
                )
            case .s3Compatible:
                return Message(
                    summary: "Access to \u{201C}\(account)\u{201D} was denied.",
                    suggestion: "Check what the service lets this profile\u{2019}s keys do."
                )
            }
        case StorageProviderError.unauthorized:
            switch kind {
            case .azureBlob:
                return Message(
                    summary: "Azure didn\u{2019}t accept this sign-in.",
                    suggestion: "Run \u{201C}az login\u{201D} in Terminal, using an account in the storage account\u{2019}s tenant, then try again."
                )
            case .s3:
                return Message(
                    summary: "AWS didn\u{2019}t accept this profile\u{2019}s credentials.",
                    suggestion: "If it\u{2019}s an SSO profile, run \u{201C}aws sso login\u{201D} in Terminal. Otherwise check the keys in ~/.aws/credentials."
                )
            case .s3Compatible:
                return Message(
                    summary: "The service didn\u{2019}t accept this profile\u{2019}s keys.",
                    suggestion: "Check them in ~/.aws/credentials, and that the profile is the one for this service."
                )
            }
        case StorageProviderError.networkRestricted(let account):
            return Message(
                summary: "\u{201C}\(account)\u{201D} turned this request away.",
                suggestion: "The storage account\u{2019}s firewall or private-endpoint settings probably don\u{2019}t allow this network."
            )
        case StorageProviderError.clockSkewed:
            return Message(
                summary: "This Mac\u{2019}s clock is too far off for the request to be accepted.",
                suggestion: "Turn on \u{201C}Set time and date automatically\u{201D} in System Settings \u{25B8} General \u{25B8} Date & Time."
            )
        case StorageProviderError.sourceChanged:
            return Message(
                summary: "The file changed partway through.",
                suggestion: "Nothing was replaced. Try again once nothing is writing to it."
            )
        case StorageProviderError.alreadyExists:
            return Message(
                summary: "Something with this name is already there.",
                suggestion: "Nothing was replaced. Try again to choose whether to replace it."
            )
        case StorageProviderError.incompleteListing:
            return Message(
                summary: "\(kind.displayName) stopped before the end of the list.",
                suggestion: "Some items would be missing, so none are shown. Try again."
            )
        case StorageProviderError.notImplemented:
            return Message(summary: "\(kind.displayName) can\u{2019}t do that yet.", suggestion: nil)
        case let error as S3Error:
            return message(for: error, kind: kind)
        case let error as AzureBlobError:
            switch error {
            case .httpError(let status, let code, _): return serviceMessage(status: status, code: code, kind: kind)
            case .notHTTPResponse, .malformedResponse: return unreadable(kind)
            }
        case let error as AzureManagementError:
            switch error {
            case .managementForbidden:
                return Message(
                    summary: "This sign-in can\u{2019}t list storage accounts.",
                    suggestion: "Listing them needs the Reader role on the subscription."
                )
            case .unauthorized: return message(for: StorageProviderError.unauthorized, kind: .azureBlob)
            case .httpError(let status, _): return serviceMessage(status: status, code: nil, kind: .azureBlob)
            case .notHTTPResponse, .malformedResponse: return unreadable(.azureBlob)
            }
        case is DownloadSessionError:
            return unreadable(kind)
        case let error as LocalizedError:
            return Message(
                summary: error.errorDescription ?? error.localizedDescription,
                suggestion: error.recoverySuggestion
            )
        default:
            return Message(summary: error.localizedDescription, suggestion: nil)
        }
    }

    private static func message(for error: S3Error, kind: ProviderKind) -> Message {
        switch error {
        case .noSuchBucket(let bucket):
            return Message(summary: "There\u{2019}s no bucket called \u{201C}\(bucket)\u{201D}.", suggestion: "It may have been deleted or renamed.")
        case .wrongRegion(let bucket, let region):
            return Message(
                summary: "\u{201C}\(bucket)\u{201D} is in a different region\(region.map { " (\($0))" } ?? "").",
                suggestion: "Set the profile\u{2019}s region in ~/.aws/config to the bucket\u{2019}s, then connect again."
            )
        case .httpError(let status, let code, _):
            return serviceMessage(status: status, code: code, kind: kind)
        case .notHTTPResponse, .malformedResponse:
            return unreadable(kind)
        }
    }

    private static func unreadable(_ kind: ProviderKind) -> Message {
        Message(
            summary: "\(kind.displayName) sent a reply Strata couldn\u{2019}t read.",
            suggestion: "A proxy or sign-in page on this network may be answering instead."
        )
    }

    /// The failures someone can do something about, by the service's own code; the rest
    /// by status, always with the code, since that's what a search or a colleague needs.
    private static func serviceMessage(status: Int, code: String?, kind: ProviderKind) -> Message {
        let service = kind.displayName
        switch code {
        case "InvalidObjectState", "ObjectNotInActiveTierError":
            return Message(summary: "This object is archived.", suggestion: "Restore it from Glacier first; that can take minutes to hours.")
        case "BlobArchived":
            return Message(summary: "This blob is in the Archive tier.", suggestion: "Change its tier to Hot or Cool first; that can take hours.")
        case "LeaseIdMissing", "LeaseAlreadyPresent":
            return Message(summary: "Something else has a lease on this blob.", suggestion: "Wait for it to finish, or break the lease in the Azure portal.")
        case "BlobImmutableDueToPolicy":
            return Message(summary: "An immutability policy protects this blob.", suggestion: nil)
        case "SnapshotsPresent":
            return Message(summary: "This blob has snapshots.", suggestion: nil)
        case "DirectoryNotEmpty":
            return Message(summary: "The folder still has something in it.", suggestion: nil)
        case "ContainerNotFound":
            return Message(summary: "The container isn\u{2019}t there any more.", suggestion: nil)
        case "ContainerBeingDeleted":
            return Message(summary: "The container is being deleted.", suggestion: nil)
        case "EntityTooLarge", "RequestBodyTooLarge":
            return Message(summary: "The file is larger than \(service) accepts.", suggestion: nil)
        case "CopyFailed":
            return Message(summary: "\(service) accepted the copy, then couldn\u{2019}t finish it.", suggestion: "Try again.")
        case "FeatureNotYetSupportedForHierarchicalNamespaceAccounts":
            return Message(summary: "Data Lake accounts can\u{2019}t do this.", suggestion: nil)
        default:
            break
        }
        let detail = " (\(code ?? "HTTP \(status)"))"
        switch status {
        case 404:
            return Message(summary: "It isn\u{2019}t there any more.", suggestion: nil)
        case 429, 503:
            return Message(summary: "\(service) is too busy right now\(detail).", suggestion: "Try again in a moment.")
        case 500...:
            return Message(summary: "\(service) had a problem\(detail).", suggestion: "Try again in a moment.")
        default:
            return Message(summary: "\(service) refused the request\(detail).", suggestion: nil)
        }
    }

    /// One short line, for a column or a transfer row where there's no room for advice.
    static func summary(for error: any Error, kind: ProviderKind) -> String {
        message(for: error, kind: kind).summary
    }
}
