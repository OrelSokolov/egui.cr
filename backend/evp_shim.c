/* evp_shim.c — deprecated-alias restore for the Crystal stdlib's
 * OpenSSL bindings (framework-level: every Android app .so links this).
 *
 * OpenSSL 3.x turned the deprecated EVP_MD_size / SSL_get_peer_
 * certificate into header macros on the new names — no separate
 * symbols are exported anymore, yet the stdlib still references the
 * old names when its compile-time version probe fails (the probe runs
 * host pkg-config/cc, which can be absent from the build
 * environment). Restore them on top of the new get_ variants so the
 * .so dlopens regardless of how the probe went.
 *
 * The references to the new symbols are WEAK: crystal's --link-flags
 * reach the macro_run subcompilations (e.g. active_record_cr codegen)
 * that link WITHOUT -lcrypto — a weak import leaves the symbol NULL
 * there instead of failing the link (those subcompiles never call it);
 * in the real app libcrypto is linked and the symbol binds.
 * The OpenSSL headers are not included on purpose: the old names are
 * macros there, and no types are needed (everything travels as void*).
 */
#undef EVP_MD_size

extern int EVP_MD_get_size(const void *md) __attribute__((weak_import));

int EVP_MD_size(const void *md) { return EVP_MD_get_size(md); }

#undef SSL_get_peer_certificate

extern void *SSL_get1_peer_certificate(const void *ssl)
    __attribute__((weak_import));

void *SSL_get_peer_certificate(const void *ssl)
{
    return SSL_get1_peer_certificate(ssl);
}
