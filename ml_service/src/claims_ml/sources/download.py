"""Download the HHS Medicaid Provider Spending file into ml_service/data/.

The file is large (3.07 GB as Parquet for the 2026-02-09 release), so:

- With no options it only reports the file's size and date; nothing is
  downloaded. Pass --yes to download.
- The download goes to a .part file and resumes from there if interrupted.
- The finished file must have exactly the size the server reported; its
  SHA-256 and the source details are written beside it in a .json manifest.

Usage:  uv run claims-ml-download          # size and date only
        uv run claims-ml-download --yes    # download
"""

import argparse
import hashlib
import json
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

# Linked from https://opendata.hhs.gov/datasets/medicaid-provider-spending
RELEASE = "2026-02-09"
URL = (
    "https://stopendataprod.blob.core.windows.net/datasets/medicaid-provider-spending/"
    f"{RELEASE}/dataset/medicaid-provider-spending.parquet"
)

DATA_DIR = Path(__file__).resolve().parents[3] / "data"
TARGET = DATA_DIR / "medicaid-provider-spending.parquet"
MANIFEST = TARGET.with_suffix(".json")

CHUNK = 8 * 1024 * 1024


def remote_info(url: str = URL) -> tuple[int, str]:
    """Size in bytes and Last-Modified of the remote file, from a HEAD request."""
    req = urllib.request.Request(url, method="HEAD")
    with urllib.request.urlopen(req, timeout=60) as resp:
        return int(resp.headers["Content-Length"]), resp.headers.get("Last-Modified", "")


def gb(n: int) -> str:
    return f"{n / 1e9:.2f} GB"


def download(url: str, target: Path, size: int) -> None:
    part = target.with_name(target.name + ".part")
    have = part.stat().st_size if part.exists() else 0
    if have > size:
        part.unlink()
        have = 0

    if have < size:
        req = urllib.request.Request(url)
        if have:
            # An explicit end byte: the server ignores an open-ended range.
            req.add_header("Range", f"bytes={have}-{size - 1}")
        with urllib.request.urlopen(req, timeout=120) as resp, part.open("ab") as out:
            if have and resp.status != 206:
                sys.exit("The server ignored the resume request; delete the .part file and retry.")
            done = have
            next_report = done + 250_000_000
            while chunk := resp.read(CHUNK):
                out.write(chunk)
                done += len(chunk)
                if done >= next_report:
                    print(f"  {gb(done)} of {gb(size)}", flush=True)
                    next_report += 250_000_000

    got = part.stat().st_size
    if got != size:
        sys.exit(f"Incomplete: {got} of {size} bytes. Run again to resume.")
    part.rename(target)


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(CHUNK):
            h.update(chunk)
    return h.hexdigest()


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--yes", action="store_true", help="download the file")
    args = parser.parse_args(argv)

    size, modified = remote_info()
    print(f"HHS Medicaid Provider Spending, release {RELEASE}")
    print(f"  {URL}")
    print(f"  {gb(size)} ({size:,} bytes), last modified {modified}")

    if TARGET.exists() and TARGET.stat().st_size == size:
        print(f"Already downloaded: {TARGET}")
        return
    if not args.yes:
        print("Nothing downloaded. Run again with --yes to download.")
        return

    DATA_DIR.mkdir(parents=True, exist_ok=True)
    print(f"Downloading to {TARGET} ...")
    download(URL, TARGET, size)
    print("Computing SHA-256 ...")
    MANIFEST.write_text(
        json.dumps(
            {
                "source": "https://opendata.hhs.gov/datasets/medicaid-provider-spending",
                "url": URL,
                "release": RELEASE,
                "bytes": size,
                "last_modified": modified,
                "sha256": sha256(TARGET),
                "downloaded_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            },
            indent=2,
        )
        + "\n"
    )
    print(f"Done. Manifest: {MANIFEST}")


if __name__ == "__main__":
    main()
