#ifndef MYSOUND_RT_ATOMICS_H
#define MYSOUND_RT_ATOMICS_H

#include <stdint.h>

/// Lock-free relaxed atomic load for a 32-bit unsigned integer.
/// Used by TapControl to share volume gain bits between @MainActor and the CoreAudio real-time thread
/// without locks, heap allocations, or undefined non-atomic concurrent accesses.
static inline uint32_t mysound_atomic_load_u32(const uint32_t *ptr) {
    return __atomic_load_n(ptr, __ATOMIC_RELAXED);
}

/// Lock-free relaxed atomic store for a 32-bit unsigned integer.
static inline void mysound_atomic_store_u32(uint32_t *ptr, uint32_t value) {
    __atomic_store_n(ptr, value, __ATOMIC_RELAXED);
}

/// Lock-free relaxed atomic load for a 64-bit unsigned integer.
/// Used by TapControl to publish mach_absolute_time() activity timestamps from the real-time thread.
static inline uint64_t mysound_atomic_load_u64(const uint64_t *ptr) {
    return __atomic_load_n(ptr, __ATOMIC_RELAXED);
}

/// Lock-free relaxed atomic store for a 64-bit unsigned integer.
static inline void mysound_atomic_store_u64(uint64_t *ptr, uint64_t value) {
    __atomic_store_n(ptr, value, __ATOMIC_RELAXED);
}

#endif /* MYSOUND_RT_ATOMICS_H */
