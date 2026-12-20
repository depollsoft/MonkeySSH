#!/usr/bin/env python3

from __future__ import annotations

from store_media import ROOT, _parse_variant_args, validate_metadata_text_file

METADATA_DIRS = {
    'production': ROOT / 'ios/fastlane/metadata-production',
    'private': ROOT / 'ios/fastlane/metadata-private',
}
TEXT_LIMITS = {
    'name.txt': 30,
    'subtitle.txt': 30,
    'keywords.txt': 100,
    'description.txt': 4000,
    'release_notes.txt': 4000,
}
ROOT_TEXT_LIMITS = {
    'primary_category.txt': 64,
    'copyright.txt': 64,
}
REVIEW_INFORMATION_TEXT_LIMITS = {
    'notes.txt': 4000,
}


def _validate_variant(variant: str) -> None:
    metadata_dir = METADATA_DIRS[variant]
    locale_dir = metadata_dir / 'en-US'
    if not locale_dir.exists():
        raise FileNotFoundError(f'Missing locale directory for {variant}: {locale_dir}')

    for directory, limits in (
        (locale_dir, TEXT_LIMITS),
        (metadata_dir, ROOT_TEXT_LIMITS),
        (metadata_dir / 'review_information', REVIEW_INFORMATION_TEXT_LIMITS),
    ):
        for file_name, max_length in limits.items():
            validate_metadata_text_file(
                directory / file_name,
                max_length,
                store_name='the App Store',
            )


def main() -> None:
    args = _parse_variant_args('Validate App Store metadata length limits.')
    variants = METADATA_DIRS.keys() if args.variant == 'both' else (args.variant,)
    for variant in variants:
        _validate_variant(variant)


if __name__ == '__main__':
    main()
