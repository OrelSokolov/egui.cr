/* Out-of-line __sync builtins for the 32-bit Android port.
 *
 * The Crystal compiler emits generic-arm code (no +v7 features), so LLVM
 * uses its "older architecture" libcall strategy for atomics and leaves
 * __sync_* calls undefined. On executables the NDK links
 * libclang_rt.builtins-arm-android.a automatically, but (a) a shared
 * library's undefined refs survive to dlopen and (b) NDK r25's archive
 * only ships the __sync_fetch_and_* flavors — val_compare_and_swap and
 * lock_test_and_set are missing entirely.
 *
 * Reimplemented on the __atomic builtins, which clang inlines to
 * ldrex/strex on armv7. dlopen on bionic found nothing else to resolve
 * them (the MiTV crash: "cannot locate symbol
 * __sync_val_compare_and_swap_4").
 *
 * The four names are compiler-reserved builtins clang refuses to
 * redeclare, so each lands via an assembler alias of a static helper.
 */
#if defined(__arm__) && defined(__ANDROID__)

/* `used`: the .set aliases below reference these from raw asm, which
 * LLVM's global DCE does not see — without the attribute the helpers
 * vanish and the aliases dangle (U sync_cas_* in the object). */
static __attribute__((used)) unsigned char sync_cas_1(volatile void *p,
                                unsigned char expected,
                                unsigned char desired) {
    unsigned char old = expected;
    __atomic_compare_exchange_n((volatile unsigned char *)p, &old, desired,
                                0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    return old;
}

static __attribute__((used)) unsigned int sync_cas_4(volatile void *p,
                               unsigned int expected,
                               unsigned int desired) {
    unsigned int old = expected;
    __atomic_compare_exchange_n((volatile unsigned int *)p, &old, desired,
                                0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    return old;
}

static __attribute__((used)) unsigned char sync_tas_1(volatile void *p, unsigned char value) {
    return __atomic_exchange_n((volatile unsigned char *)p, value,
                               __ATOMIC_ACQUIRE);
}

static __attribute__((used)) unsigned int sync_tas_4(volatile void *p, unsigned int value) {
    return __atomic_exchange_n((volatile unsigned int *)p, value,
                               __ATOMIC_ACQUIRE);
}

__asm__(".globl __sync_val_compare_and_swap_1\n"
        ".type __sync_val_compare_and_swap_1, %function\n"
        ".set __sync_val_compare_and_swap_1, sync_cas_1\n"
        ".globl __sync_val_compare_and_swap_4\n"
        ".type __sync_val_compare_and_swap_4, %function\n"
        ".set __sync_val_compare_and_swap_4, sync_cas_4\n"
        ".globl __sync_lock_test_and_set_1\n"
        ".type __sync_lock_test_and_set_1, %function\n"
        ".set __sync_lock_test_and_set_1, sync_tas_1\n"
        ".globl __sync_lock_test_and_set_4\n"
        ".type __sync_lock_test_and_set_4, %function\n"
        ".set __sync_lock_test_and_set_4, sync_tas_4\n");

#endif /* __arm__ && __ANDROID__ */
