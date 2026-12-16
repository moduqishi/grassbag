# SPDX-License-Identifier: MIT
"""Verify that iPhoneOS can be selected without a successful simulator job."""
import json
from pathlib import Path
import re
import unittest

WORKFLOW = Path(__file__).resolve().parents[2] / ".github/workflows/ios-runtime-qa.yml"


class DeviceMatrix(unittest.TestCase):
    def test_default_and_opt_in_matrix(self):
        spec = WORKFLOW.read_text()
        for name in ("device_link", "device_only"):
            self.assertRegex(spec, rf"(?m)^      {name}:\n        description: [^\n]+\n"
                                   r"        type: boolean\n        required: true\n        default: false$")

        # GitHub Actions uses the first truthy value in the && / || chain.
        # Keep the device-only input first, including when both inputs are true.
        matrix = re.search(
            r"(?m)^        sdk: \$\{\{ fromJSON\(inputs\.device_only && '([^']+)'"
            r" \|\| inputs\.device_link && '([^']+)' \|\| '([^']+)'\) \}\}$",
            spec,
        )
        self.assertIsNotNone(matrix)
        self.assertEqual([json.loads(value) for value in matrix.groups()], [
            ["iphoneos"],
            ["iphonesimulator", "iphoneos"],
            ["iphonesimulator"],
        ])
