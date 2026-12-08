// SPDX-License-Identifier: MIT
pragma solidity 0.8.24; // F-15

/// @title AttestationVerifier — on-chain check of a verdict's deterministic attestation (Merit #19).
/// @notice Confirms that an attestation digest was signed by the canonical Auditor, so the machine-checkable
/// commitment of a verdict (numeric + similarity) is verifiable ON-CHAIN, not just offline. This is the
/// integration point for a succinct proof: swap `ecrecover` for a ZK verifier and everything else is unchanged.
contract AttestationVerifier {
    address public immutable auditor;

    error ZeroAuditor();

    constructor(address _auditor) {
        if (_auditor == address(0)) revert ZeroAuditor();
        auditor = _auditor;
    }

    /// @notice True iff `digest` was signed by the auditor (pass the EIP-191 message hash of the attestation).
    function verify(bytes32 digest, uint8 v, bytes32 r, bytes32 s) external view returns (bool) {
        // F-09: reject malleable signatures and invalid recovery identifiers.
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0 || (v != 27 && v != 28)) return false;
        address recovered = ecrecover(digest, v, r, s);
        return recovered != address(0) && recovered == auditor;
    }
}
