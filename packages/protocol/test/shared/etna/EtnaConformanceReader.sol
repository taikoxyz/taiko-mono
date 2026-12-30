// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaVectorReader, LibEtnaVectors } from "./LibEtnaVectors.sol";
import { Test } from "forge-std/src/Test.sol";

/// @title EtnaConformanceReader
/// @notice Walks `testdata/etna_current_conformance/*.json`, the cases that the Lean model in
/// `packages/formal/etna` generates.
abstract contract EtnaConformanceReader is Test, EtnaVectorReader {
    /// @dev Why the contract under test cannot run a case, by case id.
    mapping(string id => string reason) private _skipReasons;
    uint256 private _skipCount;

    /// @dev Returns the document `_file`, which must have the schema `_schema`.
    function _loadConformance(
        string memory _file,
        string memory _schema
    )
        internal
        view
        returns (string memory json_)
    {
        json_ = vm.readFile(
            string.concat(vm.projectRoot(), "/../../testdata/etna_current_conformance/", _file)
        );
        assertEq(LibEtnaVectors.stringAt(json_, ".schema"), _schema, _file);
    }

    /// @dev Makes `_forEachCase` leave out the case `_id`.
    function _skip(string memory _id, string memory _reason) internal {
        _skipReasons[_id] = _reason;
        ++_skipCount;
    }

    /// @dev Calls `_run(json, path prefix, id)` for every case of `_list` without a `_skip`, each
    /// from the state on entry. Fails if no case runs or if a `_skip` names no case.
    /// Gas metering is paused: each JSON read copies the whole document.
    function _forEachCase(
        string memory _json,
        string memory _list,
        function(string memory, string memory, string memory) internal _run
    )
        internal
    {
        vm.pauseGasMetering();
        uint256 n = LibEtnaVectors.lengthAt(_json, _list);
        uint256 skipped;
        for (uint256 i; i < n; ++i) {
            uint256 mark = _freeMemory();
            string memory p = _at(_list, i);
            string memory id = _string(_json, p, "id");
            string memory reason = _skipReasons[id];
            if (bytes(reason).length != 0) {
                emit log_named_string(string.concat("skipped ", id), reason);
                delete _skipReasons[id]; // a second case with this id runs
                ++skipped;
            } else {
                uint256 entry = vm.snapshotState();
                _run(_json, p, id);
                vm.revertToState(entry);
            }
            _releaseMemory(mark);
        }
        assertEq(skipped, _skipCount, string.concat(_list, ": every skipped id is a case"));
        assertGt(n, skipped, string.concat(_list, ": no case ran"));
        emit log_named_uint(string.concat(_list, " cases run"), n - skipped);
    }
}
