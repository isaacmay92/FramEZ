"""Converts AdcSR, a one-step diffusion upscaler, to Core ML (run by the build).

It is kept at full precision, because Stable Diffusion 2.1 overflows at half precision, and split
into six pieces that the app loads one at a time so it fits in the phone's memory.
AdcSR: https://github.com/Guaishou74851/AdcSR (Apache 2.0 code; weights derived from
Stable Diffusion 2.1, CreativeML Open RAIL++-M).
"""
import gc
import hashlib
import os
import pickle
import types
import sys
import urllib.request

import coremltools as ct
import numpy as np
import torch
from torch import nn

CODE = "https://raw.githubusercontent.com/Guaishou74851/AdcSR/d0b2871e3de9f877e4aebb9bfaf23227b22ac25d/"
WEIGHTS = "https://huggingface.co/Guaishou74851/AdcSR/resolve/4c6033e140e891da6c16fe3cdaa432836e53e4d3/weight/"
FILES = {
    "model.py": (CODE + "model.py", "fb43aadfc2efbafee203985f42ba479cafebf07f07ff6b706bfb23ae980a0aff"),
    "forward.py": (CODE + "forward.py", "b030165346c887b3b3a55aba068a899a146ea278d23da57b0d9529d79f2b3230"),
    "net.pkl": (WEIGHTS + "net_params_200.pkl",
                "87fc2d3b2a007ebd568065f77b1a90fe6c10570408a38b7d72b28e6a16946111"),
    "decoder.ckpt": (WEIGHTS + "pretrained/halfDecoder.ckpt",
                     "60c8763a8f7e79a9956cb6e0c5dd813deb5f54ef43b3665fce880acc718e5032"),
}
TILE = 128
WORK = "adcsr-download"


def fetch(name):
    url, checksum = FILES[name]
    path = os.path.join(WORK, name)
    urllib.request.urlretrieve(url, path)
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    if digest.hexdigest() != checksum:
        sys.exit(f"{url}: expected checksum {checksum}, got {digest.hexdigest()}")
    return path


class Ignored(dict):
    """Stands in for training-library objects saved next to the weights."""

    def __init__(self, *args, **kwargs):
        super().__init__()

    def __setstate__(self, state):
        pass


class WeightsUnpickler(pickle.Unpickler):
    def find_class(self, module, name):
        try:
            return super().find_class(module, name)
        except (ImportError, AttributeError):
            return Ignored


def load_checkpoint(path):
    """Reads a checkpoint without needing the libraries it was trained with."""
    reader = types.SimpleNamespace(Unpickler=WeightsUnpickler, load=pickle.load, __name__="pickle")
    return torch.load(path, map_location="cpu", weights_only=False, pickle_module=reader)


class PlainAttention:
    """The same attention as diffusers', written with operations Core ML converts exactly."""

    def __call__(self, attn, hidden_states, encoder_hidden_states=None, attention_mask=None, temb=None, **_):
        residual = hidden_states
        image = hidden_states.ndim == 4
        if image:
            batch, channels, height, width = (int(n) for n in hidden_states.shape)
            hidden_states = hidden_states.reshape(batch, channels, height * width).transpose(1, 2)
        batch, length = int(hidden_states.shape[0]), int(hidden_states.shape[1])
        if attn.group_norm is not None:
            hidden_states = attn.group_norm(hidden_states.transpose(1, 2)).transpose(1, 2)

        query, key, value = attn.to_q(hidden_states), attn.to_k(hidden_states), attn.to_v(hidden_states)
        heads = attn.heads
        size = int(query.shape[-1]) // heads
        query = query.reshape(batch, length, heads, size).transpose(1, 2)
        key = key.reshape(batch, length, heads, size).transpose(1, 2)
        value = value.reshape(batch, length, heads, size).transpose(1, 2)
        weights = torch.softmax((query @ key.transpose(-1, -2)) * (size ** -0.5), dim=-1)
        hidden_states = (weights @ value).transpose(1, 2).reshape(batch, length, heads * size)
        hidden_states = attn.to_out[1](attn.to_out[0](hidden_states))

        if image:
            hidden_states = hidden_states.transpose(1, 2).reshape(batch, channels, height, width)
        if attn.residual_connection:
            hidden_states = hidden_states + residual
        return hidden_states / attn.rescale_output_factor


def build_reference():
    """The model exactly as the authors' test.py assembles it."""
    from diffusers import UNet2DConditionModel
    from diffusers.models.autoencoders.vae import Decoder

    for name in ("model.py", "forward.py"):
        fetch(name)
    sys.path.insert(0, os.path.abspath(WORK))
    from model import Net

    # Stable Diffusion 2.1-base's shape. Every weight comes from AdcSR's own file.
    unet = UNet2DConditionModel(
        sample_size=64, cross_attention_dim=1024, attention_head_dim=[5, 10, 20, 20],
        use_linear_projection=True, block_out_channels=[320, 640, 1280, 1280])

    def decoder():
        return Decoder(
            in_channels=4, out_channels=3, up_block_types=["UpDecoderBlock2D"] * 4,
            block_out_channels=[64, 128, 256, 256], layers_per_block=2, norm_num_groups=32,
            act_fn="silu", norm_type="group", mid_block_add_attention=True)

    tail = decoder()
    checkpoint = load_checkpoint(fetch("decoder.ckpt"))["state_dict"]
    tail.load_state_dict(
        {k.replace("decoder.", ""): v for k, v in checkpoint.items() if "decoder" in k}, strict=True)

    net = Net(unet, decoder())
    state = load_checkpoint(fetch("net.pkl"))
    net.load_state_dict({k.removeprefix("module."): v for k, v in state.items()}, strict=True)
    del state, checkpoint
    gc.collect()
    return net.eval(), unet, tail.eval()


# The six pieces. Each takes what earlier pieces produced.
class Down1(nn.Module):
    def __init__(self, unet):
        super().__init__()
        self.conv_in, self.a, self.b = unet.conv_in, unet.down_blocks[0], unet.down_blocks[1]

    def forward(self, lr):
        x = self.conv_in(nn.functional.pixel_unshuffle(lr, 2))
        out = [x]
        for block in (self.a, self.b):
            for i in range(2):
                x = block.attentions[i](block.resnets[i](x))
                out.append(x)
            x = block.downsamplers[0](x)
            out.append(x)
        return tuple(out)


class Down2(nn.Module):
    def __init__(self, unet):
        super().__init__()
        self.a, self.b = unet.down_blocks[2], unet.down_blocks[3]

    def forward(self, s6):
        x, out = s6, []
        for i in range(2):
            x = self.a.attentions[i](self.a.resnets[i](x))
            out.append(x)
        x = self.a.downsamplers[0](x)
        out.append(x)
        for i in range(2):
            x = self.b.resnets[i](x)
            out.append(x)
        return tuple(out)


class Middle(nn.Module):
    def __init__(self, unet):
        super().__init__()
        self.mid, self.up = unet.mid_block, unet.up_blocks[0]

    def forward(self, s9, s10, s11):
        x = self.mid.resnets[1](self.mid.attentions[0](self.mid.resnets[0](s11)))
        for i, skip in enumerate((s11, s10, s9)):
            x = self.up.resnets[i](torch.cat([x, skip], dim=1))
        return self.up.upsamplers[0](x)


class Up1(nn.Module):
    def __init__(self, unet):
        super().__init__()
        self.up = unet.up_blocks[1]

    def forward(self, m, s6, s7, s8):
        x = m
        for i, skip in enumerate((s8, s7, s6)):
            x = self.up.attentions[i](self.up.resnets[i](torch.cat([x, skip], dim=1)))
        return self.up.upsamplers[0](x)


class Up2(nn.Module):
    def __init__(self, unet):
        super().__init__()
        self.a, self.b = unet.up_blocks[2], unet.up_blocks[3]
        self.norm, self.act, self.conv_out = unet.conv_norm_out, unet.conv_act, unet.conv_out

    def forward(self, u, s0, s1, s2, s3, s4, s5):
        x = u
        for i, skip in enumerate((s5, s4, s3)):
            x = self.a.attentions[i](self.a.resnets[i](torch.cat([x, skip], dim=1)))
        x = self.a.upsamplers[0](x)
        for i, skip in enumerate((s2, s1, s0)):
            x = self.b.attentions[i](self.b.resnets[i](torch.cat([x, skip], dim=1)))
        return self.conv_out(self.act(self.norm(x)))


class Picture(nn.Module):
    def __init__(self, mid, tail):
        super().__init__()
        self.mid, self.tail = mid, tail

    def forward(self, f):
        x = self.mid(f)
        for block in self.tail.up_blocks:
            x = block(x)
        return self.tail.conv_out(self.tail.conv_act(self.tail.conv_norm_out(x)))


PIECES = [
    (["lr"], ["s0", "s1", "s2", "s3", "s4", "s5", "s6"]),
    (["s6"], ["s7", "s8", "s9", "s10", "s11"]),
    (["s9", "s10", "s11"], ["m"]),
    (["m", "s6", "s7", "s8"], ["u"]),
    (["u", "s0", "s1", "s2", "s3", "s4", "s5"], ["f"]),
    (["f"], ["sr"]),
]


def test_tile():
    y, x = np.mgrid[0:TILE, 0:TILE]
    checks = np.where(((x // 9) + (y // 9)) % 2, 0.6, -0.5)
    picture = np.stack([x / TILE * 1.6 - 0.8, y / TILE * 1.6 - 0.8, checks])
    return torch.from_numpy(picture[None].astype(np.float32))


def main(folder):
    os.makedirs(WORK, exist_ok=True)
    net, unet, tail = build_reference()
    lr = test_tile()
    with torch.no_grad():
        features = net(lr)
        reference = features
        for block in tail.up_blocks:
            reference = block(reference)
        reference = tail.conv_out(tail.conv_act(tail.conv_norm_out(reference)))

    for model in (unet, net.body[2], tail):
        for module in model.modules():
            if type(module).__name__ == "Attention":
                module.set_processor(PlainAttention())

    pieces = [Down1(unet), Down2(unet), Middle(unet), Up1(unet), Up2(unet), Picture(net.body[2], tail)]

    # First check that the pieces together match the original.
    values, examples = {"lr": lr}, []
    with torch.no_grad():
        for piece, (inputs, outputs) in zip(pieces, PIECES):
            piece.eval()
            example = tuple(values[name] for name in inputs)
            examples.append(example)
            result = piece(*example)
            values.update(zip(outputs, result if isinstance(result, tuple) else (result,)))
    drift = (values["sr"] - reference).abs().mean().item() * 127.5
    print(f"Split model differs from the original by {drift:.3f} of 255")
    if drift > 0.5:
        sys.exit("Split AdcSR doesn't match the original")
    expected = reference.numpy()

    arrays = {"lr": lr.numpy()}
    for number, (piece, (inputs, outputs), example) in enumerate(zip(pieces, PIECES, examples)):
        with torch.no_grad():
            traced = torch.jit.trace(piece, example, check_trace=False)
        converted = ct.convert(
            traced,
            inputs=[ct.TensorType(name=n, shape=t.shape, dtype=np.float32) for n, t in zip(inputs, example)],
            outputs=[ct.TensorType(name="out_" + n, dtype=np.float32) for n in outputs],
            compute_precision=ct.precision.FLOAT32,
            compute_units=ct.ComputeUnit.CPU_ONLY,
            minimum_deployment_target=ct.target.iOS17,
        )
        converted.author = "Bin Chen et al. (AdcSR)"
        converted.license = "CreativeML Open RAIL++-M"
        converted.save(f"{folder}/Diffusion{number}.mlpackage")
        predicted = converted.predict({n: arrays[n] for n in inputs})
        arrays.update({n: predicted["out_" + n] for n in outputs})
        print(f"Converted piece {number + 1} of {len(pieces)}", flush=True)
        del traced, converted, predicted
        gc.collect()

    error = np.abs(arrays["sr"] - expected).mean() * 127.5
    print(f"Converted model differs from the original by {error:.2f} of 255")
    if not error <= 2:  # also catches NaN
        sys.exit("Converted AdcSR gives wrong output")


if __name__ == "__main__":
    main(sys.argv[1])
