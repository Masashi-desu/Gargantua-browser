"""Run the packaging Cargo command without embedding the builder's home in Rust locations."""
import os
from pathlib import Path
import subprocess
import sys


def main():
    # Cargo's trim-paths profile option is not available on our minimum Rust.
    # Keep caller flags and pass paths containing spaces as single arguments.
    separator = "\x1f"
    flags = os.environ.get("CARGO_ENCODED_RUSTFLAGS")
    if flags is None:
        flags = separator.join(os.environ.get("RUSTFLAGS", "").split())
    home = Path.home()
    cargo = Path(os.environ.get("CARGO_HOME") or home / ".cargo")
    workspace = Path(__file__).resolve().parent.parent
    for path, label in [(home, "/build/home"), (cargo, "/build/cargo"), (workspace, "/build/src")]:
        # Cargo and rustc may use different path separators on Windows.
        for source in dict.fromkeys((str(path), path.as_posix(), str(path.resolve()), path.resolve().as_posix())):
            if separator in source:
                raise ValueError("Invalid build path")
            flags += (separator if flags else "") + f"--remap-path-prefix={source}={label}"
    env = dict(os.environ, CARGO_ENCODED_RUSTFLAGS=flags)
    return subprocess.call(sys.argv[1:], env=env)


if __name__ == "__main__":
    sys.exit(main())
