"""wol_relay.py 핵심 보안 및 네트워크 로직 단위 테스트 (표준 라이브러리만 사용)."""

from __future__ import annotations

import socket
import time
import unittest
from unittest.mock import patch

import wol_relay


class WolRelayTests(unittest.TestCase):
    def test_auth_limiter_blocks_and_resets(self) -> None:
        limiter = wol_relay.AuthLimiter("super-secret-token-1234", max_entries=5)
        for _ in range(10):
            ok, code, _ = limiter.check("1.2.3.4", "wrong")
            self.assertFalse(ok)
            self.assertEqual(code, 401)

        ok, code, _ = limiter.check("1.2.3.4", "wrong")
        self.assertFalse(ok)
        self.assertEqual(code, 429)

        # 다른 IP는 차단되지 않음
        ok, code, _ = limiter.check("5.6.7.8", "super-secret-token-1234")
        self.assertTrue(ok)
        self.assertEqual(code, 200)

    def test_auth_limiter_evicts_expired_and_caps_size(self) -> None:
        limiter = wol_relay.AuthLimiter("super-secret-token-1234", max_entries=10)
        past = time.time() - 120
        for i in range(120):
            limiter.failures[f"10.0.0.{i}"] = (1, past, 0.0)
        limiter._last_cleanup = past
        limiter.check("10.1.0.1", "wrong")
        self.assertLessEqual(len(limiter.failures), 10)

    def test_resolve_client_ip_trusts_rightmost_valid_xff(self) -> None:
        headers = {"X-Forwarded-For": "spoofed-value, 203.0.113.1, 198.51.100.42"}
        self.assertEqual(wol_relay.resolve_client_ip("127.0.0.1", headers), "198.51.100.42")

        cf_headers = {"CF-Connecting-IP": "192.0.2.99", "X-Forwarded-For": "198.51.100.42"}
        self.assertEqual(wol_relay.resolve_client_ip("::1", cf_headers), "192.0.2.99")

        # 비루프백 클라이언트가 보낸 헤더는 무시
        self.assertEqual(wol_relay.resolve_client_ip("203.0.113.7", cf_headers), "203.0.113.7")

    def test_resolve_allowed_origin(self) -> None:
        self.assertEqual(
            wol_relay.resolve_allowed_origin("https://wjsrlfdnd-gif.github.io", "pc.example.com"),
            "https://wjsrlfdnd-gif.github.io",
        )
        self.assertEqual(
            wol_relay.resolve_allowed_origin("https://evil.example.com", "pc.example.com"),
            "",
        )
        self.assertEqual(
            wol_relay.resolve_allowed_origin("https://pc.example.com", "pc.example.com"),
            "https://pc.example.com",
        )
        self.assertEqual(
            wol_relay.resolve_allowed_origin("https://custom.example.com", "pc.example.com", ["https://custom.example.com"]),
            "https://custom.example.com",
        )
        self.assertEqual(
            wol_relay.resolve_allowed_origin("https://wjsrlfdnd-gif.github.io", "pc.example.com", ["https://custom.example.com"]),
            "",
        )

    def test_build_html_escapes_pc_name(self) -> None:
        html_out = wol_relay.build_html({"pc_name": '<script>alert("xss")</script>'})
        self.assertNotIn('<script>alert("xss")</script>', html_out)
        self.assertIn("&lt;script&gt;alert(&quot;xss&quot;)&lt;/script&gt;", html_out)

    def test_send_magic_packet_validation_and_repeats(self) -> None:
        with self.assertRaises(ValueError):
            wol_relay.send_magic_packet("ZZ-ZZ-ZZ-ZZ-ZZ-ZZ", "192.168.0.255", repeats=1, interval=0)
        with self.assertRaises(ValueError):
            wol_relay.send_magic_packet("AA-BB-CC", "192.168.0.255", repeats=1, interval=0)

        sent = []

        class FakeSocket:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def setsockopt(self, *args):
                pass

            def sendto(self, data, addr):
                sent.append((data, addr))

        with patch.object(socket, "socket", return_value=FakeSocket()):
            wol_relay.send_magic_packet("AA-BB-CC-DD-EE-FF", "192.168.0.255", repeats=3, interval=0)

        # 3회 * (지정 브로드캐스트 + 255.255.255.255) * (포트 9, 7) = 12패킷
        self.assertEqual(len(sent), 12)
        expected_pkt = b"\xff" * 6 + bytes.fromhex("AABBCCDDEEFF") * 16
        self.assertEqual(sent[0][0], expected_pkt)


if __name__ == "__main__":
    unittest.main()
