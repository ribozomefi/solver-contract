// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title ProtocolIdentityAdapter
/// @notice On-chain identity for a protocol on a specific chain
/// @dev Does NOT hold funds and does NOT execute protocol logic
contract ProtocolIdentityAdapter {
    /// @notice Human-readable protocol name (e.g. "Aave", "Morpho")
    string public protocol;

    /// @notice Human-readable chain name (e.g. "Base", "Arbitrum")
    string public chain;

    /// @notice Optional version or market info (e.g. "v3", "USDC")
    string public version;

    /// @notice Who deployed this adapter (for traceability)
    address public immutable deployer;

    constructor(
        string memory _protocol,
        string memory _chain,
        string memory _version
    ) {
        protocol = _protocol;
        chain = _chain;
        version = _version;
        deployer = msg.sender;
    }
}
