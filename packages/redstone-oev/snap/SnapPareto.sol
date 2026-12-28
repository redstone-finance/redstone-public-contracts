// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {RedeemingSnap} from "./RedeemingSnap.sol";
interface IParetoQueue {
    function tranche() external view returns (address);
    function underlying() external view returns (address);
    function strategy() external view returns (address);
    function userWithdrawalsEpochs(address user, uint256 epoch) external view returns (uint256);
    function epochWithdrawPrice(uint256 epoch) external view returns (uint256);
    function isEpochWithdrawZero(uint256 epoch) external view returns (bool);
    function epochPendingClaims(uint256 epoch) external view returns (uint256);
    function requestWithdraw(uint256 amount) external;
    function claimWithdrawRequest(uint256 epoch) external;
    function deleteWithdrawRequest(uint256 epoch) external;
}
interface IParetoStrategy {
    function epochNumber() external view returns (uint256);
}
struct SnapParetoStorageData {
    mapping(address => address) queue;
    mapping(address => mapping(address => mapping(uint256 => uint256))) filed;
    mapping(address => mapping(address => mapping(uint256 => uint256))) writtenOff;
}
library SnapParetoStorageV1 {
    // keccak256("RedStone.Settle.SnapPareto.Storage.V1")
    bytes32 private constant STORAGE_LOCATION = 0x5e20ecad82e3fe66ec3e932aacb838b7836e9353d24198e88bb0844915119c79;
    function load() internal pure returns (SnapParetoStorageData storage $) {
        assembly {
            $.slot := STORAGE_LOCATION
        }
    }
}
contract SnapPareto is RedeemingSnap {
    using SafeERC20 for IERC20;
    event ParetoQueueSet(address indexed rwa, address indexed queue);
    event ParetoRedeemRequested(address indexed rwa, address indexed queue, uint256 indexed epoch, uint256 amount);
    event ParetoRedemptionBooked(
        address indexed rwa,
        address indexed queue,
        uint256 indexed epoch,
        uint256 filed,
        uint256 writtenOff,
        uint256 stableReceived,
        uint256 stableDeposited
    );
    event ParetoRedeemCancelled(address indexed rwa, address indexed queue, uint256 indexed epoch, uint256 amount);
    event ParetoWrittenOff(address indexed rwa, address indexed queue, uint256 indexed epoch, uint256 amount);
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IERC4626 _vault, address _sanctionsList) RedeemingSnap(_vault, _sanctionsList) {}
    function paretoQueue(address rwa) external view returns (address) {
        return _getParetoStorage().queue[rwa];
    }
    function filed(address rwa, address queue, uint256 epoch) external view returns (uint256) {
        return _getParetoStorage().filed[rwa][queue][epoch];
    }
    function writtenOff(address rwa, address queue, uint256 epoch) external view returns (uint256) {
        return _getParetoStorage().writtenOff[rwa][queue][epoch];
    }
    function setParetoQueue(address rwa, address queue) external onlyOwner whenNotPaused {
        if (queue != address(0)) {
            require(
                IParetoQueue(queue).tranche() == rwa && IParetoQueue(queue).underlying() == address(stable),
                "NOT_THE_QUEUE"
            );
        }
        _getParetoStorage().queue[rwa] = queue;
        emit ParetoQueueSet(rwa, queue);
    }
    function redeemAtPareto(address rwa, uint256 amount)
        external
        onlyRedeemer
        whenNotPaused
        nonReentrant
        returns (uint256 epoch)
    {
        SnapParetoStorageData storage p = _getParetoStorage();
        address queue = p.queue[rwa];
        require(queue != address(0), "NO_PARETO_QUEUE");
        require(amount > 0, "ZERO_AMOUNT");
        mapping(address => uint256) storage accounted_ = _getStorage().accounted;
        require(amount <= accounted_[rwa], "EXCEEDS_ACCOUNTED");
        IParetoQueue q = IParetoQueue(queue);
        epoch = IParetoStrategy(q.strategy()).epochNumber() + 1;
        uint256 before = q.userWithdrawalsEpochs(address(this), epoch);
        IERC20(rwa).forceApprove(queue, amount);
        q.requestWithdraw(amount);
        require(q.userWithdrawalsEpochs(address(this), epoch) == before + amount, "NOT_QUEUED");
        p.filed[rwa][queue][epoch] += amount;
        accounted_[rwa] -= amount;
        emit ParetoRedeemRequested(rwa, queue, epoch, amount);
    }
    function bookParetoRedemption(address rwa, address queue, uint256 epoch)
        external
        onlyRedeemer
        whenNotPaused
        nonReentrant
    {
        (uint256 filed_, uint256 writtenOff_) = _takeRequest(rwa, queue, epoch);
        uint256 before = stable.balanceOf(address(this));
        IParetoQueue(queue).claimWithdrawRequest(epoch);
        require(IParetoQueue(queue).userWithdrawalsEpochs(address(this), epoch) == 0, "NOT_CLAIMED");
        uint256 received = stable.balanceOf(address(this)) - before;
        if (filed_ > 0) _reduceExposure(rwa, filed_);
        emit ParetoRedemptionBooked(rwa, queue, epoch, filed_, writtenOff_, received, _depositHeld());
    }
    function cancelAtPareto(address rwa, address queue, uint256 epoch)
        external
        onlyRedeemer
        whenNotPaused
        nonReentrant
    {
        (uint256 filed_, uint256 writtenOff_) = _takeRequest(rwa, queue, epoch);
        uint256 amount = filed_ + writtenOff_;
        uint256 before = IERC20(rwa).balanceOf(address(this));
        IParetoQueue(queue).deleteWithdrawRequest(epoch);
        require(IERC20(rwa).balanceOf(address(this)) >= before + amount, "NOT_RETURNED");
        if (writtenOff_ > 0) _getStorage().assets[rwa].exposure += writtenOff_;
        _getStorage().accounted[rwa] += amount;
        emit ParetoRedeemCancelled(rwa, queue, epoch, amount);
    }
    function writeOff(address rwa, address queue, uint256 epoch) external onlyOwner whenNotPaused {
        mapping(uint256 => uint256) storage filed_ = _getParetoStorage().filed[rwa][queue];
        uint256 amount = filed_[epoch];
        require(amount > 0, "NOT_FILED");
        IParetoQueue q = IParetoQueue(queue);
        require(q.epochWithdrawPrice(epoch) != 0 || q.isEpochWithdrawZero(epoch), "NOT_PROCESSED");
        require(q.epochPendingClaims(epoch) != 0, "CLAIMABLE");
        delete filed_[epoch];
        _getParetoStorage().writtenOff[rwa][queue][epoch] += amount;
        _reduceExposure(rwa, amount);
        emit ParetoWrittenOff(rwa, queue, epoch, amount);
    }
    function _takeRequest(address rwa, address queue, uint256 epoch)
        private
        returns (uint256 filed_, uint256 writtenOff_)
    {
        SnapParetoStorageData storage p = _getParetoStorage();
        filed_ = p.filed[rwa][queue][epoch];
        writtenOff_ = p.writtenOff[rwa][queue][epoch];
        require(filed_ + writtenOff_ > 0, "NOT_FILED");
        delete p.filed[rwa][queue][epoch];
        delete p.writtenOff[rwa][queue][epoch];
    }
    function _getParetoStorage() private pure returns (SnapParetoStorageData storage) {
        return SnapParetoStorageV1.load();
    }
}
