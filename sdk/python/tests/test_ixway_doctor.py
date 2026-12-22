import json
import unittest

from ixway_doctor import DoctorError, check


class Response:
    def __init__(self, body, status=200):
        self.status = status
        self.body = json.dumps(body).encode()

    def __enter__(self):
        return self

    def __exit__(self, *_args):
        return False

    def read(self):
        return self.body


class DoctorTest(unittest.TestCase):
    def test_filters_models_by_advertised_dialect_without_inference(self):
        requests = []

        def open_request(request, timeout):
            requests.append((request, timeout))
            if request.full_url.endswith("/.well-known/ixway"):
                return Response(
                    {
                        "product": "ixway",
                        "version": "2026.8.0",
                        "contract_version": "1",
                        "models_url": "/v1/models",
                        "ingress_dialects": {"anthropic": {}, "responses": {}},
                    }
                )
            return Response(
                {
                    "ixway_client": {"default_profile": {"id": "all", "status": "available"}, "batches": {"enabled": True}},
                    "data": [
                        {"id": "all", "ixway_ingress_dialects": ["anthropic", "responses"]},
                        {"id": "anthropic-only", "ixway_ingress_dialects": ["anthropic"]},
                    ]
                }
            )

        result = check(
            "https://ixway.example/",
            "ixk_secret",
            dialect="responses",
            expect_model="all",
            opener=open_request,
        )

        self.assertEqual(result["compatible_models"], ["all"])
        self.assertEqual(result["default_model"], "all")
        self.assertTrue(result["client_policy"]["batches"]["enabled"])
        self.assertEqual(result["models"][0]["id"], "all")
        self.assertEqual(len(requests), 2)
        self.assertIsNone(requests[0][0].get_header("X-ixway-key"))
        self.assertEqual(requests[1][0].get_header("X-ixway-key"), "ixk_secret")
        self.assertNotIn("ixk_secret", json.dumps(result))

    def test_fails_when_expected_model_is_not_compatible(self):
        responses = iter(
            [
                Response(
                    {
                        "product": "ixway",
                        "models_url": "/v1/models",
                        "ingress_dialects": {"responses": {}},
                    }
                ),
                Response({"data": []}),
            ]
        )

        with self.assertRaisesRegex(DoctorError, "not compatible"):
            check(
                "https://ixway.example",
                "ixk_secret",
                dialect="responses",
                expect_model="missing",
                opener=lambda *_args, **_kwargs: next(responses),
            )

    def test_refuses_models_url_off_route_and_sends_no_key(self):
        for bad in ("", False, 0, [], {}, "https://evil.example/v1/models", "@evil.example/x", "//evil.example/v1/models", "/v2/models"):
            requests = []

            def open_request(request, **_kwargs):
                requests.append(request)
                return Response({"product": "ixway", "models_url": bad})

            with self.assertRaisesRegex(DoctorError, "unsupported discovery model route"):
                check("https://ixway.example", "ixk_secret", opener=open_request)
            self.assertEqual(len(requests), 1)
            self.assertIsNone(requests[0].get_header("X-ixway-key"))

    def test_plain_http_refused_for_public_hosts_and_bad_urls(self):
        for endpoint in ("http://ixway.example", "http://8.8.8.8:4000", "http://172.32.0.1:4000", "http://172.15.0.1:4000", "http://192.169.1.1:4000", "http://[2001:db8::1]:4000", "http://evil.localhost.example.com",) + ("https://u:p@ixway.example", "https://ixway.example?x=1"):
            with self.assertRaises(DoctorError):
                check(endpoint, "ixk_secret", opener=lambda *_a, **_k: self.fail("no request"))
        for endpoint in ("http://localhost:4000", "http://127.0.0.1:4000", "http://[::1]:4000") + ("http://10.0.0.5:4000", "http://172.16.0.9:4000", "http://172.31.255.1:4000", "http://192.168.1.5:4000", "http://169.254.1.1:4000", "http://[fd12::1]:4000", "http://[fe80::1]:4000", "http://nas:4000", "http://ixway.local:4000", "http://box.lan:4000", "http://svc.internal:4000", "http://x.home.arpa:4000",):
            with self.assertRaisesRegex(DoctorError, "does not identify"):
                check(endpoint, "ixk_secret", opener=lambda *_a, **_k: Response({"product": "other"}))

    def test_null_models_url_falls_back_to_default_route(self):
        seen = []

        def opener(request, **_kwargs):
            seen.append(request.full_url)
            if request.full_url.endswith("/.well-known/ixway"):
                return Response({"product": "ixway", "models_url": None})
            return Response({"data": [{"id": "m"}]})

        result = check("https://ixway.example", "ixk_secret", opener=opener)
        self.assertEqual(result["compatible_models"], ["m"])
        self.assertEqual(seen, ["https://ixway.example/.well-known/ixway", "https://ixway.example/v1/models"])

    def test_default_opener_refuses_redirects(self):
        from ixway_doctor import _NoRedirect

        self.assertIsNone(_NoRedirect().redirect_request(None, None, 302, "Found", {}, "https://evil.example/"))


if __name__ == "__main__":
    unittest.main()
