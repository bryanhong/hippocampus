"""Rewrite Ollama's embeddinggemma GGUF with llama.cpp's labels: architecture
gemma3 -> gemma-embedding, dense.0/dense.1 -> dense_2/dense_3, plus the
dense_*_feat_* sizes llama.cpp checks. Tensor bytes are copied unchanged.

The app does this itself (GGUF.swift) and checks its output against the
sha256 this script produced from Ollama's blob, 288d67d1... (pinned in
ModelStore.swift). Kept as the reference: if the pinned model changes,
run it to get the new hash.

    uv run --with gguf==0.19.0 python3 relabel.py ollama-blob.gguf out.gguf
"""
import sys
from gguf import GGUFReader, GGUFWriter, GGUFValueType

src, dst = sys.argv[1], sys.argv[2]
OLD, NEW = "gemma3", "gemma-embedding"
r = GGUFReader(src)
w = GGUFWriter(dst, NEW)

for key, f in r.fields.items():
    if key.startswith("GGUF.") or key == "general.architecture":
        continue
    vtype = f.types[0]
    sub = f.types[-1] if vtype == GGUFValueType.ARRAY else None
    name = NEW + key[len(OLD):] if key.startswith(OLD + ".") else key
    w.add_key_value(name, f.contents(), vtype, sub_type=sub)

for k, v in (("dense_2_feat_in", 768), ("dense_2_feat_out", 3072),
             ("dense_3_feat_in", 3072), ("dense_3_feat_out", 768)):
    w.add_uint32(f"{NEW}.{k}", v)

RENAME = {"dense.0.weight": "dense_2.weight", "dense.1.weight": "dense_3.weight"}
for t in r.tensors:
    w.add_tensor_info(RENAME.get(t.name, t.name), t.data.shape, t.data.dtype, t.data.nbytes, t.tensor_type)

w.write_header_to_file()
w.write_kv_data_to_file()
w.write_ti_data_to_file()
for t in r.tensors:
    w.write_tensor_data(t.data)
w.close()
print("wrote", dst)
