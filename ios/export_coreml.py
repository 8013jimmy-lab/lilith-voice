# 把 Isla 的聲音模型轉成 iPhone 的 Core ML 格式（不用 ONNX Runtime）
# 用 Applio 的 Python 執行，工作目錄要在 /content/Applio：
#   cd /content/Applio && .venv/bin/python /content/lilith-voice/ios/export_coreml.py 輸出資料夾 模型.pth [模型.index]
# 產出：
#   ContentVec.mlpackage  聽懂說話內容（每種長度一個 function：s3、s4…）
#   IslaVoice.mlpackage   Isla 的音色（同樣分長度）
#   index.bin             加強像她的程度
#   config.json           取樣率、長度分段、音源參數
# 音高偵測和 NSF 音源（正弦波）改在 App 裡用 Swift 算，模型裡沒有亂數，轉換比較穩。
import os
import sys
import json
import shutil
import numpy as np
import torch

sys.path.insert(0, os.getcwd())

BUCKETS = [3, 4, 6, 8, 12, 16, 24]  # 秒（含前後各 1 秒的補邊）
SR16 = 16000
FPS = 100        # RVC 每秒 100 格
CENTROIDS = 2048


def strip_parametrizations(module):
    for _, sub in module.named_modules():
        if hasattr(sub, "weight_g") and hasattr(sub, "weight_v"):
            torch.nn.utils.remove_weight_norm(sub)
        if hasattr(sub, "parametrizations"):
            for pname in list(sub.parametrizations.keys()):
                torch.nn.utils.parametrize.remove_parametrizations(sub, pname, leave_parametrized=True)


def wavenet_forward(self, x, x_mask, g=None):
    """跟 Applio 的 WaveNet.forward 一樣，但不用 Core ML 不支援的 zero_() 和張量切片。"""
    h = int(self.hidden_channels)
    output = torch.zeros_like(x)
    g = self.cond_layer(g) if g is not None else None
    for i in range(self.n_layers):
        x_in = self.in_layers[i](x)
        if g is not None:
            x_in = x_in + g[:, i * 2 * h:(i + 1) * 2 * h, :]
        acts = torch.tanh(x_in[:, :h, :]) * torch.sigmoid(x_in[:, h:, :])
        res_skip = self.res_skip_layers[i](acts)
        if i < self.n_layers - 1:
            x = (x + res_skip[:, :h, :]) * x_mask
            output = output + res_skip[:, h:, :]
        else:
            output = output + res_skip
    return output * x_mask


# ---------- 音色模型 ----------

class SynthCore(torch.nn.Module):
    """RVC 合成器，但音高的正弦波音源（har）和隨機雜訊（noise）由外面給。"""

    def __init__(self, net_g):
        super().__init__()
        self.enc_p, self.flow, self.dec = net_g.enc_p, net_g.flow, net_g.dec
        with torch.no_grad():
            g = net_g.emb_g(torch.LongTensor([0])).unsqueeze(-1)
        self.register_buffer("g", g.detach().clone())

    def forward(self, phone, pitch, lengths, noise, har):
        m_p, logs_p, x_mask = self.enc_p(phone, pitch, lengths)
        z_p = (m_p + torch.exp(logs_p) * noise * 0.66666) * x_mask
        z = self.flow(z_p, x_mask, g=self.g, reverse=True)
        d = self.dec
        x = d.conv_pre(z * x_mask) + d.cond(self.g)
        for i, (ups, noise_conv) in enumerate(zip(d.ups, d.noise_convs)):
            x = torch.nn.functional.leaky_relu(x, d.lrelu_slope)
            x = ups(x)
            x = x + noise_conv(har)
            xs = None
            for j in range(i * d.num_kernels, (i + 1) * d.num_kernels):
                y = d.resblocks[j](x)
                xs = y if xs is None else xs + y
            x = xs / d.num_kernels
        x = torch.nn.functional.leaky_relu(x)
        return torch.tanh(d.conv_post(x))


def load_synth(pth):
    import types
    from rvc.lib.algorithm.onnx import Encoder
    from rvc.lib.algorithm.synthesizers import Synthesizer
    from rvc.lib.algorithm import modules

    modules.WaveNet.forward = wavenet_forward

    cpt = torch.load(pth, map_location="cpu", weights_only=True)
    cpt["config"][-3] = cpt["weight"]["emb_g.weight"].shape[0]
    version = cpt.get("version", "v2")
    vocoder = cpt.get("vocoder", "HiFi-GAN")
    f0 = int(cpt.get("f0", 1))
    if vocoder != "HiFi-GAN" or not f0:
        raise SystemExit(f"=== 這個模型用的是 {vocoder}（f0={f0}），手機版目前只支援 HiFi-GAN + 音高 ===")
    hidden = 768 if version == "v2" else 256
    net_g = Synthesizer(*cpt["config"], use_f0=True, text_enc_hidden_dim=hidden, vocoder=vocoder)
    net_g.enc_p.encoder = Encoder(net_g.enc_p.encoder.hidden_channels, 768, 2,
                                  net_g.enc_p.encoder.n_layers, 3, net_g.enc_p.encoder.drop.p)
    net_g.load_state_dict(cpt["weight"], strict=False)
    net_g.eval().float()
    net_g.remove_weight_norm()
    strip_parametrizations(net_g)
    del net_g.enc_q
    sg = net_g.dec.m_source.l_sin_gen
    lin = net_g.dec.m_source.l_linear
    info = dict(
        sr=int(cpt["config"][-1]), version=version, hidden=hidden,
        upp=int(net_g.dec.upp), inter=int(net_g.flow.channels if hasattr(net_g.flow, "channels") else cpt["config"][2]),
        sine_amp=float(sg.sine_amplitude), noise_std=float(sg.noise_stddev),
        har_w=float(lin.weight.reshape(-1)[0]), har_b=float(lin.bias.reshape(-1)[0]),
    )
    return SynthCore(net_g).eval(), info


# ---------- ContentVec ----------

class Feats(torch.nn.Module):
    def __init__(self, m):
        super().__init__()
        self.m = m

    def forward(self, audio):
        return self.m(audio)["last_hidden_state"]


def load_contentvec():
    from rvc.lib.utils import load_embedding, HubertModelWithFinalProj

    load_embedding("contentvec")
    path = os.path.join(os.getcwd(), "rvc", "models", "embedders", "contentvec")
    try:
        hub = HubertModelWithFinalProj.from_pretrained(path, attn_implementation="eager")
    except TypeError:
        hub = HubertModelWithFinalProj.from_pretrained(path)
    hub = hub.eval().float()
    strip_parametrizations(hub)
    return Feats(hub).eval()


# ---------- 音高（RMVPE）----------

MEL_HOP, MEL_FFT, N_MELS = 160, 1024, 128


def mel_frames(sec):
    """sec 秒的聲音 → RMVPE 要的 mel 格數（補到 32 的倍數）"""
    n = sec * SR16 // MEL_HOP + 1
    return (n + 31) // 32 * 32


class PitchCore(torch.nn.Module):
    def __init__(self, e2e):
        super().__init__()
        self.m = e2e

    def forward(self, mel):
        return self.m(mel)


def load_rmvpe():
    from rvc.lib.predictors.RMVPE import E2E

    path = os.path.join("rvc", "models", "predictors", "rmvpe.pt")
    if not os.path.exists(path):
        from rvc.lib.tools.http_download import download_http

        os.makedirs(os.path.dirname(path), exist_ok=True)
        download_http("https://huggingface.co/IAHispano/Applio/resolve/main/Resources/predictors/rmvpe.pt", path)
    m = E2E(4, 1, (2, 2))
    m.load_state_dict(torch.load(path, map_location="cpu", weights_only=True))
    return PitchCore(m.eval().float()).eval()


def mel_basis():
    from librosa.filters import mel

    return mel(sr=SR16, n_fft=MEL_FFT, n_mels=N_MELS, fmin=30, fmax=8000, htk=True).astype(np.float32)


def export_pitch(out, tmp):
    import coremltools as ct

    print("=== 轉換 RMVPE（聽音高）===", flush=True)
    pm = load_rmvpe()
    convert_buckets(pm, lambda s: (torch.randn(1, N_MELS, mel_frames(s)),),
                    lambda s: [ct.TensorType(name="mel", shape=(1, N_MELS, mel_frames(s)))],
                    "hidden", os.path.join(out, "Pitch.mlpackage"), tmp)
    mel_basis().tofile(os.path.join(out, "mel.bin"))


# ---------- 轉換 ----------

def convert_buckets(model, make_inputs, ct_inputs, out_name, out_path, tmp):
    import coremltools as ct

    desc = ct.utils.MultiFunctionDescriptor()
    for sec in BUCKETS:
        ex = make_inputs(sec)
        with torch.no_grad():
            traced = torch.jit.trace(model, ex, check_trace=False)
        ml = ct.convert(
            traced, inputs=ct_inputs(sec), outputs=[ct.TensorType(name=out_name)],
            convert_to="mlprogram", minimum_deployment_target=ct.target.iOS18,
            compute_precision=ct.precision.FLOAT16,
        )
        p = os.path.join(tmp, f"{os.path.basename(out_path)}_s{sec}.mlpackage")
        ml.save(p)
        desc.add_function(p, src_function_name="main", target_function_name=f"s{sec}")
        print(f"=== 　{sec} 秒版完成 ===", flush=True)
    desc.default_function_name = f"s{BUCKETS[0]}"
    ct.utils.save_multifunction(desc, out_path)


def patch_coremltools():
    """coremltools 9.0 + numpy 2：把長度 1 的陣列轉成 int 會出錯（only 0-dimensional arrays…），修一下。"""
    from coremltools.converters.mil.frontend.torch import ops

    orig = ops._cast

    def _cast(context, node, dtype, dtype_name):
        x = ops._get_inputs(context, node, expected=1)[0]
        if x.can_be_folded_to_const() and isinstance(x.val, np.ndarray) and x.val.size == 1:
            context.add(ops.mb.const(val=dtype(x.val.reshape(-1)[0]), name=node.name), node.name)
            return
        return orig(context, node, dtype, dtype_name)

    ops._cast = _cast


def main():
    import coremltools as ct

    patch_coremltools()
    only_pitch = "--only-pitch" in sys.argv
    args = [a for a in sys.argv[1:] if a != "--only-pitch"]
    out, pth = args[0], args[1]
    index = args[2] if len(args) > 2 else ""
    os.makedirs(out, exist_ok=True)
    tmp = os.path.join("/content", "coreml_tmp")
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    if only_pitch:
        export_pitch(out, tmp)
        cfg_path = os.path.join(out, "config.json")
        info = json.load(open(cfg_path))
        info["pitch"] = "rmvpe"
        json.dump(info, open(cfg_path, "w"), indent=2)
        shutil.rmtree(tmp, ignore_errors=True)
        print("=== 轉換完成 ===")
        return

    print("=== 1/3 轉換 Isla 的音色（每種長度各一次，約 5-10 分鐘）===", flush=True)
    synth, info = load_synth(pth)
    print("=== 模型資訊：", info, "===", flush=True)
    H, C, U = info["hidden"], info["inter"], info["upp"]

    def synth_inputs(sec):
        T = sec * FPS
        return (torch.randn(1, T, H), torch.randint(1, 255, (1, T)), torch.LongTensor([T - 7]),
                torch.randn(1, C, T), torch.randn(1, 1, T * U) * 0.1)

    def synth_ct(sec):
        T = sec * FPS
        return [ct.TensorType(name="phone", shape=(1, T, H)),
                ct.TensorType(name="pitch", shape=(1, T), dtype=np.int32),
                ct.TensorType(name="lengths", shape=(1,), dtype=np.int32),
                ct.TensorType(name="noise", shape=(1, C, T)),
                ct.TensorType(name="har", shape=(1, 1, T * U))]

    convert_buckets(synth, synth_inputs, synth_ct, "audio", os.path.join(out, "IslaVoice.mlpackage"), tmp)
    del synth

    print("=== 2/3 轉換 ContentVec（聽懂說話內容）===", flush=True)
    cv = load_contentvec()
    convert_buckets(cv, lambda s: (torch.randn(1, s * SR16) * 0.1,),
                    lambda s: [ct.TensorType(name="audio", shape=(1, s * SR16))],
                    "feats", os.path.join(out, "ContentVec.mlpackage"), tmp)
    del cv

    export_pitch(out, tmp)
    info["pitch"] = "rmvpe"

    print("=== 3/3 壓縮 index ===", flush=True)
    info["index_n"] = 0
    if index and os.path.exists(index):
        import faiss

        idx = faiss.read_index(index)
        big = idx.reconstruct_n(0, idx.ntotal).astype(np.float32)
        if len(big) > CENTROIDS:
            km = faiss.Kmeans(big.shape[1], CENTROIDS, niter=25, seed=1, verbose=False)
            km.train(big)
            big = km.centroids.astype(np.float32)
        big.astype(np.float16).tofile(os.path.join(out, "index.bin"))
        info["index_n"], info["index_dim"] = int(len(big)), int(big.shape[1])

    info["buckets"] = BUCKETS
    with open(os.path.join(out, "config.json"), "w") as f:
        json.dump(info, f, indent=2)
    shutil.rmtree(tmp, ignore_errors=True)
    for n in sorted(os.listdir(out)):
        p = os.path.join(out, n)
        size = sum(os.path.getsize(os.path.join(r, x)) for r, _, fs in os.walk(p) for x in fs) if os.path.isdir(p) else os.path.getsize(p)
        print(f"=== {n}: {size / 1e6:.1f} MB ===")
    print("=== 轉換完成 ===")


if __name__ == "__main__":
    main()
