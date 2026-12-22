import io
import unittest
from urllib.error import HTTPError, URLError
from unittest.mock import Mock
from ixway_economics import EconomicsClient, parse_error


class Response(io.BytesIO):
    status = 202
    headers = {"x-ixway-request-id": "r1"}


class EconomicsTest(unittest.TestCase):
    def test_pending_unknown_and_quote_headers(self):
        client = EconomicsClient("https://ixway.example", "ixk_fixture")
        for args, expected_token in [(("r1",), None), (("r1", "signed-reference"), "signed-reference")]:
            with self.subTest(receipt_token=expected_token):
                client._opener.open = Mock(return_value=Response(b'{"data":{"cost":{"amount":null}}}'))
                result = client.receipt(*args)
                self.assertEqual(result["status"], 202)
                self.assertIsNone(result["data"]["cost"]["amount"])
                self.assertIsNone(result["error"])
                request = client._opener.open.call_args.args[0]
                if expected_token is None:
                    self.assertFalse(request.has_header("X-ixway-receipt-token"))
                else:
                    self.assertEqual(request.get_header("X-ixway-receipt-token"), expected_token)
        client._opener.open = Mock(side_effect=URLError("ambiguous outcome"))
        with self.assertRaises(URLError):
            client.evaluate({"model": "jev-1.13.0"}, "ticket", "0.01")
        client._opener.open.assert_called_once()
        self.assertEqual(client._opener.open.call_args.args[0].get_header("X-ixway-quote"), "ticket")

    def test_refusal_carries_the_parsed_envelope(self):
        client = EconomicsClient("https://ixway.example", "ixk_fixture")
        body = (b'{"error":{"type":"invalid_request","message":"Unknown dialect.",'
                b'"details":{"fields":{"dialect":["is unknown"]}}}}')
        refusal = HTTPError(
            "https://ixway.example/v1/ixway/quotes", 422, "Unprocessable Entity", {}, io.BytesIO(body)
        )
        client._opener.open = Mock(side_effect=refusal)
        result = client.quote({"request": {}})
        self.assertEqual(result["status"], 422)
        self.assertEqual(result["error"], {"type": "invalid_request", "message": "Unknown dialect.",
                                           "details": {"fields": {"dialect": ["is unknown"]}}})

    def test_parse_error_reads_the_old_bare_code(self):
        self.assertEqual(parse_error({"error": "unauthorized"}),
                         {"type": "unauthorized", "message": None, "details": {}})
        self.assertIsNone(parse_error({"data": {}}))
        self.assertIsNone(parse_error([]))

    def test_local_http_allowed(self):
        for endpoint in ("http://localhost:4003", "http://127.0.0.1:4003", "http://[::1]:4003") + ("http://10.0.0.5:4003", "http://172.16.0.9:4003", "http://172.31.255.1:4003", "http://192.168.1.5:4003", "http://169.254.1.1:4003", "http://[fd12::1]:4003", "http://[fe80::1]:4003", "http://nas:4003", "http://ixway.local:4003", "http://box.lan:4003", "http://svc.internal:4003", "http://x.home.arpa:4003",):
            EconomicsClient(endpoint, "ixk_fixture")

    def test_endpoint_validation(self):
        for endpoint in ("https://user:secret@host", "https://host/v1", "file:///tmp/key",
                         "http://ixway.example", "http://8.8.8.8:4003", "http://172.32.0.1:4003"):
            with self.assertRaises(ValueError):
                EconomicsClient(endpoint, "ixk_fixture")
