#!/usr/bin/env python3
"""Private JSONL model service. Geometry, translation, caching and compositing live in Rust.

Arrays use task-owned raw uint8 files to avoid base64 copies. This worker
loads installed weights only and never contacts a translation endpoint.
"""
import argparse
import contextlib
import errno
import gc
import json
import math
import os
from pathlib import Path
import stat
import sys
import traceback
import unicodedata

PROTOCOL = 1
MAX_ARRAY_BYTES = 128 * 1024 * 1024
ERROR_SUMMARIES = {
    'MISSING_WEIGHTS': 'The installed model weights are missing.',
    'INVALID_IMAGE': 'The input image is invalid.',
    'ARRAY_LIMIT_EXCEEDED': 'The image array exceeds the size limit.',
    'OUT_OF_MEMORY': 'There is not enough memory for model inference.',
    'PROTOCOL_ERROR': 'The model worker request is invalid.',
    'INFERENCE_FAILED': 'Model inference failed.',
}


class WorkerError(ValueError):
    def __init__(self, code, detail):
        super().__init__(detail)
        self.code = code


def is_out_of_memory(exc):
    if isinstance(exc, MemoryError) or (isinstance(exc, OSError) and exc.errno == errno.ENOMEM):
        return True
    torch = sys.modules.get('torch')
    if isinstance(exc, getattr(torch, 'OutOfMemoryError', ())):
        return True
    cv2 = sys.modules.get('cv2')
    if isinstance(exc, getattr(cv2, 'error', ())) and exc.code == cv2.Error.StsNoMem:
        return True
    if isinstance(exc, RuntimeError):
        message = str(exc).lower()
        return any(marker in message for marker in ('out of memory', "can't allocate memory", 'cannot allocate memory'))
    return False


def detect_page(detector, image, **options):
    from comic_text_detector import inference
    import cv2

    height, width = image.shape[:2]
    model_height, model_width = detector.input_size
    scale = min(model_height / height, model_width / width)
    if scale >= 0.5:
        return detector(image, **options)

    # Use CTD's original letterbox padding and tensor conversion after shrinking.
    # Keep the source-sized image for CTD's coordinate mapping and mask refinement.
    original = inference.preprocess_img

    def preprocess(img, **preprocess_options):
        size = (max(1, round(width * scale)), max(1, round(height * scale)))
        resized = cv2.resize(img, size, interpolation=cv2.INTER_AREA)
        values, _, pad_width, pad_height = original(resized, **preprocess_options)
        return values, (scale, scale), pad_width, pad_height

    # This worker handles one request at a time. Scope the override to this call.
    inference.preprocess_img = preprocess
    try:
        return detector(image, **options)
    finally:
        inference.preprocess_img = original


def text_characters(text):
    return ''.join(char for char in unicodedata.normalize('NFKC', text) if char.isalnum())


def recover_truncated_column(image, mask, blocks, block, polygon, text, recognize):
    import cv2
    import numpy as np
    from PIL import Image

    if block.language != 'ja' or not block.vertical:
        return None
    fragment = text_characters(text)
    if not 2 <= len(fragment) <= 8:
        return None
    height, width = mask.shape
    left, top, right, bottom = map(int, block.xyxy)
    left, top = max(0, left), max(0, top)
    right, bottom = min(width, right), min(height, bottom)
    box_width, box_height = right - left, bottom - top
    if (box_width <= 0 or not box_width <= box_height <= 4 * box_width
            or not 1.6 * block.font_size <= box_width <= 4.5 * block.font_size):
        return None

    covered = np.zeros((box_height, box_width), dtype=np.uint8)
    local = (polygon - [left, top]).astype(np.int32)
    cv2.fillPoly(covered, [local], 1)
    if np.mean(covered) >= 0.45:
        return None
    strong = mask[top:bottom, left:right] >= 76
    outside = np.count_nonzero(strong & (covered == 0))
    if outside < 0.045 * covered.size or outside < 0.30 * np.count_nonzero(strong):
        return None

    rectangle = [[left, top], [right, top], [right, bottom], [left, bottom]]
    contour = np.asarray(rectangle, dtype=np.float32)
    # Other blocks can already own ink inside this box. An overlapping line
    # would be read a second time by whole-block recognition.
    for neighbor in blocks:
        if neighbor is block:
            continue
        nl, nt, nr, nb = neighbor.xyxy
        if max(left, nl) >= min(right, nr) or max(top, nt) >= min(bottom, nb):
            continue
        for line in neighbor.lines_array(dtype=np.float32):
            area = cv2.contourArea(line)
            if area and cv2.intersectConvexConvex(contour, line)[0] >= 0.30 * area:
                return None

    whole = recognize(Image.fromarray(image[top:bottom, left:right]))
    characters = text_characters(whole)
    if (fragment not in characters or len(characters) < len(fragment) + 2
            or len(characters) > 3 * math.ceil(box_height / block.font_size)):
        return None
    # A second crop with a small margin checks that the added text survives a
    # slight change of framing before replacing the precise line reading.
    pad = max(1, round(block.font_size * 0.08))
    padded = image[max(0, top-pad):min(height, bottom+pad),
                   max(0, left-pad):min(width, right+pad)]
    if text_characters(recognize(Image.fromarray(padded))) != characters:
        return None
    return whole, rectangle


def confirm_clipped_voicing(image, mask, polygon, text, recognize):
    if not 2 <= len(text) <= 8:
        return text
    first = unicodedata.normalize('NFD', text[0])
    if len(first) != 2 or first[1] not in ('\u3099', '\u309a'):
        return text
    import cv2
    import numpy as np
    from PIL import Image

    left, top = polygon.min(axis=0).astype(int)
    right, bottom = polygon.max(axis=0).astype(int)
    if not np.all((polygon[:, 0] == left) | (polygon[:, 0] == right)):
        return text
    if not np.all((polygon[:, 1] == top) | (polygon[:, 1] == bottom)):
        return text
    height, width = mask.shape
    pad = max(2, round((right - left) * 0.07))
    if not (0 <= left < right <= width and 2 * pad <= top < bottom <= height):
        return text
    # The mask must show strokes extending above the beginning of this column.
    leading = mask[top-2*pad:top+1, left:right] >= 76
    if not np.all(np.count_nonzero(leading, axis=1) >= 2):
        return text
    _, stroke = cv2.connectedComponents(leading.astype(np.uint8))
    if not (set(stroke[0]) & set(stroke[-1])) - {0}:
        return text

    def read(padding):
        return recognize(Image.fromarray(image[top-padding:bottom, left:right]))

    candidate = read(pad)
    if candidate == first[0] + text[1:] and candidate == read(2 * pad):
        polygon[polygon[:, 1] == top, 1] = top - pad
        return candidate
    return text


class Models:
    def __init__(self, workspace, weights):
        self.workspace = Path(workspace).resolve(strict=True)
        self.weights = Path(weights).resolve()
        self.loaded = {}
        self.use_mps = os.environ.get('KOMA_MODEL_DEVICE') == 'mps'
        # This child is an installed-weights inference adapter, never a model
        # downloader. Set before importing transformers/huggingface/torch.
        os.environ['HF_HUB_OFFLINE'] = '1'
        os.environ['HF_HUB_DISABLE_TELEMETRY'] = '1'
        os.environ['HF_HUB_DISABLE_XET'] = '1'
        os.environ.setdefault('HF_HOME', str(self.weights/'huggingface'))
        os.environ.setdefault('PYTORCH_ENABLE_MPS_FALLBACK', '1')
        os.environ.setdefault('TOKENIZERS_PARALLELISM', 'false')

    def load_with_device(self, name, load):
        import torch

        if self.use_mps and torch.backends.mps.is_available():
            try:
                return load('mps'), 'mps'
            except Exception:
                print(f'{name} MPS initialization failed, retrying on CPU', file=sys.stderr, flush=True)
                traceback.print_exc()
        return load('cpu'), 'cpu'

    def path(self, value):
        if not isinstance(value, (str, Path)) or not value:
            raise WorkerError('PROTOCOL_ERROR', 'Expected a file path in the job workspace')
        try:
            path = (self.workspace / value).resolve()
        except (OSError, ValueError, RuntimeError) as exc:
            if is_out_of_memory(exc):
                raise
            raise WorkerError('PROTOCOL_ERROR', 'Could not resolve a job file path') from exc
        if not path.is_relative_to(self.workspace):
            raise WorkerError('PROTOCOL_ERROR', f'Job file path is outside the workspace: {path}')
        return path

    def weight_path(self, name):
        path = self.weights / name
        if not path.is_file():
            raise WorkerError('MISSING_WEIGHTS', f'Installed model file is missing: {path}')
        return path

    def read_array(self, value):
        import numpy as np

        if not isinstance(value, dict) or 'shape' not in value:
            raise WorkerError('PROTOCOL_ERROR', 'Expected an image array descriptor')
        shape = value['shape']
        if (not isinstance(shape, list) or len(shape) not in (2, 3)
                or any(type(n) is not int or n <= 0 for n in shape)
                or (len(shape) == 3 and shape[2] != 3)):
            raise WorkerError('INVALID_IMAGE', 'Invalid uint8 array shape')
        size = math.prod(shape)
        if size > MAX_ARRAY_BYTES:
            raise WorkerError('ARRAY_LIMIT_EXCEEDED', f'Input image array exceeds the {MAX_ARRAY_BYTES}-byte limit')
        path = self.path(value.get('path'))
        try:
            metadata = path.stat()
            if not stat.S_ISREG(metadata.st_mode):
                raise WorkerError('PROTOCOL_ERROR', f'Input array is not a regular file: {path}')
            if metadata.st_size != size:
                raise WorkerError('INVALID_IMAGE', f'Array byte count does not match shape: {path}')
            array = np.fromfile(path, dtype=np.uint8, count=size)
        except (FileNotFoundError, IsADirectoryError, NotADirectoryError, PermissionError) as exc:
            raise WorkerError('PROTOCOL_ERROR', f'Cannot read input array: {path}') from exc
        if array.size != size:
            raise WorkerError('INVALID_IMAGE', f'Array ended before the stated size: {path}')
        return array.reshape(shape)

    def write_array(self, relative, array):
        import numpy as np
        array = np.ascontiguousarray(array, dtype=np.uint8)
        path = self.path(relative)
        if array.nbytes > MAX_ARRAY_BYTES:
            raise WorkerError('ARRAY_LIMIT_EXCEEDED', f'Output image array requires {array.nbytes} bytes')
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open('xb') as handle:
                handle.write(array.tobytes())
        except (FileExistsError, FileNotFoundError, IsADirectoryError, NotADirectoryError, PermissionError) as exc:
            raise WorkerError('PROTOCOL_ERROR', f'Cannot create output array: {path}') from exc
        return {'path': str(path.relative_to(self.workspace)), 'shape': list(array.shape)}

    def detector(self):
        if 'detector' not in self.loaded:
            model_path = self.weight_path('comictextdetector.pt')
            import torch
            from comic_text_detector.inference import TextDetector
            torch.set_num_threads(4)
            detector, _ = self.load_with_device('Text detector', lambda device: TextDetector(
                model_path=str(model_path), input_size=1024, device=device, act='leaky'))
            self.loaded['detector'] = detector
        return self.loaded['detector']

    def recognizer(self):
        if 'recognizer' not in self.loaded:
            model_path = self.weight_path('manga-ocr/pytorch_model.bin').parent
            from manga_ocr import MangaOcr
            import torch
            torch.set_num_threads(4)
            self.loaded['recognizer'] = MangaOcr(str(model_path))
        return self.loaded['recognizer']

    def ocr(self, request):
        import cv2
        from PIL import Image
        from mokuro import __version__
        from mokuro.utils import imread

        path = self.path(request.get('image_path'))
        try:
            if not path.is_file():
                raise WorkerError('PROTOCOL_ERROR', f'OCR input is not a regular file: {path}')
            image = imread(str(path))
        except (FileNotFoundError, IsADirectoryError, NotADirectoryError, PermissionError) as exc:
            raise WorkerError('PROTOCOL_ERROR', f'Cannot read OCR input: {path}') from exc
        except cv2.error as exc:
            if is_out_of_memory(exc):
                raise
            raise WorkerError('INVALID_IMAGE', f'Cannot decode OCR input: {path}') from exc
        if image is None:
            raise WorkerError('INVALID_IMAGE', f'Cannot decode OCR input: {path}')
        detector = self.detector()
        recognize = self.recognizer()
        if 'ocr' not in self.loaded:
            from mokuro.manga_page_ocr import MangaPageOcr
            self.loaded['ocr'] = MangaPageOcr(disable_ocr=True)
        engine = self.loaded['ocr']
        height, width = image.shape[:2]
        mask, refined, blocks = detect_page(detector, image, refine_mode=1, keep_undetected_mask=True)
        result = {'version': __version__, 'img_width': width, 'img_height': height, 'blocks': []}
        for block in blocks:
            polygons = block.lines_array()
            limit = engine.max_ratio_vert if block.vertical else engine.max_ratio_hor
            texts = []
            for index in range(len(polygons)):
                crops, _ = engine.split_into_chunks(image, refined, block, index, engine.text_height,
                                                    limit, engine.anchor_window)
                if block.vertical:
                    crops = [cv2.rotate(crop, cv2.ROTATE_90_CLOCKWISE) for crop in crops]
                text = ''.join(recognize(Image.fromarray(crop)) for crop in crops)
                if block.vertical and block.language == 'ja' and len(polygons) > 1 and len(crops) == 1:
                    text = confirm_clipped_voicing(image, mask, polygons[index], text, recognize)
                texts.append(text)
            coordinates = polygons.tolist()
            if len(polygons) == 1:
                recovered = recover_truncated_column(image, mask, blocks, block, polygons[0], texts[0], recognize)
                if recovered is not None:
                    text, rectangle = recovered
                    coordinates, texts = [rectangle], [text]
            result['blocks'].append({'box': [float(n) for n in block.xyxy], 'vertical': bool(block.vertical),
                                     'font_size': float(block.font_size), 'lines_coords': coordinates,
                                     'lines': texts})
        return result

    def restore(self, request):
        image = self.read_array(request.get('image'))
        mask = self.read_array(request.get('mask'))
        output = self.path(request.get('output'))
        if mask.ndim != 2 or image.shape[:2] != mask.shape:
            raise WorkerError('INVALID_IMAGE', 'Image and mask sizes differ or the mask is not grayscale')
        import cv2
        import numpy as np
        import torch
        if __package__:
            from .lama_inference import BoundedRGBConvolution
        else:
            from lama_inference import BoundedRGBConvolution
        torch.set_num_threads(4)
        if 'lama' not in self.loaded:
            model_path = str(self.weight_path('anime-manga-big-lama.pt'))
            self.loaded['lama'] = self.load_with_device('LaMa', lambda device: torch.jit.load(
                model_path, map_location=device).eval())
        model, device = self.loaded['lama']
        height, width = mask.shape
        rgb = cv2.cvtColor(image, cv2.COLOR_GRAY2RGB if image.ndim == 2 else cv2.COLOR_BGR2RGB)
        factor = min(1.0, 1024 / max(height, width))
        if factor < 1:
            size = (max(1, round(width*factor)), max(1, round(height*factor)))
            rgb = cv2.resize(rgb, size, interpolation=cv2.INTER_AREA)
            mask = cv2.resize(mask, size, interpolation=cv2.INTER_NEAREST)
        h, w = mask.shape
        rgb = cv2.copyMakeBorder(rgb, 0, (-h) % 8, 0, (-w) % 8, cv2.BORDER_REFLECT)
        mask = cv2.copyMakeBorder(mask, 0, (-h) % 8, 0, (-w) % 8, cv2.BORDER_CONSTANT)
        values = (torch.from_numpy(rgb.transpose(2, 0, 1).copy()).unsqueeze(0).float()/255).to(device)
        selection = torch.from_numpy((mask > 0).astype(np.float32)).unsqueeze(0).unsqueeze(0).to(device)
        with torch.inference_mode(), BoundedRGBConvolution():
            result = model(values, selection)[0].permute(1, 2, 0).cpu().numpy()
        result = np.clip(result[:h, :w]*255, 0, 255).astype(np.uint8)
        if factor < 1:
            result = cv2.resize(result, (width, height), interpolation=cv2.INTER_CUBIC)
        result = cv2.cvtColor(result, cv2.COLOR_RGB2GRAY if image.ndim == 2 else cv2.COLOR_RGB2BGR)
        return {'image': self.write_array(output, result)}

    def handle(self, request):
        operation = request.get('op')
        if operation in ('health', 'shutdown'):
            return {'protocol': PROTOCOL, 'loaded': sorted(self.loaded)}
        if operation == 'release':
            self.loaded.clear()
            gc.collect()
            if 'torch' in sys.modules and sys.modules['torch'].backends.mps.is_available():
                sys.modules['torch'].mps.empty_cache()
            return {'loaded': []}
        if operation == 'release_ocr':
            if 'ocr' in self.loaded or 'recognizer' in self.loaded:
                self.loaded.pop('ocr', None)
                self.loaded.pop('recognizer', None)
                gc.collect()
                if 'torch' in sys.modules and sys.modules['torch'].backends.mps.is_available():
                    sys.modules['torch'].mps.empty_cache()
            return {'loaded': sorted(self.loaded)}
        if operation == 'detect':
            image = self.read_array(request.get('image'))
            raw_output = self.path(request.get('raw_output'))
            refined_output = self.path(request.get('refined_output'))
            raw, refined, _ = detect_page(self.detector(), image, refine_mode=0, keep_undetected_mask=True)
            return {'raw': self.write_array(raw_output, raw), 'refined': self.write_array(refined_output, refined)}
        if operation == 'ocr':
            return self.ocr(request)
        if operation == 'ocr_crop':
            from PIL import Image
            crop = self.read_array(request.get('image'))
            if crop.ndim != 3:
                raise WorkerError('INVALID_IMAGE', 'An OCR crop must have three color channels')
            # Rust sends the selected source pixels in OpenCV BGR order.
            image = Image.fromarray(crop[:, :, ::-1])
            return {'source': self.recognizer()(image)}
        if operation == 'restore':
            return self.restore(request)
        raise WorkerError('PROTOCOL_ERROR', 'Unknown model operation')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--workspace', required=True)
    parser.add_argument('--weights', required=True)
    args = parser.parse_args()
    models = Models(args.workspace, args.weights)
    output = sys.stdout
    for line in sys.stdin:
        identifier = None
        operation = None
        try:
            if len(line) > 1024*1024:
                raise WorkerError('PROTOCOL_ERROR', 'Request exceeds protocol limit')
            try:
                request = json.loads(line)
            except (ValueError, RecursionError) as exc:
                raise WorkerError('PROTOCOL_ERROR', 'Request is not valid JSON') from exc
            if not isinstance(request, dict) or type(request.get('id')) is not int:
                raise WorkerError('PROTOCOL_ERROR', 'Request needs an integer id')
            identifier = request['id']
            operation = request.get('op')
            if type(request.get('protocol')) is not int or request['protocol'] != PROTOCOL:
                raise WorkerError('PROTOCOL_ERROR', 'Unsupported model protocol')
            if not isinstance(operation, str):
                raise WorkerError('PROTOCOL_ERROR', 'Request needs a string operation')
            with contextlib.redirect_stdout(sys.stderr):
                result = models.handle(request)
            reply = {'id': identifier, 'ok': True, 'result': result}
        except Exception as exc:
            traceback.print_exc()
            if isinstance(exc, WorkerError):
                code = exc.code
            else:
                code = 'OUT_OF_MEMORY' if is_out_of_memory(exc) else 'INFERENCE_FAILED'
            reply = {'id': identifier, 'ok': False, 'error': ERROR_SUMMARIES[code], 'error_code': code}
        output.write(json.dumps(reply, ensure_ascii=False)+'\n')
        output.flush()
        if operation == 'shutdown' and reply['ok']:
            break


if __name__ == '__main__':
    main()
