# 把 Isla 的 RVC 模型轉成 iPhone 能跑的 ONNX 檔
# 用 Applio 的 Python 執行，工作目錄要在 /content/Applio：
#   cd /content/Applio && .venv/bin/python /content/lilith-voice/ios/export_onnx.py 輸出資料夾 模型.pth [模型.index]
# 產出：lilith.onnx（音色）、contentvec.onnx（聽內容）、swift.onnx（聽音高）、index.bin（加強像她的程度）、config.json
import os
import sys
import json
import shutil
import numpy as np
import torch

sys.path.insert(0, os.getcwd())
OUT, PTH = sys.argv[1], sys.argv[2]
INDEX = sys.argv[3] if len(sys.argv) > 3 else ""
CENTROIDS = 2048  # index 壓縮成幾個代表點（手機上查得快）
os.makedirs(OUT, exist_ok=True)
info = {}

print("=== 1/4 轉換 Isla 的音色模型 ===", flush=True)
from rvc.lib.tools.onnx_export import onnx_exporter

print(onnx_exporter(PTH, os.path.join(OUT, "lilith.onnx"), is_half=False, device="cpu"))
cpt = torch.load(PTH, map_location="cpu", weights_only=True)
info.update(sr=int(cpt["config"][-1]), f0=int(cpt.get("f0", 1)), version=cpt.get("version", "v2"),
            embedder=cpt.get("embedder_model", "contentvec"))
print("=== 模型資訊：", info, "===", flush=True)
del cpt

print("=== 2/4 轉換 ContentVec（聽懂說話內容）===", flush=True)
from rvc.lib.utils import load_embedding, HubertModelWithFinalProj

load_embedding("contentvec")  # 確保已下載
path = os.path.join(os.getcwd(), "rvc", "models", "embedders", "contentvec")
try:
    hub = HubertModelWithFinalProj.from_pretrained(path, attn_implementation="eager")
except TypeError:
    hub = HubertModelWithFinalProj.from_pretrained(path)
hub = hub.eval().float()


class Feats(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, audio):
        return self.m(audio)["last_hidden_state"]


with torch.no_grad():
    torch.onnx.export(
        Feats(hub), (torch.randn(1, 16000 * 3),), os.path.join(OUT, "contentvec.onnx"),
        input_names=["audio"], output_names=["feats"],
        dynamic_axes={"audio": {1: "N"}, "feats": {1: "T"}},
        opset_version=17, do_constant_folding=True, dynamo=False,
    )
del hub

print("=== 3/4 準備 SWIFT 音高偵測 ===", flush=True)
from rvc.lib.predictors.Swift import SwiftPredictor

shutil.copy(SwiftPredictor().model_path, os.path.join(OUT, "swift.onnx"))

print("=== 4/4 壓縮 index ===", flush=True)
info["index_n"] = 0
if INDEX and os.path.exists(INDEX):
    import faiss

    idx = faiss.read_index(INDEX)
    big = idx.reconstruct_n(0, idx.ntotal).astype(np.float32)
    print(f"=== index 原本有 {len(big)} 筆 ===", flush=True)
    if len(big) > CENTROIDS:
        km = faiss.Kmeans(big.shape[1], CENTROIDS, niter=25, seed=1, verbose=False)
        km.train(big)
        big = km.centroids.astype(np.float32)
    big.astype(np.float16).tofile(os.path.join(OUT, "index.bin"))
    info["index_n"] = int(len(big))
    info["index_dim"] = int(big.shape[1])

with open(os.path.join(OUT, "config.json"), "w") as f:
    json.dump(info, f, indent=2)
for n in sorted(os.listdir(OUT)):
    print(f"=== {n}: {os.path.getsize(os.path.join(OUT, n)) / 1e6:.1f} MB ===")
print("=== 轉換完成 ===")
