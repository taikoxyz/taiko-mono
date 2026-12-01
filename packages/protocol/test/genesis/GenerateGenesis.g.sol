// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../shared/helpers/RegularERC20.sol";
import "forge-std/src/StdJson.sol";
import "forge-std/src/Test.sol";
import "forge-std/src/console2.sol";
import "src/layer2/core/Anchor.sol";
import "src/shared/bridge/Bridge.sol";
import "src/shared/common/DefaultResolver.sol";
import "src/shared/signal/ICheckpointStore.sol";
import "src/shared/signal/SignalService.sol";
import "src/shared/vault/BridgedERC1155.sol";
import "src/shared/vault/BridgedERC20.sol";
import "src/shared/vault/BridgedERC721.sol";
import "src/shared/vault/ERC1155Vault.sol";
import "src/shared/vault/ERC20Vault.sol";
import "src/shared/vault/ERC721Vault.sol";

contract TestGenerateGenesis is Test {
    using stdJson for string;

    string private configJSON =
        vm.readFile(string.concat(vm.projectRoot(), "/test/genesis/data/genesis_config.json"));
    string private genesisAllocJSON =
        vm.readFile(string.concat(vm.projectRoot(), "/test/genesis/data/genesis_alloc.json"));
    address private contractOwner = configJSON.readAddress(".contractOwner");
    uint256 private l1ChainId = configJSON.readUint(".l1ChainId");

    function testSharedContractsDeployment() public {
        assertEq(block.chainid, 167);

        // check bytecode
        checkDeployedCode("ERC20Vault");
        checkDeployedCode("ERC721Vault");
        checkDeployedCode("ERC1155Vault");
        checkDeployedCode("Bridge");
        checkDeployedCode("SignalService");
        checkDeployedCode("SharedResolver");
        checkDeployedCode("BridgedERC20Impl");
        checkDeployedCode("BridgedERC721Impl");
        checkDeployedCode("BridgedERC1155Impl");

        // check proxy implementations
        checkProxyImplementation("ERC20Vault");
        checkProxyImplementation("ERC721Vault");
        checkProxyImplementation("ERC1155Vault");
        checkProxyImplementation("Bridge");
        checkProxyImplementation("SignalService");
        checkProxyImplementation("SharedResolver");

        // check proxies
        checkDeployedCode("ERC20Vault");
        checkDeployedCode("ERC721Vault");
        checkDeployedCode("ERC1155Vault");
        checkDeployedCode("Bridge");
        checkDeployedCode("SignalService");
        checkDeployedCode("SharedResolver");
    }

    function testRollupContractsDeployment() public {
        // check bytecode
        checkDeployedCode("TaikoAnchor");
        checkDeployedCode("RollupResolver");

        // check proxy implementations
        checkProxyImplementation("TaikoAnchor", contractOwner);
        checkProxyImplementation("RollupResolver");

        // check proxies
        checkDeployedCode("TaikoAnchor");
        checkDeployedCode("RollupResolver");
    }

    function testSharedResolver() public {
        DefaultResolver resolverProxy =
            DefaultResolver(getPredeployedContractAddress("SharedResolver"));

        assertEq(contractOwner, resolverProxy.owner());

        checkSavedAddress(resolverProxy, "Bridge", "bridge");
        checkSavedAddress(resolverProxy, "ERC20Vault", "erc20_vault");
        checkSavedAddress(resolverProxy, "ERC721Vault", "erc721_vault");
        checkSavedAddress(resolverProxy, "ERC1155Vault", "erc1155_vault");
        checkSavedAddress(resolverProxy, "SignalService", "signal_service");
        checkSavedAddress(resolverProxy, "TaikoAnchor", "taiko");

        vm.startPrank(resolverProxy.owner());

        resolverProxy.upgradeTo(address(new DefaultResolver()));

        vm.stopPrank();
    }

    function testRollupResolver() public {
        DefaultResolver resolverProxy =
            DefaultResolver(getPredeployedContractAddress("RollupResolver"));

        assertEq(contractOwner, resolverProxy.owner());

        checkSavedAddress(resolverProxy, "TaikoAnchor", "taiko");
        checkSavedAddress(resolverProxy, "SignalService", "signal_service");

        vm.startPrank(resolverProxy.owner());

        resolverProxy.upgradeTo(address(new DefaultResolver()));

        vm.stopPrank();
    }

    function testTaikoAnchor() public {
        Anchor taikoAnchorProxy = Anchor(getPredeployedContractAddress("TaikoAnchor"));

        assertEq(contractOwner, taikoAnchorProxy.owner());
        assertEq(l1ChainId, taikoAnchorProxy.l1ChainId());
        assertEq(
            getPredeployedContractAddress("SignalService"),
            address(taikoAnchorProxy.checkpointStore())
        );

        vm.startPrank(taikoAnchorProxy.owner());

        UUPSUpgradeable(address(taikoAnchorProxy))
            .upgradeTo(
                address(
                    new Anchor(
                        ICheckpointStore(getPredeployedContractAddress("SignalService")),
                        uint64(l1ChainId)
                    )
                )
            );

        vm.stopPrank();
    }

    function testSingletonBridge() public {
        address bridgeAddress = getPredeployedContractAddress("Bridge");

        Bridge bridgeProxy = Bridge(payable(bridgeAddress));
        DefaultResolver addressManager =
            DefaultResolver(getPredeployedContractAddress("SharedResolver"));

        vm.startPrank(addressManager.owner());
        addressManager.registerAddress(1, "bridge", bridgeAddress);
        vm.stopPrank();

        assertEq(contractOwner, bridgeProxy.owner());

        vm.expectRevert(Bridge.B_PERMISSION_DENIED.selector);
        bridgeProxy.processMessage(
            IBridge.Message({
                id: 0,
                from: address(0),
                srcChainId: 1,
                destChainId: 167,
                srcOwner: address(0),
                destOwner: address(0),
                to: address(0),
                value: 0,
                fee: 0,
                gasLimit: 0,
                data: ""
            }),
            ""
        );

        assertEq(bridgeProxy.paused(), false);
        assertEq(
            getPredeployedContractAddress("SignalService"), address(bridgeProxy.signalService())
        );

        vm.startPrank(contractOwner);
        bridgeProxy.pause();
        assertEq(bridgeProxy.paused(), true);

        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        bridgeProxy.processMessage(
            IBridge.Message({
                id: 0,
                from: address(0),
                srcChainId: 1,
                destChainId: 167,
                srcOwner: address(0),
                destOwner: address(0),
                to: address(0),
                value: 0,
                fee: 0,
                gasLimit: 0,
                data: ""
            }),
            ""
        );

        bridgeProxy.unpause();
        assertEq(bridgeProxy.paused(), false);

        bridgeProxy.upgradeTo(
            address(
                new Bridge(
                    getPredeployedContractAddress("SharedResolver"),
                    getPredeployedContractAddress("SignalService"),
                    address(0),
                    address(0),
                    false
                )
            )
        );

        vm.stopPrank();
    }

    function testBridgedERC20() public view {
        address bridgedERC20 = getPredeployedContractAddress("BridgedERC20Impl");
        assertEq(
            getPredeployedContractAddress("ERC20Vault"), BridgedERC20(bridgedERC20).erc20Vault()
        );
    }

    function testBridgedERC721() public view {
        address bridgedERC721 = getPredeployedContractAddress("BridgedERC721Impl");
        assertEq(
            getPredeployedContractAddress("ERC721Vault"), BridgedERC721(bridgedERC721).erc721Vault()
        );
    }

    function testBridgedERC1155() public view {
        address bridgedERC1155 = getPredeployedContractAddress("BridgedERC1155Impl");
        assertEq(
            getPredeployedContractAddress("ERC1155Vault"),
            BridgedERC1155(bridgedERC1155).erc1155Vault()
        );
    }

    function testSingletonERC20Vault() public {
        address erc20VaultAddress = getPredeployedContractAddress("ERC20Vault");
        address bridgeAddress = getPredeployedContractAddress("Bridge");

        ERC20Vault erc20VaultProxy = ERC20Vault(erc20VaultAddress);
        DefaultResolver addressManager =
            DefaultResolver(getPredeployedContractAddress("SharedResolver"));

        assertEq(contractOwner, erc20VaultProxy.owner());

        // The predeployed vault names the predeployed bridged token implementation.
        address bridgedTokenImpl = getPredeployedContractAddress("BridgedERC20Impl");
        assertEq(bridgedTokenImpl, erc20VaultProxy.bridgedTokenImpl());

        vm.startPrank(addressManager.owner());
        addressManager.registerAddress(1, "bridge", bridgeAddress);
        addressManager.registerAddress(1, "erc20_vault", erc20VaultAddress);
        vm.stopPrank();

        vm.startPrank(erc20VaultProxy.owner());

        erc20VaultProxy.upgradeTo(
            address(
                new ERC20Vault(
                    getPredeployedContractAddress("SharedResolver"), address(0), bridgedTokenImpl
                )
            )
        );

        vm.stopPrank();

        assertEq(bridgedTokenImpl, erc20VaultProxy.bridgedTokenImpl());
    }

    function testERC721Vault() public {
        address erc721VaultAddress = getPredeployedContractAddress("ERC721Vault");
        address bridgeAddress = getPredeployedContractAddress("Bridge");

        EssentialContract erc721VaultProxy = EssentialContract(erc721VaultAddress);
        DefaultResolver addressManager =
            DefaultResolver(getPredeployedContractAddress("SharedResolver"));

        assertEq(contractOwner, erc721VaultProxy.owner());

        // The predeployed vault names the predeployed bridged token implementation.
        address bridgedTokenImpl = getPredeployedContractAddress("BridgedERC721Impl");
        assertEq(bridgedTokenImpl, ERC721Vault(erc721VaultAddress).bridgedTokenImpl());

        vm.startPrank(addressManager.owner());
        addressManager.registerAddress(1, "bridge", bridgeAddress);
        addressManager.registerAddress(1, "erc721_vault", erc721VaultAddress);
        vm.stopPrank();

        vm.startPrank(erc721VaultProxy.owner());

        erc721VaultProxy.upgradeTo(
            address(
                new ERC721Vault(getPredeployedContractAddress("SharedResolver"), bridgedTokenImpl)
            )
        );

        vm.stopPrank();

        assertEq(bridgedTokenImpl, ERC721Vault(erc721VaultAddress).bridgedTokenImpl());
    }

    function testERC1155Vault() public {
        address erc1155VaultProxyAddress = getPredeployedContractAddress("ERC1155Vault");
        address bridgeProxyAddress = getPredeployedContractAddress("Bridge");

        EssentialContract erc1155VaultProxy = EssentialContract(erc1155VaultProxyAddress);
        DefaultResolver addressManager =
            DefaultResolver(getPredeployedContractAddress("SharedResolver"));

        assertEq(contractOwner, erc1155VaultProxy.owner());

        // The predeployed vault names the predeployed bridged token implementation.
        address bridgedTokenImpl = getPredeployedContractAddress("BridgedERC1155Impl");
        assertEq(bridgedTokenImpl, ERC1155Vault(erc1155VaultProxyAddress).bridgedTokenImpl());

        vm.startPrank(addressManager.owner());
        addressManager.registerAddress(1, "bridge", bridgeProxyAddress);
        addressManager.registerAddress(1, "erc1155_vault", erc1155VaultProxyAddress);
        vm.stopPrank();

        vm.startPrank(erc1155VaultProxy.owner());

        erc1155VaultProxy.upgradeTo(
            address(
                new ERC1155Vault(getPredeployedContractAddress("SharedResolver"), bridgedTokenImpl)
            )
        );

        vm.stopPrank();

        assertEq(bridgedTokenImpl, ERC1155Vault(erc1155VaultProxyAddress).bridgedTokenImpl());
    }

    function testSignalService() public {
        SignalService signalServiceProxy =
            SignalService(getPredeployedContractAddress("SignalService"));

        assertEq(contractOwner, signalServiceProxy.owner());

        signalServiceProxy.sendSignal(keccak256(abi.encodePacked(block.prevrandao)));

        vm.startPrank(contractOwner);

        address authorizedSyncer = getPredeployedContractAddress("TaikoAnchor");
        address remoteSignalService = contractOwner;

        vm.expectRevert(SignalService.SS_UNAUTHORIZED.selector);
        signalServiceProxy.saveCheckpoint(
            ICheckpointStore.Checkpoint({
                blockNumber: 1, blockHash: bytes32(uint256(1)), stateRoot: bytes32(uint256(1))
            })
        );
        vm.stopPrank();

        vm.prank(authorizedSyncer);
        signalServiceProxy.saveCheckpoint(
            ICheckpointStore.Checkpoint({
                blockNumber: 1, blockHash: bytes32(uint256(1)), stateRoot: bytes32(uint256(1))
            })
        );

        vm.prank(remoteSignalService);
        signalServiceProxy.sendSignal(keccak256("genesis_signal"));
    }

    function testERC20() public view {
        RegularERC20 regularERC20 = RegularERC20(getPredeployedContractAddress("RegularERC20"));

        assertEq(regularERC20.name(), "RegularERC20");
        assertEq(regularERC20.symbol(), "RGL");
    }

    function getPredeployedContractAddress(string memory contractName)
        private
        view
        returns (address)
    {
        return configJSON.readAddress(string.concat(".contractAddresses.", contractName));
    }

    function checkDeployedCode(string memory contractName) private view {
        address contractAddress = getPredeployedContractAddress(contractName);
        string memory deployedCode =
            genesisAllocJSON.readString(string.concat(".", vm.toString(contractAddress), ".code"));

        assertEq(address(contractAddress).code, vm.parseBytes(deployedCode));
    }

    function checkProxyImplementation(string memory proxyName) private {
        return checkProxyImplementation(proxyName, contractOwner);
    }

    function checkProxyImplementation(string memory proxyName, address owner) private {
        vm.startPrank(owner);

        address proxyAddress = getPredeployedContractAddress(proxyName);

        EssentialContract proxy = EssentialContract(payable(proxyAddress));

        assertEq(proxy.owner(), owner);

        vm.stopPrank();
    }

    function checkSavedAddress(
        ResolverBase resolver,
        string memory contractName,
        bytes32 name
    )
        private
        view
    {
        assertEq(
            getPredeployedContractAddress(contractName),
            resolver.resolve(uint64(block.chainid), name, false)
        );
    }
}
