from __future__ import annotations

import unittest
from unittest import mock

from src.szu_netlogin import rust_core


class RustCoreBindingTests(unittest.TestCase):
    def raise_with_code(self, action, expected):
        with self.assertRaises(rust_core.RustCoreError) as raised:
            action()
        self.assertEqual(raised.exception.code, expected)

    def test_incompatible_abi_blocks_first_normal_call(self):
        rust_core._library.cache_clear()
        self.addCleanup(rust_core._library.cache_clear)
        library = mock.Mock()
        with (
            mock.patch.object(rust_core.ctypes, "CDLL", return_value=library),
            mock.patch.object(rust_core, "_invoke", return_value={"abiVersion": 2}) as invoke,
        ):
            self.raise_with_code(
                lambda: rust_core.call("coordinator.credential", {}), "CORE_ABI_MISMATCH"
            )
        invoke.assert_called_once_with(library, "health", {})

    def test_oversized_input_does_not_cross_ffi(self):
        library = mock.Mock()
        with mock.patch.object(rust_core, "_MAX_ENVELOPE_BYTES", 32):
            self.raise_with_code(
                lambda: rust_core._invoke(library, "health", {"input": "x" * 64}),
                "CORE_INVALID_REQUEST",
            )
        library.szu_core_call.assert_not_called()

    def test_oversized_response_is_freed_without_reading_it(self):
        def return_oversized_request(_input, _input_len, out_len):
            out_len._obj.value = 2 * rust_core._MAX_ENVELOPE_BYTES + 1
            return 1

        library = mock.Mock()
        library.szu_core_call.side_effect = return_oversized_request
        with mock.patch.object(rust_core.ctypes, "string_at") as read:
            self.raise_with_code(
                lambda: rust_core._invoke(library, "health", {}), "CORE_INVALID_RESPONSE"
            )
        read.assert_not_called()
        library.szu_core_free.assert_called_once_with(1, 2 * rust_core._MAX_ENVELOPE_BYTES + 1)
