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

#ifdef __cplusplus
}
#endif

#endif
