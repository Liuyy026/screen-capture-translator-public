from contextlib import redirect_stderr
from io import StringIO
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, call, patch

if __package__:
    from .model_worker import Models, confirm_clipped_voicing, detect_page, recover_truncated_column
else:
    from model_worker import Models, confirm_clipped_voicing, detect_page, recover_truncated_column


class ModelWorkerTests(unittest.TestCase):
    def test_detector_uses_mps_only_when_requested_and_available(self):
        from comic_text_detector import inference
        import torch

        cases = [
            (None, True, False, ['cpu']),
            ('mps', False, False, ['cpu']),
            ('mps', True, False, ['mps']),
            ('mps', True, True, ['mps', 'cpu']),
        ]
        for requested, available, fails, devices in cases:
            with self.subTest(requested=requested, available=available, fails=fails), \
                    tempfile.TemporaryDirectory() as directory, patch.dict(os.environ), \
                    patch.object(torch.backends.mps, 'is_available', return_value=available), \
                    patch.object(inference, 'TextDetector') as detector, redirect_stderr(StringIO()) as logs:
                os.environ.pop('KOMA_MODEL_DEVICE', None)
                if requested:
                    os.environ['KOMA_MODEL_DEVICE'] = requested
                weights = Path(directory).resolve()/'comictextdetector.pt'
                weights.touch()
                models = Models(directory, directory)
                if fails:
                    detector.side_effect = [RuntimeError('MPS initialization failed'), detector.return_value]
                self.assertIs(models.detector(), detector.return_value)
                self.assertIs(models.detector(), detector.return_value)
                self.assertEqual(detector.call_args_list, [call(model_path=str(weights), input_size=1024,
                                                                 device=device, act='leaky') for device in devices])
                self.assertEqual('retrying on CPU' in logs.getvalue(), fails)

    def test_lama_moves_inputs_to_the_device_where_initialization_succeeded(self):
        import numpy as np
        import torch

        for devices in [['mps'], ['mps', 'cpu']]:
            with self.subTest(devices=devices), tempfile.TemporaryDirectory() as directory, \
                    patch.dict(os.environ, {'KOMA_MODEL_DEVICE': 'mps'}), \
                    patch.object(torch.backends.mps, 'is_available', return_value=True), \
                    patch.object(torch.jit, 'load') as load, redirect_stderr(StringIO()):
                models = Models(directory, directory)
                image = np.full((8, 8, 3), [22, 66, 77], dtype=np.uint8)
                mask = np.full((8, 8), 255, dtype=np.uint8)
                model = Mock(side_effect=lambda image, mask: image)
                load.return_value.eval.return_value = model
                if devices[-1] == 'cpu':
                    load.side_effect = [RuntimeError('MPS initialization failed'), load.return_value]
                transfers = []

                def record_transfer(tensor, device):
                    transfers.append((tuple(tensor.shape), device))
                    return tensor

                with patch.object(torch.Tensor, 'to', record_transfer):
                    response = models.handle({'op': 'restore', 'output': 'result.bin',
                                              'image': models.write_array('image.bin', image),
                                              'mask': models.write_array('mask.bin', mask)})

                weights = str(Path(directory).resolve()/'anime-manga-big-lama.pt')
                self.assertEqual(load.call_args_list, [call(weights, map_location=device) for device in devices])
                self.assertEqual(transfers, [((1, 3, 8, 8), devices[-1]), ((1, 1, 8, 8), devices[-1])])
                np.testing.assert_array_equal(models.read_array(response['image']), image)

    def test_lama_rgb_bands_bound_workspace_and_preserve_full_width_convolution(self):
        import torch
        from torch.utils._python_dispatch import TorchDispatchMode
        if __package__:
            from .lama_inference import BoundedRGBConvolution
        else:
            from lama_inference import BoundedRGBConvolution

        shapes = []

        class ObserveConvolution(TorchDispatchMode):
            def __torch_dispatch__(self, func, types, args=(), kwargs=None):
                if func in (torch.ops.aten.convolution.default, torch.ops.aten._convolution.default):
                    shapes.append(tuple(args[0].shape[-2:]))
                return func(*args, **(kwargs or {}))

        generator = torch.Generator().manual_seed(6)
        image = torch.randn((1, 64, 78, 94), generator=generator)
        kernel = torch.randn((3, 64, 7, 7), generator=generator)
        bias = torch.randn((3,), generator=generator)
        args = (image, kernel, bias, [1, 1], [0, 0], [1, 1], False, [0, 0], 1)
        for convolution, flags in [(torch.ops.aten.convolution.default, ()),
                                   (torch.ops.aten._convolution.default, (False, False, True, True))]:
            with self.subTest(operator=str(convolution)), torch.inference_mode():
                shapes.clear()
                expected = convolution(*args, *flags)
                with ObserveConvolution(), BoundedRGBConvolution():
                    actual = convolution(*args, *flags)
                self.assertEqual(shapes, [(38, 94), (38, 94), (14, 94)])
                self.assertTrue(torch.equal(actual.view(torch.int32), expected.view(torch.int32)))

    def test_only_heavy_detector_reduction_resizes_with_area(self):
        import cv2
        import numpy as np
        from comic_text_detector import inference

        class Detector:
            input_size = (32, 32)

            def __call__(self, image, **options):
                return image, inference.preprocess_img(image, input_size=self.input_size), options

        detector = Detector()
        preprocess = Mock(side_effect=lambda image, **_: (image, (1, 1), 8, 0))
        with patch.object(inference, 'preprocess_img', preprocess):
            moderate = np.zeros((56, 42, 3), dtype=np.uint8)
            _, (values, _, _, _), _ = detect_page(detector, moderate)
            self.assertIs(values, moderate)

            large = np.random.default_rng(5).integers(0, 255, (120, 90, 3), dtype=np.uint8)
            image, (values, ratio, pad_width, pad_height), options = detect_page(detector, large, refine_mode=0)
            self.assertIs(image, large)
            self.assertEqual(options, {'refine_mode': 0})
            np.testing.assert_array_equal(values, cv2.resize(large, (24, 32), interpolation=cv2.INTER_AREA))
            self.assertEqual((ratio, pad_width, pad_height), ((32 / 120, 32 / 120), 8, 0))
            self.assertIs(inference.preprocess_img, preprocess)

            preprocess.side_effect = RuntimeError('preprocessing failed')
            with self.assertRaisesRegex(RuntimeError, 'preprocessing failed'):
                detect_page(detector, large)
            self.assertIs(inference.preprocess_img, preprocess)

    def test_truncated_column_needs_uncovered_ink_and_crop_agreement(self):
        import numpy as np

        block = SimpleNamespace(language='ja', vertical=True, xyxy=[10, 10, 50, 90], font_size=15)
        line = np.array([[13, 18], [27, 18], [27, 47], [13, 47]])
        image = np.full((100, 60, 3), 255, dtype=np.uint8)
        mask = np.zeros((100, 60), dtype=np.uint8)
        mask[18:47, 18:23] = 200
        recognize = Mock(side_effect=['実際の見本文字！', '実際の見本文字'])
        self.assertIsNone(recover_truncated_column(image, mask, [block], block, line, '見本', recognize))
        recognize.assert_not_called()

        mask[15:83, 36:40] = 200
        assigned = SimpleNamespace(xyxy=[34, 15, 42, 83], lines_array=lambda dtype: np.array(
            [[[34, 15], [42, 15], [42, 83], [34, 83]]], dtype=dtype))
        self.assertIsNone(recover_truncated_column(image, mask, [block, assigned], block, line, '見本', recognize))
        recognize.assert_not_called()

        edge = SimpleNamespace(xyxy=[49, 15, 59, 83], lines_array=lambda dtype: np.array(
            [[[49, 15], [59, 15], [59, 83], [49, 83]]], dtype=dtype))
        recovered = recover_truncated_column(image, mask, [block, edge], block, line, '見本', recognize)
        self.assertEqual(recovered, ('実際の見本文字！', [[10, 10], [50, 10], [50, 90], [10, 90]]))
        self.assertEqual([call.args[0].size for call in recognize.call_args_list], [(40, 80), (42, 82)])
        disagree = Mock(side_effect=['実際の見本文字！', '実物の見本文字！'])
        self.assertIsNone(recover_truncated_column(image, mask, [block], block, line, '見本', disagree))

        complete = np.array([[10, 10], [40, 10], [40, 90], [10, 90]])
        no_retry = Mock()
        self.assertIsNone(recover_truncated_column(image, mask, [block], block, complete, '見本', no_retry))
        no_retry.assert_not_called()

    def test_first_kana_voicing_only_changes_with_a_clipped_stroke(self):
        import numpy as np

        image = np.full((100, 70, 3), 255, dtype=np.uint8)
        mask = np.zeros((100, 70), dtype=np.uint8)
        line = np.array([[10, 20], [40, 20], [40, 85], [10, 85]])
        recognize = Mock(return_value='カラス')
        self.assertEqual(confirm_clipped_voicing(image, mask, line, 'ガラス', recognize), 'ガラス')
        recognize.assert_not_called()

        mask[16:22, 24:26] = 200
        disagree = Mock(side_effect=['カラス', 'ガラス'])
        self.assertEqual(confirm_clipped_voicing(image, mask, line, 'ガラス', disagree), 'ガラス')
        different_text = Mock(return_value='カタス')
        self.assertEqual(confirm_clipped_voicing(image, mask, line, 'ガラス', different_text), 'ガラス')
        self.assertEqual(confirm_clipped_voicing(image, mask, line, 'ガラス', recognize), 'カラス')
        self.assertEqual(line[:, 1].tolist(), [18, 18, 85, 85])

    def test_crop_calls_recognizer_directly_and_releases_it(self):
        import numpy as np
        with tempfile.TemporaryDirectory() as directory:
            models = Models(directory, directory)
            seen = []
            def recognize(image):
                seen.append((image.size, image.getpixel((0, 0))))
                return 'ケーキも'
            models.loaded['recognizer'] = recognize
            crop = np.full((10, 4, 3), [22, 66, 77], dtype=np.uint8)
            encoded = models.write_array('job/crop.bin', crop)
            self.assertEqual(models.handle({'op': 'ocr_crop', 'image': encoded}), {'source': 'ケーキも'})
            self.assertEqual(seen, [((4, 10), (77, 66, 22))])
            self.assertEqual(set(models.loaded), {'recognizer'})
            self.assertEqual(models.handle({'op': 'release_ocr'}), {'loaded': []})

    def test_protocol_recovers_from_bad_request_and_shuts_down(self):
        with tempfile.TemporaryDirectory() as directory:
            requests = '\n'.join([
                '{bad json',
                json.dumps({'protocol': 99, 'id': 1, 'op': 'health'}),
                json.dumps({'protocol': 1, 'id': 2, 'op': 'health'}),
                json.dumps({'protocol': 1, 'id': 3, 'op': 'shutdown'}),
            ])+'\n'
            process = subprocess.run([sys.executable, str(Path(__file__).with_name('model_worker.py')),
                                      '--workspace', directory, '--weights', directory],
                                     input=requests, text=True, capture_output=True, timeout=10, check=True)
            replies = [json.loads(line) for line in process.stdout.splitlines()]
            self.assertEqual([r['ok'] for r in replies], [False, False, True, True])
            self.assertEqual(replies[2]['result'], {'protocol': 1, 'loaded': []})
            self.assertEqual(replies[3]['id'], 3)

    def test_array_roundtrip_and_path_boundary(self):
        import numpy as np
        with tempfile.TemporaryDirectory() as directory:
            models = Models(directory, directory)
            expected = np.arange(36, dtype=np.uint8).reshape(3, 4, 3)
            encoded = models.write_array('job/image.bin', expected)
            np.testing.assert_array_equal(models.read_array(encoded), expected)
            with self.assertRaises(FileExistsError):
                models.write_array('job/image.bin', expected)
            with self.assertRaises(ValueError):
                models.path('../escape.bin')
            with self.assertRaises(ValueError):
                models.read_array({'path': encoded['path'], 'shape': [1, 2, 3]})
            with self.assertRaises(ValueError):
                models.read_array({'path': encoded['path'], 'shape': [3, 4, 4]})


if __name__ == '__main__':
    unittest.main()
