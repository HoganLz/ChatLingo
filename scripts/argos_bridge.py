#!/usr/bin/env python3
"""Offline Argos Translate bridge for ChatLingo (bundled runtime compatible).

Usage:
  argos_bridge.py check
  argos_bridge.py translate <source_code> <target_code>   (reads UTF-8 text from stdin)
  argos_bridge.py install <source_code> <target_code>     (streams JSON progress lines)
"""
import json
import os
import re
import sys
from typing import List, Tuple

# Ensure Intel macOS stability; we perform explicit sentence/clause segmentation in Python
# so Argos/MINISBD never silently drops trailing Chinese clauses.
os.environ.setdefault("KMP_DUPLICATE_LIB_OK", "TRUE")
os.environ.setdefault("OMP_NUM_THREADS", "1")
os.environ.setdefault("ARGOS_CHUNK_TYPE", "NONE")


def _split_long_sentence(sentence: str, max_cjk_chars: int = 110, max_latin_chars: int = 300) -> List[str]:
    """Splits an overly long sentence on clause punctuation without breaking words, numbers, or punctuation."""
    cjk_count = sum(1 for ch in sentence if "\u4e00" <= ch <= "\u9fff")
    limit = max_cjk_chars if cjk_count >= 12 else max_latin_chars
    if len(sentence) <= limit:
        return [sentence]

    # Split after Chinese/English clause separators (avoid splitting inside numeric commas like 25,000)
    clause_pattern = re.compile(r"(?<=[，；：、])|(?<=,(?!\d))|(?<=;(?!\S))")
    raw_parts = [p for p in clause_pattern.split(sentence) if p]
    if len(raw_parts) <= 1:
        return [sentence]

    chunks: List[str] = []
    buf = ""
    for part in raw_parts:
        if buf and len(buf) + len(part) > limit:
            chunks.append(buf.strip())
            buf = part
        else:
            buf += part
    if buf.strip():
        chunks.append(buf.strip())
    return chunks if chunks else [sentence]


def segment_paragraph(paragraph: str) -> List[str]:
    """Splits a paragraph into ordered sentences/clauses preserving all punctuation, numbers, and decimals."""
    stripped = paragraph.strip()
    if not stripped:
        return []

    # Sentence boundaries: CJK end punctuation (。！？；…), or Latin [.!?] followed by whitespace/end (not decimal digits like 3.14)
    sent_pattern = re.compile(r"(?<=[。！？；…])|(?<=(?<!\d)[.!?])(?=\s+|$)")
    raw_sentences = [s.strip() for s in sent_pattern.split(stripped) if s and s.strip()]
    if not raw_sentences:
        return [stripped]

    segments: List[str] = []
    for sent in raw_sentences:
        segments.extend(_split_long_sentence(sent))
    return segments


def translate_structured_text(translation, text: str, dst_code: str) -> Tuple[bool, dict]:
    """Translates full text paragraph-by-paragraph and sentence-by-sentence with per-segment retry & completeness check."""
    original_len = len(text)
    paragraphs = text.split("\n")
    total_segments = 0
    translated_segments = 0
    out_paragraphs: List[str] = []

    for para in paragraphs:
        if not para.strip():
            out_paragraphs.append("")
            continue

        segs = segment_paragraph(para)
        total_segments += len(segs)
        translated_para_parts: List[str] = []

        for seg in segs:
            seg_out = ""
            last_err = None
            for _attempt in range(2):  # 1 initial try + 1 retry on failure/empty
                try:
                    candidate = (translation.translate(seg) or "").strip()
                    if candidate:
                        seg_out = candidate
                        break
                except Exception as exc:
                    last_err = str(exc)

            if not seg_out:
                return False, {
                    "ok": False,
                    "error_code": "incomplete_translation",
                    "error": f"Segment translation failed after retry ({translated_segments}/{total_segments}): {last_err or 'empty output'}",
                    "original_text_length": original_len,
                    "translation_input_length": len(text.strip()),
                    "translation_output_length": 0,
                    "sentence_count": total_segments,
                    "translated_sentence_count": translated_segments,
                    "all_segments_succeeded": False,
                }

            translated_segments += 1
            translated_para_parts.append(seg_out)

        # Join sentences cleanly (space for Latin/English outputs, compact join for CJK outputs)
        joiner = "" if dst_code.startswith("zh") else " "
        out_paragraphs.append(joiner.join(translated_para_parts))

    merged = "\n".join(out_paragraphs).strip()
    if not merged or translated_segments != total_segments:
        return False, {
            "ok": False,
            "error_code": "incomplete_translation",
            "error": f"Incomplete translation: {translated_segments}/{total_segments} segments translated",
            "original_text_length": original_len,
            "translation_input_length": len(text.strip()),
            "translation_output_length": len(merged),
            "sentence_count": total_segments,
            "translated_sentence_count": translated_segments,
            "all_segments_succeeded": False,
        }

    return True, {
        "ok": True,
        "translated_text": merged,
        "original_text_length": original_len,
        "translation_input_length": len(text.strip()),
        "translation_output_length": len(merged),
        "sentence_count": total_segments,
        "translated_sentence_count": translated_segments,
        "all_segments_succeeded": True,
    }


def emit_line(payload: dict) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def output(payload: dict, code: int = 0) -> None:
    emit_line(payload)
    sys.exit(code)


def main() -> None:
    if len(sys.argv) < 2:
        output({"ok": False, "error": "missing command"}, 1)

    cmd = sys.argv[1]

    try:
        import argostranslate.package as argos_package
        import argostranslate.translate as argos_translate
    except ImportError:
        output(
            {
                "ok": False,
                "error_code": "not_installed",
                "error": "Bundled argostranslate package is missing in this runtime.",
            },
            0,
        )

    if cmd == "install":
        if len(sys.argv) < 4:
            output({"ok": False, "error": "usage: install <src> <dst>"}, 1)
        src_code = sys.argv[2]
        dst_code = sys.argv[3]
        try:
            emit_line({"progress": 0.15, "stage": "正在更新模型索引..."})
            argos_package.update_package_index()
            available = argos_package.get_available_packages()
            pkg = next(
                (p for p in available if p.from_code == src_code and p.to_code == dst_code),
                None,
            )
            if pkg is None:
                output(
                    {
                        "ok": False,
                        "error_code": "missing_model",
                        "error": f"No downloadable Argos model for {src_code} -> {dst_code}",
                    },
                    0,
                )
            emit_line({"progress": 0.45, "stage": f"正在下载 {src_code}→{dst_code} 模型..."})
            downloaded_path = pkg.download()
            emit_line({"progress": 0.85, "stage": "正在解压并安装模型..."})
            argos_package.install_from_path(downloaded_path)
            emit_line({"progress": 1.0, "stage": "安装完成"})
            output({"ok": True, "installed": [src_code, dst_code]}, 0)
        except Exception as exc:
            output({"ok": False, "error": f"模型下载或安装失败: {exc}"}, 0)

    installed_languages = argos_translate.get_installed_languages()
    pairs = []
    for src in installed_languages:
        for dst in installed_languages:
            if src.code != dst.code and src.get_translation(dst) is not None:
                pairs.append([src.code, dst.code])

    if cmd == "check":
        output(
            {
                "ok": True,
                "installed_languages": [lang.code for lang in installed_languages],
                "pairs": pairs,
            },
            0,
        )

    if cmd == "translate":
        if len(sys.argv) < 4:
            output({"ok": False, "error": "usage: translate <src> <dst>"}, 1)
        src_code = sys.argv[2]
        dst_code = sys.argv[3]
        text = sys.stdin.read()
        if not text.strip():
            output({"ok": False, "error_code": "empty_input", "error": "empty input"}, 0)

        src_lang = next((l for l in installed_languages if l.code == src_code), None)
        dst_lang = next((l for l in installed_languages if l.code == dst_code), None)
        if src_lang is None or dst_lang is None:
            output(
                {
                    "ok": False,
                    "error_code": "missing_model",
                    "error": f"No installed Argos model for {src_code} -> {dst_code}. Installed pairs: {pairs}",
                },
                0,
            )

        translation = src_lang.get_translation(dst_lang)
        if translation is None:
            output(
                {
                    "ok": False,
                    "error_code": "missing_model",
                    "error": f"No direct Argos translation model for {src_code} -> {dst_code}. Installed pairs: {pairs}",
                },
                0,
            )

        ok, payload = translate_structured_text(translation, text, dst_code)
        output(payload, 0)

    output({"ok": False, "error": f"unknown command: {cmd}"}, 1)


if __name__ == "__main__":
    main()
