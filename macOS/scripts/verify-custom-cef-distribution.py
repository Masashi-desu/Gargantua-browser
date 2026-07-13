#!/usr/bin/env python3
import argparse
import pathlib

from custom_cef_tools import ValidationError, validate_static_distribution


parser = argparse.ArgumentParser(
    description="Verify architecture and private ABI exports in a custom CEF distribution."
)
parser.add_argument("distribution_root", type=pathlib.Path)
parser.add_argument("--architecture", required=True, choices=("arm64", "x86_64"))
arguments = parser.parse_args()

try:
    distribution, _ = validate_static_distribution(
        arguments.distribution_root, arguments.architecture
    )
except (OSError, KeyError, ValidationError) as error:
    raise SystemExit(f"custom CEF distribution is invalid: {error}") from error

print(f"custom CEF distribution is valid: {distribution.name}, {arguments.architecture}")
