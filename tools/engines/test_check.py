import json
import unittest
from unittest.mock import patch

import check

OLD = "158.0.2+gabc1234+chromium-158.0.8200.9"
READY = "158.0.3+gabc2345+chromium-158.0.8200.10"
PARTIAL = "159.0.1+gabc3456+chromium-159.0.8240.1"
DIGEST = "a" * 64


def build(version, platform, channel="stable", flavor="minimal"):
    return {"cef_version": version, "chromium_version": version.split("chromium-")[1],
            "channel": channel, "files": [{"name": check.archive(version, platform)[0], "type": flavor}]}


def index():
    result = {}
    for platform in check.TARGETS["desktop"]:
        result[platform] = {"versions": [build(OLD, platform), build(READY, platform),
                                         build(PARTIAL, platform, "beta" if platform == "linux64" else "stable")]}
    return result


class EngineTests(unittest.TestCase):
    @patch("builtins.print")
    @patch("check.read", return_value=DIGEST + "\n")
    def test_releases_require_every_cpu_and_stable_channel(self, read, notice):
        result = check.candidate("desktop", index(), {"cefVersion": OLD})
        self.assertEqual(result["cefVersion"], READY)
        self.assertEqual(result["chromiumVersion"], "158.0.8200.10")
        self.assertEqual(read.call_count, 4)
        self.assertEqual(notice.call_count, 3)
        for platform, item in result["platforms"].items():
            self.assertEqual(item["sha256"], DIGEST)
            self.assertIn(platform + "_minimal.tar.bz2", item["archive"])
            self.assertIn("%2B", item["url"])
            read.assert_any_call(item["url"] + ".sha256", 512)

    @patch("builtins.print")
    def test_no_downgrade_or_change_of_artifact(self, _):
        data = index()
        data["linuxarm64"]["versions"][1]["files"][0]["type"] = "standard"
        with self.assertRaisesRegex(ValueError, "downgrade"):
            check.candidate("desktop", data, {"cefVersion": READY})
        with self.assertRaisesRegex(ValueError, "digest changed"):
            check.compare("android", {"version": "1", "sha256": DIGEST},
                          {"version": "1", "sha256": "b" * 64}, "version")

    @patch("builtins.print")
    @patch("check.read", return_value="abc")
    def test_invalid_archive_hash(self, read, _):
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            check.candidate("desktop", index(), {"cefVersion": OLD})
        read.assert_called_once()

    def test_official_gecko_artifact(self):
        version = "162.0.20261218144139"
        name = f"geckoview-{version}.aar"
        metadata = ("<metadata><groupId>org.mozilla.geckoview</groupId><artifactId>geckoview</artifactId>"
                    f"<versioning><release>{version}</release></versioning></metadata>")
        variants = [{"files": [{"name": name, "url": name, "sha256": DIGEST}]}]
        module = {"component": {"group": "org.mozilla.geckoview", "module": "geckoview",
                                 "version": version}, "variants": variants}
        with patch("check.read", side_effect=[metadata, json.dumps(module)]):
            self.assertEqual(check.gecko_candidate({"version": version}), {"version": version, "sha256": DIGEST})
        variants.append({"files": [{"name": name, "url": name, "sha256": "b" * 64}]})
        with patch("check.read", side_effect=[metadata, json.dumps(module)]):
            with self.assertRaisesRegex(ValueError, "inconsistent"):
                check.gecko_candidate({"version": version})


if __name__ == "__main__":
    unittest.main()
