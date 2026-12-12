"""Generate/check Swift target ranges from the shared Rust engine contract."""
import argparse
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
RUST = ROOT / "crates/mastering-core/src/types.rs"
SWIFT = ROOT / "mobile/ios/AudioMasterRemote/AnalysisPresentation.swift"
START = "    // BEGIN GENERATED CORE RANGES\n"
END = "    // END GENERATED CORE RANGES"
consts = dict(re.findall(r"^pub const ([A-Z_]+): f64 = (-?\d+\.\d+);$", RUST.read_text(), re.M))
mapping = {
    "targetRange": ("TARGET_LUFS_MIN", "TARGET_LUFS_MAX"),
    "relativeRange": ("ALBUM_RELATIVE_OFFSET_MIN", "ALBUM_RELATIVE_OFFSET_MAX"),
    "manualRange": ("ALBUM_MANUAL_OFFSET_MIN", "ALBUM_MANUAL_OFFSET_MAX"),
}
generated = START + "".join(
    f"    static let {name} = {consts[lo]} ... {consts[hi]}\n"
    for name, (lo, hi) in mapping.items()
) + END
parser = argparse.ArgumentParser()
parser.add_argument("--write", action="store_true")
args = parser.parse_args()
source = SWIFT.read_text()
start = source.index(START)
end = source.index(END, start) + len(END)
if args.write:
    SWIFT.write_text(source[:start] + generated + source[end:])
elif source[start:end] != generated:
    raise SystemExit("Swift mastering ranges differ from Rust; run check-mastering-contract.py --write")
print("Mastering target ranges match the Rust desktop/CLI core.")
