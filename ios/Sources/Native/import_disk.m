/* SPDX-License-Identifier: GPL-2.0-or-later */
#import "import_disk.h"

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* FAT16 with 8 KiB clusters. 512 MiB whole disk, 1 MiB MBR offset.
 * 65,373 data clusters are safely within FAT16's 4,085..65,524 range. */
enum {
    Sector = 512, Sectors = 1048576, PartitionStart = 2048,
    VolumeSectors = Sectors - PartitionStart,
    FatSectors = 256, RootSectors = 32, ClusterSectors = 16,
    FatCount = 2, RootEntries = 512, ClusterBytes = Sector * ClusterSectors,
    DataClusters = (VolumeSectors - 1 - FatCount * FatSectors - RootSectors) / ClusterSectors,
    MaxFiles = 250,
};
static const uint64_t MaxFileBytes = 256ull << 20;
static const uint64_t MaxTotalBytes = 384ull << 20;

static void le16(uint8_t *p, uint16_t n) { p[0] = (uint8_t)n; p[1] = (uint8_t)(n >> 8); }
static void le32(uint8_t *p, uint32_t n) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(n >> (8 * i));
}
static BOOL write_at(int fd, const void *buf, size_t length, uint64_t offset) {
    const uint8_t *p = buf;
    while (length) {
        ssize_t n = pwrite(fd, p, length, (off_t)offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        p += n; length -= (size_t)n; offset += (uint64_t)n;
    }
    return YES;
}
static NSError *disk_error(NSInteger code, NSString *reason) {
    return [NSError errorWithDomain:@"WindowsiOS.ImportDisk" code:code
                          userInfo:@{NSLocalizedDescriptionKey: reason}];
}

static uint64_t cluster_offset(uint32_t cluster) {
    return ((uint64_t)PartitionStart + 1 + FatCount * FatSectors + RootSectors +
            (uint64_t)(cluster - 2) * ClusterSectors) * Sector;
}

static BOOL append_file(int output, const char *path, const uint8_t *bytes, uint64_t size,
                        uint32_t *nextCluster, uint8_t *fat, uint8_t *root,
                        uint32_t rootIndex, const char alias[11]) {
    uint32_t clusters = (uint32_t)((size + ClusterBytes - 1) / ClusterBytes);
    if (clusters > DataClusters || *nextCluster > DataClusters + 2 - clusters) return NO;
    uint32_t first = clusters ? *nextCluster : 0;
    uint8_t *entry = root + (size_t)rootIndex * 32;
    memcpy(entry, alias, 11);
    entry[11] = 0x20; /* archive */
    le16(entry + 26, (uint16_t)first);
    le32(entry + 28, (uint32_t)size);
    uint8_t buffer[ClusterBytes] = {0};
    int source = -1;
    if (path) {
        source = open(path, O_RDONLY | O_NOFOLLOW);
        if (source < 0) return NO;
        struct stat st;
        if (fstat(source, &st) != 0 || !S_ISREG(st.st_mode) || (uint64_t)st.st_size != size) {
            close(source); return NO;
        }
    }
    uint64_t remaining = size;
    for (uint32_t i = 0; i < clusters; i++) {
        uint32_t c = (*nextCluster)++;
        le16(fat + (size_t)c * 2, i + 1 < clusters ? (uint16_t)(c + 1) : 0xffff);
        size_t want = (size_t)(remaining < ClusterBytes ? remaining : ClusterBytes);
        if (path) {
            size_t got = 0;
            while (got < want) {
                ssize_t n = read(source, buffer + got, want - got);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) { close(source); return NO; }
                got += (size_t)n;
            }
        } else {
            memcpy(buffer, bytes + (size - remaining), want);
        }
        if (want < ClusterBytes) memset(buffer + want, 0, ClusterBytes - want);
        if (!write_at(output, buffer, ClusterBytes, cluster_offset(c))) {
            if (source >= 0) close(source);
            return NO;
        }
        remaining -= want;
    }
    if (source >= 0) {
        struct stat st;
        BOOL stable = fstat(source, &st) == 0 && (uint64_t)st.st_size == size;
        close(source);
        if (!stable) return NO;
    }
    return YES;
}

NSString *WinIOSBuildImportDisk(NSString *sharedDirectory, NSString *outputPath, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:sharedDirectory error:error];
    if (!children) return nil;
    NSArray<NSString *> *sorted = [children sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableArray<NSNumber *> *lengths = [NSMutableArray array];
    uint64_t total = 0;
    for (NSString *name in sorted) {
        if ([name hasPrefix:@"."]) continue;
        NSString *path = [sharedDirectory stringByAppendingPathComponent:name];
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        if (st.st_size < 0 || (uint64_t)st.st_size > MaxFileBytes ||
            total > MaxTotalBytes - (uint64_t)st.st_size) {
            if (error) *error = disk_error(1, @"导入文件超过 256 MiB 或总量超过 384 MiB；请从 Shared 移走大文件后重试。");
            return nil;
        }
        if (names.count >= MaxFiles) {
            if (error) *error = disk_error(2, @"Shared 最多可导入 250 个文件。");
            return nil;
        }
        total += (uint64_t)st.st_size;
        [names addObject:name];
        [lengths addObject:@(st.st_size)];
    }
    if (names.count == 0) {
        unlink(outputPath.fileSystemRepresentation);
        return nil;
    }

    /* 8.3 aliases are stable for a sorted snapshot. NAMES.TXT records UTF-8
     * originals, so filenames from iOS never depend on guest locale/code page. */
    NSMutableString *manifest = [NSMutableString stringWithString:@"WindowsiOS import disk (read only)\r\n"];
    NSMutableArray<NSData *> *aliases = [NSMutableArray arrayWithCapacity:names.count];
    for (NSUInteger i = 0; i < names.count; i++) {
        NSString *name = names[i];
        NSString *extension = name.pathExtension.uppercaseString;
        NSMutableString *safeExt = [NSMutableString string];
        for (NSUInteger j = 0; j < extension.length && safeExt.length < 3; j++) {
            unichar c = [extension characterAtIndex:j];
            if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) [safeExt appendFormat:@"%C", c];
        }
        if (safeExt.length == 0) [safeExt appendString:@"BIN"];
        NSString *base = [NSString stringWithFormat:@"F%07u", (unsigned)(i + 1)];
        NSString *alias = [NSString stringWithFormat:@"%@.%@", base, safeExt];
        NSString *escaped = [[name stringByReplacingOccurrencesOfString:@"\r" withString:@" "]
                             stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        [manifest appendFormat:@"%@\t%@\r\n", alias, escaped];
        NSString *entryName = [NSString stringWithFormat:@"%@%@", base,
                               [safeExt stringByPaddingToLength:3 withString:@" " startingAtIndex:0]];
        [aliases addObject:[entryName dataUsingEncoding:NSASCIIStringEncoding]];
    }
    NSData *manifestData = [manifest dataUsingEncoding:NSUTF8StringEncoding];
    if (total + manifestData.length > MaxTotalBytes || manifestData.length > UINT32_MAX) {
        if (error) *error = disk_error(3, @"导入列表超过容量限制。");
        return nil;
    }
    uint64_t neededClusters = (manifestData.length + ClusterBytes - 1) / ClusterBytes;
    for (NSNumber *length in lengths) neededClusters += (length.unsignedLongLongValue + ClusterBytes - 1) / ClusterBytes;
    if (neededClusters > DataClusters) {
        if (error) *error = disk_error(4, @"导入文件超过 FAT16 磁盘容量。");
        return nil;
    }

    NSString *temp = [outputPath stringByAppendingFormat:@".%@.tmp", NSUUID.UUID.UUIDString];
    int output = open(temp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (output < 0) {
        if (error) *error = disk_error(errno, @"无法创建导入盘临时文件。");
        return nil;
    }
    BOOL ok = ftruncate(output, (off_t)Sectors * Sector) == 0;
    uint8_t mbr[Sector] = {0};
    uint8_t boot[Sector] = {0};
    uint8_t *fat = calloc(FatSectors, Sector);
    uint8_t *root = calloc(RootSectors, Sector);
    if (!fat || !root) ok = NO;
    if (ok) {
        mbr[446 + 1] = 0x20; mbr[446 + 2] = 0x21; /* approximate start CHS */
        mbr[446 + 4] = 0x0e; /* FAT16 LBA */
        mbr[446 + 5] = 0xfe; mbr[446 + 6] = 0xff; mbr[446 + 7] = 0xff;
        le32(mbr + 446 + 8, PartitionStart);
        le32(mbr + 446 + 12, VolumeSectors);
        mbr[510] = 0x55; mbr[511] = 0xaa;
        ok = write_at(output, mbr, sizeof mbr, 0);
    }
    if (ok) {
        boot[0] = 0xeb; boot[1] = 0x3c; boot[2] = 0x90;
        memcpy(boot + 3, "WINIOS  ", 8);
        le16(boot + 11, Sector);
        boot[13] = ClusterSectors;
        le16(boot + 14, 1); /* reserved sectors */
        boot[16] = FatCount;
        le16(boot + 17, RootEntries);
        boot[21] = 0xf8; /* fixed disk */
        le16(boot + 22, FatSectors);
        le16(boot + 24, 63); le16(boot + 26, 255);
        le32(boot + 28, PartitionStart);
        le32(boot + 32, VolumeSectors);
        boot[36] = 0x80; boot[38] = 0x29;
        le32(boot + 39, 0x5753494f); /* stable volume serial */
        memcpy(boot + 43, "IOS IMPORT ", 11);
        memcpy(boot + 54, "FAT16   ", 8);
        boot[510] = 0x55; boot[511] = 0xaa;
        ok = write_at(output, boot, sizeof boot, (uint64_t)PartitionStart * Sector);
    }
    if (ok) {
        le16(fat, 0xfff8); le16(fat + 2, 0xffff);
        memcpy(root, "IOS IMPORT ", 11); root[11] = 0x08;
    }
    uint32_t nextCluster = 2;
    for (NSUInteger i = 0; ok && i < names.count; i++) {
        NSString *path = [sharedDirectory stringByAppendingPathComponent:names[i]];
        ok = append_file(output, path.fileSystemRepresentation, NULL,
                         lengths[i].unsignedLongLongValue, &nextCluster, fat, root,
                         (uint32_t)i + 1, aliases[i].bytes);
    }
    static const char mapName[11] = {'N','A','M','E','S',' ',' ',' ','T','X','T'};
    if (ok) ok = append_file(output, NULL, manifestData.bytes, manifestData.length,
                             &nextCluster, fat, root, (uint32_t)names.count + 1, mapName);
    uint64_t fatStart = ((uint64_t)PartitionStart + 1) * Sector;
    size_t fatBytes = (size_t)FatSectors * Sector;
    size_t rootBytes = (size_t)RootSectors * Sector;
    if (ok) ok = write_at(output, fat, fatBytes, fatStart) &&
                 write_at(output, fat, fatBytes, fatStart + fatBytes) &&
                 write_at(output, root, rootBytes, fatStart + 2 * fatBytes);
    free(fat);
    free(root);
    if (ok) ok = fsync(output) == 0;
    int savedErrno = errno;
    if (close(output) != 0) { ok = NO; savedErrno = errno; }
    if (ok && rename(temp.fileSystemRepresentation, outputPath.fileSystemRepresentation) != 0) {
        ok = NO;
        savedErrno = errno;
    }
    if (!ok) {
        if (savedErrno == 0) savedErrno = errno ? errno : EIO;
        unlink(temp.fileSystemRepresentation);
        if (error) *error = disk_error(savedErrno, @"创建导入磁盘失败；原有磁盘未被修改。");
        return nil;
    }
    return outputPath;
}
