#ifndef BROTATO_ZIP_ARCHIVE_H
#define BROTATO_ZIP_ARCHIVE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char *name;
    uint32_t compressed_size;
    uint32_t uncompressed_size;
    uint16_t method;
    uint32_t crc32;
    uint64_t local_header_offset;
} BrotatoZipEntryInfo;

typedef struct {
    BrotatoZipEntryInfo *entries;
    size_t count;
} BrotatoZipListing;

// Lists entries inside a ZIP file. Free with brotato_zip_free_listing().
bool brotato_zip_list(const char *zip_path, BrotatoZipListing *out_listing, char *err_buf, size_t err_buf_len);
void brotato_zip_free_listing(BrotatoZipListing *listing);

// Extracts an entire ZIP file into dest_dir (with path-traversal protection).
bool brotato_zip_extract_all(const char *zip_path, const char *dest_dir, char *err_buf, size_t err_buf_len);

// Extracts a single named entry from a ZIP into a newly malloc'd buffer (caller frees).
bool brotato_zip_read_entry(const char *zip_path, const char *entry_name, uint8_t **out_data, size_t *out_len, char *err_buf, size_t err_buf_len);

// Creates a ZIP file from an array of relative paths and absolute disk source paths (Deflate level 1 for speed).
bool brotato_zip_create_from_files(const char *zip_path,
                                   const char *const *rel_paths,
                                   const char *const *src_paths,
                                   size_t count,
                                   char *err_buf,
                                   size_t err_buf_len);

#ifdef __cplusplus
}
#endif

#endif // BROTATO_ZIP_ARCHIVE_H
