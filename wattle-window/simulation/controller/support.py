"""Import the exact shared development utilities in either source layout."""

import sys
from pathlib import Path

package_root = Path(__file__).resolve().parents[2]
utils_root = package_root / "utils"
if not utils_root.is_dir():
    utils_root = package_root.parent / "utils"
sys.path.insert(0, str(utils_root))
from controller import Pipe, digest, dump, require, sample, stop, wait
