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
    input_tensor = np.asarray(rgb, dtype=np.float32)[None, ...] / 255.0
    interpreter.set_tensor(input_detail["index"], input_tensor)
    interpreter.invoke()
    confidence = interpreter.get_tensor(interpreter.get_output_details()[0]["index"])[0, :, :, 0]
    alpha = np.clip((confidence - 0.18) / 0.64, 0, 1)
    alpha = (alpha * alpha * (3 - 2 * alpha) * 255).astype(np.uint8)
    if alpha.max() < 128:
        raise InvalidPortrait("Person could not be detected")
    matte = Image.fromarray(alpha).resize(portrait.size, Image.Resampling.BILINEAR)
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
