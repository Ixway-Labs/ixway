import base64
import io
from pathlib import Path
import sys
import tempfile
import unittest
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from fetch import fetch
from verify import canonical

RUN = "00000000-0000-4000-8000-000000000001"


class FetchTests(unittest.TestCase):
    def test_transport_uses_only_product_scoped_keys_and_explicit_bucket_owner(self):
        files = {"manifest.json": "a", "evidence.json": "b", "assessment.json": "c"}
        envelope = canonical({"payload": base64.b64encode(canonical({"files": files})).decode()})
        calls = []
        def get(**kwargs):
            calls.append(kwargs)
            raw = envelope if kwargs["Key"].endswith("signature.json") else b"{}"
            return {"Body": io.BytesIO(raw), "ContentLength": len(raw)}
        s3 = type("S3", (), {"get_object": staticmethod(get)})()
        with tempfile.TemporaryDirectory() as temporary:
            result = fetch(s3, "business-evidence", "123456789012", "oss", RUN, Path(temporary) / "bundle")
        self.assertFalse(result["verified"])
        self.assertEqual(len(calls), 5)
        self.assertTrue(all(call["ExpectedBucketOwner"] == "123456789012" and call["Key"].startswith(f"sealed/oss/{RUN}/") for call in calls))

    def test_transport_refuses_path_traversal_before_fetching_other_objects(self):
        envelope = canonical({"payload": base64.b64encode(canonical({"files": {"../../secret": "a"}})).decode()})
        s3 = type("S3", (), {"get_object": staticmethod(lambda **_kwargs: {"Body": io.BytesIO(envelope), "ContentLength": len(envelope)})})()
        with tempfile.TemporaryDirectory() as temporary:
            with self.assertRaises(ValueError):
                fetch(s3, "business-evidence", "123456789012", "cloud", RUN, Path(temporary) / "bundle")

    def test_stream_is_closed_when_declared_download_is_oversized(self):
        body = io.BytesIO(b"data")
        s3 = type("S3", (), {"get_object": staticmethod(lambda **_kwargs: {"Body": body, "ContentLength": 999999999})})()
        with tempfile.TemporaryDirectory() as temporary:
            with self.assertRaises(ValueError):
                fetch(s3, "business-evidence", "123456789012", "oss", RUN, Path(temporary) / "bundle")
        self.assertTrue(body.closed)


if __name__ == "__main__":
    unittest.main()
