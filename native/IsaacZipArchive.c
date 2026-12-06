#include "IsaacZipArchive.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <zlib.h>

static uint16_t rd16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void wr16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
}

static void wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
    p[2] = (uint8_t)((v >> 16) & 0xFF);
    p[3] = (uint8_t)((v >> 24) & 0xFF);
}

static void set_err(char *buf, size_t len, const char *msg) {
    if (buf && len > 0) {
        snprintf(buf, len, "%s", msg ? msg : "unknown error");
    }
}

static bool mkdir_p(const char *path) {
    if (!path || !*path) return false;
    char tmp[2048];
    size_t n = strlen(path);
    if (n >= sizeof(tmp)) return false;
    memcpy(tmp, path, n + 1);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) {
        struct stat st;
        if (stat(tmp, &st) != 0 || !S_ISDIR(st.st_mode)) return false;
    }
    return true;
}

static bool is_safe_rel_path(const char *name) {
    if (!name || !*name) return false;
    if (name[0] == '/' || name[0] == '\\') return false;
    if (strstr(name, "..") != NULL) {
        // Reject any path segment equal to ".."
        const char *p = name;
        while (*p) {
            const char *slash = p;
            while (*slash && *slash != '/' && *slash != '\\') slash++;
            if ((slash - p) == 2 && p[0] == '.' && p[1] == '.') return false;
            p = (*slash) ? (slash + 1) : slash;
        }
    }
    return true;
}

static bool find_eocd(FILE *fp, uint64_t file_size, uint32_t *cd_size, uint32_t *cd_offset, uint16_t *total_entries) {
    if (file_size < 22) return false;
    size_t search_len = (file_size < 65557) ? (size_t)file_size : 65557;
    uint8_t *buf = (uint8_t *)malloc(search_len);
    if (!buf) return false;

    if (fseeko(fp, (off_t)(file_size - search_len), SEEK_SET) != 0 ||
        fread(buf, 1, search_len, fp) != search_len) {
        free(buf);
        return false;
    }

    for (size_t i = search_len - 22; ; i--) {
        if (buf[i] == 0x50 && buf[i + 1] == 0x4B && buf[i + 2] == 0x05 && buf[i + 3] == 0x06) {
            uint16_t comment_len = rd16(buf + i + 20);
            if (i + 22 + comment_len == search_len) {
                *total_entries = rd16(buf + i + 10);
                *cd_size = rd32(buf + i + 12);
                *cd_offset = rd32(buf + i + 16);
                free(buf);
                return true;
            }
        }
        if (i == 0) break;
    }
    free(buf);
    return false;
}

bool brotato_zip_list(const char *zip_path, BrotatoZipListing *out_listing, char *err_buf, size_t err_buf_len) {
    memset(out_listing, 0, sizeof(*out_listing));
    FILE *fp = fopen(zip_path, "rb");
    if (!fp) {
        set_err(err_buf, err_buf_len, "Cannot open ZIP file");
        return false;
    }
    fseeko(fp, 0, SEEK_END);
    off_t fsz = ftello(fp);
    if (fsz < 22) {
        fclose(fp);
        set_err(err_buf, err_buf_len, "File too small to be a ZIP");
        return false;
    }

    uint32_t cd_size = 0, cd_offset = 0;
    uint16_t total_entries = 0;
    if (!find_eocd(fp, (uint64_t)fsz, &cd_size, &cd_offset, &total_entries)) {
        fclose(fp);
        set_err(err_buf, err_buf_len, "Invalid ZIP: EOCD not found");
        return false;
    }
    if ((uint64_t)cd_offset + (uint64_t)cd_size > (uint64_t)fsz) {
        fclose(fp);
        set_err(err_buf, err_buf_len, "Corrupt ZIP central directory bounds");
        return false;
    }

    uint8_t *cd = (uint8_t *)malloc(cd_size > 0 ? cd_size : 1);
    if (!cd) {
        fclose(fp);
        set_err(err_buf, err_buf_len, "Out of memory");
        return false;
    }
    if (fseeko(fp, (off_t)cd_offset, SEEK_SET) != 0 || fread(cd, 1, cd_size, fp) != cd_size) {
        free(cd);
        fclose(fp);
        set_err(err_buf, err_buf_len, "Failed to read central directory");
        return false;
    }
    fclose(fp);

    BrotatoZipEntryInfo *entries = (BrotatoZipEntryInfo *)calloc(total_entries > 0 ? total_entries : 1, sizeof(BrotatoZipEntryInfo));
    if (!entries) {
        free(cd);
        set_err(err_buf, err_buf_len, "Out of memory");
        return false;
    }

    size_t pos = 0;
    size_t out_n = 0;
    while (pos + 46 <= cd_size && out_n < total_entries) {
        if (rd32(cd + pos) != 0x02014B50U) break;
        uint16_t method = rd16(cd + pos + 10);
        uint32_t crc = rd32(cd + pos + 16);
        uint32_t csz = rd32(cd + pos + 20);
        uint32_t usz = rd32(cd + pos + 24);
        uint16_t nlen = rd16(cd + pos + 28);
        uint16_t elen = rd16(cd + pos + 30);
        uint16_t clen = rd16(cd + pos + 32);
        uint32_t lhoff = rd32(cd + pos + 42);
        if (pos + 46 + nlen + elen + clen > cd_size) break;

        char *name = (char *)malloc(nlen + 1);
        if (!name) break;
        memcpy(name, cd + pos + 46, nlen);
        name[nlen] = '\0';
        for (size_t k = 0; k < nlen; k++) {
            if (name[k] == '\\') name[k] = '/';
        }

        entries[out_n].name = name;
        entries[out_n].compressed_size = csz;
        entries[out_n].uncompressed_size = usz;
        entries[out_n].method = method;
        entries[out_n].crc32 = crc;
        entries[out_n].local_header_offset = lhoff;
        out_n++;
        pos += 46 + nlen + elen + clen;
    }

    free(cd);
    out_listing->entries = entries;
    out_listing->count = out_n;
    return true;
}

void brotato_zip_free_listing(BrotatoZipListing *listing) {
    if (!listing) return;
    for (size_t i = 0; i < listing->count; i++) {
        free(listing->entries[i].name);
    }
    free(listing->entries);
    listing->entries = NULL;
    listing->count = 0;
}

static bool read_entry_payload(FILE *fp, const BrotatoZipEntryInfo *e, uint8_t **out_data, size_t *out_len, char *err_buf, size_t err_buf_len) {
    uint8_t lh[30];
    if (fseeko(fp, (off_t)e->local_header_offset, SEEK_SET) != 0 || fread(lh, 1, 30, fp) != 30) {
        set_err(err_buf, err_buf_len, "Failed to read local file header");
        return false;
    }
    if (rd32(lh) != 0x04034B50U) {
        set_err(err_buf, err_buf_len, "Bad local file header magic");
        return false;
    }
    uint16_t nlen = rd16(lh + 26);
    uint16_t elen = rd16(lh + 28);
    if (fseeko(fp, (off_t)(e->local_header_offset + 30 + nlen + elen), SEEK_SET) != 0) {
        set_err(err_buf, err_buf_len, "Seek failed");
        return false;
    }

    uint8_t *cbuf = (uint8_t *)malloc(e->compressed_size > 0 ? e->compressed_size : 1);
    if (!cbuf) {
        set_err(err_buf, err_buf_len, "Out of memory");
        return false;
    }
    if (e->compressed_size > 0 && fread(cbuf, 1, e->compressed_size, fp) != e->compressed_size) {
        free(cbuf);
        set_err(err_buf, err_buf_len, "Truncated entry payload");
        return false;
    }

    if (e->method == 0) {
        *out_data = cbuf;
        *out_len = e->uncompressed_size;
        return true;
    } else if (e->method == 8) {
        uint8_t *ubuf = (uint8_t *)malloc(e->uncompressed_size > 0 ? e->uncompressed_size : 1);
        if (!ubuf) {
            free(cbuf);
            set_err(err_buf, err_buf_len, "Out of memory");
            return false;
        }
        z_stream strm;
        memset(&strm, 0, sizeof(strm));
        if (inflateInit2(&strm, -MAX_WBITS) != Z_OK) {
            free(cbuf);
            free(ubuf);
            set_err(err_buf, err_buf_len, "inflateInit2 failed");
            return false;
        }
        strm.next_in = cbuf;
        strm.avail_in = e->compressed_size;
        strm.next_out = ubuf;
        strm.avail_out = e->uncompressed_size;
        int rc = inflate(&strm, Z_FINISH);
        inflateEnd(&strm);
        free(cbuf);
        if (rc != Z_STREAM_END && !(e->uncompressed_size == 0 && rc == Z_OK)) {
            free(ubuf);
            set_err(err_buf, err_buf_len, "Deflate decompression failed");
            return false;
        }
        *out_data = ubuf;
        *out_len = strm.total_out;
        return true;
    } else {
        free(cbuf);
        set_err(err_buf, err_buf_len, "Unsupported ZIP compression method");
        return false;
    }
}

bool brotato_zip_read_entry(const char *zip_path, const char *entry_name, uint8_t **out_data, size_t *out_len, char *err_buf, size_t err_buf_len) {
    *out_data = NULL;
    *out_len = 0;
    BrotatoZipListing listing;
    if (!brotato_zip_list(zip_path, &listing, err_buf, err_buf_len)) return false;

    const BrotatoZipEntryInfo *found = NULL;
    for (size_t i = 0; i < listing.count; i++) {
        if (strcmp(listing.entries[i].name, entry_name) == 0) {
            found = &listing.entries[i];
            break;
        }
    }
    if (!found) {
        brotato_zip_free_listing(&listing);
        set_err(err_buf, err_buf_len, "Entry not found");
        return false;
    }

    FILE *fp = fopen(zip_path, "rb");
    if (!fp) {
        brotato_zip_free_listing(&listing);
        set_err(err_buf, err_buf_len, "Cannot reopen ZIP");
        return false;
    }
    bool ok = read_entry_payload(fp, found, out_data, out_len, err_buf, err_buf_len);
    fclose(fp);
    brotato_zip_free_listing(&listing);
    return ok;
}

bool brotato_zip_extract_all(const char *zip_path, const char *dest_dir, char *err_buf, size_t err_buf_len) {
    BrotatoZipListing listing;
    if (!brotato_zip_list(zip_path, &listing, err_buf, err_buf_len)) return false;
    if (!mkdir_p(dest_dir)) {
        brotato_zip_free_listing(&listing);
        set_err(err_buf, err_buf_len, "Cannot create extraction directory");
        return false;
    }

    FILE *fp = fopen(zip_path, "rb");
    if (!fp) {
        brotato_zip_free_listing(&listing);
        set_err(err_buf, err_buf_len, "Cannot open ZIP for extraction");
        return false;
    }

    for (size_t i = 0; i < listing.count; i++) {
        const BrotatoZipEntryInfo *e = &listing.entries[i];
        if (!is_safe_rel_path(e->name)) continue;
        size_t nlen = strlen(e->name);
        if (nlen == 0) continue;

        char full[2048];
        if (snprintf(full, sizeof(full), "%s/%s", dest_dir, e->name) >= (int)sizeof(full)) continue;

        if (e->name[nlen - 1] == '/') {
            mkdir_p(full);
            continue;
        }

        char *last_slash = strrchr(full, '/');
        if (last_slash) {
            *last_slash = '\0';
            mkdir_p(full);
            *last_slash = '/';
        }

        uint8_t *data = NULL;
        size_t dlen = 0;
        if (!read_entry_payload(fp, e, &data, &dlen, err_buf, err_buf_len)) {
            fclose(fp);
            brotato_zip_free_listing(&listing);
            return false;
        }
        FILE *out = fopen(full, "wb");
        if (!out) {
            free(data);
            fclose(fp);
            brotato_zip_free_listing(&listing);
            set_err(err_buf, err_buf_len, "Cannot write extracted file");
            return false;
        }
        if (dlen > 0 && fwrite(data, 1, dlen, out) != dlen) {
            fclose(out);
            free(data);
            fclose(fp);
            brotato_zip_free_listing(&listing);
            set_err(err_buf, err_buf_len, "Write error during extraction");
            return false;
        }
        fclose(out);
        free(data);
    }

    fclose(fp);
    brotato_zip_free_listing(&listing);
    return true;
}

typedef struct {
    char *rel;
    uint32_t crc;
    uint32_t csize;
    uint32_t usize;
    uint16_t method;
    uint32_t lhoff;
} WriteCDRec;

bool brotato_zip_create_from_files(const char *zip_path,
                                   const char *const *rel_paths,
                                   const char *const *src_paths,
                                   size_t count,
                                   char *err_buf,
                                   size_t err_buf_len) {
    char parent[2048];
    snprintf(parent, sizeof(parent), "%s", zip_path);
    char *sl = strrchr(parent, '/');
    if (sl) {
        *sl = '\0';
        mkdir_p(parent);
    }

    FILE *out = fopen(zip_path, "wb");
    if (!out) {
        set_err(err_buf, err_buf_len, "Cannot open output ZIP for writing");
        return false;
    }

    WriteCDRec *recs = (WriteCDRec *)calloc(count > 0 ? count : 1, sizeof(WriteCDRec));
    if (!recs) {
        fclose(out);
        set_err(err_buf, err_buf_len, "Out of memory");
        return false;
    }

    size_t written = 0;
    for (size_t i = 0; i < count; i++) {
        FILE *in = fopen(src_paths[i], "rb");
        if (!in) continue;
        fseeko(in, 0, SEEK_END);
        off_t sz = ftello(in);
        fseeko(in, 0, SEEK_SET);
        if (sz < 0) {
            fclose(in);
            continue;
        }

        uint8_t *raw = (uint8_t *)malloc(sz > 0 ? (size_t)sz : 1);
        if (!raw) {
            fclose(in);
            goto fail;
        }
        if (sz > 0 && fread(raw, 1, (size_t)sz, in) != (size_t)sz) {
            free(raw);
            fclose(in);
            goto fail;
        }
        fclose(in);

        uint32_t crc = (uint32_t)crc32(0L, Z_NULL, 0);
        if (sz > 0) crc = (uint32_t)crc32(crc, raw, (uInt)sz);

        // Use raw Deflate (level 1) if it actually shrinks the file, else STORE (0)
        uint16_t method = 0;
        uint8_t *payload = raw;
        uint32_t csize = (uint32_t)sz;
        uint8_t *comp = NULL;

        if (sz > 64) {
            uLong bound = compressBound((uLong)sz) + 16;
            comp = (uint8_t *)malloc(bound);
            if (comp) {
                z_stream strm;
                memset(&strm, 0, sizeof(strm));
                if (deflateInit2(&strm, 1, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY) == Z_OK) {
                    strm.next_in = raw;
                    strm.avail_in = (uInt)sz;
                    strm.next_out = comp;
                    strm.avail_out = (uInt)bound;
                    if (deflate(&strm, Z_FINISH) == Z_STREAM_END && strm.total_out < (uLong)sz) {
                        method = 8;
                        payload = comp;
                        csize = (uint32_t)strm.total_out;
                    }
                    deflateEnd(&strm);
                }
            }
        }

        uint32_t lhoff = (uint32_t)ftello(out);
        size_t nlen = strlen(rel_paths[i]);
        uint8_t lh[30];
        memset(lh, 0, sizeof(lh));
        wr32(lh + 0, 0x04034B50U);
        wr16(lh + 4, 20);
        wr16(lh + 6, 0x0800); // UTF-8 filename flag
        wr16(lh + 8, method);
        wr32(lh + 14, crc);
        wr32(lh + 18, csize);
        wr32(lh + 22, (uint32_t)sz);
        wr16(lh + 26, (uint16_t)nlen);

        if (fwrite(lh, 1, 30, out) != 30 ||
            fwrite(rel_paths[i], 1, nlen, out) != nlen ||
            (csize > 0 && fwrite(payload, 1, csize, out) != csize)) {
            free(comp);
            free(raw);
            goto fail;
        }
        free(comp);
        free(raw);

        recs[written].rel = strdup(rel_paths[i]);
        recs[written].crc = crc;
        recs[written].csize = csize;
        recs[written].usize = (uint32_t)sz;
        recs[written].method = method;
        recs[written].lhoff = lhoff;
        written++;
    }

    uint32_t cd_start = (uint32_t)ftello(out);
    for (size_t i = 0; i < written; i++) {
        size_t nlen = strlen(recs[i].rel);
        uint8_t ch[46];
        memset(ch, 0, sizeof(ch));
        wr32(ch + 0, 0x02014B50U);
        wr16(ch + 4, 20);
        wr16(ch + 6, 20);
        wr16(ch + 8, 0x0800);
        wr16(ch + 10, recs[i].method);
        wr32(ch + 16, recs[i].crc);
        wr32(ch + 20, recs[i].csize);
        wr32(ch + 24, recs[i].usize);
        wr16(ch + 28, (uint16_t)nlen);
        wr32(ch + 42, recs[i].lhoff);
        if (fwrite(ch, 1, 46, out) != 46 || fwrite(recs[i].rel, 1, nlen, out) != nlen) {
            goto fail;
        }
    }
    uint32_t cd_size = (uint32_t)ftello(out) - cd_start;

    uint8_t eocd[22];
    memset(eocd, 0, sizeof(eocd));
    wr32(eocd + 0, 0x06054B50U);
    wr16(eocd + 8, (uint16_t)written);
    wr16(eocd + 10, (uint16_t)written);
    wr32(eocd + 12, cd_size);
    wr32(eocd + 16, cd_start);
    if (fwrite(eocd, 1, 22, out) != 22) goto fail;

    fclose(out);
    for (size_t i = 0; i < written; i++) free(recs[i].rel);
    free(recs);
    return true;

fail:
    fclose(out);
    for (size_t i = 0; i < written; i++) free(recs[i].rel);
    free(recs);
    set_err(err_buf, err_buf_len, "Failed writing output ZIP");
    return false;
}
