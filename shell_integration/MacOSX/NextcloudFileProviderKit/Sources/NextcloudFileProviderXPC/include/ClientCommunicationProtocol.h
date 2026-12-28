/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef ClientCommunicationProtocol_h
#define ClientCommunicationProtocol_h

#import <Foundation/Foundation.h>

@protocol ClientCommunicationProtocol

/**
 * @brief Get the raw file provider domain identifier value.
 */
- (void)getFileProviderDomainIdentifierWithCompletionHandler:(void(^)(NSString *extensionAccountId, NSError *error))completionHandler;

/**
 * @brief Ask the file provider extension whether it has dirty user data.
 */
- (void)hasDirtyUserDataWithCompletionHandler:(void(^)(BOOL hasDirtyUserData))completionHandler;

- (void)configureAccountWithUser:(NSString *)user
                          userId:(NSString *)userId
                       serverUrl:(NSString *)serverUrl
                        password:(NSString *)password
                       userAgent:(NSString *)userAgent;

/**
 * @brief Clear the in-memory account and delete the stored password.
 *
 * The main app sends this when the account is signed out, needs credentials again, is redirected or must accept the terms of service.
 */
- (void)removeAccountConfig;

/**
 * @brief Forget the account and delete the password the extension stored for this domain, then call the completion handler.
 *
 * The main app calls this before it removes the domain.
 * deleted is YES when no item of this domain is left, including when there was none.
 */
- (void)deletePasswordWithCompletionHandler:(void (^)(BOOL deleted))completionHandler;

- (void)setIgnoreList:(NSArray<NSString *> *)ignoreList;

/**
 * @brief Pause or resume synchronization of this domain, as chosen by the user in the app.
 *
 * While paused the extension refuses every request that needs the server (like `blockSync`) and cancels the uploads and downloads that are
 * running; uploads are asked for again after resuming. The choice is stored, so it survives restarts. The extension reports `SYNC_PAUSED`
 * through `reportSyncStatus:forDomainIdentifier:` while paused.
 */
- (void)setSyncPaused:(BOOL)paused;

/**
 * @brief Sync app bundles and packages (.app, .pages, …) as folders plus a manifest, as chosen in the app's settings.
 *
 * Sent on every connection and when the setting changes. While off, bundles are excluded from sync.
 */
- (void)setBundleSyncEnabled:(BOOL)enabled;

/**
 * @brief Process numeric WebDAV file IDs received from notify-push.
 *
 * An empty array represents a legacy notification without file IDs and must trigger a refresh.
 * Otherwise, the extension refreshes only if at least one file ID belongs to locally known metadata.
 */
- (void)processFileIdsChanged:(NSArray<NSNumber *> *)fileIds
             completionHandler:(void(^)(BOOL processed))completionHandler;

@end

#endif /* ClientCommunicationProtocol_h */
