/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef WINIOS_IMPORT_DISK_H
#define WINIOS_IMPORT_DISK_H

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/* Builds a read-only-for-guest FAT16 image from the direct files in `sharedDir`
   and returns its path, or nil when there is nothing to import (no files) or on
   error. The image is written to a temporary name and renamed into place, so a
   failure never leaves a half-written disk behind. */
NSString * _Nullable WinIOSBuildImportDisk(NSString *sharedDir,
                                           NSString *outputPath,
                                           NSError **error);

NS_ASSUME_NONNULL_END

#endif
