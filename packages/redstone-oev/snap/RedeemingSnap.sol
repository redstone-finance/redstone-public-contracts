// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {SettleNativeAtomicProvider} from "./SettleNativeAtomicProvider.sol";
interface ISanctionsList {
    function isSanctioned(address account) external view returns (bool);
}
struct RedeemingSnapStorageData {
    EnumerableSet.AddressSet redeemers;
}
library RedeemingSnapStorageV1 {
    // keccak256("RedStone.Oev.RedeemingSnap.Storage.V1")
    bytes32 private constant STORAGE_LOCATION = 0x40bdb66c1bea58d0553ea71856de5dcb01d60b1cb0f82a92d65c40ccf85dc112;
    function load() internal pure returns (RedeemingSnapStorageData storage $) {
        assembly {
            $.slot := STORAGE_LOCATION
        }
    }
}
abstract contract RedeemingSnap is SettleNativeAtomicProvider {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    address public immutable sanctionsList;
    event VaultDepositFailed(uint256 stableAmount);
    event RedeemerSet(address indexed redeemer, bool allowed);
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IERC4626 _vault, address _sanctionsList) SettleNativeAtomicProvider(_vault) {
        sanctionsList = _sanctionsList;
    }
    modifier onlyRedeemer() {
        require(isRedeemer(msg.sender) || msg.sender == owner(), "NOT_REDEEMER");
        _;
    }
    function redeemers() external view returns (address[] memory) {
        return _getRedeemingStorage().redeemers.values();
    }
    function isRedeemer(address account) public view returns (bool) {
        return _getRedeemingStorage().redeemers.contains(account);
    }
    function setRedeemer(address account, bool allowed) external onlyOwner whenNotPaused {
        require(account != address(0), "ZERO_ACCOUNT");
        EnumerableSet.AddressSet storage redeemers_ = _getRedeemingStorage().redeemers;
        if (allowed) redeemers_.add(account);
        else redeemers_.remove(account);
        emit RedeemerSet(account, allowed);
    }
    function sell(address rwa, uint256 amountIn, uint256 minOut)
        external
        nonReentrant
        whenOpen
        returns (uint256 amountOut)
    {
        address list = sanctionsList;
        if (list != address(0)) {
            require(!ISanctionsList(list).isSanctioned(msg.sender), "SANCTIONED");
            if (tx.origin != msg.sender) require(!ISanctionsList(list).isSanctioned(tx.origin), "SANCTIONED");
        }
        require(_getStorage().assets[rwa].priceFeed != address(0), "NOT_ACCEPTED");
        uint256 before = IERC20(rwa).balanceOf(address(this));
        IERC20(rwa).safeTransferFrom(msg.sender, address(this), amountIn);
        require(IERC20(rwa).balanceOf(address(this)) >= before + amountIn, "NOT_RECEIVED");
        return _sell(rwa, amountIn, minOut);
    }
    function depositHeld() external onlyRedeemer whenNotPaused nonReentrant {
        uint256 held = stable.balanceOf(address(this));
        require(held > 0, "NOTHING_HELD");
        _fundVault(held);
    }
    function _depositHeld() internal returns (uint256 held) {
        held = stable.balanceOf(address(this));
        if (held == 0) return 0;
        stable.forceApprove(address(vault), held);
        try vault.deposit(held, _liquidityHolder()) {
            emit VaultFunded(held);
        } catch {
            stable.forceApprove(address(vault), 0);
            emit VaultDepositFailed(held);
            return 0;
        }
    }
    function _getRedeemingStorage() private pure returns (RedeemingSnapStorageData storage) {
        return RedeemingSnapStorageV1.load();
    }
}
