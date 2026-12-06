# NIST SP 800-232 Official Known Answer Test (KAT) Vectors

This directory contains the official Known Answer Test (KAT) vectors for the **NIST SP 800-232** Ascon lightweight cryptography standard, used to verify `lascon_top` across all supported operating modes.

## Source

All vector files were sourced from the official Ascon reference repository:
- Repository: [`ascon/ascon-c`](https://github.com/ascon/ascon-c) (`main` branch, NIST SP 800-232 compliant)

## Vector Files

| File | Mode | Vectors | Description |
| :--- | :--- | :---: | :--- |
| `LWC_AEAD_KAT_128_128.txt` | Ascon-AEAD128 | 1,089 | All combinations of PT length `0..32` bytes × AD length `0..32` bytes (used for both Encryption and Decryption) |
| `LWC_HASH_KAT_128_256.txt` | Ascon-Hash256 | 1,025 | Message lengths `0..1024` bytes, 256-bit (32-byte) digest |
| `LWC_XOF_KAT_128_512.txt` | Ascon-XOF128 | 1,025 | Message lengths `0..1024` bytes, 512-bit (64-byte) output |
| `LWC_CXOF_KAT_128_512.txt` | Ascon-CXOF128 | 1,089 | All combinations of Msg length `0..32` bytes × Customization String `Z` length `0..32` bytes, 512-bit (64-byte) output |

## Usage

These files are committed to the repository (via the exception in `.gitignore`) and read directly at simulation time by the SystemVerilog KAT testbench (`tb/lascon_nist_kat_tb.sv`) for both local verification and CI regression testing.
