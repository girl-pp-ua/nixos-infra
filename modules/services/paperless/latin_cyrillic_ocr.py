"""OCRmyPDF's RapidOCR engine, reading each line as Latin or Cyrillic script."""

from dataclasses import replace

from ocrmypdf import hookimpl
from ocrmypdf.builtin_plugins.rapidocr_ocr import RapidOcrEngine, _engine_config
from ocrmypdf.rapidocr.engine import _get_engine
from ocrmypdf.rapidocr.languages import rec_model_for_languages


MIN_SCORE = 0.5


def _is_cyrillic(text):
    letters = [c for c in text if c.isalpha()]
    return sum("\u0400" <= c <= "\u04ff" for c in letters) * 2 > len(letters)


class _LineRecognizer:
    def __init__(self, latin, cyrillic):
        self.latin = latin
        self.cyrillic = cyrillic

    def __call__(self, args):
        out = self.latin(args)
        other = self.cyrillic(args)
        if not out.txts or not other.txts:
            return out
        use_other = [
            _is_cyrillic(text) and score >= MIN_SCORE
            for text, score in zip(other.txts, other.scores)
        ]
        for field in ("txts", "scores", "word_results"):
            pairs = zip(use_other, getattr(out, field), getattr(other, field))
            setattr(out, field, tuple(b if use else a for use, a, b in pairs))
        return out


def _prepare(options):
    """Give this thread's engine the second recognition model."""
    config = _engine_config(options)
    engine = _get_engine(config)
    latin = engine._load_rec_model()
    if not isinstance(latin, _LineRecognizer):
        cyrillic = _get_engine(replace(config, rec=rec_model_for_languages(["bul"])))
        engine.text_rec = _LineRecognizer(latin, cyrillic._load_rec_model())


class LatinCyrillicEngine(RapidOcrEngine):
    @staticmethod
    def get_orientation(input_file, options):
        _prepare(options)
        return RapidOcrEngine.get_orientation(input_file, options)

    @classmethod
    def generate_ocr(cls, input_file, options, page_number=0):
        _prepare(options)
        return super().generate_ocr(input_file, options, page_number)


@hookimpl
def get_ocr_engine(options):
    if options is not None and options.ocr_engine == "rapidocr":
        return LatinCyrillicEngine()
    return None
