import random
from core_test import ascon_permutation

def run_ascon_aead(key, nonce, ad, data, is_encrypt=True):
    # 1. Initialization (NIST SP 800-232 Little-Endian)
    iv = 0x00001000808c0001
    k0, k1 = int.from_bytes(key[:8], 'little'), int.from_bytes(key[8:], 'little')
    n0, n1 = int.from_bytes(nonce[:8], 'little'), int.from_bytes(nonce[8:], 'little')
    
    state = [iv, k0, k1, n0, n1]
    state = ascon_permutation(state, 1)
    state[3] ^= k0
    state[4] ^= k1

    # 2. Associated Data (1 full 16-byte block + spillover 0x01 pad block)
    state[0] ^= int.from_bytes(ad[:8], 'little')
    state[1] ^= int.from_bytes(ad[8:], 'little')
    state = ascon_permutation(state, 0)
    state[0] ^= 0x0000000000000001
    state = ascon_permutation(state, 0)
    state[4] ^= (1 << 63) # SP 800-232 domain separation (bit 63 of S4)

    # 3. Payload Processing (1 full 16-byte block + spillover 0x01 pad)
    d0, d1 = int.from_bytes(data[:8], 'little'), int.from_bytes(data[8:], 'little')
    if is_encrypt:
        res0, res1 = state[0] ^ d0, state[1] ^ d1
        state[0], state[1] = res0, res1 # Update state with Ciphertext
    else:
        res0, res1 = state[0] ^ d0, state[1] ^ d1
        state[0], state[1] = d0, d1 # Update state with Ciphertext
    state = ascon_permutation(state, 0)
    state[0] ^= 0x0000000000000001
    
    # 4. Finalization
    state[2] ^= k0
    state[3] ^= k1
    state = ascon_permutation(state, 1)
    tag0, tag1 = state[3] ^ k0, state[4] ^ k1
    
    return (res0.to_bytes(8, 'little') + res1.to_bytes(8, 'little')), \
           (tag0.to_bytes(8, 'little') + tag1.to_bytes(8, 'little'))

# Generate 10 mixed vectors
with open("verif/test_vectors/aead_vectors.txt", "w") as f:
    for i in range(10):
        mode = 1 if i < 5 else 0
        k, n, ad, din = [random.randbytes(16) for _ in range(4)]
        dout, tag = run_ascon_aead(k, n, ad, din, bool(mode))
        f.write(f"{mode} {k.hex()} {n.hex()} {ad.hex()} {din.hex()} {dout.hex()} {tag.hex()}\n")
