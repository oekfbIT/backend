"""CPU-only player portrait segmentation. Input and output are private local files."""
import sys
from pathlib import Path

import numpy as np
from ai_edge_litert.interpreter import Interpreter
from PIL import Image, ImageOps

Image.MAX_IMAGE_PIXELS = 25_000_000
MAX_BYTES = 10 * 1024 * 1024


class InvalidPortrait(Exception):
    pass


def load_interpreter():
    model = Path(__file__).with_name("selfie_segmenter.tflite")
    interpreter = Interpreter(model_path=str(model), num_threads=1)
    interpreter.allocate_tensors()
    return interpreter


def check_runtime():
    interpreter = load_interpreter()
    input_detail = interpreter.get_input_details()[0]
    interpreter.set_tensor(input_detail["index"], np.zeros(input_detail["shape"], dtype=np.float32))
    interpreter.invoke()
    output = interpreter.get_tensor(interpreter.get_output_details()[0]["index"])
    if not np.isfinite(output).all():
        raise RuntimeError("Invalid portrait model output")
    print("Portrait inference runtime and model verified.")


def box_mean(values, radius):
    # Separable running sums keep memory bounded independently of kernel size.
    span = 2 * radius + 1
    for axis in (0, 1):
        pad = [(0, 0), (0, 0)]
        pad[axis] = (radius + 1, radius)
        sums = np.pad(values, pad, mode="edge").cumsum(axis=axis)
        values = (sums[span:] - sums[:-span] if axis == 0 else
                  sums[:, span:] - sums[:, :-span]) / span
    return values


def refine_matte(portrait, confidence):
    # Guided filter: follow local brightness edges only near the model boundary.
    guide = portrait.convert("L")
    guide.thumbnail((1024, 1024), Image.Resampling.LANCZOS)
    light = np.asarray(guide, dtype=np.float32) / 255.0
    mask = np.asarray(Image.fromarray(confidence).resize(guide.size, Image.Resampling.BILINEAR))
    radius = max(2, round(max(guide.size) / 128))

    def mean(x):
        return box_mean(x, radius)

    brightness, probability = mean(light), mean(mask)
    variance = np.maximum(mean(light * light) - brightness ** 2, 0)
    slope = (mean(light * mask) - brightness * probability) / (variance + 0.0025)
    guided = mean(slope) * light + mean(probability - slope * brightness)
    refined = np.clip(guided, mask - 0.25, mask + 0.25)
    alpha = np.clip((refined - 0.15) / 0.70, 0, 1)
    alpha = (alpha * alpha * (3 - 2 * alpha) * 255).round().astype(np.uint8)
    return Image.fromarray(alpha).resize(portrait.size, Image.Resampling.BILINEAR)


def remove_background(source, destination):
    try:
        with Image.open(source) as image:
            if image.format not in ("JPEG", "PNG") or image.width * image.height > Image.MAX_IMAGE_PIXELS:
                raise InvalidPortrait("Invalid portrait")
            portrait = ImageOps.exif_transpose(image).convert("RGBA")
    except (OSError, Image.DecompressionBombError) as error:
        raise InvalidPortrait("Invalid or oversized portrait") from error
    portrait.thumbnail((1920, 1920), Image.Resampling.LANCZOS)
    interpreter = load_interpreter()
    input_detail = interpreter.get_input_details()[0]
    _, height, width, _ = input_detail["shape"]
    rgb = portrait.convert("RGB").resize((width, height), Image.Resampling.BILINEAR)
    pixels = np.asarray(rgb, dtype=np.float32) / 255.0
    output_index = interpreter.get_output_details()[0]["index"]

    def predict(data):
        interpreter.set_tensor(input_detail["index"], np.ascontiguousarray(data[None, ...]))
        interpreter.invoke()
        return interpreter.get_tensor(output_index)[0, :, :, 0]

    # Average mirrored predictions before thresholding to reduce asymmetric cutouts.
    confidence = (predict(pixels) + predict(pixels[:, ::-1])[:, ::-1]) * 0.5
    if not np.isfinite(confidence).all() or confidence.max() < 0.5:
        raise InvalidPortrait("Person could not be detected")
    matte = refine_matte(portrait, confidence)
    existing_alpha = np.asarray(portrait.getchannel("A"), dtype=np.float32)
    portrait.putalpha(Image.fromarray((existing_alpha * np.asarray(matte) / 255).astype(np.uint8)))
    while True:
        portrait.save(destination, format="PNG")
        if Path(destination).stat().st_size <= MAX_BYTES:
            break
        portrait.thumbnail((max(1, int(portrait.width * .8)), max(1, int(portrait.height * .8))), Image.Resampling.LANCZOS)


if __name__ == "__main__":
    if sys.argv[1:] == ["--check-runtime"]:
        check_runtime()
    else:
        try:
            remove_background(sys.argv[1], sys.argv[2])
        except InvalidPortrait as error:
            print(str(error), file=sys.stderr)
            sys.exit(2)
