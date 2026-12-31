// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaVectorReader, LibEtnaVectors } from "./LibEtnaVectors.sol";
import { Test } from "forge-std/src/Test.sol";

/// @title EtnaConformanceReader
/// @notice Walks the runs that the Lean model in `packages/formal/etna` writes to
/// `testdata/etna_current_conformance`.
abstract contract EtnaConformanceReader is Test, EtnaVectorReader {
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
}
