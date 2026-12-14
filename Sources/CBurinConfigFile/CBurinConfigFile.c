#include "CBurinConfigFile.h"

#include <stdio.h>
#include <stdlib.h>

#ifdef _WIN32

#include <windows.h>

struct burin_config_file_lock {
    HANDLE handle;
    OVERLAPPED overlapped;
};

static wchar_t *burin_utf8_to_wide(const char *value, uint32_t *error_code) {
    int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value, -1, NULL, 0);
    if (length <= 0) {
        *error_code = GetLastError();
        return NULL;
    }
    wchar_t *wide = (wchar_t *)calloc((size_t)length, sizeof(wchar_t));
    if (wide == NULL) {
        *error_code = ERROR_NOT_ENOUGH_MEMORY;
        return NULL;
    }
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value, -1, wide, length) <= 0) {
        *error_code = GetLastError();
        free(wide);
        return NULL;
    }
    return wide;
}

burin_config_file_lock *burin_config_file_lock_acquire(
    const char *lock_path_utf8,
    uint32_t *error_code
) {
    *error_code = 0;
    wchar_t *lock_path = burin_utf8_to_wide(lock_path_utf8, error_code);
    if (lock_path == NULL) {
        return NULL;
    }
    HANDLE handle = CreateFileW(
        lock_path,
        GENERIC_READ | GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_ALWAYS,
        FILE_ATTRIBUTE_NORMAL,
        NULL
    );
    free(lock_path);
    if (handle == INVALID_HANDLE_VALUE) {
        *error_code = GetLastError();
        return NULL;
    }
    burin_config_file_lock *lock = (burin_config_file_lock *)calloc(1, sizeof(*lock));
    if (lock == NULL) {
        *error_code = ERROR_NOT_ENOUGH_MEMORY;
        CloseHandle(handle);
        return NULL;
    }
    lock->handle = handle;
    if (!LockFileEx(
            handle,
            LOCKFILE_EXCLUSIVE_LOCK,
            0,
            MAXDWORD,
            MAXDWORD,
            &lock->overlapped
        )) {
        *error_code = GetLastError();
        CloseHandle(handle);
        free(lock);
        return NULL;
    }
    return lock;
}

void burin_config_file_lock_release(burin_config_file_lock *lock) {
    if (lock == NULL) {
        return;
    }
    UnlockFileEx(lock->handle, 0, MAXDWORD, MAXDWORD, &lock->overlapped);
    CloseHandle(lock->handle);
    free(lock);
}

uint32_t burin_config_file_atomic_replace(
    const char *source_path_utf8,
    const char *destination_path_utf8
) {
    uint32_t error_code = 0;
    wchar_t *source = burin_utf8_to_wide(source_path_utf8, &error_code);
    if (source == NULL) {
        return error_code;
    }
    wchar_t *destination = burin_utf8_to_wide(destination_path_utf8, &error_code);
    if (destination == NULL) {
        free(source);
        return error_code;
    }
    DWORD destination_attributes = GetFileAttributesW(destination);
    DWORD destination_error = destination_attributes == INVALID_FILE_ATTRIBUTES
        ? GetLastError()
        : 0;
    BOOL replaced;
    if (destination_attributes != INVALID_FILE_ATTRIBUTES) {
        replaced = ReplaceFileW(
            destination,
            source,
            NULL,
            REPLACEFILE_WRITE_THROUGH,
            NULL,
            NULL
        );
    } else if (
        destination_error == ERROR_FILE_NOT_FOUND ||
        destination_error == ERROR_PATH_NOT_FOUND
    ) {
        replaced = MoveFileExW(source, destination, MOVEFILE_WRITE_THROUGH);
    } else {
        error_code = destination_error;
        free(source);
        free(destination);
        return error_code;
    }
    free(source);
    free(destination);
    return replaced ? 0 : GetLastError();
}

#else

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

struct burin_config_file_lock {
    int descriptor;
};

burin_config_file_lock *burin_config_file_lock_acquire(
    const char *lock_path_utf8,
    uint32_t *error_code
) {
    *error_code = 0;
    int descriptor = open(lock_path_utf8, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR);
    if (descriptor < 0) {
        *error_code = (uint32_t)errno;
        return NULL;
    }
    while (flock(descriptor, LOCK_EX) != 0) {
        if (errno != EINTR) {
            *error_code = (uint32_t)errno;
            close(descriptor);
            return NULL;
        }
    }
    burin_config_file_lock *lock = (burin_config_file_lock *)malloc(sizeof(*lock));
    if (lock == NULL) {
        *error_code = (uint32_t)ENOMEM;
        flock(descriptor, LOCK_UN);
        close(descriptor);
        return NULL;
    }
    lock->descriptor = descriptor;
    return lock;
}

void burin_config_file_lock_release(burin_config_file_lock *lock) {
    if (lock == NULL) {
        return;
    }
    flock(lock->descriptor, LOCK_UN);
    close(lock->descriptor);
    free(lock);
}

static uint32_t burin_sync_parent_directory(const char *destination_path) {
    char *parent = strdup(destination_path);
    if (parent == NULL) {
        return (uint32_t)ENOMEM;
    }
    char *separator = strrchr(parent, '/');
    if (separator == NULL) {
        strcpy(parent, ".");
    } else if (separator == parent) {
        separator[1] = '\0';
    } else {
        *separator = '\0';
    }
#ifdef O_DIRECTORY
    int descriptor = open(parent, O_RDONLY | O_DIRECTORY);
#else
    int descriptor = open(parent, O_RDONLY);
#endif
    free(parent);
    if (descriptor < 0) {
        return (uint32_t)errno;
    }
    int result = fsync(descriptor);
    uint32_t error_code = result == 0 ? 0 : (uint32_t)errno;
    close(descriptor);
    return error_code;
}

uint32_t burin_config_file_atomic_replace(
    const char *source_path_utf8,
    const char *destination_path_utf8
) {
    if (rename(source_path_utf8, destination_path_utf8) != 0) {
        return (uint32_t)errno;
    }
    return burin_sync_parent_directory(destination_path_utf8);
}

#endif
