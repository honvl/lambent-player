"""salutu's U-Net (Lambent's companion/shaders/salutu: agcm.json, agcm.bin) as Core ML programs for the Neural Engine
(Runner/Playback/Lambent/LambentSpatialHDR.swift). Run by copy_autohdr_weights.sh, which also compiles them.

    build_salutu_unet.py <folder of agcm.json and agcm.bin> <out dir>      writes <out dir>/unet-<W>x<H>.mlpackage for each of SIZES

Input "x": float16 [1, 24, H / 2, W / 2], the picture and the tables' PQ of it, (v - 0.5) x 2, packed 2 x 2 (channel c * 4 + dy * 2 + dx).
Output "residual": float16 [1, 12, H / 2, W / 2], tanh'd, packed the same way. The network's own input has 32 channels, the last 8 always
zero: left out.
"""
import json
import sys

import coremltools as ct
import numpy as np
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types

# Pictures: a 1080p film wider than 2.3:1, and 1080p (LambentSpatialHDR.sizes).
SIZES = [(1920, 832), (1920, 1088)]


def main():
    folder, out = sys.argv[1:3]
    arrays = json.load(open(f"{folder}/agcm.json"))["arrays"]
    flat = np.fromfile(f"{folder}/agcm.bin", "<f4")

    def array(name):
        entry = arrays[name]
        return flat[entry["offset"]:entry["offset"] + int(np.prod(entry["shape"]))].reshape(entry["shape"]).astype(np.float16)

    def conv(x, name):
        w = array(f"unet.{name}.weight")
        if name in ("enc.0.conv0", "enc.0.shortcut"):
            w = np.ascontiguousarray(w[:, :24])
        return mb.conv(x=x, weight=w, bias=array(f"unet.{name}.bias"), pad_type="custom", pad=[w.shape[2] // 2] * 4)

    def block(x, name):
        a = mb.elu(x=conv(x, f"{name}.conv0"), alpha=1.0)
        return mb.elu(x=mb.add(x=conv(a, f"{name}.conv1"), y=conv(x, f"{name}.shortcut")), alpha=1.0)

    for w, h in SIZES:
        @mb.program(input_specs=[mb.TensorSpec(shape=(1, 24, h // 2, w // 2), dtype=types.fp16)], opset_version=ct.target.iOS18)
        def prog(x):
            skips = []
            for i in range(4):
                x = block(x, f"enc.{i}")
                skips.append(x)
                x = mb.avg_pool(x=x, kernel_sizes=[2, 2], strides=[2, 2], pad_type="valid")
            x = block(x, "enc.4")
            for i in range(4):
                x = conv(mb.upsample_nearest_neighbor(x=x, scale_factor_height=2, scale_factor_width=2), f"ups.{i}")
                x = block(mb.concat(values=[x, skips.pop()], axis=1), f"dec.{i}")
            return mb.tanh(x=conv(mb.elu(x=conv(x, "out_conv"), alpha=1.0), "project"), name="residual")

        model = ct.convert(prog, convert_to="mlprogram", compute_precision=ct.precision.FLOAT16, minimum_deployment_target=ct.target.iOS18)
        model.short_description = "Lambent Auto HDR, salutu's U-Net"
        model.save(f"{out}/unet-{w}x{h}.mlpackage")


if __name__ == "__main__":
    main()
