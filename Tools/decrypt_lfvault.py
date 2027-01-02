#!/usr/bin/env python3
"""
Descifrador oficial de archivos .lfvault de LimpiaFotos (AES-256-GCM + PBKDF2-HMAC-SHA256).
Úsalo en Windows/Mac/Linux si algún día quieres descifrar tus archivos desde una PC.

Requisitos:
    pip install cryptography

Uso:
    python decrypt_lfvault.py Boveda_20270102_A1B2C3.lfvault [carpeta_salida]
"""

import getpass
import hashlib
import json
import os
import struct
import sys
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

MAGIC = b"LFVAULT1"


def decrypt_lfvault(input_path: str, password: str, output_dir: str = ".") -> str:
    with open(input_path, "rb") as f:
        header = f.read(56)
        if len(header) != 56 or header[:8] != MAGIC:
            raise ValueError("Archivo .lfvault inválido (encabezado incorrecto).")

        salt = header[8:40]
        iterations = struct.unpack(">I", header[40:44])[0]
        nonce_prefix = header[48:56]

        key = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, iterations, dklen=32)
        aesgcm = AESGCM(key)

        # Chunk 0: Metadata JSON
        meta_len = struct.unpack(">I", f.read(4))[0]
        meta_frame = f.read(meta_len)
        meta_nonce = nonce_prefix + struct.pack(">I", 0)
        meta_aad = MAGIC + struct.pack(">I", 0)
        meta_plain = aesgcm.decrypt(meta_nonce, meta_frame, meta_aad)
        meta = json.loads(meta_plain.decode("utf-8"))

        orig_name = os.path.basename(meta.get("originalFilename", "archivo_descifrado.bin"))
        os.makedirs(output_dir, exist_ok=True)
        out_path = os.path.join(output_dir, orig_name)

        chunk_index = 1
        with open(out_path, "wb") as out:
            while True:
                len_bytes = f.read(4)
                if len(len_bytes) != 4:
                    raise ValueError("Archivo truncado antes de terminar.")
                frame_len = struct.unpack(">I", len_bytes)[0]
                if frame_len == 0:
                    break
                frame = f.read(frame_len)
                if len(frame) != frame_len:
                    raise ValueError("Bloque cifrado incompleto.")
                nonce = nonce_prefix + struct.pack(">I", chunk_index)
                aad = MAGIC + struct.pack(">I", chunk_index)
                out.write(aesgcm.decrypt(nonce, frame, aad))
                chunk_index += 1

    return out_path


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Uso: python decrypt_lfvault.py <archivo.lfvault> [carpeta_salida]")
        sys.exit(1)
    src = sys.argv[1]
    out_dir = sys.argv[2] if len(sys.argv) > 2 else "."
    pwd = getpass.getpass("Contraseña de la Bóveda LimpiaFotos: ")
    result = decrypt_lfvault(src, pwd, out_dir)
    print(f"Descifrado correctamente en: {result}")
