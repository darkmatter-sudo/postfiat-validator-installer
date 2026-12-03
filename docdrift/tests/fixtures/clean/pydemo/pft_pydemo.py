"""pft-pydemo: fixture argparse tool for docdrift tests (never run)."""

import argparse


def main() -> int:
    ap = argparse.ArgumentParser(prog="pft-pydemo")
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("scan")
    s.add_argument("--deep", action="store_true")
    sub.add_parser("version")
    ap.parse_args()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
