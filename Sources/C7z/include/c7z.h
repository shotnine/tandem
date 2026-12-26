// A small C interface to 7-Zip's engine, for Swift. Implemented in bridge.cpp.
#ifndef C7Z_H
#define C7Z_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct c7z_archive c7z_archive;

typedef enum {   // results of whole calls
  C7Z_OK = 0, C7Z_NOT_ARCHIVE, C7Z_NEEDS_PASSWORD, C7Z_WRONG_PASSWORD, C7Z_CANCELLED, C7Z_MEMORY, C7Z_DISK_FULL, C7Z_UNSUPPORTED, C7Z_PART_MISSING, C7Z_FAILED
} c7z_result_code;
typedef enum {   // results of single items
  C7Z_ITEM_OK = 0, C7Z_ITEM_METHOD, C7Z_ITEM_DAMAGED, C7Z_ITEM_INCOMPLETE, C7Z_ITEM_PASSWORD
} c7z_item_result;

typedef struct {
  const char *path;        // valid until the next call for this archive; "" when the format has no names
  const char *hard_link;   // path of the item that holds the data, or ""
  int is_dir, is_encrypted, is_symlink, is_hidden;   // hidden: alternate streams and deleted entries
  int64_t size;            // -1 when the archive doesn't say
  int64_t packed;
  double modified;         // seconds since 1970, 0 when unknown
} c7z_item;

typedef struct {
  void *context;
  int (*begin)(void *context, uint32_t index);                       // 0: go on, 1: skip this one, -1: stop
  int (*write)(void *context, const void *data, uint32_t size);      // 0: go on
  void (*end)(void *context, uint32_t index, int result);
  int (*tick)(void *context, uint64_t done);                         // 0: go on. Thousandths when writing. May come from another thread.
} c7z_callbacks;

typedef struct {
  int64_t from;            // index in the archive that is changed, or -1 for a new item
  const char *path;        // new path; NULL keeps the old one
  const char *file;        // where a new item's data is; NULL for folders
  int is_dir;
  int64_t size;
  double modified;
  uint32_t mode;
} c7z_new_item;

/// How much memory unpacking may use.
void c7z_set_memory_limit(uint64_t bytes);

/// Number of formats, for checking that all of them got linked.
int c7z_format_count(void);

/// `name` decides which formats are tried first; the content has the last word.
int c7z_open(const char *file, const char *name, const char *password, const c7z_callbacks *callbacks, c7z_archive **out);
void c7z_close(c7z_archive *a);
const char *c7z_format(c7z_archive *a);        // of the innermost layer, such as "7z" or "Rar5"
int c7z_can_update(c7z_archive *a);
int c7z_has_encrypted_names(c7z_archive *a);
uint32_t c7z_count(c7z_archive *a);
int c7z_get(c7z_archive *a, uint32_t index, c7z_item *out);
/// Unpacks items in one pass. Indices must be sorted.
int c7z_extract(c7z_archive *a, const uint32_t *indices, uint32_t count, const char *password, const c7z_callbacks *callbacks);

/// Writes an archive. `base` supplies the items that stay (their data is copied, not packed again, where the format allows).
int c7z_write(const char *file, const char *format, c7z_archive *base, const c7z_new_item *items, uint32_t count,
              const char *password, int hide_names, int level, uint64_t dictionary, const c7z_callbacks *callbacks);

#ifdef __cplusplus
}
#endif
#endif
