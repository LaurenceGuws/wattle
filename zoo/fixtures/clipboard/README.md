# Synthetic clipboard payload fixtures

The 3×2 RGB image uses six explicit pixels: red, green, blue,
(3,17,29), (245,180,90), white. PNG and JPEG encodings were generated
with Pillow 13.0.0 (JPEG quality90, subsampling0, no optimization or
progressive encoding) and independently decoded to confirm format
and dimensions. Original bytes are the transfer oracle, not decoded
pixels. No user clipboard content, external image or private file.


Fixed encoded byte identities (SHA-256):
- PNG, 85 B: `378de4621658d5fd8ce7f6cd7dc62b5887cc2a7694c38c00e0f5e8af97f7a1d2`
- JPEG, 734 B: `0015d1991bf2b70e9527d764d149ebd1dd7d245a36c0b1005420cf8233c1315b`
