from contextlib import redirect_stderr, redirect_stdout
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
    from .model_worker import Models, WorkerError, confirm_clipped_voicing, detect_page, main, recover_truncated_column
else:
    from model_worker import Models, WorkerError, confirm_clipped_voicing, detect_page, main, recover_truncated_column


class ModelWorkerTests(unittest.TestCase):
    def run_worker(self, directory, requests, *, weights=None):
        process = subprocess.run([sys.executable, str(Path(__file__).with_name('model_worker.py')),
                                  '--workspace', directory, '--weights', weights or directory],
                                 input=''.join((line if isinstance(line, str) else json.dumps(line)) + '\n'
                                               for line in requests),
                                 text=True, capture_output=True, timeout=15, check=True)
        return process, [json.loads(line) for line in process.stdout.splitlines()]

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
                self.assertEqual('Traceback (most recent call last)' in logs.getvalue(), fails)

    def test_lama_moves_inputs_to_the_device_where_initialization_succeeded(self):
        import numpy as np
        import torch

        for devices in [['mps'], ['mps', 'cpu']]:
            with self.subTest(devices=devices), tempfile.TemporaryDirectory() as directory, \
                    patch.dict(os.environ, {'KOMA_MODEL_DEVICE': 'mps'}), \
                    patch.object(torch.backends.mps, 'is_available', return_value=True), \
                    patch.object(torch.jit, 'load') as load, redirect_stderr(StringIO()):
                models = Models(directory, directory)
                (Path(directory)/'anime-manga-big-lama.pt').touch()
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
            private_path = '/private/unintended-request-id'
            process, replies = self.run_worker(directory, [
                '{bad json',
                [],
                {'protocol': 1, 'id': private_path, 'op': 'shutdown'},
                {'protocol': 99, 'id': 1, 'op': 'health'},
                {'protocol': 1, 'id': 2, 'op': 'unknown'},
                {'protocol': 1, 'id': 3},
                {'protocol': 1, 'id': 4, 'op': ['health']},
                {'protocol': 1, 'id': 5, 'op': 'health'},
                {'protocol': 1, 'id': 6, 'op': 'shutdown'},
            ])
            self.assertEqual([r['ok'] for r in replies], [False] * 7 + [True, True])
            self.assertEqual([r['id'] for r in replies], [None, None, None, 1, 2, 3, 4, 5, 6])
            self.assertEqual([r['error_code'] for r in replies[:7]], ['PROTOCOL_ERROR'] * 7)
            self.assertEqual(replies[0]['error'], 'The model worker request is invalid.')
            self.assertEqual(replies[7]['result'], {'protocol': 1, 'loaded': []})
            self.assertNotIn(private_path, process.stdout)
            self.assertIn('Traceback (most recent call last)', process.stderr)
            self.assertIn('JSONDecodeError', process.stderr)

    def test_bad_images_paths_and_missing_weights_have_distinct_responses(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory)
            (workspace/'valid.raw').write_bytes(bytes(12))
            (workspace/'mask.raw').write_bytes(bytes(4))
            (workspace/'empty.png').touch()
            (workspace/'corrupt.png').write_bytes(b'not a PNG')
            private_path = '/private/reference-image.png'
            rgb = {'path': 'valid.raw', 'shape': [2, 2, 3]}
            mask = {'path': 'mask.raw', 'shape': [2, 2]}
            cases = [
                ({'op': 'ocr_crop'}, 'PROTOCOL_ERROR'),
                ({'op': 'ocr', 'image_path': private_path}, 'PROTOCOL_ERROR'),
                ({'op': 'ocr', 'image_path': 'missing.png'}, 'PROTOCOL_ERROR'),
                ({'op': 'ocr', 'image_path': 'empty.png'}, 'INVALID_IMAGE'),
                ({'op': 'ocr', 'image_path': 'corrupt.png'}, 'INVALID_IMAGE'),
                ({'op': 'ocr_crop', 'image': {**rgb, 'path': 'missing.raw'}}, 'PROTOCOL_ERROR'),
                ({'op': 'ocr_crop', 'image': {**rgb, 'shape': [2, 2, 4]}}, 'INVALID_IMAGE'),
                ({'op': 'ocr_crop', 'image': {**rgb, 'shape': [3, 3, 3]}}, 'INVALID_IMAGE'),
                ({'op': 'ocr_crop', 'image': {**rgb, 'shape': [16384, 16384, 3]}}, 'ARRAY_LIMIT_EXCEEDED'),
                ({'op': 'ocr_crop', 'image': {**rgb, 'shape': [10**2250, 10**2250]}}, 'ARRAY_LIMIT_EXCEEDED'),
                ({'op': 'restore', 'image': rgb, 'mask': rgb, 'output': 'out.raw'}, 'INVALID_IMAGE'),
                ({'op': 'detect', 'image': rgb, 'raw_output': private_path, 'refined_output': 'mask.bin'},
                 'PROTOCOL_ERROR'),
                ({'op': 'detect', 'image': rgb, 'raw_output': 'raw.bin', 'refined_output': 'mask.bin'},
                 'MISSING_WEIGHTS'),
                ({'op': 'ocr_crop', 'image': rgb}, 'MISSING_WEIGHTS'),
                ({'op': 'restore', 'image': rgb, 'mask': mask, 'output': 'out.raw'}, 'MISSING_WEIGHTS'),
            ]
            process, replies = self.run_worker(directory, [
                {'protocol': 1, 'id': index, **request} for index, (request, _) in enumerate(cases)
            ], weights=workspace/'private-weights')
            self.assertEqual([r['error_code'] for r in replies], [code for _, code in cases])
            self.assertEqual(len({r['error'] for r in replies}), 4)
            self.assertNotIn(private_path, process.stdout)
            self.assertNotIn('private-weights', process.stdout)
            self.assertIn(private_path, process.stderr)
            for name in ('comictextdetector.pt', 'pytorch_model.bin', 'anime-manga-big-lama.pt'):
                self.assertIn(name, process.stderr)

    def test_runtime_exceptions_return_safe_summaries_and_log_tracebacks(self):
        import torch

        private_path = '/private/model-runtime-details'
        errors = [MemoryError(private_path), torch.OutOfMemoryError(private_path),
                  RuntimeError(f'MPS backend out of memory: {private_path}'),
                  FileNotFoundError(private_path), KeyError(private_path)]
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(StringIO()) as stdout, \
                redirect_stderr(StringIO()) as stderr, patch.object(Models, 'handle', side_effect=errors), \
                patch.object(sys, 'stdin', [json.dumps({'protocol': 1, 'id': i, 'op': 'ocr'})
                                            for i in range(len(errors))]), \
                patch.object(sys, 'argv', ['model_worker.py', '--workspace', directory, '--weights', directory]):
            main()

        replies = [json.loads(line) for line in stdout.getvalue().splitlines()]
        self.assertEqual([r['error_code'] for r in replies], ['OUT_OF_MEMORY'] * 3 + ['INFERENCE_FAILED'] * 2)
        self.assertEqual(replies[-1]['error'], 'Model inference failed.')
        self.assertNotIn(private_path, stdout.getvalue())
        self.assertEqual(stderr.getvalue().count('Traceback (most recent call last)'), len(errors))
        self.assertIn(private_path, stderr.getvalue())

    def test_array_roundtrip_and_path_boundary(self):
        import numpy as np
        with tempfile.TemporaryDirectory() as directory:
            models = Models(directory, directory)
            expected = np.arange(36, dtype=np.uint8).reshape(3, 4, 3)
            encoded = models.write_array('job/image.bin', expected)
            np.testing.assert_array_equal(models.read_array(encoded), expected)
            with self.assertRaises(WorkerError) as error:
                models.write_array('job/image.bin', expected)
            self.assertEqual(error.exception.code, 'PROTOCOL_ERROR')
            with self.assertRaises(ValueError):
                models.path('../escape.bin')
            with self.assertRaises(ValueError):
                models.read_array({'path': encoded['path'], 'shape': [1, 2, 3]})
            with self.assertRaises(ValueError):
                models.read_array({'path': encoded['path'], 'shape': [3, 4, 4]})


if __name__ == '__main__':
    unittest.main()
