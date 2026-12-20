#!/usr/bin/env python3

from __future__ import annotations

from pathlib import Path

from store_media import ROOT, _parse_variant_args, validate_metadata_text_file

METADATA_DIRS = {
    'production': ROOT / 'android/fastlane/metadata-production/android',
    'private': ROOT / 'android/fastlane/metadata-private/android',
}
TEXT_LIMITS = {
    'title.txt': 30,
    'short_description.txt': 80,
    'full_description.txt': 4000,
}


def _validate_locale(variant: str, locale_dir: Path) -> None:
    for file_name, max_length in TEXT_LIMITS.items():
        validate_metadata_text_file(
            locale_dir / file_name,
            max_length,
            store_name='Google Play',
            missing_label=variant,
        )


def _validate_variant(variant: str) -> None:
    metadata_dir = METADATA_DIRS[variant]
    if not metadata_dir.exists():
        raise FileNotFoundError(f'Missing metadata directory for {variant}: {metadata_dir}')

    locale_dirs = sorted(path for path in metadata_dir.iterdir() if path.is_dir())
    if not locale_dirs:
        raise FileNotFoundError(
            f'Missing locale directories for {variant}: expected at least one under {metadata_dir}',
        )

    for locale_dir in locale_dirs:
        _validate_locale(variant, locale_dir)


def main() -> None:
    args = _parse_variant_args('Validate Android Play Store metadata length limits.')
    variants = METADATA_DIRS.keys() if args.variant == 'both' else (args.variant,)
    for variant in variants:
        _validate_variant(variant)


if __name__ == '__main__':
    main()
