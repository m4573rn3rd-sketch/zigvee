#!/bin/bash
# Music models for Zigvee (song model, GGUF). Re-run to resume.
mkdir -p ~/zigvee/music-models && cd ~/zigvee/music-models || exit 1
B=https://huggingface.co/Serveurperso/ACE-Step-1.5-GGUF/resolve/main
while read -r sum f; do
  ( [ -f "$f" ] || { curl -sSL --fail --retry 5 -C - -o "$f.part" "$B/$f" && echo "$sum  $f.part" | sha256sum -c - && mv "$f.part" "$f"; } ) &
done <<LIST
972f23255e46adfe744a0eb9a0039f3c63988f65753b0968d776e8b27168c321 Qwen3-Embedding-0.6B-Q8_0.gguf
726f99a82f050b32ebc5c5e36acaa9d7acd06bfe5e579a62b00e0d0d6d0b7ec6 acestep-5Hz-lm-1.7B-Q8_0.gguf
288f708a61cfc241013a98a62f98ba331f83fe34d0d3559acdd9b0f6a2f7cd6b acestep-v15-turbo-Q8_0.gguf
0599862ac5d15cd308e1d2e368373aea6c02e25ebd1737ad4a4562a0901b0ef8 vae-BF16.gguf
LIST
wait; echo ALL-DONE; ls -l
