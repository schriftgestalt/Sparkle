//
//  lock.h
//  Sparkle
//
//  os_unfair_lock for the GNUstep targets, as a pthread mutex.
//

#ifndef SPU_GNUSTEP_OS_LOCK_H
#define SPU_GNUSTEP_OS_LOCK_H

#include <pthread.h>

typedef struct {
    pthread_mutex_t mutex;
} os_unfair_lock;

#define OS_UNFAIR_LOCK_INIT ((os_unfair_lock){PTHREAD_MUTEX_INITIALIZER})

static inline void os_unfair_lock_lock(os_unfair_lock *lock) {
    pthread_mutex_lock(&lock->mutex);
}

static inline void os_unfair_lock_unlock(os_unfair_lock *lock) {
    pthread_mutex_unlock(&lock->mutex);
}

#endif
