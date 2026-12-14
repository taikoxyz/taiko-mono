#!/usr/bin/env python3
"""Unit tests for check_conventions.py. Run: python3 script/test_check_conventions.py"""

import unittest

from check_conventions import blank_comments, check_contract_file, check_test_file

HEADER = "// SPDX-License-Identifier: MIT\npragma solidity ^0.8.24;\n"
CONTACT = "/// @custom:security-contact security@taiko.xyz\n"


def rules(src, path="contracts/X.sol"):
    return sorted(check_contract_file(path, src))


class ContractRules(unittest.TestCase):
    def test_clean_contract_passes(self):
        src = HEADER + 'import {A, B} from "./A.sol";\n' + CONTACT + """
contract X {
    /// @notice Does it.
    function f(uint256 _a, bytes calldata, Storage storage $) external returns (uint256 b_, bytes memory) {}
    /// @dev Helper.
    function _g(address _to) internal pure returns (bool) {}
    constructor(address _owner) {}
    error X_FAILED();
}
"""
        self.assertEqual(rules(src), [])

    def test_header_rules(self):
        self.assertEqual(
            rules("pragma solidity ^0.8.24;\ncontract X {}\n"),
            [("security-contact", "contracts/X.sol"), ("spdx-mit", "contracts/X.sol")],
        )

    def test_plain_import(self):
        src = HEADER + CONTACT + 'import "./A.sol";\nimport {B} from "./B.sol";\n'
        self.assertEqual(rules(src), [("named-import", "contracts/X.sol:./A.sol")])

    def test_only_the_contracts_own_generated_layout_is_exempt(self):
        src = HEADER + CONTACT + """
import "./X_Layout.sol"; // DO NOT DELETE
import "./Other_Layout.sol";
import "./subdir/X_Layout.sol";
"""
        self.assertEqual(rules(src), [
            ("named-import", "contracts/X.sol:./Other_Layout.sol"),
            ("named-import", "contracts/X.sol:./subdir/X_Layout.sol"),
        ])

    def test_parameter_and_return_names(self):
        src = HEADER + CONTACT + """
contract X {
    function f(
        uint256 a,
        mapping(address => uint256) storage _m
    )
        external
        returns (uint256 out)
    {}
    constructor(address owner) {}
}
"""
        self.assertEqual(
            rules(src),
            [
                ("param-underscore", "contracts/X.sol:constructor:owner"),
                ("param-underscore", "contracts/X.sol:f:a"),
                ("return-underscore", "contracts/X.sol:f:out"),
            ],
        )

    def test_unnamed_function_type_parameters(self):
        src = HEADER + CONTACT + """
contract X {
    function f(function() external, function(uint256) external view) external {}
    function _g(function() internal pure) internal pure returns (function() external) {}
    function h(function() external _cb) external {}
    function k(function() external cb) external {}
}
"""
        self.assertEqual(rules(src), [("param-underscore", "contracts/X.sol:k:cb")])

    def test_string_contents_are_ignored(self):
        src = HEADER + CONTACT + """
contract X {
    string public constant SIG = "function register(uint256 amount) returns (uint256 out)";
    string public constant MSG = "error occurred";

    function f() external {}
}
"""
        self.assertEqual(rules(src), [])

    def test_notice_on_internal_function(self):
        src = HEADER + CONTACT + """
library L {
    /// @notice Wrong tag for an internal function.
    function _f() internal pure {}
    /// @notice Right tag for an external function.
    function g() external pure {}
}
"""
        self.assertEqual(rules(src), [("internal-notice", "contracts/X.sol:_f")])

    def test_natspec_on_error(self):
        src = HEADER + CONTACT + "contract X {\n    /// @dev Not wanted.\n    error E();\n    error F();\n}\n"
        self.assertEqual(rules(src), [("error-natspec", "contracts/X.sol:E")])

    def test_block_natspec(self):
        src = HEADER + CONTACT + """
contract X {
    /**
     * @notice This is internal.
     */
    function _f() internal pure {}
    /* @notice Ordinary comment. */
    function _g() private pure {}
    /** @dev Rejected. */ error Rejected();
    /* Ordinary comment. */
    error Other();
    /************ Errors ************/
    error Separator();
    //// Divider
    error Divider();
    /**/
    error Empty();
}
"""
        self.assertEqual(rules(src), [
            ("error-natspec", "contracts/X.sol:Rejected"),
            ("internal-notice", "contracts/X.sol:_f"),
        ])

    def test_error_placement(self):
        src = HEADER + CONTACT + """
interface I {
    error E();
}
contract Early {
    error E();
    function f() external {}
}
contract Late {
    function f() external {}
    error E();
}
"""
        self.assertEqual(
            rules(src),
            [("error-placement", "contracts/X.sol:Early:E"), ("error-placement", "contracts/X.sol:I:E")],
        )

    def test_new_early_error_is_not_covered_by_an_old_one(self):
        src = HEADER + CONTACT + """
library X {
    error Original();
    function first() internal {}
    error Extra();
    function last() internal {}
    error Correct();
}
"""
        old = rules(src.replace("error Extra();", ""))
        self.assertEqual(old, [("error-placement", "contracts/X.sol:X:Original")])
        self.assertEqual(rules(src), [("error-placement", "contracts/X.sol:X:Extra")] + old)

    def test_require_with_reason_string(self):
        src = HEADER + CONTACT + """
contract X {
    function f(bool _ok) external {
        require(_ok, "not ok");
        require(_ok, string.concat("not ", "ok"));
        require(_ok, E());
        require(keccak256(bytes("a, b")) != bytes32(0), E());
        require(_ok);
    }
    error E();
}
"""
        self.assertEqual(rules(src), [("require-string", "contracts/X.sol:f")] * 2)

    def test_require_ignores_commas_and_parens_inside_strings(self):
        src = HEADER + CONTACT + """
contract X {
    function f(bytes32 _code) external pure {
        require(_code == "a, 'b");
    }
    function g(bytes32 _code) external pure {
        require(_code == "ready)", "wrong");
    }
}
"""
        self.assertEqual(rules(src), [("require-string", "contracts/X.sol:g")])

    def test_require_with_arrays_and_parenthesized_reasons(self):
        src = HEADER + CONTACT + """
contract X {
    function f(bool _ok) external pure {
        require(false, ("bad"));
        require([true, false][0], "bad");
        require(_ok, ((string.concat("not ", "ok"))));
        require([true, false][0], Failed());
        require([bytes32("ok"), "no"][0] == "ok");
    }
    error Failed();
}
"""
        self.assertEqual(rules(src), [("require-string", "contracts/X.sol:f")] * 3)

    def test_comments_are_ignored(self):
        src = HEADER + CONTACT + '// import "./A.sol";\n/* function f(uint256 a) external {} */\n'
        self.assertEqual(rules(src), [])

    def test_blank_comments_keeps_offsets_and_strings(self):
        src = 'a // b\nstring s = "http://x"; /* c\nd */ e'
        out = blank_comments(src)
        self.assertEqual(len(out), len(src))
        self.assertIn('"http://x"', out)
        self.assertEqual(out.count("\n"), src.count("\n"))
        self.assertNotIn("b", out.split("\n")[0])


class TestRules(unittest.TestCase):
    def test_names(self):
        src = """
contract T {
    string constant S = "function testPropose()";
    function test_propose_EmitsEvent() external {}
    function test_propose_RevertWhen_NotOwner() external {}
    function testFuzz_pack_RoundTrips(uint8 _v) external {}
    function test_propose() external {}
    function testPropose() external {}
    function setUp() external {}
}
"""
        self.assertEqual(
            sorted(check_test_file("test/T.t.sol", src)),
            [("test-name", "test/T.t.sol:testPropose"), ("test-name", "test/T.t.sol:test_propose")],
        )


if __name__ == "__main__":
    unittest.main()
