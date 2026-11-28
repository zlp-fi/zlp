// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {VaultDeploymentArgs} from "./interfaces/IAeroALM.sol";
import {CoreVault} from "./CoreVault.sol";
import {AutoCompoundVault} from "./AutoCompoundVault.sol";

/// @title CoreVaultDeployer
/// @notice Stateless CREATE2 deployer isolating `CoreVault` creation bytecode so `VaultFactory` stays well below EIP-170 24KB.
contract CoreVaultDeployer {
    function deployCoreVault(bytes32 salt, VaultDeploymentArgs calldata args) external returns (address) {
        bytes32 scopedSalt = keccak256(abi.encode(msg.sender, salt));
        return address(new CoreVault{salt: scopedSalt}(args));
    }
}

/// @title AutoVaultDeployer
/// @notice Stateless CREATE2 deployer isolating `AutoCompoundVault` creation bytecode.
contract AutoVaultDeployer {
    function deployAutoVault(
        bytes32 salt,
        address coreVault,
        VaultDeploymentArgs calldata args,
        string calldata acName,
        string calldata acSymbol
    ) external returns (address) {
        bytes32 scopedSalt = keccak256(abi.encode(msg.sender, salt));
        return address(new AutoCompoundVault{salt: scopedSalt}(coreVault, args, acName, acSymbol));
    }
}
