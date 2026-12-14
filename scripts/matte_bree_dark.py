"""Generate and inspect the opaque dark assets from the 1152px v3 originals.

Run scripts/encode_bree_anim.sh SOURCE_DIRECTORY --dark-only with Homebrew
ffmpeg, Python, NumPy, Pillow and SciPy installed. Coordinates below are in
the uncropped source unless operating on a decoded 288px inspection frame.
"""
import os
from pathlib import Path
import subprocess as sp
import sys

import numpy as np
from PIL import Image
from scipy import ndimage as ndi

FFMPEG = ['/opt/homebrew/bin/ffmpeg', '-nostdin', '-loglevel', 'error']
RES = Path(__file__).resolve().parents[1] / 'App/Resources'
CLIPS = [('01-Start', 'start', 96), ('02-Typing-Loop-v3', 'typing', 88), ('03-Return', 'return', 96)]
PAPER = np.array([20, 18, 17], np.float32)


def decode(path, size, count):
    # The originals and both encodes use the sRGB transfer curve and BT.709 matrix.
    scale = 'scale=iw:ih:in_color_matrix=bt709:in_range=tv:out_range=full:flags=bicubic+accurate_rnd+full_chroma_int'
    with sp.Popen(FFMPEG + ['-i', path, '-vf', scale, '-pix_fmt', 'rgb24', '-f', 'rawvideo', '-'],
                  stdout=sp.PIPE) as process:
        for _ in range(count):
            yield np.frombuffer(process.stdout.read(size*size*3), np.uint8).reshape(size, size, 3)
        if process.stdout.read() or process.wait():
            raise ValueError(f'Unexpected length or failed decode of {path}')


def clean_plate(src):
    peak = np.zeros((1152, 1152, 3), np.uint8)
    for file, _, count in CLIPS:
        for rgb in decode(src / (file + '.mp4'), 1152, count):
            np.maximum(peak, rgb, out=peak)
    # Where the character never moves away, continue the clear border colour.
    border = np.median(peak[:100], axis=(0, 1))
    peak[np.any(np.abs(peak - border) > 5, axis=2)] = border
    return ndi.gaussian_filter(peak.astype(np.float32), (3, 3, 0))


def smooth(x):
    t = np.clip(x, 0, 1)
    return t*t*(3 - 2*t)


# A few fine tail strands reach the leftmost macroblock during the step.
# Fade their premultiplied colour and alpha together before downsampling.
TAIL = np.s_[:, 72:120]
FADE = smooth((np.arange(48, dtype=np.float32)-24)/18)


def matte(rgb, plate, profile):
    r, g, b = rgb.transpose(2, 0, 1).astype(np.float32)
    d = np.maximum(plate[..., 2] - b, plate[..., 1] - g)
    # Separate the neutral floor shadow from the feet and table legs.
    y, x = np.ogrid[:1152,:1152]
    floor = np.s_[840:, :]
    hoof = d[floor] - 136
    contact = (y[840:] > 905) & (x > 418) & (x < 663)
    hoof = np.where(contact, 121 - r[floor], hoof)
    key = np.maximum((r[floor]-b[floor]-58)*3.5, hoof*4)
    if not np.any(d[450:700, 815:935] > 45):
        key[:, 700:] = np.where(y[840:] < 905, d[floor][:, 700:], key[:, 700:])
    d[floor] = np.minimum(d[floor], key)
    d[floor] = ndi.grey_opening(d[floor], size=(9, 3))
    labels, _ = ndi.label(d < 12)
    # Includes enclosed background below the tabletop and under a raised hoof.
    outside = np.zeros(labels.max()+1, bool)
    outside[labels[0, 0]] = True
    outside[labels[515:845, :]] = True
    outside[0] = False
    interior = ~outside[labels]
    # Local contrast normalises the edge of the lighter objects. Preserve
    # interior highlights, even if they are the colour of the plate.
    contrast = ndi.maximum_filter(d, 9)
    opacity = np.clip((d - 6) / np.maximum(contrast - 6, 55), 0, 1)
    core = ndi.uniform_filter(interior.astype(np.float32), 11)
    alpha = np.maximum(opacity, smooth((core-.58)/.4))
    # Fine, translucent strands can have no opaque centre.
    mane = 430 + np.clip(np.argmax(interior[460, 315:])-65, 0, 80)
    hair = ((x < 430) | (y < 305) | ((x < mane) & (y < 570))
            | ((x > 665) & (y < 350)) | ((x > 760) & (y < (350 if profile else 470))))
    density = ndi.uniform_filter((d > 110).astype(np.float32), 31)
    fur = np.maximum(np.clip((d-6)/170, 0, 1), smooth((density-.56)/.42))
    solid = ndi.uniform_filter(ndi.minimum_filter(interior, 37).astype(np.float32), 17)
    hair_weight = ndi.uniform_filter(hair.astype(np.float32), 21)
    alpha -= hair_weight * np.maximum(alpha-fur, 0)
    alpha = np.maximum(alpha, solid)
    # Keep the forehead stripe and eyes opaque under the moving forelock.
    brow = np.s_[302:404, 510:777]
    protected = ndi.minimum_filter(interior[brow], 19)
    alpha[brow] = np.maximum(alpha[brow], ndi.uniform_filter(protected.astype(np.float32), 11))
    if not profile:
        # The tail and mane meet at a narrow, almost colourless gap.
        wisps = (x < 495) & (y > 535) & (y < 645)
        alpha[wisps] = np.minimum(alpha[wisps], fur[wisps])
        return alpha
    # The cream muzzle can have a near-white rim in profile. Fit its convex
    # edge from the adjacent rows rather than keying out the highlights.
    right = 755 if np.any(d[450:700, 880:935] > 45) else 840
    face = np.s_[385:505, 465:right]
    # Fill short concavities where the lit edge merges into the paper.
    region = interior[face]
    clear = ndi.maximum_filter1d(region, 17, axis=1, mode="constant", cval=0)
    edge = np.where(clear.all(axis=1), region.shape[1], np.argmin(clear, axis=1)-8)
    curve = ndi.grey_closing(np.pad(ndi.median_filter(edge, 5), 45), size=42)[45:-45]
    rim = ndi.gaussian_filter1d(curve.astype(np.float32), 4)
    cover = smooth((rim[:, None] - np.arange(region.shape[1]))/4)
    blend = smooth((y[385:505]-385)/16) * smooth((484-y[385:505])/22)
    alpha[face] = np.maximum(alpha[face], cover * blend * smooth((x[:,465:right]-465)/22))
    return alpha


def composite(rgb, plate, alpha):
    out = rgb + (1 - alpha[..., None]) * (PAPER - plate)
    out[alpha == 0] = PAPER
    # Attenuate the contact shadow in proportion to the new paper brightness.
    floor = np.s_[840:, :]
    shadow = np.clip((plate[floor][..., 1]-rgb[floor][..., 1]-8)/150, 0, 1)
    a = alpha[floor][..., None]
    out[floor] = a*rgb[floor] + (1-a)*(PAPER - shadow[..., None]*11)
    out[TAIL] = PAPER + (out[TAIL] - PAPER) * FADE[:, None]
    return np.clip(np.rint(out), 0, 255).astype(np.uint8)


def encode(path, frames):
    # Spend more bits in the two outer macroblock columns to keep the tail
    # and tabletop from tinting the paper via chroma quantisation.
    vf = ('crop=1008:1008:72:72,scale=288:288:flags=lanczos:out_color_matrix=bt709:out_range=tv,'
          'format=yuv420p,setparams=color_primaries=bt709:color_trc=iec61966-2-1:colorspace=bt709,'
          'addroi=0:0:16:288:-1,addroi=272:0:16:288:-1')
    cmd = FFMPEG + ['-y', '-f', 'rawvideo', '-pixel_format', 'rgb24', '-video_size', '1152x1152',
                    '-framerate', '24', '-i', '-', '-map_metadata', '-1', '-an', '-vf', vf,
                    '-c:v', 'libx264', '-preset', 'veryslow', '-crf', '20', '-pix_fmt', 'yuv420p',
                    '-g', '24', '-movflags', '+faststart', '-colorspace', 'bt709', '-color_trc',
                    'iec61966-2-1', '-color_primaries', 'bt709', path]
    with sp.Popen(cmd, stdin=sp.PIPE) as process:
        with process.stdin:
            for frame in frames:
                process.stdin.write(frame)
        if process.wait():
            raise ValueError(f'Failed to encode {path}')


def small(alpha):
    return np.asarray(Image.fromarray(alpha[72:-72, 72:-72]).resize((288, 288), Image.Resampling.LANCZOS))


def sheet(path, frames):
    images = [Image.fromarray(frame) for frame in frames[::8]]
    out = Image.new(images[0].mode, (4*288, ((len(images)+3)//4)*288),
                    color=tuple(PAPER.astype(int)) if images[0].mode == 'RGB' else 0)
    for i, image in enumerate(images):
        out.paste(image, ((i%4)*288, (i//4)*288))
    out.save(path)


def inspect_interiors(rgb, plate, alpha, i, clip, closest):
    # Independent colour samples in the face and body, excluding the soft
    # outline. Fill enclosed glints before eroding the silhouette.
    area = np.s_[270:815, 380:770]
    r, g, b = rgb[area].astype(np.int16).transpose(2, 0, 1)
    labels, _ = ndi.label((b > 238) & (g > 240))
    border = np.unique(np.concatenate([labels[0], labels[245:].ravel(), labels[:, 0], labels[:, -1]]))
    inside = ~np.isin(labels, border[border != 0])
    cream = (r > 175) & (b > 112) & (r-b < 75) & (g-b < 40) & (r >= g)
    sample = cream & ndi.minimum_filter(inside, 35, mode="constant")
    # Exclude isolated glints in the mane and the space between the hooves.
    sample[:40] = False
    sample[255:] &= (r[255:]-b[255:]) > 12
    components, _ = ndi.label(ndi.minimum_filter(sample, 5))
    sample = (components > 0) & (np.bincount(components.ravel())[components] > 400)
    if not sample.any():
        raise ValueError(f'No cream sample in {clip} {i}')
    values = alpha[area][sample]
    if values.min() < 255:
        print(clip, i, 'cream', values.min(), (values<255).sum(), np.argwhere(sample & (alpha[area]<255))[0]+[270,380])

    def record(name, region, mask):
        delta = np.abs(rgb[region].astype(np.float32) - plate[region]).max(axis=2)
        if mask.any():
            distance = np.percentile(delta[mask], 1)
            if name not in closest or distance < closest[name][0]:
                closest[name] = distance, i

    face = np.s_[385:515, 420:748]
    record('head', face, sample[115:245, 40:368])
    if clip == 'typing' or (clip == 'start' and i >= 58) or (clip == 'return' and i <= 37):
        lid = np.s_[408:480, 787:983]
        record('laptop', lid, ndi.minimum_filter(rgb[lid][..., 2] < 239, 5))
    return values.size, values.min()


def process_clip(src, plate, file, clip, count, tmp):
    alphas, samples, closest = [], [], {}
    changes = np.zeros(256, np.int64)
    peak = region_peak = 0

    def frames():
        nonlocal peak, region_peak
        for i, rgb in enumerate(decode(src / (file+'.mp4'), 1152, count)):
            profile = (clip == "typing" or (clip == "start" and i >= 35) or (clip == "return" and i <= 60))
            alpha = matte(rgb, plate, profile)
            a = np.rint(alpha*255).astype(np.uint8)
            a[TAIL] = np.rint(a[TAIL]*FADE)
            if i:
                static = np.max(np.abs(rgb.astype(np.int16)-prev), axis=2) < 2
                # Only carry opacity in stationary neighbourhoods. A moving
                # highlight may momentarily match a single background pixel.
                stable = ndi.minimum_filter(static, 7)
                a[stable] = last[stable]
                diff = np.abs(a.astype(np.int16)-last)
                region_peak = max(region_peak, diff[stable].max())
                diff[~static] = 0
                changes[:] += np.bincount(diff.ravel(), minlength=256)
                changes[0] -= np.count_nonzero(~static)
                peak = max(peak, diff.max())
            samples.append(inspect_interiors(rgb, plate, a, i, clip, closest))
            last, prev = a, rgb
            alphas.append(small(a))
            opacity = a.astype(np.float32)/255
            opacity[TAIL] = alpha[TAIL]
            yield composite(rgb, plate, opacity)

    path = RES / f'bree-{clip}-dark.mp4'
    encode(path, frames())
    print(clip, path.stat().st_size, 'static max/p99', peak, np.searchsorted(changes.cumsum(), .99*changes.sum()))
    print('7x7 static max', region_peak, 'single pixel change > 50%', changes[128:].sum(), 'of', changes.sum())
    dark = np.stack(list(decode(path, 288, count)))
    light = np.stack(list(decode(RES / f'bree-{clip}.mp4', 288, count)))
    sheet(tmp/f'{clip}-alpha.png', alphas)
    sheet(tmp/f'{clip}-dark.png', dark)
    print("cream samples, min", sum(int(n) for n,_ in samples), min(v for _,v in samples))
    if any(v != 255 for _, v in samples):
        raise ValueError(f'Non-opaque cream interior in {clip}')
    if clip == "start":
        from PIL.PngImagePlugin import PngInfo
        tags = PngInfo()
        tags.add(b'sRGB', b'\x00')
        Image.fromarray(dark[0]).save(RES/"bree-still-dark.png", pnginfo=tags)
    for name, (_, i) in closest.items():
        print(name, i)
        box = (65,20,225,147) if name == "head" else (132,84,275,187)
        crop = Image.fromarray(dark[i]).crop(box)
        crop.resize((crop.width*4, crop.height*4), Image.Resampling.NEAREST).save(tmp/f"{clip}-{name}-4x.png")
    for name, pixels in [('dark', dark), ('light', light)]:
        edge = np.concatenate([pixels[:, 0], pixels[:, -1], pixels[:, :, 0], pixels[:, :, -1]], axis=1)
        print(name, 'edges', edge.min((0,1)), edge.mean((0,1)), edge.max((0,1)), 'corner', pixels[0,0,0])
        if name == 'dark' and np.abs(edge - PAPER).max() > 1:
            raise ValueError(f'Out-of-tolerance paper in {clip}')
    ring_sum = ring_count = 0
    for a, frame in zip(alphas, dark):
        mask = a > 0
        ring = ndi.binary_dilation(mask, iterations=2) & ~mask
        ring_sum += frame[ring].mean(axis=1).sum()
        ring_count += ring.sum()
    print('ring', ring_sum/ring_count)
    return light[[0,-1]], dark[[0,-1]]


def main(src):
    tmp = Path(os.environ['TMPDIR'])/'bree-013b-3'
    tmp.mkdir(exist_ok=True)
    print('Inspection files:', tmp)
    plate = clean_plate(src)
    joins = [process_clip(src, plate, *spec, tmp) for spec in CLIPS]
    for first, second in [(0,1), (1,1), (1,2), (2,0), (0,2)]:
        for i, appearance in enumerate(['light','dark']):
            delta = joins[first][i][-1].astype(float) - joins[second][i][0]
            print(first+1, second+1, appearance, 10*np.log10(255**2/np.mean(delta**2)))


if __name__ == '__main__':
    main(Path(sys.argv[1]))
