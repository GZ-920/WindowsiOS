/* SPDX-License-Identifier: GPL-2.0-or-later */
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/* Builds an atomic, read-only-for-guest FAT16 NVMe image from direct files in
 * Documents/Shared. Returns nil (without an error) when Shared has no files.
 * Never modifies the primary Windows disk or an existing published image on
 * error. Call only before hv_winvm_create; the guest sees a boot-time snapshot. */
NSString * _Nullable WinIOSBuildImportDisk(NSString *sharedDirectory,
                                           NSString *outputPath,
                                           NSError **error);

NS_ASSUME_NONNULL_END
