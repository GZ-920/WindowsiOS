/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * Builds a FAT16 image for the guest's second (read-only) NVMe disk out of the
 * files in Documents/Shared. Windows then mounts it like a USB stick, which is
 * the only file path into the guest that does not depend on guest networking.
 *
 * Layout: MBR + one FAT16 partition starting at LBA 2048. Files get short 8.3
 * aliases (F0000001.EXT); NAMES.TXT maps every alias back to the real name so
 * long or non-ASCII names survive.
 */
#import "import_disk.h"

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
    SectorSize = 512,
    TotalSectors = 524288,        /* 256 MiB whole disk */
    PartStart = 2048,             /* 1 MiB alignment */
    VolumeSectors = TotalSectors - PartStart,
    FatSectors = 128,             /* 32768 entries, two copies */
    RootSectors = 32,             /* 512 directory entries */
    ClusterSectors = 16,          /* 8 KiB clusters */
    ClusterBytes = SectorSize * ClusterSectors,
    RootEntries = 512,
    DataStart = PartStart + 1 + 2 * FatSectors + RootSectors,
    DataClusters = (VolumeSectors - 1 - 2 * FatSectors - RootSectors) / ClusterSectors,
    MaxFiles = 200,
};

static const uint64_t MaxTotalBytes = 200ull << 20; /* keep the guest copy quick */

static void put16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
static void put32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}

static BOOL write_at(int fd, const void *buf, size_t len, uint64_t off) {
    const uint8_t *p = buf;
    while (len) {
        ssize_t n = pwrite(fd, p, len, (off_t)off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        p += n; len -= (size_t)n; off += (uint64_t)n;
    }
    return YES;
}

static NSError *disk_error(NSInteger code, NSString *text) {
    return [NSError errorWithDomain:@"WindowsiOS.ImportDisk" code:code
                           userInfo:@{NSLocalizedDescriptionKey: text}];
}

static uint64_t cluster_offset(uint32_t cluster) {
    return (uint64_t)(DataStart + (cluster - 2) * ClusterSectors) * SectorSize;
}

static NSString *short_extension(NSString *name) {
    NSString *ext = name.pathExtension.uppercaseString;
    NSMutableString *safe = [NSMutableString string];
    for (NSUInteger i = 0; i < ext.length && safe.length < 3; i++) {
        unichar c = [ext characterAtIndex:i];
        if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) [safe appendFormat:@"%C", c];
    }
    if (safe.length == 0) [safe appendString:@"BIN"];
    return [safe stringByPaddingToLength:3 withString:@" " startingAtIndex:0];
}

NSString * _Nullable WinIOSBuildImportDisk(NSString *sharedDir,
                                           NSString *outputPath,
                                           NSError **error) {
    if (error) *error = nil;
    NSFileManager *fm = [NSFileManager defaultManager];

    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:sharedDir error:nil] ?: @[];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *entry in [entries sortedArrayUsingSelector:@selector(compare:)]) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *full = [sharedDir stringByAppendingPathComponent:entry];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        if (!attrs || [attrs fileType] != NSFileTypeRegular) continue;
        [names addObject:entry];
        if (names.count >= MaxFiles) break;
    }
    if (names.count == 0) {
        [fm removeItemAtPath:outputPath error:nil];
        return nil;
    }

    /* Sizes first: validate the total before touching the disk. */
    NSMutableArray<NSNumber *> *sizes = [NSMutableArray arrayWithCapacity:names.count];
    uint64_t total = 0;
    for (NSString *name in names) {
        NSString *full = [sharedDir stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
        uint64_t size = [attrs[NSFileSize] unsignedLongLongValue];
        total += (size + ClusterBytes - 1) / ClusterBytes * ClusterBytes;
        if (total > MaxTotalBytes) {
            if (error) *error = disk_error(1, @"导入目录超过 200 MB，请先移走一些文件。");
            return nil;
        }
        [sizes addObject:@(size)];
    }

    NSString *tmp = [outputPath stringByAppendingFormat:@".%@.tmp", NSUUID.UUID.UUIDString];
    int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) {
        if (error) *error = disk_error(errno, @"无法创建导入磁盘文件。");
        return nil;
    }
    BOOL ok = ftruncate(fd, (off_t)TotalSectors * SectorSize) == 0;

    uint8_t *fat = ok ? calloc(FatSectors, SectorSize) : NULL;
    uint8_t *root = ok ? calloc(RootSectors, SectorSize) : NULL;
    if (!fat || !root) ok = NO;

    if (ok) {
        /* MBR: one FAT16 LBA partition. */
        uint8_t mbr[SectorSize] = {0};
        mbr[446 + 1] = 0x20; mbr[446 + 2] = 0x21;
        mbr[446 + 4] = 0x0e;
        mbr[446 + 5] = 0xfe; mbr[446 + 6] = 0xff; mbr[446 + 7] = 0xff;
        put32(mbr + 446 + 8, PartStart);
        put32(mbr + 446 + 12, VolumeSectors);
        mbr[510] = 0x55; mbr[511] = 0xaa;
        ok = write_at(fd, mbr, sizeof mbr, 0);
    }

    if (ok) {
        /* Boot sector / BPB. */
        uint8_t bs[SectorSize] = {0};
        bs[0] = 0xeb; bs[1] = 0x3c; bs[2] = 0x90;
        memcpy(bs + 3, "MSWIN4.1", 8);
        put16(bs + 11, SectorSize);
        bs[13] = ClusterSectors;
        put16(bs + 14, 1);                 /* reserved */
        bs[16] = 2;                        /* FATs */
        put16(bs + 17, RootEntries);
        put16(bs + 19, VolumeSectors < 0x10000 ? (uint16_t)VolumeSectors : 0);
        bs[21] = 0xf8;
        put16(bs + 22, FatSectors);
        put16(bs + 24, 63); put16(bs + 26, 255);
        put32(bs + 28, PartStart);
        put32(bs + 32, VolumeSectors);
        bs[36] = 0x80; bs[38] = 0x29;
        put32(bs + 39, 0x5753494f);
        memcpy(bs + 43, "IOS IMPORT ", 11);
        memcpy(bs + 54, "FAT16   ", 8);
        bs[510] = 0x55; bs[511] = 0xaa;
        ok = write_at(fd, bs, sizeof bs, (uint64_t)PartStart * SectorSize);
    }

    if (ok) {
        put16(fat, 0xfff8); put16(fat + 2, 0xffff);
        memcpy(root, "IOS IMPORT ", 11);
        root[11] = 0x08;                   /* volume label */
    }

    NSMutableString *manifest = [NSMutableString stringWithString:
                                 @"WindowsiOS imported files (read only)\r\n"];
    uint32_t next = 2;
    uint32_t rootIndex = 1;
    for (NSUInteger i = 0; ok && i < names.count; i++) {
        NSString *name = names[i];
        uint64_t size = sizes[i].unsignedLongLongValue;
        NSString *alias = [NSString stringWithFormat:@"F%07u.%@", (unsigned)(i + 1),
                           [short_extension(name) stringByTrimmingCharactersInSet:
                            [NSCharacterSet whitespaceCharacterSet]]];
        [manifest appendFormat:@"%@\t%@\r\n", alias, name];

        uint32_t clusters = (uint32_t)((size + ClusterBytes - 1) / ClusterBytes);
        if (next + clusters > DataClusters + 2) { ok = NO; break; }

        uint8_t *entry = root + (size_t)rootIndex * 32;
        rootIndex++;
        NSString *base = [alias stringByDeletingPathExtension];
        NSString *ext = [alias pathExtension];
        memset(entry, ' ', 11);
        memcpy(entry, base.UTF8String, MIN(base.length, (NSUInteger)8));
        memcpy(entry + 8, ext.UTF8String, MIN(ext.length, (NSUInteger)3));
        entry[11] = 0x20;                  /* archive */
        put16(entry + 26, clusters ? (uint16_t)next : 0);
        put32(entry + 28, (uint32_t)size);

        int src = open([sharedDir stringByAppendingPathComponent:name].fileSystemRepresentation, O_RDONLY);
        if (src < 0) { ok = NO; break; }
        uint8_t buffer[ClusterBytes];
        uint64_t left = size;
        for (uint32_t c = 0; c < clusters && ok; c++) {
            size_t want = (size_t)(left < ClusterBytes ? left : ClusterBytes);
            size_t got = 0;
            while (got < want) {
                ssize_t n = read(src, buffer + got, want - got);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) { ok = NO; break; }
                got += (size_t)n;
            }
            if (!ok) break;
            memset(buffer + want, 0, ClusterBytes - want);
            uint32_t cluster = next++;
            put16(fat + (size_t)cluster * 2,
                  (c + 1 < clusters) ? (uint16_t)(cluster + 1) : 0xffff);
            ok = write_at(fd, buffer, ClusterBytes, cluster_offset(cluster));
            left -= want;
        }
        close(src);
    }

    /* NAMES.TXT maps aliases back to the original file names. */
    if (ok) {
        NSData *map = [manifest dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t clusters = (uint32_t)((map.length + ClusterBytes - 1) / ClusterBytes);
        if (next + clusters > DataClusters + 2) {
            ok = NO;
        } else {
            uint8_t *entry = root + (size_t)rootIndex * 32;
            memset(entry, ' ', 11);
            memcpy(entry, "NAMES   TXT", 11);
            entry[11] = 0x20;
            put16(entry + 26, clusters ? (uint16_t)next : 0);
            put32(entry + 28, (uint32_t)map.length);
            uint8_t buffer[ClusterBytes];
            for (uint32_t c = 0; c < clusters && ok; c++) {
                size_t off = (size_t)c * ClusterBytes;
                size_t want = MIN(ClusterBytes, map.length - off);
                memset(buffer, 0, sizeof buffer);
                memcpy(buffer, (const uint8_t *)map.bytes + off, want);
                uint32_t cluster = next++;
                put16(fat + (size_t)cluster * 2,
                      (c + 1 < clusters) ? (uint16_t)(cluster + 1) : 0xffff);
                ok = write_at(fd, buffer, ClusterBytes, cluster_offset(cluster));
            }
        }
    }

    if (ok) {
        uint64_t fatStart = (uint64_t)(PartStart + 1) * SectorSize;
        size_t fatBytes = (size_t)FatSectors * SectorSize;
        size_t rootBytes = (size_t)RootSectors * SectorSize;
        ok = write_at(fd, fat, fatBytes, fatStart) &&
             write_at(fd, fat, fatBytes, fatStart + fatBytes) &&
             write_at(fd, root, rootBytes, fatStart + 2 * fatBytes);
    }

    free(fat);
    free(root);
    int saved = errno;
    if (ok) ok = fsync(fd) == 0;
    if (close(fd) != 0) ok = NO;
    if (ok && rename(tmp.fileSystemRepresentation, outputPath.fileSystemRepresentation) != 0) ok = NO;

    if (!ok) {
        unlink(tmp.fileSystemRepresentation);
        if (error) *error = disk_error(saved ?: EIO, @"创建导入磁盘失败；原有文件未受影响。");
        return nil;
    }
    return outputPath;
}
