#!/usr/bin/env python3
import argparse
import pathlib

from custom_cef_tools import (
    ValidationError,
    load_object,
    validate_conformance_receipt,
    validate_conformance_receipt_data,
)


parser = argparse.ArgumentParser(
    description="Verify a runtime conformance receipt against a custom CEF distribution."
)
parser.add_argument("distribution_root", type=pathlib.Path)
parser.add_argument("--architecture", required=True, choices=("arm64", "x86_64"))
receipt_source = parser.add_mutually_exclusive_group(required=True)
receipt_source.add_argument("--receipt", type=pathlib.Path)
receipt_source.add_argument(
    "--manifest",
    type=pathlib.Path,
    help="Read the selected architecture receipt from a custom cef.version.json",
)
arguments = parser.parse_args()

try:
    if arguments.manifest is not None:
        manifest = load_object(arguments.manifest.resolve(strict=True))
        if manifest.get("distribution") != "gargantua-custom":
            raise ValidationError("manifest distribution must be gargantua-custom")
        try:
            receipt = manifest["platforms"][arguments.architecture]["conformance"]
        except (KeyError, TypeError) as error:
            raise ValidationError(
                "manifest does not contain the selected architecture receipt"
            ) from error
        if not isinstance(receipt, dict):
            raise ValidationError("manifest conformance receipt must be an object")
        distribution, _, _ = validate_conformance_receipt_data(
            arguments.distribution_root, arguments.architecture, receipt
        )
    else:
        distribution, _, _ = validate_conformance_receipt(
            arguments.distribution_root, arguments.architecture, arguments.receipt
        )
except (OSError, KeyError, TypeError, ValidationError) as error:
    raise SystemExit(f"custom CEF conformance is invalid: {error}") from error

print(f"custom CEF conformance is valid: {distribution.name}, {arguments.architecture}")
