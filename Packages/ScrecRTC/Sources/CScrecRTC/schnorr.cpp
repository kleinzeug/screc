#define __STDC_WANT_LIB_EXT1__ 1  // memset_s
#include "shim.h"

#include "secp256k1.h"
#include "secp256k1_extrakeys.h"
#include "secp256k1_schnorrsig.h"

#include <cstdlib>
#include <cstring>

namespace {

/// Created once and only read afterwards, which libsecp256k1 allows from any thread.
const secp256k1_context *context() {
    static const secp256k1_context *shared = [] {
        auto *created = secp256k1_context_create(SECP256K1_CONTEXT_NONE);
        uint8_t seed[32];
        arc4random_buf(seed, sizeof seed);
        // Blinds signing against side channels; signatures do not depend on it.
        if (!secp256k1_context_randomize(created, seed)) std::abort();
        return created;
    }();
    return shared;
}

/// A key pair that does not stay behind on the stack.
struct KeyPair {
    secp256k1_keypair value{};
    ~KeyPair() { memset_s(&value, sizeof value, 0, sizeof value); }
};

}  // namespace

bool srtc_schnorr_public_key(const uint8_t *secret_key, uint8_t *public_key) {
    KeyPair pair;
    secp256k1_xonly_pubkey key;
    return secp256k1_keypair_create(context(), &pair.value, secret_key) &&
           secp256k1_keypair_xonly_pub(context(), &key, nullptr, &pair.value) &&
           secp256k1_xonly_pubkey_serialize(context(), public_key, &key);
}

bool srtc_schnorr_sign(const uint8_t *secret_key, const uint8_t *message,
                       const uint8_t *auxiliary, uint8_t *signature) {
    KeyPair pair;
    return secp256k1_keypair_create(context(), &pair.value, secret_key) &&
           secp256k1_schnorrsig_sign32(context(), signature, message, &pair.value, auxiliary);
}

bool srtc_schnorr_verify(const uint8_t *public_key, const uint8_t *message,
                         size_t message_length, const uint8_t *signature) {
    secp256k1_xonly_pubkey key;
    return secp256k1_xonly_pubkey_parse(context(), &key, public_key) &&
           secp256k1_schnorrsig_verify(context(), signature, message, message_length, &key);
}
