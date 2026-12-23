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
                    summary: String(localized: "This sign-in can\u{2019}t read blob data in \u{201C}\(account)\u{201D}."),
                    suggestion: String(localized: "It needs the Storage Blob Data Reader or Contributor role. Owner, Contributor and Reader on the account don\u{2019}t include access to the data itself.")
                )
            case .s3:
                return Message(
                    summary: String(localized: "Access to \u{201C}\(account)\u{201D} was denied."),
                    suggestion: String(localized: "Check the IAM policy for this profile and the bucket\u{2019}s own policy.")
                )
            case .s3Compatible:
                return Message(
                    summary: String(localized: "Access to \u{201C}\(account)\u{201D} was denied."),
                    suggestion: String(localized: "Check what the service lets this profile\u{2019}s keys do.")
                )
            }
        case StorageProviderError.unauthorized:
            switch kind {
            case .azureBlob:
                return Message(
                    summary: String(localized: "Azure didn\u{2019}t accept this sign-in."),
                    suggestion: String(localized: "Run \u{201C}az login\u{201D} in Terminal, using an account in the storage account\u{2019}s tenant, then try again.")
                )
            case .s3:
                return Message(
                    summary: String(localized: "AWS didn\u{2019}t accept this profile\u{2019}s credentials."),
                    suggestion: String(localized: "If it\u{2019}s an SSO profile, run \u{201C}aws sso login\u{201D} in Terminal. Otherwise check the keys in ~/.aws/credentials.")
                )
            case .s3Compatible:
                return Message(
                    summary: String(localized: "The service didn\u{2019}t accept this profile\u{2019}s keys."),
                    suggestion: String(localized: "Check them in ~/.aws/credentials, and that the profile is the one for this service.")
                )
            }
        case StorageProviderError.networkRestricted(let account):
            return Message(
                summary: String(localized: "\u{201C}\(account)\u{201D} turned this request away."),
                suggestion: String(localized: "The storage account\u{2019}s firewall or private-endpoint settings probably don\u{2019}t allow this network.")
            )
        case StorageProviderError.clockSkewed:
            return Message(
                summary: String(localized: "This Mac\u{2019}s clock is too far off for the request to be accepted."),
                suggestion: String(localized: "Turn on \u{201C}Set time and date automatically\u{201D} in System Settings \u{25B8} General \u{25B8} Date & Time.")
            )
        case StorageProviderError.sourceChanged:
            return Message(
                summary: String(localized: "The file changed partway through."),
                suggestion: String(localized: "Nothing was replaced. Try again once nothing is writing to it.")
            )
        case StorageProviderError.alreadyExists:
            return Message(
                summary: String(localized: "Something with this name is already there."),
                suggestion: String(localized: "Nothing was replaced. Try again to choose whether to replace it.")
            )
        case StorageProviderError.incompleteListing:
            return Message(
                summary: String(localized: "\(kind.displayName) stopped before the end of the list."),
                suggestion: String(localized: "Some items would be missing, so none are shown. Try again.")
            )
        case StorageProviderError.notImplemented:
            return Message(summary: String(localized: "\(kind.displayName) can\u{2019}t do that yet."), suggestion: nil)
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
                    summary: String(localized: "This sign-in can\u{2019}t list storage accounts."),
                    suggestion: String(localized: "Listing them needs the Reader role on the subscription.")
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
            return Message(summary: String(localized: "There\u{2019}s no bucket called \u{201C}\(bucket)\u{201D}."), suggestion: String(localized: "It may have been deleted or renamed."))
        case .wrongRegion(let bucket, let region):
            return Message(
                summary: region.map { String(localized: "\u{201C}\(bucket)\u{201D} is in a different region (\($0)).") }
                    ?? String(localized: "\u{201C}\(bucket)\u{201D} is in a different region."),
                suggestion: String(localized: "Set the profile\u{2019}s region in ~/.aws/config to the bucket\u{2019}s, then connect again.")
            )
        case .httpError(let status, let code, _):
            return serviceMessage(status: status, code: code, kind: kind)
        case .notHTTPResponse, .malformedResponse:
            return unreadable(kind)
        }
    }

    private static func unreadable(_ kind: ProviderKind) -> Message {
        Message(
            summary: String(localized: "\(kind.displayName) sent a reply Strata couldn\u{2019}t read."),
            suggestion: String(localized: "A proxy or sign-in page on this network may be answering instead.")
        )
    }

    /// The failures someone can do something about, by the service's own code; the rest
    /// by status, always with the code, since that's what a search or a colleague needs.
    private static func serviceMessage(status: Int, code: String?, kind: ProviderKind) -> Message {
        let service = kind.displayName
        switch code {
        case "InvalidObjectState", "ObjectNotInActiveTierError":
            return Message(summary: String(localized: "This object is archived."), suggestion: String(localized: "Restore it from Glacier first; that can take minutes to hours."))
        case "BlobArchived":
            return Message(summary: String(localized: "This blob is in the Archive tier."), suggestion: String(localized: "Change its tier to Hot or Cool first; that can take hours."))
        case "LeaseIdMissing", "LeaseAlreadyPresent":
            return Message(summary: String(localized: "Something else has a lease on this blob."), suggestion: String(localized: "Wait for it to finish, or break the lease in the Azure portal."))
        case "BlobImmutableDueToPolicy":
            return Message(summary: String(localized: "An immutability policy protects this blob."), suggestion: nil)
        case "SnapshotsPresent":
            return Message(summary: String(localized: "This blob has snapshots."), suggestion: nil)
        case "DirectoryNotEmpty":
            return Message(summary: String(localized: "The folder still has something in it."), suggestion: nil)
        case "ContainerNotFound":
            return Message(summary: String(localized: "The container isn\u{2019}t there any more."), suggestion: nil)
        case "ContainerBeingDeleted":
            return Message(summary: String(localized: "The container is being deleted."), suggestion: nil)
        case "EntityTooLarge", "RequestBodyTooLarge":
            return Message(summary: String(localized: "The file is larger than \(service) accepts."), suggestion: nil)
        case "CopyFailed":
            return Message(summary: String(localized: "\(service) accepted the copy, then couldn\u{2019}t finish it."), suggestion: String(localized: "Try again."))
        case "FeatureNotYetSupportedForHierarchicalNamespaceAccounts":
            return Message(summary: String(localized: "Data Lake accounts can\u{2019}t do this."), suggestion: nil)
        default:
            break
        }
        let reference = code ?? "HTTP \(status)"
        switch status {
        case 404:
            return Message(summary: String(localized: "It isn\u{2019}t there any more."), suggestion: nil)
        case 429, 503:
            return Message(summary: String(localized: "\(service) is too busy right now (\(reference))."), suggestion: String(localized: "Try again in a moment."))
        case 500...:
            return Message(summary: String(localized: "\(service) had a problem (\(reference))."), suggestion: String(localized: "Try again in a moment."))
        default:
            return Message(summary: String(localized: "\(service) refused the request (\(reference))."), suggestion: nil)
        }
    }

    /// One short line, for a column or a transfer row where there's no room for advice.
    static func summary(for error: any Error, kind: ProviderKind) -> String {
        message(for: error, kind: kind).summary
    }
}
