#ifndef C_BURIN_CONFIG_FILE_H
#define C_BURIN_CONFIG_FILE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct burin_config_file_lock burin_config_file_lock;

burin_config_file_lock *burin_config_file_lock_acquire(
    const char *lock_path_utf8,
    uint32_t *error_code
);

void burin_config_file_lock_release(burin_config_file_lock *lock);

uint32_t burin_config_file_atomic_replace(
    const char *source_path_utf8,
    const char *destination_path_utf8
);

/// Gives `new_file` the permissions, attributes and access list of `old_file`.
/// Returns 0 or an errno value. Does nothing on Windows.
uint32_t burin_copy_file_metadata(int old_file, int new_file);

/// Takes the access list off a file that is about to be removed.
void burin_clear_file_access_list(int file);

/// Moves a name from one open folder to another. Returns 0 or an errno value,
/// EEXIST when the new name is taken. Not available on Windows.
uint32_t burin_rename_without_replacing(
    int old_folder,
    const char *old_name,
    int new_folder,
    const char *new_name
);

#ifdef __cplusplus
}
#endif

#endif
