//  SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

///
/// Different schema versions shipped with this project.
///
enum SchemaVersion: UInt64 {
    case initial = 100
    case deletedLocalFileMetadata = 200
    case addedLockTokenPropertyToRealmItemMetadata = 201
    case addedIsLockFileOfLocalOriginToRealmItemMetadata = 202
    case addedCanonicalPathKeysToRealmItemMetadata = 203
    case addedNormalizedFileNameIndexToRealmItemMetadata = 204
    case addedExcludedFromSyncItems = 205
    case addedPendingChunkUploadCleanup = 206
    case addedChangeDeliverySessions = 207
    case addedFileProviderContentVersion = 208
    case addedChangeDeliveryAcknowledgementState = 209
    case addedDownloadedIndexToRealmItemMetadata = 210
    case addedBundleFolderModeFieldsToRealmItemMetadata = 211
    case addedPackageModeApps = 212
    case addedPendingBundleCreates = 213
    case addedServerBundles = 214
    case addedPlainFolderPackages = 215
    case addedBundleBases = 216
}
