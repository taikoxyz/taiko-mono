// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaVectorReader, LibEtnaVectors } from "./LibEtnaVectors.sol";
import { Test } from "forge-std/src/Test.sol";

/// @title EtnaConformanceReader
/// @notice Walks the runs that the Lean model in `packages/formal/etna` writes to
/// `testdata/etna_current_conformance`.
abstract contract EtnaConformanceReader is Test, EtnaVectorReader {
    /// @dev The bytes of a run's calls and the position of the next one.
    struct Reader {
        bytes data;
        uint256 next;
    }

    /// @dev Calls `_replay(json, path prefix, id)` for every run of `_file`, each from the state on
    /// entry. Fails if the file has another schema or no run.
    /// Gas metering is paused: each JSON read copies the whole document.
    function _forEachRun(
        string memory _file,
        string memory _schema,
        function(string memory, string memory, string memory) internal _replay
    )
        internal
    {
        vm.pauseGasMetering();
        string memory j = vm.readFile(
            string.concat(vm.projectRoot(), "/../../testdata/etna_current_conformance/", _file)
        );
        assertEq(LibEtnaVectors.stringAt(j, ".schema"), _schema, _file);
        uint256 n = LibEtnaVectors.lengthAt(j, ".runs");
        assertGt(n, 0, string.concat(_file, ": no run"));
        for (uint256 i; i < n; ++i) {
            uint256 mark = _freeMemory();
            uint256 entry = vm.snapshotState();
            string memory p = _at(".runs", i);
            _replay(j, p, _string(j, p, "id"));
            vm.revertToState(entry);
            _releaseMemory(mark);
        }
    }

    /// @dev Reads the next `_width` bytes as a big-endian number.
    function _read(Reader memory _r, uint256 _width) internal pure returns (uint256 value_) {
        for (uint256 end = _r.next + _width; _r.next < end; ++_r.next) {
            value_ = value_ << 8 | uint8(_r.data[_r.next]);
        }
    }

    /// @dev Appends `_word` to the polynomial digest that `EtnaVectors/Traces.lean` calls `digest`.
    function _add(uint256 _digest, uint256 _word) internal pure returns (uint256) {
        return addmod(_digest * 1_000_003, _word, 2 ** 32 - 5);
    }
}
