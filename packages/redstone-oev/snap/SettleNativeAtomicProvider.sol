// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.24;
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {
    Asset,
    SettleNativeAtomicProviderStorageData,
    SettleNativeAtomicProviderStorageV1
} from "./SettleNativeAtomicProviderStorageV1.sol";
interface IDecimals {
    function decimals() external view returns (uint8);
}
interface IPriceFeed is IDecimals {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}
interface IMorphoVaultV2 {
    function liquidityAdapter() external view returns (address);
    function liquidityData() external view returns (bytes memory);
    function isAdapter(address account) external view returns (bool);
}
interface IMorphoMarketAdapter {
    function expectedSupplyAssets(bytes32 marketId) external view returns (uint256);
    function morpho() external view returns (address);
}
interface IMorphoAdapterFactory {
    function morphoMarketV1AdapterV2(address parentVault) external view returns (address);
}
interface IMorpho {
    function market(bytes32 marketId)
        external
        view
        returns (
            uint128 totalSupplyAssets,
            uint128 totalSupplyShares,
            uint128 totalBorrowAssets,
            uint128 totalBorrowShares,
            uint128 lastUpdate,
            uint128 fee
        );
}
contract SettleNativeAtomicProvider is
    Initializable,
    UUPSUpgradeable,
    Ownable2StepUpgradeable,
    ReentrancyGuardTransient
{
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;
    uint256 private constant BPS = 10_000;
    uint256 private constant MAX_DECIMALS = 18;
    uint256 private constant RWA_UNITS = 1e18;
    uint256 public constant UPGRADE_DELAY = 2 days;
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    IERC4626 public immutable vault;
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    IERC20 public immutable stable;
    event Sold(address indexed seller, address indexed rwa, uint256 rwaReceived, uint256 stablePaid);
    event AssetSet(
        address indexed rwa,
        address indexed priceFeed,
        uint16 discountBps,
        uint32 maxAge,
        uint256 maxExposure,
        uint256 maxPrice
    );
    event VaultFunded(uint256 stableAmount);
    event ExposureReduced(address indexed rwa, uint256 rwaRedeemed);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event StableFeedSet(address indexed feed, uint16 maxDeviationBps, uint32 maxAge);
    event MorphoAdapterFactorySet(address indexed factory);
    event PauserSet(address indexed pauser, bool allowed);
    event Paused(address indexed account);
    event Unpaused(address indexed account);
    event DepegCheckDisabledSet(bool disabled);
    event FillerSet(address indexed filler, bool allowed);
    event MinPriceSet(address indexed rwa, uint256 minPrice);
    event LiquidityProviderSet(address indexed liquidityProvider);
    event UpgradeScheduled(address indexed implementation, uint256 readyAt);
    event UpgradeCancelled(address indexed implementation);
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(IERC4626 _vault) {
        vault = _vault;
        stable = IERC20(_vault.asset());
        _disableInitializers();
    }
    function initialize(address initialOwner) public initializer {
        __Ownable_init(initialOwner);
    }
    modifier whenNotPaused() {
        require(!_getStorage().paused, "PAUSED");
        _;
    }
    modifier whenOpen() {
        require(!_getStorage().paused, "PAUSED");
        require(stablePriceInRange(), "DEPEG");
        _;
    }
    function assets(address rwa) external view returns (Asset memory) {
        return _getStorage().assets[rwa];
    }
    function paused() external view returns (bool) {
        return _getStorage().paused;
    }
    function pendingUpgrade() external view returns (address implementation, uint256 readyAt) {
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        return ($.pendingImplementation, $.upgradeReadyAt);
    }
    function pausers() external view returns (address[] memory) {
        return _getStorage().pausers.values();
    }
    function isPauser(address account) public view returns (bool) {
        return _getStorage().pausers.contains(account);
    }
    function morphoAdapterFactory() external view returns (address) {
        return _getStorage().morphoAdapterFactory;
    }
    function depegCheckDisabled() external view returns (bool) {
        return _getStorage().depegCheckDisabled;
    }
    function liquidityProvider() external view returns (address) {
        return _getStorage().liquidityProvider;
    }
    function isFiller(address account) external view returns (bool) {
        return _getStorage().fillers[account];
    }
    function accounted(address rwa) external view returns (uint256) {
        return _getStorage().accounted[rwa];
    }
    function stableFeed() external view returns (address feed, uint16 maxDeviationBps, uint32 maxAge) {
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        return ($.stableFeed, $.stableMaxDeviationBps, $.stableMaxAge);
    }
    function stablePriceInRange() public view returns (bool) {
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        if ($.depegCheckDisabled) return true;
        if ($.stableFeed == address(0)) return false;
        (bool hasPrice, uint256 price) = _readPrice($.stableFeed, $.stableMaxAge);
        if (!hasPrice) return false;
        (bool hasScale, uint256 par) = _readScale($.stableFeed);
        if (!hasScale) return false;
        uint256 maxDeviation = (par * $.stableMaxDeviationBps) / BPS;
        return price + maxDeviation >= par && price <= par + maxDeviation;
    }
    function quote(address rwa, uint256 amountIn) external view whenOpen returns (uint256 amountOut) {
        Asset storage a = _getStorage().assets[rwa];
        require(a.priceFeed != address(0), "NOT_ACCEPTED");
        return _quote(rwa, a, amountIn);
    }
    function maxAmountIn(address rwa) external view returns (uint256) {
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        if ($.paused || !stablePriceInRange()) return 0;
        Asset storage a = $.assets[rwa];
        if (a.priceFeed == address(0)) return 0;
        (uint256 numerator, uint256 denominator) = _exchangeRate(rwa, a);
        if (numerator == 0) return 0;
        uint256 roomUnderCap = a.maxExposure > a.exposure ? a.maxExposure - a.exposure : 0;
        uint256 roomInVault = (vaultLiquidity() * denominator) / numerator;
        return roomUnderCap < roomInVault ? roomUnderCap : roomInVault;
    }
    function vaultLiquidity() public view returns (uint256) {
        address holder = _liquidityHolder();
        uint256 shares = vault.balanceOf(holder);
        if (holder != address(this)) {
            uint256 allowed = vault.allowance(holder, address(this));
            if (allowed < shares) shares = allowed;
        }
        uint256 value = vault.previewRedeem(shares);
        uint256 liquid;
        if (_getStorage().morphoAdapterFactory == address(0)) {
            try vault.maxWithdraw(holder) returns (uint256 available) {
                liquid = available;
            } catch {}
        } else {
            liquid = stable.balanceOf(address(vault));
            try this.morphoMarketLiquidity() returns (uint256 fromMarket) {
                liquid += fromMarket;
            } catch {}
        }
        return value < liquid ? value : liquid;
    }
    function morphoMarketLiquidity() public view returns (uint256) {
        address factory = _getStorage().morphoAdapterFactory;
        if (factory == address(0)) return 0;
        IMorphoVaultV2 morphoVault = IMorphoVaultV2(address(vault));
        address adapter = morphoVault.liquidityAdapter();
        if (adapter == address(0)) return 0;
        if (adapter != IMorphoAdapterFactory(factory).morphoMarketV1AdapterV2(address(vault))) return 0;
        if (!morphoVault.isAdapter(adapter)) return 0;
        bytes32 marketId = keccak256(morphoVault.liquidityData());
        (uint128 supplyAssets,, uint128 borrowAssets,,,) =
            IMorpho(IMorphoMarketAdapter(adapter).morpho()).market(marketId);
        uint256 freeInMarket = supplyAssets > borrowAssets ? supplyAssets - borrowAssets : 0;
        uint256 ourPosition = IMorphoMarketAdapter(adapter).expectedSupplyAssets(marketId);
        return ourPosition < freeInMarket ? ourPosition : freeInMarket;
    }
    function sellReceived(address rwa, uint256 amountIn, uint256 minOut)
        external
        nonReentrant
        whenOpen
        returns (uint256 amountOut)
    {
        require(_getStorage().fillers[msg.sender], "NOT_FILLER");
        return _sell(rwa, amountIn, minOut);
    }
    function setAsset(
        address rwa,
        address priceFeed,
        uint16 discountBps,
        uint32 maxAge,
        uint256 maxExposure,
        uint256 maxPrice
    ) external onlyOwner whenNotPaused {
        require(maxPrice >= _getStorage().assets[rwa].minPrice, "MIN_ABOVE_MAX");
        require(priceFeed != address(0), "ZERO_FEED");
        require(maxAge > 0, "ZERO_MAX_AGE");
        _requirePriceUnder(rwa, priceFeed, maxAge, maxPrice);
        _setAsset(rwa, priceFeed, discountBps, maxAge, maxExposure, maxPrice);
    }
    function setDiscount(address rwa, uint16 discountBps) external onlyOwner whenNotPaused {
        Asset storage a = _listedAsset(rwa);
        _setAsset(rwa, a.priceFeed, discountBps, a.maxAge, a.maxExposure, a.maxPrice);
    }
    function setMaxAge(address rwa, uint32 maxAge) external onlyOwner whenNotPaused {
        require(maxAge > 0, "ZERO_MAX_AGE");
        Asset storage a = _listedAsset(rwa);
        if (maxAge > a.maxAge) _requireUsableFeed(a.priceFeed, maxAge);
        _setAsset(rwa, a.priceFeed, a.discountBps, maxAge, a.maxExposure, a.maxPrice);
    }
    function setMaxExposure(address rwa, uint256 maxExposure) external onlyOwner whenNotPaused {
        Asset storage a = _listedAsset(rwa);
        _setAsset(rwa, a.priceFeed, a.discountBps, a.maxAge, maxExposure, a.maxPrice);
    }
    function setMaxPrice(address rwa, uint256 maxPrice) external onlyOwner whenNotPaused {
        Asset storage a = _listedAsset(rwa);
        if (maxPrice > a.maxPrice) _requirePriceUnder(rwa, a.priceFeed, a.maxAge, maxPrice);
        _setAsset(rwa, a.priceFeed, a.discountBps, a.maxAge, a.maxExposure, maxPrice);
    }
    function setMinPrice(address rwa, uint256 minPrice) external onlyOwner whenNotPaused {
        Asset storage a = _listedAsset(rwa);
        require(minPrice <= a.maxPrice, "MIN_ABOVE_MAX");
        if (minPrice < a.minPrice) {
            _requireUsableFeed(a.priceFeed, a.maxAge);
            (bool ok, uint256 value, uint256 units) = _value(rwa, a.priceFeed, a.maxAge);
            require(ok, "RWA_UNREADABLE");
            require(Math.mulDiv(value, RWA_UNITS, units) >= minPrice, "BELOW_MIN_PRICE");
        }
        a.minPrice = minPrice;
        emit MinPriceSet(rwa, minPrice);
    }
    function removeAsset(address rwa) external onlyOwner whenNotPaused {
        Asset storage a = _listedAsset(rwa);
        _setAsset(rwa, address(0), a.discountBps, a.maxAge, a.maxExposure, a.maxPrice);
        if (a.minPrice != 0) {
            a.minPrice = 0;
            emit MinPriceSet(rwa, 0);
        }
    }
    function setStableFeed(address feed, uint16 maxDeviationBps, uint32 maxAge) external onlyOwner whenNotPaused {
        if (feed == address(0)) {
            require(maxDeviationBps == 0 && maxAge == 0, "PARAMS_WITH_ZERO_FEED");
        } else {
            require(maxDeviationBps > 0 && maxDeviationBps < BPS, "BAD_DEVIATION");
            require(maxAge > 0, "ZERO_MAX_AGE");
            _requireUsableFeed(feed, maxAge);
            (, uint256 par) = _readScale(feed);
            require((par * maxDeviationBps) / BPS > 0, "BAD_DEVIATION");
        }
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        $.stableFeed = feed;
        $.stableMaxDeviationBps = maxDeviationBps;
        $.stableMaxAge = maxAge;
        emit StableFeedSet(feed, maxDeviationBps, maxAge);
    }
    function setDepegCheckDisabled(bool disabled) external onlyOwner whenNotPaused {
        _getStorage().depegCheckDisabled = disabled;
        emit DepegCheckDisabledSet(disabled);
    }
    function setMorphoAdapterFactory(address factory) external onlyOwner whenNotPaused {
        if (factory != address(0)) {
            try IMorphoVaultV2(address(vault)).liquidityAdapter() returns (address) {}
            catch {
                revert("NOT_MORPHO_VAULT_V2");
            }
            require(IMorphoAdapterFactory(factory).morphoMarketV1AdapterV2(address(vault)) != address(0), "NO_ADAPTER");
        }
        _getStorage().morphoAdapterFactory = factory;
        emit MorphoAdapterFactorySet(factory);
    }
    function setFiller(address account, bool allowed) external onlyOwner whenNotPaused {
        _getStorage().fillers[account] = allowed;
        emit FillerSet(account, allowed);
    }
    function setLiquidityProvider(address account) external onlyOwner whenNotPaused {
        require(account != address(this), "SELF_LP");
        _getStorage().liquidityProvider = account;
        emit LiquidityProviderSet(account);
    }
    function setPauser(address account, bool allowed) external onlyOwner {
        require(account != address(0), "ZERO_ACCOUNT");
        EnumerableSet.AddressSet storage pausers_ = _getStorage().pausers;
        if (allowed) pausers_.add(account);
        else pausers_.remove(account);
        emit PauserSet(account, allowed);
    }
    function pause() external {
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        require($.pausers.contains(msg.sender) || msg.sender == owner(), "NOT_PAUSER");
        $.paused = true;
        emit Paused(msg.sender);
    }
    function scheduleUpgrade(address implementation) external onlyOwner {
        require(implementation.code.length > 0, "NO_CODE");
        SettleNativeAtomicProvider next = SettleNativeAtomicProvider(implementation);
        try next.proxiableUUID() returns (bytes32 slot) {
            require(slot == ERC1967Utils.IMPLEMENTATION_SLOT, "NOT_UUPS");
        } catch {
            revert("NOT_UUPS");
        }
        require(next.stable() == stable && next.vault().asset() == address(stable), "ASSET_MISMATCH");
        try next.UPGRADE_DELAY() returns (uint256 delay) {
            require(delay >= UPGRADE_DELAY, "NO_TIMELOCK");
        } catch {
            revert("NO_TIMELOCK");
        }
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        uint256 readyAt = block.timestamp + UPGRADE_DELAY;
        $.pendingImplementation = implementation;
        $.upgradeReadyAt = uint64(readyAt);
        emit UpgradeScheduled(implementation, readyAt);
    }
    function cancelUpgrade() external onlyOwner {
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        address implementation = $.pendingImplementation;
        require(implementation != address(0), "NO_UPGRADE");
        delete $.pendingImplementation;
        delete $.upgradeReadyAt;
        emit UpgradeCancelled(implementation);
    }
    function unpause() external onlyOwner {
        _getStorage().paused = false;
        emit Unpaused(msg.sender);
    }
    function fundVault(uint256 stableAmount) external onlyOwner whenNotPaused nonReentrant {
        _fundVault(stableAmount);
    }
    function reduceExposure(address rwa, uint256 rwaRedeemed) external onlyOwner whenNotPaused {
        _reduceExposure(rwa, rwaRedeemed);
    }
    function bookRedemption(address rwa, uint256 rwaRedeemed, uint256 stableAmount)
        external
        onlyOwner
        whenNotPaused
        nonReentrant
    {
        _reduceExposure(rwa, rwaRedeemed);
        _fundVault(stableAmount);
    }
    function withdrawERC20(address token, address to, uint256 amount) external onlyOwner whenNotPaused nonReentrant {
        IERC20(token).safeTransfer(to, amount);
        mapping(address => uint256) storage accounted_ = _getStorage().accounted;
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (accounted_[token] > balance) accounted_[token] = balance;
        emit Withdrawn(token, to, amount);
    }
    function renounceOwnership() public pure override {
        revert("NO_RENOUNCE");
    }
    function _liquidityHolder() internal view returns (address) {
        address lp = _getStorage().liquidityProvider;
        return lp == address(0) ? address(this) : lp;
    }
    function _getStorage() internal pure returns (SettleNativeAtomicProviderStorageData storage) {
        return SettleNativeAtomicProviderStorageV1.load();
    }
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        require(newImplementation != address(0) && newImplementation == $.pendingImplementation, "NOT_SCHEDULED");
        require(block.timestamp >= $.upgradeReadyAt, "TIMELOCKED");
        delete $.pendingImplementation;
        delete $.upgradeReadyAt;
    }
    function _listedAsset(address rwa) private view returns (Asset storage a) {
        a = _getStorage().assets[rwa];
        require(a.priceFeed != address(0), "NOT_ACCEPTED");
    }
    function _setAsset(
        address rwa,
        address priceFeed,
        uint16 discountBps,
        uint32 maxAge,
        uint256 maxExposure,
        uint256 maxPrice
    ) private {
        require(discountBps < BPS, "BAD_DISCOUNT");
        Asset storage a = _getStorage().assets[rwa];
        a.priceFeed = priceFeed;
        a.discountBps = discountBps;
        a.maxAge = maxAge;
        a.maxExposure = maxExposure;
        a.maxPrice = maxPrice;
        emit AssetSet(rwa, priceFeed, discountBps, maxAge, maxExposure, maxPrice);
    }
    function _sell(address rwa, uint256 amountIn, uint256 minOut) internal returns (uint256 amountOut) {
        SettleNativeAtomicProviderStorageData storage $ = _getStorage();
        Asset storage a = $.assets[rwa];
        require(a.priceFeed != address(0), "NOT_ACCEPTED");
        require(IERC20(rwa).balanceOf(address(this)) >= $.accounted[rwa] + amountIn, "NOT_RECEIVED");
        amountOut = _quote(rwa, a, amountIn);
        require(amountOut >= minOut, "MIN_OUT");
        require(amountOut > 0, "ZERO_OUT");
        a.exposure += amountIn;
        require(a.exposure <= a.maxExposure, "MAX_EXPOSURE");
        $.accounted[rwa] += amountIn;
        vault.withdraw(amountOut, msg.sender, _liquidityHolder());
        emit Sold(msg.sender, rwa, amountIn, amountOut);
    }
    function _fundVault(uint256 stableAmount) internal {
        uint256 held = stable.balanceOf(address(this));
        if (held < stableAmount) stable.safeTransferFrom(msg.sender, address(this), stableAmount - held);
        stable.forceApprove(address(vault), stableAmount);
        vault.deposit(stableAmount, _liquidityHolder());
        emit VaultFunded(stableAmount);
    }
    function _reduceExposure(address rwa, uint256 rwaRedeemed) internal {
        Asset storage a = _getStorage().assets[rwa];
        require(a.exposure >= rwaRedeemed, "EXCEEDS_EXPOSURE");
        a.exposure -= rwaRedeemed;
        emit ExposureReduced(rwa, rwaRedeemed);
    }
    function _quote(address rwa, Asset storage a, uint256 amountIn) private view returns (uint256) {
        (uint256 numerator, uint256 denominator) = _exchangeRate(rwa, a);
        require(numerator > 0, "BAD_PRICE");
        return (amountIn * numerator) / denominator;
    }
    function _exchangeRate(address rwa, Asset storage a) private view returns (uint256 numerator, uint256 denominator) {
        (bool ok, uint256 value, uint256 units) = _value(rwa, a.priceFeed, a.maxAge);
        if (!ok || _perRwaUnits(value, units) > a.maxPrice || Math.mulDiv(value, RWA_UNITS, units) < a.minPrice) {
            return (0, 0);
        }
        numerator = value * (BPS - a.discountBps);
        denominator = units * BPS;
    }
    function _value(address rwa, address feed, uint32 maxAge)
        private
        view
        returns (bool ok, uint256 value, uint256 units)
    {
        (bool hasPrice, uint256 price) = _readPrice(feed, maxAge);
        (bool hasFeedScale, uint256 feedScale) = _readScale(feed);
        (bool hasStableScale, uint256 stableScale) = _readScale(address(stable));
        (bool hasRwaScale, uint256 rwaScale) = _readScale(rwa);
        if (!hasPrice || !hasFeedScale || !hasStableScale || !hasRwaScale) return (false, 0, 0);
        return (true, price * stableScale, feedScale * rwaScale);
    }
    function _perRwaUnits(uint256 value, uint256 units) private pure returns (uint256) {
        return Math.mulDiv(value, RWA_UNITS, units, Math.Rounding.Ceil);
    }
    function _requireUsableFeed(address feed, uint32 maxAge) private view {
        (bool hasPrice,) = _readPrice(feed, maxAge);
        (bool hasScale,) = _readScale(feed);
        require(hasPrice && hasScale, "FEED_UNREADABLE");
    }
    function _requirePriceUnder(address rwa, address feed, uint32 maxAge, uint256 maxPrice) private view {
        _requireUsableFeed(feed, maxAge);
        (bool ok, uint256 value, uint256 units) = _value(rwa, feed, maxAge);
        require(ok, "RWA_UNREADABLE");
        require(_perRwaUnits(value, units) <= maxPrice, "ABOVE_MAX_PRICE");
    }
    function _readPrice(address feed, uint32 maxAge) private view returns (bool ok, uint256 price) {
        (bool called, bytes memory data) = feed.staticcall(abi.encodeCall(IPriceFeed.latestRoundData, ()));
        if (!called || data.length < 160) return (false, 0);
        (, int256 answer,, uint256 updatedAt,) = abi.decode(data, (uint256, int256, uint256, uint256, uint256));
        if (answer <= 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > maxAge) return (false, 0);
        return (true, uint256(answer));
    }
    function _readScale(address token) private view returns (bool ok, uint256 scale) {
        (bool called, bytes memory data) = token.staticcall(abi.encodeCall(IDecimals.decimals, ()));
        if (!called || data.length < 32) return (false, 0);
        uint256 decimals = abi.decode(data, (uint256));
        if (decimals > MAX_DECIMALS) return (false, 0);
        return (true, 10 ** decimals);
    }
}
