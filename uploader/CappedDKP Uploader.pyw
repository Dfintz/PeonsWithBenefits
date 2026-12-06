# SPDX-License-Identifier: Apache-2.0
"""Double-click this file to open the CappedDKP Uploader window without a console window."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import capped_dkp_uploader  # noqa: E402

sys.exit(capped_dkp_uploader.main())
