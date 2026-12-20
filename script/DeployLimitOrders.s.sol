// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {LimitOrders} from "../src/LimitOrders.sol";
import {LimitOrdersManager} from "../src/LimitOrdersManager.sol";
import {LimitOrdersDataFetcher} from "../src/lens/LimitOrdersDataFetcher.sol";
import {ICore} from "../src/interfaces/ICore.sol";
import {deployIfNeeded} from "./DeployAll.s.sol";

/// @title DeployLimitOrders
/// @notice Deterministically deploys the limit order book, its NFT manager and its lens
contract DeployLimitOrders is Script {
    LimitOrders public limitOrders;
    LimitOrdersManager public manager;
    LimitOrdersDataFetcher public dataFetcher;

    function run() public {
        // without a wallet the script is a simulation from the sender
        address[] memory wallets = vm.getWallets();
        address deployer = wallets.length == 0 ? msg.sender : wallets[0];
        address owner = vm.envOr("OWNER_ADDRESS", deployer);
        bytes32 salt = vm.envOr("SALT", bytes32(0x28f4114b40904ad1cfbb42175a55ad64187c1b299773bd6318baa292375cf0dd));
        ICore core = ICore(payable(vm.envOr("CORE_ADDRESS", payable(0x00000000000014aA86C5d3c41765bb24e11bd701))));
        string memory baseUrl = _envStringOr("LIMIT_ORDERS_BASE_URL", "https://prod-api.ekubo.org/limit-orders/");

        vm.startBroadcast();

        (address limitOrdersAddress,) = deployIfNeeded(
            abi.encodePacked(type(LimitOrders).creationCode, abi.encode(core)), salt, address(0), "LimitOrders"
        );
        limitOrders = LimitOrders(limitOrdersAddress);

        (address managerAddress, bool deployedManager) = deployIfNeeded(
            abi.encodePacked(type(LimitOrdersManager).creationCode, abi.encode(core, limitOrders, owner)),
            salt,
            address(0),
            "LimitOrdersManager"
        );
        manager = LimitOrdersManager(payable(managerAddress));

        // only the owner can set the metadata
        if (deployedManager && owner == deployer) {
            manager.setMetadata({newName: "Ekubo Limit Orders", newSymbol: "ekuLO", newBaseUrl: baseUrl});
            console2.log("Set limit orders manager metadata");
        }

        (address dataFetcherAddress,) = deployIfNeeded(
            abi.encodePacked(type(LimitOrdersDataFetcher).creationCode, abi.encode(core, limitOrders)),
            salt,
            address(0),
            "LimitOrdersDataFetcher"
        );
        dataFetcher = LimitOrdersDataFetcher(payable(dataFetcherAddress));

        vm.stopBroadcast();
    }

    function _envStringOr(string memory key, string memory defaultValue) internal returns (string memory value) {
        try vm.envString(key) returns (string memory envValue) {
            value = envValue;
        } catch {
            value = defaultValue;
        }
    }
}
